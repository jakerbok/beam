import ReplayKit

/// Runs in a separate process while the screen broadcast is active:
/// encodes the screen to a live HLS stream, serves it over Wi-Fi and tells
/// the first Chromecast found to play it. In low-latency mode it instead streams
/// over Cast Streaming (RTP/UDP) to the Chromecast's built-in mirroring receiver.
final class SampleHandler: RPBroadcastSampleHandler {
    enum Mode: String {
        case hls
        case castStreaming = "cs"              // low-latency, video only
        case castStreamingWithSound = "csa"    // low-latency, video + app audio

        var isLowLatency: Bool { self != .hls }
        var name: String {
            switch self {
            case .hls: return "HLS"
            case .castStreaming: return "low-latency (Cast Streaming), no sound"
            case .castStreamingWithSound: return "low-latency (Cast Streaming) with sound"
            }
        }
    }

    private let port: UInt16 = 8080
    private let store = SegmentStore()
    private let server = HTTPServer()
    private let discovery = CastDiscovery()
    private var cast: CastClient?
    private lazy var writer = HLSWriter(store: store) { [weak self] in self?.log($0) }
    private lazy var streamer = CastStreamer { [weak self] in self?.log($0) }

    private let logLock = NSLock()
    private var logLines: [String] = []
    private var phoneIP = ""
    private var castStarted = false
    private var segmentsProduced = 0
    /// Chromecast chosen in the Beam app (its Bonjour service name). The app sends it
    /// over our local HTTP server; it's remembered for broadcasts started from Control Center.
    private var targetID = UserDefaults.standard.string(forKey: "targetDeviceID")
    /// Mode chosen in the app, sent and remembered like `targetID`.
    private var desiredMode = UserDefaults.standard.string(forKey: "mode").flatMap(Mode.init(rawValue:)) ?? .castStreamingWithSound
    /// Landscape crop-to-fill (see FrameProcessor.fillsScreen), sent and remembered like `targetID`.
    private var fillsScreen = UserDefaults.standard.object(forKey: "fillsScreen") as? Bool ?? true
    /// Mode of this broadcast: read on ReplayKit's thread, so behind a lock. Fixed once casting starts.
    private let modeLock = NSLock()
    private var _mode = Mode.hls
    private var mode: Mode {
        get { modeLock.withLockCompat { _mode } }
        set { modeLock.withLockCompat { _mode = newValue } }
    }
    private var startedAt = Date()
    private var readyTimer: Timer?
    private var loggedWaiting = false
    private var restarts = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        log("Broadcast started")
        startedAt = Date()
        mode = desiredMode
        FrameProcessor.fillsScreen = fillsScreen
        log("Mode: \(mode.name)")
        guard let ip = NetworkInfo.wifiIPv4() else {
            return stop(with: "Beam: connect your iPhone to Wi-Fi first.")
        }
        phoneIP = ip
        log("Phone IP: \(ip)")

