import Foundation
import ApplicationServices
import Network

/// A tiny HTTP server on 127.0.0.1 that the browser extension calls.
/// Replaces the old native-messaging helper, which duplicated the whole engine
/// in a second process. Only browser-extension origins are accepted, so web
/// pages can't use it.
@MainActor
final class LocalAPIServer {
    static let shared = LocalAPIServer()
    static let ports: [UInt16] = [47821, 47822, 47823]

    private(set) var port: UInt16?
    private(set) var lastExtensionContact: Date?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "writely.api")

    var extensionRecentlyActive: Bool {
        guard let lastExtensionContact else { return false }
        return Date().timeIntervalSince(lastExtensionContact) < 15 * 60
    }

    func start() {
        guard listener == nil else { return }
        startListener(at: 0)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    private func startListener(at index: Int) {
        guard index < Self.ports.count else {
            NSLog("Writely: no free port for the browser API")
            return
        }
        let candidate = Self.ports[index]
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: candidate)!)
        guard let listener = try? NWListener(using: parameters) else {
            startListener(at: index + 1)
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.port = candidate
                case .failed:
                    listener.cancel()
                    if self.listener === listener {
                        self.listener = nil
                        self.startListener(at: index + 1)
                    }
                default:
                    break
                }
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private nonisolated func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > 400_000 || error != nil {
                connection.cancel()
                return
            }
            if let request = HTTPRequest.parse(buffer) {
                Task { @MainActor in
                    let response = await self.handle(request)
                    connection.send(content: response.serialized(), completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let origin = request.headers["origin"]
        let isExtension = origin.map { $0.hasPrefix("chrome-extension://") || $0.hasPrefix("moz-extension://") || $0.hasPrefix("safari-web-extension://") } ?? false
        // Web pages always send an Origin with cross-site POSTs; refuse anything that isn't an extension.
        if let origin, !isExtension {
            return .json(["error": "Forbidden origin \(origin)"], status: 403)
        }
        if request.method == "OPTIONS" {
            return HTTPResponse(status: 204, body: Data(), origin: origin)
        }
        if request.method == "POST", request.headers["x-writely"] != "1" {
            return .json(["error": "Missing X-Writely header"], status: 400)
        }
        if isExtension { lastExtensionContact = Date() }

        let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
        switch (request.method, request.path) {
        case ("GET", "/status"):
            let ai = AIEngine.shared
            return .json([
                "app": "Writely",
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0",
                "aiReady": ai.isReady && AppSettings.shared.aiEnabled,
                "ai": ai.backendDescription,
                "engine": Proofreader.shared.lastEngine,
                "liveCheckingPermission": AXIsProcessTrusted()
            ], origin: origin)

        case ("POST", "/check"):
            guard let text = body["text"] as? String else { return .json(["error": "Missing text"], status: 400, origin: origin) }
            let limited = String(text.utf16.prefix(20_000)) ?? text
            let issues = await Proofreader.shared.check(limited)
            let encoded = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(issues))) ?? []
            return .json(["issues": encoded, "engine": Proofreader.shared.lastEngine], origin: origin)

        case ("POST", "/rewrite"):
            guard let text = body["text"] as? String, !text.isEmpty else { return .json(["error": "Missing text"], status: 400, origin: origin) }
            let mode = RewriteMode(rawValue: body["mode"] as? String ?? "") ?? .improve
            do {
                let result = try await AIEngine.shared.rewrite(String(text.prefix(8_000)), mode: mode)
                return .json(["text": result], origin: origin)
            } catch {
                return .json(["error": error.localizedDescription], status: 503, origin: origin)
            }

        case ("POST", "/dictionary"):
            if let word = body["word"] as? String { UserDictionary.shared.add(word) }
            return .json(["ok": true], origin: origin)

        case ("POST", "/ignore-rule"):
            if let rule = body["ruleID"] as? String, !rule.isEmpty {
                AppSettings.shared.ignoreRule(rule)
                Proofreader.shared.invalidateCache()
            }
            return .json(["ok": true], origin: origin)

        default:
            return .json(["error": "Not found"], status: 404, origin: origin)
        }
    }
}

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    /// Returns nil until the full request (headers + Content-Length body) has arrived.
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard data.count - bodyStart >= length else { return nil }
        let path = String(requestLine[1]).components(separatedBy: "?")[0]
        return HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, headers: headers,
                           body: data.subdata(in: bodyStart..<(bodyStart + length)))
    }
}

struct HTTPResponse {
    var status: Int
    var body: Data
    var origin: String?

    static func json(_ object: Any, status: Int = 200, origin: String? = nil) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8), origin: origin)
    }

    func serialized() -> Data {
        let reason = [200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 503: "Service Unavailable"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        if let origin {
            head += "Access-Control-Allow-Origin: \(origin)\r\n"
            head += "Access-Control-Allow-Headers: Content-Type, X-Writely\r\n"
            head += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}
