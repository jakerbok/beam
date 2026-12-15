import CommonCrypto
import CoreMedia
import Network

/// Cast Streaming transport for one RTP stream: encrypts each encoded frame, splits it
/// into Cast RTP packets and sends them over UDP; sends RTCP sender reports so the TV
/// can schedule playout; reads the TV's RTCP feedback and resends packets it reports lost.
///
/// The TV only plays frames in order, so a frame whose packets never arrive stalls it
/// for good: every sent frame is kept until the TV acknowledges it.
///
/// Wire format from Chromium's Open Screen (no public spec):
/// cast/streaming/rtp_packetizer.cc, frame_crypto.cc, sender_report_builder.cc,
/// rtcp_common.h, compound_rtcp_parser.cc.
final class CastRtpSender {
    /// Called (on an arbitrary queue) when the TV asks for a key frame (RTCP PLI).
    var onKeyFrameRequest: (() -> Void)?
    /// Called (on an arbitrary queue, once) when the TV has made no progress for a while
    /// and can't be recovered by resending: the session should be restarted.
    var onStuck: ((String) -> Void)?

    private struct SentFrame {
        let packets: [Data]
        let isKeyFrame: Bool
        let bytes: Int
        var lastSent: [Double]       // host seconds, per packet: throttles resends
        var resends: [Int]           // per packet, for diagnostics
        var lastRequested: [Int] = []
    }

