import Foundation
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit
import FluidAudio

struct MeetingAudioChunk: Sendable {
  let source: MeetingAudioSource
  let samples: [Float]
  let startTime: TimeInterval
  let duration: TimeInterval
}

final class MeetingAudioChunkFramer {
  static let sampleRate = 16_000

  private let source: MeetingAudioSource
  private let inputSampleRate: Double
  private let inputFrameSampleCount: Int
  private var pendingSamples: [Float] = []
  private var nextFrameStartTime: TimeInterval?

  init(
    source: MeetingAudioSource,
    sampleRate: Double = Double(MeetingAudioChunkFramer.sampleRate)
  ) {
    self.source = source
    self.inputSampleRate = sampleRate
    self.inputFrameSampleCount = max(1, Int((sampleRate * 0.1).rounded()))
  }

  func append(
    samples: [Float],
    startTime: TimeInterval
  ) -> [MeetingAudioChunk] {
    guard !samples.isEmpty else { return [] }
    if nextFrameStartTime == nil {
      nextFrameStartTime = max(0, startTime)
    } else if pendingSamples.isEmpty,
              startTime.isFinite,
              startTime > (nextFrameStartTime ?? startTime) + 0.03 {
      // A microphone/output route change may pause a ScreenCaptureKit source while
      // its presentation clock continues. Preserve that gap instead of assigning
      // resumed audio to a timeline the mixer has already emitted.
      nextFrameStartTime = startTime
    }
    pendingSamples.append(contentsOf: samples)
    return drain(includePartialFrame: false)
  }

  func finish() -> [MeetingAudioChunk] {
    let chunks = drain(includePartialFrame: true)
    reset()
    return chunks
  }

  func reset() {
    pendingSamples.removeAll(keepingCapacity: true)
    nextFrameStartTime = nil
  }

  private func drain(includePartialFrame: Bool) -> [MeetingAudioChunk] {
    var result: [MeetingAudioChunk] = []
    var consumedSampleCount = 0
    while pendingSamples.count - consumedSampleCount >= inputFrameSampleCount
      || (includePartialFrame && pendingSamples.count > consumedSampleCount) {
      let available = pendingSamples.count - consumedSampleCount
      let sampleCount = min(inputFrameSampleCount, available)
      guard sampleCount > 0, let startTime = nextFrameStartTime else { break }
      let endIndex = consumedSampleCount + sampleCount
      let frame = Array(pendingSamples[consumedSampleCount..<endIndex])
      let duration = Double(sampleCount) / inputSampleRate
      result.append(
        MeetingAudioChunk(
          source: source,
          samples: frame,
          startTime: startTime,
          duration: duration
        )
      )
      consumedSampleCount = endIndex
      nextFrameStartTime = startTime + duration
    }

    if consumedSampleCount == pendingSamples.count {
      pendingSamples.removeAll(keepingCapacity: true)
    } else if consumedSampleCount > 0 {
      pendingSamples = Array(pendingSamples.dropFirst(consumedSampleCount))
    }
    return result
  }
}

enum MeetingAudioMeter {
  static func level(from samples: [Float]) -> Float {
    guard !samples.isEmpty else { return 0 }
    let sampleStride = max(1, samples.count / 1_024)
    var sumSquares: Float = 0
    var peak: Float = 0
    var sampleCount = 0
    for index in stride(from: 0, to: samples.count, by: sampleStride) {
      let sample = abs(samples[index])
      sumSquares += sample * sample
      peak = max(peak, sample)
      sampleCount += 1
    }
    guard sampleCount > 0 else { return 0 }
    let rms = sqrt(sumSquares / Float(sampleCount))
    return level(rms: rms, peak: peak)
  }

  /// Shared response curve. Dictation converts its dB meters into the same linear
  /// amplitude domain and calls this, so both visualizers react identically.
  static func level(rms: Float, peak: Float) -> Float {
    let energy = rms * 0.7 + peak * 0.3
    guard energy >= 0.002 else { return 0 }
    return min(1, pow(energy * 4, 0.6))
  }
}

enum MeetingCaptureError: LocalizedError {
  case noDisplay
  case alreadyCapturing
  case meetingApplicationUnavailable

  var errorDescription: String? {
    switch self {
    case .noDisplay: return "No display is available for system-audio capture."
    case .alreadyCapturing: return "A meeting capture is already active."
    case .meetingApplicationUnavailable:
      return "The detected meeting application is no longer available for audio capture."
    }
  }
}

