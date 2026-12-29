import Foundation
import CoreGraphics

/// A set of negatives being reviewed before they are converted. Every frame opens with
/// an automatic crop and levels, so the common case is a glance through and Convert.
///
/// Presented as a sheet; the answer goes to the completion (nil == cancelled), once. The
/// state and rules of the Windows `NegativeWizardDialog`, kept apart from the view so
/// they can be tested.
@MainActor
final class NegativeWizardModel: ObservableObject, Identifiable {
    /// One negative being reviewed.
    struct Frame {
        let url: URL
        /// A small copy, for measuring levels and for showing at once.
        let small: LinearImage
        /// What Reset goes back to.
        let automatic: NegativeSettings
        var settings: NegativeSettings
        var needsCropCheck: Bool
    }

    struct Answer {
        let jobs: [NegativeJob]
        /// Files that could not be read, with the reason.
        let unreadable: [String]
    }

    let id = UUID()

    @Published private(set) var frames: [Frame] = []
    @Published private(set) var index = 0
    @Published private(set) var unreadable: [String] = []
    /// The current frame as it should look on screen.
    @Published private(set) var picture: CGImage?
    /// Shown in place of a picture; nil once there is one.
    @Published private(set) var busyText: String? = "Reading negatives…"
    /// A passing remark, shown instead of the usual hint until the next action.
    @Published private(set) var remark: String?
    @Published var isPickingBase = false
    @Published var showsNegative = false { didSet { queueRender() } }
    @Published var appliesCrop = false

    private let urls: [URL]
    private var completion: ((Answer?) -> Void)?
    private var preview: LinearImage?
    private var previewLoad: Task<Void, Never>?
    /// Slider and drag events arrive far faster than frames can be drawn.
    private var renderQueued = false

    init(urls: [URL], completion: @escaping (Answer?) -> Void) {
        self.urls = urls
        self.completion = completion
    }

    var isReady: Bool { !frames.isEmpty }
    var current: Frame? { frames.indices.contains(index) ? frames[index] : nil }
    var settings: NegativeSettings { current?.settings ?? NegativeSettings() }

