#if os(macOS)
import Foundation

public final class StandaloneMockServer: Sendable {
    private struct Configuration: Decodable, Sendable {
        let schemaVersion: Int
        let routes: [Route]

        struct Route: Decodable, Sendable {
            let method: String
            let target: String
            let country: String?
            let responses: [Response]
        }

        struct Response: Decodable, Sendable {
            let status: Int
            let body: String?
            let contentType: MockContentType?
            let headers: [String: String]?
            let delayMilliseconds: Int?
            let closeConnection: Bool?
            let partialBodyBytes: Int?

            var wireHeaders: [ProxyHeader] {
                (headers ?? [:]).sorted { $0.key < $1.key }.map { ProxyHeader(name: $0.key, value: $0.value) }
                    + [ProxyHeader(name: "content-type", value: (contentType ?? .text).rawValue)]
            }
        }
    }

    private struct Key: Hashable, Sendable {
        let method: String
        let target: String
        let country: String?
    }

    private let listener: LocalListener
    public var address: String { "http://127.0.0.1:\(listener.port)" }

    public init(file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 1_048_576
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw ProxyError.tooLarge }
        let config = try JSONDecoder().decode(Configuration.self, from: bytes)
        guard config.schemaVersion == 1, (1...64).contains(config.routes.count) else {
            throw ProxyError.invalidRule("Use mock server format 1 with 1–64 routes.")
        }

        let validationOrigin = try ProxyOrigin("http://127.0.0.1")
        var mapping: [Key: [Configuration.Response]] = [:]
        for route in config.routes {
            let key = Key(method: route.method, target: route.target, country: route.country)
            guard mapping[key] == nil, ProxyHTTP.validTarget(route.target), !route.target.hasPrefix("//"),
                  (1...32).contains(route.responses.count) else {
                throw ProxyError.invalidRule("Use unique mock routes with 1–32 responses each.")
            }
            for item in route.responses {
                let body = item.body ?? ""
                let headers = item.wireHeaders
                guard ProxyHTTP.validHeaders(headers), Set(headers.map(\.name)).count == headers.count,
                      headers.allSatisfy({ !ProxyHTTP.hopHeaders.contains($0.name) }) else {
                    throw ProxyError.invalidRule("Mock headers must be valid, unique and exclude transport headers.")
                }
                _ = try ProxyRule(origin: validationOrigin, method: route.method,
                    path: ProxyRule.path(of: route.target), country: route.country,
                    action: .mock(status: item.status, body: body, contentType: item.contentType ?? .text,
                                  delayMilliseconds: item.delayMilliseconds ?? 0))
                if let partial = item.partialBodyBytes {
                    guard ProxyPlan.responseAllowsBody(status: item.status, method: route.method),
                          partial > 0, partial < body.utf8.count, item.closeConnection != true else {
                        throw ProxyError.invalidRule("A partial response must send fewer bytes than its body length.")
                    }
                }
            }
            mapping[key] = route.responses
        }

        let routes = mapping
        let positions = Locked<[Key: Int]>([:])
        listener = try LocalListener(concurrency: 4, timeout: 8_000) { socket, deadline in
            let channel = ProxyChannel(socket: socket, deadline: deadline)
            do {
                let request = try channel.readRequest { request in
                    guard request.method != "CONNECT", ProxyHTTP.validTarget(request.target), !request.target.hasPrefix("//"),
                          let host = try? ProxyOrigin("http://" + request.values("host")[0]),
                          ["127.0.0.1", "localhost"].contains(host.host) else { throw ProxyError.invalidRequest }
                }
                let fallback = Key(method: request.method, target: request.target, country: nil)
                let countries = request.values(ProxyRule.testCountryHeader)
                let conditional = Key(method: request.method, target: request.target,
                                      country: countries.count == 1 ? countries.first : nil)
                let key = routes[conditional] == nil ? fallback : conditional
                guard let sequence = routes[key] else {
                    _ = channel.send(ProxyResponse(status: 404).wire(method: request.method))
                    return
                }
                let next = positions.withValue { counts in
                    let index = counts[key, default: 0]
                    counts[key] = min(index + 1, sequence.count - 1)
                    return sequence[index]
                }
                if let delay = next.delayMilliseconds, delay > 0 {
                    Thread.sleep(forTimeInterval: Double(delay) / 1_000)
                }
                guard next.closeConnection != true else { return }
                let body = Data((next.body ?? "").utf8)
                let headers = next.wireHeaders + [ProxyHeader(name: "content-length", value: String(body.count))]
                let wire = ProxyResponse(status: next.status, headers: headers, body: body).wire(method: request.method)
                let omitted = next.partialBodyBytes.map { body.count - $0 } ?? 0
                _ = channel.send(omitted == 0 ? wire : Data(wire.dropLast(omitted)))
            } catch {
                _ = channel.send(ProxyResponse(status: 400).wire(method: "GET"))
            }
        }
    }
}
#endif
