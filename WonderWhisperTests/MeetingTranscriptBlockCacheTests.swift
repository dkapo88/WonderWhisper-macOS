import Foundation
import Testing
@testable import WonderWhisper

/// The meeting page and companion regroup a transcript only when it, or who is who, changes.
@MainActor
struct MeetingTranscriptBlockCacheTests {
  private static func token(_ text: String, at start: TimeInterval, source: MeetingAudioSource = .microphone)
    -> MeetingTranscriptToken {
    MeetingTranscriptToken(source: source, startTime: start, endTime: start + 0.4, text: text)
  }

  private static func session(_ tokens: [MeetingTranscriptToken], names: [String: String] = [:])
    -> MeetingSession {
    MeetingSession(
      title: "Sync",
      startedAt: Date(timeIntervalSince1970: 0),
      status: .completed,
      transcriptTokens: tokens,
      speakerNames: names
    )
  }

  private static let tokens = [
    token("Hello ", at: 0), token("there.", at: 0.5),
    token("Hi ", at: 4, source: .systemAudio), token("back.", at: 4.5, source: .systemAudio)
  ]

  @Test func blocksMatchTheFormatterAndAreReusedUntilSomethingChanges() {
    let cache = MeetingTranscriptBlockCache()
    let session = Self.session(Self.tokens)
    let speakers = cache.speakerDirectory(for: session, userName: "Dana")

    let first = cache.blocks(sessionID: session.id, tokens: session.transcriptTokens, speakers: speakers)
    #expect(first == MeetingTranscriptFormatter.blocks(tokens: session.transcriptTokens, speakers: speakers))
    #expect(cache.blockComputations == 1)

    // Re-renders with the same session (a preview, a focus change) reuse the blocks.
    for _ in 0..<5 {
      let again = cache.blocks(
        sessionID: session.id,
        tokens: session.transcriptTokens,
        speakers: cache.speakerDirectory(for: session, userName: "Dana")
      )
      #expect(again == first)
    }
    #expect(cache.blockComputations == 1)
  }

  @Test func aNewTokenAnEditOfTheSameLengthAndARenameEachRecompute() {
    let cache = MeetingTranscriptBlockCache()
    var session = Self.session(Self.tokens)
    _ = cache.blocks(
      sessionID: session.id, tokens: session.transcriptTokens,
      speakers: cache.speakerDirectory(for: session, userName: "Dana")
    )

    session.transcriptTokens.append(Self.token(" More.", at: 5, source: .systemAudio))
    let grown = cache.blocks(
      sessionID: session.id, tokens: session.transcriptTokens,
      speakers: cache.speakerDirectory(for: session, userName: "Dana")
    )
    #expect(cache.blockComputations == 2)
    #expect(grown.last?.text == "Hi back. More.")

    // A vocabulary correction keeps the token count but changes the text.
    session.transcriptTokens[0] = Self.token("Hullo ", at: 0)
    let corrected = cache.blocks(
      sessionID: session.id, tokens: session.transcriptTokens,
      speakers: cache.speakerDirectory(for: session, userName: "Dana")
    )
    #expect(cache.blockComputations == 3)
    #expect(corrected.first?.text == "Hullo there.")

    let remote = MeetingSpeakerKey(token: Self.tokens[2]).rawValue
    session.speakerNames = [remote: "Priya"]
    let renamed = cache.blocks(
      sessionID: session.id, tokens: session.transcriptTokens,
      speakers: cache.speakerDirectory(for: session, userName: "Dana")
    )
    #expect(cache.blockComputations == 4)
    #expect(renamed.last?.displayName == "Priya")
  }

  @Test func anotherSessionWithTheSameTokensRecomputes() {
    let cache = MeetingTranscriptBlockCache()
    let first = Self.session(Self.tokens)
    let second = Self.session(Self.tokens)
    _ = cache.blocks(
      sessionID: first.id, tokens: first.transcriptTokens,
      speakers: cache.speakerDirectory(for: first, userName: nil)
    )
    _ = cache.blocks(
      sessionID: second.id, tokens: second.transcriptTokens,
      speakers: cache.speakerDirectory(for: second, userName: nil)
    )
    #expect(cache.blockComputations == 2)
  }

  @Test func theSpeakerDirectoryFollowsYourNameAndAttendees() {
    let cache = MeetingTranscriptBlockCache()
    var session = Self.session(Self.tokens)
    let dana = cache.speakerDirectory(for: session, userName: "Dana")
    #expect(dana == MeetingSpeakerDirectory(session: session, userName: "Dana"))
    #expect(cache.speakerDirectory(for: session, userName: "Sam").name(for: .microphone) == "Sam")
    session.attendees = ["Priya"]
    #expect(
      cache.speakerDirectory(for: session, userName: "Sam")
        == MeetingSpeakerDirectory(session: session, userName: "Sam")
    )
  }
}
