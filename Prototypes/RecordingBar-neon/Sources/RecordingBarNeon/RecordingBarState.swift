import Foundation
import CoreGraphics

/// Dictation mode / prompt identity reflected subtly by the bar's palette and brief appear banner.
public enum RecordingBarMode: Sendable, Equatable {
    case dictation(label: String = "Dictation")
    case command(label: String = "Command")
    case custom(label: String)

    public var displayLabel: String {
        switch self {
        case .dictation(let label): return label
        case .command(let label): return label
        case .custom(let label): return label
        }
    }

    public var isCommandAccent: Bool {
        if case .command = self { return true }
        return false
    }
}

/// Complete lifecycle states for the dictation recording bar.
/// Every transition between any two states is smoothly interruptible with no visual pop.
public enum RecordingBarState: Sendable, Equatable {
    case hidden
    case appearing
    case listening
    case speaking
    case paused
    case processing(label: String = "Transcribing")
    case done(label: String = "Inserted")
    case error(message: String = "No speech")
    case cancelled
    case dismissing

    /// Whether the bar is actively capturing audio (listening or speaking).
    public var isActiveCapture: Bool {
        switch self {
        case .appearing, .listening, .speaking:
            return true
        default:
            return false
        }
    }

    /// Whether the flanking Cancel / Finish controls should be interactive.
    public var showsCaptureControls: Bool {
        switch self {
        case .appearing, .listening, .speaking, .paused:
            return true
        default:
            return false
        }
    }

    /// Whether the cancel control alone stays active (e.g. aborting transcription).
    public var showsCancelOnly: Bool {
        if case .processing = self { return true }
        return false
    }

    /// Compact inline status text when a terminal/processing state warrants a brief label.
    public var statusLabel: String? {
        switch self {
        case .processing(let label): return label
        case .done(let label): return label
        case .error(let message): return message
        case .paused: return "Paused"
        case .cancelled: return "Cancelled"
        default: return nil
        }
    }
}

/// Visual appearance & accessibility environment for rendering the bar.
public struct RecordingBarAppearance: Sendable, Equatable {
    public enum ColorScheme: Sendable, Equatable {
        case dark
        case light
    }

    public var colorScheme: ColorScheme
    public var reduceMotion: Bool
    public var reduceTransparency: Bool
    public var increaseContrast: Bool

    public init(
        colorScheme: ColorScheme = .dark,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) {
        self.colorScheme = colorScheme
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }
}

/// Metric constants for the Acoustic Filament recording bar.
/// At rest (`124 × 28 pt`), the bar is 4 pt narrower than today's `128 × 28 pt` pill.
public enum RecordingBarMetrics {
    public static let restingWidth: CGFloat = 124
    public static let restingHeight: CGFloat = 28
    public static let maxBreathWidth: CGFloat = 129
    public static let hoverTimerWidth: CGFloat = 148
    public static let modeBannerWidth: CGFloat = 152
    public static let statusCompactWidth: CGFloat = 146
    public static let maxExpandedWidth: CGFloat = 164

    /// Padding around the capsule for soft two-layer elevation shadow and subtle bloom.
    public static let shadowPadding: CGFloat = 44
    /// Canvas dimensions needed to host the widest expanded state plus shadow without clipping.
    public static let hostWidth: CGFloat = maxExpandedWidth + shadowPadding * 2
    public static let hostHeight: CGFloat = restingHeight + shadowPadding * 2

    public static let buttonSize: CGFloat = 18
    public static let buttonInset: CGFloat = 5
    public static let cornerRadius: CGFloat = restingHeight / 2
}

/// Pointer hover/press state for interactive controls and hover-revealed elapsed timer.
public struct RecordingBarInteraction: Sendable, Equatable {
    public var isBarHovered: Bool = false
    public var isCancelHovered: Bool = false
    public var isCancelPressed: Bool = false
    public var isFinishHovered: Bool = false
    public var isFinishPressed: Bool = false

    public init() {}
}
