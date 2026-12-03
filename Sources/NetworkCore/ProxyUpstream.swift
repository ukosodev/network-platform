#if os(macOS)
import Darwin
import Foundation
import ProxyTransport

private final class UpstreamCollector {
    var headerBytes = 0
    var status: Int?
    var headers: [ProxyHeader] = []
    var headerComplete = false
    var body = Data()
    var bodyBytes = 0
    var startedResponse = false
    let write: ((Data) -> Bool)?
    let method: String

    init(method: String, write: ((Data) -> Bool)?) {
        self.method = method
        self.write = write
    }

    private var allowsBody: Bool {
        method != "HEAD" && ![204, 205, 304].contains(status ?? 0)
    }

    func receiveHeader(_ bytes: UnsafeRawPointer?, count: Int) -> Bool {
        guard count <= ProxyHTTP.headerLimit - headerBytes, count >= 2, let bytes,
              let line = String(bytes: UnsafeRawBufferPointer(start: bytes, count: count), encoding: .ascii),
              line.hasSuffix("\r\n") else { return false }
        headerBytes += count
        let text = String(line.dropLast()) // CRLF is one Swift Character.
        if text.hasPrefix("HTTP/") {
            guard status == nil || (headerComplete && (100...199).contains(status ?? 0)),
                  body.isEmpty else { return false }
            let start = text.split(separator: " ", maxSplits: 2)
            guard start.count >= 2, start[0] == "HTTP/1.1" || start[0] == "HTTP/1.0",
                  start[1].utf8.count == 3, let status = Int(start[1]), (100...599).contains(status),
                  status != 101 else { return false }
            // libcurl can report interim status and header blocks before the final response.
            self.status = status
            headers.removeAll()
            headerComplete = false
            return true
        }
        guard status != nil else { return false }
        if text.isEmpty {
            headerComplete = true
            guard let write, let status, status >= 200, !startedResponse else { return true }
            guard ProxyHTTP.validHeaders(headers) else { return false }
            startedResponse = true
            var head = "HTTP/1.1 \(status) \(ProxyHTTP.reason(status))\r\nConnection: close\r\n"
            for header in ProxyHTTP.stripHopHeaders(headers) {
                head += "\(header.name): \(header.value)\r\n"
            }
            if allowsBody {
                head += "Transfer-Encoding: chunked\r\n"
            } else if method == "HEAD", status != 204,
                      let length = headers.first(where: { $0.name == "content-length" }).flatMap({ UInt64($0.value) }) {
                head += "Content-Length: \(length)\r\n"
            }
            return write(Data((head + "\r\n").utf8))
        }
        if headerComplete { return true } // Trailers are never forwarded.
        guard headers.count < 100, let header = try? ProxyHTTP.parseHeader(text) else { return false }
        headers.append(header)
        return true
    }

    func receiveBody(_ bytes: UnsafeRawPointer?, count: Int) -> Bool {
        guard headerComplete, let bytes, count > 0 else { return count == 0 }
        if let write {
            guard startedResponse else { return false }
            guard allowsBody else { return true }
            var chunk = Data((String(count, radix: 16) + "\r\n").utf8)
            chunk.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
            chunk.append(contentsOf: [13, 10])
            guard write(chunk) else { return false }
        } else {
            guard count <= ProxyHTTP.bodyLimit - body.count else { return false }
            body.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
        }
        bodyBytes += count
        return true
    }

    func finishStream() {
        if allowsBody { _ = write?(Data("0\r\n\r\n".utf8)) }
    }
}

enum ProxyUpstream {
    static func forward(
        _ request: ProxyRequest, origin: ProxyOrigin, target: String, certificateAuthority: String?, publicOnly: Bool = false,
        localOnly: Bool = false, warpPort: UInt16 = 0
    ) throws -> ProxyResponse {
        let collector = UpstreamCollector(method: request.method, write: nil)
        let policy = publicOnly ? PROXY_DESTINATION_PUBLIC : localOnly ? PROXY_DESTINATION_LOCAL : PROXY_DESTINATION_CONFIGURED
        guard perform(request, origin: origin, target: target, certificateAuthority: certificateAuthority,
                      policy: policy, warpPort: warpPort,
                      collector: collector), let status = collector.status else { throw ProxyError.badGateway }
        let body = request.method == "HEAD" || [204, 205, 304].contains(status) ? Data() : collector.body
        return ProxyResponse(status: status, headers: collector.headers, body: body)
    }

    static func streamHTTP(_ request: ProxyRequest, origin: ProxyOrigin, target: String, policy: proxy_destination_policy, warpPort: UInt16 = 0,
                           write: @escaping (Data) -> Bool) -> (status: Int, bytes: Int) {
        let collector = UpstreamCollector(method: request.method, write: write)
        let complete = perform(request, origin: origin, target: target, certificateAuthority: nil,
                               policy: policy, warpPort: warpPort, collector: collector)
        if complete {
            collector.finishStream()
        } else if !collector.startedResponse {
            _ = write(ProxyResponse(status: 502).wire(method: request.method))
        }
        return (collector.startedResponse ? collector.status ?? 502 : 502, collector.bodyBytes)
    }

    private static func perform(_ request: ProxyRequest, origin: ProxyOrigin, target: String,
                                certificateAuthority: String?, policy: proxy_destination_policy, warpPort: UInt16,
                                collector: UpstreamCollector) -> Bool {
        let headers = ProxyHTTP.stripHopHeaders(request.headers)
        // libcurl interprets colon-only as deleting a header and semicolon as an empty value.
        let lines = headers.map { $0.value.isEmpty ? "\($0.name);" : "\($0.name): \($0.value)" }
            + (headers.contains { $0.name == "content-type" } ? [] : ["Content-Type:"])
            + ["Expect:", "Connection: close"]
        let storage = lines.map { strdup($0) }
        defer { storage.forEach { free($0) } }
        guard storage.allSatisfy({ $0 != nil }) else { return false }
        let pointers = storage.map { $0.map { UnsafePointer($0) } }
        let context = Unmanaged.passUnretained(collector).toOpaque()
        let url = origin.description + target
        let result = pointers.withUnsafeBufferPointer { headers in
            request.body.withUnsafeBytes { body in
                proxy_upstream(url, request.method, headers.baseAddress, headers.count,
                               body.baseAddress, body.count, certificateAuthority, policy, warpPort, { bytes, count, context in
                    guard let context else { return 0 }
                    return Unmanaged<UpstreamCollector>.fromOpaque(context).takeUnretainedValue()
                        .receiveHeader(bytes, count: count) ? 1 : 0
                }, { bytes, count, context in
                    guard let context else { return 0 }
                    return Unmanaged<UpstreamCollector>.fromOpaque(context).takeUnretainedValue()
                        .receiveBody(bytes, count: count) ? 1 : 0
                }, context)
            }
        }
        return result == 1 && collector.headerComplete && (collector.status ?? 0) >= 200 &&
            ProxyHTTP.validHeaders(collector.headers)
    }
}
#endif
