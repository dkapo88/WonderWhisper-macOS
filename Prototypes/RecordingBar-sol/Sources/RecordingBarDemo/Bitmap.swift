import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct Bitmap {
  let context: CGContext
  let byteCount: Int

  init(size: CGSize, scale: Int) throws {
    let width = Int(size.width) * scale
    let height = Int(size.height) * scale
    let row = width * 4
    let attributes = CGImageAlphaInfo.premultipliedLast.rawValue
      | CGBitmapInfo.byteOrder32Big.rawValue
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: row,
                                  space: colorSpace, bitmapInfo: attributes) else {
      throw RenderError.bitmap
    }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    self.context = context
    self.byteCount = row * height
  }

  func writeFrame() throws {
    guard let data = context.data else { throw RenderError.bitmap }
    try FileHandle.standardOutput.write(contentsOf: Data(
      bytesNoCopy: data, count: byteCount, deallocator: .none
    ))
  }

  func image() throws -> CGImage {
    guard let image = context.makeImage() else { throw RenderError.bitmap }
    return image
  }

  func writePNG(to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(
      url as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else { throw RenderError.destination }
    CGImageDestinationAddImage(destination, try image(), nil)
    guard CGImageDestinationFinalize(destination) else { throw RenderError.destination }
  }
}

enum RenderError: Error { case bitmap, destination, arguments }
