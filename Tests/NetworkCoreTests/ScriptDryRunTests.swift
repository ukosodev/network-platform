#if os(macOS)
import Foundation
import Testing
@testable import NetworkCore

@Test func scriptDryRunMatchesExactOriginMethodAndPathWithoutForwarding() throws {
    let origin = try ProxyOrigin("https://api.example.invalid")
    let alternate = try ProxyOrigin("https://api.example.invalid:444")
    let script = """
    [
      {"origin":"https://api.example.invalid","method":"POST","path":"/echo","action":"requestHeader","header":"X-Mode","value":"updated"},
      {"origin":"https://api.example.invalid","path":"/echo","action":"responseHeader","header":"X-Result","value":"mock"},
      {"origin":"https://api.example.invalid","path":"/echo","action":"responseBody","value":"replacement"},
      {"origin":"https://api.example.invalid","method":"GET","path":"/echo","action":"mock","status":201,"value":"wrong method"},
      {"origin":"https://api.example.invalid","path":"/echo/v2","action":"mock","status":201,"value":"wrong path"},
      {"origin":"https://api.example.invalid:444","path":"/echo","action":"mock","status":201,"value":"wrong origin"}
    ]
    """
    let request = ProxyRequest(method: "POST", url: "https://api.example.invalid/echo?token=hidden", headers: [
        ProxyHeader(name: "connection", value: "x-hop"),
        ProxyHeader(name: "x-hop", value: "local only"),
        ProxyHeader(name: "x-mode", value: "original"),
        ProxyHeader(name: "content-type", value: "application/json")
    ])
    let result = try ScriptDryRun.run(script: script, request: request, upstreamStatus: 200,
                                      upstreamText: "synthetic", allowedOrigins: [origin, alternate])
    #expect(result.matchedRules.count == 3)
    #expect(result.requestHeaderNames == ["content-type", "x-mode"])
    #expect(result.changedRequestHeaderNames == ["x-mode"])
    #expect(result.responseHeaderNames == ["content-type", "x-result"])
    #expect(result.changedResponseHeaderNames == ["x-result"])
    #expect(result.status == 200)
    #expect(!result.mocked)
    #expect(result.responseText == "replacement")
}

@Test func scriptDryRunMirrorsMockPrecedenceAndBodylessResponses() throws {
    let origin = try ProxyOrigin("https://api.example.invalid")
    let scope: Set<ProxyOrigin> = [origin]
    let script = """
    [
      {"origin":"https://api.example.invalid","path":"/item","action":"requestHeader","header":"X-Skipped","value":"after mock"},
      {"origin":"https://api.example.invalid","path":"/item","action":"responseHeader","header":"X-Result","value":"set"},
      {"origin":"https://api.example.invalid","path":"/item","action":"mock","status":418,"value":"second mock"}
    ]
    """
    let manual = try ProxyRule(origin: origin, path: "/item", action: .mock(status: 200, body: "first mock"))
    let head = ProxyRequest(method: "HEAD", url: "https://api.example.invalid/item")
    let result = try ScriptDryRun.run(script: script, request: head, upstreamStatus: 403,
                                      upstreamText: "synthetic", allowedOrigins: scope, rules: [manual])
    #expect(result.matchedRules.count == 4)
    #expect(result.status == 200)
    #expect(result.mocked)
    #expect(result.responseText.isEmpty)
    #expect(result.requestHeaderNames.isEmpty)
    #expect(result.changedResponseHeaderNames == ["x-result"])

    for status in [204, 205, 304] {
        let get = ProxyRequest(method: "GET", url: "https://api.example.invalid/item")
        let empty = try ScriptDryRun.run(script: "[]", request: get, upstreamStatus: status,
                                         upstreamText: "ignored", allowedOrigins: scope)
        #expect(empty.responseText.isEmpty)
        #expect(empty.status == status)
        #expect(!empty.mocked)
    }
}

@Test func scriptDryRunRejectsAnyOutOfScopeOriginAndInvalidFixtureStatus() throws {
    let origin = try ProxyOrigin("https://api.example.invalid")
    let request = ProxyRequest(method: "GET", url: "https://api.example.invalid/item")
    #expect(throws: ProxyError.notAllowed) {
        try ScriptDryRun.run(script: "[]", request: request, upstreamStatus: 200,
                             upstreamText: "synthetic", allowedOrigins: [])
    }

    let outside = """
    [{"origin":"http://outside.invalid","path":"/ignored","action":"mock","status":200,"value":"out of scope"}]
    """
    #expect(throws: ProxyError.notAllowed) {
        try ScriptDryRun.run(script: outside, request: request, upstreamStatus: 200,
                             upstreamText: "synthetic", allowedOrigins: [origin])
    }
    #expect(throws: ProxyError.invalidRule("Use a final response status between 200 and 599.")) {
        try ScriptDryRun.run(script: "[]", request: request, upstreamStatus: 101,
                             upstreamText: "synthetic", allowedOrigins: [origin])
    }
}

@Test func scriptDryRunReportsLiveErrorWhenResponseHeadersExceedLimit() throws {
    let origin = try ProxyOrigin("https://api.example.invalid")
    let request = ProxyRequest(method: "GET", url: "https://api.example.invalid/item")
    let headerValue = String(repeating: "a", count: 4_096)
    let rules = try (1...4).map { index in
        try ProxyRule(origin: origin, path: "/item", action: .responseHeader(
            ProxyHeader(name: "x-large-\(index)", value: headerValue)
        ))
    }
    let result = try ScriptDryRun.run(script: "[]", request: request, upstreamStatus: 200,
                                     upstreamText: "synthetic", allowedOrigins: [origin], rules: rules)
    #expect(result.matchedRules.count == 4)
    #expect(result.status == 502)
    #expect(result.responseHeaderNames.isEmpty)
    #expect(result.responseText.isEmpty)
}
#endif
