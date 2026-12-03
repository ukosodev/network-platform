#if os(macOS)
import Foundation
import JavaScriptCore
import LoopbackSockets
import ProxyTransport
import Testing
@testable import NetworkCore

@Test func systemPACOnlyRoutesExactHTTPAndHTTPSOrigins() throws {
    let captured = try Set([ProxyOrigin("http://demo.test"), ProxyOrigin("https://api.demo.test:4443")])
    let context = try #require(JSContext())
    context.evaluateScript(CapturePAC.script(origins: captured, proxyPort: 49001))
    #expect(context.exception == nil)
    let route = try #require(context.objectForKeyedSubscript("FindProxyForURL"))

    for url in ["http://demo.test/", "http://DEMO.TEST:80/one?id=2", "https://api.demo.test:4443/"] {
        #expect(route.call(withArguments: [url, ""])?.toString() == "PROXY 127.0.0.1:49001; DIRECT")
    }
    for url in ["http://demo.test.attacker.invalid/", "https://demo.test/", "http://demo.test:8080/",
                "https://api.demo.test/", "http://api.demo.test:4443/", "ftp://demo.test/"] {
        #expect(route.call(withArguments: [url, ""])?.toString() == "DIRECT")
    }
}

@Test func systemProxyRestorePreservesConcurrentChanges() throws {
    let pac = "http://127.0.0.1:49001/session/proxy.pac"
    let original: [String: Any] = [ProxyPreferenceChange.enabled: 0, "ExceptionsList": ["localhost"]]
    let change = try ProxyPreferenceChange(serviceID: "test-service", configuration: original)
    var current = ProxyPreferenceChange.installing(pac, into: original)
    #expect(ProxyPreferenceChange.hasEnabledProxy(current))
    #expect(ProxyPreferenceChange.hasEnabledProxy(["__SCOPED__": ["en0": ["HTTPEnable": 1]]]))
    #expect(!ProxyPreferenceChange.hasEnabledProxy(original))

    current["ExceptionsList"] = ["localhost", "new.example"]
    let candidate = try change.restoring(pac, in: current)
    let restored = try #require(candidate)
    #expect(restored[ProxyPreferenceChange.url] == nil)
    #expect(restored[ProxyPreferenceChange.enabled] as? Int == 0)
    #expect(restored["ExceptionsList"] as? [String] == ["localhost", "new.example"])
    current[ProxyPreferenceChange.url] = "https://proxy.example/other.pac"
    #expect(try change.restoring(pac, in: current) == nil)
}

@Test func systemProxyAcceptsAnUnconfiguredBrowserOnlyForSelectedOrigins() throws {
    let demo = try ProxyDemo()
    let proxy = try DevelopmentProxy(origins: [demo.origin], tls: [:], capturePreviews: false, requiresPassword: false)
    let origin = demo.origin
    func request(_ origin: ProxyOrigin) throws -> String {
        let wire = "GET \(origin)/echo HTTP/1.1\r\nHost: \(origin.authority)\r\n\r\n"
        return try String(decoding: LocalHTTP.exchange(port: proxy.port, request: wire,
                        deadline: lab_now_ms() + 8_000), as: UTF8.self)
    }
    #expect(try request(origin).hasPrefix("HTTP/1.1 200"))
    #expect(try request(ProxyOrigin("http://outside.test")).hasPrefix("HTTP/1.1 403"))
    #expect(proxy.exchanges.count == 1)
    #expect(proxy.exchanges.first?.responsePreview == nil)
    withExtendedLifetime(demo) {}
}
#endif

#if os(macOS)
@Test func copiedCurlCommandOnlyContainsMethodAndShellQuotedURL() throws {
    let origin = try ProxyOrigin("https://example.test")
    let command = ProxyExchange.curlCommand(method: "POST", origin: origin, path: "/it's-safe")
    #expect(command == #"curl --globoff --request POST --url 'https://example.test:443/it'\''s-safe'"#)
}
#endif

