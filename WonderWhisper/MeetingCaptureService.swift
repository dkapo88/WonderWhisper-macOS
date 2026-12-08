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

  var isCapturing: Bool { stream != nil || isSystemTapCapturing }

  func start(
    directory: URL,
    includedApplicationScope: MeetingApplicationScope? = nil,
    initialSegmentIndexes: [MeetingAudioSource: Int] = [:],
    timelineOffset: TimeInterval = 0,
    onChunk: @escaping (MeetingAudioChunk) -> Void,
    onError: @escaping (Error) -> Void,
    onSystemAudioLost: @escaping (Bool) -> Void = { _ in }
  ) async throws {
    guard stream == nil else { throw MeetingCaptureError.alreadyCapturing }
    // A warm dictation microphone is released before this returns; none is held during the meeting.
    NotificationCenter.default.post(name: .dictationMicrophoneClaim, object: true)
    defer { if !isCapturing { NotificationCenter.default.post(name: .dictationMicrophoneClaim, object: false) } }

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
    if case .deviceUID = inputSelection,
       let uid = AudioDeviceManager.resolvedInputUID(for: inputSelection) {
      configuration.microphoneCaptureDeviceID = uid
    }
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

    do {
      let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
      self.stream = stream
      if !isSystemTapCapturing {
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemQueue)
        isSystemStreamOutputInstalled = true
      }
      try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: microphoneQueue)
      try await stream.startCapture()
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
      self.stream = nil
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
    let stream = self.stream
    guard stream != nil || isSystemTapCapturing else { return [] }
    self.stream = nil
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
    NotificationCenter.default.post(name: .dictationMicrophoneClaim, object: false)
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
    reportFatalError(error)
  }
}
