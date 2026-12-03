#if os(macOS)
import Foundation
import LoopbackSockets
import ProxyTransport
import Testing
@testable import NetworkCore

private func client(_ proxy: DevelopmentProxy, method: String = "GET", target: String, host: String,
                    headers: String = "", body: String = "", authorized: Bool = true) throws -> String {
    let encoded = Data("\(DevelopmentProxy.username):\(proxy.password)".utf8).base64EncodedString()
    let auth = authorized ? "Proxy-Authorization: Basic \(encoded)\r\n" : ""
    let message = "\(method) \(target) HTTP/1.1\r\nHost: \(host)\r\n\(auth)\(headers)\r\n\(body)"
    return try String(decoding: LocalHTTP.exchange(port: proxy.port, request: message,
                                                    deadline: lab_now_ms() + 8_000), as: UTF8.self)
}

@Test func forwardsHTTPAndCapturesTraffic() throws {
    let demo = try ProxyDemo()
    let origin = demo.origin
    let response = try client(demo.proxy, method: "POST", target: "\(origin)/echo?secret=hidden", host: origin.authority,
        headers: "Authorization: Bearer hidden\r\nConnection: x-demo\r\nX-Demo: must-not-forward\r\nContent-Length: 3\r\n",
        body: "abc")
    #expect(response.contains("200 OK"))
    #expect(response.hasSuffix("POST /echo\nx-demo: (unset)\nabc"))
    let exchange = try #require(demo.proxy.exchanges.first)
    #expect(exchange.path == "/echo")
    #expect(exchange.hasQuery)
    #expect(exchange.requestPreview == "abc")
    #expect(exchange.responsePreview?.hasSuffix("abc") == true)
    #expect(exchange.draft == nil)
    #expect(!exchange.requestHeaderNames.contains("proxy-authorization"))
    demo.proxy.clear()
    #expect(demo.proxy.exchanges.isEmpty)
}

@Test func deniesUnauthenticatedOutOfScopeAndAmbiguousRequests() throws {
    let demo = try ProxyDemo()
    let origin = demo.origin
    let proxy = demo.proxy
    #expect(try client(proxy, target: "\(origin)/", host: origin.authority, authorized: false).contains("407 "))
    #expect(try client(proxy, target: "\(origin)/", host: "example.invalid").contains("403 "))
    #expect(try client(proxy, target: "http://example.invalid/", host: "example.invalid").contains("403 "))
    #expect(try client(proxy, target: "\(origin)/", host: origin.authority,
                       headers: "Content-Length: 0\r\nContent-Length: 1\r\n").contains("400 "))
    #expect(try client(proxy, target: "\(origin)/", host: origin.authority,
                       headers: "Content-Length: 1048577\r\n").contains("413 "))
    #expect(proxy.exchanges.isEmpty)
}

@Test func modifiesTrafficAndMocksWithoutReachingUpstream() throws {
    let demo = try ProxyDemo()
    let origin = demo.origin
    let mockOrigin = try ProxyOrigin("http://mock.invalid:9241")
    let proxy = try DevelopmentProxy(origins: [origin, mockOrigin], capturePreviews: true)
    try proxy.replaceRules([
        ProxyRule(origin: origin, method: "POST", path: "/echo", action: .requestHeader(.init(name: "x-demo", value: "rewritten"))),
        ProxyRule(origin: origin, path: "/echo", action: .responseHeader(.init(name: "x-result", value: "applied"))),
        ProxyRule(origin: origin, path: "/rewrite", action: .responseBody("replacement")),
        ProxyRule(origin: mockOrigin, path: "/mock", action: .mock(status: 201, body: "mocked"))
    ], script: [])
    let response = try client(proxy, method: "POST", target: "\(origin)/echo", host: origin.authority,
                              headers: "Content-Length: 4\r\n", body: "test")
    #expect(response.contains("x-result: applied\r\n"))
    #expect(response.hasSuffix("POST /echo\nx-demo: rewritten\ntest"))
    #expect(try client(proxy, target: "\(origin)/rewrite", host: origin.authority).hasSuffix("replacement"))
    let rewritten = try #require(proxy.exchanges.first)
    #expect(rewritten.responseBeforeRulesPreview?.hasPrefix("GET /rewrite") == true)
    #expect(rewritten.responsePreview == "replacement")
    let metadataOnly = try DevelopmentProxy(origins: [origin])
    let replacements = try [ProxyRule(origin: origin, path: "/rewrite", action: .responseBody("replacement"))]
    try metadataOnly.replaceRules(replacements, script: [])
    _ = try client(metadataOnly, target: "\(origin)/rewrite", host: origin.authority)
    #expect(metadataOnly.exchanges.first?.responseBeforeRulesPreview == nil)
    #expect(metadataOnly.exchanges.first?.responsePreview == nil)
    let mock = try proxy.replay(ProxyRequest(method: "GET", url: "\(mockOrigin)/mock"))
    #expect(mock.mocked)
    #expect(mock.status == 201)
    #expect(mock.responsePreview == "mocked")
}

