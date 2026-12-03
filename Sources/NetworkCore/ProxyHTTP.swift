#if os(macOS)
import Darwin
import Foundation
import LoopbackSockets
import ProxyTransport

public enum ProxyError: Error, LocalizedError, Equatable {
    case invalidOrigin, invalidRequest, notAllowed, invalidTLSIdentity, badGateway, tooLarge, authenticationRequired, busy
    case invalidRule(String)

    case breakpointCancelled, breakpointExpired, breakpointUnavailable

    public var errorDescription: String? {
        switch self {
        case .breakpointCancelled: "The paused request was cancelled."
        case .breakpointExpired: "The request breakpoint timed out."
        case .breakpointUnavailable: "This request is no longer paused."
        case .invalidOrigin: "Enter an HTTP or HTTPS origin with a DNS name or IP address and an optional port."
        case .invalidRequest: "Unsupported or malformed HTTP request."
        case .notAllowed: "This destination is outside the configured origins."
        case .authenticationRequired: "Proxy authentication is required."
        case .busy: "The proxy is stopped or busy."
        case .invalidTLSIdentity: "Could not load the TLS leaf identity. HTTPS interception requires macOS 15 or later."
        case .badGateway: "The upstream connection failed or returned an unsupported response."
        case .tooLarge: "The message exceeds the proxy size limit."
        case .invalidRule(let detail): detail
        }
    }
}

public struct ProxyOrigin: Hashable, Sendable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    public let port: UInt16

    public init(_ value: String) throws {
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let valueHost = components.host?.lowercased(), let host = Self.normalizedHost(valueHost),
              components.user == nil, components.password == nil, components.percentEncodedQuery == nil,
              components.fragment == nil, ["", "/"].contains(components.percentEncodedPath),
              let authority = value.range(of: "://").map({ value[$0.upperBound...].prefix { $0 != "/" } }),
              authority.utf8.allSatisfy({ Self.hostByte($0) || [58, 91, 93].contains($0) }),
              let port = UInt16(exactly: components.port ?? (scheme == "https" ? 443 : 80)), port != 0,
              !authority.hasSuffix(":") else { throw ProxyError.invalidOrigin }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    var authority: String { "\(host):\(port)" }
    public var description: String { "\(scheme)://\(authority)" }

    private static func hostByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 46
    }

    private static func normalizedHost(_ host: String) -> String? {
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            let literal = String(host.dropFirst().dropLast())
            guard inet_pton(AF_INET6, literal, &address) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            let canonical = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return "[\(canonical)]"
        }
        return validHost(host) ? host : nil
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, host.utf8.allSatisfy(hostByte) else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if let last = labels.last, last.allSatisfy({ $0.isASCII && $0.isNumber }) {
            // Keep libcurl and the allowlist aligned on IPv4 syntax.
            return labels.count == 4 && labels.allSatisfy { label in
                guard let octet = UInt8(label) else { return false }
                return String(octet) == label
            }
        }
        return labels.allSatisfy { !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") }
    }
}

public struct ProxyHeader: Equatable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name.lowercased()
        self.value = value
    }

    var isValid: Bool {
        ProxyHTTP.isToken(name) && value.utf8.allSatisfy { $0 == 9 || (32...126).contains($0) }
    }
}

public struct ProxyRequest: Sendable {
    public var method: String
    public var url: String
    public var headers: [ProxyHeader]
    public var body: Data

    public init(method: String, url: String, headers: [ProxyHeader] = [], body: Data = Data()) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    func validated() throws -> (origin: ProxyOrigin, target: String) {
        guard ProxyHTTP.methods.contains(method), url.utf8.count <= ProxyHTTP.targetLimit,
              let schemeEnd = url.range(of: "://"),
              ProxyHTTP.validHeaders(headers), body.count <= ProxyHTTP.bodyLimit,
              method != "HEAD" || body.isEmpty else { throw ProxyError.invalidRequest }
        let tail = url[schemeEnd.upperBound...]
        let split = tail.firstIndex { $0 == "/" || $0 == "?" } ?? url.endIndex
        let origin = try ProxyOrigin(String(url[..<split]))
        let suffix = String(url[split...])
        let target = suffix.isEmpty || suffix.hasPrefix("?") ? "/" + suffix : suffix
        guard ProxyHTTP.validTarget(target) else { throw ProxyError.invalidRequest }
        return (origin, target)
    }
}

struct ProxyResponse: Sendable {
    var status: Int
    var headers: [ProxyHeader] = []
    var body = Data()
    var delayMilliseconds = 0

    func wire(method: String) -> Data {
        var head = "HTTP/1.1 \(status) \(ProxyHTTP.reason(status))\r\nConnection: close\r\n"
        for header in ProxyHTTP.stripHopHeaders(headers) {
            head += "\(header.name): \(header.value)\r\n"
        }
        if status != 204 && status != 304 {
            let length = method == "HEAD"
                ? headers.first(where: { $0.name == "content-length" }).flatMap { UInt64($0.value) } ?? 0
                : UInt64(body.count)
            head += "Content-Length: \(length)\r\n"
        }
        var result = Data((head + "\r\n").utf8)
        if method != "HEAD" && status != 204 && status != 205 && status != 304 { result.append(body) }
        return result
    }
}

