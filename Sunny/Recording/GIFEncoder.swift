import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Turns (part of) a recorded movie into a looping GIF.
///
/// Two passes over the movie: the first finds which frames actually changed and how long
/// each one stays up, the second writes only those frames. Merging still frames keeps
/// GIFs small (a pause while you read something becomes one long frame), and nothing
/// is held in memory beyond two frames at a time.
nonisolated enum GIFEncoder {
    /// GIF frame rate. 15 looks smooth for UI and keeps the file size reasonable.
    static let fps = 15.0

    struct Output: Sendable {
        let data: Data
        /// Frames actually written after merging still ones.
        let frameCount: Int
        /// Frames sampled from the movie before merging.
        let sampledCount: Int
        /// Sample times the movie couldn't produce a frame for (held as the previous frame).
        let unreadableCount: Int
        let pixelSize: CGSize
    }

    enum EncoderError: LocalizedError {
        case noVideo, writeFailed

        var errorDescription: String? {
            switch self {
            case .noVideo: "The recording has no video."
            case .writeFailed: "Sunny couldn't write the GIF."
            }
        }
    }

    /// - Parameters:
    ///   - range: the part of the movie to keep (the trim), or nil for all of it.
    ///   - maxWidth: GIF width cap in pixels, or nil for the recorded size.
    static func encode(movie: URL, range: CMTimeRange?, maxWidth: Int?,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws -> Output {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EncoderError.noVideo }
        let natural = try await track.load(.naturalSize)
        let duration = try await asset.load(.duration)
        let span = range ?? CMTimeRange(start: .zero, duration: duration)

        var size = natural
        if let maxWidth, CGFloat(maxWidth) < natural.width {
            size = CGSize(width: CGFloat(maxWidth), height: (natural.height * CGFloat(maxWidth) / natural.width).rounded())
        }
        let width = Int(size.width), height = Int(size.height)

        // Sample times across the trimmed span.
        let start = span.start.seconds, end = span.end.seconds
        let step = 1 / fps
        var times: [CMTime] = []
        var t = start
        while t < end - step / 4 {
            times.append(CMTime(seconds: t, preferredTimescale: 600))
            t += step
        }
        if times.isEmpty { times = [span.start] }

        func generator() -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = size
            generator.appliesPreferredTrackTransform = true
            let tolerance = CMTime(seconds: step / 2, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            return generator
        }

        // Pass 1: which sampled frames differ from the one before.
        let canvas = FrameCanvas(width: width, height: height)
        var keep: [Int] = []          // indices into `times`
        var holds: [Int] = []         // how many samples each kept frame covers
        var previous: [UInt8]?
        var leading = 0               // unreadable samples before the first good frame
        var unreadable = 0
        var index = 0
        for await result in generator().images(for: times) {
            defer {
                index += 1
                progress?(Double(index) / Double(times.count) * 0.5)
            }
            // A screen recording only has frames when something changed, and the
            // generator can fail on some of those gaps; hold the previous frame there.
            guard let image = try? result.image else {
                unreadable += 1
                if holds.isEmpty { leading += 1 } else { holds[holds.count - 1] += 1 }
                continue
            }
            let pixels = canvas.pixels(of: image)
            if let previous, !FrameCanvas.differs(previous, pixels) {
                holds[holds.count - 1] += 1
            } else {
                keep.append(index)
                holds.append(1)
            }
            previous = pixels
        }
        guard !keep.isEmpty else { throw EncoderError.noVideo }
        holds[0] += leading

        // Pass 2: write the kept frames with their merged delays.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString,
                                                                 keep.count, nil) else {
            throw EncoderError.writeFailed
        }
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)

        // GIF delays are in hundredths of a second; carry the rounding so the total
        // length stays right.
        var carry = 0.0
        var written = 0
        var last: CGImage?
        for await result in generator().images(for: keep.map { times[$0] }) {
            guard let image = (try? result.image) ?? last else { throw EncoderError.writeFailed }
            last = image
            let exact = Double(holds[written]) * step + carry
            let delay = max((exact * 100).rounded() / 100, 0.02)
            carry = exact - delay
            let frame = canvas.normalized(image) ?? image
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay,
                ],
            ] as CFDictionary)
            written += 1
            progress?(0.5 + Double(written) / Double(keep.count) * 0.5)
        }
        guard written == keep.count, CGImageDestinationFinalize(destination) else { throw EncoderError.writeFailed }
        return Output(data: data as Data, frameCount: written, sampledCount: times.count,
                      unreadableCount: unreadable, pixelSize: CGSize(width: width, height: height))
    }
}

/// Draws frames into one fixed-size RGBA buffer so they can be compared byte for byte
/// (and so every GIF frame has exactly the same size).
nonisolated private final class FrameCanvas {
    let width: Int, height: Int
    private let context: CGContext

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    private func draw(_ image: CGImage) {
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    func pixels(of image: CGImage) -> [UInt8] {
        draw(image)
        let buffer = context.data!.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: buffer, count: width * height * 4))
    }

    func normalized(_ image: CGImage) -> CGImage? {
        draw(image)
        return context.makeImage()
    }

    /// Frames count as the same when only video-compression noise differs: fewer than
    /// a handful of pixels changed by more than a small amount. A moving cursor or a
    /// single typed character is well above that.
    static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        var changed = 0
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                var i = 0
                while i < pa.count {
                    let d = max(abs(Int(pa[i]) - Int(pb[i])), abs(Int(pa[i + 1]) - Int(pb[i + 1])),
                                abs(Int(pa[i + 2]) - Int(pb[i + 2])))
                    if d > 24 {
                        changed += 1
                        if changed > 6 { return }
                    }
                    i += 4
                }
            }
        }
        return changed > 6
    }
}
