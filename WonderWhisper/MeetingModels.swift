import Foundation

enum MeetingAudioSource: String, Codable, CaseIterable, Hashable, Sendable {
  case microphone
  case systemAudio
  case mixed

  static let captureSources: Set<Self> = [.microphone, .systemAudio]

  var displayName: String {
    switch self {
    case .microphone: return "Microphone"
    case .systemAudio: return "System audio"
    case .mixed: return "Meeting"
    }
  }

  var filenamePrefix: String {
    switch self {
    case .microphone: return "microphone"
    case .systemAudio: return "system"
    case .mixed: return "mixed"
    }
  }
}

enum MeetingTranscriptionEngine: String, Codable, CaseIterable, Identifiable, Sendable {
  case parakeet
  /// The retired single-stream Soniox beta. It still decodes for older sessions and synced
  /// settings, but new meetings run it as `.sonioxSeparate` (see `normalized`).
  case soniox
  case sonioxSeparate = "soniox-separate"
  case xaiGrok = "xai-grok"

  /// The engines offered in Settings.
  static let selectableCases: [Self] = [.parakeet, .sonioxSeparate, .xaiGrok]

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .parakeet: return "Parakeet Unified (On-device)"
    case .soniox: return "Soniox V6 (Single stream, retired)"
    case .sonioxSeparate: return "Soniox V6 (Cloud)"
    case .xaiGrok: return "Grok Voice Transcribe 2.0 (Cloud)"
    }
  }

  var recordingLabel: String {
    switch self {
    case .parakeet: return "local Parakeet"
    case .soniox, .sonioxSeparate: return "Soniox V6"
    case .xaiGrok: return "Grok Voice Transcribe"
    }
  }

  var detail: String {
    switch self {
    case .parakeet:
      return "Private and free. Voices on the call are told apart on this Mac after the meeting."
    case .soniox, .sonioxSeparate:
      return "Your microphone and the call stream separately; voices on the call are told apart live."
    case .xaiGrok:
      return "One two-channel stream for your microphone and the call; voices on the call are told "
        + "apart live."
    }
  }

  var usesSoniox: Bool {
    self == .soniox || self == .sonioxSeparate
  }

  var usesXAI: Bool {
    self == .xaiGrok
  }

  /// The engine a new meeting actually runs.
  var normalized: Self {
    self == .soniox ? .sonioxSeparate : self
  }

  static func selected(defaults: UserDefaults = AppConfig.defaults) -> Self {
    guard let stored = defaults.string(forKey: "meeting.transcription.engine"),
          let value = Self(rawValue: stored) else {
      return .parakeet
    }
    return value.normalized
  }
}

struct MeetingTranscriptToken: Codable, Identifiable, Equatable, Sendable {
  let id: UUID
  let source: MeetingAudioSource
  let startTime: TimeInterval
  let endTime: TimeInterval
  let text: String
  let speaker: String?

  init(id: UUID = UUID(),
       source: MeetingAudioSource,
       startTime: TimeInterval,
       endTime: TimeInterval,
       text: String,
       speaker: String? = nil) {
    self.id = id
    self.source = source
    self.startTime = startTime
    self.endTime = endTime
    self.text = text
    self.speaker = speaker
  }
}

enum MeetingStatus: String, Codable, Sendable {
  case recording
  case processing
  case completed
  case interrupted
  case failed

  var isTerminal: Bool {
    switch self {
    case .completed, .interrupted, .failed:
      return true
    case .recording, .processing:
      return false
    }
  }
}

struct MeetingSession: Codable, Identifiable, Equatable, Sendable {
  struct DiscardRequest: Codable, Equatable, Sendable {
    let runID: UUID
    let resuming: Bool
  }