    private let keys: MirroringOffer.Keys
    private let timebase: Double
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "beam.rtp")
    private let log: (String) -> Void

    // RTP state
    private var nextFrameId: UInt32 = 0
    private var sequenceNumber = UInt16.random(in: .min ... .max)
    private let rtpBase = UInt32.random(in: .min ... .max)
    // Clock: RTP timestamps and the NTP times in sender reports both derive from the host clock
    // (ReplayKit stamps frames with host time), so the TV can map one onto the other.
    private let hostBase = CastRtpSender.hostNow()
    private let ntpBase = Date().timeIntervalSince1970 + 2_208_988_800   // NTP epoch is 1900
    private var packetCount: UInt32 = 0
    private var octetCount: UInt32 = 0

    // Frames not yet acknowledged by the TV, by frame ID
    private var history: [UInt32: SentFrame] = [:]
    private var ackedThrough: UInt32?            // the TV has every frame up to and including this
    private var lastAckProgress = CastRtpSender.hostNow()
    private var reportedStuck = false
    private var askedKeyFrameWhileStuck = false
    private var resendBudget = 0                 // bytes we may still resend in this 250 ms window
    private static let maxHistory = 300          // frames (~10 s at 30 fps, a few MB)
    private static let resendInterval = 0.04     // don't resend the same packet more often than this
    private static let stuckAfter = 3.0          // seconds without ACK progress → give up
    private static let keyFrameAfter = 1.0       // seconds without ACK progress → send a key frame the TV can skip to
    private static let resendBytesPerTick = 4_000_000 / 8 / 4   // resends capped at ~4 Mbps (tick = 250 ms)
    private static let allPacketsLost: UInt16 = 0xFFFF
    private static let lastPacket: UInt16 = 0xFFFE

    private var reportTimer: DispatchSourceTimer?
    private var ready = false

    // Diagnostics, logged every 5 s
    private var statsStart = CastRtpSender.hostNow()
    private var framesSent = 0
    private var keyFramesSent = 0
    private var bytesSent = 0
    private var rtcpReceived = 0
    private var feedbackReceived = 0
    private var lossReports = 0
    private var packetsResent = 0
    private var resendsSkipped = 0               // over the resend budget
    private var sendErrors = 0
    private var unrecoverable = 0
    private var keyFrameRequests = 0
    private var everHeardFromTV = false

    private static let maxPacketSize = 1400            // well under a Wi-Fi/Ethernet MTU
    private static let headerSize = 12 + 7             // RTP header + Cast header
    private static let maxPayload = maxPacketSize - headerSize

    init(host: NWEndpoint.Host, port: UInt16, keys: MirroringOffer.Keys, timebase: Int,
         log: @escaping (String) -> Void) {
        self.keys = keys
        self.timebase = Double(timebase)
        self.log = log
        connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready = true
                self.log("RTP: UDP ready")
                self.sendSenderReport()
            case .failed(let error):
                self.log("RTP: UDP failed: \(error)")
            case .waiting(let error):
                self.log("RTP: UDP waiting: \(error)")
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        reportTimer = timer
    }

    func stop() {
        queue.sync {
            reportTimer?.cancel()
            reportTimer = nil
            history.removeAll()
            connection.cancel()
        }
    }

    // MARK: - Frames

    func send(_ frame: H264Encoder.Frame) {
        queue.async { self.sendFrame(frame) }
    }

    private func sendFrame(_ frame: H264Encoder.Frame) {
        guard ready else { return }
        let frameId = nextFrameId
        nextFrameId &+= 1
        // Key frames reference themselves; delta frames the one before.
        let referencedId = frame.isKeyFrame ? frameId : frameId &- 1

        guard let payload = encrypt(frame.data, frameId: frameId) else {
            return log("RTP: encryption failed")
        }
        let rtpTimestamp = rtpTime(atHostSeconds: frame.pts.seconds)
        let count = max(1, (payload.count + Self.maxPayload - 1) / Self.maxPayload)
        guard count <= Int(UInt16.max) else { return log("RTP: frame too large") }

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
            packet.append((frame.isKeyFrame ? 0x80 : 0) | 0x40)        // key frame | has reference frame ID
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

        sendPackets(packets)
        let now = Self.hostNow()
        history[frameId] = SentFrame(packets: packets, isKeyFrame: frame.isKeyFrame, bytes: payload.count,
                                     lastSent: Array(repeating: now, count: count),
                                     resends: Array(repeating: 0, count: count))
        trimHistory()

        framesSent += 1
        if frame.isKeyFrame { keyFramesSent += 1 }
        bytesSent += payload.count
        if frameId == 0 { log("RTP: first frame sent (\(frame.isKeyFrame ? "key" : "delta"), \(payload.count / 1024) KB, \(count) packets)") }
    }

    private func sendPackets(_ packets: [Data]) {
        connection.batch {
            for packet in packets {
                connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.sendErrors += 1 }   // runs on `queue`
                })
            }
        }
    }

    /// Bounds memory if the TV stops acknowledging (it then can't recover anyway; see `checkStuck`).
    private func trimHistory() {
        guard history.count > Self.maxHistory, let latest = nextFrameId.checkedPrevious else { return }
        let oldestKept = latest &- UInt32(Self.maxHistory - 1)
        history = history.filter { $0.key >= oldestKept }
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

    // MARK: - Resending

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
            lastAckProgress = Self.hostNow()
            askedKeyFrameWhileStuck = false
            history = history.filter { $0.key > frameId }
        }
    }

    /// One loss field: `packetId` (or all packets, 0xFFFF) of a frame, plus a bitmask of the 8 packets after it.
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
        let now = Self.hostNow()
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
        sendPackets(resend)
    }

    private func checkStuck() {
        guard !reportedStuck, let acked = ackedThrough, let latest = nextFrameId.checkedPrevious,
              latest > acked else { return }
        let stalled = Self.hostNow() - lastAckProgress
        let missing = acked &+ 1

        if stalled > Self.keyFrameAfter, !askedKeyFrameWhileStuck {
            // The receiver can skip a missing frame once a later key frame is complete.
            askedKeyFrameWhileStuck = true
            log("RTP: TV waiting \(String(format: "%.1f", stalled)) s for frame \(missing); \(describe(missing)); sending a key frame")
            onKeyFrameRequest?()
        }
        guard stalled > Self.stuckAfter else { return }
        reportedStuck = true
        let reason = history[missing] == nil
            ? "TV stuck waiting for frame \(missing), which is no longer kept"
            : "TV stuck waiting for frame \(missing) despite resends (\(describe(missing)))"
        log("RTP: \(reason)")
        onStuck?(reason)
    }

    /// Diagnostics: what a frame is, what the TV last asked for, and how often we resent it.
    private func describe(_ frameId: UInt32) -> String {
        guard let frame = history[frameId] else { return "not kept" }
        let asked = frame.lastRequested.prefix(12).map { String($0) }.joined(separator: ",")
        let resent = frame.lastRequested.prefix(12)
            .map { $0 < frame.resends.count ? String(frame.resends[$0]) : "n/a" }.joined(separator: ",")
        return "\(frame.isKeyFrame ? "key" : "delta"), \(frame.bytes / 1024) KB in \(frame.packets.count) packets, " +
            "TV asks for [\(asked)] (resent [\(resent)] times), send errors so far \(sendErrors)"
    }

    // MARK: - RTCP out

    private func tick() {
        guard ready else { return }
        resendBudget = Self.resendBytesPerTick
        sendSenderReport()
        checkStuck()
        let now = Self.hostNow()
        if now - statsStart >= 5 { logStats(over: now - statsStart) }
    }

    /// RTCP Sender Report (RFC 3550, no report blocks): maps an NTP time to an RTP timestamp.
    private func sendSenderReport() {
        let now = Self.hostNow()
        let ntp = ntpBase + (now - hostBase)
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
        connection.send(content: packet, completion: .idempotent)
    }

    private func rtpTime(atHostSeconds seconds: Double) -> UInt32 {
        let ticks = Int64(((seconds - hostBase) * timebase).rounded())
        return rtpBase &+ UInt32(truncatingIfNeeded: ticks)
    }

    // MARK: - RTCP in

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data { self.handleRtcp([UInt8](data)) }
            if error == nil { self.receive() }
        }
    }

    /// Walks a compound RTCP packet from the TV.
    private func handleRtcp(_ bytes: [UInt8]) {
        if !everHeardFromTV {
            everHeardFromTV = true
            log("RTP: first RTCP packet from the TV")
        }
        var offset = 0
        while offset + 4 <= bytes.count {
            let format = bytes[offset] & 0x1F
            let type = bytes[offset + 1]
            let size = ((Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])) + 1) * 4
            guard offset + size <= bytes.count else { break }
            rtcpReceived += 1

            if type == 206, format == 15, size >= 20,
               bytes[(offset + 12)..<(offset + 16)].elementsEqual("CAST".utf8) {
                // Cast feedback: "CAST", checkpoint frame ID, loss field count, target delay (16 bits),
                // then loss fields of 4 bytes: frame ID, packet ID (16 bits), bitmask.
                feedbackReceived += 1
                handleAck(bytes[offset + 16])
                let lossFields = Int(bytes[offset + 17])
                if lossFields > 0 { lossReports += 1 }
                var field = offset + 20
                for _ in 0..<lossFields {
                    guard field + 4 <= offset + size else { break }
                    handleLoss(frame: bytes[field],
                               packetId: UInt16(bytes[field + 1]) << 8 | UInt16(bytes[field + 2]),
                               bitmask: bytes[field + 3])
                    field += 4
                }
            } else if type == 206, format == 1 {
                // Picture Loss Indication: the TV wants a fresh key frame.
                keyFrameRequests += 1
                onKeyFrameRequest?()
            }
            offset += size
        }
    }

    private func logStats(over seconds: Double) {
        let kbps = Double(bytesSent) * 8 / seconds / 1000
        let acked = ackedThrough.map { "\($0)" } ?? "none"
        let sent = nextFrameId.checkedPrevious.map { "\($0)" } ?? "none"
        log(String(format: "RTP: %ld frames (%ld key) at %.0f kbps, acked %@/%@; TV: %ld acks, %ld loss reports → %ld packets resent (%ld over budget), %ld unrecoverable, %ld key-frame requests, %ld send errors",
                   framesSent, keyFramesSent, kbps, acked, sent, feedbackReceived, lossReports,
                   packetsResent, resendsSkipped, unrecoverable, keyFrameRequests, sendErrors))
        statsStart = Self.hostNow()
        framesSent = 0
        keyFramesSent = 0
        bytesSent = 0
        rtcpReceived = 0
        feedbackReceived = 0
        lossReports = 0
        packetsResent = 0
        resendsSkipped = 0
        unrecoverable = 0
        keyFrameRequests = 0
    }

    private static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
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
