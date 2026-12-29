import Foundation

enum FilmType {
    case blackAndWhite, colour
}

/// One number per colour channel.
struct ChannelValues: Equatable {
    var red: Double
    var green: Double
    var blue: Double

    init(_ red: Double, _ green: Double, _ blue: Double) {
        (self.red, self.green, self.blue) = (red, green, blue)
    }

    init(_ value: (Int) -> Double) {
        self.init(value(0), value(1), value(2))
    }

    subscript(channel: Int) -> Double {
        channel == 0 ? red : channel == 1 ? green : blue
    }
}

/// Everything that decides how one negative becomes a positive.
struct NegativeSettings: Equatable {
    var film = FilmType.blackAndWhite

    /// The light that gets through clear film: the reference density is measured from.
    var filmBase = ChannelValues(1, 1, 1)

    /// True once the film base has been picked by hand: clear film then becomes black,
    /// instead of the thinnest part of this particular frame.
    var blackIsFilmBase = false

    /// The densities that become black and white, found by `NegativeInversion.withAutoLevels`.
    var blackDensity = ChannelValues(0, 0, 0)
    var whiteDensity = ChannelValues(2, 2, 2)

    /// The part of the scan to keep, relative to the picture as stored.
    var crop = CropRect.full
    var orientation = PictureOrientation.upright

    // The sliders. All run -1 to 1 with 0 as the automatic result.
    var exposure = 0.0
    var contrast = 0.0
    var blacks = 0.0
    var whites = 0.0
    var warmth = 0.0
    var tint = 0.0

    /// The input channel behind each output channel. Black-and-white film is read from
    /// green alone, the cleanest channel of a camera scan.
    var sourceChannels: [Int] { film == .colour ? [0, 1, 2] : [1, 1, 1] }
}

/// The arithmetic of turning a negative into a positive.
///
/// Film records brightness as density, so a pixel's density above clear film (log10 of
/// base over transmitted light) is what gets stretched between black and white.
/// Measuring from the film base, channel by channel, is also what removes the orange
/// mask of colour negatives.
///
/// Every step works on one channel at a time, so the whole conversion comes down to a
/// 256-entry table per channel. The wizard and the exporter use the same tables, which
/// is what makes the preview trustworthy. The numbers match the Windows client's
/// `NegativeInversion.cs`, so a roll comes out the same on either; keep them in step.
enum NegativeInversion {
    /// Share of the frame allowed to clip at each end, so dust does not set the levels.
    private static let clipFraction = 0.004

    /// A blank or fogged frame has almost no range; stretching that only shows grain.
    private static let minimumRange = 0.25

    /// How far a slider at its end moves the matching point, as a share of the range.
    private static let pointSliderReach = 0.35

    private static let darkestLight = 1e-4

    /// Spread between two channels' densities beyond which the film is taken to be
    /// colour. The black-and-white samples this was tuned on measure 0.015 or less.
    private static let colourSpread = 0.04

    /// Density of a light level, measured from the film base.
    static func density(_ light: Double, base: Double) -> Double {
        log10(max(base, darkestLight) / max(light, darkestLight))
    }

    /// Finds the densities to use as black and white from the picture inside the crop.
    static func withAutoLevels(_ settings: NegativeSettings, image: LinearImage) -> NegativeSettings {
        let histograms = histograms(of: image, in: settings.crop)

        let levels = (0..<3).map { channel -> (black: Double, white: Double) in
            func densityAt(_ fraction: Double) -> Double {
                let code = codeAt(histograms[channel], fraction)
                return density(Double(image.linear[channel][code]), base: settings.filmBase[channel])
            }
            // Bright codes are thin film, so the histogram's top end is the picture's black.
            let black = settings.blackIsFilmBase ? 0 : densityAt(1 - clipFraction)
            return (black, max(densityAt(clipFraction), black + minimumRange))
        }

        var result = settings
        result.blackDensity = ChannelValues { levels[$0].black }
        result.whiteDensity = ChannelValues { levels[$0].white }
        return result
    }

