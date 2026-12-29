import Foundation

/// How a stored picture is turned for viewing: an optional left-right flip, then a
/// number of clockwise quarter turns. This covers the same eight cases as the TIFF
/// orientation tag in a form that rotate and flip buttons can work with.
struct PictureOrientation: Equatable {
    var mirrored = false
    var quarterTurns = 0

    static let upright = PictureOrientation()

    var swapsAxes: Bool { quarterTurns % 2 == 1 }

    /// From a TIFF orientation tag; anything outside 1-8 is upright.
    static func fromTiff(_ value: Int) -> PictureOrientation {
        switch value {
        case 2: return .init(mirrored: true, quarterTurns: 0)
        case 3: return .init(mirrored: false, quarterTurns: 2)
        case 4: return .init(mirrored: true, quarterTurns: 2)
        case 5: return .init(mirrored: true, quarterTurns: 3)
        case 6: return .init(mirrored: false, quarterTurns: 1)
        case 7: return .init(mirrored: true, quarterTurns: 1)
        case 8: return .init(mirrored: false, quarterTurns: 3)
        default: return .upright
        }
    }

    func rotatedClockwise() -> PictureOrientation {
        .init(mirrored: mirrored, quarterTurns: (quarterTurns + 1) % 4)
    }

    func rotatedAnticlockwise() -> PictureOrientation {
        .init(mirrored: mirrored, quarterTurns: (quarterTurns + 3) % 4)
    }

    /// Flips what is on screen left to right, whichever way round it is.
    func flipped() -> PictureOrientation {
        .init(mirrored: !mirrored, quarterTurns: (4 - quarterTurns) % 4)
    }

    /// Where a point of the stored picture appears on screen, in fractions.
    func toView(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let x = mirrored ? 1 - x : x
        switch quarterTurns {
        case 1: return (1 - y, x)
        case 2: return (1 - x, 1 - y)
        case 3: return (y, 1 - x)
        default: return (x, y)
        }
    }

    /// The inverse of `toView`.
    func toStored(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let point: (x: Double, y: Double)
        switch quarterTurns {
        case 1: point = (y, 1 - x)
        case 2: point = (1 - x, 1 - y)
        case 3: point = (1 - y, x)
        default: point = (x, y)
        }
        return mirrored ? (1 - point.x, point.y) : point
    }

    func toView(_ crop: CropRect) -> CropRect {
        Self.fromCorners(toView(crop.left, crop.top), toView(crop.right, crop.bottom))
    }

    func toStored(_ crop: CropRect) -> CropRect {
        Self.fromCorners(toStored(crop.left, crop.top), toStored(crop.right, crop.bottom))
    }

    private static func fromCorners(_ a: (x: Double, y: Double), _ b: (x: Double, y: Double)) -> CropRect {
        CropRect(left: min(a.x, b.x), top: min(a.y, b.y), right: max(a.x, b.x), bottom: max(a.y, b.y))
    }

    /// Turns the pixels, passing each through its channel's table on the way.
    /// - Parameters:
    ///   - tables: Three 256-entry tables, one per output channel.
    ///   - sourceChannels: Which input channel feeds each output channel.
    func apply(
        _ source: [UInt8], width: Int, height: Int, tables: [[UInt8]], sourceChannels: [Int]
    ) -> (pixels: [UInt8], width: Int, height: Int) {
        precondition(source.count == width * height * 3 && tables.allSatisfy { $0.count == 256 })
        let (outWidth, outHeight) = swapsAxes ? (height, width) : (width, height)

        // Where an output pixel comes from. Neighbours are always the same distance
        // apart, so only the first pixel and the two steps are needed.
        func index(_ viewX: Int, _ viewY: Int) -> Int {
            let x: Int, y: Int
            switch quarterTurns {
            case 1: (x, y) = (viewY, height - 1 - viewX)
            case 2: (x, y) = (width - 1 - viewX, height - 1 - viewY)
            case 3: (x, y) = (width - 1 - viewY, viewX)
            default: (x, y) = (viewX, viewY)
            }
            return (y * width + (mirrored ? width - 1 - x : x)) * 3
        }

        let origin = index(0, 0)
        let stepX = outWidth > 1 ? index(1, 0) - origin : 0
        let stepY = outHeight > 1 ? index(0, 1) - origin : 0
        let (fromRed, fromGreen, fromBlue) = (sourceChannels[0], sourceChannels[1], sourceChannels[2])
        let table = tables[0] + tables[1] + tables[2]

        let target = [UInt8](unsafeUninitializedCapacity: source.count) { target, count in
            source.withUnsafeBufferPointer { source in
                table.withUnsafeBufferPointer { table in
                    let out = target
                    DispatchQueue.concurrentPerform(iterations: outHeight) { y in
                        var from = origin + y * stepY
                        var to = y * outWidth * 3
                        for _ in 0..<outWidth {
                            out[to] = table[Int(source[from + fromRed])]
                            out[to + 1] = table[256 + Int(source[from + fromGreen])]
                            out[to + 2] = table[512 + Int(source[from + fromBlue])]
                            from += stepX
                            to += 3
                        }
                    }
                }
            }
            count = source.count
        }
        return (target, outWidth, outHeight)
    }
}