/// Which ScreenCaptureKit stops are worth a restart, and how soon.
enum MeetingStreamRecovery {
  static let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 5]
  /// A stream that ran this long counts as healthy: its next failure starts the retries afresh,
  /// while one that keeps failing sooner keeps its grown backoff.
  static let provenUptime: TimeInterval = 8
  /// With the stream running, this long without a microphone buffer means it stalled.
  static let microphoneStallTimeout: TimeInterval = 6

  /// The user or the system's privacy controls ended capture: restarting would not help.
  static func isPermanent(_ error: Error) -> Bool {
    let error = error as NSError
    guard error.domain == SCStreamErrorDomain else { return false }
    switch SCStreamError.Code(rawValue: error.code) {
    case .userDeclined, .userStopped, .missingEntitlements: return true
    default: return false
    }
  }

  /// Failures counted before a new one, given how long the failed stream had run.
  static func failuresBefore(previous: Int, uptime: TimeInterval) -> Int {
    uptime >= provenUptime ? 0 : previous
  }

  /// The wait before restart attempt `failures + 1`, or nil when attempts are used up.
  static func delay(afterFailures failures: Int) -> TimeInterval? {
    failures < retryDelays.count ? retryDelays[failures] : nil
  }
}

struct MeetingStreamStalledError: LocalizedError {
  var errorDescription: String? { "The microphone stopped delivering audio." }
}

/// The Core Audio process tap, behind a seam so tests can use a fake one.
protocol MeetingSystemAudioTapping: AnyObject {
  var samplesHandler: HWSystemAudioTapSamplesHandler? { get set }
  func start(withProcessIDs processIDs: [NSNumber]) throws
  func stop()
}

extension HWSystemAudioTapCapture: MeetingSystemAudioTapping {}

/// When to try the system audio tap again after an output change or wake broke it.
struct MeetingSystemTapRecovery {
  /// Waits before each retry after a failed rebuild; after the last one the tap stays down until
  /// the next output change or wake.
  static let retryDelays: [TimeInterval] = [1, 2, 4]
  private(set) var failures = 0

  /// The delay before the next retry, or nil when retries are used up.
  mutating func recordFailure(delays: [TimeInterval] = retryDelays) -> TimeInterval? {
    failures += 1
    return failures <= delays.count ? delays[failures - 1] : nil
  }

  mutating func reset() { failures = 0 }
}

final class MeetingCaptureService: NSObject {
  /// Output routes settle in bursts (Bluetooth connects in steps); rebuild once after the last.
  static let systemTapRebuildDebounce: TimeInterval = 0.3
  private let systemQueue = DispatchQueue(
    label: "com.wonderwhisper.meeting.system-audio",
    qos: .userInitiated
  )
  private let microphoneQueue = DispatchQueue(
    label: "com.wonderwhisper.meeting.microphone",
    qos: .userInitiated
  )
  private let systemConverter = AudioConverter()
  private let microphoneConverter = AudioConverter()
  private let systemFramer = MeetingAudioChunkFramer(source: .systemAudio)
  private let microphoneFramer = MeetingAudioChunkFramer(source: .microphone)
  private let systemTap: MeetingSystemAudioTapping
  private let systemTapRetryDelays: [TimeInterval]
  private let originLock = NSLock()
  private let fatalErrorLock = NSLock()

  private var stream: SCStream?
  /// Guards `stream`, which a restart swaps while `stop()` may be clearing it.
  private let streamLock = NSLock()
  private var streamFilter: SCContentFilter?
  private var streamConfiguration: SCStreamConfiguration?
  private var streamStartedUptime: TimeInterval = 0
  private var streamFailures = 0
  private var isRecoveringStream = false
  /// A stream that failed while a recovery was running (its own replacement starting).
  private var failedDuringRecovery: SCStream?
  // Microphone stall watch, only touched on microphoneQueue.
  private var lastMicrophoneBufferUptime: TimeInterval?
  private var microphoneStallTimer: DispatchSourceTimer?
  private var systemWriter: MeetingAudioSegmentWriter?
  private var microphoneWriter: MeetingAudioSegmentWriter?
  /// Capture time where the saved microphone audio ends; pauses are padded with silence so the
  /// saved file stays on the live timeline.
  private var microphoneWrittenEnd: TimeInterval = 0
  private var originPTS: TimeInterval?
  private var systemTapPendingSamples: [Float] = []
  private var systemTapSampleRate: Double?
  private var systemTapNextStartTime: TimeInterval?
  /// Capture time of the first saved system sample, and how many frames are saved since. Gaps
  /// after a tap rebuild or stream pause are padded so the saved length follows the live clock.
  private var systemTimelineStart: TimeInterval?
  private var systemWrittenFrames = 0
  // Tap recovery state, only touched on systemQueue.
  private var systemTapScope: MeetingApplicationScope?
  private var systemTapProcessIDs: [NSNumber] = []
  private var systemTapRecoveryActive = false
  private var systemTapRecovery = MeetingSystemTapRecovery()
  private var systemTapLost = false
  private var pendingSystemTapRebuild: DispatchWorkItem?
  private var outputDeviceListener: AudioObjectPropertyListenerBlock?
  private var wakeObserver: NSObjectProtocol?
  private var systemNativeConverter: AudioConverter?
  private var systemNativeFramer: MeetingAudioChunkFramer?
  private var systemNativeSampleRate: Double?
  private var microphoneNativeConverter: AudioConverter?
  private var microphoneNativeFramer: MeetingAudioChunkFramer?
  private var microphoneNativeSampleRate: Double?
  private var isSystemTapCapturing = false
  private var isSystemStreamOutputInstalled = false
  private var hasReportedFatalError = false
  private var onChunk: ((MeetingAudioChunk) -> Void)?
  private var onError: ((Error) -> Void)?
  private var onSystemAudioLost: ((Bool) -> Void)?

