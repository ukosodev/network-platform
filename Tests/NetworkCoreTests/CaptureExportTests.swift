#if os(macOS)
import Foundation
import Testing
@testable import NetworkCore

@Test func harExportOmitsQueryHeadersCookiesAndPayloads() throws {
    let origin = try ProxyOrigin("https://example.test")
    let startedAt = Date(timeIntervalSince1970: 1_798_000_000)
    let request = ProxyRequest(method: "POST", url: "\(origin)/example?q=query-secret",
        headers: [ProxyHeader(name: "authorization", value: "private-token")],
        body: Data("request-secret".utf8))
    let record = ProxyExchange(source: .client, method: "POST", origin: origin, path: "/example", hasQuery: true,
        status: 201, startedAt: startedAt, elapsedMilliseconds: 12, requestBytes: 0, responseBytes: 27, mocked: false,
        requestHeaderNames: ["authorization"], responseHeaderNames: ["set-cookie"],
        requestPreview: "request-secret", responsePreview: "response-secret", responseBeforeRulesPreview: "original-secret", draft: request)
    let data = try CaptureExport.har([record])
    let output = String(decoding: data, as: UTF8.self)
    for discarded in ["query-secret", "authorization", "private-token", "request-secret", "response-secret", "original-secret", "set-cookie"] {
        #expect(!output.contains(discarded))
    }
    let archive = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let log = try #require(archive["log"] as? [String: Any])
    #expect(log["version"] as? String == "1.2")
    let entries = try #require(log["entries"] as? [[String: Any]])
    let entry = try #require(entries.first)
    #expect(entry["time"] as? Int == 12)
    #expect((entry["request"] as? [String: Any])?["url"] as? String == "https://example.test:443/example")
    #expect((entry["response"] as? [String: Any])?["status"] as? Int == 201)
}
#endif
