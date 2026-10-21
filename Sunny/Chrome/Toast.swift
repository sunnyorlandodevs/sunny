import AppKit

/// The "Copied to Clipboard" HUD: centered over a view, then fades out.
enum Toast {
    private static var current: [ObjectIdentifier: NSView] = [:]

    static func show(_ message: String, in content: NSView) {
        let key = ObjectIdentifier(content)
        current[key]?.removeFromSuperview()

        let hud = NSVisualEffectView()
        hud.material = .hudWindow
        hud.blendingMode = .withinWindow
        hud.state = .active
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 14
        hud.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill",
                                              accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 34, weight: .medium)
        icon.contentTintColor = .labelColor
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(stack)
        // Topmost sibling, so it sits above the canvas or video.
        content.addSubview(hud, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: hud.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: hud.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: hud.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: hud.trailingAnchor, constant: -28),
            hud.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            hud.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        current[key] = hud
        NSAccessibility.post(element: hud, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak hud] in
            guard let hud else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.35
                hud.animator().alphaValue = 0
            }, completionHandler: {
                // AppKit calls this on the main thread.
                MainActor.assumeIsolated {
                    hud.removeFromSuperview()
                    if current[key] === hud { current[key] = nil }
                }
            })
        }
    }
}
