import Foundation
import OSLog

/// Syncs dictation history and meetings (text and metadata, never audio) across Macs through
/// iCloud Drive › WonderWhisper › History and › Meetings, one file per record. Opt-in per Mac.
/// Off, signed out, offline or out of space, it does nothing and says nothing; it never runs on
/// the dictation path, and its file work runs off the main thread.
@MainActor
final class RecordSyncService: ObservableObject {
  static let enabledKey = "sync.historyAndMeetings.enabled"
  static let pollInterval: TimeInterval = 60
  private static let log = Logger(subsystem: AppConfig.bundleIdentifier, category: "RecordSync")

  @Published private(set) var isEnabled: Bool
  @Published private(set) var isICloudAvailable: Bool
  @Published private(set) var isSyncing = false
  @Published private(set) var lastSyncedAt: Date?

  let historyEngine: RecordSyncEngine<HistorySyncLocal>
  let meetingEngine: RecordSyncEngine<MeetingSyncLocal>
  private let history: HistoryStore
  private let defaults: UserDefaults
  private let iCloudRoot: URL
  private let observesChanges: Bool
  private var timer: Timer?

  init(
    history: HistoryStore,
    meetings: MeetingCoordinator,
    defaults: UserDefaults = AppConfig.defaults,
    iCloudRoot: URL = RecordSyncService.defaultICloudRoot,
    stateDirectory: URL = AppStoragePaths.appSupportRoot().appendingPathComponent("Sync"),
    meetingsDirectory: URL = AppStoragePaths.appSupportRoot().appendingPathComponent("Meetings"),
    observesChanges: Bool = !AppConfig.isTestRun
  ) {
    let folder = iCloudRoot.appendingPathComponent(SettingsSyncFileStore.folderName)
    self.history = history
    self.defaults = defaults
    self.iCloudRoot = iCloudRoot
    self.observesChanges = observesChanges
    isEnabled = defaults.bool(forKey: Self.enabledKey)
    isICloudAvailable = SettingsSyncFileStore.isICloudDriveAvailable(root: iCloudRoot)
    historyEngine = RecordSyncEngine(
      local: HistorySyncLocal(historyDirectory: history.historyDirectory, defaults: defaults),
      cloud: RecordSyncFolder(
        directory: folder.appendingPathComponent("History"), iCloudRoot: iCloudRoot
      ),
      stateURL: stateDirectory.appendingPathComponent("history-state.json")
    )
    meetingEngine = RecordSyncEngine(
      local: MeetingSyncLocal(coordinator: meetings, meetingsDirectory: meetingsDirectory),
      cloud: RecordSyncFolder(
        directory: folder.appendingPathComponent("Meetings"), iCloudRoot: iCloudRoot
      ),
      stateURL: stateDirectory.appendingPathComponent("meetings-state.json")
    )
    // User deletes become tombstones (only for records that ever synced, so this is a no-op
    // for anyone who never turned sync on).
    history.onUserDelete = { [weak self] id in self?.noteDeleted(id, meeting: false) }
    meetings.onUserDelete = { [weak self] id in self?.noteDeleted(id, meeting: true) }
  }

  /// The real iCloud Drive, or a stand-in folder for unit tests and QA builds (like settings sync).
  nonisolated static var defaultICloudRoot: URL {
    if AppConfig.isTestRun {
      return (AppConfig.testScratchApplicationSupport ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("RecordSyncShared", isDirectory: true)
    }
    if let qa = AppConfig.qaApplicationSupport {
      return qa.deletingLastPathComponent().appendingPathComponent("iCloud Drive", isDirectory: true)
    }
    return SettingsSyncFileStore.iCloudDriveRoot
  }

  func start() {
    guard observesChanges else { return }
    updateTimer()
    Task { await syncNow() }
  }

  func setEnabled(_ enabled: Bool) {
    guard enabled != isEnabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: Self.enabledKey)
    updateTimer()
    if enabled { Task { await syncNow() } }
  }

  func syncNow() async {
    isICloudAvailable = SettingsSyncFileStore.isICloudDriveAvailable(root: iCloudRoot)
    guard isEnabled, isICloudAvailable, !isSyncing else { return }
    isSyncing = true
    defer { isSyncing = false }
    do {
      let historyResult = try await historyEngine.sync()
      if historyResult.changedLocally { history.refresh() }
      let meetingResult = try await meetingEngine.sync()
      Self.log.info("""
        history up \(historyResult.uploaded) down \(historyResult.downloaded) \
        meetings up \(meetingResult.uploaded) down \(meetingResult.downloaded)
        """)
      if historyResult.failures + meetingResult.failures == 0 { lastSyncedAt = Date() }
    } catch {
      Self.log.error("Record sync skipped: \(error.localizedDescription)")
    }
  }

  private func noteDeleted(_ id: UUID, meeting: Bool) {
    Task {
      if meeting {
        await meetingEngine.noteDeleted(id)
      } else {
        await historyEngine.noteDeleted(id)
      }
      if observesChanges { await syncNow() }
    }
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
