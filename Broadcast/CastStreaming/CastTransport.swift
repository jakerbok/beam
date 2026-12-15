import CoreMedia
import Network

/// One UDP socket to the TV's mirroring receiver, shared by all RTP streams of a session
/// (the receiver learns our address from the first packet and sends all RTCP back there).
/// Routes the TV's RTCP feedback to the stream it is about, by SSRC, and paces outgoing
/// packets: a key frame is ~150 packets, and sent in one burst it overflows the Chromecast's
/// Wi-Fi buffer (Chrome's sender paces for the same reason).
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

    // Pacing: up to `burst` packets every 2 ms (~28 Mbps of 1400-byte packets), urgent ones first.
    // Stalls always lost the *tail* of a burst, so bursts stay short; the rate comes from ticking often.
    private static let burst = 5
    private static let tickMs = 2
    private var urgentQueue: [Data] = []        // RTCP, audio, resends
    private var urgentHead = 0
    private var normalQueue: [Data] = []        // first transmissions of video frames
    private var normalHead = 0
    private var pacer: DispatchSourceTimer?
    private var maxBacklog = 0                  // packets waiting, for the log
    private var ticks = 0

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

        let pacer = DispatchSource.makeTimerSource(queue: queue)
        pacer.schedule(deadline: .now(), repeating: .milliseconds(Self.tickMs), leeway: .microseconds(500))
        pacer.setEventHandler { [weak self] in self?.pace() }
        pacer.resume()
        self.pacer = pacer
    }

    /// Call on `queue`. `handler` gets each RTCP feedback packet (PSFB) about `ssrc`.
    func register(ssrc: UInt32, handler: @escaping ([UInt8]) -> Void) {
        handlers[ssrc] = handler
    }

    /// Call on `queue`. Queues packets for the pacer; `urgent` ones go out before any video.
    func send(_ packets: [Data], urgent: Bool) {
        if urgent { urgentQueue += packets } else { normalQueue += packets }
    }

    func stop() {
        queue.sync {
            pacer?.cancel()
            pacer = nil
            urgentQueue.removeAll()
            normalQueue.removeAll()
            handlers.removeAll()
            connection.cancel()
        }
    }

    /// Thread-safe: how long the packets waiting now will take to go out.
    func backlogMilliseconds() -> Int {
        queue.sync {
            let backlog = (urgentQueue.count - urgentHead) + (normalQueue.count - normalHead)
            return backlog / Self.burst * Self.tickMs
        }
    }

    private func pace() {
        let backlog = (urgentQueue.count - urgentHead) + (normalQueue.count - normalHead)
        maxBacklog = max(maxBacklog, backlog)
        ticks += 1
        if ticks % (5000 / Self.tickMs) == 0 {   // every 5 s
            if maxBacklog / Self.burst * Self.tickMs > 200 {
                log("Pacer: up to \(maxBacklog) packets queued (≈\(maxBacklog / Self.burst * Self.tickMs) ms)")
            }
            maxBacklog = 0
        }
        guard backlog > 0, isReady else { return }

        var batch: [Data] = []
        while batch.count < Self.burst, urgentHead < urgentQueue.count {
            batch.append(urgentQueue[urgentHead])
            urgentHead += 1
        }
        while batch.count < Self.burst, normalHead < normalQueue.count {
            batch.append(normalQueue[normalHead])
            normalHead += 1
        }
        if urgentHead == urgentQueue.count { urgentQueue.removeAll(keepingCapacity: true); urgentHead = 0 }
        if normalHead == normalQueue.count { normalQueue.removeAll(keepingCapacity: true); normalHead = 0 }

        connection.batch {
            for packet in batch {
                connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.sendErrors += 1 }
                })
            }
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