        server.handler = { [weak self] path, query in self?.route(path, query) ?? .notFound }
        server.onIssue = { [weak self] line in self?.log("HTTP: \(line)") }
        logDeviceState()
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil, queue: nil) { [weak self] _ in self?.logDeviceState() }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                               object: nil, queue: nil) { [weak self] _ in self?.logDeviceState() }
        do {
            try server.start(port: port)
        } catch {
            return stop(with: "Beam: couldn't start the stream server (\(error.localizedDescription)).")
        }

        store.onSegment = { [weak self] produced in
            DispatchQueue.main.async {
                self?.segmentsProduced = produced
                self?.castWhenReady()
            }
        }
        streamer.onStuck = { [weak self] reason in self?.restartLowLatency(reason) }
        DispatchQueue.main.async {
            self.discovery.start()
            // Low-latency mode has no segments to wait for; check readiness on a timer.
            self.readyTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.castWhenReady()
            }
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            if mode == .hls { writer.appendVideo(sampleBuffer) } else { streamer.appendVideo(sampleBuffer) }
        case .audioApp:
            switch mode {
            case .hls: writer.appendAudio(sampleBuffer)
            case .castStreamingWithSound: streamer.appendAudio(sampleBuffer)
            case .castStreaming: break
            }
        case .audioMic: break
        @unknown default: break
        }
    }

    override func broadcastFinished() {
        log("Broadcast finished")
        DispatchQueue.main.async {
            self.readyTimer?.invalidate()
            self.cast?.stop()
        }
        writer.stop()
        streamer.stop()
        server.stop()
    }

    // MARK: - Casting

    /// Called on main when the app picks a (possibly different) Chromecast.
    private func setTarget(_ id: String) {
        guard id != targetID else { return }
        targetID = id
        UserDefaults.standard.set(id, forKey: "targetDeviceID")
        log("Target set to \(id)")
        if castStarted {
            // Switch TVs: stop the old one, start on the new one.
            cast?.stop()
            cast = nil
            castStarted = false
            if mode.isLowLatency { streamer.stop() }
            castWhenReady()
        }
    }

    /// Called on main when the TV can't recover from lost packets: start a fresh session.
    private func restartLowLatency(_ reason: String) {
        guard castStarted, mode.isLowLatency else { return }
        restarts += 1
        log("Restarting low-latency session (#\(restarts)): \(reason)")
        cast?.stop()
        cast = nil
        streamer.stop()
        castStarted = false
        castWhenReady()
    }

    /// Called on main when the app's "Fill TV screen" setting changes: applies to the next frame.
    private func setFill(_ fill: Bool) {
        guard fill != fillsScreen else { return }
        fillsScreen = fill
        UserDefaults.standard.set(fill, forKey: "fillsScreen")
        FrameProcessor.fillsScreen = fill
        log("Fill TV screen: \(fill ? "on" : "off")")
    }

    /// Called on main when the app's low-latency setting changes (or on its first push).
    private func setMode(_ newMode: Mode) {
        guard newMode != desiredMode else { return }
        desiredMode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "mode")
        guard !castStarted else {
            return log("Mode \(newMode.name) will be used the next time you start mirroring")
        }
        mode = newMode
        log("Mode: \(newMode.name)")
    }

    /// HLS: waits until a few segments exist (so the player has something to buffer).
    /// Low-latency: waits 1.5 s (so the app can send its settings). Then casts.
    private func castWhenReady() {
        guard !castStarted else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        switch mode {
        case .hls: guard segmentsProduced >= 3 else { return }
        case .castStreaming, .castStreamingWithSound: guard elapsed >= 1.5 else { return }
        }
        let device = targetID.flatMap { id in discovery.devices.first { $0.id == id } }
            ?? (targetID == nil ? discovery.devices.first : nil)
        guard let device else {
            if !loggedWaiting {
                loggedWaiting = true
                log("Waiting for Chromecast \(targetID ?? "")…")
            }
            if elapsed >= 20 { stop(with: "Beam: the selected Chromecast wasn't found on this Wi-Fi network.") }
            return
        }
        castStarted = true
        log("Casting to \(device.name)")
        let cast = CastClient()
        cast.onLog = { [weak self] line in self?.log("Cast: \(line)") }
        self.cast = cast
        if mode.isLowLatency {
            writer.stop()   // in case it ran before the app switched us to low-latency
            let offer = streamer.makeOffer(withAudio: mode == .castStreamingWithSound)
            cast.mirror(offer, to: device) { [weak self] host, udpPort, accepted in
                self?.streamer.start(host: host, port: udpPort, acceptedStreams: accepted)
            }
            return
        }
        let media = CastMedia(
            url: URL(string: "http://\(phoneIP):\(port)/live.m3u8")!,
            title: "iPhone screen",
            contentType: "application/vnd.apple.mpegurl",
            streamType: "LIVE",
            hlsSegmentFormat: "fmp4"
        )
        cast.cast(media, to: device)
    }

    // MARK: - HTTP routes

    private func route(_ path: String, _ query: [String: String]) -> HTTPServer.Response {
        switch path {
        case "/status":
            // Polled by the Beam app to know mirroring is running and which TV is used.
            let json = (try? JSONSerialization.data(withJSONObject: currentStatus())) ?? Data()
            return .init(contentType: "application/json", body: json)
        case "/target":
            guard let id = query["id"], !id.isEmpty else { return .notFound }
            let newMode = query["mode"].flatMap(Mode.init(rawValue:))
            let newFill = query["fill"].map { $0 == "1" }
            DispatchQueue.main.async {
                if let newMode { self.setMode(newMode) }
                if let newFill { self.setFill(newFill) }
                self.setTarget(id)
            }
            return .init(body: Data("OK".utf8))
        case "/live.m3u8":
            guard let playlist = store.playlist() else { return .notFound }
            return .init(contentType: "application/vnd.apple.mpegurl", body: Data(playlist.utf8))
        case "/init.mp4":
            guard let data = store.initData() else { return .notFound }
            return .init(contentType: "video/mp4", body: data)
        case "/log":
            // Debug: open http://localhost:8080/log in Safari on the iPhone while broadcasting.
            let text = logLock.withLockCompat { logLines.joined(separator: "\n") }
            return .init(contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
        default:
            if path.hasPrefix("/seg"), path.hasSuffix(".m4s"),
               let sequence = Int(path.dropFirst(4).dropLast(4)) {
                if let data = store.segment(sequence) {
                    return .init(contentType: "video/mp4", body: data)
                }
                // The TV asked for a segment we no longer (or don't yet) have: it is
                // too far behind or ahead of live. Worth seeing in the log.
                let held = store.range().map { "\($0.lowerBound)–\($0.upperBound)" } ?? "none"
                log("Missing segment \(sequence) (have \(held))")
            }
            return .notFound
        }
    }

    // MARK: - Helpers

    /// A hot phone or Low Power Mode throttles the encoder, which shows up as buffering on the TV.
    private func logDeviceState() {
        let info = ProcessInfo.processInfo
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "SERIOUS"
        case .critical: thermal = "CRITICAL"
        @unknown default: thermal = "unknown"
        }
        log("Device: thermal \(thermal), Low Power Mode \(info.isLowPowerModeEnabled ? "ON" : "off")")
    }

    private func currentStatus() -> [String: String] {
        DispatchQueue.main.sync { ["target": targetID ?? "", "mode": desiredMode.rawValue, "fill": fillsScreen ? "1" : "0"] }
    }

    private func stop(with message: String) {
        log(message)
        finishBroadcastWithError(NSError(domain: "Beam", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    private func log(_ line: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        logLock.withLockCompat {
            logLines.append("\(time)  \(line)")
            if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
        }
    }
}

private extension NSLock {
    func withLockCompat<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
