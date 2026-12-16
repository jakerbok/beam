import AVFoundation
import CoreMedia
import ImageIO
import Network
import ReplayKit

/// Low-latency mirroring over Cast Streaming (the protocol behind Chrome's tab casting):
/// screen frames → upright 1920x1080 → hardware H.264, and app audio → 48 kHz AAC, sent as
/// encrypted RTP over one UDP socket to the Chromecast's built-in mirroring receiver.
final class CastStreamer {
    /// Ceiling (and what the OFFER announces). A limit test reached 20 Mbps (17.8 Mbps sent) with no
    /// loss, but Wi-Fi varies and above ~10 Mbps 1080p60 barely looks better; 12 keeps headroom.
    /// Sessions start below it and the controller adapts between `minBitrate` and this.
    static let bitrate = 12_000_000
    static let startBitrate = 8_000_000
    static let minBitrate = 1_000_000
    static let audioBitrate = 128_000
    static let targetDelayMs = 400

    /// Called on main when the session can't recover (the TV is stuck): restart it.
    var onStuck: ((String) -> Void)?

    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "beam.cs")
    private let frames = FrameProcessor()
    private let resampler = AudioResampler()

    // Session
    private var videoKeys: MirroringOffer.Keys?
    private var audioKeys: MirroringOffer.Keys?
    private var transport: CastTransport?
    private var videoSender: CastRtpSender?
    private var audioSender: CastRtpSender?
    private var encoder: H264Encoder?
    private var audioEncoder: AACEncoder?
    private var repeatTimer: DispatchSourceTimer?
    private var forceKeyFrame = false

    // Video timeline
    private var lastFrame: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var lastHostTime = CMTime.invalid
    /// Cap at 60 fps. Sending every screen frame keeps a movie's cadence (24 fps on a 60 Hz screen)
    /// intact; halving to 30 fps made some movie frames last twice as long as others (judder).
    /// The 13 ms floor leaves room for jitter in ReplayKit's 16.7 ms frame timing.
    private let minFrameGap = CMTime(value: 1, timescale: 75)
    private let repeatAfter = CMTime(value: 1, timescale: 2)    // static screen: re-send every 500 ms

    // Bitrate control: back off when the link struggles, creep back up when it's clean
    private var currentBitrate = CastStreamer.startBitrate
    private var lastAdapt = CastStreamer.hostNow()
    private var lastDecrease = 0.0
    private var cleanSince = CastStreamer.hostNow()
    private var lastCongestion: CastRtpSender.Congestion?
    private static let lossToBackOff = 0.02        // >2% of video packets resent in a second
    /// ms of packets waiting on the phone. Above one key frame's worth (a few hundred packets,
    /// ~250 ms at the pacer's ~28 Mbps even near the ceiling), so a single key frame doesn't count.
    private static let backlogToBackOff = 300
    private static let waitToBackOff = 0.4         // s the TV has been missing a frame (its whole buffer)…
    private var waitingStreak = 0                  // …for this many checks in a row (alone it can be slow acks)
    private static let cleanToIncrease = 5.0       // s without trouble before stepping up…
    /// …while actually sending at least this share of the target. A still screen sends almost
    /// nothing, which proves nothing about the link, so it mustn't ramp the bitrate to the ceiling.
    private static let usedToIncrease = 0.5
    private var cleanBytes = 0                     // video bytes sent since `cleanSince`

    // Audio timeline: continuous from the first app-audio buffer; gaps are filled with silence
    private var nextAudioPTS = CMTime.invalid
    private var loggedAudio = false
    private static let audioSlack = 0.05          // seconds a buffer may be off before we fill or drop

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
    // Audio diagnostics
    private var audioBuffersIn = 0
    private var audioBuffersDropped = 0 // too far ahead of real time
    private var silenceFilled = 0.0     // seconds
    private var audioFramesOut = 0

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    /// New encryption keys and SSRCs for a session; send the result to the TV.
    func makeOffer(withAudio: Bool) -> MirroringOffer {
        let video = MirroringOffer.randomVideoKeys()
        let audio = withAudio ? MirroringOffer.randomAudioKeys() : nil
        queue.sync {
            videoKeys = video
            audioKeys = audio
        }
        return MirroringOffer.lowLatency(video: video, audio: audio, maxBitRate: Self.bitrate,
                                         audioBitRate: Self.audioBitrate, targetDelayMs: Self.targetDelayMs)
    }

    /// The TV accepted the OFFER: start encoding and sending the streams it accepted.
    func start(host: NWEndpoint.Host, port: UInt16, acceptedStreams: [Int]) {
        queue.sync {
            guard let videoKeys, transport == nil else { return }
            let transport = CastTransport(host: host, port: port, log: log)
            self.transport = transport

            // Stream indexes are as in MirroringOffer.lowLatency: audio 0 and video 1, or video 0 alone.
            let audioAccepted = audioKeys != nil && acceptedStreams.contains(0)
            let videoIndex = audioKeys != nil ? 1 : 0
            if !acceptedStreams.contains(videoIndex) { log("Low-latency: TV did not accept the video stream?") }
            log("Low-latency: streaming to \(host):\(port), video\(audioAccepted ? " + audio" : audioKeys != nil ? " (TV declined audio)" : "")")

            let videoSender = CastRtpSender(name: "video", transport: transport, keys: videoKeys, timebase: 90_000,
                                            maxBitrate: Self.bitrate, maxHistory: 600, urgent: false, log: log)   // 10 s at 60 fps
            videoSender.onKeyFrameRequest = { [weak self] in
                self?.queue.async { self?.forceKeyFrame = true }
            }
            videoSender.onStuck = { [weak self] reason in
                DispatchQueue.main.async { self?.onStuck?(reason) }
            }
            self.videoSender = videoSender
            encoder = H264Encoder(
                width: FrameProcessor.width, height: FrameProcessor.height, bitrate: Self.startBitrate,
                onFrame: { [weak videoSender] frame in
                    videoSender?.send(frame.data, isKeyFrame: frame.isKeyFrame, pts: frame.pts)
                },
                onError: { [weak self] message in self?.log("Encoder: \(message)") })

            if audioAccepted, let audioKeys {
                let audioSender = CastRtpSender(name: "audio", transport: transport, keys: audioKeys, timebase: 48_000,
                                                maxBitrate: Self.audioBitrate, maxHistory: 500, urgent: true, log: log)
                audioSender.onStuck = { [weak self] reason in
                    DispatchQueue.main.async { self?.onStuck?(reason) }
                }
                self.audioSender = audioSender
                audioEncoder = AACEncoder(inputFormat: resampler.outputFormat, bitrate: Self.audioBitrate,
                                          onError: { [weak self] message in self?.log("Audio: \(message)") })
                // Start the audio track now (silence until the app plays something): the TV may
                // wait for audio before it plays anything.
                nextAudioPTS = CMClockGetTime(CMClockGetHostTimeClock())
            }

            currentBitrate = Self.startBitrate
            lastCongestion = nil
            cleanSince = Self.hostNow()
            cleanBytes = 0

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
            timer.setEventHandler { [weak self] in self?.tick() }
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
            audioEncoder = nil
            videoSender?.stop()
            videoSender = nil
            audioSender?.stop()
            audioSender = nil
            transport?.stop()
            transport = nil
            videoKeys = nil
            audioKeys = nil
            lastFrame = nil
            lastPTS = .invalid
            lastHostTime = .invalid
            nextAudioPTS = .invalid
            loggedAudio = false
            lastInHost = nil
            lastEncodedPTS = nil
            forceKeyFrame = false
        }
    }

    // MARK: - Video (called on ReplayKit's thread)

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

    // MARK: - Audio (called on ReplayKit's thread)

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        queue.sync {
            guard audioEncoder != nil else { return }   // not streaming audio
            audioBuffersIn += 1
            guard let converted = resampler.convert(sampleBuffer), nextAudioPTS.isValid else { return }
            if !loggedAudio {
                loggedAudio = true
                log("Audio: receiving app sound")
            }
            // Keep the audio timeline within ±50 ms of real time so it stays in sync with the video.
            let gap = CMTimeGetSeconds(CMTimeSubtract(pts, nextAudioPTS))
            if gap > Self.audioSlack { appendSilence(until: pts) }
            if gap < -Self.audioSlack {
                audioBuffersDropped += 1
                return
            }
            appendPCM(converted)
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

    private func appendPCM(_ buffer: AVAudioPCMBuffer) {
        guard let audioEncoder, let audioSender else { return }
        for frame in audioEncoder.append(buffer, pts: nextAudioPTS) {
            audioSender.send(frame.data, isKeyFrame: true, pts: frame.pts)   // every audio frame is independent
            audioFramesOut += 1
        }
        nextAudioPTS = CMTimeAdd(nextAudioPTS, CMTime(value: CMTimeValue(buffer.frameLength),
                                                      timescale: CMTimeScale(AudioResampler.sampleRate)))
    }

    private func appendSilence(until end: CMTime) {
        var remaining = CMTimeGetSeconds(CMTimeSubtract(end, nextAudioPTS))
        silenceFilled += max(remaining, 0)
        while remaining > 0.001 {
            let chunk = min(remaining, 0.1)
            guard let silence = resampler.silence(frames: AVAudioFrameCount(chunk * AudioResampler.sampleRate)) else { return }
            appendPCM(silence)
            remaining -= chunk
        }
    }

    /// Every 100 ms: re-send the last frame on a static screen, keep audio flowing when nothing
    /// plays (the receiver expects a continuous audio track), and log stats every 5 s.
    private func tick() {
        if Self.hostNow() - statsStart >= 5 { logStats() }
        if Self.hostNow() - lastAdapt >= 1 { adaptBitrate() }

        if nextAudioPTS.isValid {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if CMTimeGetSeconds(CMTimeSubtract(now, nextAudioPTS)) > 0.3 {
                appendSilence(until: CMTimeSubtract(now, CMTime(value: 1, timescale: 10)))
            }
        }

        guard let frame = lastFrame, lastPTS.isValid, lastHostTime.isValid else { return }
        let idle = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), lastHostTime)
        if CMTimeCompare(idle, repeatAfter) >= 0 {
            framesRepeated += 1
            encode(frame, at: CMTimeAdd(lastPTS, idle))
        }
    }

    /// Once a second: cut the bitrate to 70% when the link shows trouble (resends, packets piling
    /// up on the phone, or the TV waiting on a frame), at most once a second; after 5 clean
    /// seconds in which the stream used at least half the target, raise it 15%, up to the ceiling.
    private func adaptBitrate() {
        let now = Self.hostNow()
        lastAdapt = now
        guard let videoSender, let transport, let encoder else { return }
        let congestion = videoSender.congestion()
        let backlog = transport.backlogMilliseconds()
        defer { lastCongestion = congestion }
        guard let previous = lastCongestion else { return }

        let sent = congestion.packetsSent - previous.packetsSent
        let resent = congestion.packetsResent - previous.packetsResent
        cleanBytes += congestion.bytesSent - previous.bytesSent
        let loss = sent > 0 ? Double(resent) / Double(sent) : 0
        // "TV waiting" alone was a false alarm once (acks held up, nothing lost): only trust it
        // if it lasts 2 checks or comes with resends.
        let waiting = congestion.oldestUnackedAge > Self.waitToBackOff
        waitingStreak = waiting ? waitingStreak + 1 : 0
        let trouble = loss > Self.lossToBackOff || backlog > Self.backlogToBackOff
            || (waiting && (waitingStreak >= 2 || resent > 0))
        let why = String(format: "resent %.1f%%, %ld ms queued, TV waiting %.0f ms",
                         loss * 100, backlog, congestion.oldestUnackedAge * 1000)

        if trouble {
            cleanSince = now
            cleanBytes = 0
            guard currentBitrate > Self.minBitrate, now - lastDecrease >= 1 else { return }
            lastDecrease = now
            setBitrate(max(Self.minBitrate, currentBitrate * 7 / 10), encoder, why)
        } else if now - cleanSince >= Self.cleanToIncrease {
            let used = Double(cleanBytes * 8) / (now - cleanSince) / Double(currentBitrate)
            cleanSince = now
            cleanBytes = 0
            guard currentBitrate < Self.bitrate, used >= Self.usedToIncrease else { return }
            setBitrate(min(Self.bitrate, currentBitrate * 115 / 100), encoder,
                       why + String(format: ", using %.0f%%", used * 100))
        }
    }

    private func setBitrate(_ bitrate: Int, _ encoder: H264Encoder, _ why: String) {
        log("Bitrate: \(currentBitrate / 1000) → \(bitrate / 1000) kbps (\(why))")
        currentBitrate = bitrate
        encoder.setBitrate(bitrate)
    }

    private func logStats() {
        log(String(format: "Frames (target %ld kbps): %ld from screen (longest pause %.0f ms, up to %.0f ms old), %ld over 60 fps cap, %ld failed, %ld encoded (%ld repeats, longest gap %.0f ms); handling up to %.1f ms, %ld over 16 ms",
                   currentBitrate / 1000, framesIn, maxInGap * 1000, maxArrivalDelay * 1000, framesTooFast, framesFailed,
                   framesEncoded, framesRepeated, maxEncodedGap * 1000, maxHandling * 1000, slowHandling))
        if audioEncoder != nil {
            log(String(format: "Audio: %ld buffers from app (%ld dropped as early), %.1f s silence filled, %ld AAC frames sent",
                       audioBuffersIn, audioBuffersDropped, silenceFilled, audioFramesOut))
        }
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
        audioBuffersIn = 0
        audioBuffersDropped = 0
        silenceFilled = 0
        audioFramesOut = 0
    }

    private static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
}