@Test func opensAnEditableDraftAndReplaysThroughTheSameScope() throws {
    let demo = try ProxyDemo()
    let origin = demo.origin
    _ = try client(demo.proxy, method: "POST", target: "\(origin)/echo", host: origin.authority,
                   headers: "Authorization: Bearer private\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n",
                   body: "old")
    var draft = try #require(demo.proxy.exchanges.first?.draft)
    #expect(draft.headers.map(\.name) == ["content-type"])
    draft.body = Data("new".utf8)
    draft.url = "\(origin)/updated"
    let exchange = try demo.proxy.replay(draft)
    #expect(exchange.source == .replay)
    #expect(exchange.responsePreview?.hasSuffix("POST /updated\nx-demo: (unset)\nnew") == true)
    draft.url = "http://example.invalid/"
    #expect(throws: ProxyError.self) { try demo.proxy.replay(draft) }
}

@Test func rewritesPathBodyAndStatusAndBlocksBeforeForwarding() throws {
    let targets = Locked<[String]>([])
    let server = try LocalListener(timeout: 2_000) { socket, deadline in
        let channel = ProxyChannel(socket: socket, deadline: deadline)
        guard let request = try? channel.readRequest() else { return }
        targets.withValue { $0.append(request.target) }
        let response = ProxyResponse(status: 200, body: request.body)
        _ = channel.send(response.wire(method: request.method))
    }
    defer { withExtendedLifetime(server) {} }
    let origin = try ProxyOrigin("http://127.0.0.1:\(server.port)")
    let proxy = try DevelopmentProxy(origins: [origin])
    let rules = try [
        ProxyRule(origin: origin, method: "POST", path: "/old", action: .requestPath("/new")),
        ProxyRule(origin: origin, method: "POST", path: "/old", action: .requestBody("replacement")),
        ProxyRule(origin: origin, path: "/old", action: .responseStatus(201)),
        ProxyRule(origin: origin, path: "/blocked", action: .mock(status: 200, body: "unexpected")),
        ProxyRule(origin: origin, path: "/blocked", action: .block),
        ProxyRule(origin: origin, path: "/blocked", action: .responseStatus(200))
    ]
    let serialized = String(decoding: try ProxyScript.export(rules), as: UTF8.self)
    try proxy.replaceRules([], script: ProxyScript.compile(serialized))
    let wire = try client(proxy, method: "POST", target: "\(origin)/old?kept=1", host: origin.authority,
                          headers: "Content-Length: 3\r\n", body: "old")
    #expect(wire.contains("201 "))
    #expect(wire.hasSuffix("replacement"))
    #expect(try client(proxy, target: "\(origin)/blocked", host: origin.authority).contains("403 "))
    #expect(targets.withValue { $0 } == ["/new?kept=1"])

    let request = ProxyRequest(method: "POST", url: "\(origin)/old?kept=1")
    let dryRun = try ScriptDryRun.run(script: serialized, request: request, upstreamStatus: 200,
                                      upstreamText: "synthetic", allowedOrigins: [origin])
    #expect(dryRun.requestPath == "/new")
    #expect(dryRun.requestBytes == 11)
    #expect(dryRun.status == 201)
    #expect(throws: ProxyError.self) {
        try ProxyRule(origin: origin, path: "/old", action: .requestPath("//outside.invalid/path"))
    }
}

