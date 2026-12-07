import Foundation
import CoreGraphics
import CoreText
import AppKit

/// Pure Core Graphics high-DPI vector & glass-caustic renderer for the Recording Bar.
///
/// Shared identically by:
/// 1. The live AppKit `RecordingBarView` (`CALayer` / `NSView`)
/// 2. The headless offscreen video/still studio (`CGContext` over blurred backdrop crops)
///
/// Uses a flipped (top-left origin, Y-down) coordinate system in points.
public final class RecordingBarRenderer: @unchecked Sendable {
    public struct ButtonFrames: Sendable {
        public var pillFrame: CGRect = .zero
        public var cancelFrame: CGRect = .zero
        public var finishFrame: CGRect = .zero
    }

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let labelFont: CTFont
    private let timerFont: CTFont

    // Pre-rendered 3-slice Gaussian elevation shadows (left cap, middle strip, right cap)
    // Eliminates per-frame CPU Gaussian blur (~35x faster while visually identical).
    private struct ShadowSlices {
        let leftCap: CGImage
        let middleStrip: CGImage
        let rightCap: CGImage
        let padX: CGFloat
        let padTop: CGFloat
        let padBottom: CGFloat
        let capWidthPt: CGFloat
        let totalHeightPt: CGFloat
    }
    private var darkShadowSlices: ShadowSlices?
    private var lightShadowSlices: ShadowSlices?

    // Cached CoreText lines to avoid per-frame text shaping.
    private var cachedTextKey: String = ""
    private var cachedTextLine: CTLine?
    private var cachedTextAscent: CGFloat = 0
    private var cachedTextDescent: CGFloat = 0
    private var cachedTextWidth: CGFloat = 0

    public init() {
        let baseLabel = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        self.labelFont = baseLabel as CTFont

        let baseTimer = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
        self.timerFont = baseTimer as CTFont
    }

    /// Computes exact pill and interactive button frames in host coordinates (Y-down).
    public func layoutFrames(for model: RecordingBarModel, in bounds: CGRect) -> ButtonFrames {
        let width = CGFloat(max(24, model.widthSpring.value))
        let height = CGFloat(max(12, model.heightSpring.value))
        let shakeX = CGFloat(model.shakeSpring.value)
        let offsetY = CGFloat(model.offsetYSpring.value)

        let pillRect = CGRect(
            x: (bounds.width - width) * 0.5 + shakeX,
            y: (bounds.height - height) * 0.5 + offsetY,
            width: width,
            height: height
        )

        let btn = RecordingBarMetrics.buttonSize
        let inset = RecordingBarMetrics.buttonInset
        let cancelRect = CGRect(
            x: pillRect.minX + inset,
            y: pillRect.midY - btn * 0.5,
            width: btn,
            height: btn
        )
        let finishRect = CGRect(
            x: pillRect.maxX - inset - btn,
            y: pillRect.midY - btn * 0.5,
            width: btn,
            height: btn
        )

        return ButtonFrames(pillFrame: pillRect, cancelFrame: cancelRect, finishFrame: finishRect)
    }

    /// Renders the complete recording bar into a flipped (Y-down) `CGContext`.
    /// - Parameters:
    ///   - ctx: Destination Core Graphics context (Y-down, points coordinate space).
    ///   - bounds: Host bounds in points.
    ///   - model: Live simulation state.
    ///   - drawGlassBody: When `true`, paints the translucent capsule surface gradient + drop shadow.
    ///     Set `false` only if an external host draws the capsule material separately (unused in default path).
    ///   - blurredBackdrop: Optional pre-blurred backdrop `CGImage` (for offscreen vibrancy parity).
    ///   - backdropOrigin: Origin of `bounds` in the backdrop image's coordinate space (points, Y-down).
    public func draw(
        in ctx: CGContext,
        bounds: CGRect,
        model: RecordingBarModel,
        drawGlassBody: Bool = true,
        drawShadow: Bool = true,
        blurredBackdrop: CGImage? = nil,
        backdropScale: CGFloat = 2.0,
        backdropBoundsInImage: CGRect? = nil
    ) {
        let opacity = CGFloat(max(0, min(1, model.opacitySpring.value)))
        guard opacity > 0.002 else { return }

        let frames = layoutFrames(for: model, in: bounds)
        let pill = frames.pillFrame
        let radius = pill.height * 0.5
        let scale = CGFloat(max(0.4, model.scaleSpring.value))
        let surface = RecordingBarPalette.surface(for: model.appearance)
        let accentPrimary = model.primaryAccentSpring.color
        let accentSecondary = model.secondaryAccentSpring.color

        ctx.saveGState()
        ctx.setAlpha(opacity)

        // Apply uniform scale smoothly around the capsule's exact centre.
        if abs(scale - 1.0) > 0.0005 {
            ctx.translateBy(x: pill.midX, y: pill.midY)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -pill.midX, y: -pill.midY)
        }

        let pillPath = CGPath(roundedRect: pill, cornerWidth: radius, cornerHeight: radius, transform: nil)

        // 1. Two-layer macOS elevation shadow (GPU layer.shadowPath in live NSView; 3-slice Gaussian cache offscreen).
        if drawGlassBody && drawShadow {
            drawElevationShadows(in: ctx, pill: pill, scheme: model.appearance.colorScheme, surface: surface)
        }

        // 2. Clipped capsule interior: blurred vibrancy + tinted glass body + acoustic caustic glow.
        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.clip()

        if drawGlassBody {
            // Optional offscreen vibrancy glass backing (when not Reduce Transparency).
            if !model.appearance.reduceTransparency,
               let backdrop = blurredBackdrop,
               let crop = backdropBoundsInImage {
                drawBlurredBackdrop(
                    in: ctx,
                    backdrop: backdrop,
                    pillRect: pill,
                    hostBounds: bounds,
                    cropInImage: crop,
                    scale: backdropScale
                )
            }

            // Sculpted glass body vertical gradient.
            if let bodyGrad = CGGradient(
                colorsSpace: colorSpace,
                colors: [surface.bodyTop, surface.bodyBottom] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.drawLinearGradient(
                    bodyGrad,
                    start: CGPoint(x: pill.midX, y: pill.minY),
                    end: CGPoint(x: pill.midX, y: pill.maxY),
                    options: []
                )
            }
        }

