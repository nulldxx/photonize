import Foundation

/// Writes a finished picture as a lossy-compressed linear DNG, the same kind
/// `LinearDngReader` reads: 8-bit JPEG tiles that raw editors treat as linear light.
///
/// Two things make editors show the picture as intended rather than as camera data in
/// need of developing: a colour matrix describing plain sRGB primaries, and an embedded
/// profile with a straight tone curve, which replaces the contrast curve Lightroom and
/// Camera Raw would otherwise add on top.
///
/// Mirrors the Windows client's `LinearDngWriter.cs`; keep the two in step.
enum LinearDngWriter {
    static let tileSize = 512
    static let tileQuality = 0.9
    private static let previewSize = 2048
    private static let previewQuality = 0.85

    private static let byte: UInt16 = 1, short: UInt16 = 3, long: UInt16 = 4
    private static let rational: UInt16 = 5, undefined: UInt16 = 7, signedRational: UInt16 = 10

    private static let tagExifIfd: UInt16 = 34665
    private static let tagGpsIfd: UInt16 = 34853

    /// Descriptions of the photograph that stay true of the positive: ImageDescription,
    /// Make, Model, DateTime, Artist and Copyright.
    private static let rootTagsToKeep: [UInt16] = [270, 271, 272, 306, 315, 33432]

    /// MakerNote and the interoperability IFD hold offsets into the original file; the
    /// dimensions are rewritten.
    private static let exifTagsToDrop: [UInt16] = [37500, 40965, 40962, 40963]

    /// The code (0-1) to store for a linear value. A square root spends the 8 bits evenly
    /// on what the eye sees, and its inverse is exactly the kind of polynomial a DNG can
    /// carry.
    static func encodeLinear(_ linear: Double) -> Double {
        linear.clamped(0, 1).squareRoot()
    }

    /// Builds the DNG.
    /// - Parameters:
    ///   - pixels: Interleaved RGB, encoded with `encodeLinear`, upright.
    ///   - previewTable: Turns those codes into ordinary screen values, for the embedded
    ///     preview that Finder and Photonize display.
    ///   - source: Where to copy the camera details from, if anywhere.
    static func encode(
        pixels: [UInt8], width: Int, height: Int, previewTable: [UInt8], source: LinearDngReader? = nil
    ) throws -> Data {
        precondition(pixels.count == width * height * 3 && previewTable.count == 256)

        let small = preview(of: pixels, width: width, height: height, table: previewTable)
        let preview = try jpeg(small, quality: previewQuality)
        let tiles = try encodeTiles(pixels, width: width, height: height)

        var exif = source.flatMap { copyIfd($0, pointer: tagExifIfd, except: exifTagsToDrop) }
        exif?.numbers(40962, long, [width])
        exif?.numbers(40963, long, [height])
        let gps = source.flatMap { copyIfd($0, pointer: tagGpsIfd, except: []) }

        var root = buildRoot(source, previewBytes: preview.count, previewWidth: small.width, previewHeight: small.height)
        var image = buildImage(width: width, height: height, tiles: tiles)

        // The offsets are filled in below; their size does not depend on their value, so
        // everything can be laid out first.
        root.numbers(273, long, [0])
        root.numbers(330, long, [0])
        if exif != nil { root.numbers(tagExifIfd, long, [0]) }
        if gps != nil { root.numbers(tagGpsIfd, long, [0]) }

        let rootAt = 8
        let imageAt = rootAt + root.size
        let exifAt = imageAt + image.size
        let gpsAt = exifAt + (exif?.size ?? 0)
        let previewAt = gpsAt + (gps?.size ?? 0)
        let tilesAt = previewAt + even(preview.count)

        root.numbers(273, long, [previewAt])
        root.numbers(330, long, [imageAt])
        if exif != nil { root.numbers(tagExifIfd, long, [exifAt]) }
        if gps != nil { root.numbers(tagGpsIfd, long, [gpsAt]) }

        var offsets: [Int] = []
        var next = tilesAt
        for tile in tiles {
            offsets.append(next)
            next += even(tile.count)
        }
        guard next <= Int(UInt32.max) else { throw DngFormatError("The picture is too large for a DNG.") }
        image.numbers(324, long, offsets)

        var output = Data(capacity: next)
        output.append(contentsOf: [0x49, 0x49, 42, 0, UInt8(rootAt), 0, 0, 0])
        output.append(contentsOf: root.laidOut(at: rootAt))
        output.append(contentsOf: image.laidOut(at: imageAt))
        if let exif { output.append(contentsOf: exif.laidOut(at: exifAt)) }
        if let gps { output.append(contentsOf: gps.laidOut(at: gpsAt)) }
        for block in [preview] + tiles {
            output.append(contentsOf: block)
            if block.count % 2 == 1 { output.append(0) }
        }
        return output
    }

