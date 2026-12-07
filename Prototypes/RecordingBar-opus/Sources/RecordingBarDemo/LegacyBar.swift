import CoreGraphics
import Foundation

/// Today's bar (`WaveformOverlayController`), redrawn from its constants for the size
/// comparison: 128×28 pt capsule, 19 pt circle buttons, 15 centre-weighted bars.
enum LegacyBar {
  static let width = 128.0, height = 28.0

  static func draw(topCenter: CGPoint, level: Double, scale: Double, in ctx: CGContext) {
    let rect = CGRect(x: topCenter.x - width / 2, y: topCenter.y, width: width, height: height)
    let capsule = CGPath(roundedRect: rect, cornerWidth: 14, cornerHeight: 14, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -5 * scale), blur: 11 * scale,
                  color: CGColor(gray: 0, alpha: 0.30))
    ctx.addPath(capsule)
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 0.97))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(capsule)
    ctx.clip()
    let body = CGGradient(colorsSpace: nil, colors: [
      CGColor(srgbRed: 0.16, green: 0.17, blue: 0.20, alpha: 0.97),
      CGColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 0.97)
    ] as CFArray, locations: nil)!
    ctx.drawLinearGradient(body, start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY),
                           options: [])
    ctx.restoreGState()
    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 13.75,
                       cornerHeight: 13.75, transform: nil))
    ctx.setLineWidth(0.5)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.14))
    ctx.strokePath()

    // Buttons.
    let b = 19.0
    let cancel = CGRect(x: rect.minX + 5, y: rect.midY - b / 2, width: b, height: b)
    let finish = CGRect(x: rect.maxX - 5 - b, y: rect.midY - b / 2, width: b, height: b)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.12))
    ctx.fillEllipse(in: cancel)
    ctx.setFillColor(CGColor(srgbRed: 0.42, green: 0.60, blue: 0.98, alpha: 0.78))
    ctx.fillEllipse(in: finish)
    let inset = max(6, b * 0.33)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
    ctx.setLineWidth(1.7)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: cancel.minX + inset, y: cancel.minY + inset))
    ctx.addLine(to: CGPoint(x: cancel.maxX - inset, y: cancel.maxY - inset))
    ctx.move(to: CGPoint(x: cancel.maxX - inset, y: cancel.minY + inset))
    ctx.addLine(to: CGPoint(x: cancel.minX + inset, y: cancel.maxY - inset))
    ctx.strokePath()
    let s = max(6, b * 0.32)
    ctx.addPath(CGPath(roundedRect: CGRect(x: finish.midX - s / 2, y: finish.midY - s / 2,
                                           width: s, height: s),
                       cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fillPath()

    // 15 bars, centre reaching full height first.
    let controls = 5 + b + 10
    let vis = CGRect(x: rect.minX + controls, y: rect.minY + 4, width: width - controls * 2,
                     height: height - 8)
    let count = 15
    let pitch = vis.width / Double(count)
    let bw = max(1, pitch * 0.52)
    let path = CGMutablePath()
    for i in 0..<count {
      let d = abs(Double(i) - 7) / 7
      let v = min(1, max(0, level * (1.35 - 0.85 * d)) * (1 + 0.12 * sin(Double(i) * 2.3)))
      let h = bw + (vis.height - bw) * v
      let x = vis.minX + pitch * Double(i) + (pitch - bw) / 2
      path.addRoundedRect(in: CGRect(x: x, y: vis.midY - h / 2, width: bw, height: h),
                          cornerWidth: bw / 2, cornerHeight: bw / 2)
    }
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let ramp = CGGradient(colorsSpace: nil, colors: [
      CGColor(srgbRed: 1.00, green: 0.82, blue: 0.35, alpha: 1),
      CGColor(srgbRed: 1.00, green: 0.58, blue: 0.31, alpha: 1),
      CGColor(srgbRed: 0.99, green: 0.40, blue: 0.42, alpha: 1)
    ] as CFArray, locations: nil)!
    ctx.drawLinearGradient(ramp, start: CGPoint(x: vis.minX, y: vis.maxY),
                           end: CGPoint(x: vis.maxX, y: vis.minY), options: [])
    ctx.restoreGState()
  }
}
