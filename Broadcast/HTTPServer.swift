import Foundation
import Network

/// Tiny HTTP/1.1 server (one request per connection) that serves the live
/// stream to the Chromecast on the local network.
final class HTTPServer {
    struct Response {
        var status = 200
        var contentType = "text/plain"
        var body = Data()

        static let notFound = Response(status: 404, body: Data("Not found".utf8))
    }

    var handler: (_ path: String, _ query: [String: String]) -> Response = { _, _ in .notFound }
    /// Diagnostics: called for slow or failed sends (a sign of a weak Wi-Fi link to the TV).
    var onIssue: ((String) -> Void)?
    private let queue = DispatchQueue(label: "beam.http")
    private var listener: NWListener?

    func start(port: UInt16) throws {
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8),
                  let requestLine = request.components(separatedBy: "\r\n").first else {
                connection.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let target = parts.count > 1 ? String(parts[1]) : "/"
            let components = URLComponents(string: "http://localhost" + target)
            let path = components?.path ?? target
            var query: [String: String] = [:]
            for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }

            let response = method == "OPTIONS" ? Response(status: 204) : self.handler(path, query)
            var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
            head += "Content-Type: \(response.contentType)\r\n"
            head += "Content-Length: \(response.body.count)\r\n"
            head += "Access-Control-Allow-Origin: *\r\n"          // required by the Cast player
            head += "Access-Control-Allow-Headers: *\r\n"
            head += "Cache-Control: no-cache\r\n"
            head += "Connection: close\r\n\r\n"

            var payload = Data(head.utf8)
            if method != "HEAD" { payload.append(response.body) }
            let started = DispatchTime.now()
            connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
                if let error {
                    self?.onIssue?("send \(path) failed: \(error)")
                } else if ms > 500 {
                    self?.onIssue?(String(format: "slow send %@ (%ld KB in %.0f ms)", path, payload.count / 1024, ms))
                }
                connection.cancel()
            })
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 404: return "Not Found"
        default: return "Status"
        }
    }
}
