#if os(macOS)
import Foundation

public struct MobileScenario: Codable, Identifiable, Sendable {
    public enum Platform: String, Codable, CaseIterable, Identifiable, Sendable {
        case iOS, android = "Android"
        public var id: Self { self }
    }

    public struct Exchange: Codable, Sendable {
        public let method: String
        public let origin: String
        public let path: String
        public let hasQuery: Bool
        public let status: Int
        public let startedAt: Date
        public let requestBytes: Int
        public let responseBytes: Int
        public let elapsedMilliseconds: Int64
        public let mocked: Bool

        init(_ exchange: ProxyExchange) {
            method = exchange.method
            origin = exchange.origin.description
            path = exchange.path
            hasQuery = exchange.hasQuery
            status = exchange.status
            startedAt = exchange.startedAt
            requestBytes = exchange.requestBytes
            responseBytes = exchange.responseBytes
            elapsedMilliseconds = exchange.elapsedMilliseconds
            mocked = exchange.mocked
        }

        fileprivate var isValid: Bool {
            ProxyHTTP.methods.contains(method) && ProxyHTTP.validTarget(path) && !path.contains("?")
                && (try? ProxyOrigin(origin).description) == origin
                && (200...599).contains(status) && (0...ProxyHTTP.bodyLimit).contains(requestBytes)
                && (0...ProxyHTTP.bodyLimit).contains(responseBytes) && (0...86_400_000).contains(elapsedMilliseconds)
        }
    }

    public struct Endpoint: Hashable, Comparable, Sendable {
        public let method: String
        public let origin: String
        public let path: String

        public static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.origin, lhs.path, lhs.method) < (rhs.origin, rhs.path, rhs.method)
        }
    }

    public struct Metrics: Sendable {
        public let requests: Int
        public let requestBytes: Int
        public let responseBytes: Int
        public let slowestMilliseconds: Int64
        public let possibleDuplicates: Int
        public let rapidRepeats: Int
        public let failures: Int

        fileprivate init(_ rows: [Exchange]) {
            requests = rows.count
            requestBytes = rows.reduce(0) { $0 + $1.requestBytes }
            responseBytes = rows.reduce(0) { $0 + $1.responseBytes }
            slowestMilliseconds = rows.map(\.elapsedMilliseconds).max() ?? 0
            failures = rows.count(where: { $0.status >= 400 })
            let successes = rows.count(where: {
                ($0.method == "GET" || $0.method == "HEAD") && !$0.hasQuery && (200...299).contains($0.status)
            })
            possibleDuplicates = max(0, successes - 1)
            var lastRequestByPath: [String: Date] = [:]
            rapidRepeats = rows.sorted { $0.startedAt < $1.startedAt }.reduce(0) { count, row in
                guard (row.method == "GET" || row.method == "HEAD"), !row.hasQuery,
                      (200...299).contains(row.status) else { return count }
                let previous = lastRequestByPath.updateValue(row.startedAt, forKey: row.path)
                return previous.map { row.startedAt.timeIntervalSince($0) <= 1 } == true ? count + 1 : count
            }
        }
    }

    public struct Comparison: Identifiable, Sendable {
        public let endpoint: Endpoint
        public let baseline: Metrics?
        public let candidate: Metrics?
        public var id: Endpoint { endpoint }
        public var extraCalls: Int { max(0, (candidate?.requests ?? 0) - (baseline?.requests ?? 0)) }
        public var isNewEndpoint: Bool { baseline == nil && candidate != nil }
        public var responseBytesDelta: Int { (candidate?.responseBytes ?? 0) - (baseline?.responseBytes ?? 0) }
        public var latencyDelta: Int64 { (candidate?.slowestMilliseconds ?? 0) - (baseline?.slowestMilliseconds ?? 0) }
    }

    public static let exchangeLimit = 500
    public static let fileLimit = 5_242_880
    private var schemaVersion = 1

    public let id: UUID
    public let name: String
    public let platform: Platform
    public let appVersion: String
    public let startedAt: Date
    public private(set) var exchanges: [Exchange] = []
    public private(set) var truncated = false

    init(name: String, platform: Platform, appVersion: String) throws {
        self.id = UUID()
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.platform = platform
        self.appVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        startedAt = Date()
        guard validLabels else {
            throw ProxyError.invalidRule("Enter a scenario name and optional app version, up to 100 bytes each.")
        }
    }

    private var validLabels: Bool {
        !name.isEmpty && name.utf8.count <= 100 && !name.contains(where: \.isNewline)
            && appVersion.utf8.count <= 100 && !appVersion.contains(where: \.isNewline)
    }

    mutating func record(_ exchange: ProxyExchange) {
        guard exchanges.count < Self.exchangeLimit else {
            truncated = true
            return
        }
        exchanges.append(Exchange(exchange))
    }

    public static func compare(baseline: MobileScenario?, candidate: MobileScenario,
                               plan: MobileScenarioPlan? = nil) -> [Comparison] {
        let baseline = baseline?.byEndpoint(plan: plan) ?? [:]
        let candidate = candidate.byEndpoint(plan: plan)
        return Set(baseline.keys).union(candidate.keys).sorted().map {
            Comparison(endpoint: $0, baseline: baseline[$0], candidate: candidate[$0])
        }
    }

    private func byEndpoint(plan: MobileScenarioPlan?) -> [Endpoint: Metrics] {
        Dictionary(grouping: exchanges) { Endpoint(method: $0.method, origin: $0.origin, path: plan?.normalized($0.path) ?? $0.path) }
            .mapValues(Metrics.init)
    }

    public func export() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func read(from file: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: fileLimit + 1) ?? Data()
        guard data.count <= fileLimit else { throw ProxyError.tooLarge }
        let scenario = try JSONDecoder().decode(Self.self, from: data)
        guard scenario.schemaVersion == 1 else {
            throw ProxyError.invalidRule("This recording uses an unsupported format version.")
        }
        guard scenario.validLabels, scenario.exchanges.count <= exchangeLimit,
              scenario.exchanges.allSatisfy(\.isValid) else {
            throw ProxyError.invalidRule("The recording contains invalid traffic metadata.")
        }
        return scenario
    }
}

public enum MobileConnectivity: String, CaseIterable, Identifiable, Sendable {
    case direct = "Normal"
    case delayed = "High latency (+500 ms)"
    case offline = "Offline (HTTP 503)"

    public var id: Self { self }
}
#endif
