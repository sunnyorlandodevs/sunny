import AVFoundation
import AppKit
import ScreenCaptureKit

/// Records one area of one screen to a temporary H.264 movie with ScreenCaptureKit.
/// Writing to a movie (instead of keeping frames in memory) keeps a 30-second recording
/// at a few megabytes; the GIF is made from the movie afterwards.
final class ScreenRecorder {
    enum RecorderError: LocalizedError {
        case displayNotFound, nothingRecorded

        var errorDescription: String? {
            switch self {
            case .displayNotFound: "Sunny couldn't find the screen to record."
            case .nothingRecorded: "The recording didn't capture any frames."
            }
        }
    }

    /// Frames per second captured. The GIF samples this down to `GIFEncoder.fps`.
    static let captureFPS: Int32 = 30

    private var stream: SCStream?
    private var writer: MovieWriter?

    /// Starts recording `selection`. Sunny's own windows (the region outline included)
    /// are left out of the recording.
    func start(_ selection: RegionPicker.Selection, to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayID = selection.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw RecorderError.displayNotFound
        }
        let sunny = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: sunny, exceptingWindows: [])

        // Display-local, top-left origin, in points.
        let screenFrame = selection.screen.frame
        let rect = selection.rect
        let source = CGRect(x: rect.minX - screenFrame.minX, y: screenFrame.maxY - rect.maxY,
                            width: rect.width, height: rect.height)
        let scale = selection.screen.backingScaleFactor
        // H.264 wants even dimensions.
        let width = Int(rect.width * scale) / 2 * 2, height = Int(rect.height * scale) / 2 * 2

        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.captureFPS)
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 6

        let writer = try MovieWriter(url: url, width: width, height: height)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        try await stream.startCapture()
        self.stream = stream
        self.writer = writer
    }

    /// Stops and finishes the movie. Returns its URL.
    func stop() async throws -> URL {
        guard let stream, let writer else { throw RecorderError.nothingRecorded }
        self.stream = nil
        self.writer = nil
        try? await stream.stopCapture()
        return try await writer.finish()
    }
}

/// Receives frames on a background queue and appends them to an AVAssetWriter.
nonisolated private final class MovieWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "Sunny.MovieWriter")
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let url: URL
    private var started = false
    private var frames = 0

    init(url: URL, width: Int, height: Int) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            // High bitrate: screen text stays crisp and still frames stay identical,
            // so the GIF encoder can merge them.
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(width * height * 12, 4_000_000),
                AVVideoMaxKeyFrameIntervalKey: 30,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, Self.isCompleteFrame(sampleBuffer) else { return }
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            started = true
        }
        if input.isReadyForMoreMediaData, input.append(sampleBuffer) { frames += 1 }
    }

    /// ScreenCaptureKit also sends idle/blank status buffers with no image.
    private static func isCompleteFrame(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    func finish() async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            queue.async { [self] in
                guard started, frames > 0 else {
                    writer.cancelWriting()
                    continuation.resume(throwing: ScreenRecorder.RecorderError.nothingRecorded)
                    return
                }
                input.markAsFinished()
                // Nothing on screen changing means no new frames, so end the movie at
                // the moment Stop was pressed rather than at the last change. (Frame
                // timestamps come from the host clock.)
                writer.endSession(atSourceTime: CMClockGetTime(CMClockGetHostTimeClock()))
                writer.finishWriting { [self] in
                    if writer.status == .completed {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(throwing: writer.error ?? ScreenRecorder.RecorderError.nothingRecorded)
                    }
                }
            }
        }
    }
}
