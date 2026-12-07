import Foundation
import CoreGraphics

/// Core state machine, signal processor, and continuous spring animator for the Recording Bar.
///
/// Designed as a self-contained drop-in model:
/// - Feed scalar audio levels (`0...1`) via `pushAudioLevel(_:)` (and optional FFT via `pushAudioSpectrum(_:)`).
/// - Drive lifecycle transitions via `transition(to:mode:)`. Every transition is 100% interruptible
///   from any mid-flight state because all visual dimensions, opacities, morphs, and colors are
///   integrated through continuous second-order springs.
/// - Call `step(dt:)` from a `CADisplayLink` (live) or fixed-timestep loop (offscreen rendering).
public final class RecordingBarModel: @unchecked Sendable {
    public private(set) var state: RecordingBarState = .hidden
    public private(set) var mode: RecordingBarMode = .dictation()
    public var appearance: RecordingBarAppearance
    public var interaction = RecordingBarInteraction()

    public private(set) var analyzer = AudioSignalAnalyzer()
    public private(set) var filament = FilamentPhysics()

    /// Elapsed active recording duration in seconds (pauses while `.paused`, resets on fresh `.appearing`).
    public private(set) var elapsedRecordingSeconds: Double = 0
    /// Time elapsed since entering the current state.
    public private(set) var stateElapsed: Double = 0
    /// Total animation clock.
    public private(set) var clock: Double = 0

    /// Whether auto-switching between `.listening` and `.speaking` from live audio levels is enabled.
    public var autoDetectSpeech: Bool = true

    // MARK: - Continuous Spring-Animated Visual Parameters

    /// Current capsule width in points (124 pt at rest; blooms briefly on appear/hover/status).
    public private(set) var widthSpring: SpringValue
    /// Current capsule height in points (28 pt at rest; contracts smoothly on appear/dismiss).
    public private(set) var heightSpring: SpringValue
    /// Uniform scale factor (0.72 -> 1.0 on appear, 1.0 -> 0.82 on dismiss).
    public private(set) var scaleSpring: SpringValue
    /// Vertical drop-in offset in points (-6 pt from menu bar -> 0 pt resting).
    public private(set) var offsetYSpring: SpringValue
    /// Overall capsule opacity (`0...1`).
    public private(set) var opacitySpring: SpringValue
    /// Interior content opacity (`0...1`) — fades in slightly after capsule unfurls so nothing squashes.
    public private(set) var contentOpacitySpring: SpringValue
    /// Flanking Cancel/Finish controls visibility (`0...1`).
    public private(set) var controlsMixSpring: SpringValue
    /// Cancel-only visibility during `.processing` (`0...1`).
    public private(set) var cancelOnlyMixSpring: SpringValue

    // Extra #1: Brief Mode/Prompt banner bloom on appear (~1.15 s), then glides back to 124 pt rest.
    public private(set) var modeBannerMixSpring: SpringValue
    // Extra #2: Hover-revealed compact tabular elapsed timer (`0:08`).
    public private(set) var hoverTimerMixSpring: SpringValue

    // State morph blenders (`0...1`), continuously spring-interpolated for zero-pop transitions.
    public private(set) var filamentMixSpring: SpringValue
    public private(set) var processingMixSpring: SpringValue
    public private(set) var pauseMixSpring: SpringValue
    public private(set) var doneMixSpring: SpringValue
    public private(set) var checkDrawSpring: SpringValue
    public private(set) var errorMixSpring: SpringValue
    public private(set) var cancelMixSpring: SpringValue
    public private(set) var statusLabelMixSpring: SpringValue

    // Error horizontal shudder oscillator (damped spring kicked with impulse on `.error`).
    public private(set) var shakeSpring: SpringValue
    // Specular rim sweep progress (`0...1`) for appear & done gleams.
    public private(set) var rimSweepProgress: Double = 1.0
    public private(set) var rimSweepActive: Bool = false

