import Foundation

/// Thrown for a DNG we cannot decode, with a message fit to show the user.
struct DngFormatError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Decoded pixels in the file's own 8-bit encoding, plus what each code is worth.
struct LinearImage {
    let width: Int
    let height: Int
    /// Interleaved RGB, three bytes a pixel, no row padding.
    let pixels: [UInt8]
    /// For each channel, the linear light (0-1) of each of the 256 codes.
    let linear: [[Float]]
}

/// One resolution of the picture inside the file: the full image, or a reduced copy.
/// Each carries its own encoding, because Adobe's converter picks a different black
/// level for every one of them.
struct DngLevel {
    let width: Int
    let height: Int
    let tileWidth: Int
    let tileHeight: Int
    let tileOffsets: [Int]
    let tileByteCounts: [Int]
    let linear: [[Float]]
}

/// Decodes the picture data of a "lossy linear" DNG: one already demosaiced and stored
/// as ordinary 8-bit JPEG tiles, which is what Adobe DNG Converter and Lightroom write
/// when asked for lossy compression with DNG 1.4 compatibility.
///
/// The tiles are read directly, rather than having ImageIO render the DNG, because the
/// conversion needs the film's own light levels and not a developed picture. Mosaiced
/// sensor data would need a raw converter, so it is refused with an explanation, as on
/// Windows (`LinearDngReader.cs`; keep the two in step).
final class LinearDngReader {
    private enum Tag {
        static let newSubfileType: UInt16 = 254
        static let imageWidth: UInt16 = 256
        static let imageLength: UInt16 = 257
        static let compression: UInt16 = 259
        static let photometric: UInt16 = 262
        static let samplesPerPixel: UInt16 = 277
        static let tileWidth: UInt16 = 322
        static let tileLength: UInt16 = 323
        static let tileOffsets: UInt16 = 324
        static let tileByteCounts: UInt16 = 325
        static let subIfds: UInt16 = 330
        static let linearizationTable: UInt16 = 50712
        static let blackLevel: UInt16 = 50714
        static let whiteLevel: UInt16 = 50717
        static let opcodeList1: UInt16 = 51008
        static let opcodeList2: UInt16 = 51009
    }

    private static let lossyJpeg = 34892
    private static let linearRaw = 34892
    private static let maxTiles = 65536
    private static let maxDimension = 40000
    private static let maxPixels = 250_000_000
    private static let maxTileBytes = 64 * 1024 * 1024

    private static let unsupportedHint =
        "Only DNGs saved with lossy compression can be converted. Adobe DNG Converter can "
        + "re-save this file that way: choose compatibility with DNG 1.4 and tick lossy compression."
    private static let unknownCorrection = DngFormatError(
        "This DNG needs a correction Photonize does not know how to apply.")
    private static let incompleteTones = DngFormatError(
        "The file is damaged: its tone information is incomplete.")

    let tiff: TiffReader

    /// The first IFD, which holds the camera details.
    let root: TiffIfd

    /// The full-size picture.
    let main: DngLevel

    /// Smaller copies of the same picture, narrowest first. May be empty.
    let reduced: [DngLevel]

    convenience init(url: URL) throws {
        try self.init(TiffReader(url: url))
    }

    convenience init(data: Data) throws {
        try self.init(TiffReader(data: data))
    }

