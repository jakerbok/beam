import CoreMedia
import Network

/// One UDP socket to the TV's mirroring receiver, shared by all RTP streams of a session
/// (the receiver learns our address from the first packet and sends all RTCP back there).
/// Routes the TV's RTCP feedback to the stream it is about, by SSRC.
/// Everything here, and in the streams using it, runs on `queue`.
final class CastTransport {
    /// Maps host time to NTP time: shared by all streams so their sender reports agree (lip sync).
    struct Clock {
        let hostBase = CastTransport.hostNow()
        let ntpBase = Date().timeIntervalSince1970 + 2_208_988_800   // NTP epoch is 1900

        func ntp(atHostSeconds seconds: Double) -> Double { ntpBase + (seconds - hostBase) }
    }

    let queue = DispatchQueue(label: "beam.rtp")
    let clock = Clock()
    private(set) var isReady = false
    private(set) var sendErrors = 0

    private let connection: NWConnection
    private let log: (String) -> Void
    private var handlers: [UInt32: ([UInt8]) -> Void] = [:]   // media SSRC → RTCP feedback handler
    private var everHeardFromTV = false

    init(host: NWEndpoint.Host, port: UInt16, log: @escaping (String) -> Void) {
        self.log = log
        connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.log("RTP: UDP ready")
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
    }

    /// Call on `queue`. `handler` gets each RTCP feedback packet (PSFB) about `ssrc`.
    func register(ssrc: UInt32, handler: @escaping ([UInt8]) -> Void) {
        handlers[ssrc] = handler
    }

    func send(_ packets: [Data]) {
        connection.batch {
            for packet in packets {
                connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.sendErrors += 1 }
                })
            }
        }
    }

    func stop() {
        queue.sync {
            handlers.removeAll()
            connection.cancel()
        }
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data { self.dispatch([UInt8](data)) }
            if error == nil { self.receive() }
        }
    }

    /// Walks a compound RTCP packet; hands feedback packets (PT 206) to their stream.
    private func dispatch(_ bytes: [UInt8]) {
        if !everHeardFromTV {
            everHeardFromTV = true
            log("RTP: first RTCP packet from the TV")
        }
        var offset = 0
        while offset + 4 <= bytes.count {
            let type = bytes[offset + 1]
            let size = ((Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])) + 1) * 4
            guard offset + size <= bytes.count else { break }
            if type == 206, size >= 12 {
                let mediaSSRC = bytes[(offset + 8)..<(offset + 12)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                handlers[mediaSSRC]?(Array(bytes[offset..<(offset + size)]))
            }
            offset += size
        }
    }

    static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
}