  let id: UUID
  var title: String
  let startedAt: Date
  var endedAt: Date?
  var recordedDuration: TimeInterval?
  var recordingStartedAt: Date?
  var detectedApp: String?
  var automaticallyStarted: Bool
  var transcriptionEngine: MeetingTranscriptionEngine?
  var status: MeetingStatus
  /// The transcript, or empty while only the meeting's summary is in memory: see
  /// `isTranscriptLoaded`. On disk it lives in `transcript.json`, not in `manifest.json`.
  var transcriptTokens: [MeetingTranscriptToken]
  /// False for a meeting read from `manifest.json` alone, whose transcript is still on disk;
  /// `transcriptTokens` is then empty and `transcriptSummary` describes it. Only a loaded
  /// transcript is ever written to `transcript.json` or sent to another Mac, so a summary
  /// can never truncate one. Never encoded.
  private(set) var isTranscriptLoaded: Bool
  /// The summary `manifest.json` gave for a transcript that is not loaded; nil once it is.
  private var unloadedTranscriptSummary: MeetingTranscriptSummary?
  var manualNotesMarkdown: String?
  var notesMarkdown: String?
  var audioFiles: [String]
  var exportedMarkdownPath: String?
  var errorMessage: String?
  /// A durable request to retry cleanup, never a new resume baseline.
  var pendingDiscard: DiscardRequest?
  /// Who attended, as typed by the user (trimmed, no case-insensitive duplicates). Empty for
  /// sessions saved before attendees existed.
  var attendees: [String]
  /// Names given to transcript speakers, keyed by `MeetingSpeakerKey.rawValue`. Speakers
  /// without an entry show their default name ("You", "Speaker 2").
  var speakerNames: [String: String]
  /// Speakers folded into another one, source `rawValue` to target `rawValue`, for voices
  /// the diarizer split in two.
  var speakerMerges: [String: String]
  /// Names suggested for unnamed speakers from what was said, waiting to be accepted.
  var speakerSuggestions: [MeetingSpeakerSuggestion]
  /// The microphone gate the meeting was recorded with; nil for meetings recorded before
  /// the gate existed (their saved microphone audio is recovered ungated).
  var microphoneGateMode: MeetingMicrophoneGateMode?
  /// When the user muted the microphone, on the meeting timeline. Never transcribed.
  var microphoneMutedRanges: [MeetingTimeRange]
  /// Finished questions and answers from the live window's Ask tab. Empty for meetings saved
  /// before the tab existed.
  var askTurns: [MeetingAskTurn]

  init(id: UUID = UUID(),
       title: String,
       startedAt: Date = Date(),
       endedAt: Date? = nil,
       recordedDuration: TimeInterval? = nil,
       recordingStartedAt: Date? = nil,
       detectedApp: String? = nil,
       automaticallyStarted: Bool = false,
       transcriptionEngine: MeetingTranscriptionEngine? = nil,
       status: MeetingStatus = .recording,
       transcriptTokens: [MeetingTranscriptToken] = [],
       manualNotesMarkdown: String? = nil,
       notesMarkdown: String? = nil,
       audioFiles: [String] = [],
       exportedMarkdownPath: String? = nil,
       errorMessage: String? = nil,
       attendees: [String] = [],
       speakerNames: [String: String] = [:],
       speakerMerges: [String: String] = [:],
       speakerSuggestions: [MeetingSpeakerSuggestion] = [],
       microphoneGateMode: MeetingMicrophoneGateMode? = nil,
       microphoneMutedRanges: [MeetingTimeRange] = [],
       askTurns: [MeetingAskTurn] = []) {
    self.id = id
    self.title = title
    self.startedAt = startedAt
    self.endedAt = endedAt
    self.recordedDuration = recordedDuration
    self.recordingStartedAt = recordingStartedAt
    self.detectedApp = detectedApp
    self.automaticallyStarted = automaticallyStarted
    self.transcriptionEngine = transcriptionEngine
    self.status = status
    self.transcriptTokens = transcriptTokens
    self.isTranscriptLoaded = true
    self.unloadedTranscriptSummary = nil
    self.manualNotesMarkdown = manualNotesMarkdown
    self.notesMarkdown = notesMarkdown
    self.audioFiles = audioFiles
    self.exportedMarkdownPath = exportedMarkdownPath
    self.errorMessage = errorMessage
    self.pendingDiscard = nil
    self.attendees = attendees
    self.speakerNames = speakerNames
    self.speakerMerges = speakerMerges
    self.speakerSuggestions = speakerSuggestions
    self.microphoneGateMode = microphoneGateMode
    self.microphoneMutedRanges = microphoneMutedRanges
    self.askTurns = askTurns
  }