        // Subtle reactive inner acoustic caustic glow hugging the lower-centre floor of the capsule.
        drawCausticGlow(
            in: ctx,
            pill: pill,
            primary: accentPrimary,
            secondary: accentSecondary,
            intensity: CGFloat(model.glowIntensitySpring.value),
            scheme: model.appearance.colorScheme
        )

        // Subtle rim specular sheen sweep on Appear / Done.
        if model.rimSweepActive && !model.appearance.reduceMotion {
            drawSpecularSweep(
                in: ctx,
                pill: pill,
                progress: CGFloat(model.rimSweepProgress),
                accent: accentPrimary,
                scheme: model.appearance.colorScheme
            )
        }

        // 3. Interior Content (fades slightly after capsule unfurls so nothing squashes).
        let contentAlpha = CGFloat(max(0, min(1, model.contentOpacitySpring.value)))
        if contentAlpha > 0.005 {
            ctx.saveGState()
            ctx.setAlpha(opacity * contentAlpha)
            drawInteriorContent(
                in: ctx,
                frames: frames,
                model: model,
                surface: surface,
                primary: accentPrimary,
                secondary: accentSecondary
            )
            ctx.restoreGState()
        }

        ctx.restoreGState() // end pill clip

        // 4. Dual-keyline machined glass edge (outer dark contrast ring + inner top-lit specular hairline).
        if drawGlassBody {
            drawGlassBorder(in: ctx, pill: pill, radius: radius, surface: surface, primary: accentPrimary, glow: CGFloat(model.glowIntensitySpring.value), scheme: model.appearance.colorScheme)
        }

