import CommonCrypto
import CoreMedia
import Foundation

/// One Cast Streaming RTP stream (video or audio) over a shared `CastTransport`: encrypts
/// each encoded frame, splits it into Cast RTP packets and sends them; sends RTCP sender
/// reports so the TV can schedule playout; resends packets the TV reports lost.
///
/// The TV only plays frames in order, so a frame whose packets never arrive stalls it
/// for good: every sent frame is kept until the TV acknowledges it.
///
/// Wire format from Chromium's Open Screen (no public spec):
/// cast/streaming/rtp_packetizer.cc, frame_crypto.cc, sender_report_builder.cc,
/// rtcp_common.h, compound_rtcp_parser.cc.
final class CastRtpSender {
    /// Called on the transport's queue when the TV asks for a key frame (RTCP PLI).
    var onKeyFrameRequest: (() -> Void)?
    /// Called on the transport's queue, once, when the TV has made no progress for a while
    /// and can't be recovered by resending: the session should be restarted.
    var onStuck: ((String) -> Void)?

    private struct SentFrame {
        let packets: [Data]
        let isKeyFrame: Bool
        let bytes: Int
        let firstSent: Double            // host seconds
        var lastSent: [Double]       // host seconds, per packet: throttles resends
        var resends: [Int]           // per packet, for diagnostics
        var lastRequested: [Int] = []
    }

    private let name: String         // "video" / "audio", for the log
    private let urgent: Bool         // audio: small and latency-critical, so it goes ahead of video
    private let keys: MirroringOffer.Keys
    private let timebase: Double
    private let transport: CastTransport
    private var queue: DispatchQueue { transport.queue }
    private let log: (String) -> Void

    // RTP state
    private var nextFrameId: UInt32 = 0
    private var sequenceNumber = UInt16.random(in: .min ... .max)
    private let rtpBase = UInt32.random(in: .min ... .max)
    private var packetCount: UInt32 = 0
    private var octetCount: UInt32 = 0

    // Frames not yet acknowledged by the TV, by frame ID
    private var history: [UInt32: SentFrame] = [:]
    private var ackedThrough: UInt32?            // the TV has every frame up to and including this
    private var lastAckProgress = CastTransport.hostNow()
    private var reportedStuck = false
    private var loggedWaiting = false
    private var resendBudget = 0                 // bytes we may still resend in this 250 ms window
    private let maxHistory: Int
    private var historyBytes = 0
    /// The broadcast extension has ~50 MB in all; at 20 Mbps, 600 frames would be ~25 MB.
    private static let maxHistoryBytes = 12_000_000
    private let resendBytesPerTick: Int
    private static let resendInterval = 0.04     // don't resend the same packet more often than this
    private static let stuckAfter = 3.0          // seconds without ACK progress → give up
    private static let reportWaitingAfter = 1.0  // seconds without ACK progress → log what the TV is waiting for
    private static let allPacketsLost: UInt16 = 0xFFFF
    private static let lastPacket: UInt16 = 0xFFFE

    private var reportTimer: DispatchSourceTimer?

    // Diagnostics, logged every 5 s
    private var statsStart = CastTransport.hostNow()
    private var framesSent = 0
    private var keyFramesSent = 0
    private var bytesSent = 0
    private var feedbackReceived = 0
    private var lossReports = 0
    private var packetsResent = 0
    private var resendsSkipped = 0               // over the resend budget
    private var unrecoverable = 0
    private var keyFrameRequests = 0
    // Running totals, for congestion control (see `congestion()`)
    private var totalPackets = 0
    private var totalResent = 0
    private var totalBytes = 0

    private static let maxPacketSize = 1400            // well under a Wi-Fi/Ethernet MTU
    private static let headerSize = 12 + 7             // RTP header + Cast header
    private static let maxPayload = maxPacketSize - headerSize

    /// `maxBitrate` sizes the resend budget; `maxHistory` is in frames (a few seconds' worth).
    init(name: String, transport: CastTransport, keys: MirroringOffer.Keys, timebase: Int,
         maxBitrate: Int, maxHistory: Int, urgent: Bool, log: @escaping (String) -> Void) {
        self.name = name
        self.urgent = urgent
        self.transport = transport
        self.keys = keys
        self.timebase = Double(timebase)
        self.maxHistory = maxHistory
        self.resendBytesPerTick = max(maxBitrate * 3 / 2 / 8 / 4, 32_000)   // 1.5x the stream's bitrate (tick = 250 ms)
        self.log = log

        transport.queue.async { [weak self] in
            guard let self else { return }
            transport.register(ssrc: keys.ssrc) { [weak self] packet in self?.handleFeedback(packet) }
            let timer = DispatchSource.makeTimerSource(queue: transport.queue)
            timer.schedule(deadline: .now() + 0.05, repeating: 0.25)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.reportTimer = timer
        }
    }

