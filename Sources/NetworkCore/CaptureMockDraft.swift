#if os(macOS)
import Foundation

public struct CaptureMockDraft: Sendable {
    public let request: ProxyRequest
    public let originalStatus: Int
    public let originalText: String?
    public let hasQuery: Bool
    public var status: Int
    public var body: String
    public var contentType: MockContentType
    public var delayMilliseconds = 0
    public var country = ""

    public init(exchange: ProxyExchange) {
        request = ProxyRequest(method: exchange.method, url: exchange.origin.description + exchange.path)
        originalStatus = exchange.status
        hasQuery = exchange.hasQuery
        // Preview text is eligible only when it represents the complete captured response.
        let preview = exchange.responsePreview
        let complete = exchange.responseBytes <= ProxyHTTP.previewLimit && preview?.utf8.count == exchange.responseBytes
            ? preview : nil
        originalText = exchange.responseBytes == 0 ? "" : complete
        status = exchange.status
        body = originalText ?? ""
        if let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)), object is [String: Any] || object is [Any] {
            contentType = .json
        } else {
            contentType = .text
        }
    }

    public func makeRule() throws -> ProxyRule {
        let target = try request.validated()
        return try ProxyRule(origin: target.origin, method: request.method, path: target.target,
                             country: country.isEmpty ? nil : country,
                             action: .mock(status: status, body: body, contentType: contentType, delayMilliseconds: delayMilliseconds))
    }

    public func mobileFixture() throws -> Data {
        _ = try makeRule()
        let target = try request.validated()
        var fixture: [String: Any] = [
            "schemaVersion": 1,
            "method": request.method,
            "path": target.target,
            "status": status,
            "contentType": contentType.rawValue,
            "body": ProxyPlan.responseAllowsBody(status: status, method: request.method) ? body : "",
            "delayMilliseconds": delayMilliseconds
        ]
        if !country.isEmpty { fixture["country"] = country }
        return try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    public func appending(to script: String) throws -> String {
        _ = try makeRule()
        let existing = try ProxyScript.compile(script)
        guard existing.count < 32, let closingBracket = script.lastIndex(of: "]") else {
            throw ProxyError.invalidRule("A script can contain up to 32 rules.")
        }
        let target = try request.validated()
        var entry: [String: Any] = [
            "origin": target.origin.description, "method": request.method, "path": target.target,
            "action": "mock", "status": status, "value": body, "contentType": contentType.rawValue,
            "delayMilliseconds": delayMilliseconds
        ]
        if !country.isEmpty { entry["country"] = country }
        let data = try JSONSerialization.data(withJSONObject: entry, options: [.prettyPrinted, .sortedKeys])
        let indented = String(decoding: data, as: UTF8.self).split(separator: "\n")
            .map { "  " + $0 }.joined(separator: "\n")
        let prefix = script[..<closingBracket].trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = prefix + (existing.isEmpty ? "" : ",") + "\n" + indented + "\n" + script[closingBracket...]
        _ = try ProxyScript.compile(updated)
        return updated
    }
}
#endif
