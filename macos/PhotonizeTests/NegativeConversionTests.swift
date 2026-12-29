import XCTest
@testable import Photonize

/// Turning negatives into positives: the tone arithmetic, finding the frame, the crop
/// and turning geometry, and the file handling around them. The counterpart of the
/// Windows client's `NegativeConversionTests.cs`.
final class NegativeConversionTests: XCTestCase {
    typealias Light = (r: Double, g: Double, b: Double)

    static let straight = [[Float]](repeating: (0..<256).map { Float($0) / 255 }, count: 3)

    // MARK: - Tones

    func testClearFilmBecomesBlackAndDenseFilmWhite() {
        var settings = NegativeSettings()
        settings.filmBase = ChannelValues(0.8, 0.8, 0.8)
        settings.whiteDensity = ChannelValues(1, 1, 1)

        let curve = NegativeInversion.buildCurves(settings, linear: Self.straight)[1]

        XCTAssertEqual(curve[204], 0, accuracy: 1e-6)  // the film base itself
        XCTAssertEqual(curve[20], 1, accuracy: 0.02)   // a tenth of its light: density 1
        for code in 1..<256 {
            XCTAssertLessThanOrEqual(curve[code], curve[code - 1], "more light must never give a brighter positive")
        }
    }

    func testEverySliderKeepsTonesInOrder() {
        let sliders: [WritableKeyPath<NegativeSettings, Double>] =
            [\.exposure, \.contrast, \.blacks, \.whites, \.warmth, \.tint]
        for slider in sliders {
            for amount in [-1.0, 1.0] {
                var settings = NegativeSettings()
                settings.film = .colour
                settings.whiteDensity = ChannelValues(1.5, 1.5, 1.5)
                settings[keyPath: slider] = amount

                for curve in NegativeInversion.buildCurves(settings, linear: Self.straight) {
                    XCTAssertTrue(curve.allSatisfy { (0...1).contains($0) })
                    XCTAssertTrue(zip(curve, curve.dropFirst()).allSatisfy { $1 <= $0 + 1e-9 })
                }
            }
        }
    }

    func testTheToneSlidersBrightenToTheRight() {
        func middle(_ slider: WritableKeyPath<NegativeSettings, Double>, _ amount: Double) -> Double {
            var settings = NegativeSettings()
            settings.whiteDensity = ChannelValues(1.5, 1.5, 1.5)
            settings[keyPath: slider] = amount
            return NegativeInversion.buildCurves(settings, linear: Self.straight)[1][60]
        }

        for slider in [\NegativeSettings.exposure, \.whites, \.blacks] {
            XCTAssertGreaterThan(middle(slider, 0.5), middle(slider, 0))
        }
    }

    func testBlackAndWhiteFilmComesOutNeutralWhateverTheLightSource() {
        // Every channel is read from green, so a tinted scan cannot tint the result.
        var settings = NegativeSettings()
        settings.filmBase = ChannelValues(0.45, 0.85, 0.55)
        settings.warmth = 1
        settings.tint = 1

        let curves = NegativeInversion.buildCurves(settings, linear: Self.straight)

        XCTAssertEqual(curves[0], curves[1])
        XCTAssertEqual(curves[2], curves[1])
        XCTAssertEqual(settings.sourceChannels, [1, 1, 1])
    }

    func testTheOrangeMaskOfColourFilmIsRemoved() {
        // The same grey ramp seen through an orange base: each channel is scaled down.
        let image = Self.paint(200, 50) { x, _ in
            let light = pow(10, -Double(x) / 200)
            return (light * 0.9, light * 0.5, light * 0.25)
        }
        var settings = NegativeSettings()
        settings.film = .colour
        settings.filmBase = ChannelValues(0.9, 0.5, 0.25)
        settings = NegativeInversion.withAutoLevels(settings, image: image)

        let tables = NegativeInversion.toScreenTables(NegativeInversion.buildCurves(settings, linear: image.linear))
        let pixels = PictureOrientation.upright.apply(
            image.pixels, width: 200, height: 50, tables: tables, sourceChannels: settings.sourceChannels
        ).pixels.map(Int.init)

        // Blue has only a quarter of the codes to work with, and in the dense end one of
        // them is worth about ten levels of the result.
        for x in [40, 100, 160] {
            XCTAssertEqual(pixels[x * 3], pixels[x * 3 + 1], accuracy: 10)
            XCTAssertEqual(pixels[x * 3 + 2], pixels[x * 3 + 1], accuracy: 10)
        }
    }

