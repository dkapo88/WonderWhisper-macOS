import Foundation
import AVFoundation
import Darwin
@testable import WonderWhisper

/// Deterministic runtime-generated speech corpus and metrics helpers for benchmarking
/// WonderWhisper's transcription backend across dictation, meeting, local and cloud routes.
///
/// No audio binaries or secrets are committed: clips are synthesised on demand via macOS
/// `/usr/bin/say` into a temporary folder and cleaned up after each run.
struct TranscriptionBenchmarkClip: Sendable {
  enum Kind: String, Sendable {
    case shortDictation = "short"
    case longDictation = "long"
    case quietDictation = "quiet"
    case noisyDictation = "noisy"
    case silent = "silent"
  }

  let id: String
  let kind: Kind
  let voice: String
  let spoken: String
  let reference: String
  let gainDB: Float
  let noiseSNRDB: Float?
  let vocabularyTerms: [String]
}

struct GeneratedBenchmarkClip: Sendable {
  let spec: TranscriptionBenchmarkClip
  let wavURL: URL
  let durationSeconds: Double
  let fileBytes: Int
  let samples: [Float]
  let pcm16Data: Data
}

struct MeetingTurnSpec: Sendable {
  let source: MeetingAudioSource
  let voice: String
  let speakerLabel: String
  let startTime: TimeInterval
  let text: String
}

struct GeneratedMeetingFixture: Sendable {
  let directory: URL
  let microphoneSamples: [Float]
  let systemSamples: [Float]
  let durationSeconds: Double
  let audioFilenames: [String]
  let microphoneReference: String
  let systemReference: String
  let combinedReference: String
  let expectedRemoteSpeakerCount: Int
  let participantNames: [String]
}

enum TranscriptionBenchmarkCorpus {
  static let sampleRate = 16_000

  static let dictationClips: [TranscriptionBenchmarkClip] = [
    TranscriptionBenchmarkClip(
      id: "short-dictation",
      kind: .shortDictation,
      voice: "Samantha",
      spoken: "Send the updated quarterly roadmap to Priya Raman before three thirty.",
      reference: "Send the updated quarterly roadmap to Priya Raman before three thirty.",
      gainDB: 0,
      noiseSNRDB: nil,
      vocabularyTerms: ["Priya Raman", "WonderWhisper"]
    ),
    TranscriptionBenchmarkClip(
      id: "long-dictation",
      kind: .longDictation,
      voice: "Daniel",
      spoken: "Here is a quick status update on the transcription backend review. "
        + "We mapped every dictation and meeting path, built a repeatable benchmark harness "
        + "with synthetic speech clips, and measured latency from key release to final text. "
        + "Next we will trim unnecessary waits, optimise upload efficiency, and verify each "
        + "change against the baseline before shipping.",
      reference: "Here is a quick status update on the transcription backend review. "
        + "We mapped every dictation and meeting path, built a repeatable benchmark harness "
        + "with synthetic speech clips, and measured latency from key release to final text. "
        + "Next we will trim unnecessary waits, optimise upload efficiency, and verify each "
        + "change against the baseline before shipping.",
      gainDB: 0,
      noiseSNRDB: nil,
      vocabularyTerms: ["WonderWhisper", "Soniox", "Groq"]
    ),
    TranscriptionBenchmarkClip(
      id: "quiet-dictation",
      kind: .quietDictation,
      voice: "Karen",
      spoken: "Please check whether the quiet microphone still opens the gate and transcribes cleanly.",
      reference: "Please check whether the quiet microphone still opens the gate and transcribes cleanly.",
      gainDB: -22,
      noiseSNRDB: nil,
      vocabularyTerms: []
    ),
    TranscriptionBenchmarkClip(
      id: "noisy-dictation",
      kind: .noisyDictation,
      voice: "Moira",
      spoken: "The release build passed all unit tests despite the background office noise in the room.",
      reference: "The release build passed all unit tests despite the background office noise in the room.",
      gainDB: 0,
      noiseSNRDB: 12,
      vocabularyTerms: []
    ),
    TranscriptionBenchmarkClip(
      id: "silent-clip",
      kind: .silent,
      voice: "Samantha",
      spoken: "",
      reference: "",
      gainDB: 0,
      noiseSNRDB: nil,
      vocabularyTerms: []
    ),
  ]

