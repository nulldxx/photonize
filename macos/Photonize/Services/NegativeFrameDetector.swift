import Foundation

/// What was found in one scan.
struct DetectedFrame {
    /// The picture, without film border, holder or neighbouring frames.
    var crop: CropRect

    /// The light passing through clear film, per channel.
    var filmBase: ChannelValues

    /// True when clear film was found on both sides of the picture, so its size can be
    /// trusted to judge the rest of the roll by.
    var bounded: Bool

    /// True when the crop is a guess the user should look at.
    var doubtful: Bool

    /// Where the clear strips begin and end, for lining a frame up again.
    var edges: [Double] = []

    /// True when the clear strips lie above and below rather than left and right.
    var stripsAreRows = false

    /// The whole film area, inside the holder.
    var film = CropRect.full
}

/// Finds the picture in a camera scan of a strip of film.
///
/// The telltale is the strip of clear film between frames: bright, and evenly so all
/// the way across. A bright part of a picture is hardly ever that even, so evenness is
/// what separates the two where brightness alone would not.
///
/// Tuned on real scans in the Windows client's `NegativeFrameDetector.cs`; keep the two
/// in step.
enum NegativeFrameDetector {
    // All relative to the light coming through clear film.
    private static let holderLight = 0.05     // a line that never exceeds this is outside the film
    private static let clearLight = 0.72      // dimmest a clear strip may be (lenses darken corners)
    private static let clearEvenness = 0.80   // its dimmest part against its brightest

    // Shares of the film's length.
    private static let minimumStrip = 0.006
    private static let minimumFrame = 0.25

    /// Trimmed from each side, for film that sits slightly crooked in the holder.
    private static let inset = 0.012

    /// How far a frame may differ from the roll's usual size before it is refitted.
    private static let sizeTolerance = 0.05

    static func detect(_ image: LinearImage) -> DetectedFrame {
        let width = image.width, height = image.height
        var green = (0..<width * height).map { image.linear[1][Int(image.pixels[$0 * 3 + 1])] }
        let clear = max(percentile(green, 0.99), 1e-3)
        for i in green.indices { green[i] /= clear }

        let filmBase = measureBase(image, relative: green)
        let film = findFilm(green, width, height)
        if film.width < width / 10 || film.height < height / 10 {
            return DetectedFrame(crop: .full, filmBase: filmBase, bounded: false, doubtful: true)
        }

        // Strips are usually scanned lying flat, with the gaps upright, but not always.
        let columns = findSpan(green, width, film, rows: false)
        let rows = findSpan(green, width, film, rows: true)
        let useRows = rows.bounds > columns.bounds
        let best = useRows ? rows : columns

        var pixels = useRows
            ? PixelRect(x: film.x, y: best.start, width: film.width, height: best.end - best.start)
            : PixelRect(x: best.start, y: film.y, width: best.end - best.start, height: film.height)
        pixels = trimToStrips(green, width, film, best, pixels, rows: useRows)
        let extent = Double(useRows ? height : width)

        var crop = toCrop(pixels, width, height)
        crop.left += inset
        crop.top += inset
        crop.right -= inset
        crop.bottom -= inset
        return DetectedFrame(
            crop: crop,
            filmBase: filmBase,
            bounded: best.bounds == 2,
            doubtful: best.bounds < 2,
            edges: best.strips.flatMap { [Double($0.start) / extent, Double($0.end) / extent] },
            stripsAreRows: useRows,
            film: toCrop(film, width, height)
        )
    }

    /// Checks each frame against the others. One camera produced the whole roll, so a
    /// frame of a different size is almost certainly a misreading: it is given the usual
    /// size, lined up with whatever clear strip was found, and marked for checking.
    static func reconcile(_ frames: [DetectedFrame]) -> [DetectedFrame] {
        var results = frames
        for direction in [false, true] {
            let trusted = frames
                .filter { $0.bounded && $0.stripsAreRows == direction }
                .map { length($0.crop, rows: direction) }
                .sorted()

            // Two frames that disagree cannot say which of them is wrong.
            guard trusted.count >= 3 else { continue }

            let usual = trusted[trusted.count / 2]
            for i in results.indices where results[i].stripsAreRows == direction {
                if abs(length(results[i].crop, rows: direction) - usual) <= usual * sizeTolerance {
                    results[i].doubtful = false
                } else {
                    results[i] = refit(results[i], usual: usual, rows: direction)
                }
            }
        }
        return results
    }

    private static func refit(_ frame: DetectedFrame, usual: Double, rows: Bool) -> DetectedFrame {
        let (filmStart, filmEnd) = rows ? (frame.film.top, frame.film.bottom) : (frame.film.left, frame.film.right)
        let (start, end) = rows ? (frame.crop.top, frame.crop.bottom) : (frame.crop.left, frame.crop.right)
        let middle = (filmStart + filmEnd) / 2

        // Try the frame against either side of every edge found, and in the middle. Best
        // is the one with edges at both ends, then the most central.
        var candidates: [Double] = frame.edges.flatMap { edge -> [Double] in
            [edge + inset, edge - inset - usual]
        }
        candidates += [middle - usual / 2, start, end - usual]
        candidates.removeAll { $0 < filmStart - inset || $0 + usual > filmEnd + inset }

        func penalty(_ from: Double) -> Double {
            func unmatched(_ at: Double) -> Double {
                (frame.edges.map { abs($0 - at) }.min() ?? 1) > 0.02 ? 1 : 0
            }
            return unmatched(from - inset) + unmatched(from + usual + inset) + abs(from + usual / 2 - middle)
        }

        var result = frame
        result.doubtful = true
        guard let closest = candidates.min(by: { penalty($0) < penalty($1) }) else { return result }

        let best = closest.clamped(0, 1 - usual)
        if rows {
            (result.crop.top, result.crop.bottom) = (best, best + usual)
        } else {
            (result.crop.left, result.crop.right) = (best, best + usual)
        }
        return result
    }

