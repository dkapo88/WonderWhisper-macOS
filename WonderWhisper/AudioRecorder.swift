import Foundation
import AVFoundation
import AVFAudio
import AudioToolbox
import Accelerate

/// How a dictation capture ended: the recording and whether `AVAudioRecorder` itself reported a
/// successful finish (false on its error path and on the 2 s safety timeout).
struct DictationCaptureStop: Equatable {
    var url: URL?
    var finishedSuccessfully: Bool
}

/// The capture surface `DictationController` drives. `AudioRecorder` is the only production
/// implementation; tests substitute a fake that writes a WAV file.
protocol DictationAudioCapturing: AnyObject {
    var captureProfile: AudioRecorder.CaptureProfile { get set }
    /// Frame levels of the recording in progress for the adaptive release tail; nil keeps the
    /// fixed tail.
    var releaseTailFrames: DictationReleaseTailFrames? { get }
    func startRecording() throws -> URL
    func stopRecording() -> URL?
    func stopRecordingAndWaitForFinish() async -> DictationCaptureStop
    func startStreamingPCM16(onFrame: @escaping (Data) -> Void) throws
    func stopStreamingPCM16()
}

extension DictationAudioCapturing {
    var releaseTailFrames: DictationReleaseTailFrames? { nil }
}

final class AudioRecorder: NSObject, DictationAudioCapturing {
    enum CaptureProfile {
        case standard16k            // default for cloud/local Whisper providers
    }

    private var recorder: AVAudioRecorder?
    private var levelTimer: Timer?
    private(set) var isRecording: Bool = false
    private(set) var isStreaming: Bool = false
    var onLevel: ((Float) -> Void)?
    /// Called once per recording, on the audio queue, when the mic is really delivering audio
    /// (`DictationFirstAudioGate`). The start chime waits for it; recording does not.
    var onFirstAudio: (() -> Void)?
    /// Called on the main queue when a route change left no working input (restart failed or
    /// retries ran out). The owner ends the dictation; stopping keeps the audio recorded so far.
    var onCaptureLost: (() -> Void)?
    /// True once the recording in progress has delivered first audio; reset at start and stop.
    var hasDeliveredFirstAudio: Bool { firstAudioLock.withLock { deliveredFirstAudio } }
    private let firstAudioLock = NSLock()
    private var deliveredFirstAudio = false
    private var previousDefaultInputUID: String?
    private var finishContinuation: CheckedContinuation<DictationCaptureStop, Never>?

    // Temporary file cleanup
    private static var lastCleanupTime: Date?
    private static let cleanupInterval: TimeInterval = 300  // 5 minutes

    // Live streaming support (NEW IMPLEMENTATION)
    private var audioEngine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var audioFormat: AVAudioFormat?
    private var audioConverter: AVAudioConverter?
    private let audioQueue = DispatchQueue(label: "com.wonderwhisper.audio.recording", qos: .userInitiated)
    private let audioQueueKey = DispatchSpecificKey<Void>()
    private var audioBufferList = [AVAudioPCMBuffer]()
    private var bufferIndex = 0
    private let maxBuffers = 10
    private let bufferLock = NSLock()  // Synchronize buffer access
    private var cleanupComplete = DispatchSemaphore(value: 1)  // Track cleanup completion

    // Audio processing callbacks
    private var onPCM16Frame: ((Data) -> Void)?

    // Current capture profile (selected by controller based on active provider)
    var captureProfile: CaptureProfile = .standard16k

    // Device-bound capture (the default path). `captureEngine` and `captureWriter` are only
    // touched on `audioQueue`; `usesLegacyCapture` is decided once per recording.
    /// Hidden fallback: `true` restores the AVAudioRecorder path that switches the system input.
    static let legacyCaptureKey = "audio.capture.legacyRecorder"
    private var usesLegacyCapture = false
    private var captureEngine: AVAudioEngine?
    private var captureWriter: DictationCaptureWriter?
    private var captureURL: URL?
    private var captureConfigObserver: NSObjectProtocol?
    private var captureRestarts = 0
    /// Bumped for every installed tap; buffers from an older tap are dropped.
    private var captureTapGeneration = 0
    private var monoInput = DictationMonoInput()
    private let levelLock = NSLock()
    private var pendingLevels: [Float] = []
    private var lastLevel: Float = 0
    private var firstAudioGate: DictationFirstAudioGate?
    private let tailFrames = DictationReleaseTailFrames()
    /// The legacy fallback records without frame levels, so it keeps the fixed tail.
    var releaseTailFrames: DictationReleaseTailFrames? { usesLegacyCapture ? nil : tailFrames }
    private var captureStartUptime: TimeInterval = 0
    private var captureSession = 0
    /// "Keep microphone warm": built at the first hold, dropped once the setting is Off
    /// (audio queue only).
    private var microphoneLinger: DictationMicrophoneLinger<AVAudioEngine>?
    var hasWarmMicrophoneLinger: Bool { audioQueue.sync { microphoneLinger != nil } }
    /// The microphone the recording in progress opened, for keeping it warm at stop.
    private var captureWarmKey: DictationMicrophoneLinger<AVAudioEngine>.Key?

    override init() {
        super.init()
        audioQueue.setSpecific(key: audioQueueKey, value: ())
    }

