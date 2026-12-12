import Foundation
import Testing
@testable import WonderWhisper

/// Settings sync off costs nothing at launch: the device name is not looked up, and the legacy
/// keys are removed only while they still exist. Turning it on still syncs at once.
@Suite(.serialized)
@MainActor
struct SettingsSyncLaunchTests {
  /// A call counter shared with closures.
  private final class NameLookups: @unchecked Sendable {
    var count = 0
  }

  private struct Fixture {
    let root: URL
    let folder: URL
    let suite: String
    let defaults: UserDefaults

    init() throws {
      root = FileManager.default.temporaryDirectory
        .appendingPathComponent("SettingsSyncLaunchTests-\(UUID().uuidString)", isDirectory: true)
      folder = root.appendingPathComponent("WonderWhisper", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      suite = "ww.settingsSyncLaunch.tests.\(UUID().uuidString)"
      defaults = try #require(UserDefaults(suiteName: suite))
    }

    @MainActor
    func makeService(lookups: NameLookups) -> SettingsSyncService {
      SettingsSyncService(
        defaults: defaults,
        directory: folder,
        iCloudRoot: root,
        deviceNameProvider: {
          lookups.count += 1
          return "Lookup Mac"
        },
        observesChanges: false
      )
    }

    func tearDown() {
      try? FileManager.default.removeItem(at: root)
      defaults.removePersistentDomain(forName: suite)
    }
  }

  @Test func launchWithSyncOffNeverLooksUpTheDeviceName() throws {
    let fixture = try Fixture()
    defer { fixture.tearDown() }
    let lookups = NameLookups()
    let service = fixture.makeService(lookups: lookups)

    service.start()

    #expect(!service.isEnabled)
    #expect(lookups.count == 0)
    #expect(service.isICloudAvailable)
  }

  @Test func turningSyncOnLooksUpTheDeviceNameOnceAndSyncs() async throws {
    let fixture = try Fixture()
    defer { fixture.tearDown() }
    let lookups = NameLookups()
    let service = fixture.makeService(lookups: lookups)
    service.start()

    await service.setEnabled(true)
    #expect(service.isEnabled)
    #expect(FileManager.default.fileExists(atPath: service.fileURL.path))
    #expect(lookups.count == 1)

    await service.syncNow()
    #expect(lookups.count == 1)
    await service.setEnabled(false)
  }

  @Test func legacyKeysAreRemovedOnlyWhilePresent() throws {
    let fixture = try Fixture()
    defer { fixture.tearDown() }
    fixture.defaults.set(7, forKey: SettingsSyncStateKey.legacyCounter)
    fixture.defaults.set(Data([1]), forKey: SettingsSyncStateKey.legacyClock)

    _ = fixture.makeService(lookups: NameLookups())
    #expect(fixture.defaults.object(forKey: SettingsSyncStateKey.legacyCounter) == nil)
    #expect(fixture.defaults.object(forKey: SettingsSyncStateKey.legacyClock) == nil)

    // A later launch finds nothing to remove and posts no defaults change for it.
    let changes = NameLookups()
    let observer = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: fixture.defaults, queue: nil
    ) { _ in changes.count += 1 }
    defer { NotificationCenter.default.removeObserver(observer) }
    _ = fixture.makeService(lookups: NameLookups())
    #expect(changes.count == 0)
  }

  @Test func localComputerNameNeverReturnsEmpty() {
    #expect(!SettingsSyncService.localComputerName().isEmpty)
  }
}