    // MARK: - Tags

    private static func buildRoot(
        _ source: LinearDngReader?, previewBytes: Int, previewWidth: Int, previewHeight: Int
    ) -> IfdBuilder {
        var root = IfdBuilder()
        if let source {
            for tag in rootTagsToKeep { copy(source, source.root, tag, to: &root) }
        }

        // The embedded preview is an ordinary JPEG in the first IFD.
        root.numbers(254, long, [1])
        root.numbers(256, long, [previewWidth])
        root.numbers(257, long, [previewHeight])
        root.numbers(258, short, [8, 8, 8])
        root.numbers(259, short, [7])
        root.numbers(262, short, [6])
        root.numbers(274, short, [1])
        root.numbers(277, short, [3])
        root.numbers(278, long, [previewHeight])
        root.numbers(279, long, [previewBytes])
        root.numbers(284, short, [1])
        root.text(305, "Photonize")
        root.numbers(530, short, [1, 1])

        root.numbers(50706, byte, [1, 4, 0, 0])          // DNGVersion
        root.numbers(50707, byte, [1, 4, 0, 0])          // DNGBackwardVersion

        // Not the camera's own name, or editors would apply that camera's colour profile.
        root.text(50708, "Photonize Positive")           // UniqueCameraModel

        root.rationals(50721, signedRational, [          // ColorMatrix1: XYZ to linear sRGB
            3.2404542, -1.5371385, -0.4985314,
            -0.9692660, 1.8760108, 0.0415560,
            0.0556434, -0.2040259, 1.0572252,
        ])
        root.rationals(50964, signedRational, [          // ForwardMatrix1: linear sRGB to XYZ under D50
            0.4360747, 0.3850649, 0.1430804,
            0.2225045, 0.7168786, 0.0606169,
            0.0139322, 0.0971045, 0.7141733,
        ])
        root.numbers(50778, short, [21])                 // CalibrationIlluminant1: D65
        root.rationals(50728, rational, [1, 1, 1])       // AsShotNeutral
        root.rationals(50730, signedRational, [0])       // BaselineExposure
        root.text(50936, "Photonize Linear")             // ProfileName
        root.floats(50940, [0, 0, 1, 1])                 // ProfileToneCurve: a straight line
        root.numbers(50941, long, [0])                   // ProfileEmbedPolicy: allow copying
        root.numbers(51110, long, [1])                   // DefaultBlackRender: none
        return root
    }

    private static func buildImage(width: Int, height: Int, tiles: [[UInt8]]) -> IfdBuilder {
        var image = IfdBuilder()
        image.numbers(254, long, [0])
        image.numbers(256, long, [width])
        image.numbers(257, long, [height])
        image.numbers(258, short, [8, 8, 8])
        image.numbers(259, short, [34892])               // lossy JPEG
        image.numbers(262, short, [34892])               // linear raw
        image.numbers(277, short, [3])
        image.numbers(284, short, [1])
        image.numbers(322, long, [tileSize])
        image.numbers(323, long, [tileSize])
        image.numbers(324, long, tiles.map { _ in 0 })
        image.numbers(325, long, tiles.map(\.count))
        image.numbers(50713, short, [1, 1])              // BlackLevelRepeatDim
        image.rationals(50714, rational, [0, 0, 0])      // BlackLevel
        image.numbers(50717, short, [255, 255, 255])     // WhiteLevel
        image.rationals(50718, rational, [1, 1])         // DefaultScale
        image.rationals(50719, rational, [0, 0])         // DefaultCropOrigin
        image.rationals(50720, rational, [Double(width), Double(height)]) // DefaultCropSize
        image.raw(51009, undefined, squareOpcodes(width: width, height: height))
        return image
    }

