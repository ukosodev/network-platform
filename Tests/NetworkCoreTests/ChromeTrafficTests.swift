#if os(macOS)
import Testing
@testable import NetworkCore

@Test func chromeTrafficScopesRequestsAndOmitsQueries() throws {
    let origin = try ProxyOrigin("https://example.test")
    var traffic = ChromeTraffic(origin: origin)
    for (id, url) in [("selected", "https://example.test/api?token=hidden"),
                      ("other", "https://other.example.test/api"),
                      ("wrong-port", "https://example.test:444/api")] {
        traffic.receive("Network.requestWillBeSent", parameters: [
            "requestId": id, "timestamp": 1.0,
            "request": ["url": url, "method": "GET", "headers": ["Authorization": "secret"]]
        ])
        traffic.receive("Network.responseReceived", parameters: ["requestId": id, "response": ["status": 200]])
        traffic.receive("Network.loadingFinished", parameters: ["requestId": id, "timestamp": 1.125, "encodedDataLength": 120])
    }
    let record = try #require(traffic.exchanges.first)
    #expect(traffic.exchanges.count == 1)
    #expect(record.origin == origin)
    #expect(record.path == "/api")
    #expect(record.status == 200)
    #expect(record.milliseconds == 125)
    #expect(record.transferredBytes == 120)
}

@Test func chromeTrafficCanIncludeOtherOriginsAndTracksRedirects() throws {
    var traffic = ChromeTraffic(origin: nil)
    traffic.receive("Network.requestWillBeSent", parameters: [
        "requestId": "request", "timestamp": 1.0, "request": ["url": "https://first.example.test/", "method": "GET"]
    ])
    traffic.receive("Network.requestWillBeSent", parameters: [
        "requestId": "request", "timestamp": 2.0, "redirectResponse": ["status": 302],
        "request": ["url": "https://second.example.test/target", "method": "GET"]
    ])
    traffic.receive("Network.loadingFailed", parameters: ["requestId": "request", "timestamp": 3.0])
    #expect(traffic.exchanges.map(\.result) == ["Redirected", "Failed"])
    #expect(traffic.exchanges.map(\.origin.host) == ["first.example.test", "second.example.test"])
    #expect(traffic.exchanges.first?.status == 302)
    traffic.clear()
    #expect(traffic.exchanges.isEmpty)
}
#endif
