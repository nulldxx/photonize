import SwiftUI
import AppKit

/// Shows a picture fitted to the space available, with a crop rectangle to drag over it.
/// In picking mode a click reports the point under it instead.
///
/// An `NSView` rather than SwiftUI shapes and gestures: it needs a cursor per handle, and
/// drawing picture and crop together means the two cannot disagree about where the
/// picture is.
struct CropCanvas: NSViewRepresentable {
    let picture: CGImage?
    /// Relative to the picture as shown.
    let crop: CropRect
    let isPicking: Bool
    let onCropChanged: @MainActor (CropRect) -> Void
    /// The point clicked in picking mode, as fractions of the picture.
    let onPointPicked: @MainActor (Double, Double) -> Void

    func makeNSView(context: Context) -> CropCanvasView {
        let view = CropCanvasView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel("Negative preview with crop")
        return view
    }

    func updateNSView(_ view: CropCanvasView, context: Context) {
        view.onCropChanged = onCropChanged
        view.onPointPicked = onPointPicked
        view.isPicking = isPicking
        view.picture = picture
        view.crop = crop
    }
}

final class CropCanvasView: NSView {
    private static let handleTolerance: CGFloat = 10

    var onCropChanged: (@MainActor (CropRect) -> Void)?
    var onPointPicked: (@MainActor (Double, Double) -> Void)?
    var isPicking = false

    var picture: CGImage? {
        didSet { if picture !== oldValue { needsDisplay = true } }
    }

    var crop = CropRect.full {
        didSet { if crop != oldValue { needsDisplay = true } }
    }

    private var drag: (handle: CropHandle, origin: NSPoint, start: CropRect)?

    /// Top-left origin, like the picture and the crop.
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private var pictureArea: NSRect? {
        guard let picture, bounds.width > 0, bounds.height > 0 else { return nil }
        let size = NSSize(width: picture.width, height: picture.height)
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return NSRect(
            x: (bounds.width - size.width * scale) / 2, y: (bounds.height - size.height * scale) / 2,
            width: size.width * scale, height: size.height * scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let picture, let area = pictureArea else { return }
        NSImage(cgImage: picture, size: area.size).draw(
            in: area, from: .zero, operation: .copy, fraction: 1, respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high.rawValue])

        let frame = NSRect(
            x: area.minX + crop.left * area.width, y: area.minY + crop.top * area.height,
            width: crop.width * area.width, height: crop.height * area.height)

        let shade = NSBezierPath(rect: area)
        shade.appendRect(frame)
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.6).setFill()
        shade.fill()

        if drag != nil {
            let thirds = NSBezierPath()
            for i in 1..<3 {
                let x = frame.minX + frame.width * CGFloat(i) / 3
                let y = frame.minY + frame.height * CGFloat(i) / 3
                thirds.move(to: NSPoint(x: x, y: frame.minY))
                thirds.line(to: NSPoint(x: x, y: frame.maxY))
                thirds.move(to: NSPoint(x: frame.minX, y: y))
                thirds.line(to: NSPoint(x: frame.maxX, y: y))
            }
            NSColor.white.withAlphaComponent(0.28).setStroke()
            thirds.stroke()
        }

        NSColor.white.setStroke()
        let outline = NSBezierPath(rect: frame)
        outline.lineWidth = 1.5
        outline.stroke()

        NSColor.controlAccentColor.setFill()
        for x in [frame.minX, frame.midX, frame.maxX] {
            for y in [frame.minY, frame.midY, frame.maxY] where !(x == frame.midX && y == frame.midY) {
                let handle = NSBezierPath(rect: NSRect(x: x - 4, y: y - 4, width: 8, height: 8))
                handle.fill()
                handle.stroke()
            }
        }
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    override func mouseMoved(with event: NSEvent) { updateCursor(event) }
    override func mouseEntered(with event: NSEvent) { updateCursor(event) }
    override func mouseExited(with event: NSEvent) { if drag == nil { NSCursor.arrow.set() } }

    override func mouseDown(with event: NSEvent) {
        guard let area = pictureArea else { return }
        let position = convert(event.locationInWindow, from: nil)
        if isPicking {
            if area.contains(position) {
                let point = fraction(position, in: area)
                onPointPicked?(point.x, point.y)
            }
            return
        }

        let handle = handle(at: position, in: area)
        guard !handle.isEmpty else { return }
        drag = (handle, position, crop)
        if handle == .move { NSCursor.closedHand.set() }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let area = pictureArea else { return }
        let position = convert(event.locationInWindow, from: nil)

        // Always from where the drag began, so pushing past an edge and coming back
        // returns the crop to the pointer.
        crop = drag.start.dragged(
            drag.handle,
            dx: (position.x - drag.origin.x) / area.width,
            dy: (position.y - drag.origin.y) / area.height)
        onCropChanged?(crop)
    }

    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        needsDisplay = true
        updateCursor(event)
    }

    private func updateCursor(_ event: NSEvent) {
        guard drag == nil, let area = pictureArea else { return }
        let position = convert(event.locationInWindow, from: nil)
        if isPicking {
            (area.contains(position) ? NSCursor.crosshair : NSCursor.arrow).set()
        } else {
            Self.cursor(for: handle(at: position, in: area)).set()
        }
    }

    private func handle(at position: NSPoint, in area: NSRect) -> CropHandle {
        let point = fraction(position, in: area)
        return crop.hitTest(
            x: point.x, y: point.y,
            toleranceX: Self.handleTolerance / area.width, toleranceY: Self.handleTolerance / area.height)
    }

    private func fraction(_ position: NSPoint, in area: NSRect) -> (x: Double, y: Double) {
        ((position.x - area.minX) / area.width, (position.y - area.minY) / area.height)
    }

    /// macOS has no public diagonal resize cursor before 15, so corners get a crosshair.
    private static func cursor(for handle: CropHandle) -> NSCursor {
        switch handle {
        case []: return .arrow
        case .move: return .openHand
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        default: return .crosshair
        }
    }
}