    /// Reads the file's structure without decoding any pixels. Throws `DngFormatError`
    /// when the file is damaged or not a lossy linear DNG.
    private init(_ reader: TiffReader?) throws {
        guard let tiff = reader else { throw DngFormatError("This is not a DNG file.") }
        guard let root = tiff.readIfd(at: tiff.firstIfd) else {
            throw DngFormatError("The file is damaged or incomplete.")
        }

        var mainIfd: TiffIfd?
        var reduced: [DngLevel] = []
        for ifd in [root] + tiff.values(root, Tag.subIfds).compactMap(tiff.readIfd(at:)) {
            // Absent means 0, the full-resolution image.
            let subfileType = tiff.scalar(ifd, Tag.newSubfileType) ?? 0
            if subfileType == 0, ifd.has(Tag.imageWidth) {
                mainIfd = mainIfd ?? ifd
            } else if subfileType == 1, Self.isLossyLinear(tiff, ifd),
                      // A damaged reduced copy is only a lost shortcut; the full image still serves.
                      let level = try? Self.readLevel(tiff, ifd) {
                reduced.append(level)
            }
        }

        guard let mainIfd else { throw DngFormatError("The file is damaged or holds no full-size image.") }
        guard Self.isLossyLinear(tiff, mainIfd) else { throw DngFormatError(Self.unsupportedHint) }

        self.tiff = tiff
        self.root = root
        self.main = try Self.readLevel(tiff, mainIfd)
        self.reduced = reduced.sorted { $0.width < $1.width }
    }

    /// The smallest copy whose longer side is at least `minimum` pixels, or the full
    /// image when none is stored.
    func level(atLeast minimum: Int) -> DngLevel {
        reduced.first { max($0.width, $0.height) >= minimum } ?? main
    }

    /// A copy no larger than needed for screen use: the best stored level, shrunk by a
    /// whole factor if the file only had the full-size one to offer.
    func decodeForDisplay(minimum: Int) throws -> LinearImage {
        let level = level(atLeast: minimum)
        let image = try decode(level, region: PixelRect(x: 0, y: 0, width: level.width, height: level.height))
        let factor = max(level.width, level.height) / minimum
        return factor > 1 ? Self.shrink(image, by: factor) : image
    }