  static let meetingTurns: [MeetingTurnSpec] = [
    MeetingTurnSpec(
      source: .microphone,
      voice: "Daniel",
      speakerLabel: "Me",
      startTime: 0.4,
      text: "Hi everyone, thanks for joining the sprint review today."
    ),
    MeetingTurnSpec(
      source: .systemAudio,
      voice: "Samantha",
      speakerLabel: "Remote-A",
      startTime: 4.2,
      text: "Thanks Daniel. The latency numbers on Soniox look much better already."
    ),
    MeetingTurnSpec(
      source: .microphone,
      voice: "Daniel",
      speakerLabel: "Me",
      startTime: 9.0,
      text: "Sounds good. I will share the benchmark report with Priya this afternoon."
    ),
    MeetingTurnSpec(
      source: .systemAudio,
      voice: "Karen",
      speakerLabel: "Remote-B",
      startTime: 13.5,
      text: "Agreed, and we should also check the Groq fallback path before Friday."
    ),
  ]

  static func synthesizeDictationClips(in directory: URL) throws -> [GeneratedBenchmarkClip] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try dictationClips.map { spec in
      try synthesize(spec, in: directory)
    }
  }

  static func synthesize(_ spec: TranscriptionBenchmarkClip, in directory: URL) throws -> GeneratedBenchmarkClip {
    let url = directory.appendingPathComponent("\(spec.id).wav")
    let samples: [Float]
    if spec.kind == .silent {
      // 1.5 s at roughly -68 dBFS deterministic floor (below -50 dBFS silence gate).
      var rng = DeterministicPRNG(seed: 0x51A1_E071)
      let count = Int(1.5 * Double(sampleRate))
      samples = (0..<count).map { _ in rng.nextUnit() * 0.0004 }
    } else {
      let rawURL = directory.appendingPathComponent("\(spec.id)-raw.wav")
      try runSay(voice: spec.voice, text: spec.spoken, outputURL: rawURL)
      defer { try? FileManager.default.removeItem(at: rawURL) }
      var decoded = try readMono16kFloat(from: rawURL)
      if spec.gainDB != 0 {
        let scale = powf(10, spec.gainDB / 20)
        decoded = decoded.map { max(-1, min(1, $0 * scale)) }
      }
      if let snrDB = spec.noiseSNRDB {
        decoded = mixNoise(into: decoded, snrDB: snrDB, seed: 0xBEEF_0042)
      }
      samples = decoded
    }
    try writePCM16WAV(samples: samples, sampleRate: sampleRate, to: url)
    let pcm16 = pcm16Data(from: samples)
    let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? (pcm16.count + 44)
    return GeneratedBenchmarkClip(
      spec: spec,
      wavURL: url,
      durationSeconds: Double(samples.count) / Double(sampleRate),
      fileBytes: fileSize,
      samples: samples,
      pcm16Data: pcm16
    )
  }

  static func synthesizeMeetingFixture(in directory: URL) throws -> GeneratedMeetingFixture {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let resolvedVoices = resolveMeetingVoices()
    var rendered: [(MeetingTurnSpec, [Float])] = []
    var totalSamples = sampleRate * 18
    for (index, turn) in meetingTurns.enumerated() {
      let turnURL = directory.appendingPathComponent("turn-\(index).wav")
      let voice = resolvedVoices.voice(for: turn.voice)
      try runSay(voice: voice, text: turn.text, outputURL: turnURL)
      defer { try? FileManager.default.removeItem(at: turnURL) }
      let samples = try readMono16kFloat(from: turnURL)
      let startIndex = Int((turn.startTime * Double(sampleRate)).rounded())
      totalSamples = max(totalSamples, startIndex + samples.count + sampleRate)
      rendered.append((turn, samples))
    }

    // Subtle -58 dBFS room tone on mic so the gate sees realistic non-zero floor.
    var rng = DeterministicPRNG(seed: 0xC0DE_1234)
    var micTrack = (0..<totalSamples).map { _ in rng.nextUnit() * 0.0012 }
    var sysTrack = [Float](repeating: 0, count: totalSamples)

    for (turn, samples) in rendered {
      let startIndex = Int((turn.startTime * Double(sampleRate)).rounded())
      for i in 0..<samples.count where startIndex + i < totalSamples {
        if turn.source == .microphone {
          micTrack[startIndex + i] = max(-1, min(1, micTrack[startIndex + i] + samples[i]))
        } else {
          sysTrack[startIndex + i] = max(-1, min(1, sysTrack[startIndex + i] + samples[i]))
        }
      }
    }

    let cafDirectory = directory.appendingPathComponent("meeting-session", isDirectory: true)
    try FileManager.default.createDirectory(at: cafDirectory, withIntermediateDirectories: true)
    let micWriter = MeetingAudioSegmentWriter(directory: cafDirectory, source: .microphone)
    try micWriter.append(samples: micTrack)
    micWriter.finish()
    let sysWriter = MeetingAudioSegmentWriter(directory: cafDirectory, source: .systemAudio)
    try sysWriter.append(samples: sysTrack)
    sysWriter.finish()

    let micRef = meetingTurns.filter { $0.source == .microphone }.map(\.text).joined(separator: " ")
    let sysRef = meetingTurns.filter { $0.source == .systemAudio }.map(\.text).joined(separator: " ")
    let allRef = meetingTurns.map(\.text).joined(separator: " ")

    return GeneratedMeetingFixture(
      directory: cafDirectory,
      microphoneSamples: micTrack,
      systemSamples: sysTrack,
      durationSeconds: Double(totalSamples) / Double(sampleRate),
      audioFilenames: (micWriter.filenames + sysWriter.filenames).sorted(),
      microphoneReference: micRef,
      systemReference: sysRef,
      combinedReference: allRef,
      expectedRemoteSpeakerCount: resolvedVoices.distinctRemoteVoiceCount,
      participantNames: ["Daniel", "Priya", "Samantha", "Karen"]
    )
  }

  private struct ResolvedMeetingVoices {
    let mapping: [String: String?]
    let distinctRemoteVoiceCount: Int

    func voice(for requested: String) -> String? {
      mapping[requested] ?? requested
    }
  }

  private static func availableEnglishVoices() -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = ["-v", "?"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      process.waitUntilExit()
    } catch {
      return []
    }
    guard process.terminationStatus == 0 else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let output = String(decoding: data, as: UTF8.self)
    var names: [String] = []
    var seen: Set<String> = []
    for line in output.split(separator: "\n") {
      guard let localeRange = line.range(of: #"\s+en[_-][A-Za-z]+\s+"#, options: .regularExpression) else {
        continue
      }
      let name = String(line[..<localeRange.lowerBound]).trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty, seen.insert(name).inserted else { continue }
      names.append(name)
    }
    return names
  }

  /// Resolves distinct available English voices for the microphone and the two remote speakers.
  /// If a runner has fewer than two distinct voices for the remote track, `distinctRemoteVoiceCount`
  /// drops to 1 so diarisation grading does not expect two speakers from one voice.
  private static func resolveMeetingVoices() -> ResolvedMeetingVoices {
    let available = availableEnglishVoices()
    var remaining = available
    func pick(preferred: String) -> String? {
      if let idx = remaining.firstIndex(of: preferred) {
        return remaining.remove(at: idx)
      }
      if !remaining.isEmpty {
        return remaining.removeFirst()
      }
      return nil
    }
    let remote1 = pick(preferred: "Samantha")
    let remote2 = pick(preferred: "Karen")
    let mic = pick(preferred: "Daniel") ?? remote1
    let distinctRemote: Int
    if let remote1, let remote2, remote1 != remote2 {
      distinctRemote = 2
    } else {
      distinctRemote = 1
    }
    return ResolvedMeetingVoices(
      mapping: [
        "Daniel": mic,
        "Samantha": remote1,
        "Karen": remote2 ?? remote1
      ],
      distinctRemoteVoiceCount: distinctRemote
    )
  }

  /// Creates an isolated copy of a WAV file with a unique modification timestamp so repeated
  /// benchmark runs do not hit `TranscriptionCache`.
  static func freshWAVCopy(of source: URL, in directory: URL, runIndex: Int) throws -> URL {
    let dest = directory.appendingPathComponent(
      "\(source.deletingPathExtension().lastPathComponent)-run\(runIndex)-\(UUID().uuidString).wav"
    )
    try FileManager.default.copyItem(at: source, to: dest)
    let uniqueModDate = Date().addingTimeInterval(Double(runIndex + 1) * 17.0)
    try FileManager.default.setAttributes([.modificationDate: uniqueModDate], ofItemAtPath: dest.path)
    return dest
  }

  static func runSay(voice: String?, text: String, outputURL: URL) throws {
    if let voice, !voice.isEmpty {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
      process.arguments = ["-v", voice, "-o", outputURL.path, "--data-format=LEI16@16000", text]
      try process.run()
      process.waitUntilExit()
      if process.terminationStatus == 0 {
        return
      }
    }
    // Fallback to default system voice if named voice is unavailable on a runner.
    let fallback = Process()
    fallback.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    fallback.arguments = ["-o", outputURL.path, "--data-format=LEI16@16000", text]
    try fallback.run()
    fallback.waitUntilExit()
    guard fallback.terminationStatus == 0 else {
      throw NSError(
        domain: "TranscriptionBenchmarkCorpus",
        code: Int(fallback.terminationStatus),
        userInfo: [NSLocalizedDescriptionKey: "/usr/bin/say failed with status \(fallback.terminationStatus)"]
      )
    }
  }

  static func readMono16kFloat(from url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let frameCount = AVAudioFrameCount(file.length)
    guard frameCount > 0,
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
      return []
    }
    try file.read(into: buffer)
    guard let channel = buffer.floatChannelData?.pointee else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
  }

  static func writePCM16WAV(samples: [Float], sampleRate: Int, to url: URL) throws {
    let settings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: Double(sampleRate),
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
    ]
    let file = try AVAudioFile(
      forWriting: url,
      settings: settings,
      commonFormat: .pcmFormatFloat32,
      interleaved: false
    )
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: Double(sampleRate),
      channels: 1,
      interleaved: false
    ),
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
    let channel = buffer.floatChannelData?.pointee else {
      throw NSError(domain: "TranscriptionBenchmarkCorpus", code: -1)
    }
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { src in
      if let base = src.baseAddress {
        channel.update(from: base, count: samples.count)
      }
    }
    try file.write(from: buffer)
  }

  static func pcm16Data(from samples: [Float]) -> Data {
    var values = [Int16](repeating: 0, count: samples.count)
    for i in 0..<samples.count {
      let clamped = max(-1, min(1, samples[i]))
      let scale: Float = clamped < 0 ? 32_768 : 32_767
      values[i] = Int16((clamped * scale).rounded()).littleEndian
    }
    return values.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  /// Mixes deterministic filtered noise into `samples` at the requested SNR (dB).
  static func mixNoise(into samples: [Float], snrDB: Float, seed: UInt64) -> [Float] {
    guard !samples.isEmpty else { return [] }
    let signalPower = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
    let signalRMS = sqrtf(max(signalPower, 1e-12))
    let targetNoiseRMS = signalRMS / powf(10, snrDB / 20)

    var rng = DeterministicPRNG(seed: seed)
    // Simple 1-pole low-pass for speech-band office ambience rather than harsh white hiss.
    var rawNoise = [Float](repeating: 0, count: samples.count)
    var prev: Float = 0
    for i in 0..<samples.count {
      let w = rng.nextUnit()
      prev = 0.7 * prev + 0.3 * w
      rawNoise[i] = prev
    }
    let rawPower = rawNoise.reduce(Float(0)) { $0 + $1 * $1 } / Float(rawNoise.count)
    let scale = targetNoiseRMS / sqrtf(max(rawPower, 1e-12))
    return zip(samples, rawNoise).map { s, n in max(-1, min(1, s + n * scale)) }
  }
}