    // MARK: - Microphone Selection Override
    private func applyInputSelectionOverrideIfNeeded() {
        let selection = AudioInputSelection.load()
        switch selection {
        case .systemDefault:
            return
        case .deviceUID:
            guard let uid = AudioDeviceManager.resolvedInputUID(for: selection) else { return }
            let current = AudioDeviceManager.currentDefaultInputUID()
            if current != uid {
                previousDefaultInputUID = current
                if AudioDeviceManager.setSystemDefaultInput(toUID: uid) {
                    _ = AudioDeviceManager.waitForDefaultInputSwitch(toUID: uid, timeout: 1.0)
                    print("🎙️ Default input set to \(uid)")
                } else {
                    print("⚠️ Failed to set default input to \(uid)")
                }
            }
        }
    }

    private func restoreInputSelectionIfNeeded() {
        guard let prev = previousDefaultInputUID else { return }
        previousDefaultInputUID = nil
        if AudioDeviceManager.currentDefaultInputUID() != prev {
            _ = AudioDeviceManager.setSystemDefaultInput(toUID: prev)
            _ = AudioDeviceManager.waitForDefaultInputSwitch(toUID: prev, timeout: 1.0)
            print("🔁 Default input restored to \(prev)")
        }
    }

    // MARK: - Audio Format Configuration
    private func audioFormatSettings() -> (filename: String, settings: [String: Any]) {
        return ("wav", [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
    }

    func startRecording() throws -> URL {
        setDeliveredFirstAudio(false)
        usesLegacyCapture = AppConfig.defaults.bool(forKey: Self.legacyCaptureKey)
        guard usesLegacyCapture else { return try startDeviceBoundRecording() }
        audioQueue.sync { microphoneLinger?.release(reason: "legacy recorder") }
        return try startLegacyRecording()
    }

    private func startLegacyRecording() throws -> URL {
        // Periodically clean up old temporary recording files to prevent accumulation
        Self.cleanupOldTemporaryFilesIfNeeded()

        let tempDir = FileManager.default.temporaryDirectory

        // Determine filename and extension based on format
        let (filename, settings) = audioFormatSettings()
        let url = tempDir.appendingPathComponent("dictation_\(UUID().uuidString).\(filename)")

        // Apply microphone selection override before starting recording
        applyInputSelectionOverrideIfNeeded()
        var shouldRestoreInputOverride = true
        defer {
            if shouldRestoreInputOverride {
                restoreInputSelectionIfNeeded()
            }
        }

        recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder?.delegate = self
        recorder?.isMeteringEnabled = true
        guard recorder?.prepareToRecord() == true else {
            throw NSError(domain: "AudioRecorder", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "prepareToRecord failed"
            ])
        }
        shouldRestoreInputOverride = false
        recorder?.record()
        isRecording = true
        setDeliveredFirstAudio(true)
        onFirstAudio?()
        startLevelUpdates()

        // Raise input gain asynchronously unless voice processing (AGC) is enabled
        let voiceProcessingEnabled = AppConfig.defaults.bool(forKey: "audio.voiceProcessing.enabled")
        if !voiceProcessingEnabled {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AudioDeviceManager.raiseInputVolumeIfNeeded(for: AudioInputSelection.load())
            }
        }
        return url
    }

    func stopRecording() -> URL? {
        guard usesLegacyCapture else { return stopDeviceBoundRecording().url }
        guard isRecording, let recorder else { return nil }
        let url = recorder.url
        recorder.stop()
        isRecording = false
        stopLevelUpdates()

        // Restore previous microphone selection
        restoreInputSelectionIfNeeded()

        self.recorder = nil // release AudioQueue promptly to avoid device reconfig contention
        return url
    }

    /// Stops and waits for `AVAudioRecorder` to finish writing. `finishedSuccessfully` is true
    /// only when its finish delegate reported success; the safety timeout reports false.
    func stopRecordingAndWaitForFinish() async -> DictationCaptureStop {
        guard usesLegacyCapture else { return stopDeviceBoundRecording() }
        guard isRecording, let recorder else {
            return DictationCaptureStop(url: nil, finishedSuccessfully: false)
        }
        let url = recorder.url
        return await withCheckedContinuation { (cont: CheckedContinuation<DictationCaptureStop, Never>) in
            finishContinuation = cont
            self.recorder?.stop()
            isRecording = false
            stopLevelUpdates()

            // Restore previous microphone selection
            restoreInputSelectionIfNeeded()

            // Release AudioQueue resources as early as possible
            self.recorder = nil

            // In case the delegate doesn't fire (shouldn't happen), provide a safety timeout
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                if let c = self.finishContinuation {
                    self.finishContinuation = nil
                    AppLog.dictation.log("AudioRecorder: delegate did not fire in time, resuming with URL after safety timeout")
                    c.resume(returning: DictationCaptureStop(url: url, finishedSuccessfully: false))
                }
            }
        }
    }

    private func startLevelUpdates() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.recorder != nil else { return }
            self.levelTimer?.invalidate()
            self.levelTimer = nil
            self.onLevel?(0)
            guard self.isRecording else { return }

            // Match the overlay's 30 fps redraw so every drawn column has a fresh meter reading.
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self = self, self.isRecording, let r = self.recorder else { return }
                r.updateMeters()
                let avg = r.averagePower(forChannel: 0)
                let peak = r.peakPower(forChannel: 0)
                let level = Self.visualMeterLevel(averagePower: avg, peakPower: peak)
                self.onLevel?(level)
            }
            self.levelTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopLevelUpdates() {
        DispatchQueue.main.async { [weak self] in
            self?.levelTimer?.invalidate()
            self?.levelTimer = nil
            self?.onLevel?(0)
        }
    }

    /// Dictation is close-mic, so it runs several times hotter than the far-field
    /// meeting capture the shared curve was tuned for. Without headroom, normal speech
    /// clips at 1.0 and the bars sit permanently full.
    static let dictationHeadroom: Float = 2.6

    /// Converts AVAudioRecorder dB meters into the same linear amplitude domain
    /// `MeetingAudioMeter` works in, then applies the identical response curve, so
    /// dictation and the meeting bubble visualize audio the same way.
    private static func visualMeterLevel(averagePower: Float, peakPower: Float) -> Float {
        let rms = pow(10, averagePower / 20) / dictationHeadroom
        let peak = pow(10, peakPower / 20) / dictationHeadroom
        return MeetingAudioMeter.level(rms: rms, peak: peak)
    }

    private static func visualMeterLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.frameLength > 0 else { return 0 }
        let frameCount = Int(buffer.frameLength)
        let levels: (rms: Float, peak: Float)
        if let channels = buffer.floatChannelData {
            levels = rmsAndPeak(channels.pointee, count: frameCount)
        } else if let channels = buffer.int16ChannelData {
            // Widen once, measure, then scale the two results instead of every sample.
            var floats = [Float](repeating: 0, count: frameCount)
            vDSP_vflt16(channels.pointee, 1, &floats, 1, vDSP_Length(frameCount))
            let raw = floats.withUnsafeBufferPointer { values in
                values.baseAddress.map { rmsAndPeak($0, count: frameCount) } ?? (rms: 0, peak: 0)
            }
            let scale = Float(Int16.max)
            levels = (raw.rms / scale, raw.peak / scale)
        } else {
            return 0
        }

        return MeetingAudioMeter.level(
            rms: levels.rms / dictationHeadroom, peak: levels.peak / dictationHeadroom
        )
    }
}