    func stop() {
        queue.sync {
            reportTimer?.cancel()
            reportTimer = nil
            history.removeAll()
            historyBytes = 0
        }
    }

    // MARK: - Frames

    /// Thread-safe. `pts` is in host time (as ReplayKit stamps buffers).
    func send(_ data: Data, isKeyFrame: Bool, pts: CMTime) {
        queue.async { self.sendFrame(data, isKeyFrame: isKeyFrame, pts: pts) }
    }

    private func sendFrame(_ data: Data, isKeyFrame: Bool, pts: CMTime) {
        guard transport.isReady else { return }
        let frameId = nextFrameId
        nextFrameId &+= 1
        // Key frames reference themselves; delta frames the one before.
        let referencedId = isKeyFrame ? frameId : frameId &- 1

        guard let payload = encrypt(data, frameId: frameId) else {
            return log("RTP \(name): encryption failed")
        }
        let rtpTimestamp = rtpTime(atHostSeconds: pts.seconds)
        let count = max(1, (payload.count + Self.maxPayload - 1) / Self.maxPayload)
        guard count <= Int(UInt16.max) else { return log("RTP \(name): frame too large") }

        var packets: [Data] = []
        packets.reserveCapacity(count)
        for packetId in 0..<count {
            var packet = Data(capacity: Self.maxPacketSize)
            // RTP header
            packet.append(0x80)                                         // version 2
            packet.append((packetId == count - 1 ? 0x80 : 0) | (keys.payloadType & 0x7F))   // marker on last packet
            packet.appendBE(sequenceNumber)
            sequenceNumber &+= 1
            packet.appendBE(rtpTimestamp)
            packet.appendBE(keys.ssrc)
            // Cast header
            packet.append((isKeyFrame ? 0x80 : 0) | 0x40)              // key frame | has reference frame ID
            packet.append(UInt8(truncatingIfNeeded: frameId))
            packet.appendBE(UInt16(packetId))
            packet.appendBE(UInt16(count - 1))                           // max packet ID
            packet.append(UInt8(truncatingIfNeeded: referencedId))
            // Payload
            let start = packetId * Self.maxPayload
            let end = min(start + Self.maxPayload, payload.count)
            packet.append(contentsOf: payload[start..<end])
            packets.append(packet)
            packetCount &+= 1
            octetCount &+= UInt32(end - start)
        }

        transport.send(packets, urgent: urgent)
        let now = CastTransport.hostNow()
        totalPackets += count
        totalBytes += payload.count
        history[frameId] = SentFrame(packets: packets, isKeyFrame: isKeyFrame, bytes: payload.count, firstSent: now,
                                     lastSent: Array(repeating: now, count: count),
                                     resends: Array(repeating: 0, count: count))
        historyBytes += payload.count
        trimHistory()

        framesSent += 1
        if isKeyFrame { keyFramesSent += 1 }
        bytesSent += payload.count
        if frameId == 0 { log("RTP \(name): first frame sent (\(payload.count) bytes, \(count) packets)") }
    }

    /// Bounds memory if the TV stops acknowledging (it then can't recover anyway; see `checkStuck`).
    private func trimHistory() {
        while history.count > maxHistory || historyBytes > Self.maxHistoryBytes, let oldest = history.keys.min() {
            if let frame = history.removeValue(forKey: oldest) { historyBytes -= frame.bytes }
        }
    }

