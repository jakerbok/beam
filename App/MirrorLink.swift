import Foundation

/// Talks to the broadcast extension over its local HTTP server (port 8080):
/// detects whether mirroring is running and tells it which Chromecast to use.
/// (Free sideloading can't share settings between app and extension, so we use the network.)
final class MirrorLink: ObservableObject {
    @Published private(set) var isMirroring = false

    /// Bonjour service name of the Chromecast the user picked.
    var targetID: String? {
        didSet { if targetID != oldValue { pushTarget() } }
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
            let current = data
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                .flatMap { $0["target"] as? String }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMirroring = error == nil && current != nil
                if self.isMirroring, let targetID = self.targetID, current != targetID { self.pushTarget() }
            }
        }.resume()
    }

    private func pushTarget() {
        guard let targetID,
              var components = URLComponents(url: base.appendingPathComponent("target"), resolvingAgainstBaseURL: false)
        else { return }
        components.queryItems = [URLQueryItem(name: "id", value: targetID)]
        guard let url = components.url else { return }
        session.dataTask(with: url) { _, _, _ in }.resume()
    }
}