  private enum CodingKeys: String, CodingKey {
    case id, title, startedAt, endedAt, recordedDuration, recordingStartedAt, detectedApp
    case automaticallyStarted, transcriptionEngine, status, transcriptTokens, transcriptSummary
    case manualNotesMarkdown, notesMarkdown, audioFiles, exportedMarkdownPath, errorMessage
    case pendingDiscard
    case attendees, speakerNames, speakerMerges, speakerSuggestions
    case microphoneGateMode, microphoneMutedRanges
    case askTurns
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(UUID.self, forKey: .id)
    title = try container.decode(String.self, forKey: .title)
    startedAt = try container.decode(Date.self, forKey: .startedAt)
    endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
    recordedDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .recordedDuration)
    recordingStartedAt = try container.decodeIfPresent(Date.self, forKey: .recordingStartedAt)
    detectedApp = try container.decodeIfPresent(String.self, forKey: .detectedApp)
    automaticallyStarted = try container.decode(Bool.self, forKey: .automaticallyStarted)
    transcriptionEngine = try container.decodeIfPresent(
      MeetingTranscriptionEngine.self,
      forKey: .transcriptionEngine
    )
    status = try container.decode(MeetingStatus.self, forKey: .status)
    // `manifest.json` written since the split leaves the tokens out (they are in
    // `transcript.json`); older manifests and sync records carry them inline.
    if container.contains(.transcriptTokens) {
      transcriptTokens = try container.decode(
        [MeetingTranscriptToken].self,
        forKey: .transcriptTokens
      )
      isTranscriptLoaded = true
      unloadedTranscriptSummary = nil
    } else {
      transcriptTokens = []
      isTranscriptLoaded = false
      unloadedTranscriptSummary = (try? container.decodeIfPresent(
        MeetingTranscriptSummary.self,
        forKey: .transcriptSummary
      )) ?? nil
    }
    manualNotesMarkdown = try container.decodeIfPresent(
      String.self,
      forKey: .manualNotesMarkdown
    )
    notesMarkdown = try container.decodeIfPresent(String.self, forKey: .notesMarkdown)
    audioFiles = try container.decode([String].self, forKey: .audioFiles)
    exportedMarkdownPath = try container.decodeIfPresent(
      String.self,
      forKey: .exportedMarkdownPath
    )
    errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
    pendingDiscard = try container.decodeIfPresent(DiscardRequest.self, forKey: .pendingDiscard)
    attendees = try container.decodeIfPresent([String].self, forKey: .attendees) ?? []
    speakerNames = try container.decodeIfPresent(
      [String: String].self,
      forKey: .speakerNames
    ) ?? [:]
    speakerMerges = try container.decodeIfPresent(
      [String: String].self,
      forKey: .speakerMerges
    ) ?? [:]
    speakerSuggestions = try container.decodeIfPresent(
      [MeetingSpeakerSuggestion].self,
      forKey: .speakerSuggestions
    ) ?? []
    // An unknown mode (from a newer version) must not make the whole meeting unreadable.
    microphoneGateMode = (try? container.decodeIfPresent(
      MeetingMicrophoneGateMode.self,
      forKey: .microphoneGateMode
    )) ?? nil
    microphoneMutedRanges = try container.decodeIfPresent(
      [MeetingTimeRange].self,
      forKey: .microphoneMutedRanges
    ) ?? []
    // A chat that cannot be read (for example from a newer version) must not make the whole
    // meeting unreadable.
    askTurns = (try? container.decodeIfPresent([MeetingAskTurn].self, forKey: .askTurns)) ?? []
  }

  /// A sync record or any other full encoding carries the transcript inline and refuses a
  /// meeting whose transcript is not loaded.
  func encode(to encoder: Encoder) throws {
    try encode(to: encoder, asManifest: false)
  }

  /// `manifest.json` (`asManifest`) leaves the tokens out, for `transcript.json`, and keeps a
  /// `transcriptSummary` instead.
  func encode(to encoder: Encoder, asManifest: Bool) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(title, forKey: .title)
    try container.encode(startedAt, forKey: .startedAt)
    try container.encodeIfPresent(endedAt, forKey: .endedAt)
    try container.encodeIfPresent(recordedDuration, forKey: .recordedDuration)
    try container.encodeIfPresent(recordingStartedAt, forKey: .recordingStartedAt)
    try container.encodeIfPresent(detectedApp, forKey: .detectedApp)
    try container.encode(automaticallyStarted, forKey: .automaticallyStarted)
    try container.encodeIfPresent(transcriptionEngine, forKey: .transcriptionEngine)
    try container.encode(status, forKey: .status)
    if asManifest {
      try container.encode(transcriptSummary, forKey: .transcriptSummary)
    } else {
      guard isTranscriptLoaded else {
        throw EncodingError.invalidValue(self, .init(
          codingPath: encoder.codingPath,
          debugDescription: "The meeting's transcript is not loaded."
        ))
      }
      try container.encode(transcriptTokens, forKey: .transcriptTokens)
    }
    try container.encodeIfPresent(manualNotesMarkdown, forKey: .manualNotesMarkdown)
    try container.encodeIfPresent(notesMarkdown, forKey: .notesMarkdown)
    try container.encode(audioFiles, forKey: .audioFiles)
    try container.encodeIfPresent(exportedMarkdownPath, forKey: .exportedMarkdownPath)
    try container.encodeIfPresent(errorMessage, forKey: .errorMessage)
    try container.encodeIfPresent(pendingDiscard, forKey: .pendingDiscard)
    try container.encode(attendees, forKey: .attendees)
    try container.encode(speakerNames, forKey: .speakerNames)
    try container.encode(speakerMerges, forKey: .speakerMerges)
    try container.encode(speakerSuggestions, forKey: .speakerSuggestions)
    try container.encodeIfPresent(microphoneGateMode, forKey: .microphoneGateMode)
    try container.encode(microphoneMutedRanges, forKey: .microphoneMutedRanges)
    try container.encode(askTurns, forKey: .askTurns)
  }

  /// What is known of the transcript without loading it.
  var transcriptSummary: MeetingTranscriptSummary {
    isTranscriptLoaded
      ? MeetingTranscriptSummary(tokens: transcriptTokens)
      : unloadedTranscriptSummary ?? MeetingTranscriptSummary(tokens: [])
  }

  /// This meeting with its transcript left on disk, as the Timeline keeps it.
  func summarized() -> MeetingSession {
    guard isTranscriptLoaded else { return self }
    var summary = self
    summary.unloadedTranscriptSummary = transcriptSummary
    summary.transcriptTokens = []
    summary.isTranscriptLoaded = false
    return summary
  }

  /// Puts the transcript read from disk in place of the summary.
  mutating func attachTranscript(_ tokens: [MeetingTranscriptToken]) {
    transcriptTokens = tokens
    isTranscriptLoaded = true
    unloadedTranscriptSummary = nil
  }

  /// Recorded time: the sum of the recording runs, without pauses or the gap before a
  /// Resume. The payload's `recordedSeconds` (and `durationSeconds`).
  var duration: TimeInterval {
    if let recordedDuration {
      let activeDuration = recordingStartedAt.map {
        max(0, Date().timeIntervalSince($0))
      } ?? 0
      return max(0, recordedDuration + activeDuration)
    }
    return max(0, (endedAt ?? Date()).timeIntervalSince(startedAt))
  }

  /// Wall-clock span from start to end, gaps included; nil until the meeting has ended.
  var elapsed: TimeInterval? {
    endedAt.map { max(0, $0.timeIntervalSince(startedAt)) }
  }

  /// Who is who in this meeting's transcript, with the user's current "Your name".
  var speakerDirectory: MeetingSpeakerDirectory {
    MeetingSpeakerDirectory(session: self)
  }

  var transcriptMarkdown: String {
    MeetingTranscriptFormatter.markdown(tokens: transcriptTokens, speakers: speakerDirectory)
  }

  var transcriptPlainText: String {
    MeetingTranscriptFormatter.plainText(tokens: transcriptTokens, speakers: speakerDirectory)
  }
}