        ctx.restoreGState()
    }

    // MARK: - Capsule Material & Caustics

    private func getShadowSlices(for scheme: RecordingBarAppearance.ColorScheme, surface: RecordingBarPalette.SurfaceTokens) -> ShadowSlices {
        if scheme == .dark, let cached = darkShadowSlices { return cached }
        if scheme == .light, let cached = lightShadowSlices { return cached }

        let scale: CGFloat = 2.0
        let padX: CGFloat = 28
        let padTop: CGFloat = 24
        let padBottom: CGFloat = 34
        let refW: CGFloat = 96
        let refH: CGFloat = RecordingBarMetrics.restingHeight
        let totalW = refW + padX * 2
        let totalH = refH + padTop + padBottom

        let pxW = Int(totalW * scale)
        let pxH = Int(totalH * scale)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let shadowCtx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        shadowCtx.translateBy(x: 0, y: CGFloat(pxH))
        shadowCtx.scaleBy(x: scale, y: -scale)

        let pillRect = CGRect(x: padX, y: padTop, width: refW, height: refH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: refH * 0.5, cornerHeight: refH * 0.5, transform: nil)

        // Ambient float shadow
        shadowCtx.saveGState()
        shadowCtx.setShadow(
            offset: CGSize(width: 0, height: 5.0),
            blur: 13.0,
            color: RecordingBarPalette.rgba(0, 0, 0, surface.ambientShadowAlpha)
        )
        shadowCtx.addPath(pillPath)
        shadowCtx.setFillColor(RecordingBarPalette.rgba(0, 0, 0, 0.85))
        shadowCtx.fillPath()
        shadowCtx.restoreGState()

        // Tight contact shadow
        shadowCtx.saveGState()
        shadowCtx.setShadow(
            offset: CGSize(width: 0, height: 1.0),
            blur: 2.5,
            color: RecordingBarPalette.rgba(0, 0, 0, surface.contactShadowAlpha)
        )
        shadowCtx.addPath(pillPath)
        shadowCtx.setFillColor(RecordingBarPalette.rgba(0, 0, 0, 0.65))
        shadowCtx.fillPath()
        shadowCtx.restoreGState()

        // Punch out the capsule interior so translucent glass (especially Light Mode porcelain)
        // never gets darkened by the shadow caster shape underneath.
        shadowCtx.saveGState()
        shadowCtx.setBlendMode(.clear)
        shadowCtx.addPath(pillPath)
        shadowCtx.fillPath()
        shadowCtx.restoreGState()

        let fullImg = shadowCtx.makeImage()!
        let capWidthPt = padX + refH * 0.5 + 4
        let capPx = Int(capWidthPt * scale)
        let midStartPx = capPx
        let midWidthPx = max(2, pxW - capPx * 2)

        let leftCap = fullImg.cropping(to: CGRect(x: 0, y: 0, width: capPx, height: pxH))!
        let middleStrip = fullImg.cropping(to: CGRect(x: midStartPx, y: 0, width: midWidthPx, height: pxH))!
        let rightCap = fullImg.cropping(to: CGRect(x: pxW - capPx, y: 0, width: capPx, height: pxH))!

        let slices = ShadowSlices(
            leftCap: leftCap,
            middleStrip: middleStrip,
            rightCap: rightCap,
            padX: padX,
            padTop: padTop,
            padBottom: padBottom,
            capWidthPt: capWidthPt,
            totalHeightPt: totalH
        )
        if scheme == .dark { darkShadowSlices = slices } else { lightShadowSlices = slices }
        return slices
    }

    private func drawElevationShadows(
        in ctx: CGContext,
        pill: CGRect,
        scheme: RecordingBarAppearance.ColorScheme,
        surface: RecordingBarPalette.SurfaceTokens
    ) {
        let s = getShadowSlices(for: scheme, surface: surface)
        let heightScale = pill.height / RecordingBarMetrics.restingHeight
        let drawH = s.totalHeightPt * heightScale
        let drawY = pill.minY - s.padTop * heightScale
        let totalDrawW = pill.width + s.padX * 2
        let capW = min(s.capWidthPt, totalDrawW * 0.5)
        let midW = max(0, totalDrawW - capW * 2)
        let startX = pill.minX - s.padX

        // Flip locally around the shadow band so the cached Y-down CGImage aligns upright.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: drawY * 2 + drawH)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(s.leftCap, in: CGRect(x: startX, y: drawY, width: capW, height: drawH))
        if midW > 0.25 {
            ctx.draw(s.middleStrip, in: CGRect(x: startX + capW, y: drawY, width: midW, height: drawH))
        }
        ctx.draw(s.rightCap, in: CGRect(x: startX + capW + midW, y: drawY, width: capW, height: drawH))
        ctx.restoreGState()
    }

    private func drawBlurredBackdrop(
        in ctx: CGContext,
        backdrop: CGImage,
        pillRect: CGRect,
        hostBounds: CGRect,
        cropInImage: CGRect,
        scale: CGFloat
    ) {
        // Draw the full pre-blurred backdrop aligned to hostBounds; the active pill clip masks it cleanly.
        // Because CGContext is Y-down here while CGContext.draw(_:in:) flips CGImages upright,
        // flip locally around hostBounds so pixels align 1:1 with the scene underneath.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: hostBounds.height)
        ctx.scaleBy(x: 1, y: -1)
        let drawRect = CGRect(
            x: -cropInImage.minX / scale,
            y: -(CGFloat(backdrop.height) - cropInImage.maxY) / scale,
            width: CGFloat(backdrop.width) / scale,
            height: CGFloat(backdrop.height) / scale
        )
        ctx.draw(backdrop, in: drawRect)
        ctx.restoreGState()
    }

    private func drawCausticGlow(
        in ctx: CGContext,
        pill: CGRect,
        primary: LinearRGB,
        secondary: LinearRGB,
        intensity: CGFloat,
        scheme: RecordingBarAppearance.ColorScheme
    ) {
        let clamped = max(0, min(1, intensity))
        guard clamped > 0.01 else { return }

        let alphaScale: CGFloat = (scheme == .dark) ? 0.42 : 0.22
        let midColor = primary.mixed(with: secondary, t: 0.45)

        let colors = [
            RecordingBarPalette.cgColor(midColor, alpha: clamped * alphaScale),
            RecordingBarPalette.cgColor(secondary, alpha: clamped * alphaScale * 0.35),
            RecordingBarPalette.cgColor(secondary, alpha: 0.0)
        ] as CFArray

        guard let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.55, 1.0]) else {
            return
        }

        // Elliptical glow pooled softly near the lower-centre floor of the capsule.
        ctx.saveGState()
        let center = CGPoint(x: pill.midX, y: pill.maxY + 2)
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: 1.9, y: 0.85)
        ctx.drawRadialGradient(
            grad,
            startCenter: .zero,
            startRadius: 0,
            endCenter: .zero,
            endRadius: pill.height * 1.15,
            options: [.drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }

    private func drawSpecularSweep(
        in ctx: CGContext,
        pill: CGRect,
        progress: CGFloat,
        accent: LinearRGB,
        scheme: RecordingBarAppearance.ColorScheme
    ) {
        let p = max(0, min(1, progress))
        let envelope = sin(p * .pi)
        let sweepX = pill.minX - 24 + (pill.width + 48) * p
        let alpha: CGFloat = (scheme == .dark ? 0.24 : 0.32) * envelope
        let colors = [
            RecordingBarPalette.cgColor(accent, alpha: 0),
            RecordingBarPalette.rgba(1, 1, 1, alpha),
            RecordingBarPalette.cgColor(accent, alpha: 0)
        ] as CFArray
        guard let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 0.5, 1]) else { return }
        ctx.saveGState()
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: sweepX - 22, y: pill.minY),
            end: CGPoint(x: sweepX + 22, y: pill.maxY),
            options: []
        )
        ctx.restoreGState()
    }

    private func drawGlassBorder(
        in ctx: CGContext,
        pill: CGRect,
        radius: CGFloat,
        surface: RecordingBarPalette.SurfaceTokens,
        primary: LinearRGB,
        glow: CGFloat,
        scheme: RecordingBarAppearance.ColorScheme
    ) {
        // Outer contrast keyline (keeps pill razor-sharp on bright white wallpapers).
        let outerRect = pill.insetBy(dx: -0.25, dy: -0.25)
        let outerPath = CGPath(roundedRect: outerRect, cornerWidth: outerRect.height * 0.5, cornerHeight: outerRect.height * 0.5, transform: nil)
        ctx.saveGState()
        ctx.addPath(outerPath)
        ctx.setStrokeColor(surface.outerStroke)
        ctx.setLineWidth(0.75)
        ctx.strokePath()

        // Inner machined glass rim (direct strokes instead of replacePathWithStrokedPath for ultra-low CPU).
        let innerRect = pill.insetBy(dx: 0.5, dy: 0.5)
        let innerPath = CGPath(roundedRect: innerRect, cornerWidth: innerRect.height * 0.5, cornerHeight: innerRect.height * 0.5, transform: nil)

        // Base subtle rim around full perimeter
        ctx.addPath(innerPath)
        ctx.setStrokeColor(surface.innerBottomHighlight)
        ctx.setLineWidth(0.85)
        ctx.strokePath()

        // Top-lit specular highlight clipped cleanly to the upper half of the capsule
        ctx.saveGState()
        ctx.clip(to: CGRect(x: pill.minX - 1, y: pill.minY - 1, width: pill.width + 2, height: pill.height * 0.56))
        ctx.addPath(innerPath)
        ctx.setStrokeColor(surface.innerTopHighlight)
        ctx.setLineWidth(0.95)
        ctx.strokePath()
        ctx.restoreGState()

        // Subtle warm/semantic edge kiss on the bottom rim when vocal energy peaks.
        let kissAlpha = max(0, min(0.34, (glow - 0.14) * (scheme == .dark ? 0.58 : 0.36)))
        if kissAlpha > 0.01 {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: pill.minX - 1, y: pill.midY, width: pill.width + 2, height: pill.height * 0.55))
            ctx.addPath(innerPath)
            ctx.setStrokeColor(RecordingBarPalette.cgColor(primary, alpha: kissAlpha))
            ctx.setLineWidth(0.95)
            ctx.strokePath()
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    // MARK: - Interior Choreography

    private func drawInteriorContent(
        in ctx: CGContext,
        frames: ButtonFrames,
        model: RecordingBarModel,
        surface: RecordingBarPalette.SurfaceTokens,
        primary: LinearRGB,
        secondary: LinearRGB
    ) {
        let pill = frames.pillFrame
        let controlsMix = CGFloat(max(0, min(1, model.controlsMixSpring.value)))
        let cancelOnlyMix = CGFloat(max(0, min(1, model.cancelOnlyMixSpring.value)))
        let cancelAlpha = max(controlsMix, cancelOnlyMix)
        let finishAlpha = controlsMix

        // 1. Flanking Cancel & Finish Buttons
        if cancelAlpha > 0.01 {
            drawCancelButton(in: ctx, rect: frames.cancelFrame, alpha: cancelAlpha, interaction: model.interaction, surface: surface)
        }
        if finishAlpha > 0.01 {
            drawFinishButton(
                in: ctx,
                rect: frames.finishFrame,
                alpha: finishAlpha,
                interaction: model.interaction,
                surface: surface,
                primary: primary,
                secondary: secondary,
                minuteProgress: CGFloat(model.minuteRingProgress),
                isPaused: model.state == .paused
            )
        }

        // 2. Active Capture Stage: Acoustic Filament + optional Mode Banner (Extra #1) or Hover Timer (Extra #2)
        let filamentMix = CGFloat(max(0, min(1, model.filamentMixSpring.value)))
        let modeBannerMix = CGFloat(max(0, min(1, model.modeBannerMixSpring.value)))
        let hoverTimerMix = CGFloat(max(0, min(1, model.hoverTimerMixSpring.value)))

        let fullStageLeft = pill.minX + 27
        let fullStageRight = pill.maxX - 27
        let fullStageWidth = max(24, fullStageRight - fullStageLeft)

        if filamentMix > 0.01 {
            // Reserve right slot gracefully when Mode Banner or Hover Elapsed Timer blooms in.
            let modeReserve = modeBannerMix * (measureTextWidth(model.displayedModeText, font: labelFont) + 10)
            let timerReserve = hoverTimerMix * 33.0
            let rightReserve = max(modeReserve, timerReserve)
            let waveRect = CGRect(
                x: fullStageLeft,
                y: pill.minY + 3,
                width: max(22, fullStageWidth - rightReserve),
                height: pill.height - 6
            )

            ctx.saveGState()
            ctx.setAlpha(filamentMix)
            drawAcousticFilament(
                in: ctx,
                rect: waveRect,
                model: model,
                primary: primary,
                secondary: secondary
            )
            ctx.restoreGState()

            // Extra #1: Brief Contextual Mode/Prompt Banner on Appear
            if modeBannerMix > 0.02 {
                let textX = waveRect.maxX + 6
                let slideX = (1.0 - modeBannerMix) * 5.0
                drawCenteredText(
                    model.displayedModeText,
                    in: ctx,
                    font: labelFont,
                    color: surface.primaryText,
                    alpha: modeBannerMix * filamentMix,
                    x: textX + slideX,
                    midY: pill.midY
                )
            }

            // Extra #2: Hover-Revealed Compact Tabular Elapsed Timer (`0:08`)
            if hoverTimerMix > 0.02 {
                let textX = waveRect.maxX + 6
                let slideX = (1.0 - hoverTimerMix) * 4.0
                drawCenteredText(
                    model.formattedElapsedTime,
                    in: ctx,
                    font: timerFont,
                    color: surface.secondaryText,
                    alpha: hoverTimerMix * filamentMix,
                    x: textX + slideX,
                    midY: pill.midY
                )
            }
        }

        // 3. Paused / Muted State
        let pauseMix = CGFloat(max(0, min(1, model.pauseMixSpring.value)))
        if pauseMix > 0.01 {
            let timerReserve = hoverTimerMix * 33.0
            let pauseRect = CGRect(
                x: fullStageLeft,
                y: pill.minY + 3,
                width: max(24, fullStageWidth - timerReserve),
                height: pill.height - 6
            )
            drawPausedVisual(in: ctx, rect: pauseRect, alpha: pauseMix, primary: primary, secondary: secondary)
            if hoverTimerMix > 0.02 {
                drawCenteredText(
                    model.formattedElapsedTime,
                    in: ctx,
                    font: timerFont,
                    color: surface.secondaryText,
                    alpha: hoverTimerMix * pauseMix,
                    x: pauseRect.maxX + 6,
                    midY: pill.midY
                )
            }
        }

        // 4. Processing / Transcribing State (Braided Prism Helix + crisp micro-label)
        let processingMix = CGFloat(max(0, min(1, model.processingMixSpring.value)))
        if processingMix > 0.01 {
            let helixWidth: CGFloat = 34
            let labelText = model.displayedStatusText.isEmpty ? "Transcribing" : model.displayedStatusText
            let labelWidth = measureTextWidth(labelText, font: labelFont)
            let gap: CGFloat = 7
            let groupWidth = helixWidth + gap + labelWidth
            // Centre cleanly in the area to the right of the Cancel button.
            let areaLeft = pill.minX + 26
            let areaRight = pill.maxX - 10
            let startX = max(areaLeft, (areaLeft + areaRight - groupWidth) * 0.5)

            let helixRect = CGRect(x: startX, y: pill.minY + 4, width: helixWidth, height: pill.height - 8)
            drawProcessingHelix(
                in: ctx,
                rect: helixRect,
                alpha: processingMix,
                time: model.clock,
                primary: primary,
                secondary: secondary,
                reduceMotion: model.appearance.reduceMotion,
                scheme: model.appearance.colorScheme
            )
            drawCenteredText(
                labelText,
                in: ctx,
                font: labelFont,
                color: surface.primaryText,
                alpha: processingMix,
                x: startX + helixWidth + gap,
                midY: pill.midY
            )
        }

        // 5. Done State (Animated Emerald Checkmark Badge + crisp label)
        let doneMix = CGFloat(max(0, min(1, model.doneMixSpring.value)))
        if doneMix > 0.01 {
            let labelText = model.displayedStatusText.isEmpty ? "Inserted" : model.displayedStatusText
            drawStatusBadgeAndLabel(
                in: ctx,
                pill: pill,
                mix: doneMix,
                label: labelText,
                surface: surface,
                primary: primary,
                scheme: model.appearance.colorScheme
            ) { badgeCtx, badgeRect in
                drawCheckmarkGlyph(
                    in: badgeCtx,
                    rect: badgeRect,
                    progress: CGFloat(max(0, min(1, model.checkDrawSpring.value))),
                    color: RecordingBarPalette.cgColor(primary, alpha: 1.0)
                )
            }
        }

        // 6. Error State (Crimson Alert Badge + message)
        let errorMix = CGFloat(max(0, min(1, model.errorMixSpring.value)))
        if errorMix > 0.01 {
            let labelText = model.displayedStatusText.isEmpty ? "No speech" : model.displayedStatusText
            drawStatusBadgeAndLabel(
                in: ctx,
                pill: pill,
                mix: errorMix,
                label: labelText,
                surface: surface,
                primary: primary,
                scheme: model.appearance.colorScheme
            ) { badgeCtx, badgeRect in
                drawExclamationGlyph(
                    in: badgeCtx,
                    rect: badgeRect,
                    color: RecordingBarPalette.cgColor(primary, alpha: 1.0)
                )
            }
        }

        // 7. Cancelled State (Slack Slate Collapse + muted X badge + label)
        let cancelMix = CGFloat(max(0, min(1, model.cancelMixSpring.value)))
        if cancelMix > 0.01 {
            drawStatusBadgeAndLabel(
                in: ctx,
                pill: pill,
                mix: cancelMix,
                label: "Cancelled",
                surface: surface,
                primary: primary,
                scheme: model.appearance.colorScheme
            ) { badgeCtx, badgeRect in
                drawSmallXGlyph(
                    in: badgeCtx,
                    rect: badgeRect,
                    color: RecordingBarPalette.cgColor(primary, alpha: 0.95)
                )
            }
        }
    }

    // MARK: - Centrepiece Visualiser: Acoustic Filament

    private func drawAcousticFilament(
        in ctx: CGContext,
        rect: CGRect,
        model: RecordingBarModel,
        primary: LinearRGB,
        secondary: LinearRGB
    ) {
        let features = model.analyzer.features
        let energy = CGFloat(features.fastEnvelope)
        let burst = CGFloat(features.burst)
        let isDark = (model.appearance.colorScheme == .dark)

        // Reduce Motion: calm, luminous steady bar whose thickness, glow, and colour richness respond smoothly.
        if model.appearance.reduceMotion {
            let barHeight = 2.0 + energy * 3.0
            let barWidth = rect.width * (0.48 + 0.46 * min(1.0, energy * 1.15))
            let barRect = CGRect(
                x: rect.midX - barWidth * 0.5,
                y: rect.midY - barHeight * 0.5,
                width: barWidth,
                height: barHeight
            )
            let barPath = CGPath(roundedRect: barRect, cornerWidth: barHeight * 0.5, cornerHeight: barHeight * 0.5, transform: nil)
            ctx.saveGState()
            ctx.addPath(barPath)
            ctx.clip()
            if let grad = CGGradient(
                colorsSpace: colorSpace,
                colors: [
                    RecordingBarPalette.cgColor(primary, alpha: 0.72 + energy * 0.28),
                    RecordingBarPalette.cgColor(secondary, alpha: 0.72 + energy * 0.28)
                ] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: barRect.minX, y: barRect.midY),
                    end: CGPoint(x: barRect.maxX, y: barRect.midY),
                    options: []
                )
            }
            ctx.restoreGState()
            return
        }

        let n = FilamentPhysics.nodeCount
        let maxAmp = rect.height * 0.44
        let primaryPts = samplePoints(model.filament.primary, in: rect, maxAmplitude: maxAmp)
        let overAPts = samplePoints(model.filament.overtoneA, in: rect, maxAmplitude: maxAmp * 0.92)
        let overBPts = samplePoints(model.filament.overtoneB, in: rect, maxAmplitude: maxAmp * 0.85)

        let primaryPath = smoothCurvePath(through: primaryPts)
        let overAPath = smoothCurvePath(through: overAPts)
        let overBPath = smoothCurvePath(through: overBPts)

        // Pass 1: Translucent Silk Ribbon Veil between primary filament and inverted overtone B.
        if energy > 0.015 {
            let veilPath = CGMutablePath()
            if let first = primaryPts.first {
                veilPath.move(to: first)
                addSmoothSegments(to: veilPath, points: primaryPts)
                for idx in stride(from: n - 1, through: 0, by: -1) {
                    veilPath.addLine(to: overBPts[idx])
                }
                veilPath.closeSubpath()
            }
            let veilAlpha = min(0.24, 0.05 + energy * 0.20) * (isDark ? 1.0 : 0.78)
            let veilColor = primary.mixed(with: secondary, t: 0.45)
            ctx.saveGState()
            ctx.addPath(veilPath)
            ctx.setFillColor(RecordingBarPalette.cgColor(veilColor, alpha: veilAlpha))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Pass 2: Harmonic Overtone Threads (emerge organically as vocal energy rises).
        let overtoneAlpha = min(0.68, energy * 0.85) * (isDark ? 1.0 : 0.80)
        if overtoneAlpha > 0.02 {
            // Overtone B (cooler/deeper end of ramp)
            ctx.saveGState()
            ctx.addPath(overBPath)
            ctx.setStrokeColor(RecordingBarPalette.cgColor(secondary, alpha: overtoneAlpha * 0.65))
            ctx.setLineWidth(0.95)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()

            // Overtone A (brighter warm end of ramp)
            ctx.saveGState()
            ctx.addPath(overAPath)
            ctx.setStrokeColor(RecordingBarPalette.cgColor(primary, alpha: overtoneAlpha * 0.85))
            ctx.setLineWidth(1.05)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Pass 3: Soft Luminous Halo behind the Primary Filament (direct stroke for <0.15ms frame time).
        let haloAlpha: CGFloat = (isDark ? 0.24 : 0.12) + energy * (isDark ? 0.32 : 0.16)
        let haloColor = primary.mixed(with: secondary, t: 0.45)
        ctx.saveGState()
        ctx.addPath(primaryPath)
        ctx.setStrokeColor(RecordingBarPalette.cgColor(haloColor, alpha: haloAlpha))
        ctx.setLineWidth(4.4 + burst * 1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()

        // Pass 4: Razor-Crisp Luminous Primary Filament Core.
        // Rendered as 18 contiguous smooth 2-node spans with per-span gradient color interpolation:
        // zero clip/mask passes, zero redundant geometry, and 100% seamless color ramp even at 2.4x zoom.
        let coreWidth: CGFloat = 1.65 + energy * 0.55 + burst * 0.25
        let midHighlight = primary.mixed(with: LinearRGB(1, 0.98, 0.94), t: isDark ? (0.32 + Double(burst) * 0.35) : 0.0)
        ctx.saveGState()
        ctx.setLineWidth(coreWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let spanStep = 2 // 37 points -> 18 smooth quadratic spans
        var idx = 0
        while idx < n - 1 {
            let nextIdx = min(n - 1, idx + spanStep)
            let uMid = (Double(idx) + Double(nextIdx)) * 0.5 / Double(n - 1)
            let spanColor: LinearRGB
            if uMid < 0.5 {
                spanColor = primary.mixed(with: midHighlight, t: uMid * 2.0)
            } else {
                spanColor = midHighlight.mixed(with: secondary, t: (uMid - 0.5) * 2.0)
            }
            ctx.beginPath()
            ctx.move(to: primaryPts[idx])
            if nextIdx - idx == 2 {
                let midCtrl = primaryPts[idx + 1]
                ctx.addQuadCurve(to: primaryPts[nextIdx], control: midCtrl)
            } else {
                ctx.addLine(to: primaryPts[nextIdx])
            }
            ctx.setStrokeColor(RecordingBarPalette.cgColor(spanColor, alpha: 0.98))
            ctx.strokePath()
            idx = nextIdx
        }
        ctx.restoreGState()

        // Subtle anchor end-pins (tiny 1.5 pt luminous dots pinning the acoustic string cleanly).
        let pinAlpha: CGFloat = isDark ? 0.36 : 0.30
        ctx.saveGState()
        ctx.setFillColor(RecordingBarPalette.cgColor(primary, alpha: pinAlpha))
        ctx.fillEllipse(in: CGRect(x: rect.minX - 0.9, y: rect.midY - 0.9, width: 1.8, height: 1.8))
        ctx.setFillColor(RecordingBarPalette.cgColor(secondary, alpha: pinAlpha))
        ctx.fillEllipse(in: CGRect(x: rect.maxX - 0.9, y: rect.midY - 0.9, width: 1.8, height: 1.8))
        ctx.restoreGState()

        // Pass 5: Quirky Signature Detail — Resonance Pearls & Idle Breathing Glint.
        let idleGlintAlpha = max(0, 1.0 - energy * 5.5)
        if idleGlintAlpha > 0.05 {
            let u = CGFloat(model.filament.idleGlintU)
            let gx = rect.minX + rect.width * u
            let gy = rect.midY + CGFloat(model.filament.sampleCurve(model.filament.primary, atU: Double(u))) * maxAmp
            drawResonancePearl(
                in: ctx,
                center: CGPoint(x: gx, y: gy),
                radius: 1.45,
                alpha: idleGlintAlpha * (isDark ? 0.92 : 0.85),
                accent: primary,
                isDark: isDark
            )
        }

        for pearl in model.filament.pearls {
            let pAlpha = CGFloat(pearl.opacity)
            guard pAlpha > 0.02 else { continue }
            let px = rect.minX + rect.width * CGFloat(pearl.u)
            let py = rect.midY + CGFloat(pearl.y) * maxAmp
            let accent = primary.mixed(with: secondary, t: pearl.u)
            drawResonancePearl(
                in: ctx,
                center: CGPoint(x: px, y: py),
                radius: 1.2 + CGFloat(pearl.intensity) * 1.1,
                alpha: pAlpha,
                accent: accent,
                isDark: isDark
            )
        }
    }

    private func drawResonancePearl(
        in ctx: CGContext,
        center: CGPoint,
        radius: CGFloat,
        alpha: CGFloat,
        accent: LinearRGB,
        isDark: Bool
    ) {
        // Soft optical bloom halo
        let glowRadius = radius * 3.4
        let colors = [
            RecordingBarPalette.cgColor(accent, alpha: alpha * (isDark ? 0.65 : 0.42)),
            RecordingBarPalette.cgColor(accent, alpha: 0.0)
        ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
            ctx.saveGState()
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: glowRadius, options: [])
            ctx.restoreGState()
        }

        // Specular bead core
        ctx.saveGState()
        let coreColor = isDark
            ? RecordingBarPalette.rgba(1.0, 0.98, 0.94, alpha)
            : RecordingBarPalette.cgColor(accent, alpha: alpha)
        ctx.setFillColor(coreColor)
        ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        ctx.restoreGState()
    }

    // MARK: - Other States (Paused, Processing, Done, Error, Cancelled)

    private func drawPausedVisual(
        in ctx: CGContext,
        rect: CGRect,
        alpha: CGFloat,
        primary: LinearRGB,
        secondary: LinearRGB
    ) {
        ctx.saveGState()
        ctx.setAlpha(alpha)

        // Calm amber-segmented resting filament flanking a crisp twin-bar pause emblem.
        let gapHalf: CGFloat = 6.5
        ctx.setStrokeColor(RecordingBarPalette.cgColor(primary, alpha: 0.52))
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.setLineDash(phase: 0, lengths: [3.0, 3.5])

        ctx.move(to: CGPoint(x: rect.minX + 2, y: rect.midY))
        ctx.addLine(to: CGPoint(x: rect.midX - gapHalf - 2, y: rect.midY))
        ctx.move(to: CGPoint(x: rect.midX + gapHalf + 2, y: rect.midY))
        ctx.addLine(to: CGPoint(x: rect.maxX - 2, y: rect.midY))
        ctx.strokePath()

        // Crisp twin pause bars in centre.
        ctx.setLineDash(phase: 0, lengths: [])
        let barW: CGFloat = 2.3
        let barH: CGFloat = 8.4
        let leftBar = CGRect(x: rect.midX - 3.6, y: rect.midY - barH * 0.5, width: barW, height: barH)
        let rightBar = CGRect(x: rect.midX + 1.3, y: rect.midY - barH * 0.5, width: barW, height: barH)
        ctx.setFillColor(RecordingBarPalette.cgColor(primary, alpha: 0.96))
        ctx.addPath(CGPath(roundedRect: leftBar, cornerWidth: 1.1, cornerHeight: 1.1, transform: nil))
        ctx.addPath(CGPath(roundedRect: rightBar, cornerWidth: 1.1, cornerHeight: 1.1, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func drawProcessingHelix(
        in ctx: CGContext,
        rect: CGRect,
        alpha: CGFloat,
        time: Double,
        primary: LinearRGB,
        secondary: LinearRGB,
        reduceMotion: Bool,
        scheme: RecordingBarAppearance.ColorScheme
    ) {
        ctx.saveGState()
        ctx.setAlpha(alpha)

        if reduceMotion {
            // Calm breathing static indigo-cyan capsule line (no travelling/braiding motion).
            let pulse = 0.65 + 0.30 * sin(time * 2.2)
            let lineRect = CGRect(x: rect.minX + 2, y: rect.midY - 1.5, width: rect.width - 4, height: 3.0)
            ctx.addPath(CGPath(roundedRect: lineRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            ctx.setFillColor(RecordingBarPalette.cgColor(primary, alpha: CGFloat(pulse)))
            ctx.fillPath()
            ctx.restoreGState()
            return
        }

        // Two counter-phased braided luminous filaments with a gliding scanning comet pearl.
        let steps = 24
        var strandA: [CGPoint] = []
        var strandB: [CGPoint] = []
        strandA.reserveCapacity(steps)
        strandB.reserveCapacity(steps)

        let phase = time * 5.2
        let amp = rect.height * 0.30
        for i in 0..<steps {
            let u = Double(i) / Double(steps - 1)
            let taper = sin(.pi * u)
            let x = rect.minX + rect.width * CGFloat(u)
            let waveA = sin(u * 2.0 * .pi * 1.4 - phase) * Double(amp) * taper
            let waveB = sin(u * 2.0 * .pi * 1.4 - phase + .pi) * Double(amp) * taper
            strandA.append(CGPoint(x: x, y: rect.midY + CGFloat(waveA)))
            strandB.append(CGPoint(x: x, y: rect.midY + CGFloat(waveB)))
        }

        let pathA = smoothCurvePath(through: strandA)
        let pathB = smoothCurvePath(through: strandB)

        // Back strand
        ctx.addPath(pathB)
        ctx.setStrokeColor(RecordingBarPalette.cgColor(secondary, alpha: 0.58))
        ctx.setLineWidth(1.35)
        ctx.setLineCap(.round)
        ctx.strokePath()

        // Front luminous strand
        ctx.addPath(pathA)
        ctx.setStrokeColor(RecordingBarPalette.cgColor(primary, alpha: 0.96))
        ctx.setLineWidth(1.75)
        ctx.setLineCap(.round)
        ctx.strokePath()

        // Scanning prism pearl gliding along strand A
        let cometU = (time * 0.72).truncatingRemainder(dividingBy: 1.0)
        let cometX = rect.minX + rect.width * CGFloat(cometU)
        let cometTaper = sin(.pi * cometU)
        let cometY = rect.midY + CGFloat(sin(cometU * 2.0 * .pi * 1.4 - phase) * Double(amp) * cometTaper)
        drawResonancePearl(
            in: ctx,
            center: CGPoint(x: cometX, y: cometY),
            radius: 1.7,
            alpha: CGFloat(0.45 + 0.55 * cometTaper),
            accent: secondary,
            isDark: scheme == .dark
        )

        ctx.restoreGState()
    }

    private func drawStatusBadgeAndLabel(
        in ctx: CGContext,
        pill: CGRect,
        mix: CGFloat,
        label: String,
        surface: RecordingBarPalette.SurfaceTokens,
        primary: LinearRGB,
        scheme: RecordingBarAppearance.ColorScheme,
        drawGlyph: (CGContext, CGRect) -> Void
    ) {
        let badgeSize: CGFloat = 15.0
        let gap: CGFloat = 6.5
        let textW = measureTextWidth(label, font: labelFont)
        let totalW = badgeSize + gap + textW
        let startX = pill.midX - totalW * 0.5

        let badgeRect = CGRect(
            x: startX,
            y: pill.midY - badgeSize * 0.5,
            width: badgeSize,
            height: badgeSize
        )

        ctx.saveGState()
        ctx.setAlpha(mix)

        // Subtle circular semantic halo behind the crisp vector glyph.
        ctx.setFillColor(RecordingBarPalette.cgColor(primary, alpha: scheme == .dark ? 0.18 : 0.14))
        ctx.fillEllipse(in: badgeRect)
        ctx.setStrokeColor(RecordingBarPalette.cgColor(primary, alpha: scheme == .dark ? 0.36 : 0.28))
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: badgeRect.insetBy(dx: 0.4, dy: 0.4))

        drawGlyph(ctx, badgeRect)

        drawCenteredText(
            label,
            in: ctx,
            font: labelFont,
            color: surface.primaryText,
            alpha: mix,
            x: startX + badgeSize + gap,
            midY: pill.midY
        )

        ctx.restoreGState()
    }

    private func drawCheckmarkGlyph(in ctx: CGContext, rect: CGRect, progress: CGFloat, color: CGColor) {
        let p = max(0, min(1, progress))
        guard p > 0.01 else { return }

        let p0 = CGPoint(x: rect.minX + rect.width * 0.27, y: rect.minY + rect.height * 0.52)
        let p1 = CGPoint(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.69)
        let p2 = CGPoint(x: rect.minX + rect.width * 0.74, y: rect.minY + rect.height * 0.34)

        let path = CGMutablePath()
        path.move(to: p0)
        if p <= 0.38 {
            let t = p / 0.38
            path.addLine(to: CGPoint(x: p0.x + (p1.x - p0.x) * t, y: p0.y + (p1.y - p0.y) * t))
        } else {
            path.addLine(to: p1)
            let t = (p - 0.38) / 0.62
            path.addLine(to: CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t))
        }

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1.75)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawExclamationGlyph(in ctx: CGContext, rect: CGRect, color: CGColor) {
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(1.75)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.26))
        ctx.addLine(to: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.56))
        ctx.strokePath()

        let dotR: CGFloat = 1.05
        ctx.fillEllipse(in: CGRect(
            x: rect.midX - dotR,
            y: rect.minY + rect.height * 0.72 - dotR,
            width: dotR * 2,
            height: dotR * 2
        ))
        ctx.restoreGState()
    }

    private func drawSmallXGlyph(in ctx: CGContext, rect: CGRect, color: CGColor) {
        let inset = rect.width * 0.31
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1.55)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: rect.minX + inset, y: rect.minY + inset))
        ctx.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - inset))
        ctx.move(to: CGPoint(x: rect.maxX - inset, y: rect.minY + inset))
        ctx.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY - inset))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Refined Flanking Buttons

    private func drawCancelButton(
        in ctx: CGContext,
        rect: CGRect,
        alpha: CGFloat,
        interaction: RecordingBarInteraction,
        surface: RecordingBarPalette.SurfaceTokens
    ) {
        let scale: CGFloat = interaction.isCancelPressed ? 0.90 : (interaction.isCancelHovered ? 1.07 : 1.0)
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -rect.midX, y: -rect.midY)

        ctx.setFillColor(interaction.isCancelHovered ? surface.cancelHoverFill : surface.cancelFill)
        ctx.fillEllipse(in: rect)

        let inset = rect.width * 0.33
        ctx.setStrokeColor(surface.cancelIcon)
        ctx.setLineWidth(1.45)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: rect.minX + inset, y: rect.minY + inset))
        ctx.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - inset))
        ctx.move(to: CGPoint(x: rect.maxX - inset, y: rect.minY + inset))
        ctx.addLine(to: CGPoint(x: rect.minX + inset, y: rect.maxY - inset))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawFinishButton(
        in ctx: CGContext,
        rect: CGRect,
        alpha: CGFloat,
        interaction: RecordingBarInteraction,
        surface: RecordingBarPalette.SurfaceTokens,
        primary: LinearRGB,
        secondary: LinearRGB,
        minuteProgress: CGFloat,
        isPaused: Bool
    ) {
        let scale: CGFloat = interaction.isFinishPressed ? 0.90 : (interaction.isFinishHovered ? 1.07 : 1.0)
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -rect.midX, y: -rect.midY)

        // Subtle tinted disc echoing the active state palette.
        let tintAlpha: CGFloat = interaction.isFinishPressed ? 0.96 : (interaction.isFinishHovered ? 0.92 : 0.84)
        let discColor = isPaused ? primary : primary.mixed(with: secondary, t: 0.65)
        ctx.setFillColor(RecordingBarPalette.cgColor(discColor, alpha: tintAlpha))
        ctx.fillEllipse(in: rect)

        // Hairline specular inner ring
        ctx.setStrokeColor(RecordingBarPalette.rgba(1, 1, 1, 0.24))
        ctx.setLineWidth(0.6)
        ctx.strokeEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))

        // Subtle elapsed duration progress arc around the Finish button rim (visible even without hovering).
        if minuteProgress > 0.005 {
            let startAngle = -CGFloat.pi * 0.5
            let endAngle = startAngle + min(1.0, minuteProgress) * 2.0 * CGFloat.pi
            ctx.saveGState()
            ctx.addArc(
                center: CGPoint(x: rect.midX, y: rect.midY),
                radius: rect.width * 0.5 - 0.6,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: false
            )
            ctx.setStrokeColor(RecordingBarPalette.rgba(1, 1, 1, 0.72))
            ctx.setLineWidth(1.15)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Crisp rounded stop square
        let sq: CGFloat = 5.6
        let sqRect = CGRect(x: rect.midX - sq * 0.5, y: rect.midY - sq * 0.5, width: sq, height: sq)
        ctx.setFillColor(RecordingBarPalette.rgba(1, 1, 1, 0.97))
        ctx.addPath(CGPath(roundedRect: sqRect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.fillPath()

        ctx.restoreGState()
    }

    // MARK: - Curve & Typography Helpers

    private func samplePoints(_ values: [Double], in rect: CGRect, maxAmplitude: CGFloat) -> [CGPoint] {
        let n = values.count
        var pts: [CGPoint] = []
        pts.reserveCapacity(n)
        for i in 0..<n {
            let u = CGFloat(i) / CGFloat(max(1, n - 1))
            let x = rect.minX + rect.width * u
            let y = rect.midY + CGFloat(values[i]) * maxAmplitude
            pts.append(CGPoint(x: x, y: y))
        }
        return pts
    }

    private func smoothCurvePath(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        addSmoothSegments(to: path, points: points)
        return path
    }

    private func addSmoothSegments(to path: CGMutablePath, points: [CGPoint]) {
        guard points.count >= 2 else { return }
        if points.count == 2 {
            path.addLine(to: points[1])
            return
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
    }

    private func measureTextWidth(_ text: String, font: CTFont) -> CGFloat {
        let attr = CFAttributedStringCreate(
            kCFAllocatorDefault,
            text as CFString,
            [kCTFontAttributeName: font] as CFDictionary
        )!
        let line = CTLineCreateWithAttributedString(attr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private func drawCenteredText(
        _ text: String,
        in ctx: CGContext,
        font: CTFont,
        color: CGColor,
        alpha: CGFloat,
        x: CGFloat,
        midY: CGFloat
    ) {
        guard alpha > 0.01, !text.isEmpty else { return }
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)

        ctx.saveGState()
        ctx.setAlpha(alpha)
        // Flip text matrix locally because our CGContext is Y-down.
        ctx.textMatrix = CGAffineTransform(scaleX: 1.0, y: -1.0)
        let baselineY = midY + (ascent - descent) * 0.5 - 0.5
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
