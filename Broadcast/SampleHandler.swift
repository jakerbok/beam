import ReplayKit

/// Runs in a separate process while the screen broadcast is active:
/// encodes the screen to a live HLS stream, serves it over Wi-Fi and tells
/// the first Chromecast found to play it.
final class SampleHandler: RPBroadcastSampleHandler {
    private let port: UInt16 = 8080
    private let store = SegmentStore()
    private let server = HTTPServer()
    private let discovery = CastDiscovery()
    private var cast: CastClient?
    private lazy var writer = HLSWriter(store: store) { [weak self] in self?.log($0) }

    private let logLock = NSLock()
    private var logLines: [String] = []
    private var phoneIP = ""
    private var castStarted = false
    private var segmentsProduced = 0
    /// Chromecast chosen in the Beam app (its Bonjour service name). The app sends it
    /// over our local HTTP server; it's remembered for broadcasts started from Control Center.
    private var targetID = UserDefaults.standard.string(forKey: "targetDeviceID")

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        log("Broadcast started")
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
        DispatchQueue.main.async { self.discovery.start() }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video: writer.appendVideo(sampleBuffer)
        case .audioApp: writer.appendAudio(sampleBuffer)
        case .audioMic: break
        @unknown default: break
        }
    }

    override func broadcastFinished() {
        log("Broadcast finished")
        DispatchQueue.main.async { self.cast?.stop() }
        writer.stop()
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
            castWhenReady()
        }
    }

    /// Waits until a few segments exist (so the player has something to buffer), then casts.
    private func castWhenReady() {
        guard !castStarted, segmentsProduced >= 3 else { return }
        let device = targetID.flatMap { id in discovery.devices.first { $0.id == id } }
            ?? (targetID == nil ? discovery.devices.first : nil)
        guard let device else {
            if segmentsProduced == 3 { log("Waiting for Chromecast \(targetID ?? "")…") }
            if segmentsProduced >= 20 { stop(with: "Beam: the selected Chromecast wasn't found on this Wi-Fi network.") }
            return
        }
        castStarted = true
        log("Casting to \(device.name)")
        let cast = CastClient()
        cast.onLog = { [weak self] line in self?.log("Cast: \(line)") }
        self.cast = cast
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
            let json = (try? JSONSerialization.data(withJSONObject: ["target": currentTarget()])) ?? Data()
            return .init(contentType: "application/json", body: json)
        case "/target":
            guard let id = query["id"], !id.isEmpty else { return .notFound }
            DispatchQueue.main.async { self.setTarget(id) }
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

    private func currentTarget() -> String {
        DispatchQueue.main.sync { targetID ?? "" }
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
