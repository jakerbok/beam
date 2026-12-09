import ReplayKit

/// Runs in a separate process while the screen broadcast is active:
/// encodes the screen to a live HLS stream, serves it over Wi-Fi and tells
/// the first Chromecast found to play it.
final class SampleHandler: RPBroadcastSampleHandler {
    private let port: UInt16 = 8080
    private let store = SegmentStore()
    private let server = HTTPServer()
    private let discovery = CastDiscovery()
    private let cast = CastClient()
    private lazy var writer = HLSWriter(store: store) { [weak self] in self?.log($0) }

    private let logLock = NSLock()
    private var logLines: [String] = []
    private var phoneIP = ""
    private var castStarted = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        log("Broadcast started")
        guard let ip = NetworkInfo.wifiIPv4() else {
            return stop(with: "Beam: connect your iPhone to Wi-Fi first.")
        }
        phoneIP = ip
        log("Phone IP: \(ip)")

        server.handler = { [weak self] path in self?.route(path) ?? .notFound }
        do {
            try server.start(port: port)
        } catch {
            return stop(with: "Beam: couldn't start the stream server (\(error.localizedDescription)).")
        }

        cast.onLog = { [weak self] line in self?.log("Cast: \(line)") }
        store.onSegment = { [weak self] produced in
            DispatchQueue.main.async { self?.castWhenReady(segmentsProduced: produced) }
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
        DispatchQueue.main.async { self.cast.stop() }
        writer.stop()
        server.stop()
    }

    // MARK: - Casting

    /// Waits until a few segments exist (so the player has something to buffer), then casts.
    private func castWhenReady(segmentsProduced: Int) {
        guard !castStarted, segmentsProduced >= 3 else { return }
        guard let device = discovery.devices.first else {
            if segmentsProduced == 3 { log("Waiting for a Chromecast…") }
            if segmentsProduced >= 20 { stop(with: "Beam: no Chromecast found on this Wi-Fi network.") }
            return
        }
        castStarted = true
        log("Casting to \(device.name)")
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

    private func route(_ path: String) -> HTTPServer.Response {
        switch path {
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
               let sequence = Int(path.dropFirst(4).dropLast(4)),
               let data = store.segment(sequence) {
                return .init(contentType: "video/mp4", body: data)
            }
            return .notFound
        }
    }

    // MARK: - Helpers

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