    /// An opcode list squaring every value: the inverse of `encodeLinear`. One opcode per
    /// channel, as Adobe's own converter writes them.
    private static func squareOpcodes(width: Int, height: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        func put(_ values: Int...) {
            for value in values { bytes += (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        }

        put(3)
        for plane in 0..<3 {
            put(8)                                       // MapPolynomial
            put(0x01030000)                              // introduced in DNG 1.3
            put(0)                                       // mandatory
            put(36 + 3 * 8)                              // size of what follows
            put(0, 0, height, width)                     // top, left, bottom, right
            put(plane, 1, 1, 1)                          // plane, planes, row pitch, column pitch
            put(2)                                       // degree
            for coefficient in [0.0, 0.0, 1.0] {
                let bits = coefficient.bitPattern
                put(Int(bits >> 32), Int(bits & 0xFFFF_FFFF))
            }
        }
        return bytes
    }

    private static func copyIfd(_ source: LinearDngReader, pointer: UInt16, except: [UInt16]) -> IfdBuilder? {
        guard let offset = source.tiff.scalar(source.root, pointer),
              let ifd = source.tiff.readIfd(at: offset) else { return nil }
        var result = IfdBuilder()
        for tag in ifd.entries.keys where !except.contains(tag) { copy(source, ifd, tag, to: &result) }
        return result.isEmpty ? nil : result
    }

    private static func copy(_ source: LinearDngReader, _ ifd: TiffIfd, _ tag: UInt16, to target: inout IfdBuilder) {
        guard let entry = ifd.entries[tag],
              var bytes = source.tiff.bytes(ifd, tag, maxValues: 65536) else { return }
        if !source.tiff.littleEndian {
            // Rationals are two 4-byte halves, each swapped on its own.
            let unit = entry.type == rational || entry.type == signedRational ? 4 : TiffReader.typeSize(entry.type)
            for start in stride(from: 0, to: bytes.count, by: unit) {
                bytes[start..<start + unit].reverse()
            }
        }
        target.raw(tag, entry.type, bytes)
    }

    // MARK: - Pixels

    /// A smaller copy in screen values, each pixel the average of the area it covers.
    private static func preview(of pixels: [UInt8], width: Int, height: Int, table: [UInt8]) -> JpegImage {
        let scale = min(1, Double(previewSize) / Double(max(width, height)))
        let outWidth = max(1, Int((Double(width) * scale).rounded(.toNearestOrEven)))
        let outHeight = max(1, Int((Double(height) * scale).rounded(.toNearestOrEven)))
        let columns = coverage(from: width, to: outWidth)
        let rows = coverage(from: height, to: outHeight)

        var sums = [Float](repeating: 0, count: outWidth * outHeight * 3)
        var line = [Float](repeating: 0, count: outWidth * 3)
        pixels.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                for i in line.indices { line[i] = 0 }
                var from = y * width * 3
                for x in 0..<width {
                    let share = columns[x]
                    for c in 0..<3 {
                        let value = Float(pixels[from + c])
                        line[share.first * 3 + c] += value * share.weight
                        if share.nextWeight > 0 { line[(share.first + 1) * 3 + c] += value * share.nextWeight }
                    }
                    from += 3
                }

                let share = rows[y]
                let to = share.first * outWidth * 3
                for i in line.indices { sums[to + i] += line[i] * share.weight }
                if share.nextWeight > 0 {
                    for i in line.indices { sums[to + outWidth * 3 + i] += line[i] * share.nextWeight }
                }
            }
        }
        return JpegImage(width: outWidth, height: outHeight, pixels: sums.map {
            table[Int($0.rounded()).clamped(0, 255)]
        })
    }

