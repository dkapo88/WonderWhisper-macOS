import AppKit
import QuartzCore

/// Shared by the panel view and the offscreen demo. Geometry is in 1x, y-up points.
@MainActor
package final class RecordingBarLayers {
  package static let size = CGSize(width: 124, height: 28)
  package static let bounds = CGRect(origin: .zero, size: size)
  package static let cancelHit = CGRect(x: 0, y: 0, width: 24, height: 28)
  package static let finishHit = CGRect(x: 100, y: 0, width: 24, height: 28)
  package static let clockHit = CGRect(x: 73, y: 0, width: 27, height: 28)
  private static let contentFloor = 0.53
  private static let ribbonSlot = CGRect(x: 23.5, y: 7, width: 43.5, height: 18)
  package static let shellPath = CGPath(
    roundedRect: bounds, cornerWidth: 14, cornerHeight: 14, transform: nil
  )

  package let layer = CALayer()
  private let shell = CAGradientLayer()
  private let rim = CAShapeLayer()
  private let controls = CALayer()
  private let cancelWell = CALayer()
  private let finishWell = CALayer()
  private let cancelGlyph = CAShapeLayer()
  private let finishGlyph = CALayer()
  private let clock = CATextLayer()
  private let recording = CALayer()
  private let ribbon = CAGradientLayer()
  private let ribbonMask = CAShapeLayer()
  private let crest = CAShapeLayer()
  private let nib = CALayer()
  private let paused = CALayer()
  private let pauseGlyph = CAShapeLayer()
  private let pauseLabel = CATextLayer()
  private var notices: [RecordingBarState: Notice] = [:]
  private let shuttle = CALayer()
  private var clockText = ""
  private var paintedSecond: Int?
  private var staticRibbonIntensity: Double?
  private var dark = true
  private var reduced = false
  private var captureProgress: (Double, Double)?
  private var noticeProgress = [RecordingBarState: Double]()

  package init(scale: CGFloat, dark: Bool, opaque: Bool) {
    layer.bounds = Self.bounds
    layer.masksToBounds = false
    shell.frame = Self.bounds
    shell.cornerRadius = 14
    shell.startPoint = CGPoint(x: 0.5, y: 1)
    shell.endPoint = CGPoint(x: 0.5, y: 0)
    layer.addSublayer(shell)

    rim.frame = Self.bounds
    rim.path = CGPath(
      roundedRect: Self.bounds.insetBy(dx: 0.38, dy: 0.38),
      cornerWidth: 13.62, cornerHeight: 13.62, transform: nil
    )
    rim.lineWidth = 0.76
    rim.fillColor = nil
    layer.addSublayer(rim)

    for group in [controls, recording, paused] {
      group.frame = Self.bounds
      layer.addSublayer(group)
    }

    cancelWell.frame = CGRect(x: 5.5, y: 5.5, width: 17, height: 17)
    cancelWell.cornerRadius = 8.5
    controls.addSublayer(cancelWell)
    cancelGlyph.frame = Self.bounds
    let cross = CGMutablePath()
    cross.addLines(between: [CGPoint(x: 11.1, y: 16.9), CGPoint(x: 16.9, y: 11.1)])
    cross.addLines(between: [CGPoint(x: 11.1, y: 11.1), CGPoint(x: 16.9, y: 16.9)])
    cancelGlyph.path = cross
    cancelGlyph.fillColor = nil
    cancelGlyph.lineWidth = 1.25
    cancelGlyph.lineCap = .round
    controls.addSublayer(cancelGlyph)

    finishWell.frame = CGRect(x: 103, y: 5, width: 18, height: 18)
    finishWell.cornerRadius = 6.5
    finishWell.cornerCurve = .continuous
    finishWell.borderWidth = 0.65
    controls.addSublayer(finishWell)
    finishGlyph.frame = CGRect(x: 108.75, y: 10.75, width: 6.5, height: 6.5)
    finishGlyph.cornerRadius = 1.6
    controls.addSublayer(finishGlyph)
    clock.frame = CGRect(x: 72, y: 7.5, width: 29, height: 12)
    clock.alignmentMode = .center
    controls.addSublayer(clock)

    ribbon.frame = Self.ribbonSlot
    ribbon.startPoint = CGPoint(x: 0, y: 0.18)
    ribbon.endPoint = CGPoint(x: 1, y: 0.58)
    ribbon.locations = [0, 0.46, 1]
    ribbonMask.frame = ribbon.bounds
    ribbonMask.fillColor = NSColor.black.cgColor
    ribbon.mask = ribbonMask
    recording.addSublayer(ribbon)
    crest.frame = Self.ribbonSlot
    crest.lineWidth = 0.52
    crest.lineCap = .round
    crest.fillColor = nil
    recording.addSublayer(crest)
    recording.addSublayer(nib)

    pauseGlyph.frame = Self.bounds
    let pause = CGMutablePath()
    for x in [26.8, 30.0] {
      pause.addRoundedRect(
        in: CGRect(x: x, y: 10.7, width: 1.35, height: 6.6),
        cornerWidth: 0.68, cornerHeight: 0.68
      )
    }
    pauseGlyph.path = pause
    paused.addSublayer(pauseGlyph)
    pauseLabel.frame = CGRect(x: 35, y: 7.5, width: 36, height: 12)
    paused.addSublayer(pauseLabel)

    for (state, title) in [
      (RecordingBarState.processing, "Finishing"),
      (.done, "Done"),
      (.error, "Couldn’t finish"),
      (.cancelled, "Cancelled")
    ] {
      let notice = Notice(state: state, title: title)
      notices[state] = notice
      layer.addSublayer(notice.group)
    }
    shuttle.cornerRadius = 0.85
    notices[.processing]?.group.addSublayer(shuttle)
    applyAppearance(dark: dark, opaque: opaque, scale: scale)
  }

  package func applyAppearance(dark: Bool, opaque: Bool, scale: CGFloat) {
    self.dark = dark
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let opacity: CGFloat = opaque ? 1 : 0.89
    shell.colors = dark
      ? [ink(0x2C2A2C, opacity), ink(0x1A191B, opacity)]
      : [ink(0xFFFCF7, opacity), ink(0xEFEBE4, opacity)]
    rim.strokeColor = dark ? ink(0xFEEDD9, 0.22) : ink(0x382C20, 0.20)
    cancelGlyph.strokeColor = dark ? ink(0xDBD3C8, 0.91) : ink(0x524A41)
    finishWell.backgroundColor = dark ? ink(0x4A3628) : ink(0xEDDFCE)
    finishWell.borderColor = dark ? ink(0xE6A867, 0.28) : ink(0x8E542F, 0.2)
    finishGlyph.backgroundColor = dark ? ink(0xFFD294) : ink(0x813619)
    ribbon.colors = dark
      ? [ink(0xE78056, 0.24), ink(0xF89761, 0.84), ink(0xFFCA87)]
      : [ink(0xB24825, 0.39), ink(0xBF5029, 0.91), ink(0xA9401C)]
    crest.strokeColor = dark ? ink(0xFFE7B5, 0.84) : ink(0xFFDAA9, 0.83)
    nib.backgroundColor = dark ? ink(0xFFC78B) : ink(0xA94120)
    pauseGlyph.fillColor = dark ? ink(0xD5AF7D) : ink(0x8D572F)
    shuttle.backgroundColor = dark ? ink(0xF4BE86) : ink(0xAD5527)
    let labelColor = dark ? ink(0xD8CFC6) : ink(0x594E44)
    pauseLabel.string = text("Paused", size: 9.5, color: labelColor)
    clock.contentsScale = scale
    pauseLabel.contentsScale = scale
    clockText = ""
    paintedSecond = nil

    for (state, notice) in notices {
      notice.label.contentsScale = scale
      let label = dark ? ink(0xF5EBE1) : ink(0x342A22)
      notice.label.string = text(notice.title, size: 10.5, color: label, weight: .medium)
      switch state {
      case .processing: notice.glyph.strokeColor = dark ? ink(0xD7A779) : ink(0x98502B)
      case .done: notice.glyph.strokeColor = dark ? ink(0xA7D8B7) : ink(0x386749)
      case .error: notice.glyph.strokeColor = dark ? ink(0xFF9D93) : ink(0xAD372D)
      default: notice.glyph.strokeColor = labelColor
      }
    }
    CATransaction.commit()
  }

  package func setHover(cancel: Bool, finish: Bool) {
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.14)
    cancelWell.backgroundColor = ink(dark ? 0xFFFFFF : 0x553C28, cancel ? 0.10 : 0)
    finishWell.backgroundColor = dark
      ? ink(finish ? 0x624733 : 0x4A3628)
      : ink(finish ? 0xE8CDAE : 0xEDDFCE)
    CATransaction.commit()
  }

  package func updateClock(_ value: String) {
    guard value != clockText else { return }
    clockText = value
    let color = dark ? ink(0xD8CFC6) : ink(0x594E44)
    clock.string = text(value, size: 9, color: color, monospacedDigits: true)
  }

  package func update(_ model: RecordingBarModel) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)

    let active = model.progress(.recording)
    let onHold = model.progress(.paused)
    if captureProgress?.0 != active || captureProgress?.1 != onHold {
      captureProgress = (active, onHold)
      controls.opacity = contentOpacity(min(1, active + onHold))
      recording.opacity = contentOpacity(active)
      paused.opacity = contentOpacity(onHold)
    }
    let second = Int(model.elapsed(at: model.time))
    if paintedSecond != second {
      paintedSecond = second
      updateClock(model.elapsedLabel(at: model.time))
    }
    if active > Self.contentFloor { updateRibbon(model) }

    if reduced != model.reduceMotion {
      reduced = model.reduceMotion
      noticeProgress.removeAll(keepingCapacity: true)
    }
    for (state, notice) in notices {
      let progress = model.progress(state)
      guard noticeProgress[state] != progress else { continue }
      noticeProgress[state] = progress
      notice.group.isHidden = progress <= Self.contentFloor
      notice.group.opacity = contentOpacity(progress)
      notice.group.position.y = Self.bounds.midY + CGFloat(
        model.reduceMotion ? 0 : (1 - progress) * -3
      )
    }
    if model.progress(.processing) > 0, let rail = notices[.processing]?.glyph.frame {
      let phase = model.time.truncatingRemainder(dividingBy: 0.92) / 0.92
      let width = model.reduceMotion ? 3.0 : 1.9 + 1.7 * sin(.pi * phase)
      shuttle.frame = CGRect(
        x: rail.minX + 0.8 + (model.reduceMotion ? 3 : 7.4 * phase), y: 13.15, width: width, height: 1.7
      )
      shuttle.opacity = Float(model.reduceMotion ? 1 : sin(.pi * phase))
    }
    CATransaction.commit()
  }

  /// Shell springs keep their current value and velocity when the host interrupts them.
  package static func geometry(_ model: RecordingBarModel) -> (x: CGFloat, y: CGFloat, lift: CGFloat) {
    guard !model.reduceMotion else { return (1, 1, 0) }
    let amount = CGFloat(model.presence)
    return (0.75 + 0.25 * amount, 0.91 + 0.09 * amount, 4 * (1 - amount))
  }

  private func updateRibbon(_ model: RecordingBarModel) {
    let reduce = model.reduceMotion
    let moving = !reduce && model.hasRibbonMotion
    let intensity = reduce ? (model.energy * 3).rounded(.up) / 3 : 1
    if !moving, staticRibbonIntensity == intensity { return }
    staticRibbonIntensity = moving ? nil : intensity

    let count = 13
    let midpoint = Self.bounds.midY - Self.ribbonSlot.minY
    var upper: [CGPoint] = []
    var lower: [CGPoint] = []
    upper.reserveCapacity(count)
    lower.reserveCapacity(count)
    for index in 0..<count {
      let fraction = Double(index) / Double(count - 1)
      let sample = moving ? model.ribbonSample(at: fraction) : (energy: 0.0, onset: 0.0)
      let taper = min(1, fraction * 3.3, (1 - fraction) * 5)
      let x = Self.ribbonSlot.width * fraction
      let lift = 0.55 + 8.05 * sample.energy + 2.5 * sample.onset
      upper.append(CGPoint(x: x, y: midpoint + taper * lift))
      lower.append(CGPoint(x: x, y: midpoint - taper * (0.55 + 4.65 * sample.energy)))
    }
    let fill = CGMutablePath()
    appendCurve(upper, to: fill, startsPath: true)
    appendCurve(Array(lower.reversed()), to: fill, startsPath: false)
    fill.closeSubpath()
    ribbonMask.path = fill
    ribbon.opacity = Float(reduce ? 0.56 + 0.44 * intensity : 1)

    let line = CGMutablePath()
    let edge = upper.dropFirst(2).dropLast().map { CGPoint(x: $0.x, y: $0.y - 0.36) }
    appendCurve(edge, to: line, startsPath: true)
    crest.path = line
    crest.opacity = moving ? Float(min(0.86, model.energy * 1.75)) : 0
    let radius = reduce ? 1.45 : 1.35 + 0.68 * model.energy
    nib.frame = CGRect(x: Self.ribbonSlot.maxX - radius, y: 14 - radius,
                       width: 2 * radius, height: 2 * radius)
    nib.cornerRadius = radius
  }

  private func appendCurve(_ points: [CGPoint], to path: CGMutablePath, startsPath: Bool) {
    guard let first = points.first else { return }
    if startsPath { path.move(to: first) } else { path.addLine(to: first) }
    // Cubic interpolation keeps each syllable rounded as the samples travel left.
    for index in 1..<points.count {
      let start = points[index - 1]
      let end = points[index]
      let before = points[max(0, index - 2)]
      let after = points[min(points.count - 1, index + 1)]
      path.addCurve(
        to: end,
        control1: CGPoint(x: start.x + (end.x - before.x) / 6,
                          y: start.y + (end.y - before.y) / 6),
        control2: CGPoint(x: end.x - (after.x - start.x) / 6,
                          y: end.y - (after.y - start.y) / 6)
      )
    }
  }

  /// A brief dip separates the incoming label from the outgoing label at small sizes.
  private func contentOpacity(_ value: Double) -> Float {
    Float(min(1, max(0, (value - Self.contentFloor) / (1 - Self.contentFloor))))
  }

}

