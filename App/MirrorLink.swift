import Foundation

/// Talks to the broadcast extension over its local HTTP server (port 8080):
/// detects whether mirroring is running and tells it which Chromecast and mode to use.
/// (Free sideloading can't share settings between app and extension, so we use the network.)
final class MirrorLink: ObservableObject {
    @Published private(set) var isMirroring = false

    /// Bonjour service name of the Chromecast the user picked.
    var targetID: String? {
        didSet { if targetID != oldValue { pushTarget() } }
    }

    /// "hls", "cs" (low-latency Cast Streaming) or "csa" (low-latency with sound); sent along with the target.
    var mode = "csa" {
        didSet { if mode != oldValue { pushTarget() } }
    }

    /// Landscape: crop the phone screen's sides to fill the TV instead of showing black bars.
    var fillsScreen = true {
        didSet { if fillsScreen != oldValue { pushTarget() } }
    }

    private var timer: Timer?
    private let base = URL(string: "http://127.0.0.1:8080")!
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1
        return URLSession(configuration: config)
    }()

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    private func poll() {
        session.dataTask(with: base.appendingPathComponent("status")) { [weak self] data, _, error in
            let status = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let current = status?["target"] as? String
            let currentMode = status?["mode"] as? String
            let currentFill = status?["fill"] as? String
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMirroring = error == nil && current != nil
                if self.isMirroring, self.targetID != nil,
                   current != self.targetID || currentMode != self.mode
                    || currentFill != (self.fillsScreen ? "1" : "0") { self.pushTarget() }
            }
        }.resume()
    }

    private func pushTarget() {
        guard let targetID,
              var components = URLComponents(url: base.appendingPathComponent("target"), resolvingAgainstBaseURL: false)
        else { return }
        components.queryItems = [URLQueryItem(name: "id", value: targetID), URLQueryItem(name: "mode", value: mode),
                                 URLQueryItem(name: "fill", value: fillsScreen ? "1" : "0")]
        guard let url = components.url else { return }
        session.dataTask(with: url) { _, _, _ in }.resume()
    }
}
