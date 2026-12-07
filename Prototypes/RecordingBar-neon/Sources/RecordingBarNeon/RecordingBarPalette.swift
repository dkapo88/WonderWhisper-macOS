import Foundation
import CoreGraphics
import AppKit

/// Adaptive Light/Dark and Reduce-Transparency palette for the Recording Bar.
/// Honors WonderWhisper's warm amber-coral `OverlayPalette.signalRamp` for Dictation
/// while adding clear semantic hues for Command, Processing, Done, Error, Paused, and Cancelled.
public enum RecordingBarPalette {
    public struct AccentPair: Sendable, Equatable {
        public let primary: LinearRGB
        public let secondary: LinearRGB
    }

    public static func accentPair(
        for state: RecordingBarState,
        mode: RecordingBarMode,
        scheme: RecordingBarAppearance.ColorScheme
    ) -> AccentPair {
        switch scheme {
        case .dark:
            switch state {
            case .hidden, .appearing, .listening, .speaking:
                if mode.isCommandAccent {
                    return AccentPair(
                        primary: LinearRGB(0.56, 0.64, 1.00),
                        secondary: LinearRGB(0.30, 0.87, 0.98)
                    )
                }
                return AccentPair(
                    primary: LinearRGB(1.00, 0.82, 0.36),
                    secondary: LinearRGB(0.99, 0.42, 0.44)
                )
            case .paused:
                return AccentPair(
                    primary: LinearRGB(0.95, 0.74, 0.36),
                    secondary: LinearRGB(0.84, 0.56, 0.28)
                )
            case .processing:
                return AccentPair(
                    primary: LinearRGB(0.50, 0.64, 1.00),
                    secondary: LinearRGB(0.32, 0.88, 0.94)
                )
            case .done:
                return AccentPair(
                    primary: LinearRGB(0.28, 0.90, 0.62),
                    secondary: LinearRGB(0.18, 0.78, 0.48)
                )
            case .error:
                return AccentPair(
                    primary: LinearRGB(1.00, 0.38, 0.46),
                    secondary: LinearRGB(0.92, 0.22, 0.34)
                )
            case .cancelled, .dismissing:
                return AccentPair(
                    primary: LinearRGB(0.64, 0.69, 0.77),
                    secondary: LinearRGB(0.46, 0.51, 0.60)
                )
            }

        case .light:
            switch state {
            case .hidden, .appearing, .listening, .speaking:
                if mode.isCommandAccent {
                    return AccentPair(
                        primary: LinearRGB(0.26, 0.34, 0.88),
                        secondary: LinearRGB(0.06, 0.54, 0.82)
                    )
                }
                return AccentPair(
                    primary: LinearRGB(0.92, 0.50, 0.06),
                    secondary: LinearRGB(0.88, 0.20, 0.26)
                )
            case .paused:
                return AccentPair(
                    primary: LinearRGB(0.76, 0.47, 0.08),
                    secondary: LinearRGB(0.62, 0.36, 0.08)
                )
            case .processing:
                return AccentPair(
                    primary: LinearRGB(0.24, 0.38, 0.88),
                    secondary: LinearRGB(0.04, 0.56, 0.72)
                )
            case .done:
                return AccentPair(
                    primary: LinearRGB(0.06, 0.62, 0.36),
                    secondary: LinearRGB(0.06, 0.50, 0.28)
                )
            case .error:
                return AccentPair(
                    primary: LinearRGB(0.86, 0.14, 0.24),
                    secondary: LinearRGB(0.72, 0.09, 0.18)
                )
            case .cancelled, .dismissing:
                return AccentPair(
                    primary: LinearRGB(0.42, 0.46, 0.54),
                    secondary: LinearRGB(0.30, 0.34, 0.42)
                )
            }
        }
    }

    private static let sharedSRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public static func cgColor(_ rgb: LinearRGB, alpha: CGFloat = 1.0) -> CGColor {
        CGColor(
            colorSpace: sharedSRGB,
            components: [CGFloat(rgb.r), CGFloat(rgb.g), CGFloat(rgb.b), alpha]
        )!
    }

    public static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor {
        CGColor(
            colorSpace: sharedSRGB,
            components: [r, g, b, a]
        )!
    }

    public struct SurfaceTokens {
        public let bodyTop: CGColor
        public let bodyBottom: CGColor
        public let outerStroke: CGColor
        public let innerTopHighlight: CGColor
        public let innerBottomHighlight: CGColor
        public let primaryText: CGColor
        public let secondaryText: CGColor
        public let cancelFill: CGColor
        public let cancelHoverFill: CGColor
        public let cancelIcon: CGColor
        public let finishFill: CGColor
        public let finishHoverFill: CGColor
        public let finishIcon: CGColor
        public let contactShadowAlpha: CGFloat
        public let ambientShadowAlpha: CGFloat
    }

    public static func surface(for appearance: RecordingBarAppearance) -> SurfaceTokens {
        let opaque = appearance.reduceTransparency
        let highContrast = appearance.increaseContrast || opaque

        switch appearance.colorScheme {
        case .dark:
            return SurfaceTokens(
                bodyTop: rgba(0.115, 0.125, 0.155, opaque ? 0.985 : 0.82),
                bodyBottom: rgba(0.052, 0.058, 0.078, opaque ? 0.99 : 0.91),
                outerStroke: rgba(0.0, 0.0, 0.0, highContrast ? 0.72 : 0.52),
                innerTopHighlight: rgba(1.0, 1.0, 1.0, highContrast ? 0.34 : 0.23),
                innerBottomHighlight: rgba(1.0, 1.0, 1.0, highContrast ? 0.12 : 0.06),
                primaryText: rgba(0.96, 0.97, 0.99, 0.95),
                secondaryText: rgba(0.84, 0.87, 0.92, 0.78),
                cancelFill: rgba(1.0, 1.0, 1.0, 0.095),
                cancelHoverFill: rgba(1.0, 0.38, 0.44, 0.24),
                cancelIcon: rgba(0.95, 0.96, 0.98, 0.86),
                finishFill: rgba(1.0, 1.0, 1.0, 0.13),
                finishHoverFill: rgba(1.0, 1.0, 1.0, 0.22),
                finishIcon: rgba(1.0, 1.0, 1.0, 0.96),
                contactShadowAlpha: 0.38,
                ambientShadowAlpha: 0.30
            )

        case .light:
            return SurfaceTokens(
                bodyTop: rgba(0.99, 0.992, 1.00, opaque ? 0.99 : 0.85),
                bodyBottom: rgba(0.925, 0.935, 0.958, opaque ? 0.995 : 0.92),
                outerStroke: rgba(0.08, 0.10, 0.16, highContrast ? 0.28 : 0.16),
                innerTopHighlight: rgba(1.0, 1.0, 1.0, 0.92),
                innerBottomHighlight: rgba(1.0, 1.0, 1.0, 0.34),
                primaryText: rgba(0.10, 0.12, 0.17, 0.94),
                secondaryText: rgba(0.24, 0.28, 0.36, 0.80),
                cancelFill: rgba(0.08, 0.10, 0.16, 0.065),
                cancelHoverFill: rgba(0.88, 0.20, 0.26, 0.15),
                cancelIcon: rgba(0.18, 0.20, 0.26, 0.82),
                finishFill: rgba(0.08, 0.10, 0.16, 0.085),
                finishHoverFill: rgba(0.08, 0.10, 0.16, 0.14),
                finishIcon: rgba(0.10, 0.12, 0.18, 0.92),
                contactShadowAlpha: 0.14,
                ambientShadowAlpha: 0.17
            )
        }
    }
}