  init(
    systemTap: MeetingSystemAudioTapping = HWSystemAudioTapCapture(),
    systemTapRetryDelays: [TimeInterval] = MeetingSystemTapRecovery.retryDelays
  ) {
    self.systemTap = systemTap
    self.systemTapRetryDelays = systemTapRetryDelays
    super.init()
  }

  var isCapturing: Bool { currentStream != nil || isSystemTapCapturing }

  private var currentStream: SCStream? { streamLock.withLock { stream } }

  func start(
    directory: URL,
    includedApplicationScope: MeetingApplicationScope? = nil,
    initialSegmentIndexes: [MeetingAudioSource: Int] = [:],
    timelineOffset: TimeInterval = 0,
    onChunk: @escaping (MeetingAudioChunk) -> Void,
    onError: @escaping (Error) -> Void,
    onSystemAudioLost: @escaping (Bool) -> Void = { _ in }
  ) async throws {
    guard currentStream == nil else { throw MeetingCaptureError.alreadyCapturing }

    let content = try await SCShareableContent.current
    let mainID = CGMainDisplayID()
    guard let display = content.displays.first(where: { $0.displayID == mainID })
      ?? content.displays.first else {
      throw MeetingCaptureError.noDisplay
    }

    let filter: SCContentFilter
    let systemAudioProcessIDs: [NSNumber]
    if let includedApplicationScope {
      let includedApplications = content.applications.filter {
        includedApplicationScope.matches(
          bundleID: $0.bundleIdentifier,
          executablePath: MeetingDetector.executablePath(for: $0.processID)
        )
      }
      guard !includedApplications.isEmpty else {
        throw MeetingCaptureError.meetingApplicationUnavailable
      }
      filter = SCContentFilter(
        display: display,
        including: includedApplications,
        exceptingWindows: []
      )
      systemAudioProcessIDs = MeetingDetector.audioProcessIDs(
        matching: includedApplicationScope
      )
      guard !systemAudioProcessIDs.isEmpty else {
        throw MeetingCaptureError.meetingApplicationUnavailable
      }
    } else {
      let ownBundleID = Bundle.main.bundleIdentifier
      let excludedApplications = content.applications.filter {
        $0.bundleIdentifier == ownBundleID
      }
      filter = SCContentFilter(
        display: display,
        excludingApplications: excludedApplications,
        exceptingWindows: []
      )
      systemAudioProcessIDs = []
    }
    let configuration = SCStreamConfiguration()
    configuration.width = 2
    configuration.height = 2
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
    configuration.queueDepth = 1
    configuration.capturesAudio = false
    configuration.captureMicrophone = true
    let inputSelection = AudioInputSelection.load()
    Self.applyMicrophone(inputSelection, to: configuration)
    // As dictation does: a microphone at half input volume is too quiet for the transcriber.
    // Unlike dictation this does not depend on the voice processing setting: meeting capture
    // never uses voice processing, so there is no automatic gain control to defer to.
    DispatchQueue.global(qos: .userInitiated).async {
      _ = AudioDeviceManager.raiseInputVolumeIfNeeded(for: inputSelection)
    }

    prepareRecording(
      directory: directory,
      initialSegmentIndexes: initialSegmentIndexes,
      timelineOffset: timelineOffset,
      onChunk: onChunk,
      onError: onError,
      onSystemAudioLost: onSystemAudioLost
    )

    do {
      try startSystemTap(
        processIDs: systemAudioProcessIDs,
        scope: includedApplicationScope
      )
    } catch {
      configuration.capturesAudio = true
      AppLog.dictation.warning(
        "MeetingCapture: Core Audio system tap unavailable; using ScreenCaptureKit system audio: \(error.localizedDescription)"
      )
    }

    streamFilter = filter
    streamConfiguration = configuration
    streamFailures = 0
    do {
      let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
      streamLock.withLock { self.stream = stream }
      if !isSystemTapCapturing {
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemQueue)
        isSystemStreamOutputInstalled = true
      }
      try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: microphoneQueue)
      try await stream.startCapture()
      streamStartedUptime = ProcessInfo.processInfo.systemUptime
      startMicrophoneStallWatch()
      if isSystemTapCapturing {
        startSystemTapRouteMonitoring()
        AppLog.dictation.log(
          "MeetingCapture: Core Audio system tap and microphone capture started"
        )
      } else {
        AppLog.dictation.log(
          "MeetingCapture: ScreenCaptureKit system audio and microphone capture started"
        )
      }
    } catch {
      if let stream {
        if isSystemStreamOutputInstalled {
          try? stream.removeStreamOutput(self, type: .audio)
        }
        try? stream.removeStreamOutput(self, type: .microphone)
      }
      streamLock.withLock { self.stream = nil }
      systemQueue.sync { stopSystemTap() }
      systemTap.samplesHandler = nil
      isSystemTapCapturing = false
      isSystemStreamOutputInstalled = false
      self.systemWriter = nil
      self.microphoneWriter = nil
      throw error
    }
  }

  func start(
    directory: URL,
    includedApplicationFamily: String?,
    onChunk: @escaping (MeetingAudioChunk) -> Void,
    onError: @escaping (Error) -> Void
  ) async throws {
    try await start(
      directory: directory,
      includedApplicationScope: includedApplicationFamily.map {
        MeetingApplicationScope.knownFamily($0)
      },
      onChunk: onChunk,
      onError: onError
    )
  }

  /// Resets the timeline and opens the durable writers for a new capture.
  func prepareRecording(
    directory: URL,
    initialSegmentIndexes: [MeetingAudioSource: Int] = [:],
    timelineOffset: TimeInterval = 0,
    onChunk: @escaping (MeetingAudioChunk) -> Void,
    onError: @escaping (Error) -> Void,
    onSystemAudioLost: @escaping (Bool) -> Void = { _ in }
  ) {
    self.onChunk = onChunk
    self.onError = onError
    self.onSystemAudioLost = onSystemAudioLost
    self.originPTS = nil
    systemTapPendingSamples.removeAll(keepingCapacity: true)
    systemTapSampleRate = nil
    systemTapNextStartTime = nil
    systemTimelineStart = nil
    systemWrittenFrames = 0
    systemNativeConverter = nil
    systemNativeFramer = nil
    systemNativeSampleRate = nil
    microphoneNativeConverter = nil
    microphoneNativeFramer = nil
    microphoneNativeSampleRate = nil
    systemFramer.reset()
    microphoneFramer.reset()
    microphoneWrittenEnd = 0
    resetFatalErrorState()
    self.systemWriter = MeetingAudioSegmentWriter(
      directory: directory,
      source: .systemAudio,
      initialSegmentIndex: initialSegmentIndexes[.systemAudio] ?? 0,
      timelineOffset: timelineOffset
    )
    self.microphoneWriter = MeetingAudioSegmentWriter(
      directory: directory,
      source: .microphone,
      initialSegmentIndex: initialSegmentIndexes[.microphone] ?? 0,
      timelineOffset: timelineOffset
    )
  }

  /// Starts the Core Audio tap; throws when it is unavailable so ScreenCaptureKit takes over.
  func startSystemTap(processIDs: [NSNumber], scope: MeetingApplicationScope?) throws {
    systemTap.samplesHandler = { [weak self] data, sampleRate, hostTime in
      self?.handleSystemTapData(data, sampleRate: sampleRate, hostTime: hostTime)
    }
    do {
      try systemTap.start(withProcessIDs: processIDs)
    } catch {
      systemTap.stop()
      isSystemTapCapturing = false
      throw error
    }
    isSystemTapCapturing = true
    systemQueue.sync {
      systemTapScope = scope
      systemTapProcessIDs = processIDs
      systemTapRecovery.reset()
      systemTapLost = false
      systemTapRecoveryActive = true
    }
  }

  /// A tap made before an output change or sleep may stop delivering, so rebuild it after
  /// either. Only listens; never changes the default device.
  private func startSystemTapRouteMonitoring() {
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      self?.scheduleSystemTapRebuild(reason: "output device changed")
    }
    var address = Self.defaultOutputDeviceAddress
    if AudioObjectAddPropertyListenerBlock(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      systemQueue,
      listener
    ) == noErr {
      systemQueue.sync { outputDeviceListener = listener }
    }
    let observer = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.systemQueue.async { self?.scheduleSystemTapRebuild(reason: "Mac woke") }
    }
    systemQueue.sync { wakeObserver = observer }
  }

  private static var defaultOutputDeviceAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
  }

  /// On systemQueue. A new route or wake earns a fresh set of retries.
  private func scheduleSystemTapRebuild(reason: String) {
    guard systemTapRecoveryActive else { return }
    systemTapRecovery.reset()
    scheduleSystemTapRebuild(after: Self.systemTapRebuildDebounce, reason: reason)
  }

  private func scheduleSystemTapRebuild(after delay: TimeInterval, reason: String) {
    pendingSystemTapRebuild?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.rebuildSystemTap(reason: reason)
    }
    pendingSystemTapRebuild = work
    systemQueue.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// On systemQueue. Stops the old tap before starting the new one, so audio never overlaps; the
  /// gap between them is padded in the saved file and left visible in chunk times.
  func rebuildSystemTap(reason: String) {
    guard systemTapRecoveryActive else { return }
    pendingSystemTapRebuild = nil
    systemTap.stop()
    flushSystemTapSamples()
    systemFramer.finish().forEach { onChunk?($0) }
    if let scope = systemTapScope {
      let current = MeetingDetector.audioProcessIDs(matching: scope)
      if !current.isEmpty { systemTapProcessIDs = current }
    }
    do {
      try systemTap.start(withProcessIDs: systemTapProcessIDs)
      systemTapRecovery.reset()
      AppLog.dictation.log("MeetingCapture: system audio tap rebuilt (\(reason))")
      if systemTapLost {
        systemTapLost = false
        onSystemAudioLost?(false)
      }
    } catch {
      AppLog.dictation.error(
        "MeetingCapture: system audio tap rebuild failed (\(reason)): \(error.localizedDescription)"
      )
      if let delay = systemTapRecovery.recordFailure(delays: systemTapRetryDelays) {
        scheduleSystemTapRebuild(after: delay, reason: reason)
      } else if !systemTapLost {
        systemTapLost = true
        onSystemAudioLost?(true)
      }
    }
  }

  /// On systemQueue: ends recovery first so no rebuild can start the tap again.
  private func stopSystemTap() {
    systemTapRecoveryActive = false
    pendingSystemTapRebuild?.cancel()
    pendingSystemTapRebuild = nil
    if let listener = outputDeviceListener {
      var address = Self.defaultOutputDeviceAddress
      AudioObjectRemovePropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject),
        &address,
        systemQueue,
        listener
      )
      outputDeviceListener = nil
    }
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    systemTap.stop()
  }

  func stop() async -> [String] {
    let stream = streamLock.withLock {
      let current = self.stream
      self.stream = nil
      return current
    }
    guard stream != nil || isSystemTapCapturing else { return [] }
    microphoneQueue.sync { stopMicrophoneStallWatch() }
    if let stream {
      try? await stream.stopCapture()
      if isSystemStreamOutputInstalled {
        try? stream.removeStreamOutput(self, type: .audio)
      }
      try? stream.removeStreamOutput(self, type: .microphone)
    }
    isSystemStreamOutputInstalled = false

    systemQueue.sync {
      stopSystemTap()
      flushSystemTapSamples()
      flushSystemNativeSamples()
      systemFramer.finish().forEach { onChunk?($0) }
      systemWriter?.finish()
    }
    microphoneQueue.sync {
      flushMicrophoneNativeSamples()
      microphoneFramer.finish().forEach { onChunk?($0) }
      microphoneWriter?.finish()
    }
    systemTap.samplesHandler = nil
    isSystemTapCapturing = false
    let files = (systemWriter?.filenames ?? []) + (microphoneWriter?.filenames ?? [])
    systemWriter = nil
    microphoneWriter = nil
    onChunk = nil
    onError = nil
    onSystemAudioLost = nil
    AppLog.dictation.log("MeetingCapture: stopped with \(files.count) durable audio segments")
    return files.sorted()
  }

  private func relativeTime(for sampleBuffer: CMSampleBuffer) -> TimeInterval {
    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    return relativeTime(forAbsoluteTime: pts)
  }

  private func relativeTime(forAbsoluteTime absoluteTime: TimeInterval) -> TimeInterval {
    originLock.lock()
    defer { originLock.unlock() }
    if originPTS == nil || !originPTS!.isFinite || !absoluteTime.isFinite {
      originPTS = absoluteTime
    }
    return max(0, absoluteTime - (originPTS ?? absoluteTime))
  }

  private func handleSystemTapData(
    _ data: Data,
    sampleRate: Double,
    hostTime: TimeInterval
  ) {
    guard sampleRate > 0, !data.isEmpty else { return }
    let samples = data.withUnsafeBytes { bytes -> [Float] in
      Array(bytes.bindMemory(to: Float.self))
    }
    guard !samples.isEmpty else { return }

    if let currentRate = systemTapSampleRate,
       abs(currentRate - sampleRate) > 0.5 {
      flushSystemTapSamples()
    }
    if systemTapSampleRate == nil {
      systemTapSampleRate = sampleRate
    }
    if systemTapNextStartTime == nil {
      systemTapNextStartTime = relativeTime(forAbsoluteTime: hostTime)
    }
    systemTapPendingSamples.append(contentsOf: samples)
    drainSystemTapSamples(includePartialFrame: false)
  }

  private func flushSystemTapSamples() {
    drainSystemTapSamples(includePartialFrame: true)
    systemTapPendingSamples.removeAll(keepingCapacity: true)
    systemTapSampleRate = nil
    systemTapNextStartTime = nil
  }

  private func drainSystemTapSamples(includePartialFrame: Bool) {
    guard let sampleRate = systemTapSampleRate,
          let frameStartTime = systemTapNextStartTime else { return }
    let nativeFrameCount = max(1, Int((sampleRate * 0.1).rounded()))
    var consumedSampleCount = 0
    var nextStartTime = frameStartTime

    while systemTapPendingSamples.count - consumedSampleCount >= nativeFrameCount
      || (includePartialFrame && systemTapPendingSamples.count > consumedSampleCount) {
      let available = systemTapPendingSamples.count - consumedSampleCount
      let sampleCount = min(nativeFrameCount, available)
      let endIndex = consumedSampleCount + sampleCount
      let nativeSamples = Array(systemTapPendingSamples[consumedSampleCount..<endIndex])
      do {
        let samples = try systemConverter.resample(nativeSamples, from: sampleRate)
        try appendSystemSamples(samples, startTime: nextStartTime)
      } catch {
        AppLog.dictation.error(
          "MeetingCapture: system tap sample failed: \(error.localizedDescription)"
        )
        reportFatalError(error)
        return
      }
      consumedSampleCount = endIndex
      nextStartTime += Double(sampleCount) / sampleRate
    }

    if consumedSampleCount == systemTapPendingSamples.count {
      systemTapPendingSamples.removeAll(keepingCapacity: true)
    } else if consumedSampleCount > 0 {
      systemTapPendingSamples = Array(systemTapPendingSamples.dropFirst(consumedSampleCount))
    }
    systemTapNextStartTime = nextStartTime
  }

  private func handle(_ sampleBuffer: CMSampleBuffer, source: MeetingAudioSource) {
    guard CMSampleBufferIsValid(sampleBuffer),
          CMSampleBufferDataIsReady(sampleBuffer) else { return }
    do {
      if source == .systemAudio {
        try handleSystemStreamSample(sampleBuffer)
        return
      }
      guard source == .microphone else { return }
      lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
      let nativeBuffer = try microphoneConverter.extractAVAudioPCMBuffer(from: sampleBuffer)
      let sampleRate = nativeBuffer.format.sampleRate
      if microphoneNativeSampleRate == nil
        || abs((microphoneNativeSampleRate ?? sampleRate) - sampleRate) > 0.5 {
        flushMicrophoneNativeSamples()
        microphoneNativeSampleRate = sampleRate
        microphoneNativeConverter = AudioConverter(sampleRate: sampleRate)
        microphoneNativeFramer = MeetingAudioChunkFramer(
          source: .microphone,
          sampleRate: sampleRate
        )
      }
      guard let nativeConverter = microphoneNativeConverter,
            let nativeFramer = microphoneNativeFramer else { return }
      let nativeSamples = try nativeConverter.resampleBuffer(nativeBuffer)
      let startTime = relativeTime(for: sampleBuffer)
      for chunk in nativeFramer.append(samples: nativeSamples, startTime: startTime) {
        try appendMicrophoneNativeChunk(chunk, sampleRate: sampleRate)
      }
    } catch {
      AppLog.dictation.error(
        "MeetingCapture: \(source.rawValue) sample failed: \(error.localizedDescription)"
      )
      reportFatalError(error)
    }
  }

  private func handleSystemStreamSample(_ sampleBuffer: CMSampleBuffer) throws {
    let nativeBuffer = try systemConverter.extractAVAudioPCMBuffer(from: sampleBuffer)
    let sampleRate = nativeBuffer.format.sampleRate
    if systemNativeSampleRate == nil
      || abs((systemNativeSampleRate ?? sampleRate) - sampleRate) > 0.5 {
      flushSystemNativeSamples()
      systemNativeSampleRate = sampleRate
      systemNativeConverter = AudioConverter(sampleRate: sampleRate)
      systemNativeFramer = MeetingAudioChunkFramer(
        source: .systemAudio,
        sampleRate: sampleRate
      )
    }
    guard let nativeConverter = systemNativeConverter,
          let nativeFramer = systemNativeFramer else { return }
    let nativeSamples = try nativeConverter.resampleBuffer(nativeBuffer)
    let startTime = relativeTime(for: sampleBuffer)
    for chunk in nativeFramer.append(samples: nativeSamples, startTime: startTime) {
      try appendSystemNativeChunk(chunk, sampleRate: sampleRate)
    }
  }

  private func flushSystemNativeSamples() {
    guard let sampleRate = systemNativeSampleRate,
          let nativeFramer = systemNativeFramer else { return }
    do {
      for chunk in nativeFramer.finish() {
        try appendSystemNativeChunk(chunk, sampleRate: sampleRate)
      }
    } catch {
      AppLog.dictation.error(
        "MeetingCapture: system audio sample flush failed: \(error.localizedDescription)"
      )
      reportFatalError(error)
    }
  }

  private func appendSystemNativeChunk(
    _ chunk: MeetingAudioChunk,
    sampleRate: Double
  ) throws {
    let samples = try systemConverter.resample(chunk.samples, from: sampleRate)
    try appendSystemSamples(samples, startTime: chunk.startTime)
  }

  private func appendSystemSamples(_ samples: [Float], startTime: TimeInterval) throws {
    guard !samples.isEmpty else { return }
    let rate = Double(MeetingAudioChunkFramer.sampleRate)
    let origin = systemTimelineStart ?? startTime
    systemTimelineStart = origin
    if startTime.isFinite {
      // Pads the whole gap, however long; gaps too short to count are carried until they add up.
      let gap = Int(((startTime - origin) * rate).rounded()) - systemWrittenFrames
      if Double(gap) / rate > MeetingAudioGapPadding.minimumGap {
        try appendSystemSilence(frames: gap)
      }
    }
    try systemWriter?.append(samples: samples)
    systemWrittenFrames += samples.count
    systemFramer.append(samples: samples, startTime: startTime).forEach { onChunk?($0) }
  }

  /// Writes silence in one-second blocks so a long outage never needs one huge buffer.
  private func appendSystemSilence(frames: Int) throws {
    let block = [Float](repeating: 0, count: MeetingAudioChunkFramer.sampleRate)
    var remaining = frames
    while remaining > 0 {
      let count = min(remaining, block.count)
      try systemWriter?.append(samples: count == block.count ? block : Array(block[..<count]))
      systemWrittenFrames += count
      remaining -= count
    }
  }

  private func flushMicrophoneNativeSamples() {
    guard let sampleRate = microphoneNativeSampleRate,
          let nativeFramer = microphoneNativeFramer else { return }
    do {
      for chunk in nativeFramer.finish() {
        try appendMicrophoneNativeChunk(chunk, sampleRate: sampleRate)
      }
    } catch {
      AppLog.dictation.error(
        "MeetingCapture: microphone sample flush failed: \(error.localizedDescription)"
      )
      reportFatalError(error)
    }
  }

  private func appendMicrophoneNativeChunk(
    _ chunk: MeetingAudioChunk,
    sampleRate: Double
  ) throws {
    let samples = try microphoneConverter.resample(chunk.samples, from: sampleRate)
    guard !samples.isEmpty else { return }
    let padding = MeetingAudioGapPadding.silenceSamples(
      writtenEnd: microphoneWrittenEnd,
      chunkStart: chunk.startTime,
      sampleRate: MeetingAudioChunkFramer.sampleRate
    )
    if padding > 0 {
      try microphoneWriter?.append(samples: [Float](repeating: 0, count: padding))
    }
    try microphoneWriter?.append(samples: samples)
    microphoneWrittenEnd = max(microphoneWrittenEnd, chunk.startTime)
      + Double(samples.count) / Double(MeetingAudioChunkFramer.sampleRate)
    microphoneFramer.append(samples: samples, startTime: chunk.startTime).forEach {
      onChunk?($0)
    }
  }

  private func reportFatalError(_ error: Error) {
    fatalErrorLock.lock()
    let shouldReport = !hasReportedFatalError
    hasReportedFatalError = true
    fatalErrorLock.unlock()
    if shouldReport {
      onError?(error)
    }
  }

  private func resetFatalErrorState() {
    fatalErrorLock.lock()
    hasReportedFatalError = false
    fatalErrorLock.unlock()
  }
}

