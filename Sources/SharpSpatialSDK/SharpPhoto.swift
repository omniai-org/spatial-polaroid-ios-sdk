import CoreGraphics
import Foundation
import ImageIO

public struct SharpPhoto: @unchecked Sendable {
    public let image: CGImage
    public let disparityFactor: Float
    let pixels: Data

    public init(data: Data) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary)
        else { throw SharpError.image }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let focal = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.floatValue ?? 30
        let focal35mm = focal.isFinite && focal > 0 ? focal : 30
        disparityFactor = focal35mm * hypot(Float(photo.width), Float(photo.height)) / hypot(36, 24) / Float(photo.width)
        pixels = try Self.rgba(photo, width: photo.width, height: photo.height)
        guard let provider = CGDataProvider(data: pixels as CFData),
              let normalized = CGImage(width: photo.width, height: photo.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: photo.width * 4, space: Self.sRGB, bitmapInfo: Self.bitmapInfo,
                                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw SharpError.image }
        image = normalized
    }

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        .union(.byteOrder32Big)

    static func rgba(_ image: CGImage, width: Int, height: Int) throws -> Data {
        var bytes = Data(count: width * height * 4)
        try bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width*4,
                                          space: sRGB, bitmapInfo: bitmapInfo.rawValue)
            else { throw SharpError.image }
            context.interpolationQuality = .high
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for index in stride(from: 3, to: raw.count, by: 4) { raw[index] = 255 }
        }
        return bytes
    }
}
