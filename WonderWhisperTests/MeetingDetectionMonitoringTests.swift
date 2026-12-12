import Foundation
import Testing
@testable import WonderWhisper

/// The CoreAudio audio-activity listeners run only while automatic meeting detection is on,
/// follow the Settings switch live, and the legacy Obsidian keys migrate once.
@Suite(.serialized)
@MainActor
struct MeetingDetectionMonitoringTests {
  @MainActor
  final class RecordingMonitor: MeetingAudioActivityMonitoring {
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var onChange: (() -> Void)?

    func startMonitoring(onChange: @escaping () -> Void) {
      starts += 1
      self.onChange = onChange
    }

    func stopMonitoring() {
      stops += 1
      onChange = nil
    }
  }

  private static let autoDetectionKey = "meeting.autoDetection.enabled"

  private func makeCoordinator(
    autoDetection: Bool,
    monitor: RecordingMonitor
  ) -> (MeetingCoordinator, URL) {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("MeetingDetectionMonitoringTests-\(UUID().uuidString)")
    AppConfig.defaults.set(autoDetection, forKey: Self.autoDetectionKey)
    let coordinator = MeetingCoordinator(
      store: MeetingSessionStore(rootDirectory: directory),
      audioActivityMonitor: monitor
    )
    return (coordinator, directory)
  }

  @Test func listenersStayOffWhenAutomaticDetectionIsOff() {
    let original = AppConfig.defaults.object(forKey: Self.autoDetectionKey)
    defer { AppConfig.defaults.set(original, forKey: Self.autoDetectionKey) }
    let monitor = RecordingMonitor()
    let (coordinator, directory) = makeCoordinator(autoDetection: false, monitor: monitor)
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(!coordinator.automaticDetectionEnabled)
    #expect(monitor.starts == 0)
    #expect(!coordinator.isMonitoringAudioActivity)
  }

  @Test func listenersStartAtLaunchWhenAutomaticDetectionIsOn() {
    let original = AppConfig.defaults.object(forKey: Self.autoDetectionKey)
    defer { AppConfig.defaults.set(original, forKey: Self.autoDetectionKey) }
    let monitor = RecordingMonitor()
    let (coordinator, directory) = makeCoordinator(autoDetection: true, monitor: monitor)
    defer { try? FileManager.default.removeItem(at: directory) }

    #expect(monitor.starts == 1)
    #expect(monitor.stops == 0)
    #expect(coordinator.isMonitoringAudioActivity)
  }

  @Test func togglingAutomaticDetectionStartsAndStopsListenersLive() {
    let original = AppConfig.defaults.object(forKey: Self.autoDetectionKey)
    defer { AppConfig.defaults.set(original, forKey: Self.autoDetectionKey) }
    let monitor = RecordingMonitor()
    let (coordinator, directory) = makeCoordinator(autoDetection: false, monitor: monitor)
    defer { try? FileManager.default.removeItem(at: directory) }

    coordinator.automaticDetectionEnabled = true
    #expect(monitor.starts == 1)
    #expect(monitor.onChange != nil)
    #expect(coordinator.isMonitoringAudioActivity)

    // Re-setting the same value does not restart the listeners.
    coordinator.automaticDetectionEnabled = true
    #expect(monitor.starts == 1)

    coordinator.automaticDetectionEnabled = false
    #expect(monitor.stops == 1)
    #expect(monitor.onChange == nil)
    #expect(!coordinator.isMonitoringAudioActivity)

    coordinator.automaticDetectionEnabled = true
    #expect(monitor.starts == 2)
  }

  @Test func obsidianLegacyMigrationRunsOnce() throws {
    let suiteName = "MeetingDetectionMonitoringTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("Vault-\(UUID().uuidString)/Meetings", isDirectory: true)
    defaults.set(folder.path, forKey: "meeting.obsidian.folder")

    #expect(MeetingObsidianPreferences.exportFolderPath(defaults: defaults) == folder.path)
    #expect(defaults.object(forKey: "meeting.obsidian.folder") == nil)
    #expect(defaults.bool(forKey: MeetingObsidianPreferences.migrationDoneKey))

    // After the first run a legacy value is no longer read or removed: the sentinel short-
    // circuits every later call, so launches do no removeObject work.
    defaults.set("/legacy/written/later", forKey: "meeting.vaultRoot")
    defaults.removeObject(forKey: MeetingObsidianPreferences.exportFolderKey)
    #expect(MeetingObsidianPreferences.exportFolderPath(defaults: defaults) == nil)
    #expect(defaults.string(forKey: "meeting.vaultRoot") == "/legacy/written/later")
  }

  @Test func obsidianMigrationWithNothingToMigrateStillMarksItDone() throws {
    let suiteName = "MeetingDetectionMonitoringTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    #expect(MeetingObsidianPreferences.vaultRootPath(defaults: defaults) == nil)
    #expect(defaults.bool(forKey: MeetingObsidianPreferences.migrationDoneKey))
  }

  @Test func obsidianMigrationMarkerStaysOnEachMac() {
    #expect(SettingsSyncRegistry.excluded[MeetingObsidianPreferences.migrationDoneKey] != nil)
    #expect(!SettingsSyncRegistry.isSynced(MeetingObsidianPreferences.migrationDoneKey))
  }
}