    private static func length(_ crop: CropRect, rows: Bool) -> Double { rows ? crop.height : crop.width }

    private static func toCrop(_ pixels: PixelRect, _ width: Int, _ height: Int) -> CropRect {
        CropRect(
            left: Double(pixels.x) / Double(width),
            top: Double(pixels.y) / Double(height),
            right: Double(pixels.right) / Double(width),
            bottom: Double(pixels.bottom) / Double(height)
        )
    }

    /// The average of everything as bright as clear film gets.
    private static func measureBase(_ image: LinearImage, relative: [Float]) -> ChannelValues {
        var sums = [0.0, 0.0, 0.0]
        var count = 0
        for i in relative.indices where relative[i] >= 0.93 {
            for channel in 0..<3 {
                sums[channel] += Double(image.linear[channel][Int(image.pixels[i * 3 + channel])])
            }
            count += 1
        }
        return ChannelValues { count == 0 ? 1 : max(sums[$0] / Double(count), 1e-3) }
    }

    /// The area inside the holder: from the first line where something shines through to
    /// the last. Dark lines in between are dense picture, such as a bright sky.
    private static func findFilm(_ light: [Float], _ width: Int, _ height: Int) -> PixelRect {
        let (left, right) = extent((0..<width).map {
            Double(percentile(line(light, width, $0, 0, height, column: true), 0.8)) > holderLight
        })
        let (top, bottom) = extent((0..<height).map {
            Double(percentile(line(light, width, $0, 0, width, column: false), 0.8)) > holderLight
        })
        return PixelRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private struct Span {
        var start: Int
        var end: Int
        var bounds: Int
        var strips: [(start: Int, end: Int)]
    }

    /// The largest stretch between clear strips, and how many of its ends are one.
    private static func findSpan(_ light: [Float], _ width: Int, _ film: PixelRect, rows: Bool) -> Span {
        let (from, to) = rows ? (film.y, film.bottom) : (film.x, film.right)
        let (crossFrom, crossTo) = rows ? (film.x, film.right) : (film.y, film.bottom)

        // Keep clear of the holder's soft shadow along the film's edges.
        let margin = (crossTo - crossFrom) / 12
        let isClear = (from..<to).map { i -> Bool in
            let sorted = line(light, width, i, crossFrom + margin, crossTo - margin, column: !rows).sorted()
            let low = Double(sorted[sorted.count / 20])
            let high = Double(sorted[sorted.count * 19 / 20])
            return low > clearLight && low > high * clearEvenness
        }

        var strips: [(start: Int, end: Int)] = []
        let minimum = max(2, Int((Double(to - from) * minimumStrip).rounded(.toNearestOrEven)))
        var i = 0
        while i < isClear.count {
            var end = i
            while end < isClear.count, isClear[end] { end += 1 }
            if end - i >= minimum { strips.append((from + i, from + end)) }
            i = max(end, i + 1)
        }

        // The stretches between strips, including those running off either end of the film.
        var best = Span(start: from, end: to, bounds: 0, strips: strips)
        var bestScore = 0
        var start = from
        var startBound = 0
        for strip in strips + [(to, to)] {
            let endBound = strip.start < to ? 1 : 0
            let length = strip.start - start

            // A neighbour cut off by the holder can be long, so ends count for a lot.
            let score = length * (1 + startBound + endBound)
            if Double(length) >= Double(to - from) * minimumFrame, score > bestScore {
                bestScore = score
                (best.start, best.end, best.bounds) = (start, strip.start, startBound + endBound)
            }
            start = strip.end
            startBound = 1
        }
        return best
    }

    /// Trims the frame's other two sides to where the clear strips beside it end. Those
    /// are far easier to see than the edge of a dark picture against a dark holder, and
    /// taking the overlap of both strips allows for film lying slightly crooked.
    private static func trimToStrips(
        _ light: [Float], _ width: Int, _ film: PixelRect, _ span: Span, _ frame: PixelRect, rows: Bool
    ) -> PixelRect {
        let (from, to) = rows ? (film.x, film.right) : (film.y, film.bottom)
        var (start, end) = (from, to)

        for strip in span.strips where strip.end == span.start || strip.start == span.end {
            let middle = (strip.start + strip.end) / 2
            let (first, last) = extent(line(light, width, middle, from, to, column: !rows)
                .map { Double($0) > clearLight / 2 })
            if last - first < (to - from) / 2 { continue }
            start = max(start, from + first)
            end = min(end, from + last)
        }

        var result = frame
        if rows {
            (result.x, result.width) = (start, end - start)
        } else {
            (result.y, result.height) = (start, end - start)
        }
        return result
    }

    private static func line(
        _ light: [Float], _ width: Int, _ index: Int, _ from: Int, _ to: Int, column: Bool
    ) -> [Float] {
        (0..<max(1, to - from)).map { column ? light[(from + $0) * width + index] : light[index * width + from + $0] }
    }

    private static func percentile(_ values: [Float], _ fraction: Double) -> Float {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]
    }

    private static func extent(_ flags: [Bool]) -> (start: Int, end: Int) {
        guard let first = flags.firstIndex(of: true), let last = flags.lastIndex(of: true) else { return (0, 0) }
        return (first, last + 1)
    }
}
