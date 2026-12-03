#if os(macOS)
import Foundation

/// Evaluates declarative rules against a caller-supplied response, without reading or sending traffic.
public enum ScriptDryRun {
    public struct Result: Sendable {
        public let matchedRules: [String]
        public let requestHeaderNames: [String]
        public let requestOrigin: String
        public let requestPath: String
        public let requestBytes: Int
        public let responseHeaderNames: [String]
        public let changedRequestHeaderNames: [String]
        public let changedResponseHeaderNames: [String]
        public let status: Int
        public let mocked: Bool
        public let delayMilliseconds: Int
        public let responseText: String
    }

    public static func run(script: String, request: ProxyRequest, upstreamStatus: Int, upstreamText: String,
                           allowedOrigins: Set<ProxyOrigin>, rules: [ProxyRule] = []) throws -> Result {
        try evaluate(request: request, upstreamStatus: upstreamStatus, upstreamText: upstreamText,
                     allowedOrigins: allowedOrigins, rules: rules, scriptRules: ProxyScript.compile(script))
    }

    public static func evaluate(request: ProxyRequest, upstreamStatus: Int, upstreamText: String,
                                allowedOrigins: Set<ProxyOrigin>, rules: [ProxyRule],
                                scriptRules: [ProxyRule]) throws -> Result {
        let destination = try request.validated()
        guard allowedOrigins.contains(destination.origin) else { throw ProxyError.notAllowed }
        guard (200...599).contains(upstreamStatus) else {
            throw ProxyError.invalidRule("Use a final response status between 200 and 599.")
        }
        guard rules.count <= 32, scriptRules.count <= 32,
              upstreamText.utf8.count <= ProxyHTTP.bodyLimit else { throw ProxyError.tooLarge }
        let combined = rules + scriptRules
        guard combined.allSatisfy({ $0.isAllowed(in: allowedOrigins) }) else { throw ProxyError.notAllowed }

        let plan = ProxyPlan(matching: combined, origin: destination.origin,
                             path: ProxyRule.path(of: destination.target), request: request)
        var outgoing = request
        outgoing.headers = ProxyHTTP.stripHopHeaders(request.headers)
        let originalRequestHeaders = outgoing.headers
        let mock = try plan.prepare(&outgoing)
        let prepared = try outgoing.validated()
        let syntheticBody = ProxyPlan.responseAllowsBody(status: upstreamStatus, method: request.method)
            ? Data(upstreamText.utf8) : Data()
        var response = mock ?? ProxyResponse(status: upstreamStatus, headers: [
            ProxyHeader(name: "content-type", value: "text/plain; charset=utf-8")
        ], body: syntheticBody)
        let originalResponseHeaders = response.headers
        do {
            try plan.apply(to: &response, method: request.method)
        } catch {
            response = ProxyResponse(status: 502)
        }
        let requestHeaders = ProxyHTTP.stripHopHeaders(outgoing.headers)
        let responseHeaders = ProxyHTTP.stripHopHeaders(response.headers)
        let responseText = ProxyPlan.responseAllowsBody(status: response.status, method: request.method)
            ? String(decoding: response.body, as: UTF8.self) : ""

        return Result(
            matchedRules: plan.rules.map(\.summary),
            requestHeaderNames: Array(Set(requestHeaders.map(\.name))).sorted(),
            requestOrigin: prepared.origin.description,
            requestPath: ProxyRule.path(of: prepared.target),
            requestBytes: outgoing.body.count,
            responseHeaderNames: Array(Set(responseHeaders.map(\.name))).sorted(),
            changedRequestHeaderNames: changedHeaderNames(before: originalRequestHeaders, after: requestHeaders),
            changedResponseHeaderNames: changedHeaderNames(
                before: ProxyHTTP.stripHopHeaders(originalResponseHeaders), after: responseHeaders
            ),
            status: response.status, mocked: mock != nil, delayMilliseconds: response.delayMilliseconds,
            responseText: responseText
        )
    }

    private static func changedHeaderNames(before: [ProxyHeader], after: [ProxyHeader]) -> [String] {
        let original = Dictionary(grouping: before, by: \.name)
        let resulting = Dictionary(grouping: after, by: \.name)
        return Set(original.keys).union(resulting.keys).filter { original[$0] != resulting[$0] }.sorted()
    }
}
#endif