// MARK: - Live Streaming (NEW IMPLEMENTATION - FIXED)
extension AudioRecorder {

    func startStreamingPCM16(onFrame: @escaping (Data) -> Void) throws {
        guard usesLegacyCapture else { return try attachStreamSink(onFrame) }
        // Force cleanup of any existing streaming session first and WAIT for it to complete
        if isStreaming {
            stopStreamingPCM16()
        }

        // Apply microphone selection override before starting streaming
        applyInputSelectionOverrideIfNeeded()

        isStreaming = true
        self.onPCM16Frame = onFrame

        bufferIndex = 0

        setupAudioEngine()

        // Validate engine was set up successfully before starting
        guard let engine = audioEngine else {
            print("❌ Audio engine setup failed - cannot start streaming")
            isStreaming = false
            onPCM16Frame = nil
            restoreInputSelectionIfNeeded()
            throw NSError(domain: "AudioRecorder", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Audio engine setup failed"
            ])
        }

        do {
            try engine.start()
            print("🎙 Streaming started at \(Date())")
        } catch {
            print("❌ Failed to start audio engine: \(error)")
            isStreaming = false
            teardownStreamingResources(logHealth: false)
            throw error
        }
    }

    // MARK: - Audio Engine Setup (NEW)
    private func setupAudioEngine() {
        let engine = AVAudioEngine()
        audioEngine = engine
        let node = engine.inputNode
        inputNode = node

        // Get input format and validate it
        let inputFormat = node.outputFormat(forBus: 0)
        print("🎤 Input format: \(inputFormat)")

        // Validate input format
        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
            print("❌ Invalid input audio format")
            audioEngine = nil
            inputNode = nil
            return
        }

        print("🎤 Hardware input sample rate: \(inputFormat.sampleRate) Hz")

        // Streaming providers expect stable PCM16 mono audio. Groq chunking and WAV headers
        // are built around 16 kHz, and Soniox accepts 16 kHz PCM directly.
        let targetSampleRate = 16_000.0
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: targetSampleRate,
                                         channels: 1,
                                         interleaved: false) else {
            print("❌ Failed to create audio format")
            audioEngine = nil
            inputNode = nil
            return
        }
        audioFormat = format
        audioConverter = AVAudioConverter(from: inputFormat, to: format)
        print("🎤 Streaming output sample rate: \(format.sampleRate) Hz")

        // Tap buffer size: ~100ms of hardware audio. xAI recommends 100ms PCM
        // frames, and AVAudioEngine may deliver larger buffers than requested, so
        // keep enough converted-frame capacity to avoid silent truncation.
        let bufferSize: AVAudioFrameCount = AVAudioFrameCount(inputFormat.sampleRate / 10)
        let nominalOutputFrames = Int(ceil(Double(bufferSize) * targetSampleRate / inputFormat.sampleRate))
        let outputBufferSize = AVAudioFrameCount(max(nominalOutputFrames + 256, 4_096))

        // Prepare audio buffers
        bufferLock.lock()
        audioBufferList.removeAll()
        for _ in 0..<maxBuffers {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: outputBufferSize) else {
                print("❌ Failed to create audio buffer")
                bufferLock.unlock()
                audioEngine = nil
                inputNode = nil
                audioFormat = nil
                return
            }
            audioBufferList.append(buffer)
        }
        bufferLock.unlock()

        // Install audio tap
        node.installTap(onBus: 0,
                            bufferSize: bufferSize,
                            format: inputFormat) { [weak self] buffer, audioTime in
            guard let self = self, self.isStreaming else { return }

            self.audioQueue.async {
                self.processAudioBuffer(buffer, at: audioTime)
            }
        }

        print("✅ Audio engine configured with \(maxBuffers) buffers at \(format.sampleRate) Hz")
    }

    // MARK: - Audio Processing (NEW)
    private func processAudioBuffer(_ buffer: AVAudioPCMBuffer, at _: AVAudioTime) {
        onLevel?(Self.visualMeterLevel(from: buffer))

        // Suppress low-energy buffers to reduce transmission of near-silence (optional)
        // Use user default to control RMS gate; default to 0 (disabled) for reliability
        let rmsGate = AppConfig.defaults.float(forKey: "audio.streaming.rmsGate")
        if rmsGate > 0, buffer.frameLength > 0, let floatChannels = buffer.floatChannelData {
            let frameCount = Int(buffer.frameLength)
            let channelPointer = floatChannels.pointee
            var energy: Float = 0
            for sampleIndex in 0..<frameCount {
                let sample = channelPointer[sampleIndex]
                energy += sample * sample
            }
            let rms = sqrtf(energy / Float(frameCount))
            if rms < rmsGate {
                return
            }
        }

        let expectedOutputFrames = Int(
            ceil(Double(buffer.frameLength) * 16_000.0 / buffer.format.sampleRate)
        )

        // Convert buffer to target format if needed
        guard let convertedBuffer = convertBuffer(buffer) else {
            print("❌ Buffer conversion failed")
            return
        }
        if expectedOutputFrames > 0 {
            let frameDeficit = expectedOutputFrames - Int(convertedBuffer.frameLength)
            if frameDeficit > max(32, expectedOutputFrames / 20) {
                print("⚠️ Streaming conversion under-emitted: produced=\(convertedBuffer.frameLength) expected≈\(expectedOutputFrames)")
            }
        }

        // Send audio data
        let audioData = bufferToData(convertedBuffer)
        onPCM16Frame?(audioData)
    }

    private func convertBuffer(_ inputBuffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        // Validate input buffer
        guard inputBuffer.frameLength > 0 else {
            return nil
        }

        guard let format = audioFormat else {
            print("❌ Audio format is nil during conversion")
            return nil
        }

        // Fast Path: If input format matches target format EXACTLY, return as-is.
        if inputBuffer.format.sampleRate == format.sampleRate &&
           inputBuffer.format.channelCount == 1 &&
           inputBuffer.format.commonFormat == .pcmFormatInt16 {
            return inputBuffer
        }

        guard let converter = audioConverter else {
            print("❌ Audio converter is nil during conversion")
            return nil
        }

        bufferLock.lock()
        defer { bufferLock.unlock() }
        guard !audioBufferList.isEmpty else { return nil }

        let outputBuffer = audioBufferList[bufferIndex % audioBufferList.count]
        bufferIndex = (bufferIndex + 1) % audioBufferList.count
        outputBuffer.frameLength = 0

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status == .error {
            print("❌ Buffer conversion failed: \(conversionError?.localizedDescription ?? "unknown error")")
            return nil
        }

        guard outputBuffer.frameLength > 0 else {
            return nil
        }

        return outputBuffer
    }

    private func bufferToData(_ buffer: AVAudioPCMBuffer) -> Data {
        guard let channelData = buffer.int16ChannelData else {
            print("⚠️ bufferToData: no int16ChannelData available")
            return Data()
        }

        guard buffer.frameLength > 0 else {
            print("⚠️ bufferToData: frameLength is 0")
            return Data()
        }

        let channelPointer = channelData.pointee
        let bytesPerChannel = Int(buffer.frameLength) * MemoryLayout<Int16>.size
        // For mono output, only use first channel
        return Data(bytes: channelPointer, count: bytesPerChannel)
    }

    func stopStreamingPCM16() {
        // Device-bound: the stream stays attached until stop has written the last frame to it.
        guard usesLegacyCapture else { isStreaming = false; return }
        guard isStreaming || audioEngine != nil || inputNode != nil else { return }

        cleanupComplete.wait()
        defer { cleanupComplete.signal() }

        let cleanup = { [weak self] in
            self?.teardownStreamingResources(logHealth: true)
        }

        if DispatchQueue.getSpecific(key: audioQueueKey) != nil {
            cleanup()
        } else {
            audioQueue.sync(execute: cleanup)
        }
    }

    private func teardownStreamingResources(logHealth: Bool) {
        isStreaming = false

        audioEngine?.stop()
        inputNode?.removeTap(onBus: 0)

        if logHealth {
            print("🛑 Streaming stopped")
        }

        restoreInputSelectionIfNeeded()

        audioEngine = nil
        inputNode = nil
        audioFormat = nil
        audioConverter = nil
        bufferLock.lock()
        audioBufferList.removeAll(keepingCapacity: false)
        bufferLock.unlock()
        onPCM16Frame = nil
    }
}