    func testOnlyFilmWhoseChannelsDisagreeIsTakenForColour() {
        let base = ChannelValues(0.8, 0.8, 0.8)
        let mono = Self.paint(80, 80) { x, _ in Self.grey(0.1 + Double(x) * 0.008) }
        let colour = Self.paint(80, 80) { x, y in (0.1 + Double(x) * 0.008, 0.1 + Double(y) * 0.008, 0.4) }

        XCTAssertEqual(NegativeInversion.guessFilm(mono, crop: .full, filmBase: base), .blackAndWhite)
        XCTAssertEqual(NegativeInversion.guessFilm(colour, crop: .full, filmBase: base), .colour)
    }

    func testLevelsIgnoreEverythingOutsideTheCrop() {
        // Pitch-black holder around a mid-toned picture.
        let image = Self.paint(100, 100) { x, y in
            Self.grey((21..<80).contains(x) && (21..<80).contains(y) ? 0.2 + Double(x) * 0.004 : 0)
        }
        var settings = NegativeSettings()
        let whole = NegativeInversion.withAutoLevels(settings, image: image)
        settings.crop = CropRect(left: 0.25, top: 0.25, right: 0.75, bottom: 0.75)
        let cropped = NegativeInversion.withAutoLevels(settings, image: image)

        XCTAssertTrue((0.4...0.75).contains(cropped.whiteDensity.green))
        XCTAssertGreaterThan(whole.whiteDensity.green, 3)
    }

    // MARK: - Finding the frame

    private let expectedFrame = CropRect(left: 140 / 500, top: 20 / 330, right: 360 / 500, bottom: 310 / 330)

    func testFindsAFrameBetweenItsNeighbours() {
        let found = NegativeFrameDetector.detect(Self.strip(140, 360))

        XCTAssertFalse(found.doubtful)
        assertNear(expectedFrame, found.crop)
        XCTAssertEqual(found.filmBase.green, 0.8, accuracy: 0.02)
    }

    func testFindsAFrameInAnUprightStrip() {
        let lying = Self.strip(140, 360)
        let upright = Self.paint(330, 500) { x, y in Self.grey(Double(lying.pixels[(x * 500 + y) * 3]) / 255) }

        let found = NegativeFrameDetector.detect(upright)

        XCTAssertFalse(found.doubtful)
        assertNear(CropRect(left: 20 / 330, top: 140 / 500, right: 310 / 330, bottom: 360 / 500), found.crop)
    }

    func testABrightUnevenPartOfThePictureIsNotTakenForTheGap() {
        // Thin, textured film across a third of the frame, like a dark wood.
        assertNear(expectedFrame, NegativeFrameDetector.detect(Self.strip(140, 360, thin: 200..<280)).crop)
    }

    func testAMisreadFrameTakesTheRollsUsualSizeAndIsMarkedForChecking() {
        let good = NegativeFrameDetector.detect(Self.strip(140, 360))

        // The right-hand gap was missed, so the frame ran on into the next one.
        var bad = good
        bad.crop.right = 0.95
        bad.bounded = false
        bad.doubtful = true
        bad.edges = good.edges.filter { $0 < 0.5 }

        let result = NegativeFrameDetector.reconcile([good, good, bad, good])

        XCTAssertTrue(result[2].doubtful)
        assertNear(good.crop, result[2].crop)
        for i in [0, 1, 3] { XCTAssertEqual(result[i].crop, good.crop) }
    }

    func testTooFewFramesToCompareAreLeftAlone() {
        let frames = [NegativeFrameDetector.detect(Self.strip(140, 360)), NegativeFrameDetector.detect(Self.strip(140, 300))]

        XCTAssertEqual(NegativeFrameDetector.reconcile(frames).map(\.crop), frames.map(\.crop))
    }

    func testAnImageThatIsNotAFilmStripStillGetsAUsableCrop() {
        for light in [0.0, 0.5, 1.0] {
            let found = NegativeFrameDetector.detect(Self.paint(100, 80) { _, _ in Self.grey(light) })
            XCTAssertTrue((0.2...1).contains(found.crop.width))
            XCTAssertTrue(found.doubtful)
        }
    }

    // MARK: - Geometry