    /// The crop as drawn over the picture, which may be turned.
    var viewCrop: CropRect { settings.orientation.toView(settings.crop) }

    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index < frames.count - 1 }

    /// Frames flagged for a look at their crop that have not had one, apart from the one
    /// on screen.
    var uncheckedCount: Int {
        frames.indices.filter { $0 != index && frames[$0].needsCropCheck }.count
    }

    var title: String {
        guard let current else { return unreadable.isEmpty ? "Reading negatives…" : "Nothing to convert" }
        return "\(current.url.lastPathComponent) (\(index + 1) of \(frames.count))"
    }

    var note: String {
        if isPickingBase {
            return "Click a clear, unexposed part of the film, such as the gap between frames."
        }
        if let remark { return remark }

        var notes: [String] = []
        if current?.needsCropCheck == true {
            notes.append("⚠︎ Check the crop: the edges of this frame were hard to find.")
        }
        if uncheckedCount > 0 {
            notes.append("\(uncheckedCount) other frame\(uncheckedCount == 1 ? "" : "s") to check.")
        }
        if isReady, !unreadable.isEmpty {
            notes.append("\(unreadable.count) file\(unreadable.count == 1 ? "" : "s") cannot be converted (hover for why).")
        }
        return notes.isEmpty && isReady ? "Drag the frame's edges to adjust the crop." : notes.joined(separator: "  ")
    }

    // MARK: - Loading

    /// Finds the frame in every file, then compares them with one another.
    func start() async {
        guard frames.isEmpty, unreadable.isEmpty else { return }

        var found: [(url: URL, analysis: NegativeAnalysis)] = []
        var failures: [String] = []
        for (i, url) in urls.enumerated() {
            busyText = "Reading negatives… \(i + 1) of \(urls.count)"
            do {
                found.append((url, try await NegativeConverter.analyse(url)))
            } catch {
                if !Task.isCancelled { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
            }
            if Task.isCancelled { return }
        }

        let prepared = await Self.prepare(found)
        if Task.isCancelled { return }

        unreadable = failures
        frames = prepared
        if frames.isEmpty {
            let more = failures.count > 5 ? "\n\n…and \(failures.count - 5) more" : ""
            busyText = failures.prefix(5).joined(separator: "\n\n") + more
        } else {
            busyText = nil
            show(0)
        }
    }

    private nonisolated static func prepare(_ found: [(url: URL, analysis: NegativeAnalysis)]) async -> [Frame] {
        let reconciled = NegativeFrameDetector.reconcile(found.map(\.analysis.frame))
        return zip(found, reconciled).map { item, frame in
            let settings = NegativeConverter.automaticSettings(item.analysis, frame: frame)
            return Frame(url: item.url, small: item.analysis.image, automatic: settings, settings: settings,
                         needsCropCheck: frame.doubtful)
        }
    }

    // MARK: - Navigation

    func show(_ newIndex: Int) {
        guard frames.indices.contains(newIndex) else { return }

        // Moving on from a frame says its crop is fine; the warning was on screen.
        if newIndex != index { frames[index].needsCropCheck = false }

        index = newIndex
        isPickingBase = false
        remark = nil

        // The small copy is already in memory, so show that until the sharper one is read.
        preview = frames[index].small
        render()

        previewLoad?.cancel()
        let url = frames[index].url
        previewLoad = Task { [weak self] in
            do {
                let sharper = try await NegativeConverter.loadPreview(url)
                // Another frame may have been opened while this one was being read.
                guard !Task.isCancelled, let self else { return }
                self.preview = sharper
                self.render()
            } catch {
                guard !Task.isCancelled else { return }
                self?.remark = "Only a rough preview is available: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Editing

    /// Changes the current frame's settings and redraws it.
    func edit(_ change: (inout NegativeSettings) -> Void) {
        guard isReady else { return }
        change(&frames[index].settings)
        remark = nil
        queueRender()
    }

    /// Takes a crop dragged over the picture as shown.
    func setViewCrop(_ crop: CropRect) {
        guard let small = current?.small else { return }
        edit {
            $0.crop = $0.orientation.toStored(crop)
            // Whatever the crop now leaves out should no longer influence the levels.
            $0 = NegativeInversion.withAutoLevels($0, image: small)
        }
        frames[index].needsCropCheck = false
    }

    /// Takes the film base from a point of the picture as shown, in fractions.
    func pickBase(x: Double, y: Double) {
        guard let small = current?.small else { return }
        edit {
            let point = $0.orientation.toStored(x, y)
            $0.filmBase = NegativeInversion.sampleLight(small, x: point.x, y: point.y, radius: 2)
            $0.blackIsFilmBase = true
            $0 = NegativeInversion.withAutoLevels($0, image: small)
        }
        isPickingBase = false
    }

    func turn(_ change: (PictureOrientation) -> PictureOrientation) {
        edit { $0.orientation = change($0.orientation) }
        // At once rather than queued: the crop and the picture have to turn together.
        render()
    }

    func resetFrame() {
        guard let automatic = current?.automatic else { return }
        edit { $0 = automatic }
        render()
    }

    /// Copies film type, tone and turning to every frame, and the crop if asked. Each
    /// keeps its own film base, because the exposure of a scan varies.
    func applyToAll() {
        guard isReady else { return }
        let from = settings
        for i in frames.indices where i != index {
            var to = frames[i].settings
            to.film = from.film
            to.orientation = from.orientation
            to.exposure = from.exposure
            to.contrast = from.contrast
            to.blacks = from.blacks
            to.whites = from.whites
            to.warmth = from.warmth
            to.tint = from.tint
            if appliesCrop {
                to.crop = from.crop
                to = NegativeInversion.withAutoLevels(to, image: frames[i].small)
                frames[i].needsCropCheck = false
            }
            frames[i].settings = to
        }
        remark = "Applied to all \(frames.count) frames."
    }

    // MARK: - Drawing

    private func queueRender() {
        guard !renderQueued else { return }
        renderQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.renderQueued else { return }
            self.render()
        }
    }

    private func render() {
        renderQueued = false
        guard let preview, isReady else { return }

        let settings = settings
        let tables: [[UInt8]]
        if showsNegative {
            // Relative to the brightest film base channel, so an orange mask looks orange.
            let base = settings.filmBase
            let brightest = max(base.red, base.green, base.blue)
            tables = NegativeInversion.toScreenTables(preview.linear.map { table in
                table.map { NegativeInversion.linearToScreen(min(1, Double($0) / brightest)) }
            })
        } else {
            tables = NegativeInversion.toScreenTables(NegativeInversion.buildCurves(settings, linear: preview.linear))
        }

        let turned = settings.orientation.apply(
            preview.pixels, width: preview.width, height: preview.height,
            tables: tables, sourceChannels: settings.sourceChannels)
        picture = JpegCodec.cgImage(rgb: turned.pixels, width: turned.width, height: turned.height)
    }

    // MARK: - Closing

    func convert() {
        guard isReady else { return }
        finish(Answer(jobs: frames.map { NegativeJob(url: $0.url, settings: $0.settings) }, unreadable: unreadable))
    }

    func cancel() { finish(nil) }

    /// Cleared first, so that a second click cannot answer twice.
    private func finish(_ answer: Answer?) {
        previewLoad?.cancel()
        let pending = completion
        completion = nil
        pending?(answer)
    }
}