/// What `manifest.json` records about the transcript in `transcript.json`, so the Timeline,
/// the sidebar and MCP listings never load the tokens.
struct MeetingTranscriptSummary: Codable, Equatable, Sendable {
  let tokenCount: Int
  /// Whether any token has visible text.
  let hasText: Bool

  init(tokens: [MeetingTranscriptToken]) {
    tokenCount = tokens.count
    hasText = tokens.contains {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }
}

struct MeetingResumePlan: Equatable, Sendable {
  let timelineOffset: TimeInterval
  let initialSegmentIndexes: [MeetingAudioSource: Int]

  init(session: MeetingSession) {
    let transcriptEnd = session.transcriptTokens.map {
      max($0.startTime, $0.endTime)
    }.max() ?? 0
    timelineOffset = max(session.duration, transcriptEnd)
    initialSegmentIndexes = Dictionary(uniqueKeysWithValues:
      MeetingAudioSource.captureSources.map { source in
        let maximumIndex = session.audioFiles.compactMap {
          MeetingResumePlan.segmentIndex(filename: $0, source: source)
        }.max() ?? 0
        return (source, maximumIndex)
      }
    )
  }

  static func canResume(_ session: MeetingSession) -> Bool {
    session.status.isTerminal
  }

  private static func segmentIndex(
    filename: String,
    source: MeetingAudioSource
  ) -> Int? {
    let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
    let parts = stem.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2 || parts.count == 3,
          parts[0] == Substring(source.filenamePrefix),
          let index = Int(parts[1]),
          index > 0 else { return nil }
    return index
  }
}

struct MeetingTranscriptBlock: Identifiable, Equatable, Sendable {
  let id: UUID
  let source: MeetingAudioSource
  let startTime: TimeInterval
  let endTime: TimeInterval
  let text: String
  /// The speaker after merges.
  let speaker: MeetingSpeakerKey
  let displayName: String
}

enum MeetingTranscriptFormatter {
  static func chronologicalTokens(
    _ tokens: [MeetingTranscriptToken]
  ) -> [MeetingTranscriptToken] {
    if zip(tokens, tokens.dropFirst()).allSatisfy({
      $0.startTime <= $1.startTime
    }) {
      return tokens
    }
    return tokens.enumerated().sorted { lhs, rhs in
      if lhs.element.startTime != rhs.element.startTime {
        return lhs.element.startTime < rhs.element.startTime
      }
      // RNNT subword pieces commonly share a frame timestamp. Preserve their
      // emission order instead of using UUIDs, which scrambles words at ties.
      return lhs.offset < rhs.offset
    }.map(\.element)
  }

