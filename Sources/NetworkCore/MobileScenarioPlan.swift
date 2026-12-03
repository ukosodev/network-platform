#if os(macOS)
import Foundation

/// A portable test recipe. The selected runner supplies credentials and the test process.
public struct MobileScenarioPlan: Codable, Sendable {
    public struct Budget: Codable, Sendable {
        public let maxRequests: Int
        public let maxResponseBytes: Int
        public let maxRequestMilliseconds: Int64

        var valid: Bool { maxRequests > 0 && maxResponseBytes > 0 && maxRequestMilliseconds > 0 }

        public func violations(in scenario: MobileScenario) -> [String] {
            guard !scenario.exchanges.isEmpty, !scenario.truncated else {
                return ["The recording is empty or incomplete."]
            }
            let count = scenario.exchanges.count
            let bytes = scenario.exchanges.reduce(0) { $0 + $1.responseBytes }
            let latency = scenario.exchanges.map(\.elapsedMilliseconds).max() ?? 0
            var violations: [String] = []
            if count > maxRequests { violations.append("\(count) requests exceeds \(maxRequests).") }
            if bytes > maxResponseBytes { violations.append("\(bytes) response bytes exceeds \(maxResponseBytes).") }
            if latency > maxRequestMilliseconds {
                violations.append("\(latency) ms maximum request time exceeds \(maxRequestMilliseconds) ms.")
            }
            return violations
        }
    }

    public enum NetworkProfile: String, Codable, Sendable {
        case normal, highLatency, constrained, intermittent, offline

        func blocksRequest(_ index: Int) -> Bool {
            self == .offline || (self == .intermittent && index.isMultiple(of: 4))
        }

        func delayMilliseconds(index: Int, responseBytes: Int) -> Int {
            switch self {
            case .normal, .offline: return 0
            case .highLatency: return 250 + (index % 5) * 80
            case .constrained:
                // Models a 128 KiB/s transfer with a 2-second delay ceiling.
                return 120 + min(2_000, (responseBytes * 1_000 + 131_071) / 131_072)
            case .intermittent: return 100 + (index % 3) * 100
            }
        }
    }

    public struct Mock: Codable, Sendable {
        public let method: String?
        public let path: String
        public let country: String?
        public let status: Int
        public let contentType: MockContentType
        public let body: String
    }

    public let schemaVersion: Int
    public let name: String
    public let origin: String
    public let link: String?
    public let networkProfile: NetworkProfile
    public let routeTemplates: [String]?
    public let mocks: [Mock]?
    public let budget: Budget

    public func violations(in scenario: MobileScenario) -> [String] {
        guard let origin = try? ProxyOrigin(origin).description,
              scenario.exchanges.allSatisfy({ $0.origin == origin }) else {
            return ["This recording contains an origin outside the scenario plan."]
        }
        return budget.violations(in: scenario)
    }

    public static func read(from file: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 262_144
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ProxyError.tooLarge }
        let plan = try JSONDecoder().decode(Self.self, from: data)
        try plan.validate()
        return plan
    }

    func validate() throws {
        guard schemaVersion == 1, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 100, !name.contains(where: \.isNewline), budget.valid else {
            throw ProxyError.invalidRule("Use scenario format 1 with a name and positive traffic budgets.")
        }
        if let link { _ = try MobileTargets.validatedLink(link) }
        let templates = routeTemplates ?? []
        guard templates.count <= 32, Set(templates).count == templates.count,
              templates.allSatisfy(Self.validTemplate), (mocks?.count ?? 0) <= 32 else {
            throw ProxyError.invalidRule("Use up to 32 unique route templates and 32 mocks.")
        }
        _ = try proxyRules()
    }

    func proxyRules() throws -> [ProxyRule] {
        let target = try ProxyOrigin(origin)
        return try (mocks ?? []).map { mock in
            try ProxyRule(origin: target, method: mock.method, path: mock.path, country: mock.country,
                action: .mock(status: mock.status, body: mock.body, contentType: mock.contentType))
        }
    }

    func normalized(_ path: String) -> String {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        for template in routeTemplates ?? [] {
            let pattern = template.split(separator: "/", omittingEmptySubsequences: false)
            if pattern.count == segments.count, zip(pattern, segments).allSatisfy({
                $0 == $1 || ($0.hasPrefix("{") && !$1.isEmpty)
            }) { return template }
        }
        return path
    }

    private static func validTemplate(_ template: String) -> Bool {
        guard template.utf8.count <= 512, ProxyHTTP.validTarget(template), !template.contains("?") else { return false }
        return template.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { segment in
            guard segment.contains("{") || segment.contains("}") else { return true }
            let name = segment.dropFirst().dropLast()
            return segment.hasPrefix("{") && segment.hasSuffix("}") && !name.isEmpty
                && name.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
                }
        }
    }
}
#endif
