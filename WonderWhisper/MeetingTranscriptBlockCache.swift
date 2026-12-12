import Foundation

/// Remembers one meeting's speaker directory and transcript blocks between renders, so a view
/// that re-renders for something else (a live preview, a webhook status, a focus change) does not
/// regroup every token of an hour-long meeting.
///
/// Entries are keyed by the session, its token count and its speaker directory (names, merges,
/// attendees and "Your name"). The tokens are compared too: an unchanged session shares the same
/// array storage, so that check is O(1), while an edit of the same length (a vocabulary
/// correction) still recomputes.
@MainActor
final class MeetingTranscriptBlockCache {
  private struct DirectoryKey: Equatable {
    let sessionID: UUID
    let tokenCount: Int
    let names: [String: String]
    let merges: [String: String]
    let attendees: [String]
    let userName: String?
  }

  private struct BlocksKey: Equatable {
    let sessionID: UUID
    let tokenCount: Int
    let speakers: MeetingSpeakerDirectory
  }

  private var directoryKey: DirectoryKey?
  private var directoryTokens: [MeetingTranscriptToken] = []
  private var directory: MeetingSpeakerDirectory?

  private var blocksKey: BlocksKey?
  private var blocksTokens: [MeetingTranscriptToken] = []
  private var cachedBlocks: [MeetingTranscriptBlock] = []
  /// How many times the blocks were actually computed; tests read it.
  private(set) var blockComputations = 0

  /// `session.speakerDirectory`, rebuilt only when its inputs change.
  func speakerDirectory(
    for session: MeetingSession,
    userName: String? = MeetingSpeakerDirectory.currentUserName()
  ) -> MeetingSpeakerDirectory {
    let key = DirectoryKey(
      sessionID: session.id,
      tokenCount: session.transcriptTokens.count,
      names: session.speakerNames,
      merges: session.speakerMerges,
      attendees: session.attendees,
      userName: userName
    )
    if let directory, key == directoryKey, session.transcriptTokens == directoryTokens {
      return directory
    }
    let fresh = MeetingSpeakerDirectory(session: session, userName: userName)
    directoryKey = key
    directoryTokens = session.transcriptTokens
    directory = fresh
    return fresh
  }

  /// `MeetingTranscriptFormatter.blocks(tokens:speakers:)`, recomputed only when the session,
  /// its tokens or its speaker directory change.
  func blocks(
    sessionID: UUID,
    tokens: [MeetingTranscriptToken],
    speakers: MeetingSpeakerDirectory
  ) -> [MeetingTranscriptBlock] {
    let key = BlocksKey(sessionID: sessionID, tokenCount: tokens.count, speakers: speakers)
    if key == blocksKey, tokens == blocksTokens {
      return cachedBlocks
    }
    let fresh = MeetingTranscriptFormatter.blocks(tokens: tokens, speakers: speakers)
    blocksKey = key
    blocksTokens = tokens
    cachedBlocks = fresh
    blockComputations += 1
    return fresh
  }
}
