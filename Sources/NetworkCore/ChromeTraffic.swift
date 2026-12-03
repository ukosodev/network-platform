#if os(macOS)
import Foundation

public struct ChromeExchange: Identifiable, Sendable {
    public let id = UUID()
    public let method: String
    public let origin: ProxyOrigin
    public let path: String
    public let status: Int?
    public let result: String
    public let milliseconds: Int?
    public let transferredBytes: Int?
}

struct ChromeTraffic {
    private struct Request {
        let method: String
        let origin: ProxyOrigin
        let path: String
        let timestamp: Double
        var status: Int?
    }

    private let origin: ProxyOrigin?
    private var pending: [String: Request] = [:]
    private(set) var exchanges: [ChromeExchange] = []

    init(origin: ProxyOrigin?) { self.origin = origin }

    mutating func receive(_ event: String, parameters: [String: Any]) {
        guard let id = parameters["requestId"] as? String else { return }
        let timestamp = parameters["timestamp"] as? Double
        switch event {
        case "Network.requestWillBeSent":
            if let redirect = parameters["redirectResponse"] as? [String: Any], var previous = pending.removeValue(forKey: id) {
                previous.status = redirect["status"] as? Int
                finish(previous, result: "Redirected", timestamp: timestamp)
            }
            guard let request = parameters["request"] as? [String: Any],
                  let url = request["url"] as? String, let method = request["method"] as? String,
                  ProxyHTTP.isToken(method), method.utf8.count <= 24, let timestamp,
                  let target = try? ProxyRequest(method: "GET", url: url).validated(),
                  (origin == nil || target.origin == origin), pending.count < 256 else { return }
            pending[id] = Request(method: method, origin: target.origin, path: ProxyRule.path(of: target.target), timestamp: timestamp)
        case "Network.responseReceived":
            let response = parameters["response"] as? [String: Any]
            pending[id]?.status = response?["status"] as? Int
        case "Network.loadingFinished":
            if let request = pending.removeValue(forKey: id) {
                finish(request, result: "Finished", timestamp: timestamp,
                       bytes: parameters["encodedDataLength"] as? Int)
            }
        case "Network.loadingFailed":
            if let request = pending.removeValue(forKey: id) {
                finish(request, result: parameters["canceled"] as? Bool == true ? "Cancelled" : "Failed",
                       timestamp: timestamp)
            }
        default:
            break
        }
    }

    mutating func clear() {
        pending.removeAll()
        exchanges.removeAll()
    }

    private mutating func finish(_ request: Request, result: String, timestamp: Double?, bytes: Int? = nil) {
        let duration = timestamp.map { ($0 - request.timestamp) * 1_000 }
        let milliseconds = duration.flatMap { value in
            (0...Double(Int32.max)).contains(value) ? Int(value.rounded()) : nil
        }
        if exchanges.count == 200 { exchanges.removeFirst() }
        exchanges.append(ChromeExchange(method: request.method, origin: request.origin, path: request.path, status: request.status,
                                        result: result, milliseconds: milliseconds, transferredBytes: bytes))
    }
}
#endif