extension MeetingCaptureService: SCStreamOutput {
  func stream(
    _ stream: SCStream,
    didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of outputType: SCStreamOutputType
  ) {
    // Only the installed stream writes: a replacement still starting, or one left from a
    // stopped meeting, must not feed this capture's files.
    guard currentStream === stream else { return }
    switch outputType {
    case .audio:
      handle(sampleBuffer, source: .systemAudio)
    case .microphone:
      handle(sampleBuffer, source: .microphone)
    default:
      break
    }
  }
}

extension MeetingCaptureService: SCStreamDelegate {
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    AppLog.dictation.error("MeetingCapture: stream stopped: \(error.localizedDescription)")
    guard !MeetingStreamRecovery.isPermanent(error) else {
      reportFatalError(error)
      return
    }
    Task { await self.recoverStream(stream, after: error, stopsMeetingWhenExhausted: true) }
  }
}

extension MeetingCaptureService {
  /// Uses the chosen microphone, or the next available one in the user's order when it is gone;
  /// System default leaves the choice to macOS.
  static func applyMicrophone(
    _ selection: AudioInputSelection,
    to configuration: SCStreamConfiguration
  ) {
    if case .deviceUID = selection,
       let uid = AudioDeviceManager.resolvedInputUID(for: selection) {
      configuration.microphoneCaptureDeviceID = uid
    } else {
      configuration.microphoneCaptureDeviceID = nil
    }
  }