@Test func mapRemoteRequiresConfiguredOriginAndDoesNotCarryOriginalRequestHeadersOrQuery() throws {
    let observed = Locked<IncomingRequest?>(nil)
    let destination = try LocalListener(timeout: 2_000) { socket, deadline in
        let channel = ProxyChannel(socket: socket, deadline: deadline)
        guard let request = try? channel.readRequest() else { return }
        observed.withValue { $0 = request }
        _ = channel.send(ProxyResponse(status: 200).wire(method: request.method))
    }
    defer { withExtendedLifetime(destination) {} }
    let source = try ProxyOrigin("http://source.invalid")
    let remote = try ProxyOrigin("http://127.0.0.1:\(destination.port)")
    let rule = try ProxyRule(origin: source, method: "GET", path: "/old",
                             action: .mapRemote("\(remote)/new?explicit=1"))
    let limited = try DevelopmentProxy(origins: [source])
    #expect(throws: ProxyError.notAllowed) { try limited.replaceRules([rule], script: []) }
    let proxy = try DevelopmentProxy(origins: [source, remote])
    let data = try ProxyScript.export([rule])
    try proxy.replaceRules([], script: ProxyScript.compile(String(decoding: data, as: UTF8.self)))
    let result = try client(proxy, target: "\(source)/old?private=1", host: source.authority,
                            headers: "Authorization: Bearer private\r\nCookie: session=private\r\nX-Demo: hidden\r\n")
    #expect(result.contains("200 "))
    let incoming = try #require(observed.withValue { $0 })
    #expect(incoming.target == "/new?explicit=1")
    #expect(incoming.values("authorization").isEmpty)
    #expect(incoming.values("cookie").isEmpty)
    #expect(incoming.values("x-demo").isEmpty)

    let sameScopeMock = try ProxyRule(origin: source, path: "/old", action: .mock(status: 200, body: "a"))
    let differentCountryMock = try ProxyRule(origin: source, path: "/old", country: "ES", action: .mock(status: 200, body: "b"))
    #expect(ProxyRule.conflicts(in: [rule, sameScopeMock, differentCountryMock]).count == 1)
}

@Test func declarativeScriptRejectsExecutableSourceAndUnknownActions() throws {
    #expect(throws: ProxyError.self) { try ProxyScript.compile("fetch('http://example.invalid')") }
    let unsupported = ProxyScript.example.replacingOccurrences(of: "\"mock\"", with: "\"shell\"")
    #expect(throws: ProxyError.self) { try ProxyScript.compile(unsupported) }
}

@Test func declarativeScriptOnlyAffectsRequestsInScope() throws {
    let demo = try ProxyDemo()
    let script = ProxyScript.example.replacingOccurrences(of: "http://127.0.0.1:8080", with: demo.origin.description)
    let compiled = try ProxyScript.compile(script)
    try demo.proxy.replaceRules([], script: compiled)
    let exchange = try demo.proxy.replay(ProxyRequest(method: "GET", url: "\(demo.origin)/script"))
    #expect(exchange.mocked)
    #expect(exchange.responsePreview == "Hello from the script editor")
    #expect(try !demo.proxy.replay(ProxyRequest(method: "GET", url: "\(demo.origin)/script-other")).mocked)
    let otherOrigin = try ProxyScript.compile(ProxyScript.example.replacingOccurrences(of: "http://127.0.0.1:8080", with: "http://example.invalid"))
    #expect(throws: ProxyError.self) { try demo.proxy.replaceRules([], script: otherOrigin) }
    #expect(try demo.proxy.replay(ProxyRequest(method: "GET", url: "\(demo.origin)/script")).mocked)
}

@Test func inspectorDefaultsToMetadataAndStopsListening() throws {
    let demo = try ProxyDemo()
    let proxy = try DevelopmentProxy(origins: [demo.origin])
    let result = try proxy.replay(ProxyRequest(method: "POST", url: "\(demo.origin)/private", body: Data("private".utf8)))
    #expect(result.status == 200)
    #expect(result.requestPreview == nil)
    #expect(result.responsePreview == nil)
    #expect(result.draft == nil)
    proxy.stop()
    #expect(proxy.exchanges.isEmpty)
    #expect(throws: LabError.self) { try client(proxy, target: "\(demo.origin)/", host: demo.origin.authority) }
}

