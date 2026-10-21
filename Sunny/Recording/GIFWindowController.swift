import AVKit
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// GIF output width presets.
enum GIFSize: Int, CaseIterable, Identifiable {
    case small = 0, medium = 1, large = 2

    var id: Int { rawValue }
    var title: String { ["Small", "Medium", "Large"][rawValue] }
    /// Width cap in pixels; Large keeps the recorded size.
    var maxWidth: Int? { [640, 960, nil][rawValue] }
}

/// What the GIF window's toolbar shows and changes.
@Observable
final class GIFModel {
    var size: GIFSize {
        didSet { UserDefaults.standard.set(size.rawValue, forKey: "gifSize") }
    }
    /// 0…1 while making the GIF, nil when idle.
    var progress: Double?
    var duration: Double = 0
    /// Size of the last GIF made, for the info label.
    var lastFileSize: Int?

    @ObservationIgnored var onTrim: (() -> Void)?
    @ObservationIgnored var onCopy: (() -> Void)?
    @ObservationIgnored var onSave: (() -> Void)?

    init() {
        size = GIFSize(rawValue: UserDefaults.standard.integer(forKey: "gifSize")) ?? .medium
        if UserDefaults.standard.object(forKey: "gifSize") == nil { size = .medium }
    }
}

/// One recording: a looping preview with trim, a size choice, Copy (⇧⌘C / ⌘C) and Save (⌘S).
final class GIFWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    /// Open GIF windows; each removes itself when closed.
    private(set) static var open: [GIFWindowController] = []

    let movie: URL
    let name: String
    let model = GIFModel()
    private let player: AVPlayer
    private let playerView = AVPlayerView()
    private var loopObserver: NSObjectProtocol?
    /// The last GIF made, reused while the trim and size stay the same.
    private var cached: (key: String, data: Data)?

    private lazy var trimView = NSHostingView(rootView: GIFTrimButton(model: model))
    private lazy var actionsView = NSHostingView(rootView: GIFActionsBar(model: model))

    /// Narrowest window that still fits the whole toolbar (traffic lights included).
    private var minimumWidth: CGFloat {
        // fittingSize can come back short before the toolbar's first layout, so keep a floor.
        max(trimView.fittingSize.width + actionsView.fittingSize.width + 150, 640)
    }

    private static let trimItem = NSToolbarItem.Identifier("trim")
    private static let actionsItem = NSToolbarItem.Identifier("gifActions")

    @discardableResult
    static func open(movie: URL) -> GIFWindowController {
        let controller = GIFWindowController(movie: movie)
        open.append(controller)
        NSApp.activate()
        controller.showWindow(nil)
        return controller
    }

    private init(movie: URL) {
        self.movie = movie
        name = movie.deletingPathExtension().lastPathComponent
        player = AVPlayer(url: movie)
        player.isMuted = true
        player.allowsExternalPlayback = false  // no AirPlay button

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = name
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentMinSize = CGSize(width: 520, height: 240)
        super.init(window: window)
        window.delegate = self

        playerView.player = player
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = false
        // Only play/pause and the scrubber: speed and frame stepping don't apply to a GIF.
        playerView.showsFrameSteppingButtons = false
        playerView.showsSharingServiceButton = false
        playerView.allowsPictureInPicturePlayback = false
        playerView.speeds = []
        playerView.translatesAutoresizingMaskIntoConstraints = false
        // A plain container so the toast can float above the video.
        let container = NSView()
        container.addSubview(playerView)
        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: container.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            playerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        window.contentView = container

        let toolbar = NSToolbar(identifier: "GIFToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        model.onTrim = { [weak self] in self?.trim(nil) }
        model.onCopy = { [weak self] in self?.copyGIF() }
        model.onSave = { [weak self] in self?.saveDocument(nil) }

        // Loop the trimmed part forever, like the GIF will.
        loopObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                              object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.player.seek(to: self.trimRange?.start ?? .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                self.player.play()
            }
        }

        Task { await fitWindowToVideo() }
        player.play()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Size the window to the recording's point size, within the screen.
    private func fitWindowToVideo() async {
        guard let track = try? await AVURLAsset(url: movie).loadTracks(withMediaType: .video).first,
              let natural = try? await track.load(.naturalSize),
              let duration = try? await AVURLAsset(url: movie).load(.duration),
              let window else { return }
        model.duration = duration.seconds
        let scale = window.screen?.backingScaleFactor ?? 2
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        var size = CGSize(width: natural.width / scale, height: natural.height / scale)
        let fit = min(1, visible.width * 0.85 / size.width, visible.height * 0.8 / size.height)
        let minWidth = minimumWidth
        window.contentMinSize = CGSize(width: minWidth, height: 240)
        size = CGSize(width: max(size.width * fit, minWidth), height: max(size.height * fit, 240))
        window.setContentSize(size)
        window.center()
    }

    // MARK: Trim

    /// The kept part of the recording, from AVPlayerView's trim handles. nil = all of it.
    var trimRange: CMTimeRange? {
        guard let item = player.currentItem else { return nil }
        let start = item.reversePlaybackEndTime.isValid ? item.reversePlaybackEndTime : .zero
        let end = item.forwardPlaybackEndTime.isValid ? item.forwardPlaybackEndTime : item.duration
        guard end.isValid, end.isNumeric, end > start else { return nil }
        return CMTimeRange(start: start, end: end)
    }

    @IBAction func trim(_ sender: Any?) {
        guard playerView.canBeginTrimming else { return }
        player.pause()
        playerView.beginTrimming { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.duration = self.trimRange?.duration.seconds ?? self.model.duration
                self.player.seek(to: self.trimRange?.start ?? .zero)
                self.player.play()
            }
        }
    }

    // MARK: Making the GIF

    private func makeGIF() async throws -> Data {
        let range = trimRange
        let size = model.size
        let key = "\(range.map { "\($0.start.seconds)-\($0.end.seconds)" } ?? "all")@\(size.rawValue)"
        if let cached, cached.key == key { return cached.data }
        model.progress = 0
        defer { model.progress = nil }
        let model = self.model
        let output = try await GIFEncoder.encode(movie: movie, range: range, maxWidth: size.maxWidth) { value in
            Task { @MainActor in if model.progress != nil { model.progress = value } }
        }
        cached = (key, output.data)
        model.lastFileSize = output.data.count
        return output.data
    }

    /// ⇧⌘C / ⌘C: the GIF goes on the clipboard both as a file (what Slack, GitHub and
    /// Finder want) and as GIF data (what some other apps read).
    func copyGIF() {
        guard model.progress == nil else { return }
        Task {
            do {
                let data = try await makeGIF()
                let file = ScreenCapture.cacheFolder("Recordings").appendingPathComponent("\(name).gif")
                try data.write(to: file)
                let item = NSPasteboardItem()
                item.setData(data, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
                item.setString(file.absoluteString, forType: .fileURL)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([item])
                if let content = window?.contentView { Toast.show("Copied to Clipboard", in: content) }
            } catch {
                presentError(error)
            }
        }
    }

    @IBAction func copyImage(_ sender: Any?) { copyGIF() }
    @IBAction func copy(_ sender: Any?) { copyGIF() }

    @IBAction func saveDocument(_ sender: Any?) {
        guard model.progress == nil, let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "\(name).gif"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self else { return }
                Task {
                    do {
                        try await self.makeGIF().write(to: url)
                    } catch {
                        self.presentError(error)
                    }
                }
            }
        }
    }

    @IBAction func saveDocumentAs(_ sender: Any?) { saveDocument(sender) }

    // MARK: Window

    func windowWillClose(_ notification: Notification) {
        player.pause()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        // The movie was only ever a working file.
        try? FileManager.default.removeItem(at: movie)
        Self.open.removeAll { $0 === self }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.trimItem, .flexibleSpace, Self.actionsItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case Self.trimItem:
            item.view = trimView
            item.label = "Trim"
        case Self.actionsItem:
            item.view = actionsView
            item.label = "GIF"
        default:
            return nil
        }
        return item
    }
}