  static func recentTokens(
    _ tokens: [MeetingTranscriptToken],
    duration: TimeInterval
  ) -> [MeetingTranscriptToken] {
    guard let latestEndTime = tokens.map(\.endTime).max() else { return [] }
    let cutoff = latestEndTime - max(0, duration)
    return chronologicalTokens(tokens.filter { $0.endTime >= cutoff })
  }

  static func blocks(
    tokens: [MeetingTranscriptToken],
    speakers: MeetingSpeakerDirectory? = nil
  ) -> [MeetingTranscriptBlock] {
    let sorted = chronologicalTokens(MeetingEchoSuppressor.filteredTokens(tokens))
    let directory = speakers ?? MeetingSpeakerDirectory(tokens: tokens)
    var result: [MeetingTranscriptBlock] = []
    var latestBlockIndex: [MeetingSpeakerKey: Int] = [:]

    for token in sorted where !token.text.isEmpty {
      let key = directory.canonical(MeetingSpeakerKey(token: token))
      if let index = latestBlockIndex[key],
         token.startTime - result[index].endTime < 2.5,
         index == result.count - 1 || token.startTime < result[result.count - 1].endTime {
        let last = result[index]
        result[index] = MeetingTranscriptBlock(
          id: last.id,
          source: last.source,
          startTime: last.startTime,
          endTime: max(last.endTime, token.endTime),
          text: last.text + token.text,
          speaker: last.speaker,
          displayName: last.displayName
        )
      } else {
        latestBlockIndex[key] = result.count
        result.append(
          MeetingTranscriptBlock(
            id: token.id,
            source: key.source,
            startTime: token.startTime,
            endTime: token.endTime,
            text: token.text,
            speaker: key,
            displayName: directory.name(for: key)
          )
        )
      }
    }

    return result.sorted { lhs, rhs in
      lhs.startTime < rhs.startTime
    }.map {
      MeetingTranscriptBlock(
        id: $0.id,
        source: $0.source,
        startTime: $0.startTime,
        endTime: $0.endTime,
        text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
        speaker: $0.speaker,
        displayName: $0.displayName
      )
    }.filter { !$0.text.isEmpty }
  }