    /// Decodes part of a level, reading only the tiles that part touches. Stops with a
    /// `CancellationError` when the surrounding task is cancelled.
    func decode(_ level: DngLevel, region: PixelRect) throws -> LinearImage {
        precondition(region.width > 0 && region.height > 0 && region.x >= 0 && region.y >= 0
            && region.right <= level.width && region.bottom <= level.height)

        var pixels = [UInt8](repeating: 0, count: region.width * region.height * 3)
        let tilesAcross = (level.width + level.tileWidth - 1) / level.tileWidth

        for tileY in (region.y / level.tileHeight)...((region.bottom - 1) / level.tileHeight) {
            for tileX in (region.x / level.tileWidth)...((region.right - 1) / level.tileWidth) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let tile = try decodeTile(level, tileY * tilesAcross + tileX)
                    try Self.copy(tile, left: tileX * level.tileWidth, top: tileY * level.tileHeight,
                                  level: level, region: region, into: &pixels)
                }
            }
        }
        return LinearImage(width: region.width, height: region.height, pixels: pixels, linear: level.linear)
    }

    private func decodeTile(_ level: DngLevel, _ index: Int) throws -> JpegImage {
        let size = level.tileByteCounts[index]
        guard size <= Self.maxTileBytes, let data = tiff.read(at: level.tileOffsets[index], count: size) else {
            throw DngFormatError("The file is damaged or incomplete.")
        }

        // Check the size the JPEG claims before letting it allocate anything.
        guard let frame = JpegSegments.frame(of: data) else {
            throw DngFormatError("The file is damaged: part of the image cannot be decoded.")
        }
        guard frame.width <= level.tileWidth, frame.height <= level.tileHeight else {
            throw DngFormatError("The file is damaged: a tile is the wrong size.")
        }
        guard let image = JpegCodec.decode(data) else {
            throw DngFormatError("The file is damaged: part of the image cannot be decoded.")
        }
        return image
    }

    private static func copy(
        _ tile: JpegImage, left tileLeft: Int, top tileTop: Int,
        level: DngLevel, region: PixelRect, into target: inout [UInt8]
    ) throws {
        let left = max(tileLeft, region.x)
        let right = min(tileLeft + level.tileWidth, region.right)
        let top = max(tileTop, region.y)
        let bottom = min(tileTop + level.tileHeight, region.bottom)

        guard right - tileLeft <= tile.width, bottom - tileTop <= tile.height else {
            throw DngFormatError("The file is damaged: a tile is the wrong size.")
        }

        let count = (right - left) * 3
        target.withUnsafeMutableBytes { target in
            tile.pixels.withUnsafeBytes { source in
                for y in top..<bottom {
                    let from = ((y - tileTop) * tile.width + left - tileLeft) * 3
                    let to = ((y - region.y) * region.width + left - region.x) * 3
                    UnsafeMutableRawBufferPointer(rebasing: target[to..<to + count])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: source[from..<from + count]))
                }
            }
        }
    }

    /// Averages whole blocks. The codes are gamma-like, so averaging them directly is
    /// close enough for a picture that is only looked at.
    private static func shrink(_ image: LinearImage, by factor: Int) -> LinearImage {
        let width = max(1, image.width / factor)
        let height = max(1, image.height / factor)
        let blockWidth = min(factor, image.width)
        let blockHeight = min(factor, image.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 3)

        image.pixels.withUnsafeBufferPointer { source in
            for y in 0..<height {
                for x in 0..<width {
                    for c in 0..<3 {
                        var sum = 0
                        for by in 0..<blockHeight {
                            var index = ((y * factor + by) * image.width + x * factor) * 3 + c
                            for _ in 0..<blockWidth {
                                sum += Int(source[index])
                                index += 3
                            }
                        }
                        pixels[(y * width + x) * 3 + c] = UInt8(sum / (blockWidth * blockHeight))
                    }
                }
            }
        }
        return LinearImage(width: width, height: height, pixels: pixels, linear: image.linear)
    }

    // MARK: - Structure

    private static func isLossyLinear(_ tiff: TiffReader, _ ifd: TiffIfd) -> Bool {
        tiff.scalar(ifd, Tag.compression) == lossyJpeg && tiff.scalar(ifd, Tag.photometric) == linearRaw
    }

    private static func readLevel(_ tiff: TiffReader, _ ifd: TiffIfd) throws -> DngLevel {
        let sizes = 1...maxDimension
        guard let width = tiff.scalar(ifd, Tag.imageWidth), sizes.contains(width),
              let height = tiff.scalar(ifd, Tag.imageLength), sizes.contains(height),
              let tileWidth = tiff.scalar(ifd, Tag.tileWidth), sizes.contains(tileWidth),
              let tileHeight = tiff.scalar(ifd, Tag.tileLength), sizes.contains(tileHeight),
              width * height <= maxPixels
        else { throw DngFormatError("The file is damaged: its image size makes no sense.") }

        let offsets = tiff.values(ifd, Tag.tileOffsets, maxValues: maxTiles)
        let counts = tiff.values(ifd, Tag.tileByteCounts, maxValues: maxTiles)
        let expected = ((width + tileWidth - 1) / tileWidth) * ((height + tileHeight - 1) / tileHeight)
        guard offsets.count == expected, counts.count == expected else {
            throw DngFormatError("The file is damaged: some of its image is missing.")
        }

        let samples = tiff.scalar(ifd, Tag.samplesPerPixel) ?? 1
        guard samples == 1 || samples == 3 else { throw DngFormatError(unsupportedHint) }

        return DngLevel(
            width: width, height: height, tileWidth: tileWidth, tileHeight: tileHeight,
            tileOffsets: offsets, tileByteCounts: counts,
            linear: try linearTables(tiff, ifd, samples: samples, width: width, height: height)
        )
    }

    /// Works out the linear light behind each 8-bit code, following the order the DNG
    /// specification lays down: linearisation table, then black and white level, then
    /// the second opcode list.
    private static func linearTables(
        _ tiff: TiffReader, _ ifd: TiffIfd, samples: Int, width: Int, height: Int
    ) throws -> [[Float]] {
        let table = tiff.values(ifd, Tag.linearizationTable, maxValues: 65536)
        let blacks = tiff.numbers(ifd, Tag.blackLevel)
        let whites = tiff.numbers(ifd, Tag.whiteLevel)

        var linear = try (0..<3).map { channel -> [Double] in
            let sample = samples == 1 ? 0 : channel

            // Black levels run (row, column, sample), so the samples are interleaved. A
            // repeating pattern means nothing once demosaiced; take its average.
            let own = blacks.enumerated().filter { $0.offset % samples == sample }.map(\.element)
            let black = own.isEmpty ? 0 : own.reduce(0, +) / Double(own.count)
            let white = whites.count > sample ? whites[sample] : whites.first ?? 255
            guard white > black else {
                throw DngFormatError("The file is damaged: its black and white levels make no sense.")
            }

            return (0..<256).map { code in
                let value = table.isEmpty ? code : table[min(code, table.count - 1)]
                return ((Double(value) - black) / (white - black)).clamped(0, 1)
            }
        }

        // Nothing we know how to apply belongs in the first list, so this only checks it.
        for (tag, allowPolynomial) in [(Tag.opcodeList1, false), (Tag.opcodeList2, true)] {
            if let list = tiff.bytes(ifd, tag, maxValues: 1 << 20) {
                try applyOpcodes(list, to: &linear, samples: samples, width: width, height: height,
                                 allowPolynomial: allowPolynomial)
            }
        }
        return linear.map { $0.map(Float.init) }
    }

    /// Runs an opcode list over the tables. Opcodes are big-endian whatever the file is.
    /// An unfamiliar one is skipped only if the file marks it optional: ignoring a
    /// mandatory one would silently produce the wrong tones.
    private static func applyOpcodes(
        _ list: [UInt8], to linear: inout [[Double]], samples: Int, width: Int, height: Int, allowPolynomial: Bool
    ) throws {
        let mapPolynomial = 8, optionalFlag = 1

        var at = 4
        for _ in 0..<(try uint32(list, 0)) {
            let id = try uint32(list, at)
            let flags = try uint32(list, at + 8)
            let size = try uint32(list, at + 12)
            let start = at + 16
            guard size <= list.count - start else { throw incompleteTones }

            if id == mapPolynomial, allowPolynomial {
                try applyPolynomial(Array(list[start..<start + size]), to: &linear,
                                    samples: samples, width: width, height: height)
            } else if flags & optionalFlag == 0 {
                throw unknownCorrection
            }
            at = start + size
        }
    }

    private static func applyPolynomial(
        _ body: [UInt8], to linear: inout [[Double]], samples: Int, width: Int, height: Int
    ) throws {
        let header = try (0..<9).map { try uint32(body, $0 * 4) }
        let (top, left, bottom, right) = (header[0], header[1], header[2], header[3])
        let (plane, planes, rowPitch, columnPitch, degree) = (header[4], header[5], header[6], header[7], header[8])

        // A table per channel can only describe a curve that covers the whole picture.
        guard top == 0, left == 0, bottom >= height, right >= width, rowPitch == 1, columnPitch == 1 else {
            throw unknownCorrection
        }
        guard degree <= 8 else { throw incompleteTones }

        let coefficients = try (0...degree).map { i -> Double in
            let high = UInt64(try uint32(body, 36 + i * 8)), low = UInt64(try uint32(body, 40 + i * 8))
            return Double(bitPattern: high << 32 | low)
        }

        for channel in 0..<3 {
            let sample = samples == 1 ? 0 : channel
            guard sample >= plane, sample < plane + planes else { continue }
            linear[channel] = linear[channel].map { x in
                let y = coefficients.reversed().reduce(0) { $0 * x + $1 }
                return y.isFinite ? y.clamped(0, 1) : 0
            }
        }
    }

    private static func uint32(_ bytes: [UInt8], _ at: Int) throws -> Int {
        guard at >= 0, at + 4 <= bytes.count else { throw incompleteTones }
        return bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
    }
}
