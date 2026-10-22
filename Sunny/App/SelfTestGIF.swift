#if DEBUG
import AVFoundation
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// GIF half of the self-test. Doesn't need Screen Recording: it writes a synthetic
/// movie (one still second, then a square sliding for a second), runs the encoder,
/// then drives the GIF window's copy.
enum SelfTestGIF {
    static func run(outDir: URL, check: (Bool, String) -> Void) async -> GIFWindowController? {
        let movie = outDir.appendingPathComponent("synthetic.mov")
        do {
            try await writeSyntheticMovie(to: movie, width: 320, height: 200, fps: 30, seconds: 2)
        } catch {
            check(false, "synthetic movie written (\(error))")
            return nil
        }

        do {
            let full = try await GIFEncoder.encode(movie: movie, range: nil, maxWidth: nil)
            check(full.sampledCount == 30, "2 s at 15 fps samples 30 frames (\(full.sampledCount))")
            check(full.frameCount < 22 && full.frameCount >= 14,
                  "still second merges into one frame (\(full.frameCount) frames written)")
            let info = gifInfo(full.data)
            check(info.loops, "GIF loops forever")
            check(abs(info.totalDelay - 2.0) < 0.08, "GIF lasts as long as the movie (\(info.totalDelay) s)")
            check(info.width == 320, "Large keeps the recorded width (\(info.width)px)")
            try? full.data.write(to: outDir.appendingPathComponent("synthetic.gif"))

            let small = try await GIFEncoder.encode(movie: movie, range: nil, maxWidth: 160)
            check(gifInfo(small.data).width == 160, "size cap scales the GIF down (\(gifInfo(small.data).width)px)")

            let trimmed = try await GIFEncoder.encode(
                movie: movie, range: CMTimeRange(start: CMTime(seconds: 1, preferredTimescale: 600),
                                                 duration: CMTime(seconds: 0.5, preferredTimescale: 600)),
                maxWidth: nil)
            check(abs(gifInfo(trimmed.data).totalDelay - 0.5) < 0.08, "trim keeps only the chosen part")
        } catch {
            check(false, "GIF encodes (\(error))")
        }

        // The window: copy puts a GIF file and GIF data on the clipboard, with the toast.
        let pasteboard = NSPasteboard.general
        let saved = (pasteboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(saved)
        }
        // The window deletes its movie when closed, so give it a copy.
        let windowMovie = outDir.appendingPathComponent("window.mov")
        try? FileManager.default.removeItem(at: windowMovie)
        try? FileManager.default.copyItem(at: movie, to: windowMovie)
        let controller = GIFWindowController.open(movie: windowMovie)
        controller.copyGIF()
        for _ in 0..<100 where pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.gif.identifier)) == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let gif = pasteboard.data(forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
        check(gif.map { gifInfo($0).frames > 1 } ?? false, "Copy GIF puts an animated GIF on the clipboard")
        let file = pasteboard.string(forType: .fileURL).flatMap(URL.init(string:))
        check(file.map { FileManager.default.fileExists(atPath: $0.path) && $0.pathExtension == "gif" } ?? false,
              "Copy GIF also puts the .gif file on the clipboard")
        check(controller.window?.contentView?.subviews.last is NSVisualEffectView, "Copy GIF shows the toast")
        return controller
    }

    /// `-SunnySelfTestRecord 1`: a real 2-second ScreenCaptureKit recording of a box in
    /// the middle of the main screen (needs Screen Recording permission). Only the
    /// numbers are checked; the frames themselves aren't kept.
    static func runRealRecording(check: (Bool, String) -> Void) async {
        guard let screen = NSScreen.main else { return check(false, "main screen exists") }
        let rect = CGRect(x: screen.frame.midX - 200, y: screen.frame.midY - 150, width: 400, height: 300)
        let recorder = ScreenRecorder()
        let url = ScreenCapture.cacheFolder("Recordings").appendingPathComponent("selftest.mov")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try await recorder.start(RegionPicker.Selection(screen: screen, rect: rect), to: url)
            try await Task.sleep(for: .seconds(2))
            let movie = try await recorder.stop()
            let asset = AVURLAsset(url: movie)
            let duration = try await asset.load(.duration).seconds
            let size = try await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize) ?? .zero
            check(duration > 1.7 && duration < 2.6, "real recording lasts about 2 s (\(String(format: "%.2f", duration)) s)")
            let expected = 400 * screen.backingScaleFactor
            check(abs(size.width - expected) <= 2, "real recording is the picked area at native pixels (\(Int(size.width))px)")
            let gif = try await GIFEncoder.encode(movie: movie, range: nil, maxWidth: GIFSize.medium.maxWidth)
            let info = gifInfo(gif.data)
            check(info.frames >= 1 && abs(info.totalDelay - duration) < 0.15,
                  "real recording becomes a GIF (\(gif.sampledCount) sampled, \(gif.unreadableCount) unreadable, \(info.frames) frames, \(String(format: "%.2f", info.totalDelay)) s, \(gif.data.count / 1024) KB)")
        } catch {
            check(false, "real recording works (\(error.localizedDescription))")
        }
    }

    struct Info { var frames = 0, width = 0, totalDelay = 0.0, loops = false }

    static func gifInfo(_ data: Data) -> Info {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return Info() }
        var info = Info()
        info.frames = CGImageSourceGetCount(source)
        if let props = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            info.loops = (gif[kCGImagePropertyGIFLoopCount] as? Int) == 0
        }
        for index in 0..<info.frames {
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            if index == 0 { info.width = props?[kCGImagePropertyPixelWidth] as? Int ?? 0 }
            let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            info.totalDelay += (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
        }
        return info
    }

    /// First half: a still frame. Second half: a red square moving across.
    nonisolated static func writeSyntheticMovie(to url: URL, width: Int, height: Int,
                                                fps: Int32, seconds: Int) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width * height * 12],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let total = Int(fps) * seconds
        for frame in 0..<total {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            context.setFillColor(CGColor(gray: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(gray: 0.2, alpha: 1))
            context.fill(CGRect(x: 20, y: 20, width: 120, height: 14))  // "text"
            let moving = frame >= total / 2
            let x = moving ? CGFloat(frame - total / 2) * 8 : 0
            context.setFillColor(CGColor(srgbRed: 1, green: 0.2, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: 40 + x, y: 80, width: 30, height: 30))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(total), timescale: fps))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
#endif
