import AppKit

/// Screenshot → new document, the way the original did it (`AppDelegate snapshotType:`):
/// run `/usr/sbin/screencapture -o -i [-W] <file>`, wait, then open the file if the user
/// didn't cancel. `-o` drops the window shadow, `-i` is interactive, `-W` starts in
/// window-picking mode.
enum ScreenCapture {
    enum Kind {
        case region, window

        var arguments: [String] {
            switch self {
            case .region: ["-o", "-i"]
            case .window: ["-o", "-i", "-W"]
            }
        }
    }

    private static var isCapturing = false

    static func capture(_ kind: Kind) {
        // A second hotkey press while the crosshair is up would stack another capture.
        guard !isCapturing else { return }
        isCapturing = true

        let url = newCaptureURL()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = kind.arguments + [url.path]
        process.terminationHandler = { _ in
            DispatchQueue.main.async {
                isCapturing = false
                // Esc during the capture exits without writing a file.
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                openCapture(at: url)
            }
        }
        do {
            try process.run()
        } catch {
            isCapturing = false
            NSApp.presentError(error)
        }
    }

    static func openCapture(at url: URL) {
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
            if let error {
                bringToFront(nil)
                NSApp.presentError(error)
                return
            }
            bringToFront(document?.windowControllers.first?.window)
        }
    }

    /// Puts Sunny and `window` in front of whatever app you were using.
    ///
    /// A capture opens after the `screencapture` process exits, not in answer to a click
    /// or key press in Sunny. macOS 14's `NSApp.activate()` is only a request, and macOS
    /// turns it down then, so the window opened behind the previous app. The older
    /// `activate(ignoringOtherApps:)` is deprecated but still takes focus (checked on
    /// macOS 27 with `-SunnySelfTestFocus`).
    static func bringToFront(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// New document from whatever image is on the clipboard (original: ⌘⇧7).
    static func newFromClipboard() {
        guard let image = NSImage(pasteboard: .general) else {
            NSSound.beep()
            return
        }
        let document = Document.openUntitled(with: image, name: "Clipboard \(timestamp())")
        bringToFront(document.windowControllers.first?.window)
    }

    /// `~/Library/Caches/<bundle id>/Captures/Screenshot <date>.png`. Captures only live
    /// here until the user saves an `.annot` or exports a PNG.
    private static func newCaptureURL() -> URL {
        cacheFolder("Captures").appendingPathComponent("Screenshot \(timestamp()).png")
    }

    /// `~/Library/Caches/<bundle id>/<name>/`, created if needed.
    static func cacheFolder(_ name: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let folder = caches
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Sunny")
            .appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' h.mm.ss a"
        return formatter.string(from: Date())
    }
}
