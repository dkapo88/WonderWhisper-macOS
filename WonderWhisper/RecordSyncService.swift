import Foundation
import OSLog
import SystemConfiguration

/// What a user's delete does: refused (it couldn't be journaled), moved to the Bin (sync on:
/// the delete reaches every Mac) or removed as before (sync off).
enum RecordDeletePolicy {
  case refuse, moveToBin, remove
}

/// History and meetings from every Mac with this on, text and metadata only. Off, signed out,
/// offline or out of space it writes nothing and says nothing, and it is never on the
/// dictation path.
@MainActor
final class RecordSyncService: ObservableObject {
  static let enabledKey = "sync.historyAndMeetings.enabled"
  static let pollInterval: TimeInterval = 60
  private static let log = Logger(subsystem: AppConfig.bundleIdentifier, category: "RecordSync")

  @Published private(set) var isEnabled: Bool
  @Published private(set) var isICloudAvailable: Bool

  let historyEngine: RecordSyncEngine<HistorySyncLocal>
  let meetingEngine: RecordSyncEngine<MeetingSyncLocal>
  private let history: HistoryStore
  private let meetings: MeetingCoordinator
  private let defaults: UserDefaults
  private let cloud: RecordSyncFolder
  private let journalURL: URL
  private let observesChanges: Bool
  private var isSyncing = false
  private var timer: Timer?
  private var passTask: Task<Void, Never>?

  init(
    history: HistoryStore,
    meetings: MeetingCoordinator,
    defaults: UserDefaults = AppConfig.defaults,
    iCloudRoot: URL = RecordSyncService.defaultICloudRoot,
    stateDirectory: URL = AppStoragePaths.appSupportRoot().appendingPathComponent("Sync"),
    hardwareID: String? = RecordSyncIdentity.platformUUID(),
    observesChanges: Bool = !AppConfig.isTestRun
  ) {
    self.history = history
    self.meetings = meetings
    self.defaults = defaults
    self.observesChanges = observesChanges
    cloud = RecordSyncFolder(iCloudRoot: iCloudRoot)
    journalURL = stateDirectory.appendingPathComponent("deletes.log")
    isEnabled = defaults.bool(forKey: Self.enabledKey)
    isICloudAvailable = cloud.isAvailable
    let folderID = RecordSyncIdentity.folderID(
      at: stateDirectory.appendingPathComponent("identity.json"), hardwareID: hardwareID
    )
    let owner = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Another Mac"
    nonisolated(unsafe) let store = defaults // UserDefaults is thread-safe
    let isOn: @Sendable () -> Bool = { store.bool(forKey: Self.enabledKey) }
    historyEngine = RecordSyncEngine(
      kind: "history", folderID: folderID, owner: owner,
      local: HistorySyncLocal(historyDirectory: history.historyDirectory), cloud: cloud,
      stateURL: stateDirectory.appendingPathComponent("history-state.json"),
      journalURL: journalURL, isOn: isOn
    )
    meetingEngine = RecordSyncEngine(
      kind: "meetings", folderID: folderID, owner: owner,
      local: MeetingSyncLocal(
        meetingsDirectory: meetings.meetingsDirectory, coordinator: { [weak meetings] in meetings }
      ),
      cloud: cloud,
      stateURL: stateDirectory.appendingPathComponent("meetings-state.json"),
      journalURL: journalURL, isOn: isOn
    )
    history.onUserDelete = { [weak self] id in self?.recordUserDelete(id) ?? .remove }
    meetings.onUserDelete = { [weak self] id in self?.recordUserDelete(id) ?? .remove }
  }

  /// Tests and QA builds get a stand-in folder so they never touch the real iCloud Drive.
  nonisolated static var defaultICloudRoot: URL {
    if AppConfig.isTestRun {
      return (AppConfig.testScratchApplicationSupport ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("RecordSyncShared", isDirectory: true)
    }
    if let qa = AppConfig.qaApplicationSupport {
      return qa.deletingLastPathComponent().appendingPathComponent("iCloud Drive")
    }
    return SettingsSyncFileStore.iCloudDriveRoot
  }

  func start() {
    guard observesChanges else { return }
    updateTimer()
    Task {
      await showCachedImports()
      await syncNow()
    }
  }

  /// The cached copies from the last pass, shown at launch without waiting for a pass.
  func showCachedImports() async {
    showImported(history: await historyEngine.importedRecords)
    showImported(meetings: await meetingEngine.importedRecords)
  }

  func setEnabled(_ enabled: Bool) async {
    guard enabled != isEnabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: Self.enabledKey)
    updateTimer()
    if enabled {
      await syncNow()
    } else {
      // Imported copies are only a cache, so they go; own records are never touched.
      passTask?.cancel()
      await historyEngine.clearImported()
      await meetingEngine.clearImported()
      history.setImported([])
      meetings.setImportedSessions([])
    }
  }

  func refreshAvailability() {
    isICloudAvailable = cloud.isAvailable
  }

  func syncNow() async {
    isICloudAvailable = cloud.isAvailable
    if isEnabled, !isICloudAvailable {
      // Signed out or iCloud Drive gone: other Macs' copies aren't shown (they stay cached).
      history.setImported([])
      meetings.setImportedSessions([])
      await historyEngine.resendImports()
      await meetingEngine.resendImports()
    }
    guard isEnabled, isICloudAvailable, !isSyncing else { return }
    isSyncing = true
    defer { isSyncing = false }
    let task = Task { await runPass() }
    passTask = task
    await task.value
    passTask = nil
  }

  /// Other Macs' records reach the lists as soon as each engine knows them, before this
  /// Mac's own records are published (minutes for a large library on first enable).
  private func runPass() async {
    let historyResult = await historyEngine.sync { [weak self] imported in
      await self?.showImported(history: imported)
    }
    if historyResult.trashed > 0 { history.refresh() }
    guard isEnabled, cloud.isAvailable, !Task.isCancelled else { return }
    let meetingResult = await meetingEngine.sync { [weak self] imported in
      await self?.showImported(meetings: imported)
    }
    guard isEnabled, cloud.isAvailable, !Task.isCancelled else { return }
    let text = "history \(historyResult), meetings \(meetingResult)"
    Self.log.info("Record sync: \(text, privacy: .public)")
  }

  private func showImported(history imported: [(record: HistoryEntry, owner: String)]) {
    guard isEnabled, cloud.isAvailable, !Task.isCancelled else { return }
    history.setImported(imported)
  }

  private func showImported(meetings imported: [(record: MeetingSession, owner: String)]) {
    guard isEnabled, cloud.isAvailable, !Task.isCancelled else { return }
    meetings.setImportedSessions(imported)
  }

  /// Journaled and flushed before anything is removed, so a quit can't lose the delete.
  private func recordUserDelete(_ id: UUID) -> RecordDeletePolicy {
    guard isEnabled else { return .remove }
    guard RecordSyncJournal.append(id, to: journalURL) else {
      Self.log.error("Could not journal a delete for record sync")
      return .refuse
    }
    if observesChanges { Task { await syncNow() } }
    return .moveToBin
  }

  private func updateTimer() {
    timer?.invalidate()
    timer = nil
    guard isEnabled, observesChanges else { return }
    let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
      Task { @MainActor in await self?.syncNow() }
    }
    timer.tolerance = Self.pollInterval / 4
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }
}
