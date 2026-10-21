import AppKit
import Carbon.HIToolbox

/// The GIF recording flow: pick an area → record (menu bar shows a stop button and the
/// time) → open the GIF window. ⇧⌘9 starts and stops; Esc also stops.
final class GIFRecording {
    static let shared = GIFRecording()

    enum State: Equatable {
        case idle, picking, starting, recording(since: Date), finishing
    }

    /// Longest recording; it stops by itself so a GIF can't grow huge by accident.
    static let maximumDuration: TimeInterval = 30

    private(set) var state = State.idle {
        didSet { onStateChange?(state) }
    }

    /// The menu bar icon listens to show the stop button and timer.
    var onStateChange: ((State) -> Void)?

    private let picker = RegionPicker()
    private let recorder = ScreenRecorder()
    private var outline: NSWindow?
    private var escapeHotKey: UInt32?
    private var limitTimer: Timer?

    func toggle() {
        switch state {
        case .idle: begin()
        case .recording: stop()
        case .picking, .starting, .finishing: break
        }
    }

    func begin() {
        guard state == .idle else { return }
        state = .picking
        picker.begin { [weak self] selection in
            guard let self else { return }
            guard let selection else {
                self.state = .idle
                return
            }
            self.start(selection)
        }
    }

    private func start(_ selection: RegionPicker.Selection) {
        state = .starting
        let url = ScreenCapture.cacheFolder("Recordings")
            .appendingPathComponent("Recording \(ScreenCapture.timestamp()).mov")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await recorder.start(selection, to: url)
                state = .recording(since: Date())
                showOutline(around: selection.rect)
                escapeHotKey = GlobalHotKeys.registerTemporary(keyCode: kVK_Escape, modifiers: 0) { [weak self] in
                    self?.stop()
                }
                limitTimer = Timer.scheduledTimer(withTimeInterval: Self.maximumDuration, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stop() }
                }
            } catch {
                state = .idle
                Self.present(error)
            }
        }
    }

    func stop() {
        guard case .recording = state else { return }
        state = .finishing
        limitTimer?.invalidate()
        limitTimer = nil
        if let escapeHotKey { GlobalHotKeys.unregisterTemporary(escapeHotKey) }
        escapeHotKey = nil
        outline?.orderOut(nil)
        outline = nil
        Task {
            do {
                let movie = try await recorder.stop()
                state = .idle
                GIFWindowController.open(movie: movie)
            } catch {
                state = .idle
                Self.present(error)
            }
        }
    }

    /// A thin red frame just outside the area, so it's clear what's being recorded.
    /// Sunny's windows are left out of the recording, so it never shows in the GIF.
    private func showOutline(around rect: CGRect) {
        let inset: CGFloat = -3
        let window = NSWindow(contentRect: rect.insetBy(dx: inset, dy: inset), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.level = .statusBar
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.contentView = OutlineView()
        window.orderFrontRegardless()
        outline = window
    }

    private static func present(_ error: Error) {
        NSApp.activate()
        // Missing Screen Recording permission shows up as a ScreenCaptureKit error.
        let alert = NSAlert(error: error)
        alert.informativeText += "\n\nIf this keeps happening, check that Sunny is allowed in System Settings › Privacy & Security › Screen & System Audio Recording."
        alert.runModal()
    }
}

private final class OutlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }
}