@MainActor
private struct Notice {
  let group = CALayer()
  let glyph = CAShapeLayer()
  let label = CATextLayer()
  let title: String

  init(state: RecordingBarState, title: String) {
    self.title = title
    group.frame = RecordingBarLayers.bounds
    let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
    let start = (group.bounds.width - textWidth - 16) / 2
    glyph.frame = CGRect(x: start, y: 8, width: 12, height: 12)
    glyph.fillColor = nil
    glyph.lineWidth = 1.3
    glyph.lineJoin = .round
    glyph.lineCap = .round
    let mark = CGMutablePath()
    switch state {
    case .processing:
      mark.addLines(between: [CGPoint(x: 0, y: 6), CGPoint(x: 11.5, y: 6)])
    case .done:
      mark.addLines(between: [CGPoint(x: 1.4, y: 6), CGPoint(x: 4.6, y: 3),
                              CGPoint(x: 10.7, y: 9.3)])
    case .error:
      mark.addEllipse(in: CGRect(x: 0.8, y: 0.8, width: 10.4, height: 10.4))
      mark.addLines(between: [CGPoint(x: 6, y: 8.6), CGPoint(x: 6, y: 5.6)])
      mark.addLines(between: [CGPoint(x: 6, y: 3.65), CGPoint(x: 6, y: 3.55)])
    default:
      mark.addLines(between: [CGPoint(x: 3, y: 9), CGPoint(x: 9, y: 3)])
      mark.addLines(between: [CGPoint(x: 3, y: 3), CGPoint(x: 9, y: 9)])
    }
    glyph.path = mark
    group.addSublayer(glyph)
    label.frame = CGRect(x: start + 16, y: 6.75, width: textWidth + 4, height: 14)
    group.addSublayer(label)
  }
}

private func ink(_ rgb: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  NSColor(
    srgbRed: CGFloat((rgb >> 16) & 255) / 255,
    green: CGFloat((rgb >> 8) & 255) / 255,
    blue: CGFloat(rgb & 255) / 255, alpha: alpha
  ).cgColor
}

@MainActor
private func text(
  _ string: String, size: CGFloat, color: CGColor, weight: NSFont.Weight = .medium,
  monospacedDigits: Bool = false
) -> NSAttributedString {
  let font = monospacedDigits
    ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    : NSFont.systemFont(ofSize: size, weight: weight)
  return NSAttributedString(string: string, attributes: [
    .font: font,
    .foregroundColor: NSColor(cgColor: color) ?? .labelColor
  ])
}
