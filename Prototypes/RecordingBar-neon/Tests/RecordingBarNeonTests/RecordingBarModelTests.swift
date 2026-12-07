import XCTest
@testable import RecordingBarNeon

final class RecordingBarModelTests: XCTestCase {
    func testAppearBloomsModeBannerThenSettlesToRestingWidth() {
        let model = RecordingBarModel()
        model.transition(to: .appearing, mode: .dictation(label: "Dictation"))

        // Step ~0.35s: should have expanded for the brief mode banner
        for _ in 0..<24 { model.step(dt: 1.0 / 60.0) }
        XCTAssertGreaterThan(model.widthSpring.value, Double(RecordingBarMetrics.restingWidth) + 8.0)
        XCTAssertGreaterThan(model.modeBannerMixSpring.value, 0.5)

        // Step another 1.8s in silence: should settle smoothly back to exact resting width (124 pt <= 128 pt)
        for _ in 0..<110 { model.step(dt: 1.0 / 60.0) }
        XCTAssertEqual(model.state, .listening)
        XCTAssertEqual(model.widthSpring.value, Double(RecordingBarMetrics.restingWidth), accuracy: 0.5)
        XCTAssertEqual(model.heightSpring.value, Double(RecordingBarMetrics.restingHeight), accuracy: 0.2)
    }

    func testSpeechDetectionAndDynamicEnvelopeResponse() {
        let model = RecordingBarModel()
        model.transition(to: .listening)
        for _ in 0..<20 { model.step(dt: 1.0 / 60.0) }
        XCTAssertEqual(model.state, .listening)

        // Feed loud speech impulse
        for i in 0..<30 {
            if i % 2 == 0 { model.pushAudioLevel(0.85) }
            model.step(dt: 1.0 / 60.0)
        }
        XCTAssertEqual(model.state, .speaking)
        XCTAssertGreaterThan(model.analyzer.features.fastEnvelope, 0.5)
        let peakDisp = model.filament.primary.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peakDisp, 0.15)

        // Silence hangover should settle cleanly back to listening
        for _ in 0..<60 { model.step(dt: 1.0 / 60.0) }
        XCTAssertEqual(model.state, .listening)
    }

    func testMidAnimationInterruptsProduceNoDiscontinuousPop() {
        let model = RecordingBarModel()
        let sequence: [RecordingBarState] = [
            .appearing,
            .speaking,
            .processing(label: "Transcribing"),
            .error(message: "No speech"),
            .done(label: "Inserted"),
            .paused,
            .cancelled,
            .dismissing,
            .appearing
        ]

        var prevWidth = model.widthSpring.value
        var prevOpacity = model.opacitySpring.value

        for next in sequence {
            model.transition(to: next)
            // Only advance 6 frames (100 ms) so every transition interrupts mid-flight!
            for _ in 0..<6 {
                model.step(dt: 1.0 / 60.0)
                let dw = abs(model.widthSpring.value - prevWidth)
                let da = abs(model.opacitySpring.value - prevOpacity)
                // First transition from hidden snaps initial seed; subsequent interrupts must be continuous.
                if prevOpacity > 0.05 {
                    XCTAssertLessThan(dw, 22.0, "Width popped excessively on transition to \(next)")
                    XCTAssertLessThan(da, 0.35, "Opacity popped excessively on transition to \(next)")
                }
                prevWidth = model.widthSpring.value
                prevOpacity = model.opacitySpring.value
            }
        }
    }

    func testReduceMotionEliminatesOscillationAndErrorShake() {
        let model = RecordingBarModel(appearance: RecordingBarAppearance(reduceMotion: true))
        model.transition(to: .listening)
        for i in 0..<30 {
            if i % 2 == 0 { model.pushAudioLevel(0.9) }
            model.step(dt: 1.0 / 60.0)
        }
        // Filament displacement stays flat under Reduce Motion
        let maxWave = model.filament.primary.map { abs($0) }.max() ?? 0
        XCTAssertEqual(maxWave, 0, accuracy: 0.001)

        // Error state has zero horizontal shake
        model.transition(to: .error(message: "Mic error"))
        for _ in 0..<15 {
            model.step(dt: 1.0 / 60.0)
            XCTAssertEqual(model.shakeSpring.value, 0, accuracy: 0.0001)
        }
    }

    func testIdleFrameRateThrottlesInSilenceAndPausesInReduceMotion() {
        let model = RecordingBarModel()
        model.transition(to: .listening)
        for _ in 0..<120 { model.step(dt: 1.0 / 60.0) }
        XCTAssertLessThanOrEqual(model.preferredFrameRate, 24)

        let rmModel = RecordingBarModel(appearance: RecordingBarAppearance(reduceMotion: true))
        rmModel.transition(to: .listening)
        for _ in 0..<120 { rmModel.step(dt: 1.0 / 60.0) }
        XCTAssertEqual(rmModel.preferredFrameRate, 0)
    }
}
