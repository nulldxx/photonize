import XCTest
@testable import Photonize

/// JPEG in and out must not change what a DNG's codes mean.
final class JpegCodecTests: XCTestCase {
    func testCodesSurviveWithoutColourManagement() throws {
        // Flat patches, where compression itself loses next to nothing.
        let colours: [[UInt8]] = [[0, 0, 0], [40, 40, 40], [128, 128, 128], [255, 255, 255], [200, 60, 40], [30, 90, 220]]
        for colour in colours {
            let pixels = (0..<64 * 64).flatMap { _ in colour }

            let jpeg = JpegEncoder.encode(JpegImage(width: 64, height: 64, pixels: pixels), quality: 90)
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

    /// Fine detail in brightness and colour, on a size that is not a whole number of blocks.
    func testDetailSurvivesTheEncoder() throws {
        let width = 203, height = 117
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<width * height {
            let x = i % width, y = i / width
            pixels[i * 3] = UInt8(x)
            pixels[i * 3 + 1] = UInt8(128 + 100 * sin(Double(x * y) / 300))
            pixels[i * 3 + 2] = UInt8(x / 5 % 2 * 150 + 40)
        }
        func error(_ quality: Int) throws -> (bytes: Int, mean: Double) {
            let jpeg = JpegEncoder.encode(JpegImage(width: width, height: height, pixels: pixels), quality: quality)
            let back = try XCTUnwrap(JpegCodec.decode(jpeg))
            XCTAssertEqual([back.width, back.height], [width, height])
            let total = zip(pixels, back.pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            return (jpeg.count, Double(total) / Double(pixels.count))
        }

        let (good, better) = (try error(90), try error(100))
        XCTAssertLessThan(good.mean, 3)
        XCTAssertLessThan(better.mean, 1)
        XCTAssertLessThan(good.bytes, better.bytes)
    }

    /// The largest swings there are, which need the longest codes.
    func testNoiseSurvivesTheEncoder() throws {
        var random = SystemRandomNumberGenerator()
        let pixels = (0..<64 * 64 * 3).map { _ in Bool.random(using: &random) ? UInt8(255) : 0 }

        let jpeg = JpegEncoder.encode(JpegImage(width: 64, height: 64, pixels: pixels), quality: 100)
        let back = try XCTUnwrap(JpegCodec.decode(jpeg))

        let total = zip(pixels, back.pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertLessThan(Double(total) / Double(pixels.count), 1.5)
    }
}
