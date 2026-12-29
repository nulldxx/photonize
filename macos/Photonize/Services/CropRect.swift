import Foundation

/// Which part of a crop rectangle a drag is moving.
struct CropHandle: OptionSet {
    let rawValue: Int

    static let left = CropHandle(rawValue: 1)
    static let top = CropHandle(rawValue: 2)
    static let right = CropHandle(rawValue: 4)
    static let bottom = CropHandle(rawValue: 8)
    static let move = CropHandle(rawValue: 16)
}

/// A rectangle in whole pixels.
struct PixelRect: Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    var right: Int { x + width }
    var bottom: Int { y + height }
}

/// A crop, as fractions (0-1) of the picture, so it means the same thing on the small
/// copy shown in the wizard and the full-size one that gets exported.
struct CropRect: Equatable {
    var left: Double
    var top: Double
    var right: Double
    var bottom: Double

    /// The smallest a crop may be dragged to, so it can always be grabbed again.
    static let minimumSize = 0.05

    static let full = CropRect(left: 0, top: 0, right: 1, bottom: 1)

    var width: Double { right - left }
    var height: Double { bottom - top }

    /// The handle under a point, `.move` inside the crop, or empty outside it.
    func hitTest(x: Double, y: Double, toleranceX: Double, toleranceY: Double) -> CropHandle {
        if x < left - toleranceX || x > right + toleranceX || y < top - toleranceY || y > bottom + toleranceY {
            return []
        }

        var handle: CropHandle = []
        if abs(x - left) <= toleranceX {
            handle.insert(.left)
        } else if abs(x - right) <= toleranceX {
            handle.insert(.right)
        }
        if abs(y - top) <= toleranceY {
            handle.insert(.top)
        } else if abs(y - bottom) <= toleranceY {
            handle.insert(.bottom)
        }
        return handle.isEmpty ? .move : handle
    }

    /// The crop after dragging a handle. Edges stop at the picture and at each other;
    /// moving the whole crop keeps its size.
    func dragged(_ handle: CropHandle, dx: Double, dy: Double) -> CropRect {
        if handle == .move {
            let dx = dx.clamped(-left, 1 - right)
            let dy = dy.clamped(-top, 1 - bottom)
            return CropRect(left: left + dx, top: top + dy, right: right + dx, bottom: bottom + dy)
        }

        var crop = self
        if handle.contains(.left) { crop.left = max(0, min(left + dx, right - Self.minimumSize)) }
        if handle.contains(.right) { crop.right = min(1, max(right + dx, crop.left + Self.minimumSize)) }
        if handle.contains(.top) { crop.top = max(0, min(top + dy, bottom - Self.minimumSize)) }
        if handle.contains(.bottom) { crop.bottom = min(1, max(bottom + dy, crop.top + Self.minimumSize)) }
        return crop
    }

    /// The crop in whole pixels, always inside the picture and never empty.
    func toPixels(width: Int, height: Int) -> PixelRect {
        func pixel(_ fraction: Double, _ size: Int) -> Int {
            Int((fraction * Double(size)).rounded(.toNearestOrEven))
        }
        let x = pixel(left, width).clamped(0, width - 1)
        let y = pixel(top, height).clamped(0, height - 1)
        let right = pixel(right, width).clamped(x + 1, width)
        let bottom = pixel(bottom, height).clamped(y + 1, height)
        return PixelRect(x: x, y: y, width: right - x, height: bottom - y)
    }
}

extension Comparable {
    func clamped(_ low: Self, _ high: Self) -> Self {
        max(low, min(self, high))
    }
}
