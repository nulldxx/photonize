import Foundation

/// One negative and how it is to be converted.
struct NegativeJob {
    let url: URL
    let settings: NegativeSettings
}

/// What the wizard needs to know about a negative before showing it.
struct NegativeAnalysis {
    /// A small copy, enough to measure levels from.
    let image: LinearImage
    let frame: DetectedFrame
}

struct NegativeConversionResult {
    let converted: Int
    let skipped: Int
    let failed: [String]
    let outputURL: URL
}

/// Turns negative DNGs into positive ones, in a subfolder. The originals are only read.
actor NegativeConverter {
    static let outputFolderName = "dng-positive"

    private static let analysisSize = 500
    private static let previewSize = 1024

    /// A 24-megapixel frame needs about 150 MB while it is being worked on, so memory
    /// rather than processor count sets the limit.
    private let maxConcurrent = (ProcessInfo.processInfo.activeProcessorCount / 2).clamped(1, 3)

    /// Reads a negative just far enough to find the frame in it.
    nonisolated static func analyse(_ url: URL) async throws -> NegativeAnalysis {
        let image = try LinearDngReader(url: url).decodeForDisplay(minimum: analysisSize)
        return NegativeAnalysis(image: image, frame: NegativeFrameDetector.detect(image))
    }

    /// A copy sharp enough to judge the picture by.
    nonisolated static func loadPreview(_ url: URL) async throws -> LinearImage {
        try LinearDngReader(url: url).decodeForDisplay(minimum: previewSize)
    }

    /// The automatic starting point for a frame.
    nonisolated static func automaticSettings(_ analysis: NegativeAnalysis, frame: DetectedFrame) -> NegativeSettings {
        var settings = NegativeSettings()
        settings.crop = frame.crop
        settings.filmBase = frame.filmBase
        settings.film = NegativeInversion.guessFilm(analysis.image, crop: frame.crop, filmBase: frame.filmBase)
        return NegativeInversion.withAutoLevels(settings, image: analysis.image)
    }

    /// Converts every job into `dng-positive` under `directory`. A file that fails is
    /// reported and does not stop the others.
    ///
    /// `overwrite` is called at most once, with the names that already exist. Throws
    /// `CancellationError` when cancelled there or part-way; finished files are kept and
    /// no partial one is left behind.
    func convert(
        _ jobs: [NegativeJob],
        in directory: URL,
        overwrite: @MainActor ([String]) async -> OverwriteOption,
        progress: @MainActor (Int, Int, String) -> Void
    ) async throws -> NegativeConversionResult {
        let folder = directory.appendingPathComponent(Self.outputFolderName)

        var remaining = jobs
        let existing = jobs
            .map { Self.outputURL(for: $0, in: folder) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            switch await overwrite(existing.map(\.lastPathComponent)) {
            case .cancel: throw CancellationError()
            case .skipExisting: remaining.removeAll { existing.contains(Self.outputURL(for: $0, in: folder)) }
            case .overwriteAll: break
            }
        }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let total = remaining.count
        var done = 0
        var failed: [String] = []

        // A few files in flight at a time, each completion making room for the next. The
        // group waits for running files even when cancelled.
        await withTaskGroup(of: String?.self) { group in
            var waiting = remaining.makeIterator()
            func startNext() {
                guard !Task.isCancelled, let job = waiting.next() else { return }
                group.addTask { Self.convertReportingFailure(job, folder: folder) }
            }

            for _ in 0..<maxConcurrent { startNext() }
            while let failure = await group.next() {
                if let failure { failed.append(failure) }
                done += 1
                if !Task.isCancelled { await progress(done, total, "Completed \(done) of \(total)") }
                startNext()
            }
        }
        try Task.checkCancellation()

        return NegativeConversionResult(
            converted: total - failed.count, skipped: jobs.count - total, failed: failed, outputURL: folder)
    }

    private nonisolated static func outputURL(for job: NegativeJob, in folder: URL) -> URL {
        folder.appendingPathComponent(job.url.deletingPathExtension().lastPathComponent + ".dng")
    }

    /// Returns what went wrong, or nil if nothing did.
    private nonisolated static func convertReportingFailure(_ job: NegativeJob, folder: URL) -> String? {
        do {
            try convertFile(job, to: outputURL(for: job, in: folder))
            return nil
        } catch {
            return "\(job.url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private nonisolated static func convertFile(_ job: NegativeJob, to output: URL) throws {
        // Never write over a source, however the two paths are spelled.
        let paths = [job.url, output].map { $0.resolvingSymlinksInPath().path.lowercased() }
        guard paths[0] != paths[1] else { throw DngFormatError("The output would replace the original.") }

        let settings = job.settings
        let reader = try LinearDngReader(url: job.url)
        let region = settings.crop.toPixels(width: reader.main.width, height: reader.main.height)
        let image = try reader.decode(reader.main, region: region)

        let tables = NegativeInversion.toDngTables(NegativeInversion.buildCurves(settings, linear: image.linear))
        let positive = settings.orientation.apply(
            image.pixels, width: image.width, height: image.height,
            tables: tables, sourceChannels: settings.sourceChannels)

        let previewTable = (0..<256).map { code -> UInt8 in
            NegativeInversion.toByte(NegativeInversion.linearToScreen(pow(Double(code) / 255, 2)))
        }
        let data = try LinearDngWriter.encode(
            pixels: positive.pixels, width: positive.width, height: positive.height,
            previewTable: previewTable, source: reader)

        try Task.checkCancellation()

        // Atomic: written under another name first, so a failure cannot leave half a file
        // behind or destroy the one being replaced.
        try data.write(to: output, options: .atomic)
    }
}