private struct TLSFixture {
    static let password = "test-fixture"
    let identity: Data
    let ca: String

    init(directory: URL, name: String, hostname: String) throws {
        func path(_ file: String) -> String { directory.appendingPathComponent("\(name)-\(file)").path }
        let rootConfig = """
        [req]
        distinguished_name = dn
        [dn]
        [v3_ca]
        basicConstraints = critical,CA:TRUE
        keyUsage = critical,keyCertSign,cRLSign
        """
        try Data(rootConfig.utf8).write(to: URL(fileURLWithPath: path("root.cnf")))
        let san = hostname == "8.8.8.8" ? "IP" : "DNS"
        let ext = "subjectAltName=\(san):\(hostname)\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth"
        try Data(ext.utf8).write(to: URL(fileURLWithPath: path("leaf.ext")))
        _ = try run("/usr/bin/openssl", ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=\(name) Test CA", "-keyout", path("ca.key"), "-out", path("ca.pem"),
            "-config", path("root.cnf"), "-extensions", "v3_ca"])
        _ = try run("/usr/bin/openssl", ["req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=\(hostname)",
            "-keyout", path("leaf.key"), "-out", path("leaf.csr"), "-config", path("root.cnf")])
        _ = try run("/usr/bin/openssl", ["x509", "-req", "-in", path("leaf.csr"), "-CA", path("ca.pem"),
            "-CAkey", path("ca.key"), "-CAcreateserial", "-out", path("leaf.pem"), "-days", "1", "-extfile", path("leaf.ext")])
        _ = try run("/usr/bin/openssl", ["pkcs12", "-export", "-inkey", path("leaf.key"), "-in", path("leaf.pem"),
            "-out", path("leaf.p12"), "-passout", "pass:\(Self.password)"])
        identity = try Data(contentsOf: URL(fileURLWithPath: path("leaf.p12")))
        ca = path("ca.pem")
    }
}

private struct CommandFailure: Error, CustomStringConvertible {
    let description: String
}

private func run(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else { throw CommandFailure(description: text) }
    return text
}

@Test func interceptsOnlyConfiguredHTTPSAndVerifiesUpstreamTrust() throws {
    guard #available(macOS 15, *) else { return }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-tls-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let upstream = try TLSFixture(directory: directory, name: "upstream", hostname: "localhost")
    let downstream = try TLSFixture(directory: directory, name: "downstream", hostname: "localhost")
    let identity = try TLSIdentityForFixture(upstream.identity)
    let server = try LocalListener(concurrency: 2, timeout: 5_000) { socket, deadline in
        guard let tls = proxy_tls_accept(socket, deadline, identity.reference) else { return }
        defer { proxy_tls_close(tls) }
        let channel = ProxyChannel(socket: socket, deadline: deadline, tls: tls)
        guard (try? channel.readRequest()) != nil else { return }
        _ = channel.send(ProxyResponse(status: 200, body: Data("real HTTPS upstream".utf8)).wire(method: "GET"))
    }
    let origin = try ProxyOrigin("https://localhost:\(server.port)")
    let alternate = try ProxyOrigin("https://127.0.0.1:\(server.port)")
    func session(_ ca: String?, _ allowed: ProxyOrigin = origin) throws -> DevelopmentProxy {
        try DevelopmentProxy(origins: [allowed], tls: [allowed: ProxyTLSConfiguration(identity: downstream.identity,
            password: TLSFixture.password, upstreamCAFile: ca)], capturePreviews: true)
    }
    let proxy = try session(upstream.ca)
    let body = try run("/usr/bin/curl", ["-q", "--silent", "--show-error", "--fail", "--max-time", "10",
        "--noproxy", "", "--proxy", "http://127.0.0.1:\(proxy.port)", "--proxy-user",
        "\(DevelopmentProxy.username):\(proxy.password)", "--cacert", downstream.ca, "\(origin)/secure"])
    #expect(body == "real HTTPS upstream")
    #expect(proxy.exchanges.first?.responsePreview == body)
    #expect(try client(proxy, method: "CONNECT", target: alternate.authority, host: alternate.authority).contains("403 "))
    let automatic = try DevelopmentProxy(origins: [], tls: [:], capturePreviews: false,
                                          requiresPassword: false, capturesPublicTraffic: true)
    let tunneled = try run("/usr/bin/curl", ["-q", "--silent", "--show-error", "--fail", "--max-time", "10",
        "--noproxy", "", "--proxy", "http://127.0.0.1:\(automatic.port)",
        "--cacert", upstream.ca, "\(origin)/secure"])
    #expect(tunneled == "real HTTPS upstream")
    #expect(automatic.exchanges.count == 1)
    #expect(automatic.exchanges.first?.status == 200)
    #expect(automatic.exchanges.first?.isEncryptedTunnel == true)
    let untrusted = try session(downstream.ca)
    #expect(try untrusted.replay(ProxyRequest(method: "GET", url: "\(origin)/secure")).status == 502)
    let mismatched = try session(upstream.ca, alternate)
    #expect(try mismatched.replay(ProxyRequest(method: "GET", url: "\(alternate)/secure")).status == 502)
}

