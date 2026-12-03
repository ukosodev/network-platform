import Foundation
import LoopbackSockets

public enum LabError: Error, LocalizedError {
    case listenerFailed
    case connectionFailed
    case exchangeFailed
    case unexpectedResponse

    public var errorDescription: String? {
        switch self {
        case .listenerFailed: "Could not start the loopback listener."
        case .connectionFailed: "Could not reach the loopback listener."
        case .exchangeFailed: "The synthetic HTTP exchange timed out or failed."
        case .unexpectedResponse: "The synthetic HTTP exchange returned an unexpected response."
        }
    }
}

public struct TrafficRecord: Identifiable, Sendable {
    public let id: UUID
    public let method: String
    public let path: String
    public let status: Int
    public let elapsedMilliseconds: Int64
    public let responseBytes: Int
}

public struct LabResult: Sendable {
    public let records: [TrafficRecord]
    public let originalBody: String
    public let transformedBody: String
}

public enum SyntheticLab {
    static let path = "/fixture"
    static let original = "Synthetic upstream response\n"
    static let transformed = "Synthetic response transformed by Network Lab\n"
    static let metadataLimit = 50

    public static func run(transform: Bool = true) throws -> LabResult {
        try withSession(transform: transform) { client, records in
            let expectedResponse = LocalHTTP.response(
                "200 OK", body: transform ? transformed : original, transformed: transform
            )
            guard try client.exchange(client.authorizedRequest) == Data(expectedResponse.utf8) else {
                throw LabError.unexpectedResponse
            }
            return LabResult(
                records: records.withValue { $0 },
                originalBody: original,
                transformedBody: transform ? transformed : original
            )
        }
    }

    static func withSession<Result>(
        transform: Bool,
        run: (Client, Locked<[TrafficRecord]>) throws -> Result
    ) throws -> Result {
        let upstream = try LocalListener { socket, deadline in
            guard let request = LocalHTTP.read(socket, deadline: deadline, requestHeadersOnly: true),
                  request == Data(originRequest.utf8) else { return }
            _ = LocalHTTP.send(originalResponse, on: socket, deadline: deadline)
        }
        defer { upstream.stop() }

        let records = Locked<[TrafficRecord]>([])
        let token = UUID().uuidString + UUID().uuidString
        let upstreamPort = upstream.port
        let allowed = Data(Client.request(token: token).utf8)

        let relay = try LocalListener { socket, deadline in
            let started = lab_now_ms()
            guard let request = LocalHTTP.read(socket, deadline: deadline, requestHeadersOnly: true),
                  request == allowed else {
                _ = LocalHTTP.send(LocalHTTP.response("403 Forbidden"), on: socket, deadline: deadline)
                return
            }

            // The request, destination and response contract are fixed. Client bytes never reach the fixture.
            guard let response = try? LocalHTTP.exchange(
                port: upstreamPort, request: originRequest, deadline: deadline
            ), response == Data(originalResponse.utf8) else {
                _ = LocalHTTP.send(LocalHTTP.response("502 Bad Gateway"), on: socket, deadline: deadline)
                return
            }
            let body = transform ? transformed : original
            let outgoing = transform ? LocalHTTP.response("200 OK", body: body, transformed: true) : originalResponse
            let record = TrafficRecord(
                id: UUID(), method: "GET", path: path, status: 200,
                elapsedMilliseconds: lab_now_ms() - started, responseBytes: body.utf8.count
            )
            // Record before writing so a client that receives the response can immediately read its metadata.
            records.withValue { entries in
                if entries.count == metadataLimit {
                    entries.removeFirst()
                }
                entries.append(record)
            }
            _ = LocalHTTP.send(outgoing, on: socket, deadline: deadline)
        }
        defer { relay.stop() }
        return try run(Client(port: relay.port, token: token), records)
    }

    private static let originRequest = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
    private static let originalResponse = LocalHTTP.response("200 OK", body: original)

    struct Client: Sendable {
        let port: UInt16
        let token: String

        var authorizedRequest: String {
            Self.request(token: token)
        }

        static func request(token: String) -> String {
            "GET http://fixture.invalid\(path) HTTP/1.1\r\nHost: fixture.invalid\r\n"
                + "Proxy-Authorization: Bearer \(token)\r\nConnection: close\r\n\r\n"
        }

        func exchange(_ request: String) throws -> Data {
            try LocalHTTP.exchange(
                port: port, request: request, deadline: lab_now_ms() + 2_000
            )
        }
    }
}
