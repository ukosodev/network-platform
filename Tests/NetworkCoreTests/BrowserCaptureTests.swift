#if os(macOS)
import CryptoKit
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

@Test func browserReceiverAuthenticatesBrowserEventsAndRejectsReplays() throws {
    let capture = try BrowserCapture(pairingKey: Data(repeating: 3, count: 32), port: 49_784)
    let key = SymmetricKey(data: Data(repeating: 3, count: 32))
    let invalid = SymmetricKey(data: Data(repeating: 4, count: 32))
    let payload: [[String: Any]] = [[
        "browser": "Chrome", "method": "GET", "url": "https://example.test/items?q=123#local",
        "status": 200, "time": Date().timeIntervalSince1970 * 1000, "failed": false
    ]]
    let bytes = try JSONSerialization.data(withJSONObject: payload)

    func wire(_ key: SymmetricKey) throws -> String {
        let sealed = try AES.GCM.seal(bytes, using: key, authenticating: Data("network-lab-browser-v1".utf8))
        let encoded = try #require(sealed.combined).base64EncodedString()
        return "POST /browser-traffic HTTP/1.1\r\nHost: 127.0.0.1:49784\r\nContent-Type: text/plain;charset=UTF-8\r\n"
            + "Content-Length: \(encoded.utf8.count)\r\nConnection: close\r\n\r\n\(encoded)"
    }

    func send(_ request: String) throws -> String {
        let reply = try LocalHTTP.exchange(port: 49_784, request: request,
                                           deadline: lab_now_ms() + 2_000)
        return String(decoding: reply, as: UTF8.self)
    }

    #expect(try send(wire(invalid)).starts(with: "HTTP/1.1 400"))
    #expect(capture.requests.isEmpty)
    let request = try wire(key)
    #expect(try send(request).starts(with: "HTTP/1.1 204"))
    #expect(try send(request).starts(with: "HTTP/1.1 204"))
    #expect(capture.requests.map(\.url) == ["https://example.test/items?q=123"])
    capture.setCapturing(false)
    #expect(try send(wire(key)).starts(with: "HTTP/1.1 204"))
    #expect(capture.requests.count == 1)
    capture.clear()
    #expect(capture.requests.isEmpty)
}
#endif