/// Deterministic xorshift64* PRNG so noisy/silent fixtures are bit-reproducible across runs.
struct DeterministicPRNG: Sendable {
  private var state: UInt64

  init(seed: UInt64) {
    self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
  }

  mutating func nextUInt64() -> UInt64 {
    state ^= state >> 12
    state ^= state << 25
    state ^= state >> 27
    return state &* 2685821657736338717
  }

  /// Uniform float in [-1, 1].
  mutating func nextUnit() -> Float {
    let bits = nextUInt64() >> 40
    return (Float(bits) / Float(1 << 24)) * 2 - 1
  }
}

// MARK: - Scoring & Statistics

enum BenchmarkMetrics {
  /// Normalises text for WER comparison: lower-case, British/American neutral punctuation strip,
  /// common spoken-number equivalence ("3:30" vs "three thirty").
  static func normalizedWords(_ text: String) -> [String] {
    let cleaned = text
      .lowercased()
      .replacingOccurrences(of: "3:30", with: "three thirty")
      .replacingOccurrences(of: "optimize", with: "optimise")
      .replacingOccurrences(of: "-", with: " ")
      .replacingOccurrences(of: "'", with: "'")
    return cleaned
      .split(whereSeparator: \.isWhitespace)
      .map { token in
        String(token.unicodeScalars.filter {
          CharacterSet.alphanumerics.contains($0) || $0 == "'"
        }).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
      }
      .filter { !$0.isEmpty }
  }

