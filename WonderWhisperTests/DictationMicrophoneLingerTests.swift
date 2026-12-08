import Foundation
import AppKit
import Testing
@testable import WonderWhisper

/// "Keep microphone warm": the linger with fake engines, private notification centers, isolated
/// defaults, a fake clock and a manual timer. No audio device is opened.
struct DictationMicrophoneLingerTests {
  final class FakeEngine {}

  enum Trigger: CaseIterable {
    case sleep, displaySleep, userSwitch, screenLocked, displayChanged, meetingStarted, appQuit
  }

  final class Harness {
    let centers = DictationMicrophoneLinger<FakeEngine>.Centers(
      local: NotificationCenter(), workspace: NotificationCenter(), distributed: NotificationCenter()
    )
    let defaults: UserDefaults
    var clock: TimeInterval = 1_000
    var meeting = false
    var timers: [(delay: TimeInterval, work: () -> Void)] = []
    var stopped: [FakeEngine] = []
    var linger: DictationMicrophoneLinger<FakeEngine>!

    init(warmSeconds: Int = 120) throws {
      defaults = try #require(UserDefaults(suiteName: "ww-test-\(UUID().uuidString)"))
      defaults.set(warmSeconds, forKey: DictationMicrophoneWarmth.defaultsKey)
      linger = DictationMicrophoneLinger(
        centers: centers, defaults: defaults, now: { [unowned self] in self.clock },
        meetingClaimed: { [unowned self] in self.meeting },
        schedule: { [unowned self] delay, work in self.timers.append((delay, work)) },
        stop: { [unowned self] engine, _ in self.stopped.append(engine) }
      )
    }

    @discardableResult
    func hold(
      _ engine: FakeEngine, _ key: DictationMicrophoneLinger<FakeEngine>.Key = headset,
      swap: () -> Bool = { true }
    ) -> Bool {
      linger.hold(engine, key: key, observer: nil, swap: swap)
    }

    func post(_ trigger: Trigger) {
      switch trigger {
      case .sleep: centers.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
      case .displaySleep: centers.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
      case .userSwitch: centers.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
      case .screenLocked: centers.distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
      case .displayChanged: centers.local.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
      case .meetingStarted:
        meeting = true
        centers.local.post(name: MeetingMicrophoneClaim.notification, object: nil)
      case .appQuit: centers.local.post(name: NSApplication.willTerminateNotification, object: nil)
      }
    }
  }

  static let headset = DictationMicrophoneLinger<FakeEngine>.Key(uid: "test-headset", bound: true)