// MARK: - Device-Bound Capture
// One AVAudioEngine per dictation, bound to the chosen microphone on its own audio unit, so the
// Mac's default input never changes. A single tap feeds the backup WAV, the streaming sink and
// the level meter; nothing stays open between dictations unless "Keep microphone warm" is on.
extension AudioRecorder {
    /// The microphone to bind, or nil to follow the system default. Binding the device that is
    /// already the default is skipped, so the engine keeps following the system as before.
    static func uidToBind(resolvedUID: String?, systemDefaultUID: String?) -> String? {
        guard let resolvedUID, resolvedUID != systemDefaultUID else { return nil }
        return resolvedUID
    }

    private func startDeviceBoundRecording() throws -> URL {
        Self.cleanupOldTemporaryFilesIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictation_\(UUID().uuidString).\(audioFormatSettings().filename)")
        let opened = try openDictationMicrophone(url: url)
        captureURL = url
        isRecording = true
        startCaptureLevelUpdates()

        // Raise the gain only when the engine opened the intended mic, unless voice processing (AGC) is on
        if opened.actualUID != opened.uid {
            AppLog.dictation.warning("Capture opened a different microphone than intended; input gain left unchanged")
        } else if !AppConfig.defaults.bool(forKey: "audio.voiceProcessing.enabled") {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AudioDeviceManager.raiseInputVolumeIfNeeded(uid: opened.uid)
            }
        }
        return url
    }

    /// Starts capture on the resolved mic and returns its UID and the UID the engine actually
    /// opened. A mic the user chose gets one fallback by the same rules; no usable mic fails the
    /// start like any unavailable mic.
    private func openDictationMicrophone(url: URL) throws -> (uid: String, actualUID: String?) {
        let inputs = DictationInputRoute.Inputs.current(for: AudioInputSelection.load())
        // A warm engine for this microphone: open the file first, while the hold stays armed.
        var prepared: DictationCaptureWriter?
        if let uid = inputs.resolved, let linger = audioQueue.sync(execute: { warmLinger(create: false) }) {
            let bound = Self.uidToBind(resolvedUID: uid, systemDefaultUID: inputs.systemDefaultUID) != nil
            let key = DictationMicrophoneLinger<AVAudioEngine>.Key(uid: uid, bound: bound)
            prepared = linger.heldKey == key
                ? try? DictationCaptureWriter(fileURL: url, fileSettings: audioFormatSettings().settings) : nil
            let headset = inputs.devices.first { $0.uid == uid }?.route == .bluetooth
            if let writer = prepared, let opened = resumeWarmCapture(key: key, writer: writer, waitsForSignal: headset) {
                return opened
            }
            linger.release(reason: "not reusable for this dictation")
        }
        var candidate = inputs.resolved
        var failedUID: String?
        while let uid = candidate {
            do {
                let bindUID = Self.uidToBind(resolvedUID: uid, systemDefaultUID: inputs.systemDefaultUID)
                let deviceID = try bindUID.map { bindUID in
                    guard let id = AudioDeviceManager.deviceID(forUID: bindUID) else {
                        throw NSError(domain: "AudioRecorder", code: -6, userInfo: [
                            NSLocalizedDescriptionKey: "The microphone was disconnected"
                        ])
                    }
                    return id
                }
                let headset = inputs.devices.first { $0.uid == uid }?.route == .bluetooth
                let writer = prepared
                prepared = nil
                let actual = try startCaptureEngine(url: url, deviceID: deviceID, waitsForSignal: headset, writer: writer)
                // Kept warm only on the microphone it meant to open.
                captureWarmKey = actual.flatMap(AudioDeviceManager.deviceUID(from:)) == uid
                    ? .init(uid: uid, bound: bindUID != nil) : nil
                return (uid, actual.flatMap(AudioDeviceManager.deviceUID(from:)))
            } catch where failedUID == nil {
                AppLog.dictation.error("Capture on the resolved microphone failed: \(error.localizedDescription, privacy: .public)")
                failedUID = uid
                candidate = inputs.fallback(afterFailureOf: uid)
                if candidate == nil { throw error }
            }
        }
        throw NSError(domain: "AudioRecorder", code: -7, userInfo: [
            NSLocalizedDescriptionKey: "No microphone available"
        ])
    }

    /// Builds, binds and starts the engine, and returns the device it actually opened. Any failure
    /// tears everything down before throwing.
    private func startCaptureEngine(url: URL, deviceID: AudioDeviceID?, waitsForSignal: Bool, writer prepared: DictationCaptureWriter?) throws -> AudioDeviceID? {
        let writer = try prepared ?? DictationCaptureWriter(fileURL: url, fileSettings: audioFormatSettings().settings)
        let engine = AVAudioEngine()
        // Registered before start: a Bluetooth mic can change format right after it opens, and
        // the engine stops itself on that change. The handler runs on the audio queue, after this
        // setup, and ignores an engine that never became the capture engine.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            self?.audioQueue.async { self?.restartCaptureAfterRouteChange(engine) }
        }
        captureConfigObserver = observer
        return try audioQueue.sync {
            do {
                try Self.guardingObjCExceptions {
                    let input = engine.inputNode
                    if let deviceID { try Self.bind(input, to: deviceID) }
                    let format = input.outputFormat(forBus: 0)
                    guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
                        throw NSError(domain: "AudioRecorder", code: -3, userInfo: [
                            NSLocalizedDescriptionKey: "Microphone reported no usable audio format"
                        ])
                    }
                    self.installCaptureTap(on: input, sampleRate: format.sampleRate)
                    engine.prepare()
                    try engine.start()
                    AppLog.dictation.log("Capture started rate=\(format.sampleRate, privacy: .public) channels=\(format.channelCount, privacy: .public) bound=\(deviceID != nil, privacy: .public)")
                }
            } catch {
                try? Self.guardingObjCExceptions {
                    engine.inputNode.removeTap(onBus: 0)
                    engine.stop()
                }
                _ = writer.finish()
                NotificationCenter.default.removeObserver(observer)
                throw error
            }
            return beginCaptureSession(on: engine, writer: writer, waitsForSignal: waitsForSignal)
        }
    }

    /// Per-dictation state for an engine that is running with a fresh capture tap, cold or warm.
    /// Audio queue only.
    private func beginCaptureSession(on engine: AVAudioEngine, writer: DictationCaptureWriter, waitsForSignal: Bool) -> AudioDeviceID? {
        captureEngine = engine
        captureWriter = writer
        captureRestarts = 0
        monoInput = DictationMonoInput()
        captureSession += 1
        captureStartUptime = DictationClock.now()
        firstAudioGate = DictationFirstAudioGate(waitsForSignal: waitsForSignal)
        tailFrames.reset()
        let session = captureSession
        audioQueue.asyncAfter(deadline: .now() + DictationFirstAudioGate.bluetoothCap) { [weak self] in
            guard let self, self.captureSession == session else { return }
            self.observeFirstAudio(rmsDBFS: nil)
        }
        lastLevel = 0
        levelLock.lock(); pendingLevels.removeAll(); levelLock.unlock()
        return Self.boundDevice(of: engine.inputNode)
    }

    /// ~20 ms taps: stopping drops the tap's undelivered partial buffer, so a short tap keeps the
    /// release tail whole (the writer batches streaming back to ~100 ms). The format is left nil
    /// so the tap follows whatever the device delivers; the writer adapts per buffer.
    private func installCaptureTap(on input: AVAudioInputNode, sampleRate: Double) {
        captureTapGeneration += 1
        let generation = captureTapGeneration
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(sampleRate / 50), format: nil) { [weak self] buffer, when in
            // Host time says when the audio was captured, which the release tail compares with
            // the key-up time; arrival time would be a tap late.
            let capturedAt = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil
            self?.audioQueue.async { self?.consumeCaptureBuffer(buffer, capturedAt: capturedAt, generation: generation) }
        }
    }

    private func consumeCaptureBuffer(_ input: AVAudioPCMBuffer, capturedAt: TimeInterval?, generation: Int) {
        guard let writer = captureWriter, generation == captureTapGeneration,
              let buffer = monoInput.mono(input) else { return }
        // One meter level per ~1/30 s of audio, however large a buffer the engine delivered.
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let levels = Self.meterLevels(of: buffer, slices: max(1, Int((seconds * 30).rounded())))
        levelLock.lock()
        pendingLevels.append(contentsOf: levels)
        if pendingLevels.count > 6 { pendingLevels.removeFirst(pendingLevels.count - 6) }
        levelLock.unlock()
        if let channel = buffer.floatChannelData?[0] {
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            if firstAudioGate != nil { observeFirstAudio(rmsDBFS: DictationFirstAudioGate.rmsDBFS(samples)) }
            // Without a capture time the frames cannot be placed against key-up: skip them, and
            // the tail stays fixed.
            if let capturedAt {
                appendTailFrames(samples, sampleRate: buffer.format.sampleRate, capturedAt: capturedAt)
            }
        }
        writer.append(buffer)
    }

    /// 20 ms frame levels for the adaptive release tail. A remainder shorter than a frame is
    /// skipped, so delivered audio is never overestimated.
    private func appendTailFrames(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double, capturedAt: TimeInterval) {
        let frameLength = max(1, Int(sampleRate * DictationReleaseTail.frameSeconds))
        for start in stride(from: 0, through: samples.count - frameLength, by: frameLength) {
            let level = DictationFirstAudioGate.rmsDBFS(UnsafeBufferPointer(rebasing: samples[start..<start + frameLength]))
            tailFrames.append(DictationReleaseTail.Frame(start: capturedAt + Double(start) / sampleRate, levelDBFS: level))
        }
    }

    /// Feeds the first-audio gate (audio queue only) and reports the moment it opens.
    private func observeFirstAudio(rmsDBFS: Float?) {
        guard var gate = firstAudioGate else { return }
        let opened = gate.observe(rmsDBFS: rmsDBFS, secondsSinceStart: DictationClock.now() - captureStartUptime)
        firstAudioGate = gate.isOpen ? nil : gate
        if opened {
            setDeliveredFirstAudio(true)
            onFirstAudio?()
        }
    }

    private func setDeliveredFirstAudio(_ value: Bool) {
        firstAudioLock.withLock { deliveredFirstAudio = value }
    }

    /// A route change (AirPods switching profile, a mic unplugged) stops the engine. Restart on
    /// the new format (at most 3 times per dictation, so a flapping device cannot loop); if that
    /// fails, the dictation is ended through `onCaptureLost`, keeping everything already written.
    private func restartCaptureAfterRouteChange(_ engine: AVAudioEngine?) {
        if let engine, microphoneLinger?.release(ifHolding: engine) == true { return }
        guard let engine, engine === captureEngine else { return }
        do {
            guard captureRestarts < 3 else {
                throw NSError(domain: "AudioRecorder", code: -8, userInfo: [
                    NSLocalizedDescriptionKey: "Repeated route changes"
                ])
            }
            captureRestarts += 1
            try Self.guardingObjCExceptions {
                let input = engine.inputNode
                input.removeTap(onBus: 0)
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
                    throw NSError(domain: "AudioRecorder", code: -4, userInfo: [
                        NSLocalizedDescriptionKey: "No usable input after the route change"
                    ])
                }
                self.installCaptureTap(on: input, sampleRate: format.sampleRate)
                engine.prepare()
                try engine.start()
            }
            AppLog.dictation.log("Capture restarted after a route change")
        } catch {
            AppLog.dictation.error("Capture lost after a route change; ending the dictation: \(error.localizedDescription, privacy: .public)")
            try? Self.guardingObjCExceptions { engine.stop() }
            DispatchQueue.main.async { [weak self] in self?.onCaptureLost?() }
        }
    }

    /// Stops the engine, flushes the converter and closes the WAV. `finishedSuccessfully` is
    /// true when the file was written and closed without an error.
    private func stopDeviceBoundRecording() -> DictationCaptureStop {
        guard isRecording else { return DictationCaptureStop(url: nil, finishedSuccessfully: false) }
        // The hold reads the setting again; Off here skips it.
        let warmKey = DictationMicrophoneWarmth.current() == .off ? nil : captureWarmKey
        captureWarmKey = nil
        if warmKey == nil, let observer = captureConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            captureConfigObserver = nil
        }
        // One sequence on the audio queue: remove the tap, let every buffer it already queued
        // reach the file and the stream, then finish the writer, which detaches the stream last.
        audioQueue.sync {
            if let engine = captureEngine, let warmKey {
                if !holdWarm(engine, key: warmKey) { Self.stopWarmEngine(engine, observer: nil) }
            } else if let engine = captureEngine {
                _ = warmLinger(create: false)
                try? Self.guardingObjCExceptions {
                    engine.inputNode.removeTap(onBus: 0)
                    engine.stop()
                }
            }
            captureEngine = nil
            if let observer = captureConfigObserver {
                NotificationCenter.default.removeObserver(observer)
                captureConfigObserver = nil
            }
        }
        let finished: Bool = audioQueue.sync {
            firstAudioGate = nil
            setDeliveredFirstAudio(false)
            defer { captureWriter = nil }
            return captureWriter?.finish() ?? false
        }
        isRecording = false
        isStreaming = false
        stopLevelUpdates()
        let url = captureURL
        captureURL = nil
        return DictationCaptureStop(url: url, finishedSuccessfully: finished)
    }

    /// The linger while the setting is on, built at the first hold; Off drops it, releasing any
    /// warm engine, so nothing of the feature stays alive (audio queue only).
    private func warmLinger(create: Bool) -> DictationMicrophoneLinger<AVAudioEngine>? {
        guard DictationMicrophoneWarmth.current() != .off else {
            microphoneLinger?.release(reason: "setting off")
            microphoneLinger = nil
            return nil
        }
        if create, microphoneLinger == nil {
            microphoneLinger = DictationMicrophoneLinger { engine, observer in
                AudioRecorder.stopWarmEngine(engine, observer: observer)
            }
        }
        return microphoneLinger
    }

    /// Keeps the stopped dictation's engine running for "Keep microphone warm": the capture tap is
    /// swapped for one that drops every buffer on the render thread, so nothing is written,
    /// metered or streamed, and the input stays open. Only an engine running on the intended
    /// microphone is kept. False leaves the engine for the caller to stop.
    private func holdWarm(_ engine: AVAudioEngine, key: DictationMicrophoneLinger<AVAudioEngine>.Key) -> Bool {
        guard let linger = warmLinger(create: true) else { return false }
        let held = linger.hold(engine, key: key, observer: captureConfigObserver) {
            let input = engine.inputNode
            guard engine.isRunning, Self.inputUID(of: input) == key.uid else { return false }
            return (try? Self.guardingObjCExceptions {
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 4_096, format: nil) { _, _ in }
            }) != nil
        }
        if held { captureConfigObserver = nil }
        return held
    }

    /// The commit step of a warm start, with the new file already open: takes the hold (which
    /// refuses an expired, changed or claimed one), checks the engine still runs on the intended
    /// input with a usable format, and installs the capture tap. Nil sends the start cold with the
    /// same writer; a taken engine that fails is stopped first.
    private func resumeWarmCapture(
        key: DictationMicrophoneLinger<AVAudioEngine>.Key, writer: DictationCaptureWriter, waitsForSignal: Bool
    ) -> (uid: String, actualUID: String?)? {
        audioQueue.sync {
            guard let (engine, observer) = microphoneLinger?.take(matching: key) else { return nil }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard engine.isRunning, Self.inputUID(of: input) == key.uid, format.sampleRate.isFinite,
                  format.sampleRate > 0, format.channelCount > 0, (try? Self.guardingObjCExceptions {
                      input.removeTap(onBus: 0)
                      self.installCaptureTap(on: input, sampleRate: format.sampleRate)
                  }) != nil else {
                Self.stopWarmEngine(engine, observer: observer)
                AppLog.dictation.log("Warm microphone not reusable, starting cold")
                return nil
            }
            captureConfigObserver = observer
            captureWarmKey = key
            let actual = beginCaptureSession(on: engine, writer: writer, waitsForSignal: waitsForSignal)
            AppLog.dictation.log("Capture resumed on the warm microphone")
            return (key.uid, actual.flatMap(AudioDeviceManager.deviceUID(from:)))
        }
    }

    private static func inputUID(of input: AVAudioInputNode) -> String? {
        boundDevice(of: input).flatMap(AudioDeviceManager.deviceUID(from:))
    }

    /// Stops a warm engine the linger released, on any thread. The stop runs even if removing the
    /// tap throws.
    private static func stopWarmEngine(_ engine: AVAudioEngine, observer: NSObjectProtocol?) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        try? guardingObjCExceptions { engine.inputNode.removeTap(onBus: 0) }
        try? guardingObjCExceptions { engine.stop() }
    }

    /// Streaming engines share the running capture instead of opening a second one.
    private func attachStreamSink(_ onFrame: @escaping (Data) -> Void) throws {
        let attached: Bool = audioQueue.sync {
            guard let writer = captureWriter else { return false }
            writer.streamSink = onFrame
            return true
        }
        guard attached else {
            throw NSError(domain: "AudioRecorder", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Streaming needs an active recording"
            ])
        }
        isStreaming = true
    }

    /// Same 30 fps cadence as the legacy meter timer. Each tick shows the next queued slice
    /// level and holds the last one when the engine delivers less often.
    private func startCaptureLevelUpdates() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.levelTimer?.invalidate()
            self.onLevel?(0)
            guard self.isRecording else { return }
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self, self.isRecording else { return }
                self.levelLock.lock()
                if !self.pendingLevels.isEmpty { self.lastLevel = self.pendingLevels.removeFirst() }
                let level = self.lastLevel
                self.levelLock.unlock()
                self.onLevel?(level)
            }
            self.levelTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// Meter levels for consecutive equal slices of a mono buffer, on the dictation curve.
    static func meterLevels(of buffer: AVAudioPCMBuffer, slices: Int) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0, slices > 0, let channel = buffer.floatChannelData?.pointee else { return [] }
        let sliceLength = max(1, frames / slices)
        return stride(from: 0, to: frames, by: sliceLength).prefix(slices).map { start in
            let end = min(frames, start + sliceLength)
            let (rms, peak) = rmsAndPeak(channel + start, count: end - start)
            return MeetingAudioMeter.level(
                rms: rms / dictationHeadroom, peak: peak / dictationHeadroom
            )
        }
    }

    /// RMS and peak magnitude of `count` samples, one vectorised pass each.
    static func rmsAndPeak(
        _ samples: UnsafePointer<Float>, count: Int
    ) -> (rms: Float, peak: Float) {
        guard count > 0 else { return (0, 0) }
        var rms: Float = 0
        var peak: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        return (rms, peak)
    }

    private static func bind(_ input: AVAudioInputNode, to deviceID: AudioDeviceID) throws {
        guard let unit = input.audioUnit else {
            throw NSError(domain: "AudioRecorder", code: -5, userInfo: [
                NSLocalizedDescriptionKey: "Input has no audio unit"
            ])
        }
        var device = deviceID
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Could not select the microphone (\(status))"
            ])
        }
    }

    private static func boundDevice(of input: AVAudioInputNode) -> AudioDeviceID? {
        guard let unit = input.audioUnit else { return nil }
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size
        )
        return status == noErr ? device : nil
    }

    /// Runs `body`, turning an Objective-C exception from AVAudioEngine into a thrown error.
    /// `body` is escaping on purpose: an exception leaks the wrapping block, which a
    /// `withoutActuallyEscaping` closure would turn into a crash.
    static func guardingObjCExceptions(_ body: @escaping () throws -> Void) throws {
        var thrown: Error?
        _ = try ObjCExceptionHandler.catchException {
            do { try body() } catch { thrown = error }
            return NSNull()
        }
        if let thrown { throw thrown }
    }
}

