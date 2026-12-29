import Foundation

/// A baseline JPEG encoder that keeps full colour detail.
///
/// ImageIO's own halves the colour resolution (4:2:0) at every quality short of 1.0,
/// where files grow about fourfold, and offers no setting for it. That would soften the
/// colours of a converted negative for good. This writes what the Windows client does:
/// 4:4:4, with the standard tables on libjpeg's 1-100 quality scale.
enum JpegEncoder {
    /// - Parameter quality: 1-100, meaning what it does to libjpeg.
    static func encode(_ image: JpegImage, quality: Int) -> [UInt8] {
        let width = image.width, height = image.height
        precondition((1...65535).contains(width) && (1...65535).contains(height)
            && image.pixels.count == width * height * 3)

        let quantisers = [luminance, chrominance].map { scaled($0, quality: quality) }
        // The transform leaves each coefficient multiplied by a known factor, so that is
        // taken out in the same step as dividing by the quantiser.
        let factors: [[Float]] = quantisers.map { table in
            (0..<64).map { i -> Float in
                let scale: Float = aan[i / 8] * aan[i % 8] * 8
                return 1 / (Float(table[i]) * scale)
            }
        }
        let dc = [HuffmanTable(dcLuminance), HuffmanTable(dcChrominance)]
        let ac = [HuffmanTable(acLuminance), HuffmanTable(acChrominance)]

        var output = BitWriter(capacity: width * height / 2)
        writeHeaders(to: &output, width: width, height: height, quantisers: quantisers)

        var blocks = [[Float]](repeating: [Float](repeating: 0, count: 64), count: 3)
        var codes = [Int32](repeating: 0, count: 64)
        var previous: [Int32] = [0, 0, 0]
        image.pixels.withUnsafeBufferPointer { (pixels: UnsafeBufferPointer<UInt8>) -> Void in
            for top in stride(from: 0, to: height, by: 8) {
                for left in stride(from: 0, to: width, by: 8) {
                    // Past the edge, the last row and column repeat.
                    for y in 0..<8 {
                        let row = min(top + y, height - 1) * width
                        for x in 0..<8 {
                            let i = (row + min(left + x, width - 1)) * 3
                            let red = Float(pixels[i]), green = Float(pixels[i + 1]), blue = Float(pixels[i + 2])
                            let luma: Float = 0.299 * red + 0.587 * green + 0.114 * blue
                            blocks[0][y * 8 + x] = luma - 128
                            blocks[1][y * 8 + x] = (blue - luma) * 0.564334086
                            blocks[2][y * 8 + x] = (red - luma) * 0.713266762
                        }
                    }

                    for component in 0..<3 {
                        let kind = component == 0 ? 0 : 1
                        transform(&blocks[component])
                        for i in 0..<64 {
                            let at = zigzag[i]
                            codes[i] = Int32((blocks[component][at] * factors[kind][at]).rounded())
                        }
                        write(codes, previous: previous[component], dc: dc[kind], ac: ac[kind], to: &output)
                        previous[component] = codes[0]
                    }
                }
            }
        }

        output.flush()
        output.bytes += [0xFF, 0xD9]
        return output.bytes
    }

    // MARK: - Structure

