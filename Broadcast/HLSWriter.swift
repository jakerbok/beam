import AVFoundation
import UniformTypeIdentifiers

/// Encodes screen frames to H.264 (hardware) and cuts them into fragmented-MP4
/// HLS segments of ~1 s, delivered to the SegmentStore.
final class HLSWriter: NSObject, AVAssetWriterDelegate {
    private let store: SegmentStore
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "beam.hls")

    private var writer: AVAssetWriter?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var lastAppendHostTime = CMTime.invalid
    private var repeatTimer: DispatchSourceTimer?
    private var failed = false

    private let minFrameGap = CMTime(value: 1, timescale: 32)   // cap at ~30 fps
    private let repeatAfter = CMTime(value: 1, timescale: 5)     // static screen: repeat frame every 200 ms

    init(store: SegmentStore, log: @escaping (String) -> Void) {
        self.store = store
        self.log = log
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        queue.sync { self.append(pixelBuffer, at: pts) }
    }

    func stop() {
        queue.sync {
            repeatTimer?.cancel()
            repeatTimer = nil
            lastPixelBuffer = nil
            guard let writer, writer.status == .writing else { return }
            writer.inputs.forEach { $0.markAsFinished() }
            writer.finishWriting {}
        }
    }

    // MARK: - Private (on `queue`)

    private func append(_ pixelBuffer: CVPixelBuffer, at pts: CMTime) {
        guard !failed else { return }
        if writer == nil { start(at: pts) }
        lastPixelBuffer = pixelBuffer
        guard let writer, let adaptor, writer.status == .writing else { return }

        // Drop frames that come too fast, and never go backwards in time.
        if lastPTS.isValid, CMTimeCompare(CMTimeSubtract(pts, lastPTS), minFrameGap) < 0 { return }
        guard adaptor.assetWriterInput.isReadyForMoreMediaData else { return }

        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastPTS = pts
            lastAppendHostTime = CMClockGetTime(CMClockGetHostTimeClock())
        } else {
            failed = true
            log("Encoder failed: \(writer.error?.localizedDescription ?? "unknown")")
        }
    }

    /// ReplayKit only sends frames when the screen changes. Keep the stream
    /// flowing on a static screen by re-sending the last frame.
    private func repeatLastFrameIfIdle() {
        guard let pixelBuffer = lastPixelBuffer, lastPTS.isValid, lastAppendHostTime.isValid else { return }
        let idle = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), lastAppendHostTime)
        guard CMTimeCompare(idle, repeatAfter) >= 0 else { return }
        append(pixelBuffer, at: CMTimeAdd(lastPTS, idle))
    }

    private func start(at pts: CMTime) {
        let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.initialSegmentStartTime = pts
        writer.delegate = self

        // 1280x720 landscape canvas; the portrait screen is fitted inside with black bars.
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1280,
            AVVideoHeightKey: 720,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalDurationKey: 1,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { failed = true; return log("Encoder: can't add video input") }
        writer.add(input)

        guard writer.startWriting() else {
            failed = true
            return log("Encoder failed to start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: pts)
        self.writer = writer
        self.adaptor = adaptor
        log("Encoder started (1280x720 H.264)")

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.repeatLastFrameIfIdle() }
        timer.resume()
        repeatTimer = timer
    }

    // MARK: - AVAssetWriterDelegate

    func assetWriter(_ writer: AVAssetWriter,
                     didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        switch segmentType {
        case .initialization:
            store.setInitSegment(segmentData)
        case .separable:
            let duration = segmentReport?.trackReports.first?.duration.seconds ?? 1
            store.addSegment(segmentData, duration: duration.isFinite ? duration : 1)
        @unknown default:
            break
        }
    }
}