    // Smoothly interpolated semantic accent & secondary ramp colors.
    public private(set) var primaryAccentSpring: SpringRGB
    public private(set) var secondaryAccentSpring: SpringRGB
    public private(set) var glowIntensitySpring: SpringValue

    // Preserved last displayed status label so cross-fades never blank abruptly mid-transition.
    public private(set) var displayedStatusText: String = ""
    public private(set) var displayedModeText: String = "Dictation"

    // Banner duration on appear before tucking back to compact 124 pt rest.
    private let modeBannerDuration: Double = 1.15
    private var modeBannerRemaining: Double = 0
    private var appearSettlePending: Bool = false
    private var contentFadeDelay: Double = 0

    /// Formatted elapsed recording duration (`M:SS`), e.g. `"0:09"`.
    public var formattedElapsedTime: String {
        let total = max(0, Int(floor(elapsedRecordingSeconds)))
        let minutes = total / 60
        let seconds = total % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Progress around a 60-second loop (`0...1`) rendered as a subtle micro-arc on the Finish ring.
    public var minuteRingProgress: Double {
        guard elapsedRecordingSeconds > 0 else { return 0 }
        let mod = elapsedRecordingSeconds.truncatingRemainder(dividingBy: 60.0)
        return mod / 60.0
    }

    public init(
        appearance: RecordingBarAppearance = RecordingBarAppearance(),
        mode: RecordingBarMode = .dictation()
    ) {
        self.appearance = appearance
        self.mode = mode
        self.displayedModeText = mode.displayLabel

        let initialColors = RecordingBarPalette.accentPair(for: .listening, mode: mode, scheme: appearance.colorScheme)

        self.widthSpring = .make(value: 30, response: 0.36, dampingRatio: 0.80)
        self.heightSpring = .make(value: 14, response: 0.34, dampingRatio: 0.82)
        self.scaleSpring = .make(value: 0.72, response: 0.34, dampingRatio: 0.80)
        self.offsetYSpring = .make(value: -7, response: 0.34, dampingRatio: 0.82)
        self.opacitySpring = .make(value: 0, response: 0.18, dampingRatio: 1.0)
        self.contentOpacitySpring = .make(value: 0, response: 0.20, dampingRatio: 1.0)
        self.controlsMixSpring = .make(value: 0, response: 0.24, dampingRatio: 1.0)
        self.cancelOnlyMixSpring = .make(value: 0, response: 0.24, dampingRatio: 1.0)

        self.modeBannerMixSpring = .make(value: 0, response: 0.30, dampingRatio: 0.90)
        self.hoverTimerMixSpring = .make(value: 0, response: 0.26, dampingRatio: 0.88)

        self.filamentMixSpring = .make(value: 1, response: 0.26, dampingRatio: 0.94)
        self.processingMixSpring = .make(value: 0, response: 0.30, dampingRatio: 0.92)
        self.pauseMixSpring = .make(value: 0, response: 0.24, dampingRatio: 0.95)
        self.doneMixSpring = .make(value: 0, response: 0.26, dampingRatio: 0.86)
        self.checkDrawSpring = .make(value: 0, response: 0.32, dampingRatio: 0.84)
        self.errorMixSpring = .make(value: 0, response: 0.22, dampingRatio: 0.90)
        self.cancelMixSpring = .make(value: 0, response: 0.22, dampingRatio: 0.95)
        self.statusLabelMixSpring = .make(value: 0, response: 0.24, dampingRatio: 0.95)

        self.shakeSpring = .make(value: 0, response: 0.11, dampingRatio: 0.26)
        self.primaryAccentSpring = SpringRGB(color: initialColors.primary, response: 0.28, dampingRatio: 1.0)
        self.secondaryAccentSpring = SpringRGB(color: initialColors.secondary, response: 0.28, dampingRatio: 1.0)
        self.glowIntensitySpring = .make(value: 0.08, response: 0.26, dampingRatio: 1.0)
    }

    // MARK: - Inputs (Drop-in compatible with DictationViewModel)

    public func pushAudioLevel(_ level: Double) {
        analyzer.pushLevel(level)
    }

    public func pushAudioSpectrum(_ bands: [Double]) {
        analyzer.pushSpectrum(bands)
    }

    public func setMode(_ newMode: RecordingBarMode, flashBanner: Bool = false) {
        mode = newMode
        displayedModeText = newMode.displayLabel
        if flashBanner && state.isActiveCapture {
            modeBannerRemaining = modeBannerDuration
        }
        refreshColorTargets()
    }

    /// Transitions to a new lifecycle state without ever popping or discarding momentum.
    public func transition(to newState: RecordingBarState, mode newMode: RecordingBarMode? = nil) {
        let previousState = state
        if let newMode {
            mode = newMode
            displayedModeText = newMode.displayLabel
        }
        state = newState
        stateElapsed = 0

        if let label = newState.statusLabel {
            displayedStatusText = label
        }

        switch newState {
        case .hidden:
            appearSettlePending = false
            modeBannerRemaining = 0
            elapsedRecordingSeconds = 0
            analyzer.reset()
            filament.reset()
            opacitySpring.snap(to: 0)
            contentOpacitySpring.snap(to: 0)
            widthSpring.snap(to: 30)
            heightSpring.snap(to: 14)
            scaleSpring.snap(to: 0.72)
            offsetYSpring.snap(to: -7)

        case .appearing:
            let wasHidden = (previousState == .hidden)
            if wasHidden || previousState == .dismissing {
                elapsedRecordingSeconds = 0
                analyzer.reset()
                filament.reset()
            }
            if wasHidden {
                if appearance.reduceMotion {
                    widthSpring.snap(to: Double(RecordingBarMetrics.restingWidth))
                    heightSpring.snap(to: Double(RecordingBarMetrics.restingHeight))
                    scaleSpring.snap(to: 1.0)
                    offsetYSpring.snap(to: 0)
                    opacitySpring.snap(to: 0)
                    contentOpacitySpring.snap(to: 0)
                } else {
                    widthSpring.snap(to: 32)
                    heightSpring.snap(to: 14)
                    scaleSpring.snap(to: 0.76)
                    offsetYSpring.snap(to: -6.5)
                    opacitySpring.snap(to: 0)
                    contentOpacitySpring.snap(to: 0)
                    widthSpring.velocity = 140
                }
            }
            // Start with brief contextual Mode Banner bloom (Extra #1), then settle to 124 pt rest.
            modeBannerRemaining = appearance.reduceMotion ? 0.9 : modeBannerDuration
            appearSettlePending = true
            contentFadeDelay = wasHidden && !appearance.reduceMotion ? 0.08 : 0.0
            triggerRimSweep()
            if !appearance.reduceMotion {
                filament.pluck(centerU: 0.5, strength: 4.2, width: 0.18)
            }

        case .listening:
            appearSettlePending = false
            // If coming straight from hidden, make sure we become visible cleanly.
            if previousState == .hidden {
                opacitySpring.snap(to: 0)
                widthSpring.snap(to: Double(RecordingBarMetrics.restingWidth))
                heightSpring.snap(to: Double(RecordingBarMetrics.restingHeight))
                scaleSpring.snap(to: 1.0)
                offsetYSpring.snap(to: 0)
            }

        case .speaking:
            appearSettlePending = false
            // Once the user starts speaking, gracefully yield the appear mode banner early
            // so the full acoustic filament takes centre stage.
            if modeBannerRemaining > 0.25 {
                modeBannerRemaining = 0.25
            }

        case .paused:
            appearSettlePending = false
            modeBannerRemaining = 0

        case .processing:
            appearSettlePending = false
            modeBannerRemaining = 0

        case .done:
            appearSettlePending = false
            modeBannerRemaining = 0
            checkDrawSpring.snap(to: 0)
            triggerRimSweep()

        case .error:
            appearSettlePending = false
            modeBannerRemaining = 0
            if !appearance.reduceMotion {
                // Tactile damped horizontal shudder impulse (3 crisp oscillations, ±3.5 pt).
                shakeSpring.snap(to: 0)
                shakeSpring.velocity = 175
            } else {
                shakeSpring.snap(to: 0)
            }

        case .cancelled:
            appearSettlePending = false
            modeBannerRemaining = 0

        case .dismissing:
            appearSettlePending = false
            modeBannerRemaining = 0
        }

        refreshColorTargets()
    }

    /// Triggers a soft specular sheen sweep across the capsule rim.
    public func triggerRimSweep() {
        guard !appearance.reduceMotion else {
            rimSweepActive = false
            rimSweepProgress = 1.0
            return
        }
        rimSweepProgress = 0.0
        rimSweepActive = true
    }

    // MARK: - Frame Simulation

    /// Advances all physics, audio analysis, and spring animations by `dt` seconds.
    public func step(dt: Double) {
        let safeDT = max(0.0, min(0.05, dt))
        clock += safeDT
        stateElapsed += safeDT

        // 1. Audio signal analysis (active during capture states).
        let captureActive = state.isActiveCapture
        let features: AudioSignalAnalyzer.Features
        if captureActive {
            features = analyzer.step(dt: safeDT)
            elapsedRecordingSeconds += safeDT
        } else {
            analyzer.pushLevel(0)
            features = analyzer.step(dt: safeDT)
        }

        // 2. Automatic appear -> listening settle and listening <-> speaking switching.
        if state == .appearing && appearSettlePending {
            if stateElapsed >= 0.34 {
                appearSettlePending = false
                state = (autoDetectSpeech && features.isSpeaking) ? .speaking : .listening
                stateElapsed = 0
                refreshColorTargets()
            }
        } else if autoDetectSpeech {
            if state == .listening && features.isSpeaking {
                state = .speaking
                stateElapsed = 0
                if modeBannerRemaining > 0.22 { modeBannerRemaining = 0.22 }
                refreshColorTargets()
            } else if state == .speaking && !features.isSpeaking {
                state = .listening
                stateElapsed = 0
                refreshColorTargets()
            }
        }

        if modeBannerRemaining > 0 {
            modeBannerRemaining = max(0, modeBannerRemaining - safeDT)
        }
        if contentFadeDelay > 0 {
            contentFadeDelay = max(0, contentFadeDelay - safeDT)
        }

        // 3. Update physical waveguide string.
        let filamentDriveScale: Double = {
            switch state {
            case .appearing, .listening, .speaking: return 1.0
            default: return 0.0
            }
        }()
        filament.step(
            dt: safeDT,
            features: features,
            activityScale: filamentDriveScale,
            reduceMotion: appearance.reduceMotion
        )

        // 4. Advance rim specular sweep.
        if rimSweepActive {
            rimSweepProgress += safeDT / 0.58
            if rimSweepProgress >= 1.0 {
                rimSweepProgress = 1.0
                rimSweepActive = false
            }
        }

        // 5. Compute spring targets for current state + interaction + accessibility.
        updateSpringTargets(features: features)
        refreshColorTargets()

        // 6. Integrate springs (or calm cross-fade when Reduce Motion is enabled).
        if appearance.reduceMotion {
            stepReduceMotion(dt: safeDT)
        } else {
            stepSprings(dt: safeDT)
        }
    }

    /// True when the bar is visually stationary enough that the display link can drop to low cadence or pause.
    public var isVisuallyIdle: Bool {
        if state == .hidden { return true }
        if appearance.reduceMotion && state == .listening {
            return opacitySpring.isSettled
                && widthSpring.isSettled
                && modeBannerMixSpring.isSettled
                && hoverTimerMixSpring.isSettled
                && primaryAccentSpring.isSettled
                && analyzer.features.fastEnvelope < 0.004
        }
        return false
    }

    /// Recommended frame cadence for live display link power efficiency.
    public var preferredFrameRate: Int {
        switch state {
        case .hidden:
            return 0
        case .listening:
            if appearance.reduceMotion && isVisuallyIdle { return 0 }
            if !widthSpring.isSettled || !opacitySpring.isSettled || !modeBannerMixSpring.isSettled || !hoverTimerMixSpring.isSettled || rimSweepActive {
                return 60
            }
            // Serene silence glint needs only 24 fps when completely settled -> ~0.15% CPU!
            return 24
        case .paused, .done, .error:
            let settled = widthSpring.isSettled && opacitySpring.isSettled && shakeSpring.isSettled
                && checkDrawSpring.isSettled && doneMixSpring.isSettled && errorMixSpring.isSettled
                && pauseMixSpring.isSettled && !rimSweepActive
            return settled ? 12 : 60
        default:
            return 60
        }
    }

    // MARK: - Private Target Calculation

    private func updateSpringTargets(features: AudioSignalAnalyzer.Features) {
        let showingModeBanner = modeBannerRemaining > 0 && state.isActiveCapture && !interaction.isBarHovered
        let showingHoverTimer = interaction.isBarHovered && (state == .listening || state == .speaking || state == .paused)

        // Geometry targets
        switch state {
        case .hidden:
            widthSpring.target = 32
            heightSpring.target = 14
            scaleSpring.target = 0.76
            offsetYSpring.target = -6.5
            opacitySpring.target = 0
            contentOpacitySpring.target = 0

        case .dismissing:
            if appearance.reduceMotion {
                widthSpring.target = Double(RecordingBarMetrics.restingWidth)
                heightSpring.target = Double(RecordingBarMetrics.restingHeight)
                scaleSpring.target = 1.0
                offsetYSpring.target = 0
            } else {
                widthSpring.setResponse(0.24, dampingRatio: 0.96)
                widthSpring.target = 44
                heightSpring.target = 16
                scaleSpring.target = 0.82
                offsetYSpring.target = -5.5
            }
            opacitySpring.target = 0
            contentOpacitySpring.target = 0

        case .appearing, .listening, .speaking:
            widthSpring.setResponse(0.36, dampingRatio: 0.80)
            let targetWidth: Double
            if showingHoverTimer {
                targetWidth = Double(RecordingBarMetrics.hoverTimerWidth)
            } else if showingModeBanner {
                targetWidth = Double(min(RecordingBarMetrics.maxExpandedWidth, max(RecordingBarMetrics.modeBannerWidth, 114 + CGFloat(displayedModeText.count) * 5.2)))
            } else if state == .speaking && !appearance.reduceMotion {
                // Subtle organic breath on loud vocal bursts (+0 to +5 pt), settling right back to 124 pt.
                let breath = features.burst * 4.8 + features.slowEnvelope * 1.4
                targetWidth = min(Double(RecordingBarMetrics.maxBreathWidth), Double(RecordingBarMetrics.restingWidth) + breath)
            } else {
                targetWidth = Double(RecordingBarMetrics.restingWidth)
            }
            widthSpring.target = targetWidth
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 1.0
            offsetYSpring.target = 0
            opacitySpring.target = 1.0
            contentOpacitySpring.target = contentFadeDelay > 0 ? 0.0 : 1.0

        case .paused:
            widthSpring.setResponse(0.34, dampingRatio: 0.86)
            widthSpring.target = showingHoverTimer
                ? Double(RecordingBarMetrics.hoverTimerWidth)
                : Double(RecordingBarMetrics.restingWidth)
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 1.0
            offsetYSpring.target = 0
            opacitySpring.target = 1.0
            contentOpacitySpring.target = 1.0

        case .processing(let label):
            widthSpring.setResponse(0.34, dampingRatio: 0.84)
            let textWidth = Double(min(RecordingBarMetrics.maxExpandedWidth, max(RecordingBarMetrics.statusCompactWidth, 92 + CGFloat(label.count) * 5.4)))
            widthSpring.target = textWidth
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 1.0
            offsetYSpring.target = 0
            opacitySpring.target = 1.0
            contentOpacitySpring.target = 1.0

        case .done(let label):
            widthSpring.setResponse(0.30, dampingRatio: 0.80)
            let textWidth = Double(min(RecordingBarMetrics.maxExpandedWidth, max(126, 74 + CGFloat(label.count) * 6.0)))
            widthSpring.target = textWidth
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 1.0
            offsetYSpring.target = 0
            opacitySpring.target = 1.0
            contentOpacitySpring.target = 1.0

        case .error(let message):
            widthSpring.setResponse(0.28, dampingRatio: 0.78)
            let textWidth = Double(min(RecordingBarMetrics.maxExpandedWidth, max(134, 72 + CGFloat(message.count) * 6.0)))
            widthSpring.target = textWidth
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 1.0
            offsetYSpring.target = 0
            opacitySpring.target = 1.0
            contentOpacitySpring.target = 1.0

        case .cancelled:
            widthSpring.setResponse(0.28, dampingRatio: 0.90)
            widthSpring.target = 118
            heightSpring.target = Double(RecordingBarMetrics.restingHeight)
            scaleSpring.target = 0.98
            offsetYSpring.target = 0
            opacitySpring.target = 0.94
            contentOpacitySpring.target = 1.0
        }

        // Control & extra-feature mix targets
        controlsMixSpring.target = state.showsCaptureControls ? 1.0 : 0.0
        cancelOnlyMixSpring.target = state.showsCancelOnly ? 1.0 : 0.0
        modeBannerMixSpring.target = showingModeBanner ? 1.0 : 0.0
        hoverTimerMixSpring.target = showingHoverTimer ? 1.0 : 0.0

        // State visual morph targets
        filamentMixSpring.target = state.isActiveCapture ? 1.0 : 0.0
        processingMixSpring.target = { if case .processing = state { return 1.0 }; return 0.0 }()
        pauseMixSpring.target = (state == .paused) ? 1.0 : 0.0
        doneMixSpring.target = { if case .done = state { return 1.0 }; return 0.0 }()
        checkDrawSpring.target = { if case .done = state { return 1.0 }; return 0.0 }()
        errorMixSpring.target = { if case .error = state { return 1.0 }; return 0.0 }()
        cancelMixSpring.target = (state == .cancelled) ? 1.0 : 0.0

        let wantsStatusLabel: Bool = {
            switch state {
            case .processing, .done, .error, .cancelled: return true
            default: return false
            }
        }()
        statusLabelMixSpring.target = wantsStatusLabel ? 1.0 : 0.0

        // Inner caustic glow intensity
        let targetGlow: Double
        switch state {
        case .listening:
            let breathe = appearance.reduceMotion ? 0.5 : (0.5 + 0.5 * sin(clock * 1.8))
            targetGlow = 0.10 + 0.05 * breathe
        case .speaking:
            targetGlow = 0.16 + features.fastEnvelope * 0.42 + features.burst * 0.24
        case .appearing:
            targetGlow = 0.28
        case .processing:
            targetGlow = 0.26
        case .done:
            targetGlow = 0.34
        case .error:
            targetGlow = 0.36
        case .paused:
            targetGlow = 0.12
        case .cancelled, .dismissing, .hidden:
            targetGlow = 0.02
        }
        glowIntensitySpring.target = targetGlow
    }

    private func refreshColorTargets() {
        let pair = RecordingBarPalette.accentPair(for: state, mode: mode, scheme: appearance.colorScheme)
        primaryAccentSpring.setTarget(pair.primary)
        secondaryAccentSpring.setTarget(pair.secondary)
    }

    private func stepSprings(dt: Double) {
        widthSpring.step(dt: dt)
        heightSpring.step(dt: dt)
        scaleSpring.step(dt: dt)
        offsetYSpring.step(dt: dt)
        opacitySpring.step(dt: dt)
        contentOpacitySpring.step(dt: dt)
        controlsMixSpring.step(dt: dt)
        cancelOnlyMixSpring.step(dt: dt)
        modeBannerMixSpring.step(dt: dt)
        hoverTimerMixSpring.step(dt: dt)
        filamentMixSpring.step(dt: dt)
        processingMixSpring.step(dt: dt)
        pauseMixSpring.step(dt: dt)
        doneMixSpring.step(dt: dt)
        checkDrawSpring.step(dt: dt)
        errorMixSpring.step(dt: dt)
        cancelMixSpring.step(dt: dt)
        statusLabelMixSpring.step(dt: dt)
        shakeSpring.step(dt: dt)
        primaryAccentSpring.step(dt: dt)
        secondaryAccentSpring.step(dt: dt)
        glowIntensitySpring.step(dt: dt)
    }

    private func stepReduceMotion(dt: Double) {
        // Calm, non-oscillatory exponential fades with zero bounce or shake.
        let fadeTC = 0.085
        let slowTC = 0.12
        func smooth(_ s: inout SpringValue, tc: Double) {
            s.value = expApproach(current: s.value, target: s.target, timeConstant: tc, dt: dt)
            s.velocity = 0
        }
        smooth(&widthSpring, tc: slowTC)
        heightSpring.snap(to: Double(RecordingBarMetrics.restingHeight))
        scaleSpring.snap(to: 1.0)
        offsetYSpring.snap(to: 0)
        smooth(&opacitySpring, tc: fadeTC)
        smooth(&contentOpacitySpring, tc: fadeTC)
        smooth(&controlsMixSpring, tc: fadeTC)
        smooth(&cancelOnlyMixSpring, tc: fadeTC)
        smooth(&modeBannerMixSpring, tc: slowTC)
        smooth(&hoverTimerMixSpring, tc: slowTC)
        smooth(&filamentMixSpring, tc: fadeTC)
        smooth(&processingMixSpring, tc: fadeTC)
        smooth(&pauseMixSpring, tc: fadeTC)
        smooth(&doneMixSpring, tc: fadeTC)
        smooth(&checkDrawSpring, tc: 0.05)
        smooth(&errorMixSpring, tc: fadeTC)
        smooth(&cancelMixSpring, tc: fadeTC)
        smooth(&statusLabelMixSpring, tc: fadeTC)
        shakeSpring.snap(to: 0)
        smooth(&glowIntensitySpring, tc: slowTC)
        primaryAccentSpring.r.value = expApproach(current: primaryAccentSpring.r.value, target: primaryAccentSpring.r.target, timeConstant: slowTC, dt: dt)
        primaryAccentSpring.g.value = expApproach(current: primaryAccentSpring.g.value, target: primaryAccentSpring.g.target, timeConstant: slowTC, dt: dt)
        primaryAccentSpring.b.value = expApproach(current: primaryAccentSpring.b.value, target: primaryAccentSpring.b.target, timeConstant: slowTC, dt: dt)
        secondaryAccentSpring.r.value = expApproach(current: secondaryAccentSpring.r.value, target: secondaryAccentSpring.r.target, timeConstant: slowTC, dt: dt)
        secondaryAccentSpring.g.value = expApproach(current: secondaryAccentSpring.g.value, target: secondaryAccentSpring.g.target, timeConstant: slowTC, dt: dt)
        secondaryAccentSpring.b.value = expApproach(current: secondaryAccentSpring.b.value, target: secondaryAccentSpring.b.target, timeConstant: slowTC, dt: dt)
    }
}