// MARK: - Extensions
extension AudioRecorder: AVAudioRecorderDelegate {
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        // Resume any waiter with the final URL (even if not successful, caller can decide)
        if let c = finishContinuation {
            finishContinuation = nil
            c.resume(returning: DictationCaptureStop(url: recorder.url, finishedSuccessfully: flag))
        }
    }
}

// MARK: - Extensions
// Note: Date extension removed to avoid infinite recursion

// MARK: - Temporary File Cleanup
extension AudioRecorder {
    /// Clean up old temporary recording files to prevent disk accumulation
    /// Only runs if cleanup interval has elapsed since last cleanup
    private static func cleanupOldTemporaryFilesIfNeeded() {
        // Check if cleanup is needed based on interval
        let now = Date()
        if let lastCleanup = lastCleanupTime,
           now.timeIntervalSince(lastCleanup) < cleanupInterval {
            return
        }
        
        lastCleanupTime = now
        
        // Perform cleanup in background to avoid blocking recording start
        DispatchQueue.global(qos: .utility).async {
            cleanupOldTemporaryFiles()
        }
    }
    
    /// Remove temporary recording files older than 1 hour
    private static func cleanupOldTemporaryFiles() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        
        // Look for files matching our naming pattern
        let oneHourAgo = Date().addingTimeInterval(-3600)
        
