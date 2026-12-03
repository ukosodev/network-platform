#if os(macOS)
import Foundation
import Testing
@testable import NetworkCore

@Test func jsonDiffMatchesSemanticValuesAndEscapesIgnoredPointers() throws {
    let before = #"{"b":2,"enabled":true,"a/b":{"~key":1},"array":[1,null],"remove":0}"#
    let after = #"{"enabled":1,"b":2.0,"a/b":{"~key":3},"array":[1,null,4],"add":"x"}"#
    let diff = try #require(TrafficJSONDiff.compare(before, after, ignoring: ["/a~1b/~0key"]))
    #expect(diff.map(\.path) == ["/add", "/array/2", "/enabled", "/remove"])
    #expect(diff.map(\.kind) == [.added, .added, .changed, .removed])
    #expect(TrafficJSONDiff.compare("{\"a\":1}", "{\"a\":1.0}")?.isEmpty == true)
    #expect(TrafficJSONDiff.compare("[1,2", "[1,2]") == nil)
    #expect(TrafficJSONDiff.compare("null", "false")?.first?.path == "")
    #expect(TrafficJSONDiff.compare("12345678901234567", "12345678901234568") == nil)
}

@Test func trafficFiltersCombineOriginPathMethodAndStatusClass() throws {
    let origin = try ProxyOrigin("https://api.example.test")
    let alternate = try ProxyOrigin("http://api.example.test:8080")
    func exchange(_ origin: ProxyOrigin, _ path: String, _ method: String, _ status: Int) -> ProxyExchange {
        ProxyExchange(source: .client, method: method, origin: origin, path: path, hasQuery: true,
                      status: status, startedAt: Date(timeIntervalSince1970: 0), elapsedMilliseconds: 1, requestBytes: 0, responseBytes: 2, mocked: false,
                      requestHeaderNames: ["test-secret"], responseHeaderNames: [],
                      requestPreview: "test-secret", responsePreview: nil, responseBeforeRulesPreview: nil, draft: nil)
    }

    let match = exchange(origin, "/v1/exchange", "POST", 201)
    let rows = [match, exchange(origin, "/v1/exchange", "POST", 409),
                exchange(origin, "/v1/exchange", "GET", 201),
                exchange(alternate, "/v1/exchange", "POST", 201)]
    var filter = TrafficFilter()
    filter.search = " HTTPS://API.EXAMPLE.TEST/V1/EXCHANGE "
    filter.method = "POST"
    filter.statusClass = .success
    #expect(filter.apply(to: rows).map(\.id) == [match.id])
    filter.search = "test-secret"
    #expect(filter.apply(to: rows).isEmpty)
}

@Test func trafficJSONFormattingPreservesNumbersAndEscapes() {
    let raw = #"{"number":922337203685477580812345,"array":[{},"escaped \" quote and \\ slash"],"same":1,"same":2}"#
    let formatted = TrafficBodyPreview.formattedJSON(raw)
    #expect(formatted == #"""
    {
      "number": 922337203685477580812345,
      "array": [
        {},
        "escaped \" quote and \\ slash"
      ],
      "same": 1,
      "same": 2
    }
    """#)
    #expect(TrafficBodyPreview.formattedJSON("[1, {") == nil)
    #expect(TrafficBodyPreview.formattedJSON("{} [preview truncated]") == nil)
}
#endif