  static func wordErrorRate(reference: String, hypothesis: String) -> Double {
    let ref = normalizedWords(reference)
    let hyp = normalizedWords(hypothesis)
    if ref.isEmpty { return hyp.isEmpty ? 0 : 100 }
    let dist = editDistance(ref, hyp)
    return 100.0 * Double(dist) / Double(ref.count)
  }

  static func editDistance(_ a: [String], _ b: [String]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var previous = Array(0...b.count)
    for (i, left) in a.enumerated() {
      var current = [i + 1] + Array(repeating: 0, count: b.count)
      for (j, right) in b.enumerated() {
        current[j + 1] = min(
          previous[j + 1] + 1,
          current[j] + 1,
          previous[j] + (left == right ? 0 : 1)
        )
      }
      previous = current
    }
    return previous[b.count]
  }

  struct Summary: Codable, Sendable, Equatable {
    let count: Int
    let median: Double
    let min: Double
    let max: Double
    let p25: Double
    let p75: Double
    let p95: Double

    var iqr: Double { p75 - p25 }

    func formatted(decimals: Int = 0) -> String {
      let fmt = "%.\(decimals)f"
      let med = String(format: fmt, median)
      let lo = String(format: fmt, min)
      let hi = String(format: fmt, max)
      return count > 1 ? "\(med) (\(lo)-\(hi))" : med
    }
  }

  static func summarize(_ values: [Double]) -> Summary? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return Summary(
      count: sorted.count,
      median: percentile(sorted, 0.50),
      min: sorted[0],
      max: sorted[sorted.count - 1],
      p25: percentile(sorted, 0.25),
      p75: percentile(sorted, 0.75),
      p95: percentile(sorted, 0.95)
    )
  }

  private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    if sorted.count == 1 { return sorted[0] }
    let rank = p * Double(sorted.count - 1)
    let lo = Int(rank.rounded(.down))
    let hi = Int(rank.rounded(.up))
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (rank - Double(lo))
  }

  /// Cumulative process CPU time (user + system) in milliseconds.
  static func processCPUTimeMs() -> Double {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    let user = Double(usage.ru_utime.tv_sec) * 1_000 + Double(usage.ru_utime.tv_usec) / 1_000
    let sys = Double(usage.ru_stime.tv_sec) * 1_000 + Double(usage.ru_stime.tv_usec) / 1_000
    return user + sys
  }

  /// Current physical memory footprint (`phys_footprint`) in MiB.
  static func residentMemoryMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
      }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return Double(info.phys_footprint) / 1_048_576.0
  }
}