@Test func warpSOCKSForwardsHTTPSWithoutDisablingCertificateChecks() throws {
    guard #available(macOS 15, *) else { return }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-warp-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let server = try TLSFixture(directory: directory, name: "warp-server", hostname: "8.8.8.8")
    let wrong = try TLSFixture(directory: directory, name: "wrong-root", hostname: "localhost")
    let identity = try TLSIdentityForFixture(server.identity)
    let connections = Locked(0)
    let socks = try LocalListener(concurrency: 2, timeout: 5_000) { socket, deadline in
        guard acceptSOCKSTestConnection(socket: socket, deadline: deadline) else { return }
        connections.withValue { $0 += 1 }
        guard let tls = proxy_tls_accept(socket, deadline, identity.reference) else { return }
        defer { proxy_tls_close(tls) }
        let channel = ProxyChannel(socket: socket, deadline: deadline, tls: tls)
        guard (try? channel.readRequest())?.target == "/safe" else { return }
        _ = channel.send(ProxyResponse(status: 200, body: Data("secure through SOCKS".utf8)).wire(method: "GET"))
    }

    let origin = try ProxyOrigin("https://8.8.8.8:8443")
    let automatic = try DevelopmentProxy(origins: [], tls: [:], capturePreviews: false,
                                          requiresPassword: false, capturesPublicTraffic: true, warpPort: socks.port)
    let result = try run("/usr/bin/curl", ["-q", "--silent", "--show-error", "--fail", "--max-time", "10",
        "--noproxy", "", "--proxy", "http://127.0.0.1:\(automatic.port)",
        "--cacert", server.ca, "\(origin)/safe"])
    #expect(result == "secure through SOCKS")
    #expect(automatic.exchanges.first?.status == 200)

    let request = ProxyRequest(method: "GET", url: "\(origin)/safe")
    let forwarded = try ProxyUpstream.forward(request, origin: origin, target: "/safe", certificateAuthority: server.ca,
                                               publicOnly: true, warpPort: socks.port)
    #expect(String(decoding: forwarded.body, as: UTF8.self) == result)
    #expect(throws: ProxyError.badGateway) {
        try ProxyUpstream.forward(request, origin: origin, target: "/safe", certificateAuthority: wrong.ca,
                                  publicOnly: true, warpPort: socks.port)
    }
    #expect(connections.withValue { $0 } == 3)

    let rejectingSOCKS = try LocalListener(concurrency: 1, timeout: 2_000) { socket, deadline in
        _ = acceptSOCKSTestConnection(socket: socket, deadline: deadline, reply: 5)
    }
    let unavailable = try DevelopmentProxy(origins: [], tls: [:], capturePreviews: false,
                                            requiresPassword: false, capturesPublicTraffic: true,
                                            warpPort: rejectingSOCKS.port)
    let refused = try client(unavailable, method: "CONNECT", target: origin.authority,
                             host: origin.authority, authorized: false)
    #expect(refused.hasPrefix("HTTP/1.1 502 "))
    #expect(unavailable.exchanges.first?.status == 502)

}

