import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import WonderWhisper

/// Screen context comes in two tiers (quick local terms, then refined ones), can really be
/// cancelled, is reused for the same window for a few seconds, and only falls back to a
/// synthetic copy when Accessibility cannot read the selection. Nothing here captures the
/// screen or talks to another app: the stages are stand-ins.
struct ScreenContextTwoTierTests {
  private typealias Terms = ScreenContextPreprocessingResult

  /// Collects values from callbacks on any thread.
  final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []
    var values: [Value] { lock.withLock { stored } }
    func add(_ value: Value) { lock.withLock { stored.append(value) } }
  }

  final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
  }

  private static let ocrText =
    "Tamsin Okafor is testing OpenRouter Voice with Soniox V6 in WonderWhisper."

  // MARK: - Two tiers

  /// The local terms are handed over before the refinement starts, and the refined terms are
  /// what the call returns.
  @Test func localTermsArePublishedBeforeTheRefinedOnesReturn() async throws {
    let published = Box<Terms>()
    let localSeenByRefiner = Box<Bool>()
    let preprocessor = ScreenContextPreprocessor(
      correctionHints: [],
      refiner: { _, _ in
        // By the time the slow pass runs, the quick terms have already been published.
        localSeenByRefiner.add(!published.values.isEmpty)
        return ["Tamsin Okafor", "Quarterly Roadmap"]
      }
    )

    let result = try #require(
      await preprocessor.preprocess(ocrText: Self.ocrText, onLocalTerms: { published.add($0) })
    )

    let local = try #require(published.values.first)
    #expect(published.values.count == 1)
    #expect(local.method == .localKeywords)
    #expect(!local.terms.isEmpty)
    #expect(localSeenByRefiner.values == [true])
    #expect(result.method == .appleIntelligence)
    #expect(result.terms.contains("Tamsin Okafor"))
  }

  /// When the refinement has nothing to add (or the model is unavailable), the local terms
  /// are the result: the same ones that were published.
  @Test func withoutARefinementTheLocalTermsAreTheResult() async throws {
    for refined in [nil, []] as [[String]?] {
      let published = Box<Terms>()
      let preprocessor = ScreenContextPreprocessor(correctionHints: [], refiner: { _, _ in refined })
      let result = try #require(
        await preprocessor.preprocess(ocrText: Self.ocrText, onLocalTerms: { published.add($0) })
      )
      #expect(result.method == .localKeywords)
      #expect(published.values == [result])
    }

    let off = ScreenContextPreprocessor(useAppleIntelligence: false, correctionHints: [])
    let published = Box<Terms>()
    let result = try #require(
      await off.preprocess(ocrText: Self.ocrText, onLocalTerms: { published.add($0) })
    )
    #expect(result.method == .localKeywords)
    #expect(published.values == [result])
  }

  @Test func emptyTextPublishesAndReturnsNothing() async {
    let published = Box<Terms>()
    let preprocessor = ScreenContextPreprocessor(correctionHints: [], refiner: { _, _ in ["x"] })
    let result = await preprocessor.preprocess(ocrText: "  \n ", onLocalTerms: { published.add($0) })
    #expect(result == nil)
    #expect(published.values.isEmpty)
  }

  /// A cancelled capture does not start the refinement at all; the local terms still stand.
  @Test func aCancelledTaskSkipsTheRefinement() async throws {
    let refinerRan = Flag()
    let published = Box<Terms>()
    let preprocessor = ScreenContextPreprocessor(
      correctionHints: [],
      refiner: { _, _ in
        refinerRan.set()
        return ["Refined"]
      }
    )
    let task = Task { () -> Terms? in
      withUnsafeCurrentTask { $0?.cancel() }
      return await preprocessor.preprocess(ocrText: Self.ocrText, onLocalTerms: { published.add($0) })
    }
    let result = try #require(await task.value)
    #expect(result.method == .localKeywords)
    #expect(published.values == [result])
    #expect(!refinerRan.isSet)
  }

  // MARK: - The capture pipeline and its cancellation

  @Test func thePipelineRunsCaptureThenRecognitionThenTerms() async {
    let order = Box<String>()
    let published = Box<Terms>()
    let local = Terms(terms: ["Tamsin"], method: .localKeywords)
    let refined = Terms(terms: ["Tamsin Okafor"], method: .appleIntelligence)

    let result = await ScreenContextService.screenContextTerms(
      capture: { () -> Int? in
        order.add("capture")
        return 7
      },
      recognize: { image in
        order.add("recognize \(image)")
        return "Tamsin Okafor"
      },
      preprocess: { text, onLocalTerms in
        order.add("preprocess \(text)")
        onLocalTerms(local)
        return refined
      },
      onLocalTerms: { published.add($0) }
    )

    #expect(order.values == ["capture", "recognize 7", "preprocess Tamsin Okafor"])
    #expect(published.values == [local])
    #expect(result == refined)
  }

  @Test func thePipelineStopsWhenAStageFindsNothing() async {
    let order = Box<String>()
    let noImage = await ScreenContextService.screenContextTerms(
      capture: { () -> Int? in nil },
      recognize: { _ in
        order.add("recognize")
        return "text"
      },
      preprocess: { _, _ in
        order.add("preprocess")
        return nil
      },
      onLocalTerms: { _ in }
    )
    #expect(noImage == nil)

    let noText = await ScreenContextService.screenContextTerms(
      capture: { () -> Int? in 1 },
      recognize: { _ in "   " },
      preprocess: { _, _ in
        order.add("preprocess")
        return Terms(terms: ["x"], method: .localKeywords)
      },
      onLocalTerms: { _ in }
    )
    #expect(noText == nil)
    #expect(order.values.isEmpty)
  }

  /// Cancelling the caller cancels the work itself: the stage in progress sees the
  /// cancellation and the later stages never start.
  @Test func cancellingTheCallerStopsTheCaptureInProgress() async {
    let started = DictationReplayHarness.Gate()
    let sawCancellation = Flag()
    let laterStageRan = Flag()

    let caller = Task { () -> Terms? in
      await ScreenContextService.runCancellable {
        await ScreenContextService.screenContextTerms(
          capture: { () -> Int? in
            started.open()
            // A capture that takes "forever" unless it is cancelled.
            do {
              try await Task.sleep(nanoseconds: 20_000_000_000)
            } catch {
              sawCancellation.set()
            }
            return 1
          },
          recognize: { _ in
            laterStageRan.set()
            return "text"
          },
          preprocess: { _, _ in
            laterStageRan.set()
            return Terms(terms: ["x"], method: .localKeywords)
          },
          onLocalTerms: { _ in }
        )
      }
    }

    await started.wait()
    let cancelledAt = DictationClock.now()
    caller.cancel()
    let result = await caller.value

    #expect(result == nil)
    #expect(sawCancellation.isSet)
    #expect(!laterStageRan.isSet)
    #expect(DictationClock.now() - cancelledAt < 5)
  }

  @Test func withoutACancelTheWorkRunsToItsResult() async {
    let value = await ScreenContextService.runCancellable { () -> Int in
      try? await Task.sleep(nanoseconds: 5_000_000)
      return Task.isCancelled ? -1 : 42
    }
    #expect(value == 42)
  }

  // MARK: - Reuse for the same window

  private static func key(
    pid: pid_t = 501, window: Int = 12, title: String? = "Roadmap", x: CGFloat = 10
  ) -> ScreenContextWindowKey {
    ScreenContextWindowKey(
      processIdentifier: pid, windowNumber: window, title: title,
      bounds: CGRect(x: x, y: 20, width: 800, height: 600)
    )
  }

  @Test func termsAreReusedForTheSameWindowForAShortWhile() {
    let clock = Clock()
    let cache = ScreenContextTermsCache(lifetime: 15, clock: { clock.now })
    let terms = Terms(terms: ["Tamsin"], method: .appleIntelligence)
    #expect(cache.result(for: Self.key()) == nil)

    cache.store(terms, for: Self.key())
    clock.advance(14)
    #expect(cache.result(for: Self.key()) == terms)
    clock.advance(1)
    #expect(cache.result(for: Self.key()) == nil)
  }

  @Test func anyChangeOfWindowTitleOrPlaceInvalidatesTheTerms() {
    let terms = Terms(terms: ["Tamsin"], method: .localKeywords)
    let changed: [ScreenContextWindowKey] = [
      Self.key(pid: 502), Self.key(window: 13), Self.key(title: "Inbox"), Self.key(title: nil),
      Self.key(x: 11)
    ]
    for other in changed {
      let cache = ScreenContextTermsCache()
      cache.store(terms, for: Self.key())
      #expect(cache.result(for: other) == nil)
      // Coming back to the first window does not bring the old terms back either.
      #expect(cache.result(for: Self.key()) == nil)
    }
  }

  @Test func theWindowKeyIsTheAppsFrontmostOrdinaryWindow() {
    func window(pid: Int, number: Int, layer: Int, title: String?, x: Int) -> [String: Any] {
      var entry: [String: Any] = [
        kCGWindowOwnerPID as String: NSNumber(value: pid),
        kCGWindowNumber as String: NSNumber(value: number),
        kCGWindowLayer as String: NSNumber(value: layer),
        kCGWindowBounds as String: ["X": x, "Y": 40, "Width": 900, "Height": 700] as NSDictionary
      ]
      if let title { entry[kCGWindowName as String] = title }
      return entry
    }
    // Front to back, as the window server lists them.
    let windows = [
      window(pid: 77, number: 1, layer: 0, title: "Another app", x: 0),
      window(pid: 501, number: 2, layer: 25, title: "A status item", x: 0),
      window(pid: 501, number: 3, layer: 0, title: "Roadmap", x: 120),
      window(pid: 501, number: 4, layer: 0, title: "Older window", x: 300)
    ]

    let key = ScreenContextWindowKey.frontmost(in: windows, processIdentifier: 501)
    #expect(key == ScreenContextWindowKey(
      processIdentifier: 501, windowNumber: 3, title: "Roadmap",
      bounds: CGRect(x: 120, y: 40, width: 900, height: 700)
    ))
    #expect(ScreenContextWindowKey.frontmost(in: windows, processIdentifier: 999) == nil)
    // A window whose title cannot be read still has a key (its number and place).
    let untitled = [window(pid: 501, number: 9, layer: 0, title: nil, x: 5)]
    #expect(ScreenContextWindowKey.frontmost(in: untitled, processIdentifier: 501)?.title == nil)
    #expect(ScreenContextWindowKey.frontmost(in: untitled, processIdentifier: 501)?.windowNumber == 9)
  }

  // MARK: - The copy fallback

  /// The synthetic Command-C (most of a second, and it borrows the clipboard) is only for an
  /// app whose selection Accessibility cannot read. "Nothing is selected" is an answer.
  @Test func theCopyFallbackRunsOnlyWhenAccessibilityCannotReadTheSelection() {
    // AX reported the selection range: empty means nothing is selected.
    #expect(!ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .success, selectedRange: .success, rangeLength: 0
    ))
    #expect(!ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .noValue, selectedRange: .success, rangeLength: 0
    ))
    // A non-empty range whose text could not be read: there is a selection to copy.
    #expect(ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .noValue, selectedRange: .success, rangeLength: 14
    ))
    // No range, but selected text answered (with an empty string): nothing is selected.
    #expect(!ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .success, selectedRange: .attributeUnsupported, rangeLength: nil
    ))
    // The app exposes neither attribute: Accessibility cannot read it at all.
    #expect(ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .attributeUnsupported, selectedRange: .attributeUnsupported, rangeLength: nil
    ))
    #expect(ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .cannotComplete, selectedRange: .noValue, rangeLength: nil
    ))
    // Accessibility is off or the call was malformed: copying would not help.
    #expect(!ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .apiDisabled, selectedRange: .apiDisabled, rangeLength: nil
    ))
    #expect(!ScreenContextService.selectionNeedsCopyFallback(
      selectedText: .attributeUnsupported, selectedRange: .invalidUIElement, rangeLength: nil
    ))
  }

  @Test func onlySomeAccessibilityErrorsMeanTheValueCannotBeRead() {
    let cannotRead: [AXError] = [
      .attributeUnsupported, .parameterizedAttributeUnsupported, .noValue, .notImplemented,
      .cannotComplete, .failure
    ]
    for error in cannotRead { #expect(ScreenContextService.axCannotRead(error)) }
    let answers: [AXError] = [
      .success, .apiDisabled, .illegalArgument, .invalidUIElement, .invalidUIElementObserver,
      .actionUnsupported, .notificationUnsupported, .notEnoughPrecision
    ]
    for error in answers { #expect(!ScreenContextService.axCannotRead(error)) }
  }
}