    private static func writeHeaders(to output: inout BitWriter, width: Int, height: Int, quantisers: [[UInt8]]) {
        func segment(_ marker: UInt8, _ body: [UInt8]) {
            let length = body.count + 2
            output.bytes += [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + body
        }

        output.bytes += [0xFF, 0xD8]
        // Adobe marker, transform 1: the picture is YCbCr. Adobe's own DNG tiles carry it,
        // so that no reader has to guess.
        segment(0xEE, Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, 1])
        for (i, table) in quantisers.enumerated() {
            segment(0xDB, [UInt8(i)] + zigzag.map { table[$0] })
        }
        segment(0xC0, [8, UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF), 3,
                       1, 0x11, 0, 2, 0x11, 1, 3, 0x11, 1])
        for (id, table) in [(0x00, dcLuminance), (0x10, acLuminance), (0x01, dcChrominance), (0x11, acChrominance)] {
            segment(0xC4, [UInt8(id)] + table.counts + table.symbols)
        }
        segment(0xDA, [3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0])
    }

    private static func scaled(_ table: [Int], quality: Int) -> [UInt8] {
        let quality = quality.clamped(1, 100)
        let scale = quality < 50 ? 5000 / quality : 200 - quality * 2
        return table.map { UInt8((($0 * scale + 50) / 100).clamped(1, 255)) }
    }

    // MARK: - Picture data

    private static func write(
        _ codes: [Int32], previous: Int32, dc: HuffmanTable, ac: HuffmanTable, to output: inout BitWriter
    ) {
        func put(_ value: Int32, run: Int, _ table: HuffmanTable) {
            let size = 32 - value.magnitude.leadingZeroBitCount
            let symbol = run << 4 | size
            output.put(UInt32(table.codes[symbol]), count: Int(table.lengths[symbol]))
            // A negative number is written as its value less one, in `size` bits.
            let bits = UInt32(bitPattern: value < 0 ? value - 1 : value) & ((1 << UInt32(size)) - 1)
            output.put(bits, count: size)
        }

        // The average is stored as its change from the block before.
        put(codes[0] - previous, run: 0, dc)

        var run = 0
        for i in 1..<64 {
            if codes[i] == 0 {
                run += 1
                continue
            }
            while run > 15 {
                output.put(UInt32(ac.codes[0xF0]), count: Int(ac.lengths[0xF0]))
                run -= 16
            }
            put(codes[i], run: run, ac)
            run = 0
        }
        if run > 0 { output.put(UInt32(ac.codes[0]), count: Int(ac.lengths[0])) }   // nothing but zeros left
    }

    /// The forward cosine transform, by the method of Arai, Agui and Nakajima. Results
    /// are scaled by `aan` in each direction and by 8 overall.
    private static func transform(_ block: inout [Float]) {
        block.withUnsafeMutableBufferPointer { b in
            for (starts, step) in [(stride(from: 0, to: 64, by: 8), 1), (stride(from: 0, to: 8, by: 1), 8)] {
                for s in starts {
                    let sum07 = b[s] + b[s + 7 * step], diff07 = b[s] - b[s + 7 * step]
                    let sum16 = b[s + step] + b[s + 6 * step], diff16 = b[s + step] - b[s + 6 * step]
                    let sum25 = b[s + 2 * step] + b[s + 5 * step], diff25 = b[s + 2 * step] - b[s + 5 * step]
                    let sum34 = b[s + 3 * step] + b[s + 4 * step], diff34 = b[s + 3 * step] - b[s + 4 * step]

                    let even0 = sum07 + sum34, even3 = sum07 - sum34
                    let even1 = sum16 + sum25, even2 = sum16 - sum25
                    b[s] = even0 + even1
                    b[s + 4 * step] = even0 - even1
                    let z1 = (even2 + even3) * 0.707106781
                    b[s + 2 * step] = even3 + z1
                    b[s + 6 * step] = even3 - z1

                    let odd0 = diff34 + diff25, odd1 = diff25 + diff16, odd2 = diff16 + diff07
                    let z5 = (odd0 - odd2) * 0.382683433
                    let z2 = 0.541196100 * odd0 + z5
                    let z4 = 1.306562965 * odd2 + z5
                    let z3 = odd1 * 0.707106781
                    let z11 = diff07 + z3, z13 = diff07 - z3
                    b[s + 5 * step] = z13 + z2
                    b[s + 3 * step] = z13 - z2
                    b[s + step] = z11 + z4
                    b[s + 7 * step] = z11 - z4
                }
            }
        }
    }

    private struct BitWriter {
        var bytes: [UInt8] = []
        private var pending: UInt32 = 0
        private var pendingCount = 0

        init(capacity: Int) { bytes.reserveCapacity(capacity) }

        /// Appends the low `count` bits, 16 at most.
        mutating func put(_ bits: UInt32, count: Int) {
            pending = pending << UInt32(count) | bits
            pendingCount += count
            while pendingCount >= 8 {
                pendingCount -= 8
                let byte = UInt8(truncatingIfNeeded: pending >> UInt32(pendingCount))
                bytes.append(byte)
                // A zero follows every FF, to tell it from a marker.
                if byte == 0xFF { bytes.append(0) }
            }
            pending &= (1 << UInt32(pendingCount)) - 1
        }

        /// Fills the last byte with ones, as the standard asks.
        mutating func flush() {
            if pendingCount > 0 { put(0x7F, count: 7) }
            pending = 0
            pendingCount = 0
        }
    }

    // MARK: - Standard tables (ITU T.81, annex K)

    private typealias HuffmanSpec = (counts: [UInt8], symbols: [UInt8])

    private struct HuffmanTable {
        var codes = [UInt16](repeating: 0, count: 256)
        var lengths = [UInt8](repeating: 0, count: 256)

        init(_ spec: HuffmanSpec) {
            var code: UInt16 = 0
            var next = 0
            for (i, count) in spec.counts.enumerated() {
                for _ in 0..<count {
                    let symbol = Int(spec.symbols[next])
                    codes[symbol] = code
                    lengths[symbol] = UInt8(i + 1)
                    code += 1
                    next += 1
                }
                code <<= 1
            }
        }
    }

    private static let aan: [Float] =
        [1, 1.387039845, 1.306562965, 1.175875602, 1, 0.785694958, 0.541196100, 0.275899379]

    private static let zigzag = [
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    ]

    private static let luminance = [
        16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55,
        14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
        18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92,
        49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
    ]

    private static let chrominance = [
        17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
        24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    ] + [Int](repeating: 99, count: 32)

    private static let dcLuminance: HuffmanSpec =
        ([0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0], Array(0...11))
    private static let dcChrominance: HuffmanSpec =
        ([0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0], Array(0...11))

    private static let acLuminance: HuffmanSpec = ([0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D], [
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
        0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
        0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
        0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA,
    ])

    private static let acChrominance: HuffmanSpec = ([0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77], [
        0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
        0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0,
        0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26,
        0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
        0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
        0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
        0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
        0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3,
        0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA,
        0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        0xF9, 0xFA,
    ])
}