  static func markdown(
    tokens: [MeetingTranscriptToken],
    speakers: MeetingSpeakerDirectory? = nil
  ) -> String {
    blocks(tokens: tokens, speakers: speakers).map { block in
      "**\(block.displayName) [\(timestamp(block.startTime))]:** \(block.text)"
    }.joined(separator: "\n\n")
  }

  static func plainText(
    tokens: [MeetingTranscriptToken],
    speakers: MeetingSpeakerDirectory? = nil
  ) -> String {
    blocks(tokens: tokens, speakers: speakers).map { block in
      "\(block.displayName): \(block.text)"
    }.joined(separator: "\n")
  }

  static func timestamp(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    return String(format: "%02d:%02d", total / 60, total % 60)
  }
}

enum MeetingEchoSuppressor {
  private static let minimumEchoLag: TimeInterval = -0.25
  private static let maximumEchoLag: TimeInterval = 2
  private static let maximumLagVariation: TimeInterval = 0.75

  private struct Word {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let tokenIDs: Set<UUID>
  }

  private struct Match {
    let microphoneWordCount: Int
    let exactWordCount: Int
    let minimumLag: TimeInterval
  }

  private struct WordBucket: Hashable {
    let text: String
    let bucket: Int
  }

  static func filteredTokens(_ tokens: [MeetingTranscriptToken]) -> [MeetingTranscriptToken] {
    let microphoneWords = words(in: tokens, source: .microphone)
    let systemWords = words(in: tokens, source: .systemAudio)
    guard microphoneWords.count >= 4, systemWords.count >= 4 else { return tokens }

    let systemPositions = Dictionary(grouping: systemWords.indices) {
      WordBucket(
        text: systemWords[$0].text,
        bucket: Int((systemWords[$0].startTime / 2).rounded(.down))
      )
    }
    var suppressedTokenIDs: Set<UUID> = []
    var suppressedPunctuationRanges: [ClosedRange<TimeInterval>] = []
    var microphoneIndex = 0

    while microphoneIndex < microphoneWords.count {
      let microphoneWord = microphoneWords[microphoneIndex]
      var bestMatch = Match(
        microphoneWordCount: 0,
        exactWordCount: 0,
        minimumLag: 0
      )

      let microphoneBucket = Int((microphoneWord.startTime / 2).rounded(.down))
      let candidateIndices = (-2...2).flatMap {
        systemPositions[
          WordBucket(text: microphoneWord.text, bucket: microphoneBucket + $0)
        ] ?? []
      }
      for systemIndex in candidateIndices {
        let initialLag = microphoneWord.startTime - systemWords[systemIndex].startTime
        guard minimumEchoLag...maximumEchoLag ~= initialLag else { continue }

        let match = matchLength(
          microphoneWords: microphoneWords,
          microphoneIndex: microphoneIndex,
          systemWords: systemWords,
          systemIndex: systemIndex,
          initialLag: initialLag
        )
        if match.exactWordCount > bestMatch.exactWordCount
          || (match.exactWordCount == bestMatch.exactWordCount
            && match.microphoneWordCount > bestMatch.microphoneWordCount) {
          bestMatch = match
        }
      }

      let characterCount = microphoneWords[
        microphoneIndex..<min(
          microphoneIndex + bestMatch.microphoneWordCount,
          microphoneWords.count
        )
      ].reduce(0) { $0 + $1.text.count }
      let hasStrongMatch = bestMatch.exactWordCount >= 4
        && bestMatch.exactWordCount * 5 >= bestMatch.microphoneWordCount * 4
        && characterCount >= 18
      let negativeLagIsHighConfidence = bestMatch.minimumLag >= 0
        || (bestMatch.exactWordCount == bestMatch.microphoneWordCount
          && bestMatch.exactWordCount >= 6
          && characterCount >= 30)
      if hasStrongMatch, negativeLagIsHighConfidence {
        let matchedWords = microphoneWords[
          microphoneIndex..<(microphoneIndex + bestMatch.microphoneWordCount)
        ]
        for word in matchedWords {
          suppressedTokenIDs.formUnion(word.tokenIDs)
        }
        if let firstWord = matchedWords.first, let lastWord = matchedWords.last {
          suppressedPunctuationRanges.append(firstWord.startTime...lastWord.endTime)
        }
        microphoneIndex += bestMatch.microphoneWordCount
      } else {
        microphoneIndex += 1
      }
    }

    guard !suppressedTokenIDs.isEmpty else { return tokens }
    return tokens.filter { token in
      guard token.source == .microphone else { return true }
      if suppressedTokenIDs.contains(token.id) { return false }
      let containsWordCharacter = token.text.contains {
        $0.isLetter || $0.isNumber
      }
      guard !containsWordCharacter else { return true }
      return !suppressedPunctuationRanges.contains {
        $0.overlaps(token.startTime...token.endTime)
      }
    }
  }

