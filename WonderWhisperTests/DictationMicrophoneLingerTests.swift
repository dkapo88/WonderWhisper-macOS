import Foundation
import AppKit
import Testing
@testable import WonderWhisper

/// "Keep microphone warm": the linger with fake engines, private notification centers, isolated
/// defaults and a manual timer. No audio device is opened.
struct DictationMicrophoneLingerTests {
  final class FakeEngine {}

  enum Trigger: CaseIterable {
    case sleep, displaySleep, userSwitch, screenLocked, displayChanged, meetingStarted, appQuit
  }

  final class Harness {
    let queue = DispatchQueue(label: "linger-test")
    let centers = DictationMicrophoneLinger<FakeEngine>.Centers(
      local: NotificationCenter(), workspace: NotificationCenter(), distributed: NotificationCenter()
    )
    let defaults: UserDefaults
    var timers: [(delay: TimeInterval, work: () -> Void)] = []
    var stopped: [FakeEngine] = []
    var linger: DictationMicrophoneLinger<FakeEngine>!

    init() throws {
      defaults = try #require(UserDefaults(suiteName: "ww-test-\(UUID().uuidString)"))
      linger = DictationMicrophoneLinger(
        queue: queue, centers: centers, defaults: defaults,
        schedule: { [unowned self] delay, work in self.timers.append((delay, work)) },
        stop: { [unowned self] engine in self.stopped.append(engine) }
      )
    }

    func onQueue<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    func post(_ trigger: Trigger) {
      switch trigger {
      case .sleep: centers.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
      case .displaySleep: centers.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
      case .userSwitch: centers.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
      case .screenLocked: centers.distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
      case .displayChanged: centers.local.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
      case .meetingStarted: centers.local.post(name: .dictationMicrophoneRelease, object: nil)
      case .appQuit: centers.local.post(name: NSApplication.willTerminateNotification, object: nil)
      }
      queue.sync {}
    }
  }

  static let headset = DictationMicrophoneLinger<FakeEngine>.Key(uid: "test-headset", bound: true)

  @Test func timerEndReleasesAfterTheChosenTime() throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.onQueue { h.linger.hold(engine, key: Self.headset, seconds: 120) }
    #expect(h.timers.map(\.delay) == [120])
    #expect(h.stopped.isEmpty)
    h.onQueue { h.timers[0].work() }
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.onQueue { h.linger.heldKey } == nil)
  }

  @Test func sameMicrophoneReusesTheWarmEngineAndItsTimerNoLongerFires() throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.onQueue { h.linger.hold(engine, key: Self.headset, seconds: 30) }
    let taken = h.onQueue { h.linger.take(matching: Self.headset) }
    #expect(taken === engine)
    h.onQueue { h.timers[0].work() }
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
    h.onQueue { h.linger.hold(engine, key: Self.headset, seconds: 30) }
    #expect(h.onQueue { h.linger.take(matching: next) } == nil)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
  }

  @Test func nothingHeldMeansColdStart() throws {
    let h = try Harness()
    #expect(h.onQueue { h.linger.take(matching: Self.headset) } == nil)
    #expect(h.stopped.isEmpty)
  }

  @Test(arguments: Trigger.allCases)
  func eachSystemTriggerReleasesImmediately(trigger: Trigger) throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.onQueue { h.linger.hold(engine, key: Self.headset, seconds: 300) }
    h.post(trigger)
    #expect(h.stopped.count == 1 && h.stopped.first === engine)
    #expect(h.onQueue { h.linger.heldKey } == nil)
  }

  @Test func routeChangeReleasesOnlyTheHeldEngine() throws {
    let h = try Harness()
    let engine = FakeEngine()
    h.onQueue { h.linger.hold(engine, key: Self.headset, seconds: 30) }
    #expect(h.onQueue { h.linger.release(ifHolding: FakeEngine()) } == false)
    #expect(h.stopped.isEmpty)
    #expect(h.onQueue { h.linger.release(ifHolding: engine) })
    #expect(h.stopped.count == 1)
  }

  @Test(arguments: DictationMicrophoneLinger<FakeEngine>.settingsKeys)
  func microphoneSettingChangeReleasesButOtherDefaultsDoNot(key: String) throws {
    let h = try Harness()
    h.onQueue { h.linger.hold(FakeEngine(), key: Self.headset, seconds: 30) }
    h.defaults.set("unrelated", forKey: "test.unrelated")
    h.queue.sync {}
    #expect(h.stopped.isEmpty)
    h.defaults.set(true, forKey: key)
    h.queue.sync {}
    #expect(h.stopped.count == 1)
  }

  @Test func reorderedPrioritiesOfTheSameSizeRelease() throws {
    let h = try Harness()
    h.defaults.set(Data("[\"test-a\",\"test-b\"]".utf8), forKey: "audio.input.priorities")
    h.onQueue { h.linger.hold(FakeEngine(), key: Self.headset, seconds: 30) }
    h.defaults.set(Data("[\"test-b\",\"test-a\"]".utf8), forKey: "audio.input.priorities")
    h.queue.sync {}
    #expect(h.stopped.count == 1)
  }

  @Test func releasedEngineStopsOnceAndObserversAreGone() throws {
    let h = try Harness()
    let first = FakeEngine()
    let second = FakeEngine()
    h.onQueue { h.linger.hold(first, key: Self.headset, seconds: 30) }
    h.onQueue { h.linger.hold(second, key: Self.headset, seconds: 30) }
    #expect(h.stopped.count == 1 && h.stopped.first === first)
    h.onQueue { h.timers[0].work() }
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

  @Test func warmthStaysOnEachMac() {
    #expect(SettingsSyncRegistry.excluded[DictationMicrophoneWarmth.defaultsKey] != nil)
  }
}
