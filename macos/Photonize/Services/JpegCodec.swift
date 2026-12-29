import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// JPEG in and out of plain RGB bytes, with no colour management in between: a DNG
/// tile's values are measurements, and converting them to a display's colours would
/// change them.
enum JpegCodec {
    static func decode(_ jpeg: [UInt8]) -> JpegImage? {
        guard let source = CGImageSourceCreateWithData(Data(jpeg) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              let space = image.colorSpace
        else { return nil }

        let width = image.width, height = image.height
        let isGrey = space.model == .monochrome
        guard isGrey || space.model == .rgb else { return nil }

        // Drawing into the image's own colour space is what makes this a plain copy.
        let samples = isGrey ? 1 : 4
        var raw = [UInt8](repeating: 0, count: width * height * samples)
        let drawn = raw.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * samples, space: space,
                bitmapInfo: isGrey ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let pixels = [UInt8](unsafeUninitializedCapacity: width * height * 3) { out, count in
            raw.withUnsafeBufferPointer { raw in
                for i in 0..<width * height {
                    let from = i * samples
                    out[i * 3] = raw[from]
                    out[i * 3 + 1] = raw[isGrey ? from : from + 1]
                    out[i * 3 + 2] = raw[isGrey ? from : from + 2]
                }
            }
            count = width * height * 3
        }
        return JpegImage(width: width, height: height, pixels: pixels)
    }

    /// Encodes interleaved RGB, without the metadata ImageIO would add.
    static func encode(_ image: JpegImage, quality: Double) -> [UInt8]? {
        guard let picture = cgImage(rgb: image.pixels, width: image.width, height: image.height) else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, picture, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return JpegSegments.stripped([UInt8](data as Data))
    }

    /// Wraps interleaved RGB bytes, taken to be sRGB, as an image.
    static func cgImage(rgb: [UInt8], width: Int, height: Int) -> CGImage? {
        guard rgb.count == width * height * 3,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgb) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
