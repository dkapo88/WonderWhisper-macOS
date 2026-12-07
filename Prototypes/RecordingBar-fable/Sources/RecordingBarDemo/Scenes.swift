import AppKit
import QuartzCore
import RecordingBar

/// One framed view of a desktop with the bar on it, at some zoom.
final class Cell {
  let container = CALayer()
  let world: World

  /// `menuShown` is how many points of the menu bar stay in view above the bar.
  init(
    frame: CGRect, zoom: CGFloat, backdrop: Backdrop, appearance: RecordingBarAppearance,
    pixelScale: CGFloat, solid: Bool = false, cornerRadius: CGFloat = 0, menuShown: CGFloat? = nil
  ) {
    container.frame = frame
    container.masksToBounds = true
    container.cornerRadius = cornerRadius
    container.cornerCurve = .continuous
    let hidden = menuShown.map { max(0, Backdrop.menuBarHeight - $0) } ?? 0
    let size = CGSize(width: frame.width / zoom, height: frame.height / zoom + hidden)
    let scale = pixelScale * zoom
    let wallpaper = backdrop.image(size: size, scale: scale)
    let blurred = Backdrop.blurred(wallpaper, radius: 22 * scale)
    world = World(
      size: size, wallpaper: wallpaper, blurred: blurred, appearance: appearance,
      renderScale: scale, solid: solid
    )
    world.layer.transform = CATransform3DMakeScale(zoom, zoom, 1)
    container.addSublayer(world.layer)
  }
}

/// A stage plus whatever drives it. `step` advances time by one frame.
protocol Scene: AnyObject {
  var renderer: OffscreenRenderer { get }
  var duration: Double { get }
  func step(_ dt: Double)
}

extension RecordingBarPhase {
  var caption: String {
    switch self {
    case .hidden: return ""
    case .listening: return "listening"
    case .speaking: return "speaking"
    case .processing: return "transcribing"
    case .done: return "done"
    case .error: return "error"
    case .cancelled: return "cancelled"
    }
  }
}

/// The bar at true size on a desktop, a magnified inset, the state, and the input level.
final class ShowcaseScene: Scene {
  let renderer: OffscreenRenderer
  let driver: DemoDriver
  var duration: Double { driver.script.duration }
  private let desktop: Cell
  private let lens: Cell
  private let caption: CATextLayer
  private let meter = CAShapeLayer()
  private let textColour: NSColor
  private var lastCaption = "\u{0}"
  private let meterRect: CGRect

