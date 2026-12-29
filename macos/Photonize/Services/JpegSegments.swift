import Foundation

/// Decoded JPEG pixels: interleaved RGB, no row padding.
struct JpegImage {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

/// The little of a JPEG's own structure that DNG tiles depend on.
enum JpegSegments {
    struct Frame: Equatable {
        /// The start-of-frame marker: 0xC0 is baseline, the only kind a DNG tile may be.
        let marker: UInt8
        let width: Int
        let height: Int
        /// Horizontal and vertical sampling per component; all 1x1 means full colour detail.
        let sampling: [UInt8]

        var isBaseline: Bool { marker == 0xC0 }
        var hasFullColourDetail: Bool { Set(sampling).count <= 1 }
    }

    /// What the frame header says, without decoding anything.
    static func frame(of jpeg: [UInt8]) -> Frame? {
        var found: Frame?
        _ = walk(jpeg) { marker, body in
            // C4, C8 and CC share the range but are not frame headers.
            guard found == nil, (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker),
                  body.count >= 6 else { return }
            let b = Array(body)
            guard b.count >= 6 + Int(b[5]) * 3 else { return }
            found = Frame(
                marker: marker,
                width: Int(b[3]) << 8 | Int(b[4]),
                height: Int(b[1]) << 8 | Int(b[2]),
                sampling: (0..<Int(b[5])).map { b[7 + $0 * 3] }
            )
        }
        return found.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
    }

    /// The same picture without the colour profile, EXIF and other application segments
    /// an encoder adds. They would be repeated in every tile, and raw editors have no use
    /// for them. An Adobe marker saying "YCbCr" is put in their place, as Adobe's own
    /// converter does, so no reader has to guess the colour model.
    static func stripped(_ jpeg: [UInt8]) -> [UInt8]? {
        var kept: [UInt8] = [0xFF, 0xD8]
        var hasAdobe = false
        guard let scan = walk(jpeg, { marker, body in
            if marker == 0xEE, body.starts(with: Array("Adobe".utf8)) {
                hasAdobe = true
            } else if (0xE0...0xEF).contains(marker) || marker == 0xFE {
                return
            }
            let length = body.count + 2
            kept += [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)]
            kept += body
        }) else { return nil }

        if !hasAdobe {
            // "Adobe", version 100, two flag words, transform 1 (YCbCr).
            let adobe: [UInt8] = [0xFF, 0xEE, 0, 14] + Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, 1]
            kept.insert(contentsOf: adobe, at: 2)
        }
        return kept + jpeg[scan...]
    }

    /// Visits each segment before the picture data. Returns where that data starts, or
    /// nil if the structure is broken.
    private static func walk(_ jpeg: [UInt8], _ visit: (UInt8, ArraySlice<UInt8>) -> Void) -> Int? {
        guard jpeg.count > 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else { return nil }
        var i = 2
        while i + 4 <= jpeg.count, jpeg[i] == 0xFF {
            let marker = jpeg[i + 1]
            if marker == 0xFF { i += 1; continue }   // padding
            if marker == 0xDA { return i }

            let end = i + 2 + (Int(jpeg[i + 2]) << 8 | Int(jpeg[i + 3]))
            guard end >= i + 4, end <= jpeg.count else { return nil }
            visit(marker, jpeg[(i + 4)..<end])
            i = end
        }
        return nil
    }
}