private func acceptSOCKSTestConnection(socket: Int32, deadline: Int64, reply: UInt8 = 0) -> Bool {
    func receive(_ size: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: size)
        var copied = 0
        while copied < size {
            let count = bytes.withUnsafeMutableBytes { lab_receive(socket, $0.baseAddress?.advanced(by: copied), size - copied, deadline) }
            guard count > 0 else { return nil }
            copied += count
        }
        return bytes
    }
    func send(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { lab_send(socket, $0.baseAddress, bytes.count, deadline) == 0 }
    }
    guard let greeting = receive(2), greeting[0] == 5,
          receive(Int(greeting[1]))?.contains(0) == true, send([5, 0]),
          let request = receive(4), request.prefix(3).elementsEqual([5, 1, 0]) else { return false }
    if request[3] == 1 {
        guard receive(4) == [8, 8, 8, 8] else { return false }
    } else {
        guard request[3] == 3, let length = receive(1)?.first,
              receive(Int(length)) == Array("8.8.8.8".utf8) else { return false }
    }
    guard receive(2) == [0x20, 0xfb] else { return false } // 8443
    return send([5, reply, 0, 1, 127, 0, 0, 1, 0, 0])
}

@Test func generatedInspectionCapturesAppDetailsAndKeepsCredentialsOutOfTheInspector() throws {
    guard #available(macOS 15, *) else { return }
    let origin = try ProxyOrigin("https://localhost:8443")
    let authority = try InspectionAuthority.make()
    let identity = try authority.identity(for: origin)
    let proxy = try DevelopmentProxy(origins: [], tls: [:], capturePreviews: false,
                                     requiresPassword: false, capturesPublicTraffic: true)
    try proxy.enableHTTPSInspection(for: origin, identity: identity)
    proxy.setHTTPSInspectionDetails(true)
    try proxy.replaceRules([
        ProxyRule(origin: origin, method: "POST", path: "/app", action: .mock(status: 200, body: "test response")),
        ProxyRule(origin: origin, method: "POST", path: "/app",
                  action: .responseHeader(ProxyHeader(name: "x-request-id", value: "response-id")))
    ], script: [])

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-app-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let ca = directory.appendingPathComponent("authority.pem")
    let pem = "-----BEGIN CERTIFICATE-----\n" + authority.certificate.base64EncodedString(options: [.lineLength64Characters])
        + "\n-----END CERTIFICATE-----\n"
    try Data(pem.utf8).write(to: ca)
    let body = try run("/usr/bin/curl", ["-q", "--silent", "--show-error", "--fail", "--max-time", "10",
        "--noproxy", "", "--proxy", "http://127.0.0.1:\(proxy.port)", "--cacert", ca.path,
        "--header", "Authorization: Bearer synthetic-secret", "--header", "X-Request-ID: request-id",
        "--data", "test request", "\(origin)/app?mode=debug"])
    #expect(body == "test response")
    let exchange = try #require(proxy.exchanges.first)
    #expect(exchange.inspectedTarget == "/app?mode=debug")
    #expect(exchange.inspectedRequestHeaders.contains(ProxyHeader(name: "authorization", value: "[redacted]")))
    #expect(exchange.inspectedRequestHeaders.contains(ProxyHeader(name: "x-request-id", value: "request-id")))
    #expect(exchange.inspectedResponseHeaders.contains(ProxyHeader(name: "x-request-id", value: "response-id")))
    #expect(exchange.requestPreview == "test request")
    #expect(exchange.responsePreview == "test response")
}

private final class TLSIdentityForFixture: @unchecked Sendable {
    let reference: OpaquePointer

    init(_ data: Data) throws {
        reference = try #require(data.withUnsafeBytes {
            proxy_import_identity($0.baseAddress, $0.count, TLSFixture.password)
        })
    }

    deinit { proxy_free_identity(reference) }
}
#endif