    /// AES-128-CTR over the whole frame; the nonce is the IV mask XOR the frame ID (big-endian, bytes 8–11).
    private func encrypt(_ data: Data, frameId: UInt32) -> [UInt8]? {
        var nonce = [UInt8](repeating: 0, count: 16)
        nonce[8] = UInt8(truncatingIfNeeded: frameId >> 24)
        nonce[9] = UInt8(truncatingIfNeeded: frameId >> 16)
        nonce[10] = UInt8(truncatingIfNeeded: frameId >> 8)
        nonce[11] = UInt8(truncatingIfNeeded: frameId)
        for i in 0..<16 { nonce[i] ^= keys.aesIvMask[i] }

        var cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                      CCPadding(ccNoPadding), nonce, keys.aesKey, keys.aesKey.count,
                                      nil, 0, 0, CCModeOptions(0), &cryptor) == kCCSuccess,
              let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }

        let count = data.count
        var output = [UInt8](repeating: 0, count: count)
        var moved = 0
        let status = data.withUnsafeBytes { input in
            CCCryptorUpdate(cryptor, input.baseAddress, count, &output, count, &moved)
        }
        guard status == kCCSuccess, moved == count else { return nil }
        return output
    }

    // MARK: - Feedback from the TV

    /// One RTCP payload-specific feedback packet (PT 206) about this stream.
    private func handleFeedback(_ bytes: [UInt8]) {
        let format = bytes[0] & 0x1F
        if format == 15, bytes.count >= 20, bytes[12..<16].elementsEqual("CAST".utf8) {
            // Cast feedback: "CAST", checkpoint frame ID, loss field count, target delay (16 bits),
            // then loss fields of 4 bytes: frame ID, packet ID (16 bits), bitmask.
            feedbackReceived += 1
            handleAck(bytes[16])
            let lossFields = Int(bytes[17])
            if lossFields > 0 { lossReports += 1 }
            var field = 20
            for _ in 0..<lossFields {
                guard field + 4 <= bytes.count else { break }
                handleLoss(frame: bytes[field],
                           packetId: UInt16(bytes[field + 1]) << 8 | UInt16(bytes[field + 2]),
                           bitmask: bytes[field + 3])
                field += 4
            }
        } else if format == 1 {
            // Picture Loss Indication: the TV wants a fresh key frame.
            keyFrameRequests += 1
            onKeyFrameRequest?()
        }
    }

    /// Expands an 8-bit frame ID from the TV to the full ID. Everything the TV talks about is at
    /// or after its checkpoint, so count forward from there (not back from the newest frame sent,
    /// which may be hundreds of frames ahead when the TV is stuck).
    private func expandFrameId(_ low: UInt8) -> (id: UInt32, ahead: UInt32)? {
        guard let latest = nextFrameId.checkedPrevious else { return nil }
        let base = ackedThrough ?? 0
        let ahead = UInt32(low &- UInt8(truncatingIfNeeded: base))
        let id = base &+ ahead
        return id <= latest ? (id, ahead) : nil
    }

    private func handleAck(_ checkpoint: UInt8) {
        // A checkpoint far "ahead" is really a stale (reordered) one from behind; ignore it.
        guard let expanded = expandFrameId(checkpoint), expanded.ahead < 128 else { return }
        let frameId = expanded.id
        if ackedThrough.map({ frameId > $0 }) ?? true {
            ackedThrough = frameId
            lastAckProgress = CastTransport.hostNow()
            loggedWaiting = false
            history = history.filter { $0.key > frameId }
            historyBytes = history.values.reduce(0) { $0 + $1.bytes }
        }
    }

    /// One loss field: `packetId` (or all packets, 0xFFFF; or the last one, 0xFFFE) of a frame,
    /// plus a bitmask of the 8 packets after it.
    private func handleLoss(frame low: UInt8, packetId: UInt16, bitmask: UInt8) {
        guard let frameId = expandFrameId(low)?.id else { return }
        guard var frame = history[frameId] else {
            unrecoverable += 1   // already trimmed from history
            return
        }
        var wanted: [Int]
        if packetId == Self.allPacketsLost {
            wanted = Array(frame.packets.indices)
        } else if packetId == Self.lastPacket {
            wanted = [frame.packets.count - 1]
        } else {
            wanted = [Int(packetId)]
            for bit in 0..<8 where bitmask & (1 << bit) != 0 { wanted.append(Int(packetId) + bit + 1) }
        }
        frame.lastRequested = wanted
        let now = CastTransport.hostNow()
        var resend: [Data] = []
        for index in wanted where index < frame.packets.count && now - frame.lastSent[index] >= Self.resendInterval {
            // Loss fields arrive oldest frame first, so the budget goes to the frame the TV is waiting on.
            guard resendBudget >= frame.packets[index].count else {
                resendsSkipped += 1
                continue
            }
            resendBudget -= frame.packets[index].count
            resend.append(frame.packets[index])
            frame.lastSent[index] = now
            frame.resends[index] += 1
        }
        history[frameId] = frame
        guard !resend.isEmpty else { return }
        packetsResent += resend.count
        totalResent += resend.count
        transport.send(resend, urgent: true)
    }

    private func checkStuck() {
        guard !reportedStuck, let acked = ackedThrough, let latest = nextFrameId.checkedPrevious,
              latest > acked else { return }
        let stalled = CastTransport.hostNow() - lastAckProgress
        let missing = acked &+ 1

        // (Forcing a key frame here backfired: on a struggling link its ~100-packet burst lost its
        // tail too and became the next stall. The TV sends a PLI itself if it wants one.)
        if stalled > Self.reportWaitingAfter, !loggedWaiting {
            loggedWaiting = true
            log("RTP \(name): TV waiting \(String(format: "%.1f", stalled)) s for frame \(missing); \(describe(missing))")
        }
        guard stalled > Self.stuckAfter else { return }
        reportedStuck = true
        let reason = history[missing] == nil
            ? "TV stuck waiting for \(name) frame \(missing), which is no longer kept"
            : "TV stuck waiting for \(name) frame \(missing) despite resends (\(describe(missing)))"
        log("RTP \(name): \(reason)")
        onStuck?(reason)
    }

    /// Diagnostics: what a frame is, what the TV last asked for, and how often we resent it.
    private func describe(_ frameId: UInt32) -> String {
        guard let frame = history[frameId] else { return "not kept" }
        let asked = frame.lastRequested.prefix(12).map { String($0) }.joined(separator: ",")
        let resent = frame.lastRequested.prefix(12)
            .map { $0 < frame.resends.count ? String(frame.resends[$0]) : "n/a" }.joined(separator: ",")
        return "\(frame.isKeyFrame ? "key" : "delta"), \(frame.bytes / 1024) KB in \(frame.packets.count) packets, " +
            "TV asks for [\(asked)] (resent [\(resent)] times), send errors so far \(transport.sendErrors)"
    }

    // MARK: - Congestion signals

    struct Congestion {
        let packetsSent: Int          // running total
        let packetsResent: Int        // running total
        let bytesSent: Int            // running total of new frame data (no resends)
        let oldestUnackedAge: Double  // seconds the TV has been missing the oldest frame it hasn't confirmed
    }

    /// Thread-safe snapshot for the bitrate controller.
    func congestion() -> Congestion {
        queue.sync {
            let oldest = history.values.map(\.firstSent).min()
            return Congestion(packetsSent: totalPackets, packetsResent: totalResent, bytesSent: totalBytes,
                              oldestUnackedAge: oldest.map { CastTransport.hostNow() - $0 } ?? 0)
        }
    }

    // MARK: - RTCP out

    private func tick() {
        guard transport.isReady else { return }
        resendBudget = resendBytesPerTick
        sendSenderReport()
        checkStuck()
        let now = CastTransport.hostNow()
        if now - statsStart >= 5 { logStats(over: now - statsStart) }
    }

    /// RTCP Sender Report (RFC 3550, no report blocks): maps an NTP time to an RTP timestamp.
    private func sendSenderReport() {
        let now = CastTransport.hostNow()
        let ntp = transport.clock.ntp(atHostSeconds: now)
        var packet = Data(capacity: 28)
        packet.append(0x80)                                  // version 2, no report blocks
        packet.append(200)                                   // SR
        packet.appendBE(UInt16(6))                           // length in 32-bit words - 1
        packet.appendBE(keys.ssrc)
        packet.appendBE(UInt32(truncatingIfNeeded: Int64(ntp)))
        packet.appendBE(UInt32(truncatingIfNeeded: Int64((ntp - ntp.rounded(.down)) * 4_294_967_296)))
        packet.appendBE(rtpTime(atHostSeconds: now))
        packet.appendBE(packetCount)
        packet.appendBE(octetCount)
        transport.send([packet], urgent: true)
    }

    /// RTP time for a host time, on the transport's shared clock (so audio and video line up).
    private func rtpTime(atHostSeconds seconds: Double) -> UInt32 {
        let ticks = Int64(((seconds - transport.clock.hostBase) * timebase).rounded())
        return rtpBase &+ UInt32(truncatingIfNeeded: ticks)
    }

    private func logStats(over seconds: Double) {
        let kbps = Double(bytesSent) * 8 / seconds / 1000
        let acked = ackedThrough.map { "\($0)" } ?? "none"
        let sent = nextFrameId.checkedPrevious.map { "\($0)" } ?? "none"
        log(String(format: "RTP %@: %ld frames (%ld key) at %.0f kbps, acked %@/%@; TV: %ld acks, %ld loss reports → %ld packets resent (%ld over budget), %ld unrecoverable, %ld key-frame requests, %ld send errors",
                   name, framesSent, keyFramesSent, kbps, acked, sent, feedbackReceived, lossReports,
                   packetsResent, resendsSkipped, unrecoverable, keyFrameRequests, transport.sendErrors))
        statsStart = CastTransport.hostNow()
        framesSent = 0
        keyFramesSent = 0
        bytesSent = 0
        feedbackReceived = 0
        lossReports = 0
        packetsResent = 0
        resendsSkipped = 0
        unrecoverable = 0
        keyFrameRequests = 0
    }
}

private extension UInt32 {
    /// The frame ID before this one, or nil if nothing was sent yet.
    var checkedPrevious: UInt32? { self == 0 ? nil : self - 1 }
}

private extension Data {
    mutating func appendBE(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBE(_ value: UInt32) {
        append(UInt8(value >> 24))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