#if os(macOS)
@Test func automaticPACRoutesWebTrafficAcrossPortsAndKeepsUnapprovedNetworksDirect() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
        function dnsResolve(host) { return host === 'intranet.example.com' ? '192.168.10.2' : null; }
        """)
    context.evaluateScript(CapturePAC.script(origins: [], proxyPort: 49001, capturesPublicTraffic: true))
    #expect(context.exception == nil)
    let route = try #require(context.objectForKeyedSubscript("FindProxyForURL"))
    for url in ["http://example.com/a", "https://cdn.example.com/", "https://example.com:443/a",
                "https://example.com:8443/", "http://localhost:3000/a", "http://192.168.0.1:8080/",
                "http://printer.local/", "https://[2606:4700::1111]:8443/", "http://[::1]:8000/"] {
        #expect(route.call(withArguments: [url, ""])?.toString() == "PROXY 127.0.0.1:49001; DIRECT")
    }
    for url in ["https://intranet.example.com/", "http://169.254.169.254/", "http://[fe80::1]/", "file:///test"] {
        #expect(route.call(withArguments: [url, ""])?.toString() == "DIRECT")
    }
}

@Test func warpPACDoesNotOfferDirectFallbackForProxiedRequests() throws {
    let context = try #require(JSContext())
    context.evaluateScript(CapturePAC.script(origins: [], proxyPort: 49001, capturesPublicTraffic: true,
                                             allowDirectFallback: false))
    let route = try #require(context.objectForKeyedSubscript("FindProxyForURL"))
    #expect(route.call(withArguments: ["https://example.com/", "example.com"])?.toString() == "PROXY 127.0.0.1:49001")
}

@Test func automaticProxyCapturesLocalHTTPWithoutAnOriginOrCredential() throws {
    let demo = try ProxyDemo()
    let proxy = try DevelopmentProxy(origins: [], tls: [:], capturePreviews: false,
                                     requiresPassword: false, capturesPublicTraffic: true)
    let origin = demo.origin
    let wire = "GET \(origin)/echo HTTP/1.1\r\nHost: \(origin.authority)\r\n\r\n"
    let received = try LocalHTTP.exchange(port: proxy.port, request: wire, deadline: lab_now_ms() + 8_000)
    let response = String(decoding: received, as: UTF8.self)
    #expect(response.contains("200 OK"))
    #expect(response.contains("GET /echo"))
    let exchange = try #require(proxy.exchanges.first)
    #expect(exchange.path == "/echo")
    #expect(exchange.status == 200)
    #expect(exchange.responsePreview == nil)
    #expect(try ProxyOrigin("https://[2606:4700:0:0:0:0:0:1111]:8443").description == "https://[2606:4700::1111]:8443")
    withExtendedLifetime(demo) {}
}

@Test func inspectionHostListDeduplicatesAndRejectsWildcardsAndCredentials() throws {
    let origins = try InspectionAuthority.parseHosts("API.example.com, localhost:8443\napi.example.com:443")
    #expect(origins.map(\.description) == ["https://api.example.com:443", "https://localhost:8443"])
    for value in ["*.example.com", "user@example.com", "example.com/path"] {
        #expect(throws: ProxyError.invalidOrigin) { try InspectionAuthority.parseHosts(value) }
    }
}

@Test func inspectionAuthorityIssuesIndependentLeafIdentitiesWithoutInstallingTrust() throws {
    guard #available(macOS 15, *) else { return }
    let authority = try InspectionAuthority.make()
    let first = try authority.identity(for: ProxyOrigin("https://one.example.com"))
    let second = try authority.identity(for: ProxyOrigin("https://two.example.com"))
    #expect(!authority.certificate.isEmpty)
    #expect(first.identity != second.identity)
    #expect(first.password != second.password)
    let reference = try #require(first.identity.withUnsafeBytes {
        proxy_import_identity($0.baseAddress, $0.count, first.password)
    })
    defer { proxy_free_identity(reference) }
    #expect(proxy_identity_copy_certificate(reference) != nil)
}
#endif
