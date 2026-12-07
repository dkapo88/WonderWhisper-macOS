import AppKit
import QuartzCore
import RecordingBar

/// Everything rendered for review, all offscreen.
enum Proof {
  static func render(what: String, to out: URL, ffmpeg: String, probes: [Double]) {
    let all = what == "all"
    if what == "probe" {
      probe(to: out, times: probes)
      return
    }
    if what == "breath-check" {
      breathCheck(to: out)
      return
    }
    if all || what == "hero" {
      let scene = ShowcaseScene(script: .hero(), backdrop: .neutral, appearance: .dark)
      Movies.render(scene, to: out.appendingPathComponent("hero.mp4"), ffmpeg: ffmpeg)
    }
    if all || what == "hero-light" {
      let scene = ShowcaseScene(script: .hero(), backdrop: .neutral, appearance: .light)
      Movies.render(scene, to: out.appendingPathComponent("hero-light.mp4"), ffmpeg: ffmpeg)
    }
    if all || what == "montage" {
      Movies.render(MontageScene(script: .short()), to: out.appendingPathComponent("montage-light-dark-backdrops.mp4"), ffmpeg: ffmpeg)
    }
    if all || what == "reduce-motion" {
      var options = RecordingBarModel.Options()
      options.reduceMotion = true
      let scene = ShowcaseScene(
        script: .short(), backdrop: .neutral, appearance: .dark, options: options,
        title: "Reduce Motion: fades and a still line that follows the level"
      )
      Movies.render(scene, to: out.appendingPathComponent("reduce-motion.mp4"), ffmpeg: ffmpeg)
    }
    if all || what == "stills" { stills(to: out.appendingPathComponent("stills"), ffmpeg: ffmpeg) }
    if all || what == "compare" { compare(to: out.appendingPathComponent("size-comparison.png")) }
  }

  // MARK: - Stills

  private struct Shot {
    var name: String
    var caption: String
    var time: Double
    var script: DemoDriver.Script = .hero()
    var reduceMotion = false
    var solid = false
    var backdrop: Backdrop = .neutral
  }

