import AppKit

/// Full-screen overlay for choosing what to record: drag a box, Esc cancels.
/// `screencapture -i` can't hand back a rectangle for video, so this is drawn by Sunny.
final class RegionPicker {
    /// A picked area on one screen, in global screen coordinates (bottom-left origin).
    struct Selection {
        let screen: NSScreen
        let rect: CGRect
    }

    private var windows: [NSWindow] = []
    private var completion: ((Selection?) -> Void)?

    /// Smallest box worth recording; anything smaller counts as a stray click.
    static let minimumSize: CGFloat = 20

    func begin(completion: @escaping (Selection?) -> Void) {
        self.completion = completion
        NSApp.activate()
        for screen in NSScreen.screens {
            let window = PickerWindow(contentRect: screen.frame, styleMask: .borderless,
                                      backing: .buffered, defer: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            let view = PickerView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.onFinish = { [weak self, weak window] rect in
                guard let self, let window else { return }
                self.finish(rect.map { Selection(screen: screen, rect: window.convertToScreen($0)) })
            }
            window.contentView = view
            window.setFrame(screen.frame, display: false)
            window.orderFrontRegardless()
            windows.append(window)
        }
        // The window under the mouse takes the keyboard, so Esc works right away.
        let mouse = NSEvent.mouseLocation
        (windows.first { $0.frame.contains(mouse) } ?? windows.first)?.makeKey()
        NSCursor.crosshair.push()
    }

    private func finish(_ selection: Selection?) {
        NSCursor.pop()
        for window in windows { window.orderOut(nil) }
        windows = []
        let completion = self.completion
        self.completion = nil
        completion?(selection)
    }
}

private final class PickerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Dims the screen, cuts the dragged box out of the dimming, and labels its size.
private final class PickerView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private var current: CGPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var selection: CGRect? {
        guard let start, let current else { return nil }
        return CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                      width: abs(current.x - start.x), height: abs(current.y - start.y)).integral
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor(white: 0, alpha: 0.35).cgColor)
        context.addRect(bounds)
        if let selection { context.addRect(selection) }
        context.fillPath(using: .evenOdd)

        if let selection {
            context.setStrokeColor(NSColor.white.cgColor)
            context.setLineWidth(1)
            context.stroke(selection.insetBy(dx: -0.5, dy: -0.5))
            drawLabel("\(Int(selection.width)) × \(Int(selection.height))",
                      at: CGPoint(x: selection.minX, y: selection.minY - 26))
        } else {
            let hint = "Drag to choose an area to record. Esc cancels."
            drawLabel(hint, centeredIn: bounds)
        }
    }

    private func drawLabel(_ text: String, at point: CGPoint? = nil, centeredIn box: CGRect? = nil) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        var origin = point ?? .zero
        if let box { origin = CGPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2) }
        origin.y = max(origin.y, 6)
        let pill = CGRect(x: origin.x - 8, y: origin.y - 4, width: size.width + 16, height: size.height + 8)
        NSColor(white: 0, alpha: 0.7).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (text as NSString).draw(at: origin, withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        guard let selection, selection.width >= RegionPicker.minimumSize,
              selection.height >= RegionPicker.minimumSize else {
            start = nil
            current = nil
            needsDisplay = true
            return
        }
        onFinish?(selection)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) } else { super.keyDown(with: event) }  // Esc
    }

    override func cancelOperation(_ sender: Any?) { onFinish?(nil) }
}
