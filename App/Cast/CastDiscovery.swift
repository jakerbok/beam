import Foundation
import Network

struct CastDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let model: String?
    let endpoint: NWEndpoint
}

extension CastDevice {
    init?(_ result: NWBrowser.Result) {
        guard case let .service(serviceName, _, _, _) = result.endpoint else { return nil }
        var name = serviceName
        var model: String?
        if case let .bonjour(txt) = result.metadata {
            name = txt["fn"] ?? serviceName   // friendly name, e.g. "Living Room TV"
            model = txt["md"]                 // model, e.g. "Chromecast"
        }
        self.init(id: serviceName, name: name, model: model, endpoint: result.endpoint)
    }
}

/// Finds Chromecasts on the Wi-Fi network via Bonjour (_googlecast._tcp).
final class CastDiscovery: ObservableObject {
    @Published private(set) var devices: [CastDevice] = []
    @Published private(set) var state = "Starting…"

    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.state = "Searching for Chromecasts…"
            case .waiting(let error): self?.state = "Can't search: \(error). Check Settings → Beam → Local Network."
            case .failed(let error): self?.state = "Search failed: \(error)"
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.devices = results
                .compactMap { CastDevice($0) }
                .sorted { $0.name < $1.name }
        }
        browser.start(queue: .main)
        self.browser = browser
    }
}
