import XCTest
@testable import Photonize

/// The DNG reader and writer. Files are made with the writer and then altered in place
/// to pose the awkward cases, since a real DNG is megabytes long. The counterpart of the
/// Windows client's `LinearDngTests.cs`.
final class LinearDngTests: XCTestCase {
    private let tagCompression = 259
    private let tagSubIfds = 330
    private let tagTileOffsets = 324
    private let tagBlackLevel = 50714
    private let tagOpcodeList2 = 51009

    func testWhatIsWrittenCanBeReadBack() throws {
        // Smaller than a tile, exactly one, and partial tiles on both edges.
        for (width, height) in [(64, 48), (512, 512), (700, 530)] {
            let pixels = Self.gradient(width, height)
            let reader = try LinearDngReader(data: Self.write(pixels, width, height))

            let image = try reader.decode(reader.main, region: PixelRect(x: 0, y: 0, width: width, height: height))

            XCTAssertEqual([image.width, image.height], [width, height])
            XCTAssertEqual(image.pixels.count, pixels.count)
            let worst = zip(pixels, image.pixels).map { abs(Int($0) - Int($1)) }.max()!
            XCTAssertLessThanOrEqual(worst, 8, "\(width)x\(height)")
        }
    }

    func testARegionAcrossTileEdgesMatchesTheSamePartOfTheWhole() throws {
        let reader = try LinearDngReader(data: Self.write(Self.gradient(700, 600), 700, 600))
        let whole = try reader.decode(reader.main, region: PixelRect(x: 0, y: 0, width: 700, height: 600))

        let part = try reader.decode(reader.main, region: PixelRect(x: 500, y: 490, width: 60, height: 50))

        for y in 0..<50 {
            let from = ((y + 490) * 700 + 500) * 3
            XCTAssertEqual(Array(whole.pixels[from..<from + 180]), Array(part.pixels[y * 180..<(y + 1) * 180]))
        }
    }

    func testStoredCodesReadAsTheLinearLightTheyWereEncodedFrom() throws {
        let linear = try LinearDngReader(data: Self.write(Self.gradient(64, 64), 64, 64)).main.linear

        for light in [0.0, 0.05, 0.18, 0.5, 1.0] {
            let code = Int((LinearDngWriter.encodeLinear(light) * 255).rounded())
            for channel in linear { XCTAssertEqual(Double(channel[code]), light, accuracy: 0.005) }
        }
    }

    func testBlackLevelIsTakenOffBeforeTheCurve() throws {
        var dng = Self.write(Self.gradient(64, 64), 64, 64)
        Self.put(51 * 10000, at: valueOffset(dng, tagBlackLevel), size: 4, in: &dng) // red only

        let linear = try LinearDngReader(data: dng).main.linear

        XCTAssertEqual(linear[0][51], 0)
        XCTAssertEqual(linear[0][153], 0.25, accuracy: 0.001) // halfway from 51 to 255, squared
        XCTAssertEqual(linear[1][51], 0.04, accuracy: 0.001)  // untouched
    }

    func testAnUnknownMandatoryCorrectionIsRefused() {
        var dng = Self.write(Self.gradient(64, 64), 64, 64)
        dng[valueOffset(dng, tagOpcodeList2) + 7] = 99 // id of the first opcode

        XCTAssertThrowsError(try LinearDngReader(data: dng)) { XCTAssertTrue($0 is DngFormatError) }
    }

    func testAnUnknownOptionalCorrectionIsSkipped() throws {
        var dng = Self.write(Self.gradient(64, 64), 64, 64)
        let at = valueOffset(dng, tagOpcodeList2)
        dng[at + 7] = 99
        dng[at + 15] = 1 // flags: optional

        // Red loses its curve; the others keep theirs.
        let linear = try LinearDngReader(data: dng).main.linear
        XCTAssertEqual(linear[0][128], 0.5, accuracy: 0.01)
        XCTAssertEqual(linear[1][128], 0.25, accuracy: 0.01)
    }

    func testOtherKindsOfCompressionAreRefusedWithAdvice() {
        var dng = Self.write(Self.gradient(64, 64), 64, 64)
        Self.put(7, at: entryOffset(dng, tagCompression) + 8, size: 2, in: &dng)

        XCTAssertThrowsError(try LinearDngReader(data: dng)) {
            XCTAssertTrue($0.localizedDescription.contains("lossy"))
        }
    }

    func testATruncatedFileIsRefused() {
        let dng = Self.write(Self.gradient(64, 64), 64, 64)
        for length in [0, 5, 200] {
            XCTAssertThrowsError(try LinearDngReader(data: dng.prefix(length))) { XCTAssertTrue($0 is DngFormatError) }
        }
    }

    func testMissingTileDataIsReportedWhenItIsNeeded() throws {
        let dng = Self.write(Self.gradient(64, 64), 64, 64)
        let reader = try LinearDngReader(data: dng.dropLast(100))

        XCTAssertThrowsError(try reader.decode(reader.main, region: PixelRect(x: 0, y: 0, width: 64, height: 64))) {
            XCTAssertTrue($0 is DngFormatError)
        }
    }