  @Test func timerEndReleasesAfterTheChosenTime() throws {
    let h = try Harness(warmSeconds: 120)
    let engine = FakeEngine()
    #expect(h.hold(engine))
    #expect(h.timers.map(\.delay) == [120])
    #expect(h.stopped.isEmpty)
    h.timers[0].work()
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.linger.heldKey == nil)
  }

  @Test func expiredHoldIsNeverReusedEvenBeforeItsTimerRuns() throws {
    let h = try Harness(warmSeconds: 30)
    let engine = FakeEngine()
    h.hold(engine)
    // The timer is stalled; the deadline set at the hold still decides.
    h.clock += 29
    #expect(h.linger.take(matching: Self.headset)?.engine === engine)
    h.hold(engine)
    h.clock += 30
    #expect(h.linger.take(matching: Self.headset) == nil)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
  }

  @Test func offChosenWhileStoppingMeansNoHold() throws {
    let h = try Harness(warmSeconds: 300)
    h.defaults.set(0, forKey: DictationMicrophoneWarmth.defaultsKey)
    #expect(!h.hold(FakeEngine()))
    #expect(h.timers.isEmpty && h.linger.heldKey == nil)
    // Nothing is observed for a hold that never began.
    h.post(.sleep)
    #expect(h.stopped.isEmpty)
  }

  @Test func settingChangedAfterTheHoldBlocksReuse() throws {
    let h = try Harness(warmSeconds: 300)
    let engine = FakeEngine()
    h.hold(engine)
    h.defaults.set(30, forKey: DictationMicrophoneWarmth.defaultsKey)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.linger.take(matching: Self.headset) == nil)
  }

  @Test func sameMicrophoneReusesTheWarmEngineAndItsTimerNoLongerFires() throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.hold(engine)
    #expect(h.linger.take(matching: Self.headset)?.engine === engine)
    h.timers[0].work()
    h.post(.sleep)
    #expect(h.stopped.isEmpty)
  }

  @Test(arguments: [
    DictationMicrophoneLinger<FakeEngine>.Key(uid: "test-built-in", bound: true),
    DictationMicrophoneLinger<FakeEngine>.Key(uid: "test-headset", bound: false),
  ])
  func differentMicrophoneReleasesAndFallsBackToColdStart(
    next: DictationMicrophoneLinger<FakeEngine>.Key
  ) throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.hold(engine)
    #expect(h.linger.take(matching: next) == nil)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
  }

  @Test func nothingHeldMeansColdStart() throws {
    let h = try Harness()
    #expect(h.linger.take(matching: Self.headset) == nil)
    #expect(h.stopped.isEmpty)
  }

  @Test(arguments: Trigger.allCases)
  func eachSystemTriggerReleasesBeforeThePostReturns(trigger: Trigger) throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.hold(engine)
    h.post(trigger)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.linger.heldKey == nil)
  }

  @Test func noHoldBeginsWhileAMeetingHasTheMicrophone() throws {
    let h = try Harness()
    h.post(.meetingStarted)
    #expect(!h.hold(FakeEngine()))
    h.meeting = false
    #expect(h.hold(FakeEngine()))
  }

  @Test func deadlineCountsFromTheSwapEvenWhenSetupIsSlow() throws {
    let h = try Harness(warmSeconds: 30)
    let engine = FakeEngine()
    #expect(h.hold(engine) {
      h.clock += 10
      return true
    })
    #expect(h.timers.map(\.delay) == [20])
    h.clock += 20
    #expect(h.linger.take(matching: Self.headset) == nil)
    #expect(h.stopped.count == 1)
  }

  @Test(arguments: Trigger.allCases)
  func releaseEventDuringTheSwapCancelsTheHold(trigger: Trigger) throws {
    let h = try Harness()
    #expect(!h.hold(FakeEngine()) {
      h.post(trigger)
      return true
    })
    #expect(h.linger.heldKey == nil && h.timers.isEmpty)
  }

  @Test func offChosenDuringTheSwapCancelsTheHold() throws {
    let h = try Harness()
    #expect(!h.hold(FakeEngine()) {
      h.defaults.set(0, forKey: DictationMicrophoneWarmth.defaultsKey)
      return true
    })
  }

  @Test func failedSwapHoldsNothing() throws {
    let h = try Harness()
    #expect(!h.hold(FakeEngine()) { false })
    h.post(.sleep)
    #expect(h.stopped.isEmpty && h.linger.heldKey == nil)
  }

  @Test func expiryDuringReusePreparationSendsTheStartCold() throws {
    let h = try Harness(warmSeconds: 30)
    let engine = FakeEngine()
    h.hold(engine)
    // The next start saw the matching hold and is opening its file while the timer fires.
    #expect(h.linger.heldKey == Self.headset)
    h.clock += 30
    h.timers[0].work()
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.linger.take(matching: Self.headset) == nil)
  }

  @Test func routeChangeReleasesOnlyTheHeldEngine() throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.hold(engine)
    #expect(h.linger.release(ifHolding: FakeEngine()) == false)
    #expect(h.stopped.isEmpty)
    #expect(h.linger.release(ifHolding: engine))
    #expect(h.stopped.count == 1)
  }

  @Test(arguments: DictationMicrophoneLinger<FakeEngine>.settingsKeys)
  func microphoneSettingChangeReleasesButOtherDefaultsDoNot(key: String) throws {
    let h = try Harness()
    h.hold(FakeEngine())
    h.defaults.set("unrelated", forKey: "test.unrelated")
    #expect(h.stopped.isEmpty)
    h.defaults.set(key == DictationMicrophoneWarmth.defaultsKey ? 30 : true, forKey: key)
    #expect(h.stopped.count == 1)
  }

  @Test func reorderedPrioritiesOfTheSameSizeRelease() throws {
    let h = try Harness()
    h.defaults.set(Data("[\"test-a\",\"test-b\"]".utf8), forKey: "audio.input.priorities")
    h.hold(FakeEngine())
    h.defaults.set(Data("[\"test-b\",\"test-a\"]".utf8), forKey: "audio.input.priorities")
    #expect(h.stopped.count == 1)
  }

  @Test func releasedEngineStopsOnceAndObserversAreGone() throws {
    let h = try Harness()
    let first = FakeEngine()
    let second = FakeEngine()
    h.hold(first)
    h.hold(second)
    #expect(h.stopped.count == 1 && h.stopped.first === first)
    h.timers[0].work()
    #expect(h.stopped.count == 1)
    h.post(.sleep)
    h.post(.appQuit)
    #expect(h.stopped.count == 2 && h.stopped.last === second)
  }

  @Test func warmthReadsOffUnlessAnOfferedTime() throws {
    let defaults = try #require(UserDefaults(suiteName: "ww-test-\(UUID().uuidString)"))
    #expect(DictationMicrophoneWarmth.current(defaults: defaults) == .off)
    defaults.set(120, forKey: DictationMicrophoneWarmth.defaultsKey)
    #expect(DictationMicrophoneWarmth.current(defaults: defaults) == .twoMinutes)
    defaults.set(45, forKey: DictationMicrophoneWarmth.defaultsKey)
    #expect(DictationMicrophoneWarmth.current(defaults: defaults) == .off)
  }

  @Test func nothingOfTheFeatureIsBuiltWhileOff() throws {
    let defaults = try #require(UserDefaults(suiteName: "ww-test-\(UUID().uuidString)"))
    #expect(DictationMicrophoneWarmth.current(defaults: defaults) == .off)
    #expect(AudioRecorder().hasWarmMicrophoneLinger == false)
    // A meeting claim with no linger alive only sets the flag.
    MeetingMicrophoneClaim.set(true)
    #expect(MeetingMicrophoneClaim.isActive)
    MeetingMicrophoneClaim.set(false)
  }

  @Test func warmthStaysOnEachMac() {
    #expect(SettingsSyncRegistry.excluded[DictationMicrophoneWarmth.defaultsKey] != nil)
  }
}
