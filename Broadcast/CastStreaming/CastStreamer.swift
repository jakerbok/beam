import CoreMedia
import ImageIO
import Network
import ReplayKit

/// Low-latency mirroring over Cast Streaming (the protocol behind Chrome's tab casting):
/// screen frames → upright 1920x1080 → hardware H.264 → encrypted RTP over UDP to the
/// Chromecast's built-in mirroring receiver. Step 1: video only.
final class CastStreamer {
    static let bitrate = 4_000_000
    static let targetDelayMs = 400

    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "beam.cs")
    private let frames = FrameProcessor()

    private var keys: MirroringOffer.Keys?
    private var encoder: H264Encoder?
    private var sender: CastRtpSender?
    private var repeatTimer: DispatchSourceTimer?
    private var forceKeyFrame = false

    private var lastFrame: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var lastHostTime = CMTime.invalid
    private let minFrameGap = CMTime(value: 1, timescale: 32)   // cap at ~30 fps
    private let repeatAfter = CMTime(value: 1, timescale: 2)    // static screen: re-send every 500 ms

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    /// New encryption keys and SSRC for a session; send the result to the TV.
    func makeOffer() -> MirroringOffer {
        let keys = MirroringOffer.Keys.random(ssrc: 500_001...1_000_000, payloadType: MirroringOffer.h264PayloadType)
        queue.sync { self.keys = keys }
        return MirroringOffer.h264Only(keys, maxBitRate: Self.bitrate, targetDelayMs: Self.targetDelayMs)
    }

    /// The TV accepted the OFFER: start encoding and sending.
    func start(host: NWEndpoint.Host, port: UInt16) {
        queue.sync {
            guard let keys, sender == nil else { return }
            log("Low-latency: streaming to \(host):\(port)")
            let sender = CastRtpSender(host: host, port: port, keys: keys, timebase: 90_000, log: log)
            sender.onKeyFrameRequest = { [weak self] in
                self?.queue.async { self?.forceKeyFrame = true }
            }
            self.sender = sender
            encoder = H264Encoder(
                width: FrameProcessor.width, height: FrameProcessor.height, bitrate: Self.bitrate,
                onFrame: { [weak sender] frame in sender?.send(frame) },
                onError: { [weak self] message in self?.log("Encoder: \(message)") })

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
            timer.setEventHandler { [weak self] in self?.repeatIfIdle() }
            timer.resume()
            repeatTimer = timer
        }
    }

    func stop() {
        queue.sync {
            repeatTimer?.cancel()
            repeatTimer = nil
            encoder?.invalidate()
            encoder = nil
            sender?.stop()
            sender = nil
            keys = nil
            lastFrame = nil
            lastPTS = .invalid
            lastHostTime = .invalid
            forceKeyFrame = false
        }
    }

    /// Called on ReplayKit's thread.
    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var orientation = CGImagePropertyOrientation.up
        if let value = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let parsed = CGImagePropertyOrientation(rawValue: value.uint32Value) {
            orientation = parsed
        }
        queue.sync {
            guard encoder != nil else { return }   // not streaming yet
            if lastPTS.isValid, CMTimeCompare(CMTimeSubtract(pts, lastPTS), minFrameGap) < 0 { return }
            guard let frame = frames.process(pixelBuffer, orientation: orientation) else { return }
            lastFrame = frame
            encode(frame, at: pts)
        }
    }

    // MARK: - On `queue`

    private func encode(_ frame: CVPixelBuffer, at pts: CMTime) {
        guard let encoder else { return }
        if lastPTS.isValid, CMTimeCompare(pts, lastPTS) <= 0 { return }
        encoder.encode(frame, pts: pts, forceKeyFrame: forceKeyFrame)
        forceKeyFrame = false
        lastPTS = pts
        lastHostTime = CMClockGetTime(CMClockGetHostTimeClock())
    }

    private func repeatIfIdle() {
        guard let frame = lastFrame, lastPTS.isValid, lastHostTime.isValid else { return }
        let idle = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), lastHostTime)
        if CMTimeCompare(idle, repeatAfter) >= 0 {
            encode(frame, at: CMTimeAdd(lastPTS, idle))
        }
    }
}