    func testTurningPixelsAgreesWithTurningPoints() {
        // 3x2, each pixel holding its own index.
        let source = (0..<6).flatMap { [UInt8](repeating: $0, count: 3) }
        let plain = [[UInt8]](repeating: Array(0...255), count: 3)

        for tiff in 1...8 {
            let orientation = PictureOrientation.fromTiff(tiff)
            let turned = orientation.apply(source, width: 3, height: 2, tables: plain, sourceChannels: [0, 1, 2])
            for y in 0..<2 {
                for x in 0..<3 {
                    let point = (x: (Double(x) + 0.5) / 3, y: (Double(y) + 0.5) / 2)
                    let view = orientation.toView(point.x, point.y)
                    let index = Int(view.y * Double(turned.height)) * turned.width + Int(view.x * Double(turned.width))
                    XCTAssertEqual(Int(turned.pixels[index * 3]), y * 3 + x, "orientation \(tiff)")

                    let back = orientation.toStored(view.x, view.y)
                    XCTAssertEqual(back.x, point.x, accuracy: 1e-9)
                    XCTAssertEqual(back.y, point.y, accuracy: 1e-9)
                }
            }
        }
    }

    func testFlippingMirrorsWhatIsOnScreenHoweverItIsTurned() {
        for tiff in 1...8 {
            let orientation = PictureOrientation.fromTiff(tiff)
            let before = orientation.toView(0.2, 0.3)
            let after = orientation.flipped().toView(0.2, 0.3)
            XCTAssertEqual(after.x, 1 - before.x, accuracy: 1e-9)
            XCTAssertEqual(after.y, before.y, accuracy: 1e-9)
        }
    }

    func testCropEdgesStopAtThePictureAndAtEachOther() {
        let crop = CropRect(left: 0.2, top: 0.2, right: 0.8, bottom: 0.8)

        XCTAssertEqual(crop.dragged(.left, dx: -5, dy: 0).left, 0)
        XCTAssertEqual(crop.dragged(.left, dx: 5, dy: 0).width, CropRect.minimumSize, accuracy: 1e-9)
        XCTAssertEqual(crop.dragged([.bottom, .right], dx: -5, dy: -5).height, CropRect.minimumSize, accuracy: 1e-9)

        let moved = crop.dragged(.move, dx: 5, dy: -5)
        XCTAssertEqual(moved.left, 0.4, accuracy: 1e-9)
        XCTAssertEqual(moved.top, 0, accuracy: 1e-9)
        XCTAssertEqual(moved.right, 1, accuracy: 1e-9)
    }

    func testCropHandlesAreFoundAtEdgesAndCorners() {
        let crop = CropRect(left: 0.2, top: 0.2, right: 0.8, bottom: 0.8)
        func hit(_ x: Double, _ y: Double) -> CropHandle { crop.hitTest(x: x, y: y, toleranceX: 0.02, toleranceY: 0.02) }

        XCTAssertEqual(hit(0.21, 0.19), [.left, .top])
        XCTAssertEqual(hit(0.8, 0.5), .right)
        XCTAssertEqual(hit(0.5, 0.5), .move)
        XCTAssertEqual(hit(0.1, 0.5), [])
    }

    // MARK: - Files

    func testConvertsCropsAndTurnsWithoutTouchingTheOriginal() async throws {
        let folder = try TemporaryRoll()
        let source = try folder.addNegative("roll.dng")
        let original = try Data(contentsOf: source)
        var settings = NegativeSettings()
        settings.crop = CropRect(left: 0.25, top: 0, right: 0.75, bottom: 1)
        settings.orientation = .fromTiff(6)
        settings.whiteDensity = ChannelValues(1, 1, 1)

        let result = try await folder.convert([NegativeJob(url: source, settings: settings)])

        XCTAssertEqual(result.failed, [])
        XCTAssertEqual(result.converted, 1)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let main = try LinearDngReader(url: folder.output("roll.dng")).main
        XCTAssertEqual([main.width, main.height], [80, 100]) // 100x80 kept, then turned
    }

    func testOneBadFileDoesNotStopTheOthers() async throws {
        let folder = try TemporaryRoll()
        let good = try folder.addNegative("good.dng")
        let bad = folder.url.appendingPathComponent("bad.dng")
        try Data("not a DNG at all".utf8).write(to: bad)

        let result = try await folder.convert([bad, good].map { NegativeJob(url: $0, settings: NegativeSettings()) })

        XCTAssertEqual(result.converted, 1)
        XCTAssertEqual(result.failed, ["bad.dng: This is not a DNG file."])
        XCTAssertEqual(try folder.written(), ["good.dng"])
    }

