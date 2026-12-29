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
        guard jpeg.count > 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else { return nil }
        var i = 2
        while i + 4 <= jpeg.count, jpeg[i] == 0xFF {
            let marker = jpeg[i + 1]
            if marker == 0xFF { i += 1; continue }   // padding
            if marker == 0xDA { return nil }         // picture data, and still no header

            let end = i + 2 + (Int(jpeg[i + 2]) << 8 | Int(jpeg[i + 3]))
            guard end >= i + 4, end <= jpeg.count else { return nil }

            // C4, C8 and CC share the range but are not frame headers.
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                let body = Array(jpeg[(i + 4)..<end])
                guard body.count >= 6, body.count >= 6 + Int(body[5]) * 3 else { return nil }
                let frame = Frame(
                    marker: marker,
                    width: Int(body[3]) << 8 | Int(body[4]),
                    height: Int(body[1]) << 8 | Int(body[2]),
                    sampling: (0..<Int(body[5])).map { body[7 + $0 * 3] })
                return frame.width > 0 && frame.height > 0 ? frame : nil
            }
            i = end
        }
        return nil
    }
}