    /// Swift traps where .NET throws, so a damaged file could take the whole app down.
    /// Any outcome is fine here except a crash.
    func testDamagedFilesNeverCrash() {
        let dng = Self.write(Self.gradient(64, 64), 64, 64)
        let structure = Self.little(dng, at: Self.find(dng, ifd: 8, tag: 273) + 8, size: 4) // up to the preview
        var random = SystemRandomNumberGenerator()

        for round in 0..<1500 {
            var damaged = dng
            for _ in 0..<(1 + round % 4) {
                damaged[Int.random(in: 4..<structure, using: &random)] =
                    [0, 1, 0x7F, 0x80, 0xFF].randomElement(using: &random)!
            }
            guard let reader = try? LinearDngReader(data: damaged),
                  reader.main.width * reader.main.height < 1_000_000 else { continue }
            _ = try? reader.decodeForDisplay(minimum: 32)
        }
    }

    func testALargeFileWithNoSmallCopiesIsShrunkForDisplay() throws {
        let reader = try LinearDngReader(data: Self.write(Self.gradient(1300, 1000), 1300, 1000))

        let image = try reader.decodeForDisplay(minimum: 400)

        XCTAssertEqual([image.width, image.height], [433, 333])
    }

    /// The first IFD's preview is what the grid, Finder and Windows all show.
    func testThePreviewIsAnUprightJpegInScreenValues() throws {
        // Everything the same code, which the table turns into 200.
        let pixels = [UInt8](repeating: 100, count: 3000 * 300 * 3)
        let dng = try LinearDngWriter.encode(
            pixels: pixels, width: 3000, height: 300, previewTable: [UInt8](repeating: 200, count: 256))
        func value(_ tag: Int) -> Int { Self.little(dng, at: Self.find(dng, ifd: 8, tag: tag) + 8, size: 4) }

        let jpeg = [UInt8](dng[value(273)..<value(273) + value(279)])
        let preview = try XCTUnwrap(JpegCodec.decode(jpeg))

        XCTAssertEqual(value(274), 1)
        XCTAssertEqual([value(256), value(257)], [2048, 205])
        XCTAssertEqual([preview.width, preview.height], [2048, 205])
        XCTAssertTrue(preview.pixels.allSatisfy { abs(Int($0) - 200) <= 2 })
    }

    /// What a raw editor requires of a tile: baseline JPEG, and here also full colour
    /// detail and none of the encoder's own metadata.
    func testTilesArePlainBaselineJpegs() throws {
        // Hard red and blue edges, which halved colour resolution would smear.
        var pixels = [UInt8](repeating: 0, count: 512 * 512 * 3)
        for i in 0..<512 * 512 { pixels[i * 3 + (i % 512 / 8 % 2) * 2] = 230 }
        let dng = Self.write(pixels, 512, 512)
        let offset = Self.little(dng, at: entryOffset(dng, tagTileOffsets) + 8, size: 4)
        let tile = [UInt8](dng[offset...])

        let frame = try XCTUnwrap(JpegSegments.frame(of: tile))
        XCTAssertTrue(frame.isBaseline)
        XCTAssertEqual([frame.width, frame.height], [512, 512])
        XCTAssertEqual(frame.sampling.count, 3)
        XCTAssertTrue(frame.hasFullColourDetail, "sampling \(frame.sampling)")
        XCTAssertEqual(Array(tile[2..<4]), [0xFF, 0xEE], "the Adobe marker comes first")
        XCTAssertNil(ImageMetadata.exifPayload(inJPEG: Data(tile)))
    }

    // MARK: - Helpers

    static func write(_ pixels: [UInt8], _ width: Int, _ height: Int) -> Data {
        try! LinearDngWriter.encode(pixels: pixels, width: width, height: height, previewTable: Array(0...255))
    }

    static func gradient(_ width: Int, _ height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 90, count: width * height * 3)
        for i in 0..<width * height {
            pixels[i * 3] = UInt8((i % width) * 255 / width)
            pixels[i * 3 + 1] = UInt8((i / width) * 255 / height)
        }
        return pixels
    }

    private static func little(_ data: Data, at: Int, size: Int) -> Int {
        (0..<size).reduce(0) { $0 | Int(data[at + $1]) << (8 * $1) }
    }

    private static func put(_ value: Int, at: Int, size: Int, in data: inout Data) {
        for i in 0..<size { data[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    private static func find(_ dng: Data, ifd: Int, tag: Int) -> Int {
        (0..<little(dng, at: ifd, size: 2)).map { ifd + 2 + $0 * 12 }.first { little(dng, at: $0, size: 2) == tag }!
    }

    /// Where a tag's 12-byte entry sits in the full-size image's IFD.
    private func entryOffset(_ dng: Data, _ tag: Int) -> Int {
        let image = Self.little(dng, at: Self.find(dng, ifd: 8, tag: tagSubIfds) + 8, size: 4)
        return Self.find(dng, ifd: image, tag: tag)
    }

    private func valueOffset(_ dng: Data, _ tag: Int) -> Int {
        Self.little(dng, at: entryOffset(dng, tag) + 8, size: 4)
    }
}
