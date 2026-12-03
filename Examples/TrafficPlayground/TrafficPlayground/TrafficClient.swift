import Foundation
import Network
import Security

enum PlaygroundError: LocalizedError {
    case invalidOrigin, invalidResponse, responseTooLarge, timedOut, redirectDenied

    var errorDescription: String? {
        switch self {
        case .invalidOrigin: "Enter an HTTP or HTTPS origin, with no path or query."
        case .invalidResponse: "The connection did not return an HTTP response."
        case .responseTooLarge: "The response exceeded the 1 MiB preview limit."
        case .timedOut: "The proxy did not respond within 12 seconds."
        case .redirectDenied: "The redirect left the local test origin or exceeded the redirect limit."
        }
    }
}

struct ProxySession: Sendable {
    let port: UInt16
    let password: String
    static let username = "networklab"

    static func fromLaunchEnvironment(_ environment: [String: String]) -> Self? {
        guard let port = environment["PLAYGROUND_PROXY_PORT"].flatMap(UInt16.init), port > 0,
              let password = environment["PLAYGROUND_PROXY_PASSWORD"], !password.isEmpty,
              password.utf8.count <= 256 else { return nil }
        return Self(port: port, password: password)
    }
}

struct TrafficResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
    let elapsed: Int

    var preview: String {
        guard !body.isEmpty else { return "No response body." }
        let prefix = body.prefix(4096)
        guard !prefix.contains(0), let text = String(data: prefix, encoding: .utf8),
              headers["content-type"]?.contains("octet-stream") != true else { return "Binary response · \(body.count) bytes" }
        return text + (body.count > prefix.count ? "\n…" : "")
    }
}

struct TrafficClient: Sendable {
    var proxy: ProxySession?
    var demoCA: Data? = ProcessInfo.processInfo.environment["PLAYGROUND_TEST_CA"].flatMap { Data(base64Encoded: $0) }
    var directCA: Data? = ProcessInfo.processInfo.environment["PLAYGROUND_DIRECT_CA"].flatMap { Data(base64Encoded: $0) }
    var demoPort: Int? = ProcessInfo.processInfo.environment["PLAYGROUND_ORIGIN"]
        .flatMap { URLComponents(string: $0)?.port }

    func run(_ test: TrafficCase, origin: String) async throws -> TrafficResponse {
        let start = ContinuousClock.now
        var request = try test.makeRequest(localOrigin: origin)
        guard let original = request.url else { throw PlaygroundError.invalidOrigin }
        let sessionProxy = test.group == .publicAPI ? nil : proxy
        for hop in 0...3 {
            let response = try await single(request, proxy: sessionProxy)
            if test.followsRedirect && [301, 302, 303, 307, 308].contains(response.status),
               let location = response.headers["location"] {
                guard hop < 3, let next = URL(string: location, relativeTo: request.url)?.absoluteURL,
                      next.scheme == original.scheme, next.host == original.host, next.port == original.port,
                      next.user == nil, next.password == nil else { throw PlaygroundError.redirectDenied }
                request.url = next
                continue
            }
            let time = start.duration(to: .now).components
            let elapsed = Int(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000)
            return TrafficResponse(status: response.status, headers: response.headers, body: response.body, elapsed: elapsed)
        }
        throw PlaygroundError.redirectDenied
    }

    private func single(_ request: URLRequest, proxy: ProxySession?) async throws -> TrafficResponse {
        if let proxy, request.url?.scheme == "http" {
            return try await PlainProxyRequest.send(request, proxy: proxy)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 15
        if let proxy, let port = NWEndpoint.Port(rawValue: proxy.port) {
            var connection = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
            connection.applyCredential(username: ProxySession.username, password: proxy.password)
            connection.allowFailover = false
            configuration.proxyConfigurations = [connection]
        }

        let session = URLSession(configuration: configuration,
                                 delegate: SessionPolicy(ca: proxy == nil ? directCA : demoCA, port: demoPort), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, result) = try await session.bytes(for: request)
        guard let response = result as? HTTPURLResponse else { throw PlaygroundError.invalidResponse }
        var body = Data()
        for try await byte in bytes {
            guard body.count < 1_048_576 else { throw PlaygroundError.responseTooLarge }
            body.append(byte)
        }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            result[String(describing: pair.key).lowercased()] = String(describing: pair.value)
        }
        return TrafficResponse(status: response.statusCode, headers: headers, body: body, elapsed: 0)
    }
}

private final class SessionPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let ca: Data?
    let port: Int?

    init(ca: Data?, port: Int?) {
        self.ca = ca
        self.port = port
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == "localhost", space.port == port, let ca, let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let certificate = SecCertificateCreateWithData(nil, ca as CFData),
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Network Lab forwards plaintext HTTP in absolute form. HTTPS uses URLSession's CONNECT transport.
private final class PlainProxyRequest: @unchecked Sendable {
    private let queue = DispatchQueue(label: "playground.http")
    private let connection: NWConnection
    private var completion: CheckedContinuation<TrafficResponse, Error>?
    private var incoming = Data()

    private init(port: NWEndpoint.Port) {
        connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    }

    static func send(_ request: URLRequest, proxy: ProxySession) async throws -> TrafficResponse {
        guard let port = NWEndpoint.Port(rawValue: proxy.port), let url = request.url,
              let domain = url.host, let method = request.httpMethod else { throw PlaygroundError.invalidOrigin }
        let host = domain.contains(":") ? "[\(domain)]" : domain
        let authority = url.port.map { "\(host):\($0)" } ?? host
        let credentials = Data("\(ProxySession.username):\(proxy.password)".utf8).base64EncodedString()
        var lines = ["\(method) \(url.absoluteString) HTTP/1.1", "Host: \(authority)", "Connection: close",
                     "Proxy-Authorization: Basic \(credentials)"]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { lines.append("\(name): \(value)") }
        let body = request.httpBody ?? Data()
        if !body.isEmpty { lines.append("Content-Length: \(body.count)") }
        var wire = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        wire.append(body)
        let client = PlainProxyRequest(port: port)
        return try await withCheckedThrowingContinuation { continuation in
            client.start(wire, continuation: continuation)
        }
    }

    private func start(_ request: Data, continuation: CheckedContinuation<TrafficResponse, Error>) {
        completion = continuation
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                connection.send(content: request, completion: .contentProcessed { [self] error in
                    if let error { finish(.failure(error)) } else { read() }
                })
            case .failed(let error): finish(.failure(error))
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in self?.finish(.failure(PlaygroundError.timedOut)) }
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [self] bytes, _, end, error in
            if let error { finish(.failure(error)); return }
            if let bytes { incoming.append(bytes) }
            guard incoming.count <= 1_064_960 else { finish(.failure(PlaygroundError.responseTooLarge)); return }
            if end {
                finish(Result { try Self.parse(incoming) })
            } else {
                read()
            }
        }
    }

    private func finish(_ result: Result<TrafficResponse, Error>) {
        guard let continuation = completion else { return }
        completion = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }

    private static func parse(_ wire: Data) throws -> TrafficResponse {
        guard let separator = wire.range(of: Data([13, 10, 13, 10])),
              let header = String(data: wire[..<separator.lowerBound], encoding: .utf8) else {
            throw PlaygroundError.invalidResponse
        }
        let lines = header.components(separatedBy: "\r\n")
        guard let start = lines.first?.split(separator: " "), start.count > 1, let status = Int(start[1]) else {
            throw PlaygroundError.invalidResponse
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        return TrafficResponse(status: status, headers: headers, body: Data(wire[separator.upperBound...]), elapsed: 0)
    }
}
