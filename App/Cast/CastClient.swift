import Foundation
import Network

enum CastNamespace {
    static let connection = "urn:x-cast:com.google.cast.tp.connection"
    static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let receiver = "urn:x-cast:com.google.cast.receiver"
    static let media = "urn:x-cast:com.google.cast.media"
    static let webrtc = "urn:x-cast:com.google.cast.webrtc"   // Cast Streaming (mirroring) control
}

struct CastMedia {
    let url: URL
    let title: String
    let contentType: String
    var streamType = "BUFFERED"          // "LIVE" for the screen stream
    var hlsSegmentFormat: String? = nil  // "fmp4" for our HLS segments
}

/// Minimal Cast v2 sender: TLS socket on port 8009, launches Google's
/// Default Media Receiver and asks it to play a URL. Can also probe the built-in
/// mirroring receiver (Cast Streaming) with OFFER messages.
final class CastClient: ObservableObject {
    static let defaultMediaReceiver = "CC1AD845"
    static let mirroringReceiver = "0F5096E8"

    @Published private(set) var status = "Not connected"
    @Published private(set) var playerState: String?
    @Published private(set) var log: [String] = []

    private let senderId = "sender-0"
    private let platformId = "receiver-0"
    private var connection: NWConnection?
    private var buffer = Data()
    private var requestId = 0
    private var heartbeat: Timer?
    private var transportId: String?
    private var sessionId: String?
    private var mediaSessionId: Int?
    private var pendingMedia: CastMedia?
    private var appId = CastClient.defaultMediaReceiver

    // Mirroring (Cast Streaming): OFFERs to try in order, and who wants the ANSWER
    private var probing = false
    private var offers: [MirroringOffer] = []
    private var onMirrorReady: ((_ host: NWEndpoint.Host, _ udpPort: UInt16, _ acceptedStreams: [Int]) -> Void)?
    private var remoteHost: NWEndpoint.Host?
    private var offerIndex = 0
    private var offerSeqNum = 0
    private var offerTimeout: DispatchWorkItem?

    // Live-stream recovery: if the TV stalls, reload so it jumps back to the live edge
    // instead of falling further and further behind.
    private var loadedMedia: CastMedia?
    private var hasPlayed = false        // seen PLAYING since the last LOAD
    private var stallCheck = 0           // bumped to cancel a pending stall check
    private let stallTimeout: TimeInterval = 4

    /// Extra log sink (used by the broadcast extension, which has no UI).
    var onLog: ((String) -> Void)?

    // MARK: - Public

    func cast(_ media: CastMedia, to device: CastDevice) {
        disconnect()
        appId = Self.defaultMediaReceiver
        pendingMedia = media
        status = "Connecting to \(device.name)…"
        connect(to: device.endpoint)
    }

    /// Experiment: launch the TV's built-in mirroring receiver and see which
    /// Cast Streaming OFFERs it accepts. Results go to the log.
    func probeMirroring(on device: CastDevice) {
        disconnect()
        appId = Self.mirroringReceiver
        probing = true
        offers = MirroringOffer.variants
        offerIndex = 0
        status = "Probing \(device.name)…"
        append("Probe: launching mirroring receiver \(Self.mirroringReceiver)")
        connect(to: device.endpoint)
    }

    /// Low-latency mirroring: launch the TV's mirroring receiver, send `offer`, and once
    /// it's accepted call `onReady` with where to send the RTP packets and which of the
    /// offered streams (by index) the TV accepted.
    func mirror(_ offer: MirroringOffer, to device: CastDevice,
                onReady: @escaping (_ host: NWEndpoint.Host, _ udpPort: UInt16, _ acceptedStreams: [Int]) -> Void) {
        disconnect()
        appId = Self.mirroringReceiver
        probing = true
        offers = [offer]
        offerIndex = 0
        onMirrorReady = onReady
        status = "Connecting to \(device.name)…"
        append("Launching mirroring receiver")
        connect(to: device.endpoint)
    }

    func play() { sendMediaCommand("PLAY") }
    func pause() { sendMediaCommand("PAUSE") }

    func stop() {
        if let sessionId {
            send(CastNamespace.receiver, to: platformId, ["type": "STOP", "sessionId": sessionId])
        }
        // Give the STOP message a moment to go out before closing the socket.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.disconnect() }
    }

    // MARK: - Connection

