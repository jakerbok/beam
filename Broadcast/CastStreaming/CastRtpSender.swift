import CommonCrypto
import CoreMedia
import Network

/// Cast Streaming transport for one RTP stream: encrypts each encoded frame, splits it
/// into Cast RTP packets and sends them over UDP; sends RTCP sender reports so the TV
/// can schedule playout; reads the TV's RTCP feedback (for now: logged, plus key-frame requests).
///
/// Wire format from Chromium's Open Screen (no public spec):
/// cast/streaming/rtp_packetizer.cc, frame_crypto.cc, sender_report_builder.cc, rtcp_common.h.
final class CastRtpSender {
    /// Called (on an arbitrary queue) when the TV asks for a key frame (RTCP PLI).
    var onKeyFrameRequest: (() -> Void)?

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
    private var keyFrameRequests = 0
    private var lastAckedFrame: UInt8?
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
        let packets = max(1, (payload.count + Self.maxPayload - 1) / Self.maxPayload)
        guard packets <= Int(UInt16.max) + 1 else { return log("RTP: frame too large") }

        connection.batch {
            for packetId in 0..<packets {
                var packet = Data(capacity: Self.maxPacketSize)
                // RTP header
                packet.append(0x80)                                         // version 2
                packet.append((packetId == packets - 1 ? 0x80 : 0) | (keys.payloadType & 0x7F))   // marker on last packet
                packet.appendBE(sequenceNumber)
                sequenceNumber &+= 1
                packet.appendBE(rtpTimestamp)
                packet.appendBE(keys.ssrc)
                // Cast header
                packet.append((frame.isKeyFrame ? 0x80 : 0) | 0x40)        // key frame | has reference frame ID
                packet.append(UInt8(truncatingIfNeeded: frameId))
                packet.appendBE(UInt16(packetId))
                packet.appendBE(UInt16(packets - 1))                         // max packet ID
                packet.append(UInt8(truncatingIfNeeded: referencedId))
                // Payload
                let start = packetId * Self.maxPayload
                let end = min(start + Self.maxPayload, payload.count)
                packet.append(contentsOf: payload[start..<end])

                connection.send(content: packet, completion: .idempotent)
                packetCount &+= 1
                octetCount &+= UInt32(end - start)
            }
        }

        framesSent += 1
        if frame.isKeyFrame { keyFramesSent += 1 }
        bytesSent += payload.count
        if frameId == 0 { log("RTP: first frame sent (\(frame.isKeyFrame ? "key" : "delta"), \(payload.count / 1024) KB, \(packets) packets)") }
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
        guard status == kCCSuccess, moved == data.count else { return nil }
        return output
    }

    // MARK: - RTCP out

    private func tick() {
        guard ready else { return }
        sendSenderReport()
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

    /// Walks a compound RTCP packet; counts what the TV sends us.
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
                // Cast feedback: ACK of the latest complete frame, plus any lost packets.
                feedbackReceived += 1
                lastAckedFrame = bytes[offset + 16]
                if bytes[offset + 17] > 0 { lossReports += 1 }
                if feedbackReceived == 1 { log("RTP: TV acknowledged frame \(bytes[offset + 16])") }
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
        let ack = lastAckedFrame.map { "\($0)" } ?? "none"
        log(String(format: "RTP: %ld frames (%ld key) at %.0f kbps; TV: %ld RTCP, %ld acks (last %@), %ld loss reports, %ld key-frame requests",
                   framesSent, keyFramesSent, kbps, rtcpReceived, feedbackReceived, ack, lossReports, keyFrameRequests))
        statsStart = Self.hostNow()
        framesSent = 0
        keyFramesSent = 0
        bytesSent = 0
        rtcpReceived = 0
        feedbackReceived = 0
        lossReports = 0
        keyFrameRequests = 0
    }

    private static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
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
