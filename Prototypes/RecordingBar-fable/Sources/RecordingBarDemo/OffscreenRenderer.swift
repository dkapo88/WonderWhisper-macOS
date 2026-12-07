import AppKit
import Metal
import QuartzCore

/// Renders a layer tree to pixels with no window, so nothing ever appears on screen.
final class OffscreenRenderer {
  let pointSize: CGSize
  let scale: CGFloat
  let pixelWidth: Int
  let pixelHeight: Int
  /// Add content here. Coordinates are in points, origin bottom-left.
  let stage = CALayer()

  private let root = CALayer()
  private let texture: MTLTexture
  private let queue: MTLCommandQueue
  private let renderer: CARenderer
  private var raw: [UInt8]
  private var flipped: [UInt8]

  init(pointSize: CGSize, scale: CGFloat) {
    self.pointSize = pointSize
    self.scale = scale
    pixelWidth = Int((pointSize.width * scale).rounded())
    pixelHeight = Int((pointSize.height * scale).rounded())
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      fatalError("Offscreen rendering needs a Metal device")
    }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: pixelWidth, height: pixelHeight, mipmapped: false
    )
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      fatalError("Could not create the offscreen texture")
    }
    self.texture = texture
    self.queue = queue
    renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
    raw = [UInt8](repeating: 0, count: pixelWidth * pixelHeight * 4)
    flipped = raw

    root.bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
    root.anchorPoint = .zero
    root.backgroundColor = NSColor.black.cgColor
    stage.anchorPoint = .zero
    stage.bounds = CGRect(origin: .zero, size: pointSize)
    stage.transform = CATransform3DMakeScale(scale, scale, 1)
    root.addSublayer(stage)
    renderer.layer = root
    renderer.bounds = root.bounds
  }

  /// Draws the stage and returns top-down BGRA bytes.
  func render(time: CFTimeInterval) -> [UInt8] {
    CATransaction.flush()
    renderer.beginFrame(atTime: time, timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
    if let sync = queue.makeCommandBuffer() {
      sync.commit()
      sync.waitUntilCompleted()
    }
    let rowBytes = pixelWidth * 4
    raw.withUnsafeMutableBytes { buffer in
      guard let base = buffer.baseAddress else { return }
      texture.getBytes(
        base, bytesPerRow: rowBytes,
        from: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight), mipmapLevel: 0
      )
    }
    for row in 0..<pixelHeight {
      let source = (pixelHeight - 1 - row) * rowBytes
      let target = row * rowBytes
      flipped.replaceSubrange(target..<(target + rowBytes), with: raw[source..<(source + rowBytes)])
    }
    return flipped
  }

  /// Draws without reading back, for timing.
  func renderOnly(time: CFTimeInterval) {
    CATransaction.flush()
    renderer.beginFrame(atTime: time, timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
  }

  func image(time: CFTimeInterval) -> CGImage? {
    var bytes = render(time: time)
    let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return bytes.withUnsafeMutableBytes { buffer -> CGImage? in
      guard let context = CGContext(
        data: buffer.baseAddress, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
        bytesPerRow: pixelWidth * 4, space: space, bitmapInfo: info
      ) else { return nil }
      return context.makeImage()
    }
  }

  func writePNG(time: CFTimeInterval, to url: URL) {
    guard let image = image(time: time) else { return }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = pointSize
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: url)
  }
}

/// Pipes raw frames straight into ffmpeg, so no image sequence touches the disk.
final class MovieWriter {
  private let process = Process()
  private let pipe = Pipe()

  init?(url: URL, width: Int, height: Int, fps: Int, ffmpeg: String) {
    guard FileManager.default.isExecutableFile(atPath: ffmpeg) else { return nil }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    process.executableURL = URL(fileURLWithPath: ffmpeg)
    process.arguments = [
      "-y", "-loglevel", "error", "-f", "rawvideo", "-pixel_format", "bgra",
      "-video_size", "\(width)x\(height)", "-framerate", "\(fps)", "-i", "-",
      "-c:v", "libx264", "-preset", "slow", "-crf", "16", "-pix_fmt", "yuv420p",
      "-movflags", "+faststart", url.path
    ]
    process.standardInput = pipe
    do { try process.run() } catch { return nil }
  }

  func append(_ frame: [UInt8]) {
    frame.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress else { return }
      let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: buffer.count, deallocator: .none)
      try? pipe.fileHandleForWriting.write(contentsOf: data)
    }
  }

  func finish() {
    try? pipe.fileHandleForWriting.close()
    process.waitUntilExit()
  }
}