private struct GIFTrimButton: View {
    let model: GIFModel

    var body: some View {
        Button { model.onTrim?() } label: {
            HStack(spacing: 6) {
                Image(systemName: "timeline.selection")
                Text("Trim")
            }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Trim the start and end")
        .padding(.horizontal, 4)
        .fixedSize()
    }
}

/// Right side of the GIF window's title bar: info, size, Copy, Save.
private struct GIFActionsBar: View {
    @Bindable var model: GIFModel

    var body: some View {
        HStack(spacing: 10) {
            Text(info)
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Picker("Size", selection: $model.size) {
                ForEach(GIFSize.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("GIF width: Small 640px, Medium 960px, Large keeps the recorded size")
            if let progress = model.progress {
                ProgressView(value: progress)
                    .frame(width: 120)
                    .padding(.horizontal, 6)
            } else {
                Button("Save…") { model.onSave?() }
                    .buttonStyle(GIFPillStyle(isProminent: false))
                    .help("Save as a GIF (⌘S)")
                Button("Copy GIF") { model.onCopy?() }
                    .buttonStyle(GIFPillStyle(isProminent: true))
                    .help("Copy the GIF (⇧⌘C)")
            }
        }
        .padding(.horizontal, 4)
        .fixedSize()
    }

    private var info: String {
        var parts = [String(format: "%.1f s", model.duration)]
        if let bytes = model.lastFileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

/// Same look as the canvas toolbar's Crop/Cancel buttons.
private struct GIFPillStyle: ButtonStyle {
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(isProminent ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(isProminent ? Color.accentColor : Color.primary.opacity(0.08), in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}