        guard let enumerator = fm.enumerator(
            at: tempDir,
            includingPropertiesForKeys: [.creationDateKey, .nameKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return }
        
        var deletedCount = 0
        var deletedBytes: Int64 = 0
        
        for case let fileURL as URL in enumerator {
            let filename = fileURL.lastPathComponent
            
            // Only process our temporary recording files and Groq streaming chunks
            guard filename.hasPrefix("dictation_") || 
                  filename.hasPrefix("chunk_") || 
                  filename.hasPrefix("final_chunk_") ||
                  filename.hasPrefix("warmup_") else {
                continue
            }
            
            // Check creation date
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.creationDateKey, .fileSizeKey]),
                  let creationDate = resourceValues.creationDate else {
                continue
            }
            
            // Delete files older than 1 hour
            if creationDate < oneHourAgo {
                let fileSize = resourceValues.fileSize ?? 0
                if (try? fm.removeItem(at: fileURL)) != nil {
                    deletedCount += 1
                    deletedBytes += Int64(fileSize)
                }
            }
        }
        
        if deletedCount > 0 {
            let mbDeleted = Double(deletedBytes) / 1_048_576.0
            print("🧹 Cleaned up \(deletedCount) old temporary recording files (\(String(format: "%.2f", mbDeleted)) MB)")
        }
    }
}