    private func connect(to endpoint: NWEndpoint) {
        let tls = NWProtocolTLS.Options()
        // Chromecasts use self-signed certificates.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(true)
        }, .main)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if appId == Self.mirroringReceiver,
           let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4   // we send UDP to the same address; keep it plain IPv4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.status = "Connected, launching player…"
                self.append("Connected")
                if case let .hostPort(host, _)? = connection?.currentPath?.remoteEndpoint {
                    self.remoteHost = host
                }
                self.send(CastNamespace.connection, to: self.platformId, ["type": "CONNECT"])
                self.startHeartbeat()
                self.send(CastNamespace.receiver, to: self.platformId,
                          ["type": "LAUNCH", "appId": self.appId])
            case .waiting(let error):
                self.append("Waiting: \(error)")
            case .failed(let error):
                self.fail("Connection failed: \(error)")
            default:
                break
            }
        }
        self.connection = connection
        connection.start(queue: .main)
        receive(on: connection)
    }

    private func disconnect() {
        offerTimeout?.cancel()
        offerTimeout = nil
        probing = false
        offers = []
        onMirrorReady = nil
        remoteHost = nil
        heartbeat?.invalidate()
        heartbeat = nil
        if let connection {
            send(CastNamespace.connection, to: platformId, ["type": "CLOSE"])
            connection.cancel()
        }
        connection = nil
        buffer.removeAll()
        loadedMedia = nil
        hasPlayed = false
        stallCheck += 1
        transportId = nil
        sessionId = nil
        mediaSessionId = nil
        playerState = nil
        status = "Not connected"
    }

    private func fail(_ message: String) {
        append(message)
        disconnect()
        status = message
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.send(CastNamespace.heartbeat, to: self.platformId, ["type": "PING"])
        }
    }

    // MARK: - Sending

    private func send(_ namespace: String, to destination: String, _ payload: [String: Any]) {
        guard let connection else { return }
        var payload = payload
        if namespace == CastNamespace.receiver || namespace == CastNamespace.media {
            requestId += 1
            payload["requestId"] = requestId
        }
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: json, encoding: .utf8) else { return }
        if namespace != CastNamespace.heartbeat, let type = payload["type"] as? String {
            append("→ \(type)")
        }
        let message = CastMessage(sourceId: senderId, destinationId: destination, namespace: namespace, payload: text)
        connection.send(content: message.framed(), completion: .contentProcessed { [weak self] error in
            if let error { self?.append("Send error: \(error)") }
        })
    }

    private func sendMediaCommand(_ type: String) {
        guard let transportId, let mediaSessionId else { return }
        send(CastNamespace.media, to: transportId, ["type": type, "mediaSessionId": mediaSessionId])
    }

    private func load(_ media: CastMedia, to transportId: String) {
        var info: [String: Any] = [
            "contentId": media.url.absoluteString,
            "contentUrl": media.url.absoluteString,
            "streamType": media.streamType,
            "contentType": media.contentType,
            "metadata": ["metadataType": 0, "title": media.title] as [String: Any],
        ]
        if let format = media.hlsSegmentFormat {
            info["hlsSegmentFormat"] = format
            info["hlsVideoSegmentFormat"] = format
        }
        var payload: [String: Any] = ["type": "LOAD", "autoplay": true, "media": info]
        if media.streamType != "LIVE" { payload["currentTime"] = 0 }
        loadedMedia = media
        hasPlayed = false
        stallCheck += 1
        send(CastNamespace.media, to: transportId, payload)
    }

    /// Reloads a live stream so the receiver restarts at the live edge.
    private func reloadLive(_ reason: String) {
        guard let transportId, let media = loadedMedia, media.streamType == "LIVE", hasPlayed else { return }
        append("\(reason): reloading at live")
        load(media, to: transportId)
    }

    private func playerStateChanged(to state: String, idleReason: String?) {
        stallCheck += 1
        switch state {
        case "PLAYING":
            hasPlayed = true
        case "BUFFERING":
            let check = stallCheck
            DispatchQueue.main.asyncAfter(deadline: .now() + stallTimeout) { [weak self] in
                guard let self, self.stallCheck == check, self.playerState == "BUFFERING" else { return }
                self.reloadLive("Buffering for \(Int(self.stallTimeout)) s")
            }
        case "IDLE" where idleReason == "ERROR" || idleReason == "FINISHED":   // a live stream never really finishes
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.reloadLive("Player error")
            }
        default:
            break
        }
    }

    // MARK: - Receiving

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === connection else { return }
            if let data {
                self.buffer.append(data)
                self.drainBuffer()
            }
            if let error { return self.fail("Receive error: \(error)") }
            if isComplete { return self.fail("Chromecast closed the connection") }
            self.receive(on: connection)
        }
    }

    private func drainBuffer() {
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard buffer.count >= 4 + length else { return }
            let body = buffer.subdata(in: (start + 4)..<(start + 4 + length))
            buffer.removeSubrange(start..<(start + 4 + length))
            if let message = CastMessage.decode(body) { handle(message) }
        }
    }

    private func handle(_ message: CastMessage) {
        guard let data = message.payload.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch (message.namespace, type) {
        case (CastNamespace.heartbeat, "PING"):
            send(CastNamespace.heartbeat, to: message.sourceId, ["type": "PONG"])
        case (CastNamespace.heartbeat, "PONG"):
            break
        case (CastNamespace.receiver, "RECEIVER_STATUS"):
            handleReceiverStatus(json)
        case (CastNamespace.media, "MEDIA_STATUS"):
            handleMediaStatus(json)
        case (CastNamespace.webrtc, "ANSWER"):
            handleAnswer(json, raw: message.payload)
        case (CastNamespace.connection, "CLOSE"):
            append("← CLOSE")
            if message.sourceId == transportId {
                transportId = nil
                sessionId = nil
                mediaSessionId = nil
                playerState = nil
                status = "Player closed on TV"
            }
        default:
            // e.g. LOAD_FAILED, LAUNCH_ERROR, INVALID_REQUEST: include details if any
            var line = "← \(type)"
            if let reason = json["reason"] as? String { line += " (\(reason))" }
            if let detailed = json["detailedErrorCode"] { line += " [\(detailed)]" }
            if message.namespace == CastNamespace.webrtc { line += " " + String(message.payload.prefix(400)) }
            append(line)
        }
    }

    private func handleReceiverStatus(_ json: [String: Any]) {
        let apps = (json["status"] as? [String: Any])?["applications"] as? [[String: Any]] ?? []
        guard let app = apps.first(where: { $0["appId"] as? String == appId }),
              let newTransportId = app["transportId"] as? String,
              newTransportId != transportId else { return }

        append("← Player running on TV")
        transportId = newTransportId
        sessionId = app["sessionId"] as? String
        status = "Connected"
        send(CastNamespace.connection, to: newTransportId, ["type": "CONNECT"])
        if probing {
            let namespaces = (app["namespaces"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            append("Probe: receiver \"\(app["displayName"] as? String ?? "?")\" namespaces: \(namespaces.joined(separator: ", "))")
            sendNextOffer()
        }
        if let media = pendingMedia {
            pendingMedia = nil
            load(media, to: newTransportId)
        }
    }

    // MARK: - Mirroring probe

    private func sendNextOffer() {
        guard probing, let transportId else { return }
        guard offerIndex < offers.count else {
            append("Probe: ✗ no OFFER was accepted")
            status = "Probe: nothing accepted"
            return
        }
        let offer = offers[offerIndex]
        offerSeqNum = Int.random(in: 1...1_000_000)
        append("Probe: offering \(offer.name)")
        send(CastNamespace.webrtc, to: transportId, offer.message(seqNum: offerSeqNum))

        offerTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.probing else { return }
            self.append("Probe: ✗ \(offer.name): no ANSWER within 8 s")
            self.offerIndex += 1
            self.sendNextOffer()
        }
        offerTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
    }

    private func handleAnswer(_ json: [String: Any], raw: String) {
        guard probing, offerIndex < offers.count else { return }
        offerTimeout?.cancel()
        let offer = offers[offerIndex]
        append("← ANSWER " + String(raw.prefix(400)))

        if json["result"] as? String == "ok", let answer = json["answer"] as? [String: Any] {
            let port = answer["udpPort"].map { "\($0)" } ?? "?"
            let chosen = (answer["sendIndexes"] as? [Int] ?? [])
                .compactMap { $0 < offer.streams.count ? offer.streams[$0].name : nil }
            append("Probe: ✓ \(offer.name) accepted, UDP port \(port), streams: \(chosen.joined(separator: " + "))")
            status = "Probe: \(offer.name) accepted"
            probing = false
            if let onMirrorReady {
                self.onMirrorReady = nil
                status = "Mirroring"
                if let host = remoteHost, let udpPort = (answer["udpPort"] as? NSNumber)?.uint16Value {
                    onMirrorReady(host, udpPort, answer["sendIndexes"] as? [Int] ?? [])
                } else {
                    append("Mirroring: ANSWER has no usable address/port")
                }
            }
        } else {
            let error = json["error"] as? [String: Any]
            var reason = "no details"
            if let code = error?["code"] { reason = "code \(code)" }
            if let description = error?["description"] as? String { reason += ": \(description)" }
            append("Probe: ✗ \(offer.name) rejected (\(reason))")
            offerIndex += 1
            sendNextOffer()
        }
    }

    private func handleMediaStatus(_ json: [String: Any]) {
        guard let status = (json["status"] as? [[String: Any]])?.first else { return }
        if let id = status["mediaSessionId"] as? Int { mediaSessionId = id }
        if let state = status["playerState"] as? String, state != playerState {
            playerState = state
            var line = "← \(state)"
            if let reason = status["idleReason"] as? String { line += " (\(reason))" }
            if let error = status["extendedStatus"] { line += " \(error)" }
            append(line)
            playerStateChanged(to: state, idleReason: status["idleReason"] as? String)
        }
    }

    private func append(_ line: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.append("\(time)  \(line)")
        onLog?(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
}
