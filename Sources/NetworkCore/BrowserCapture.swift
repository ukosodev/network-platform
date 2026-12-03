#if os(macOS)
import CryptoKit
import Foundation

public struct BrowserRequest: Identifiable, Sendable {
    public let id = UUID()
    public let browser: String
    public let method: String
    public let url: String
    public let status: Int?
    public let startedAt: Date
    public let failed: Bool
}

public final class BrowserCapture: Sendable {
    public static let port: UInt16 = 49783
    private static let endpoint = "/browser-traffic"
    private static let capacity = 1_000

    private struct Event: Decodable, Sendable {
        let browser: String
        let method: String
        let url: String
        let status: Int?
        let time: Double
        let failed: Bool

        var request: BrowserRequest? {
            guard ["Safari", "Chrome"].contains(browser), method.utf8.count <= 24, ProxyHTTP.isToken(method),
                  url.utf8.count <= 4_096, var components = URLComponents(string: url),
                  let scheme = components.scheme, ["http", "https"].contains(scheme),
                  components.host?.isEmpty == false, components.user == nil, components.password == nil,
                  status.map({ (100...599).contains($0) }) != false, time.isFinite,
                  abs(Date().timeIntervalSince1970 - time / 1_000) <= 15 else { return nil }
            components.fragment = nil
            guard let url = components.string else { return nil }
            return BrowserRequest(browser: browser, method: method, url: url, status: status,
                                  startedAt: Date(timeIntervalSince1970: time / 1_000), failed: failed)
        }
    }

    private struct State: Sendable {
        var requests: [BrowserRequest] = []
        var nonces: [Data: Date] = [:]
        var capturing = true
    }

    private let state = Locked(State())
    private let listener: LocalListener

    public init(pairingKey: Data, port: UInt16 = BrowserCapture.port) throws {
        guard pairingKey.count == 32 else { throw ProxyError.invalidRequest }
        let key = SymmetricKey(data: pairingKey)
        let state = self.state
        listener = try LocalListener(port: port, concurrency: 4) { socket, deadline in
            let channel = ProxyChannel(socket: socket, deadline: deadline)
            do {
                let request = try channel.readRequest { request in
                    guard request.method == "POST", request.target == Self.endpoint,
                          request.values("host") == ["127.0.0.1:\(port)"],
                          request.values("content-type") == ["text/plain;charset=UTF-8"] ||
                          request.values("content-type") == ["text/plain;charset=utf-8"],
                          let size = request.values("content-length").first.flatMap(Int.init),
                          (1...65_536).contains(size) else { throw ProxyError.invalidRequest }
                }
                guard let envelope = Data(base64Encoded: request.body), envelope.count > 28 else { return }
                let box = try AES.GCM.SealedBox(combined: envelope)
                let plaintext = try AES.GCM.open(box, using: key, authenticating: Data("network-lab-browser-v1".utf8))
                let events = try JSONDecoder().decode([Event].self, from: plaintext)
                guard events.count <= 32 else { return }
                let accepted = events.compactMap(\.request)
                let nonce = Data(envelope.prefix(12))
                state.withValue { state in
                    let now = Date()
                    state.nonces = state.nonces.filter { now.timeIntervalSince($0.value) < 30 }
                    guard state.capturing, state.nonces.count < 4_096, state.nonces[nonce] == nil else { return }
                    state.nonces[nonce] = now
                    state.requests.append(contentsOf: accepted)
                    if state.requests.count > Self.capacity {
                        state.requests.removeFirst(state.requests.count - Self.capacity)
                    }
                }
                _ = channel.send(ProxyResponse(status: 204).wire(method: "POST"))
            } catch {
                _ = channel.send(ProxyResponse(status: 400).wire(method: "POST"))
            }
        }
    }

    public var requests: [BrowserRequest] { state.withValue { $0.requests } }
    public func clear() { state.withValue { $0.requests.removeAll() } }
    public func setCapturing(_ enabled: Bool) { state.withValue { $0.capturing = enabled } }
}
#endif