  private static func matchLength(
    microphoneWords: [Word],
    microphoneIndex: Int,
    systemWords: [Word],
    systemIndex: Int,
    initialLag: TimeInterval
  ) -> Match {
    var microphoneOffset = 0
    var systemOffset = 0
    var exactWordCount = 0
    var disagreementCount = 0
    var minimumLag = TimeInterval.greatestFiniteMagnitude

    while microphoneIndex + microphoneOffset < microphoneWords.count,
          systemIndex + systemOffset < systemWords.count {
      let microphoneWord = microphoneWords[microphoneIndex + microphoneOffset]
      let systemWord = systemWords[systemIndex + systemOffset]
      let lag = microphoneWord.startTime - systemWord.startTime
      guard minimumEchoLag...maximumEchoLag ~= lag,
            abs(lag - initialLag) <= maximumLagVariation else { break }
      minimumLag = min(minimumLag, lag)

      if microphoneWord.text == systemWord.text {
        exactWordCount += 1
      } else {
        guard areNearEquivalent(microphoneWord.text, systemWord.text) else { break }
        disagreementCount += 1
        guard disagreementCount <= 1 else { break }
      }
      microphoneOffset += 1
      systemOffset += 1
    }

    return Match(
      microphoneWordCount: microphoneOffset,
      exactWordCount: exactWordCount,
      minimumLag: minimumLag
    )
  }

  private static func areNearEquivalent(_ lhs: String, _ rhs: String) -> Bool {
    guard lhs.allSatisfy(\.isLetter), rhs.allSatisfy(\.isLetter) else {
      return false
    }
    let shorter = lhs.count < rhs.count ? lhs : rhs
    let longer = lhs.count < rhs.count ? rhs : lhs
    return shorter.count >= 5 && longer == shorter + "s"
  }

  private static func words(
    in tokens: [MeetingTranscriptToken],
    source: MeetingAudioSource
  ) -> [Word] {
    let sourceTokens = MeetingTranscriptFormatter.chronologicalTokens(
      tokens.filter { $0.source == source }
    )
    var result: [Word] = []
    var text = ""
    var startTime: TimeInterval = 0
    var endTime: TimeInterval = 0
    var tokenIDs: Set<UUID> = []

    func flush() {
      guard !text.isEmpty else { return }
      result.append(
        Word(
          text: text,
          startTime: startTime,
          endTime: endTime,
          tokenIDs: tokenIDs
        )
      )
      text = ""
      endTime = 0
      tokenIDs.removeAll(keepingCapacity: true)
    }

    for token in sourceTokens {
      for character in token.text {
        if character.isLetter || character.isNumber {
          if text.isEmpty { startTime = token.startTime }
          endTime = max(endTime, token.endTime)
          text.append(contentsOf: character.lowercased())
          tokenIDs.insert(token.id)
        } else if character == "'" || character == "’" {
          continue
        } else {
          flush()
        }
      }
    }
    flush()
    return result
  }
}