  init(
    script: DemoDriver.Script, backdrop: Backdrop, appearance: RecordingBarAppearance,
    options: RecordingBarModel.Options = .init(), solid: Bool = false, title: String? = nil,
    size: CGSize = CGSize(width: 960, height: 540), scale: CGFloat = 2
  ) {
    renderer = OffscreenRenderer(pointSize: size, scale: scale)
    driver = DemoDriver(script: script, options: options)
    textColour = backdrop.isDark ? NSColor(white: 1, alpha: 0.86) : NSColor(white: 0, alpha: 0.74)
    let quiet = textColour.withAlphaComponent(0.5)

    desktop = Cell(
      frame: CGRect(origin: .zero, size: size), zoom: 1, backdrop: backdrop, appearance: appearance,
      pixelScale: scale, solid: solid
    )
    renderer.stage.addSublayer(desktop.container)

    let zoom: CGFloat = 3
    let lensFrame = CGRect(x: (size.width - 660) / 2, y: size.height * 0.5 - 62, width: 660, height: 174)
    let shadow = CALayer()
    shadow.frame = lensFrame
    shadow.shadowPath = CGPath(roundedRect: shadow.bounds, cornerWidth: 22, cornerHeight: 22, transform: nil)
    shadow.shadowOpacity = 0.28
    shadow.shadowRadius = 26
    shadow.shadowOffset = CGSize(width: 0, height: -10)
    renderer.stage.addSublayer(shadow)
    lens = Cell(
      frame: lensFrame, zoom: zoom, backdrop: backdrop, appearance: appearance, pixelScale: scale,
      solid: solid, cornerRadius: 22, menuShown: 9
    )
    lens.container.borderWidth = 1
    lens.container.borderColor = NSColor(white: 1, alpha: 0.55).cgColor
    renderer.stage.addSublayer(lens.container)

    let actual = Label.make("actual size", size: 10, weight: .medium, colour: quiet, scale: scale)
    actual.frame = CGRect(x: size.width / 2 - 100, y: desktop.world.pillCentre.y - 14 - 22, width: 200, height: 14)
    renderer.stage.addSublayer(actual)
    let magnified = Label.make("3x", size: 10, weight: .medium, colour: quiet, alignment: .right, scale: scale)
    magnified.frame = CGRect(x: lensFrame.maxX - 60, y: lensFrame.minY - 20, width: 60, height: 14)
    renderer.stage.addSublayer(magnified)
    if let title {
      let heading = Label.make(title, size: 12, weight: .semibold, colour: textColour, alignment: .left, scale: scale)
      heading.frame = CGRect(x: lensFrame.minX, y: lensFrame.maxY + 8, width: 500, height: 16)
      renderer.stage.addSublayer(heading)
    }

    caption = Label.make("", size: 17, weight: .semibold, colour: textColour, scale: scale)
    caption.frame = CGRect(x: 0, y: lensFrame.minY - 50, width: size.width, height: 24)
    renderer.stage.addSublayer(caption)

    meterRect = CGRect(x: size.width / 2 - 150, y: lensFrame.minY - 104, width: 300, height: 34)
    let meterLabel = Label.make("input level, the only signal the bar gets", size: 10, colour: quiet, scale: scale)
    meterLabel.frame = CGRect(x: 0, y: meterRect.minY - 18, width: size.width, height: 14)
    renderer.stage.addSublayer(meterLabel)
    let baseline = CALayer()
    baseline.frame = CGRect(x: meterRect.minX, y: meterRect.minY, width: meterRect.width, height: 0.5)
    baseline.backgroundColor = quiet.withAlphaComponent(0.3).cgColor
    renderer.stage.addSublayer(baseline)
    meter.fillColor = textColour.withAlphaComponent(0.14).cgColor
    meter.strokeColor = textColour.withAlphaComponent(0.62).cgColor
    meter.lineWidth = 1
    meter.lineJoin = .round
    meter.contentsScale = scale
    meter.actions = ["path": NSNull()]
    renderer.stage.addSublayer(meter)
  }

  func step(_ dt: Double) {
    driver.advance(by: dt)
    let frame = driver.model.makeFrame()
    desktop.world.update(frame: frame, pointer: driver.pointer, pressed: driver.pointerIsDown)
    lens.world.update(frame: frame, pointer: driver.pointer, pressed: driver.pointerIsDown)

    let text = driver.caption
    if text != lastCaption {
      lastCaption = text
      Label.set(caption, text, size: 17, weight: .semibold, colour: textColour)
    }

    let levels = driver.levels
    let path = CGMutablePath()
    let count = 150
    path.move(to: CGPoint(x: meterRect.minX, y: meterRect.minY))
    for index in 0..<count {
      let sample = index - (count - levels.count)
      let value = sample >= 0 ? CGFloat(levels[sample]) : 0
      let x = meterRect.minX + meterRect.width * CGFloat(index) / CGFloat(count - 1)
      path.addLine(to: CGPoint(x: x, y: meterRect.minY + value * meterRect.height))
    }
    path.addLine(to: CGPoint(x: meterRect.maxX, y: meterRect.minY))
    meter.path = path
  }
}

/// Six desktops at once: light and dark glass over a bright, a dark and a busy wallpaper.
final class MontageScene: Scene {
  let renderer: OffscreenRenderer
  let driver: DemoDriver
  var duration: Double { driver.script.duration }
  private var cells: [Cell] = []
  private let caption: CATextLayer