    /// Guesses the film type: only colour film has channels that disagree.
    static func guessFilm(_ image: LinearImage, crop: CropRect, filmBase: ChannelValues) -> FilmType {
        let densities = (0..<3).map { channel in
            image.linear[channel].map { density(Double($0), base: filmBase[channel]) }
        }
        let area = crop.toPixels(width: image.width, height: image.height)

        func spread(_ channel: Int) -> Double {
            var sum = 0.0, squares = 0.0
            var count = 0
            for y in area.y..<area.bottom {
                for x in area.x..<area.right {
                    let index = (y * image.width + x) * 3
                    let greenCode = Int(image.pixels[index + 1])

                    // Clipped highlights and near-black codes lie about their colour.
                    let green = image.linear[1][greenCode]
                    if green < 0.01 || green > 0.95 { continue }

                    let difference = densities[channel][Int(image.pixels[index + channel])] - densities[1][greenCode]
                    sum += difference
                    squares += difference * difference
                    count += 1
                }
            }
            guard count > 0 else { return 0 }
            let mean = sum / Double(count)
            return max(0, squares / Double(count) - mean * mean).squareRoot()
        }

        return max(spread(0), spread(2)) > colourSpread ? .colour : .blackAndWhite
    }

    /// The average light in a small patch, for picking the film base by hand.
    static func sampleLight(_ image: LinearImage, x: Double, y: Double, radius: Int = 4) -> ChannelValues {
        let centreX = Int(x * Double(image.width)).clamped(0, image.width - 1)
        let centreY = Int(y * Double(image.height)).clamped(0, image.height - 1)
        var sums = [0.0, 0.0, 0.0]
        var count = 0
        for py in max(0, centreY - radius)...min(image.height - 1, centreY + radius) {
            for px in max(0, centreX - radius)...min(image.width - 1, centreX + radius) {
                for channel in 0..<3 {
                    let code = image.pixels[(py * image.width + px) * 3 + channel]
                    sums[channel] += Double(image.linear[channel][Int(code)])
                }
                count += 1
            }
        }
        return ChannelValues { max(sums[$0] / Double(count), darkestLight) }
    }

    /// The finished curves: for each output channel, the positive's brightness (0-1, as
    /// a screen would show it) for every code of its source channel.
    static func buildCurves(_ settings: NegativeSettings, linear: [[Float]]) -> [[Double]] {
        (0..<3).map { output in
            let source = settings.sourceChannels[output]
            var black = settings.blackDensity[source]
            var white = settings.whiteDensity[source]
            var range = white - black
            black += settings.blacks * -pointSliderReach * range
            white -= settings.whites * pointSliderReach * range
            range = max(white - black, 0.01)

            var stops = settings.exposure * 1.5
            if settings.film == .colour {
                switch output {
                case 0: stops += settings.warmth * 0.4 + settings.tint * 0.2
                case 1: stops += settings.tint * -0.4
                default: stops += settings.warmth * -0.4 + settings.tint * 0.2
                }
            }

            // Brightness as a power curve: midtones move, black and white stay put.
            let power = pow(2, -stops)
            return linear[source].map { light in
                let density = density(Double(light), base: settings.filmBase[source])
                let value = pow(((density - black) / range).clamped(0, 1), power)

                // Towards an S-curve, or the same distance the other way to flatten.
                let curved = value * value * (3 - 2 * value)
                return (value + settings.contrast * (curved - value)).clamped(0, 1)
            }
        }
    }

    /// Tables giving ordinary 8-bit screen values.
    static func toScreenTables(_ curves: [[Double]]) -> [[UInt8]] {
        curves.map { $0.map(toByte) }
    }

    /// Tables giving the codes `LinearDngWriter` stores.
    static func toDngTables(_ curves: [[Double]]) -> [[UInt8]] {
        curves.map { $0.map { toByte(LinearDngWriter.encodeLinear(screenToLinear($0))) } }
    }

    /// Rounds halves to even, as .NET does, so both clients build identical tables.
    static func toByte(_ value: Double) -> UInt8 {
        UInt8((value * 255).rounded(.toNearestOrEven).clamped(0, 255))
    }

    /// The sRGB transfer function, screen value to linear light.
    static func screenToLinear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /// The inverse of `screenToLinear`.
    static func linearToScreen(_ value: Double) -> Double {
        value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
    }

    private static func histograms(of image: LinearImage, in crop: CropRect) -> [[Int]] {
        var histograms = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        let area = crop.toPixels(width: image.width, height: image.height)
        for y in area.y..<area.bottom {
            for x in area.x..<area.right {
                for channel in 0..<3 {
                    histograms[channel][Int(image.pixels[(y * image.width + x) * 3 + channel])] += 1
                }
            }
        }
        return histograms
    }

    private static func codeAt(_ histogram: [Int], _ fraction: Double) -> Int {
        let target = Double(histogram.reduce(0, +)) * fraction
        var seen = 0
        for code in 0..<256 {
            seen += histogram[code]
            if Double(seen) >= target, seen > 0 { return code }
        }
        return 255
    }
}