    /// How each input line is shared between the one or two output lines it falls in. The
    /// weights arriving at every output line add up to 1.
    private static func coverage(from: Int, to: Int) -> [(first: Int, weight: Float, nextWeight: Float)] {
        let scale = Double(to) / Double(from)
        return (0..<from).map { i in
            let start = Double(i) * scale, end = Double(i + 1) * scale
            let first = min(Int(start), to - 1)
            let boundary = Double(first + 1)
            guard end > boundary, first + 1 < to else { return (first, Float(end - start), 0) }
            return (first, Float(boundary - start), Float(end - boundary))
        }
    }

    private static func encodeTiles(_ pixels: [UInt8], width: Int, height: Int) throws -> [[UInt8]] {
        var tiles: [[UInt8]] = []
        for top in stride(from: 0, to: height, by: tileSize) {
            for left in stride(from: 0, to: width, by: tileSize) {
                try Task.checkCancellation()

                let columns = min(tileSize, width - left)
                var tile: [UInt8] = []
                tile.reserveCapacity(tileSize * tileSize * 3)
                for y in 0..<tileSize {
                    // Past the edge of the picture, repeat its last row and column: a hard
                    // edge there would leave compression noise in the visible part.
                    let from = (min(top + y, height - 1) * width + left) * 3
                    let end = from + columns * 3
                    tile += pixels[from..<end]
                    for _ in columns..<tileSize { tile += pixels[(end - 3)..<end] }
                }
                try autoreleasepool {
                    tiles.append(try jpeg(
                        JpegImage(width: tileSize, height: tileSize, pixels: tile), quality: tileQuality))
                }
            }
        }
        return tiles
    }

    private static func jpeg(_ image: JpegImage, quality: Double) throws -> [UInt8] {
        guard let data = JpegCodec.encode(image, quality: quality) else {
            throw DngFormatError("The picture could not be compressed.")
        }
        return data
    }

    private static func even(_ length: Int) -> Int { length + length % 2 }

    /// Collects tags and lays them out as a little-endian IFD.
    private struct IfdBuilder {
        private var entries: [UInt16: (type: UInt16, data: [UInt8])] = [:]

        var isEmpty: Bool { entries.isEmpty }

        var size: Int {
            6 + entries.count * 12 + entries.values.filter { $0.data.count > 4 }.reduce(0) { $0 + even($1.data.count) }
        }

        mutating func raw(_ tag: UInt16, _ type: UInt16, _ data: [UInt8]) { entries[tag] = (type, data) }

        mutating func text(_ tag: UInt16, _ text: String) { raw(tag, 2, Array(text.utf8) + [0]) }

        mutating func numbers(_ tag: UInt16, _ type: UInt16, _ values: [Int]) {
            raw(tag, type, values.flatMap { Self.little($0, TiffReader.typeSize(type)) })
        }

        mutating func floats(_ tag: UInt16, _ values: [Float]) {
            raw(tag, 11, values.flatMap { Self.little(Int($0.bitPattern), 4) })
        }

        mutating func rationals(_ tag: UInt16, _ type: UInt16, _ values: [Double]) {
            let denominator = 10000
            raw(tag, type, values.flatMap {
                Self.little(Int(($0 * Double(denominator)).rounded(.toNearestOrEven)), 4) + Self.little(denominator, 4)
            })
        }

        func laidOut(at position: Int) -> [UInt8] {
            var table = Self.little(entries.count, 2)
            var overflow: [UInt8] = []
            let overflowAt = position + 6 + entries.count * 12

            // TIFF requires entries in ascending tag order.
            for (tag, entry) in entries.sorted(by: { $0.key < $1.key }) {
                table += Self.little(Int(tag), 2) + Self.little(Int(entry.type), 2)
                table += Self.little(entry.data.count / TiffReader.typeSize(entry.type), 4)
                if entry.data.count <= 4 {
                    table += entry.data + [UInt8](repeating: 0, count: 4 - entry.data.count)
                } else {
                    table += Self.little(overflowAt + overflow.count, 4)
                    overflow += entry.data
                    if entry.data.count % 2 == 1 { overflow.append(0) }
                }
            }
            return table + [0, 0, 0, 0] + overflow
        }

        private static func little(_ value: Int, _ size: Int) -> [UInt8] {
            (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
    }
}