  init(script: DemoDriver.Script, scale: CGFloat = 2) {
    let size = CGSize(width: 960, height: 540)
    renderer = OffscreenRenderer(pointSize: size, scale: scale)
    renderer.stage.backgroundColor = NSColor(white: 0.09, alpha: 1).cgColor
    driver = DemoDriver(script: script)
    let backdrops: [Backdrop] = [.bright, .dark, .busy]
    let looks: [(RecordingBarAppearance, String)] = [(.dark, "dark"), (.light, "light")]
    let gap: CGFloat = 10
    let header: CGFloat = 44
    let cellWidth = (size.width - gap * 3) / 2
    let cellHeight = (size.height - header - gap * 4) / 3
    for (row, backdrop) in backdrops.enumerated() {
      for (column, look) in looks.enumerated() {
        let frame = CGRect(
          x: gap + CGFloat(column) * (cellWidth + gap),
          y: size.height - header - CGFloat(row + 1) * (cellHeight + gap),
          width: cellWidth, height: cellHeight
        )
        let cell = Cell(
          frame: frame, zoom: 2, backdrop: backdrop, appearance: look.0, pixelScale: scale,
          cornerRadius: 12, menuShown: 12
        )
        cells.append(cell)
        renderer.stage.addSublayer(cell.container)
        let dark = backdrop == .dark
        let tag = Label.make(
          "\(look.1) glass on a \(backdrop.rawValue) wallpaper", size: 10, weight: .medium,
          colour: dark ? NSColor(white: 1, alpha: 0.7) : NSColor(white: 0, alpha: 0.7),
          alignment: .left, scale: scale
        )
        tag.frame = CGRect(x: frame.minX + 12, y: frame.minY + 8, width: 300, height: 14)
        if backdrop == .busy {
          tag.backgroundColor = NSColor(white: 1, alpha: 0.85).cgColor
          tag.frame = CGRect(x: frame.minX + 10, y: frame.minY + 8, width: 196, height: 15)
          tag.cornerRadius = 3
        }
        renderer.stage.addSublayer(tag)
      }
    }
    caption = Label.make("", size: 15, weight: .semibold, colour: NSColor(white: 1, alpha: 0.9), scale: scale)
    caption.frame = CGRect(x: 0, y: size.height - 32, width: size.width, height: 20)
    renderer.stage.addSublayer(caption)
    let note = Label.make("2x", size: 10, weight: .medium, colour: NSColor(white: 1, alpha: 0.45), alignment: .right, scale: scale)
    note.frame = CGRect(x: size.width - 80, y: size.height - 30, width: 68, height: 14)
    renderer.stage.addSublayer(note)
  }

  func step(_ dt: Double) {
    driver.advance(by: dt)
    let frame = driver.model.makeFrame()
    for cell in cells { cell.world.update(frame: frame, pointer: nil, pressed: false) }
    Label.set(caption, driver.caption, size: 15, weight: .semibold, colour: NSColor(white: 1, alpha: 0.9))
  }
}

enum Movies {
  static let clockOrigin = 1000.0

  static func render(_ scene: Scene, to url: URL, ffmpeg: String, fps: Int = 60, probes: [Double] = [], probeDirectory: URL? = nil) {
    let renderer = scene.renderer
    guard let writer = MovieWriter(
      url: url, width: renderer.pixelWidth, height: renderer.pixelHeight, fps: fps, ffmpeg: ffmpeg
    ) else {
      print("ffmpeg not found at \(ffmpeg)")
      return
    }
    let dt = 1.0 / Double(fps)
    let frames = Int((scene.duration * Double(fps)).rounded())
    var pending = probes.sorted()
    for index in 0..<frames {
      scene.step(dt)
      let time = Double(index + 1) * dt
      let bytes = renderer.render(time: clockOrigin + time)
      writer.append(bytes)
      if let next = pending.first, time >= next, let probeDirectory {
        pending.removeFirst()
        let name = String(format: "probe-%05.2f.png", next)
        renderer.writePNG(time: clockOrigin + time, to: probeDirectory.appendingPathComponent(name))
      }
    }
    writer.finish()
    print("wrote \(url.path)")
  }
}
