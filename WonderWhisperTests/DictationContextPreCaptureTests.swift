import Foundation
import Testing
@testable import WonderWhisper

/// What a dictation gathers while the user is still talking, so the stop path does not: the
/// selection and the focused field (read once, whatever the Screen Context setting), the paste
/// preparation, and the capture-stopped callback that no longer holds transcription up. Also
/// the pushed state changes. Replayed through the real `DictationController` with stand-ins.
@Suite(.serialized)
struct DictationContextPreCaptureTests {
  private typealias Harness = DictationReplayHarness

  private typealias Flag = DictationReplayHarness.Flag

  /// Polls `condition` until it holds; fails the test if it never does.
  private static func wait(
    _ what: String, timeout: TimeInterval = 20, until condition: () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      try await Task.sleep(nanoseconds: 2_000_000)
    }
    try #require(condition(), "timed out waiting for \(what)")
  }

  // MARK: - Selection and focused field

  /// Screen Context is off, and the selection is still read when recording starts: by the
  /// time the user stops, it is already there and nothing is read again.
  @Test func theSelectionIsReadAtRecordingStartWithScreenContextOff() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Rewritten."
    script.screen.enabled = false
    script.screen.selectedText = "the roadmap paragraph"
    script.screen.activeTextField = "Draft reply"
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    await harness.startRecording()
    #expect(await harness.controller.currentState() == .recording)
    let readsWhileRecording = harness.screen.textReads
    // With a selection, the focused field is not read at all.
    #expect(readsWhileRecording.selected == 1 && readsWhileRecording.field == 0)

    await harness.controller.finish(userPrompt: "")

    let reads = harness.screen.textReads
    #expect(reads.selected == 1 && reads.field == 0)
    let prompt = try #require(harness.chat.userMessages.first?.first)
    #expect(prompt.contains("<SELECTED_TEXT>\nthe roadmap paragraph\n</SELECTED_TEXT>"))
    #expect(!prompt.contains("<ACTIVE_TEXT_FIELD>"))
    let timings = try #require(harness.reports.stageTimings.last)
    #expect(timings.screenContextState == .disabled)
    #expect(harness.screen.captureCount == 0)
  }

  /// "Read, and nothing was there" is a result. The stop path must not treat it as "not read
  /// yet" and go back to Accessibility (or the copy fallback) after the transcript arrives.
  @Test func aReadThatFoundNothingIsNotRepeatedAfterTranscription() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    let run = await harness.dictate()

    // One read of each, both at the start. A second read at the stop would show here.
    let reads = harness.screen.textReads
    #expect(reads.selected == 1 && reads.field == 1)
    let prompt = try #require(harness.chat.userMessages.first?.first)
    #expect(!prompt.contains("<SELECTED_TEXT>"))
    #expect(!prompt.contains("<ACTIVE_TEXT_FIELD>"))
    #expect(run.inserted == ["Hello world. "])

    // The next dictation reads again, once, at its own start.
    await harness.dictate()
    let readsAfterSecond = harness.screen.textReads
    #expect(readsAfterSecond.selected == 2 && readsAfterSecond.field == 2)
  }

  /// A stop that arrives while the start read is still running waits for that one read. It
  /// does not start a second one, and it does not go on without the selection.
  @Test func aReadStillRunningAtTheStopIsWaitedForNotRepeated() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Rewritten."
    script.screen.selectedText = "the roadmap paragraph"
    // The read cannot return until this opens, so the stop is sure to arrive while it runs.
    let readGate = Harness.BlockingGate()
    script.screen.selectedTextGate = readGate
    let harness = try await Harness.make(script, pace: .real)
    defer {
      readGate.open()
      harness.cleanUp()
    }

    let dictation = Task { await harness.dictate(waitForStartRead: false) }
    try await Task.sleep(nanoseconds: 150_000_000)
    // The pipeline is held by the read: nothing went to the cleanup model, nothing was pasted.
    #expect(harness.chat.userMessages.isEmpty)
    #expect(harness.inserter.inserted.isEmpty)

    readGate.open()
    let run = await dictation.value

    // A second read would have waited at the same gate and counted here.
    let reads = harness.screen.textReads
    #expect(reads.selected == 1 && reads.field == 0)
    let prompt = try #require(harness.chat.userMessages.first?.first)
    #expect(prompt.contains("<SELECTED_TEXT>\nthe roadmap paragraph\n</SELECTED_TEXT>"))
    #expect(run.inserted == ["Rewritten. "])
  }

  /// Escape while the start read is still running cancels that read. The real read checks for
  /// this before it clears the clipboard or sends Command-C, so a cancelled dictation never
  /// borrows the clipboard of whatever app is in front by then.
  @Test func cancellingTheRecordingCancelsTheSelectionReadStillRunning() async throws {
    var script = Harness.Script()
    script.screen.selectedText = "the roadmap paragraph"
    let readGate = Harness.BlockingGate()
    script.screen.selectedTextGate = readGate
    let harness = try await Harness.make(script, pace: .real)
    defer {
      readGate.open()
      harness.cleanUp()
    }

    await harness.startRecording(waitForStartRead: false)
    try await Self.wait("the selection read to begin") { harness.screen.selectionReadsBegun == 1 }
    await harness.controller.cancel()
    #expect(await harness.controller.currentState() == .idle)

    // Only now is the read let through to where it would touch the clipboard.
    readGate.open()
    try await Self.wait("the selection read to return") { harness.screen.textReads.selected == 1 }
    #expect(harness.screen.cancelledSelectionReads == 1)
    // The focused field is not read after the cancel either.
    #expect(harness.screen.textReads.field == 0)
    #expect(harness.inserter.inserted.isEmpty)
  }

  /// A read that was still queued when its dictation was cancelled reads nothing at all.
  @Test func aReadCancelledBeforeItBeganReadsNothing() async {
    var screen = Harness.Screen()
    screen.selectedText = "picked words"
    screen.activeTextField = "Draft"
    let standIn = Harness.ScreenContext(screen: screen, pace: .real, delays: Harness.StageDelays())
    let begin = Harness.Gate()

    let read = Task.detached { () -> DictationTextContext in
      await begin.wait()
      return DictationController.readTextContext(from: standIn, selection: true, field: true)
    }
    read.cancel()
    begin.open()

    #expect(await read.value == DictationTextContext())
    #expect(standIn.selectionReadsBegun == 0)
    #expect(standIn.textReads.selected == 0 && standIn.textReads.field == 0)
  }

  /// One pass: the selection, then the focused field unless something is selected.
  @Test func oneReadCoversTheSelectionThenTheFieldUnlessSomethingIsSelected() {
    func standIn(selected: String?, field: String?) -> Harness.ScreenContext {
      var screen = Harness.Screen()
      screen.selectedText = selected
      screen.activeTextField = field
      screen.activeTextFieldCursor = field == nil ? nil : 3
      return Harness.ScreenContext(screen: screen, pace: .real, delays: Harness.StageDelays())
    }
    let draft = ActiveTextFieldContext(text: "Draft", cursorLocation: 3)

    let withSelection = standIn(selected: "  picked words \n", field: "Draft")
    #expect(
      DictationController.readTextContext(from: withSelection, selection: true, field: true)
        == DictationTextContext(selectedText: "picked words", activeTextField: nil)
    )
    #expect(withSelection.textReads.selected == 1 && withSelection.textReads.field == 0)

    // A selection of only spaces is no selection, so the field is read.
    let blankSelection = standIn(selected: "   ", field: "Draft")
    #expect(
      DictationController.readTextContext(from: blankSelection, selection: true, field: true)
        == DictationTextContext(selectedText: nil, activeTextField: draft)
    )

    // Each setting switches its own read off.
    let selectionOff = standIn(selected: "picked words", field: "Draft")
    #expect(
      DictationController.readTextContext(from: selectionOff, selection: false, field: true)
        == DictationTextContext(selectedText: nil, activeTextField: draft)
    )
    #expect(selectionOff.textReads.selected == 0 && selectionOff.textReads.field == 1)

    let bothOff = standIn(selected: "picked words", field: "Draft")
    #expect(
      DictationController.readTextContext(from: bothOff, selection: false, field: false)
        == DictationTextContext()
    )
    #expect(bothOff.textReads.selected == 0 && bothOff.textReads.field == 0)

    let emptyField = standIn(selected: nil, field: "")
    #expect(
      DictationController.readTextContext(from: emptyField, selection: true, field: true)
        == DictationTextContext()
    )
  }

  /// A long focused field reaches the cleanup prompt as a window around its cursor, while the
  /// caller of a transcription-only stop still gets the whole field.
  @Test func aLongFocusedFieldIsCutAroundItsCursorForThePromptOnly() async throws {
    let field = (0..<4_000).map { String(format: "%04d", $0) }.joined(separator: "|")
    var script = Harness.Script()
    script.llmAnswer = "Rewritten."
    script.screen.activeTextField = field
    // Right after "|2000|".
    script.screen.activeTextFieldCursor = 10_005
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    await harness.dictate()

    let prompt = try #require(harness.chat.userMessages.first?.first)
    #expect(prompt.contains("<ACTIVE_TEXT_FIELD>\n" + PromptBuilder.activeTextFieldEarlierOmitted))
    #expect(prompt.contains(PromptBuilder.activeTextFieldLaterOmitted + "\n</ACTIVE_TEXT_FIELD>"))
    #expect(prompt.contains("|1999|2000|2001|"))
    #expect(!prompt.contains("0000|0001"))
    #expect(prompt.count < 7_000)

    await harness.startRecording()
    let result = try await harness.controller.finishTranscriptionOnly()
    #expect(result?.activeTextField == field)
  }

  // MARK: - Paste preparation

  @Test func thePasteIsPreparedWhileRecordingAndReleasedAfterwards() async throws {
    var script = Harness.Script()
    script.transcript = "plain words"
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    await harness.startRecording()
    try await Self.wait("the paste preparation") { harness.inserter.calls == ["prepare"] }
    #expect(await harness.controller.currentState() == .recording)

    await harness.controller.finish(userPrompt: "")
    #expect(harness.inserter.calls == ["prepare", "insert", "discard"])

    // A cancelled dictation pastes nothing and releases what was prepared for it.
    await harness.startRecording()
    try await Self.wait("the second preparation") { harness.inserter.calls.count == 4 }
    await harness.controller.cancel()
    #expect(harness.inserter.calls == ["prepare", "insert", "discard", "prepare", "discard"])
    #expect(harness.inserter.inserted == ["plain words "])
  }

  /// Escape while the screen is still being read stops that read.
  @Test func cancellingADictationCancelsItsScreenCapture() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    script.screen.enabled = true
    script.screen.terms = ["Quarterly Roadmap"]
    let gate = Harness.Gate()
    script.screen.captureGate = gate
    let harness = try await Harness.make(script, pace: .real)
    defer {
      gate.open()
      harness.cleanUp()
    }

    await harness.startRecording()
    try await Self.wait("the screen capture to start") { harness.screen.captureCount == 1 }
    #expect(harness.screen.cancelledCaptureCount == 0)
    await harness.controller.cancel()
    #expect(harness.screen.cancelledCaptureCount == 1)
    #expect(await harness.controller.currentState() == .idle)
  }

  // MARK: - Capture-stopped callback

  /// The callback used to be awaited before transcription began. Now it runs alongside: the
  /// text is pasted while the callback is still out, `finish` still returns only after it has
  /// come back, and its time is reported without being counted as a stop-to-paste stage.
  @Test func captureStoppedCallbackRunsAlongsideTranscription() async throws {
    var script = Harness.Script()
    script.transcript = "plain words"
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }
    let callbackStarted = Harness.Gate()
    let letCallbackReturn = Harness.Gate()
    let finishReturned = Flag()

    await harness.startRecording()
    let controller = harness.controller
    let stop = Task {
      await controller.finish(
        userPrompt: "",
        onCaptureStopped: {
          callbackStarted.open()
          await letCallbackReturn.wait()
        }
      )
      finishReturned.set()
    }
    defer { letCallbackReturn.open() }

    await callbackStarted.wait()
    try await Self.wait("the paste") { !harness.inserter.inserted.isEmpty }
    #expect(harness.inserter.inserted == ["plain words "])

    // The paste is out; the session is held open only for the callback.
    try await Task.sleep(nanoseconds: 60_000_000)
    #expect(!finishReturned.isSet)
    #expect(await controller.currentState() == .inserting)
    #expect(harness.reports.stageTimings.isEmpty)

    letCallbackReturn.open()
    await stop.value
    #expect(finishReturned.isSet)
    #expect(await controller.currentState() == .idle)

    let timings = try #require(harness.reports.stageTimings.last)
    #expect(timings.outcome == "pasteIssued")
    let callback = try #require(timings.onCaptureStopped)
    #expect(callback >= 0.06)
    // The callback's time is reported, and it is not one of the stages that add up to the paste.
    let stopToPaste = try #require(DictationStageTimings.span(timings.keyUp, timings.pasteIssued))
    let stages = timings.stopToPasteStages.reduce(0) { $0 + ($1 ?? 0) }
    #expect(stages <= stopToPaste + 0.000_001)
    #expect(try #require(timings.unaccounted) > -0.001)
    #expect(timings.logLine().contains("onCaptureStoppedMs="))
  }

  /// A cancel during the release tail never starts the callback.
  @Test func aCancelDuringTheTailNeverRunsTheCallback() async throws {
    var script = Harness.Script()
    script.releaseTail = 30
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }
    let callbackRan = Flag()
    let controller = harness.controller

    await harness.startRecording()
    let stop = Task {
      await controller.finish(userPrompt: "", onCaptureStopped: { callbackRan.set() })
    }
    try await Task.sleep(nanoseconds: 100_000_000)
    await controller.cancel()
    await stop.value

    #expect(!callbackRan.isSet)
    #expect(harness.inserter.inserted.isEmpty)
    #expect(await controller.currentState() == .idle)
  }

  // MARK: - Pushed state

  /// Every state change is pushed in order, and "inserted" comes before the return to idle,
  /// so the recording bar can tell a paste from an empty dictation without polling.
  @Test func stateChangesArePushedInOrderWithInsertedBeforeIdle() async throws {
    var script = Harness.Script()
    script.llmAnswer = "Hello world."
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    let events = await harness.controller.events()
    let collector = Task { () -> [DictationController.Event] in
      var seen: [DictationController.Event] = []
      for await event in events { seen.append(event) }
      return seen
    }

    await harness.dictate()
    // A new subscription ends the first stream, after everything already sent on it.
    let second = await harness.controller.events()
    let seen = await collector.value

    #expect(seen == [
      .state(.idle), .state(.recording), .state(.transcribing), .state(.processing),
      .state(.inserting), .inserted, .state(.idle)
    ])
    // A new subscriber starts from the current state.
    var iterator = second.makeAsyncIterator()
    #expect(await iterator.next() == .state(.idle))
  }

  /// Nothing was pasted, so nothing says it was.
  @Test func anEmptyDictationPushesNoInsertedEvent() async throws {
    var script = Harness.Script()
    script.transcript = "..."
    let harness = try await Harness.make(script, pace: .real)
    defer { harness.cleanUp() }

    let events = await harness.controller.events()
    let collector = Task { () -> [DictationController.Event] in
      var seen: [DictationController.Event] = []
      for await event in events { seen.append(event) }
      return seen
    }

    let run = await harness.dictate()
    _ = await harness.controller.events()
    let seen = await collector.value

    #expect(run.inserted.isEmpty)
    #expect(run.timings?.outcome == "empty")
    #expect(seen == [.state(.idle), .state(.recording), .state(.transcribing), .state(.idle)])
  }
}