enum ProxyHTTP {
    static let headerLimit = 16_384
    static let bodyLimit = 1_048_576
    static let previewLimit = 8_192
    static let targetLimit = 4_096
    static let methods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    static let hopHeaders: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade",
        "proxy-authorization", "proxy-authenticate", "content-length", "expect", "host"
    ]

    static func isToken(_ value: String) -> Bool {
        let punctuation = Set("!#$%&'*+-.^`_|~".utf8)
        return !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || punctuation.contains($0)
        }
    }

    static func parseHeader(_ line: String) throws -> ProxyHeader {
        guard let colon = line.firstIndex(of: ":") else { throw ProxyError.invalidRequest }
        let header = ProxyHeader(name: String(line[..<colon]),
                                 value: line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
        guard header.isValid else { throw ProxyError.invalidRequest }
        return header
    }

    static func validHeaders(_ headers: [ProxyHeader]) -> Bool {
        headers.count <= 100 && headers.allSatisfy(\.isValid) &&
            headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 } <= headerLimit
    }

    static func validTarget(_ target: String) -> Bool {
        guard target.hasPrefix("/"), target.utf8.count <= targetLimit else { return false }
        let bytes = Array(target.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard (33...126).contains(byte), byte != 35, byte != 92 else { return false }
            if byte == 37 {
                guard index + 2 < bytes.count, bytes[(index + 1)...(index + 2)].allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { return false }
                index += 2
            }
            index += 1
        }
        return true
    }

    static func stripHopHeaders(_ headers: [ProxyHeader]) -> [ProxyHeader] {
        let nominated = headers.filter { $0.name == "connection" || $0.name == "proxy-connection" }
            .flatMap { $0.value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        let excluded = hopHeaders.union(nominated)
        return headers.filter { !excluded.contains($0.name) }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 204: "No Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 407: "Proxy Authentication Required"
        case 413: "Content Too Large"
        case 502: "Bad Gateway"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        default: "Response"
        }
    }
}

struct ProxyChannel {
    let socket: Int32
    var deadline: Int64
    var tls: OpaquePointer? = nil

    mutating func extendDeadline(by milliseconds: Int64) {
        deadline += milliseconds
        if let tls { proxy_tls_set_deadline(tls, deadline) }
    }

    func send(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes {
            if let tls { return proxy_tls_send(tls, $0.baseAddress, $0.count) == 0 }
            return lab_send(socket, $0.baseAddress, $0.count, deadline) == 0
        }
    }

    func receive(into buffer: inout [UInt8], max count: Int) throws -> Int {
        let received = buffer.withUnsafeMutableBytes {
            if let tls { return proxy_tls_receive(tls, $0.baseAddress, count) }
            return lab_receive(socket, $0.baseAddress, count, deadline)
        }
        guard received > 0 else { throw ProxyError.invalidRequest }
        return received
    }

    func readRequest(authorize: (IncomingRequest) throws -> Void = { _ in }) throws -> IncomingRequest {
        let separator = Data([13, 10, 13, 10])
        var message = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            if let boundary = message.range(of: separator) {
                guard let text = String(data: message[..<boundary.lowerBound], encoding: .ascii) else {
                    throw ProxyError.invalidRequest
                }
                var request = try IncomingRequest(head: text)
                let length = try request.bodyLength()
                try authorize(request)
                request.body = Data(message[boundary.upperBound...])
                guard request.body.count <= length else { throw ProxyError.invalidRequest }
                while request.body.count < length {
                    let count = try receive(into: &buffer, max: min(buffer.count, length - request.body.count))
                    request.body.append(contentsOf: buffer.prefix(count))
                }
                return request
            }
            let remaining = ProxyHTTP.headerLimit - message.count
            guard remaining > 0 else { throw ProxyError.tooLarge }
            let count = try receive(into: &buffer, max: min(buffer.count, remaining))
            message.append(contentsOf: buffer.prefix(count))
        }
    }
}

struct IncomingRequest {
    let method: String
    let target: String
    let headers: [ProxyHeader]
    var body = Data()

    init(head: String) throws {
        let lines = head.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, start[2] == "HTTP/1.1", start[1].utf8.count <= ProxyHTTP.targetLimit,
              ProxyHTTP.methods.contains(String(start[0])) || start[0] == "CONNECT" else {
            throw ProxyError.invalidRequest
        }
        method = String(start[0])
        target = String(start[1])
        headers = try lines.dropFirst().map(ProxyHTTP.parseHeader)
        guard ProxyHTTP.validHeaders(headers), values("host").count == 1, values("proxy-authorization").count <= 1,
              values("transfer-encoding").isEmpty, values("upgrade").isEmpty, values("expect").isEmpty else {
            throw ProxyError.invalidRequest
        }
    }

    func values(_ name: String) -> [String] {
        headers.filter { $0.name == name }.map(\.value)
    }

    func bodyLength() throws -> Int {
        let lengths = values("content-length")
        guard let value = lengths.first else { return 0 }
        guard lengths.count == 1, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(value), (method != "CONNECT" && method != "HEAD") || length == 0 else {
            throw ProxyError.invalidRequest
        }
        guard length <= ProxyHTTP.bodyLimit else { throw ProxyError.tooLarge }
        return length
    }

    func request(tunnel: ProxyOrigin?) throws -> ProxyRequest {
        guard method != "CONNECT", tunnel == nil || ProxyHTTP.validTarget(target) else { throw ProxyError.invalidRequest }
        let url = tunnel.map { $0.description + target } ?? target
        let request = ProxyRequest(method: method, url: url, headers: ProxyHTTP.stripHopHeaders(headers), body: body)
        let origin = try request.validated().origin
        let declared = try ProxyOrigin("\(origin.scheme)://\(values("host")[0])")
        guard declared == origin, tunnel == nil || tunnel == origin else { throw ProxyError.notAllowed }
        return request
    }
}
#endif
