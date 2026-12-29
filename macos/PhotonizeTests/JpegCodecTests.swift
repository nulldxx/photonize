import XCTest
@testable import Photonize

/// JPEG in and out must not change what a DNG's codes mean.
final class JpegCodecTests: XCTestCase {
    func testCodesSurviveWithoutColourManagement() throws {
        // Flat patches, where compression itself loses next to nothing.
        let colours: [[UInt8]] = [[0, 0, 0], [40, 40, 40], [128, 128, 128], [255, 255, 255], [200, 60, 40], [30, 90, 220]]
        for colour in colours {
            let pixels = (0..<64 * 64).flatMap { _ in colour }

            let jpeg = try XCTUnwrap(JpegCodec.encode(JpegImage(width: 64, height: 64, pixels: pixels), quality: 0.9))
            let back = try XCTUnwrap(JpegCodec.decode(jpeg))

            for channel in 0..<3 {
                XCTAssertEqual(Int(back.pixels[(32 * 64 + 32) * 3 + channel]), Int(colour[channel]), accuracy: 2, "\(colour)")
            }
        }
    }

    func testRubbishIsNotDecoded() {
        XCTAssertNil(JpegCodec.decode([]))
        XCTAssertNil(JpegCodec.decode([1, 2, 3, 4, 5, 6]))
        XCTAssertNil(JpegSegments.frame(of: [0xFF, 0xD8, 0xFF, 0xC0, 0xFF, 0xFF, 8]))
    }

    /// TEMPORARY: shows what ImageIO does at each quality.
    func testProbeQuality() throws {
        var pixels = [UInt8](repeating: 0, count: 512 * 512 * 3)
        for i in 0..<512 * 512 {
            pixels[i * 3] = UInt8((i % 512) / 2); pixels[i * 3 + 1] = UInt8((i * 7919) % 97 + 60); pixels[i * 3 + 2] = UInt8((i / 512) / 2)
        }
        for q in stride(from: 0.7, through: 1.0, by: 0.02) {
            let j = JpegCodec.encode(JpegImage(width: 512, height: 512, pixels: pixels), quality: q)!
            let f = JpegSegments.frame(of: j)!
            let back = JpegCodec.decode(j)!
            let error = zip(pixels, back.pixels).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(pixels.count)
            print("PROBE q=\(q) sof=\(String(f.marker, radix: 16)) sampling=\(f.sampling) bytes=\(j.count) error=\(error)")
        }
    }
}
