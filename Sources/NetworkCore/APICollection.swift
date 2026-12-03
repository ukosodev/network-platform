#if os(macOS)
import Foundation

/// A file-backed, sequential API suite.
public struct APICollection: Codable, Sendable {
    public struct Request: Codable, Sendable {
        public let name: String
        public let folder: String?
        public let method: String
        public let target: String
        public let headers: [String: String]?
        public let body: String?
        public let expect: Expectation

        public struct Expectation: Codable, Sendable {
            public let status: Int
            public let bodyContains: String?
        }
    }

    public struct Result: Sendable {
        public let name: String
        public let status: Int?
        public let failure: String?
    }

    public let schemaVersion: Int
    public let name: String
    public let origin: String
    public let variables: [String: String]?
    public let requests: [Request]
    private static let limit = 1_048_576
    private static let exportableHeaders: Set<String> = ["accept", "accept-language", "content-type"]
    private static let secretHeaders: Set<String> = ["authorization", "cookie", "proxy-authorization", "set-cookie", "x-api-key"]

    public static func single(from request: ProxyRequest, expectedStatus: Int, includeBody: Bool) throws -> Self {
        let destination = try request.validated()
        let path = ProxyRule.path(of: destination.target)
        let headers = request.headers.filter { exportableHeaders.contains($0.name) }
            .reduce(into: [String: String]()) { $0[$1.name] = $1.value }
        let body = includeBody ? String(data: request.body, encoding: .utf8) : nil
        let request = Request(name: "\(request.method) \(path)", folder: nil, method: request.method, target: path,
                              headers: headers, body: body, expect: .init(status: expectedStatus, bodyContains: nil))
        let collection = Self(schemaVersion: 1, name: "API collection", origin: destination.origin.description,
                              variables: nil, requests: [request])
        _ = try collection.prepare(originOverride: nil)
        return collection
    }

    public static func read(from file: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ProxyError.tooLarge }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    public func export() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.limit else { throw ProxyError.tooLarge }
        return data
    }

    public func run(originOverride: ProxyOrigin? = nil) throws -> [Result] {
        let prepared = try prepare(originOverride: originOverride)
        return zip(requests, prepared).map { request, input in
            let name = request.folder.map { "\($0) / \(request.name)" } ?? request.name
            do {
                let response = try StandaloneAPIClient.execute(input)
                let failure: String?
                if response.status != request.expect.status {
                    failure = "Expected HTTP \(request.expect.status)."
                } else if let text = request.expect.bodyContains,
                          response.body.range(of: Data(text.utf8)) == nil {
                    failure = "Response body did not contain the expected text."
                } else {
                    failure = nil
                }
                return Result(name: name, status: response.status, failure: failure)
            } catch {
                return Result(name: name, status: nil, failure: error.localizedDescription)
            }
        }
    }

    public func junit(for results: [Result]) -> Data {
        let suite = XMLElement(name: "testsuite")
        let failures = results.count(where: { $0.failure != nil })
        suite.setAttributesWith(["name": name, "tests": String(results.count), "failures": String(failures)])
        for result in results {
            let test = XMLElement(name: "testcase")
            test.setAttributesWith(["name": result.name])
            if let failure = result.failure {
                let entry = XMLElement(name: "failure")
                entry.stringValue = result.status.map { "HTTP \($0). \(failure)" } ?? failure
                test.addChild(entry)
            }
            suite.addChild(test)
        }
        let document = XMLDocument(rootElement: suite)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        return document.xmlData(options: [.nodePrettyPrint])
    }

    private func prepare(originOverride: ProxyOrigin?) throws -> [ProxyRequest] {
        guard schemaVersion == 1, (1...64).contains(requests.count), Self.validLabel(name) else {
            throw ProxyError.invalidRule("Use API collection format 1 with a name and 1–64 requests.")
        }
        let defaultOrigin = try ProxyOrigin(origin)
        let environment = try APIEnvironment(name: "Collection", origin: originOverride ?? defaultOrigin,
                                            variables: variables ?? [:])
        return try requests.map { request in
            let headers = (request.headers ?? [:]).sorted { $0.key < $1.key }
                .map { ProxyHeader(name: $0.key, value: $0.value) }
            guard Self.validLabel(request.name), request.folder.map(Self.validLabel) != false,
                  request.target.hasPrefix("/"), !request.target.hasPrefix("//"),
                  (200...599).contains(request.expect.status),
                  request.expect.bodyContains.map({ !$0.isEmpty && $0.utf8.count <= 4_096 }) != false,
                  Set(headers.map(\.name)).count == headers.count,
                  headers.allSatisfy({ !Self.secretHeaders.contains($0.name) && !ProxyHTTP.hopHeaders.contains($0.name) }) else {
                throw ProxyError.invalidRule("Use a request name, relative target path, allowed headers and a valid response assertion.")
            }
            return try environment.resolve(ProxyRequest(method: request.method, url: "{{baseURL}}" + request.target,
                headers: headers, body: Data((request.body ?? "").utf8)))
        }
    }

    private static func validLabel(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 100
            && !value.utf8.contains(where: { $0 < 32 || $0 == 127 })
    }
}
#endif
