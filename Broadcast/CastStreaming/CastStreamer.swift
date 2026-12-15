import CoreMedia
import ImageIO
import Network
import ReplayKit

/// Low-latency mirroring over Cast Streaming (the protocol behind Chrome's tab casting):
/// screen frames → upright 1920x1080 → hardware H.264 → encrypted RTP over UDP to the
/// Chromecast's built-in mirroring receiver. Video only for now.
final class CastStreamer {
    static let bitrate = 4_000_000
    static let targetDelayMs = 400

    /// Called on main when the session can't recover (the TV is stuck): restart it.
    var onStuck: ((String) -> Void)?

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
    /// Cap at 60 fps. Sending every screen frame keeps a movie's cadence (24 fps on a 60 Hz screen)
    /// intact; halving to 30 fps made some movie frames last twice as long as others (judder).
    /// The 13 ms floor leaves room for jitter in ReplayKit's 16.7 ms frame timing.
    private let minFrameGap = CMTime(value: 1, timescale: 75)
    private let repeatAfter = CMTime(value: 1, timescale: 2)    // static screen: re-send every 500 ms

    // Frame-timing diagnostics (for choppiness), logged every 5 s
    private var statsStart = CastStreamer.hostNow()
    private var framesIn = 0            // delivered by ReplayKit
    private var framesTooFast = 0       // dropped by the 60 fps cap
    private var framesFailed = 0        // rotate/scale failed
    private var framesEncoded = 0
    private var framesRepeated = 0      // static screen
    private var lastInHost: Double?
    private var maxInGap = 0.0          // longest pause between ReplayKit frames
    private var lastEncodedPTS: Double?
    private var maxEncodedGap = 0.0     // longest pause between frames we sent
    private var maxArrivalDelay = 0.0   // how old frames are when ReplayKit hands them to us
    private var maxHandling = 0.0       // how long we hold ReplayKit's thread per frame (incl. waiting for `queue`)
    private var slowHandling = 0        // frames that took over 16 ms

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
            sender.onStuck = { [weak self] reason in
                DispatchQueue.main.async { self?.onStuck?(reason) }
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
            lastInHost = nil
            lastEncodedPTS = nil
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
        let entered = Self.hostNow()
        defer {
            let took = Self.hostNow() - entered
            queue.async {
                self.maxHandling = max(self.maxHandling, took)
                if took > 0.016 { self.slowHandling += 1 }
            }
        }
        queue.sync {
            guard encoder != nil else { return }   // not streaming yet
            let now = Self.hostNow()
            framesIn += 1
            if let lastInHost { maxInGap = max(maxInGap, now - lastInHost) }
            lastInHost = now
            maxArrivalDelay = max(maxArrivalDelay, now - pts.seconds)

            if lastPTS.isValid, CMTimeCompare(CMTimeSubtract(pts, lastPTS), minFrameGap) < 0 {
                framesTooFast += 1
                return
            }
            guard let frame = frames.process(pixelBuffer, orientation: orientation) else {
                framesFailed += 1
                return
            }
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
        framesEncoded += 1
        if let lastEncodedPTS { maxEncodedGap = max(maxEncodedGap, pts.seconds - lastEncodedPTS) }
        lastEncodedPTS = pts.seconds
        lastPTS = pts
        lastHostTime = CMClockGetTime(CMClockGetHostTimeClock())
    }

    private func repeatIfIdle() {
        if Self.hostNow() - statsStart >= 5 { logStats() }
        guard let frame = lastFrame, lastPTS.isValid, lastHostTime.isValid else { return }
        let idle = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), lastHostTime)
        if CMTimeCompare(idle, repeatAfter) >= 0 {
            framesRepeated += 1
            encode(frame, at: CMTimeAdd(lastPTS, idle))
        }
    }

    private func logStats() {
        log(String(format: "Frames: %ld from screen (longest pause %.0f ms, up to %.0f ms old), %ld over 60 fps cap, %ld failed, %ld encoded (%ld repeats, longest gap %.0f ms); handling up to %.1f ms, %ld over 16 ms",
                   framesIn, maxInGap * 1000, maxArrivalDelay * 1000, framesTooFast, framesFailed,
                   framesEncoded, framesRepeated, maxEncodedGap * 1000, maxHandling * 1000, slowHandling))
        statsStart = Self.hostNow()
        framesIn = 0
        framesTooFast = 0
        framesFailed = 0
        framesEncoded = 0
        framesRepeated = 0
        maxInGap = 0
        maxEncodedGap = 0
        maxArrivalDelay = 0
        maxHandling = 0
        slowHandling = 0
    }

    private static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
}
