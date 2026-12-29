import XCTest
@testable import Photonize

/// The wizard's rules, driven without its window, and which tiles it opens on.
@MainActor
final class NegativeWizardTests: XCTestCase {
    private let roll = try! TemporaryRoll()

    func testFramesOpenWithAnAutomaticCropAndUnreadableFilesAreListed() async throws {
        let bad = roll.url.appendingPathComponent("bad.dng")
        try Data("nope".utf8).write(to: bad)

        let (model, _) = try await open(extra: [bad])

        XCTAssertEqual(model.frames.count, 4)
        XCTAssertEqual(model.unreadable, ["bad.dng: This is not a DNG file."])
        XCTAssertNil(model.busyText)
        XCTAssertNotNil(model.picture)
        XCTAssertEqual(model.settings.crop.left, 140 / 500, accuracy: 0.03)
        XCTAssertEqual(model.title, "0.dng (1 of 4)")
    }

    func testAFlaggedFrameStopsBeingFlaggedOnceSeenOrEdited() async throws {
        // The last scan's frame runs on, so it disagrees with the rest of the roll.
        let (model, _) = try await open(misframed: true)
        XCTAssertEqual(model.frames.map(\.needsCropCheck), [false, false, false, true])
        XCTAssertEqual(model.uncheckedCount, 1)

        model.show(3)
        XCTAssertTrue(model.frames[3].needsCropCheck, "still flagged while it is on screen")
        XCTAssertEqual(model.uncheckedCount, 0)

        model.show(2)
        XCTAssertFalse(model.frames[3].needsCropCheck)
    }

    func testDraggingTheCropRecalculatesLevelsAndResetUndoesIt() async throws {
        let (model, _) = try await open()
        let automatic = model.settings

        // All the way out, taking in the black holder.
        model.setViewCrop(.full)
        XCTAssertEqual(model.settings.crop, .full)
        XCTAssertGreaterThan(model.settings.whiteDensity.green, automatic.whiteDensity.green + 0.5)

        model.resetFrame()
        XCTAssertEqual(model.settings, automatic)
    }

    func testTheCropFollowsThePictureWhenItIsTurned() async throws {
        let (model, _) = try await open()
        let stored = model.settings.crop

        model.turn { $0.rotatedClockwise() }
        XCTAssertEqual(model.settings.crop, stored)
        XCTAssertEqual(model.viewCrop.top, stored.left, accuracy: 1e-9)
        XCTAssertLessThan(model.picture!.width, model.picture!.height)

        // A crop dragged on the turned picture lands in the right place on the scan.
        let dragged = model.viewCrop.dragged(.top, dx: 0, dy: 0.1)
        model.setViewCrop(dragged)
        XCTAssertEqual(model.settings.crop.left, stored.left + 0.1, accuracy: 1e-9)
        XCTAssertEqual(model.settings.crop.right, stored.right, accuracy: 1e-9)
    }

    func testPickingTheFilmBaseMakesClearFilmBlack() async throws {
        let (model, _) = try await open()
        model.isPickingBase = true

        model.pickBase(x: 125 / 500, y: 0.5) // the gap left of the frame

        XCTAssertFalse(model.isPickingBase)
        XCTAssertTrue(model.settings.blackIsFilmBase)
        XCTAssertEqual(model.settings.blackDensity.green, 0)
        // Codes are stored with a square-root curve, and this one is 0.8.
        XCTAssertEqual(model.settings.filmBase.green, 0.64, accuracy: 0.02)
    }

    func testApplyToAllLeavesCropAndFilmBaseUnlessAsked() async throws {
        let (model, _) = try await open(misframed: true)
        let others = model.frames[3].settings
        model.edit {
            $0.exposure = 0.4
            $0.film = .colour
            $0.orientation = .fromTiff(6)
            $0.filmBase = ChannelValues(0.1, 0.2, 0.3)
        }

        model.applyToAll()
        XCTAssertEqual(model.frames[3].settings.exposure, 0.4)
        XCTAssertEqual(model.frames[3].settings.film, .colour)
        XCTAssertEqual(model.frames[3].settings.orientation, .fromTiff(6))
        XCTAssertEqual(model.frames[3].settings.crop, others.crop)
        XCTAssertEqual(model.frames[3].settings.filmBase, others.filmBase)
        XCTAssertTrue(model.frames[3].needsCropCheck)

        model.appliesCrop = true
        model.applyToAll()
        XCTAssertEqual(model.frames[3].settings.crop, model.settings.crop)
        XCTAssertFalse(model.frames[3].needsCropCheck)
    }

    func testTheAnswerIsGivenOnce() async throws {
        let (model, answers) = try await open()
        model.edit { $0.contrast = 0.3 }

        model.convert()
        model.cancel()

        XCTAssertEqual(answers.received.count, 1)
        let jobs = try XCTUnwrap(answers.received[0]).jobs
        XCTAssertEqual(jobs.map(\.url.lastPathComponent), ["0.dng", "1.dng", "2.dng", "3.dng"])
        XCTAssertEqual(jobs[0].settings.contrast, 0.3)
    }

    // MARK: - Which tiles

    func testTargetsFollowTheRightClickRule() {
        func item(_ name: String, folder: Bool = false) -> PhotoItem {
            PhotoItem(filePath: URL(fileURLWithPath: "/roll/\(name)"), fileName: name, displayOrder: 0,
                      isFolder: folder, thumbnail: nil, isRaw: name.hasSuffix(".dng"))
        }
        let photos = [item("sub", folder: true), item("a.dng"), item("b.jpg"), item("c.dng"), item("d.dng")]
        let selection = Set([photos[3], photos[0], photos[2], photos[1]].map(\.id))

        // Inside the selection: every DNG in it, in grid order. Folders are not counted.
        let all = PhotoGridViewModel.negativeTargets(clicked: photos[3], selection: selection, photos: photos)
        XCTAssertEqual(all.targets.map(\.fileName), ["a.dng", "c.dng"])
        XCTAssertEqual(all.skipped, 1)

        // Outside it: only itself.
        let one = PhotoGridViewModel.negativeTargets(clicked: photos[4], selection: selection, photos: photos)
        XCTAssertEqual(one.targets.map(\.fileName), ["d.dng"])
        XCTAssertEqual(one.skipped, 0)
    }

    // MARK: - Helpers

    private static let scan = makeScan(right: 360)
    private static let misframedScan = makeScan(right: 420)

    private static func makeScan(right: Int) -> Data {
        let image = NegativeConversionTests.strip(140, right)
        return LinearDngTests.write(image.pixels, image.width, image.height)
    }

    private final class Answers {
        var received: [NegativeWizardModel.Answer?] = []
    }

    /// A wizard that has finished reading four scans, the last optionally misframed.
    private func open(misframed: Bool = false, extra: [URL] = []) async throws -> (NegativeWizardModel, Answers) {
        let urls = try (0..<4).map { i in
            try roll.addNegative("\(i).dng", i == 3 && misframed ? Self.misframedScan : Self.scan)
        }
        let answers = Answers()
        let model = NegativeWizardModel(urls: urls + extra) { answers.received.append($0) }
        await model.start()
        return (model, answers)
    }
}