  /// Restarts only the ScreenCaptureKit stream with bounded backoff. The tap, writers and
  /// timeline keep running; the outage is padded in the saved microphone file and stays visible
  /// in chunk times. When attempts run out, a real error stops the meeting as before.
  private func recoverStream(
    _ firstFailed: SCStream,
    after error: Error,
    stopsMeetingWhenExhausted: Bool
  ) async {
    let claimed = streamLock.withLock {
      guard !isRecoveringStream else {
        failedDuringRecovery = firstFailed
        return false
      }
      guard stream === firstFailed else { return false }
      isRecoveringStream = true
      return true
    }
    guard claimed, let filter = streamFilter, let configuration = streamConfiguration else {
      return
    }
    defer {
      streamLock.withLock {
        isRecoveringStream = false
        failedDuringRecovery = nil
      }
    }
    let failed = firstFailed
    let uptime = ProcessInfo.processInfo.systemUptime - streamStartedUptime
    var failures = MeetingStreamRecovery.failuresBefore(previous: streamFailures, uptime: uptime)
    let capturesSystemAudio = isSystemStreamOutputInstalled
    while let delay = MeetingStreamRecovery.delay(afterFailures: failures) {
      failures += 1
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      guard currentStream === failed else { return }
      markStreamGap(capturesSystemAudio: capturesSystemAudio)
      Self.applyMicrophone(AudioInputSelection.load(), to: configuration)
      let replacement = SCStream(filter: filter, configuration: configuration, delegate: self)
      do {
        if capturesSystemAudio {
          try replacement.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemQueue)
        }
        try replacement.addStreamOutput(
          self,
          type: .microphone,
          sampleHandlerQueue: microphoneQueue
        )
        try await replacement.startCapture()
      } catch {
        try? replacement.removeStreamOutput(self, type: .audio)
        try? replacement.removeStreamOutput(self, type: .microphone)
        AppLog.dictation.error(
          "MeetingCapture: stream restart \(failures) failed: \(error.localizedDescription)"
        )
        continue
      }
      let installed = streamLock.withLock {
        guard stream === failed else { return false }
        stream = replacement
        return true
      }
      guard installed else {
        // The meeting stopped while this stream was starting.
        try? await replacement.stopCapture()
        return
      }
      streamFailures = failures
      streamStartedUptime = ProcessInfo.processInfo.systemUptime
      // Released together with the check, so a stop from here on takes the normal path.
      let failedEarly = streamLock.withLock {
        let early = failedDuringRecovery === replacement
        isRecoveringStream = false
        failedDuringRecovery = nil
        return early
      }
      if failedEarly {
        // It stopped as soon as it started: carry on with the same bounded attempts.
        Task {
          await self.recoverStream(
            replacement,
            after: error,
            stopsMeetingWhenExhausted: stopsMeetingWhenExhausted
          )
        }
        return
      }
      // Armed now, so a replacement that never delivers is caught as a stall.
      microphoneQueue.async {
        self.lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
      }
      AppLog.dictation.log("MeetingCapture: stream restarted after \(failures) attempt(s)")
      return
    }
    // A recovery left over from a stopped meeting must not end the next one.
    guard currentStream === failed else { return }
    if stopsMeetingWhenExhausted {
      reportFatalError(error)
    } else {
      AppLog.dictation.error("MeetingCapture: stream restarts used up; still capturing what arrives")
    }
  }

  /// Ends the partial frames before the outage so resumed audio starts on its own timestamps.
  private func markStreamGap(capturesSystemAudio: Bool) {
    microphoneQueue.sync {
      flushMicrophoneNativeSamples()
      microphoneNativeSampleRate = nil
      microphoneFramer.finish().forEach { onChunk?($0) }
    }
    guard capturesSystemAudio else { return }
    systemQueue.sync {
      flushSystemNativeSamples()
      systemNativeSampleRate = nil
      systemFramer.finish().forEach { onChunk?($0) }
    }
  }

  /// A stream can stop delivering microphone audio without reporting an error; buffers flow
  /// even in silence or while muted, so a long pause means it stalled. One restart per stall,
  /// never stopping the meeting on its own.
  private func startMicrophoneStallWatch() {
    let timer = DispatchSource.makeTimerSource(queue: microphoneQueue)
    timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      let now = ProcessInfo.processInfo.systemUptime
      guard let last = self.lastMicrophoneBufferUptime,
            now - last >= MeetingStreamRecovery.microphoneStallTimeout,
            let stalled = self.currentStream else { return }
      self.lastMicrophoneBufferUptime = nil
      AppLog.dictation.error("MeetingCapture: microphone stalled; restarting the stream")
      Task {
        try? await stalled.stopCapture()
        await self.recoverStream(
          stalled,
          after: MeetingStreamStalledError(),
          stopsMeetingWhenExhausted: false
        )
      }
    }
    microphoneQueue.sync {
      lastMicrophoneBufferUptime = ProcessInfo.processInfo.systemUptime
      microphoneStallTimer = timer
    }
    timer.resume()
  }

  /// On microphoneQueue.
  private func stopMicrophoneStallWatch() {
    microphoneStallTimer?.cancel()
    microphoneStallTimer = nil
    lastMicrophoneBufferUptime = nil
  }
}