  private static func stills(to directory: URL, ffmpeg: String) {
    var silent = DemoDriver.Script(duration: 8)
    silent.events = [(0.2, .state(.recording))]
    var plainError = DemoDriver.Script(duration: 8)
    plainError.phrases = [.init(start: 0.8, duration: 1.2, loudness: 0.45)]
    plainError.events = [(0.2, .state(.recording)), (2.2, .state(.processing)), (3.0, .state(.error(message: nil)))]

    let shots = [
      Shot(name: "01-appear", caption: "appear: a dot lands, then unfurls", time: 0.93),
      Shot(name: "02-listening", caption: "listening: the nib rests on the line and breathes", time: 2.0),
      Shot(name: "03-speaking", caption: "speaking: the voice writes", time: 5.0),
      Shot(name: "04-whisper", caption: "whisper: small, light strokes", time: 7.9),
      Shot(name: "05-loud", caption: "loud: tall, heavy ascenders", time: 9.95),
      Shot(name: "06-controls", caption: "hover: Cancel and Finish", time: 14.3),
      Shot(name: "07-setting-type", caption: "transcribing, 0.2 s in: the scrawl is pressed into type", time: 14.9),
      Shot(name: "08-transcribing", caption: "transcribing: set type, a caret, a slow shimmer", time: 15.9),
      Shot(name: "09-done", caption: "done", time: 17.75),
      Shot(name: "10-dismiss", caption: "dismiss: back up into the menu bar", time: 18.37),
      Shot(name: "11-error-message", caption: "error with a message: grows to fit, then leaves", time: 23.0),
      Shot(name: "12-error", caption: "error without a message", time: 3.6, script: plainError),
      Shot(name: "13-cancelled", caption: "cancelled: the ink is wiped", time: 27.57),
      Shot(name: "14-no-audio", caption: "no audio after 4 s: a hint replaces the clock", time: 6.0, script: silent),
      Shot(name: "15-reduce-motion", caption: "Reduce Motion: a still line follows the level", time: 4.4, reduceMotion: true),
      Shot(name: "16-reduce-transparency", caption: "Reduce Transparency: opaque", time: 5.0, solid: true),
      Shot(name: "17-on-bright", caption: "over a very bright wallpaper", time: 5.0, backdrop: .bright),
      Shot(name: "18-on-dark", caption: "over a very dark wallpaper", time: 5.0, backdrop: .dark),
      Shot(name: "19-on-busy", caption: "over a busy wallpaper", time: 5.0, backdrop: .busy)
    ]
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for shot in shots {
      for (look, suffix) in [(RecordingBarAppearance.dark, "dark"), (.light, "light")] {
        let url = directory.appendingPathComponent("\(shot.name)-\(suffix).png")
        still(shot, appearance: look, to: url)
      }
    }
    // The bar at its true size, one image per pixel density, enlarged without smoothing
    // so every pixel can be inspected.
    for density in [1, 2] {
      let driver = DemoDriver(script: .hero())
      var time = 0.0
      while time < 5.0 {
        driver.advance(by: 1.0 / 120)
        time += 1.0 / 120
      }
      let size = CGSize(width: 200, height: 56)
      let renderer = OffscreenRenderer(pointSize: size, scale: CGFloat(density))
      let cell = Cell(
        frame: CGRect(origin: .zero, size: size), zoom: 1, backdrop: .neutral, appearance: .dark,
        pixelScale: CGFloat(density), menuShown: 8
      )
      renderer.stage.addSublayer(cell.container)
      cell.world.update(frame: driver.model.makeFrame(), pointer: nil, pressed: false)
      let raw = directory.appendingPathComponent("raw-\(density)x.png")
      renderer.writePNG(time: Movies.clockOrigin, to: raw)
      let enlarged = directory.deletingLastPathComponent().appendingPathComponent("pixels-at-\(density)x.png")
      let zoom = Process()
      zoom.executableURL = URL(fileURLWithPath: ffmpeg)
      zoom.arguments = [
        "-y", "-loglevel", "error", "-i", raw.path, "-vf", "scale=iw*\(12 / density):-1:flags=neighbor",
        "-frames:v", "1", enlarged.path
      ]
      try? zoom.run()
      zoom.waitUntilExit()
      try? FileManager.default.removeItem(at: raw)
    }

    // One sheet with every state, dark on the left and light on the right.
    let sheet = directory.deletingLastPathComponent().appendingPathComponent("states-sheet.png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ffmpeg)
    process.arguments = [
      "-y", "-loglevel", "error", "-pattern_type", "glob", "-i", directory.path + "/*.png",
      "-vf", "scale=iw/2:-1,tile=2x\(shots.count):padding=6:color=0x202024", "-frames:v", "1", sheet.path
    ]
    try? process.run()
    process.waitUntilExit()
    print("wrote \(shots.count * 2) stills to \(directory.path) and \(sheet.path)")
  }

  private static func still(_ shot: Shot, appearance: RecordingBarAppearance, to url: URL) {
    var options = RecordingBarModel.Options()
    options.reduceMotion = shot.reduceMotion
    let driver = DemoDriver(script: shot.script, options: options)
    var time = 0.0
    while time < shot.time {
      driver.advance(by: 1.0 / 120)
      time += 1.0 / 120
    }
    let scale: CGFloat = 2
    let size = CGSize(width: 720, height: 216)
    let renderer = OffscreenRenderer(pointSize: size, scale: scale)
    let cell = Cell(
      frame: CGRect(x: 0, y: 30, width: size.width, height: size.height - 30), zoom: 3,
      backdrop: shot.backdrop, appearance: appearance, pixelScale: scale, solid: shot.solid, menuShown: 8
    )
    renderer.stage.backgroundColor = NSColor(white: 0.10, alpha: 1).cgColor
    renderer.stage.addSublayer(cell.container)
    cell.world.update(frame: driver.model.makeFrame(), pointer: driver.pointer, pressed: driver.pointerIsDown)
    let text = "\(shot.caption)  ·  \(appearance == .dark ? "dark" : "light")"
    let label = Label.make(text, size: 12, weight: .medium, colour: NSColor(white: 1, alpha: 0.82), scale: scale)
    label.frame = CGRect(x: 0, y: 7, width: size.width, height: 16)
    renderer.stage.addSublayer(label)
    renderer.writePNG(time: Movies.clockOrigin, to: url)
  }

  // MARK: - Size comparison

  private static func compare(to url: URL) {
    let scale: CGFloat = 2
    let zoom: CGFloat = 3
    let size = CGSize(width: 960, height: 330)
    let renderer = OffscreenRenderer(pointSize: size, scale: scale)
    renderer.stage.backgroundColor = NSColor(white: 0.10, alpha: 1).cgColor

    let driver = DemoDriver(script: .hero())
    var time = 0.0
    while time < 5.0 {
      driver.advance(by: 1.0 / 120)
      time += 1.0 / 120
    }
    let half = (size.width - 30) / 2
    let cellHeight: CGFloat = 190
    let top = size.height - 46 - cellHeight
    let left = Cell(
      frame: CGRect(x: 10, y: top, width: half, height: cellHeight), zoom: zoom, backdrop: .neutral,
      appearance: .dark, pixelScale: scale, cornerRadius: 12, menuShown: 8
    )
    let right = Cell(
      frame: CGRect(x: 20 + half, y: top, width: half, height: cellHeight), zoom: zoom, backdrop: .neutral,
      appearance: .dark, pixelScale: scale, cornerRadius: 12, menuShown: 8
    )
    renderer.stage.addSublayer(left.container)
    renderer.stage.addSublayer(right.container)
    right.world.update(frame: driver.model.makeFrame(), pointer: nil, pressed: false)

    let legacy = LegacyBar.make(renderScale: scale * zoom)
    let centre = left.world.pillCentre
    legacy.position = CGPoint(x: centre.x, y: centre.y)
    left.world.layer.addSublayer(legacy)

    let white = NSColor(white: 1, alpha: 0.9)
    let quiet = NSColor(white: 1, alpha: 0.55)
    func heading(_ text: String, x: CGFloat) {
      let label = Label.make(text, size: 13, weight: .semibold, colour: white, alignment: .left, scale: scale)
      label.frame = CGRect(x: x + 4, y: size.height - 34, width: half, height: 18)
      renderer.stage.addSublayer(label)
    }
    heading("Today: 128 x 28 pt (256 x 56 px at 2x)", x: 10)
    heading("This take: 120 x 28 pt while recording (240 x 56 px at 2x)", x: 20 + half)

    // A ruler under each pill, drawn in the cell at the same zoom.
    func ruler(in cell: Cell, width: CGFloat, text: String) {
      let c = cell.container.convert(cell.world.pillCentre, from: cell.world.layer)
      let y = c.y - 14 * zoom - 16
      let line = CAShapeLayer()
      let path = CGMutablePath()
      let x0 = c.x - width * zoom / 2
      let x1 = c.x + width * zoom / 2
      path.move(to: CGPoint(x: x0, y: y - 4))
      path.addLine(to: CGPoint(x: x0, y: y + 4))
      path.move(to: CGPoint(x: x0, y: y))
      path.addLine(to: CGPoint(x: x1, y: y))
      path.move(to: CGPoint(x: x1, y: y - 4))
      path.addLine(to: CGPoint(x: x1, y: y + 4))
      line.path = path
      line.strokeColor = NSColor(white: 0, alpha: 0.6).cgColor
      line.lineWidth = 1
      line.contentsScale = scale
      cell.container.addSublayer(line)
      let label = Label.make(text, size: 11, weight: .medium, colour: NSColor(white: 0, alpha: 0.7), scale: scale)
      label.frame = CGRect(x: c.x - 150, y: y - 22, width: 300, height: 15)
      cell.container.addSublayer(label)
    }
    ruler(in: left, width: 128, text: "128 pt")
    ruler(in: right, width: 120, text: "120 pt")

    let note = Label.make(
      "Same scale (3x), same wallpaper. Height is 28 pt in both. This take narrows to 92 pt while transcribing and 44 pt when done; "
        + "it only exceeds 128 pt for an error with a message.",
      size: 11, colour: quiet, alignment: .left, scale: scale
    )
    note.isWrapped = true
    note.frame = CGRect(x: 14, y: 14, width: size.width - 28, height: 44)
    renderer.stage.addSublayer(note)
    renderer.writePNG(time: Movies.clockOrigin, to: url)
    print("wrote \(url.path)")
  }

  /// Checks the idle path the live view uses: once the model is idle the nib's breath
  /// is a Core Animation animation, not per-frame work. Renders it at three phases.
  private static func breathCheck(to out: URL) {
    var script = DemoDriver.Script(duration: 60)
    script.events = [(0.1, .state(.recording))]
    script.phrases = [.init(start: 0.5, duration: 1.0, loudness: 0.5)]
    let driver = DemoDriver(script: script)
    while driver.model.activity != .idle, driver.time < 20 { driver.advance(by: 1.0 / 60) }
    let renderer = OffscreenRenderer(pointSize: CGSize(width: 240, height: 64), scale: 6)
    let cell = Cell(
      frame: CGRect(x: 0, y: 0, width: 240, height: 64), zoom: 1, backdrop: .neutral,
      appearance: .dark, pixelScale: 6, menuShown: 8
    )
    renderer.stage.addSublayer(cell.container)
    cell.world.update(frame: driver.model.makeFrame(), pointer: nil, pressed: false)
    let period = RecordingBarModel.breathPeriod
    cell.world.bar.startBreathing(period: period, phase: 0, base: driver.model.makeFrame())
    let now = CACurrentMediaTime()
    for (index, phase) in [0.0, 0.25, 0.5].enumerated() {
      let url = out.appendingPathComponent("breath-\(index).png")
      renderer.writePNG(time: now + phase * period, to: url)
    }
    print("idle after \(driver.time) s; wrote breath-0...2.png")
  }

  // MARK: - Design probe

  /// Quick look for design work: crops of the magnified inset at the given times.
  private static func probe(to out: URL, times: [Double]) {
    let flags = CommandLine.arguments
    let look: RecordingBarAppearance = flags.contains("--light") ? .light : .dark
    var options = RecordingBarModel.Options()
    options.reduceMotion = flags.contains("--reduce-motion")
    let script: DemoDriver.Script = flags.contains("--short") ? .short() : .hero()
    let scene = ShowcaseScene(script: script, backdrop: .neutral, appearance: look, options: options)
    let directory = out.appendingPathComponent("probes")
    try? FileManager.default.removeItem(at: directory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var pending = times.sorted()
    var time = 0.0
    while let next = pending.first, time < scene.duration {
      scene.step(1.0 / 60)
      time += 1.0 / 60
      guard time >= next else { continue }
      pending.removeFirst()
      guard let image = scene.renderer.image(time: Movies.clockOrigin + time),
            let crop = image.cropping(to: CGRect(x: 300, y: 316, width: 1320, height: 460)) else { continue }
      let url = directory.appendingPathComponent(String(format: "probe-%06.3f.png", next))
      try? NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?.write(to: url)
    }
  }
}