    func testExistingFilesAreSkippedOrLeftAloneAsAsked() async throws {
        let folder = try TemporaryRoll()
        let jobs = [NegativeJob(url: try folder.addNegative("a.dng"), settings: NegativeSettings())]
        let marker = Data("keep me".utf8)
        try FileManager.default.createDirectory(at: folder.outputURL, withIntermediateDirectories: true)
        try marker.write(to: folder.output("a.dng"))

        let skipped = try await folder.convert(jobs, overwrite: .skipExisting)
        XCTAssertEqual([skipped.converted, skipped.skipped], [0, 1])
        XCTAssertEqual(try Data(contentsOf: folder.output("a.dng")), marker)

        do {
            _ = try await folder.convert(jobs, overwrite: .cancel)
            XCTFail("cancelling at the prompt should throw")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: folder.output("a.dng")), marker)

        _ = try await folder.convert(jobs, overwrite: .overwriteAll)
        XCTAssertNotEqual(try Data(contentsOf: folder.output("a.dng")), marker)
    }

    @MainActor
    func testCancellingLeavesNoPartialFiles() async throws {
        let folder = try TemporaryRoll()
        let jobs = try (0..<20).map { NegativeJob(url: try folder.addNegative("\($0).dng"), settings: NegativeSettings()) }

        var running: Task<NegativeConversionResult, Error>?
        running = Task { @MainActor in
            try await NegativeConverter().convert(
                jobs, in: folder.url, overwrite: { _ in .cancel }, progress: { _, _, _ in running?.cancel() })
        }

        do {
            _ = try await running!.value
            XCTFail("a cancelled conversion should throw")
        } catch is CancellationError {}

        let written = try folder.written()
        XCTAssertTrue((1..<20).contains(written.count), "\(written.count) files")
        XCTAssertTrue(written.allSatisfy { $0.hasSuffix(".dng") }, "\(written)")
    }

    // MARK: - Helpers

    static func grey(_ light: Double) -> Light { (light, light, light) }

    static func paint(_ width: Int, _ height: Int, _ light: (Int, Int) -> Light) -> LinearImage {
        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = light(x, y)
                pixels.append(NegativeInversion.toByte(r))
                pixels.append(NegativeInversion.toByte(g))
                pixels.append(NegativeInversion.toByte(b))
            }
        }
        return LinearImage(width: width, height: height, pixels: pixels, linear: straight)
    }

    /// A 500x330 scan of film lying in a black holder: the frame wanted, a clear gap of
    /// 30 pixels at each side, and parts of the frames beyond them.
    static func strip(_ left: Int, _ right: Int, thin: Range<Int> = 0..<0) -> LinearImage {
        paint(500, 330) { x, y in
            if x < 10 || x >= 490 || y < 20 || y >= 310 { return grey(0) }
            if (left - 30..<left).contains(x) || (right..<right + 30).contains(x) { return grey(0.8) }
            if thin.contains(x) { return grey((x * 7 + y * 13) % 40 < 8 ? 0.25 : 0.76) }
            return grey(0.08 + Double((x * 31 + y * 17) % 50) * 0.006)
        }
    }

    private func assertNear(_ expected: CropRect, _ actual: CropRect, line: UInt = #line) {
        for side in [\CropRect.left, \.top, \.right, \.bottom] {
            XCTAssertEqual(actual[keyPath: side], expected[keyPath: side], accuracy: 0.03, line: line)
        }
    }
}

/// A folder of small negatives, removed when the test is done with it.
final class TemporaryRoll {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("photonize-negatives-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var outputURL: URL { url.appendingPathComponent(NegativeConverter.outputFolderName) }

    func output(_ name: String) -> URL { outputURL.appendingPathComponent(name) }

    func written() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: outputURL.path).sorted()
    }

    /// A 200x80 DNG with a plain ramp in it. Made once: a debug build is slow at it.
    private static let ramp: Data = {
        let image = NegativeConversionTests.paint(200, 80) { x, _ in NegativeConversionTests.grey(Double(x) / 200) }
        return LinearDngTests.write(image.pixels, image.width, image.height)
    }()

    func addNegative(_ name: String, _ dng: Data = ramp) throws -> URL {
        let file = url.appendingPathComponent(name)
        try dng.write(to: file)
        return file
    }

    func convert(
        _ jobs: [NegativeJob], overwrite: OverwriteOption = .overwriteAll
    ) async throws -> NegativeConversionResult {
        try await NegativeConverter().convert(jobs, in: url, overwrite: { _ in overwrite }, progress: { _, _, _ in })
    }
}
