#if os(macOS)
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

@Test func standaloneMockAdvancesSequencesByCountryAndCanTruncateResponses() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-mocks-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let definition = #"""
    {"schemaVersion":1,"routes":[
      {"method":"GET","target":"/checkout?page=2","responses":[{"status":200,"body":"fallback"}]},
      {"method":"GET","target":"/checkout?page=2","country":"ES","responses":[
        {"status":429,"body":"wait","headers":{"retry-after":"1"}},
        {"status":200,"body":"restored"}]},
      {"method":"GET","target":"/partial","responses":[{"status":200,"body":"abcdef","partialBodyBytes":3}]}
    ]}
    """#
    try Data(definition.utf8).write(to: file)
    let server = try StandaloneMockServer(file: file)
    defer { withExtendedLifetime(server) {} }
    let origin = try ProxyOrigin(server.address)
    func get(_ target: String, headers: String = "") throws -> String {
        let request = "GET \(target) HTTP/1.1\r\nHost: \(origin.authority)\r\n\(headers)\r\n"
        return String(decoding: try LocalHTTP.exchange(port: origin.port, request: request,
            deadline: lab_now_ms() + 2_000), as: UTF8.self)
    }
    let delayed = try get("/checkout?page=2", headers: "X-Test-Country: ES\r\n")
    #expect(delayed.contains("429 "))
    #expect(delayed.contains("retry-after: 1"))
    #expect(try get("/checkout?page=2").hasSuffix("fallback"))
    #expect(try get("/checkout?page=2", headers: "X-Test-Country: ES\r\n").hasSuffix("restored"))
    #expect(try get("/checkout?page=2", headers: "X-Test-Country: ES\r\n").hasSuffix("restored"))
    let partial = try get("/partial")
    #expect(partial.contains("Content-Length: 6\r\n"))
    #expect(partial.hasSuffix("\r\n\r\nabc"))
}

@Test func capturedRequestCanBecomeTestedJSONMock() throws {
    let demo = try ProxyDemo()
    let origin = demo.origin
    let recorded = try demo.proxy.replay(ProxyRequest(method: "GET", url: "\(origin)/echo?secret=hidden"))
    var draft = CaptureMockDraft(exchange: recorded)
    #expect(draft.hasQuery)
    #expect(draft.request.url == "\(origin)/echo")
    #expect(draft.originalText?.hasPrefix("GET /echo") == true)
    #expect(draft.request.headers.isEmpty)

    draft.status = 429
    draft.body = #"{"error":"Too Many Requests"}"#
    draft.contentType = .json
    draft.delayMilliseconds = 75
    let source = try draft.appending(to: "[]")
    let dryRun = try ScriptDryRun.run(script: source, request: draft.request, upstreamStatus: draft.originalStatus,
                      upstreamText: draft.originalText ?? "", allowedOrigins: [origin])
    #expect(dryRun.mocked)
    #expect(dryRun.status == 429)
    #expect(dryRun.responseText == draft.body)
    #expect(dryRun.delayMilliseconds == 75)
    #expect(!source.contains("secret"))
    try demo.proxy.replaceRules([], script: ProxyScript.compile(source))

    let encoded = Data("\(DevelopmentProxy.username):\(demo.proxy.password)".utf8).base64EncodedString()
    let wire = "GET \(origin)/echo?different=yes HTTP/1.1\r\nHost: \(origin.authority)\r\nProxy-Authorization: Basic \(encoded)\r\n\r\n"
    let bytes = try LocalHTTP.exchange(port: demo.proxy.port, request: wire, deadline: lab_now_ms() + 8_000)
    let response = String(decoding: bytes, as: UTF8.self)
    #expect(response.hasPrefix("HTTP/1.1 429"))
    #expect(response.contains("content-type: application/json\r\n"))
    #expect(response.hasSuffix(draft.body))
    #expect(demo.proxy.exchanges.first?.elapsedMilliseconds ?? 0 >= 75)
    let unaffected = try demo.proxy.replay(ProxyRequest(method: "POST", url: "\(origin)/echo"))
    #expect(!unaffected.mocked)

    draft.delayMilliseconds = 2_001
    #expect(throws: ProxyError.self) { try draft.makeRule() }
}

@Test func captureMockDoesNotUseUnavailableOrTruncatedBodies() throws {
    let origin = try ProxyOrigin("https://test.invalid")
    func captured(preview: String?, bytes: Int) -> ProxyExchange {
        ProxyExchange(source: .client, method: "GET", origin: origin, path: "/v1", hasQuery: false,
            status: 200, startedAt: Date(timeIntervalSince1970: 0), elapsedMilliseconds: 12, requestBytes: 0, responseBytes: bytes,
            mocked: false, requestHeaderNames: [], responseHeaderNames: [], requestPreview: nil,
            responsePreview: preview, responseBeforeRulesPreview: nil, draft: nil)
    }

    let omitted = CaptureMockDraft(exchange: captured(preview: nil, bytes: 42))
    #expect(omitted.originalText == nil)
    #expect(omitted.body.isEmpty)

    let display = String(repeating: "a", count: ProxyHTTP.previewLimit) + "\n[preview truncated]"
    let truncated = CaptureMockDraft(exchange: captured(preview: display, bytes: display.utf8.count))
    #expect(truncated.originalText == nil)
    #expect(truncated.body.isEmpty)
    #expect(try ProxyScript.compile(truncated.appending(to: "[\n" + ProxyScript.example.dropFirst()))
        .count == 2)
}
#endif
