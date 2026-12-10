import AVFoundation
import ImageIO
import ReplayKit
import UniformTypeIdentifiers

/// Encodes screen frames (H.264, hardware) and app audio (AAC) and cuts them
/// into ~1 s fragmented-MP4 HLS segments, delivered to the SegmentStore.
final class HLSWriter: NSObject, AVAssetWriterDelegate {
    private let store: SegmentStore
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "beam.hls")
    private let frames = FrameProcessor()
    private let audio = AudioResampler()

    private var writer: AVAssetWriter?
    private var videoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var repeatTimer: DispatchSourceTimer?
    private var failed = false

    // Video timeline
    private var lastFrame: CVPixelBuffer?            // last processed 1920x1080 frame
    private var lastVideoPTS = CMTime.invalid
    private var lastVideoHostTime = CMTime.invalid
    private let minFrameGap = CMTime(value: 1, timescale: 32)    // cap at ~30 fps
    private let repeatAfter = CMTime(value: 1, timescale: 5)      // static screen: repeat every 200 ms

    // Audio timeline: continuous from the session start; gaps are filled with silence
    private var nextAudioPTS = CMTime.invalid
    private var loggedAudio = false

    init(store: SegmentStore, log: @escaping (String) -> Void) {
        self.store = store
        self.log = log
    }

    // MARK: - Input (called on ReplayKit's thread)

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var orientation = CGImagePropertyOrientation.up
        if let value = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let parsed = CGImagePropertyOrientation(rawValue: value.uint32Value) {
            orientation = parsed
        }
        queue.sync { self.appendScreen(pixelBuffer, orientation: orientation, at: pts) }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        queue.sync { self.appendAppAudio(sampleBuffer, at: pts) }
    }

    func stop() {
        queue.sync {
            repeatTimer?.cancel()
            repeatTimer = nil
            lastFrame = nil
            guard let writer, writer.status == .writing else { return }
            writer.inputs.forEach { $0.markAsFinished() }
            writer.finishWriting {}
        }
    }

    // MARK: - Video (on `queue`)

    private func appendScreen(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, at pts: CMTime) {
        guard !failed else { return }
        if writer == nil { start(at: pts) }
        // Drop frames that come too fast (before doing any work on them).
        if lastVideoPTS.isValid, CMTimeCompare(CMTimeSubtract(pts, lastVideoPTS), minFrameGap) < 0 { return }
        guard let frame = frames.process(pixelBuffer, orientation: orientation) else { return }
        lastFrame = frame
        appendFrame(frame, at: pts)
    }

    private func appendFrame(_ frame: CVPixelBuffer, at pts: CMTime) {
        guard let writer, let videoAdaptor, writer.status == .writing,
              videoAdaptor.assetWriterInput.isReadyForMoreMediaData else { return }
        if lastVideoPTS.isValid, CMTimeCompare(pts, lastVideoPTS) <= 0 { return }
        if videoAdaptor.append(frame, withPresentationTime: pts) {
            lastVideoPTS = pts
            lastVideoHostTime = CMClockGetTime(CMClockGetHostTimeClock())
        } else {
            fail("video")
        }
    }

    // MARK: - Audio (on `queue`)

    private func appendAppAudio(_ sampleBuffer: CMSampleBuffer, at pts: CMTime) {
        guard !failed, writer != nil, nextAudioPTS.isValid else { return }   // wait for video to start
        guard let converted = audio.convert(sampleBuffer) else { return }
        if !loggedAudio {
            loggedAudio = true
            log("Audio: receiving app sound")
        }
        // Fill a gap before this buffer with silence.
        let gap = CMTimeSubtract(pts, nextAudioPTS)
        if CMTimeGetSeconds(gap) > 0.05 { appendSilence(until: pts) }
        // If we've drifted far ahead of real time, drop this buffer to let it catch up.
        if CMTimeGetSeconds(gap) < -0.5 { return }
        appendAudioBuffer(converted)
    }

    /// Keeps the audio track moving while nothing is playing (otherwise the stream stalls).
    private func fillSilenceIfIdle() {
        guard nextAudioPTS.isValid else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if CMTimeGetSeconds(CMTimeSubtract(now, nextAudioPTS)) > 0.3 {
            appendSilence(until: CMTimeSubtract(now, CMTime(value: 1, timescale: 10)))
        }
    }

    private func appendSilence(until end: CMTime) {
        var remaining = CMTimeGetSeconds(CMTimeSubtract(end, nextAudioPTS))
        while remaining > 0.001 {
            let chunk = min(remaining, 0.1)
            guard let silence = audio.silence(frames: AVAudioFrameCount(chunk * AudioResampler.sampleRate)),
                  appendAudioBuffer(silence) else { return }
            remaining -= chunk
        }
    }

    @discardableResult
    private func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let writer, let audioInput, writer.status == .writing, audioInput.isReadyForMoreMediaData,
              let sampleBuffer = audio.sampleBuffer(from: buffer, at: nextAudioPTS) else { return false }
        guard audioInput.append(sampleBuffer) else {
            fail("audio")
            return false
        }
        nextAudioPTS = CMTimeAdd(nextAudioPTS, CMTime(value: CMTimeValue(buffer.frameLength),
                                                      timescale: CMTimeScale(AudioResampler.sampleRate)))
        return true
    }

    // MARK: - Setup

    private func start(at pts: CMTime) {
        let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.initialSegmentStartTime = pts
        writer.delegate = self

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: FrameProcessor.width,
            AVVideoHeightKey: FrameProcessor.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,   // gentler on Wi-Fi and older Chromecasts
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalDurationKey: 1,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)

        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioResampler.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        audioInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            failed = true
            return log("Encoder: can't add inputs")
        }
        writer.add(videoInput)
        writer.add(audioInput)

        guard writer.startWriting() else {
            failed = true
            return log("Encoder failed to start: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: pts)
        self.writer = writer
        self.videoAdaptor = adaptor
        self.audioInput = audioInput
        nextAudioPTS = CMTimeConvertScale(pts, timescale: CMTimeScale(AudioResampler.sampleRate), method: .roundHalfAwayFromZero)
        log("Encoder started (1920x1080 H.264 + AAC)")

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        repeatTimer = timer
    }

    /// Every 100 ms: re-send the last frame on a static screen, and pad audio with silence.
    private func tick() {
        guard !failed else { return }
        if let frame = lastFrame, lastVideoPTS.isValid, lastVideoHostTime.isValid {
            let idle = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), lastVideoHostTime)
            if CMTimeCompare(idle, repeatAfter) >= 0 {
                appendFrame(frame, at: CMTimeAdd(lastVideoPTS, idle))
            }
        }
        fillSilenceIfIdle()
    }

    private func fail(_ track: String) {
        failed = true
        log("Encoder failed (\(track)): \(writer?.error?.localizedDescription ?? "unknown")")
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
            let video = segmentReport?.trackReports.first { $0.mediaType == .video }
            let duration = (video ?? segmentReport?.trackReports.first)?.duration.seconds ?? 1
            store.addSegment(segmentData, duration: duration.isFinite ? duration : 1)
        @unknown default:
            break
        }
    }
}
