#if os(macOS)
import Foundation
import LoopbackSockets

public enum APIAuthentication: Sendable {
    case none
    case basic(username: String, password: String)
    case bearer(String)
}

public struct APIClientResponse: Sendable {
    public let status: Int
    public let headers: [ProxyHeader]
    public let body: Data
    public let elapsedMilliseconds: Int64
}

public enum StandaloneAPIClient {
    public static func draft(from exchange: ProxyExchange) -> ProxyRequest {
        exchange.draft ?? ProxyRequest(method: exchange.method, url: exchange.origin.description + exchange.path)
    }

    public static func graphQL(url: String, headers: [ProxyHeader], query: String,
                               variables: String, operation: String = "") throws -> ProxyRequest {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.utf8.count <= ProxyHTTP.bodyLimit, variables.utf8.count <= ProxyHTTP.bodyLimit,
              operation.utf8.count <= ProxyHTTP.targetLimit else { throw ProxyError.invalidRequest }
        let variables = variables.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVariables = variables.isEmpty ? "{}" : variables
        guard rawVariables.first == "{",
              (try? JSONSerialization.jsonObject(with: Data(rawVariables.utf8))) is [String: Any] else {
            throw ProxyError.invalidRule("GraphQL variables must be a JSON object.")
        }
        let encoder = JSONEncoder()
        let encodedQuery = String(decoding: try encoder.encode(query), as: UTF8.self)
        let encodedOperation = String(decoding: try encoder.encode(operation), as: UTF8.self)
        var payload = "{\"query\":\(encodedQuery),\"variables\":\(rawVariables)"
        if !operation.isEmpty { payload += ",\"operationName\":\(encodedOperation)" }
        payload += "}"
        var graphQLHeaders = headers.filter { $0.name != "content-type" }
        graphQLHeaders.append(ProxyHeader(name: "content-type", value: "application/json"))
        return ProxyRequest(method: "POST", url: url, headers: graphQLHeaders, body: Data(payload.utf8))
    }

    public static func execute(_ request: ProxyRequest, authentication: APIAuthentication = .none) throws -> APIClientResponse {
        let start = lab_now_ms()
        let target = try request.validated()
        var outgoing = request
        let authorization: String?
        switch authentication {
        case .none:
            authorization = nil
        case .basic(let username, let password):
            guard !username.isEmpty, !username.contains(":") else { throw ProxyError.invalidRequest }
            authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case .bearer(let token):
            guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { throw ProxyError.invalidRequest }
            authorization = "Bearer " + token
        }
        if let authorization {
            guard !outgoing.headers.contains(where: { $0.name == "authorization" }) else {
                throw ProxyError.invalidRule("Use the authorization field or the Authorization header.")
            }
            outgoing.headers.append(ProxyHeader(name: "authorization", value: authorization))
        }
        if target.origin.scheme == "http", target.origin.host != "127.0.0.1",
           outgoing.headers.contains(where: { ["authorization", "cookie", "x-api-key"].contains($0.name) }) {
            throw ProxyError.invalidRule("Use HTTPS to send credentials to a remote API.")
        }
        _ = try outgoing.validated()
        let response = try ProxyUpstream.forward(outgoing, origin: target.origin, target: target.target,
                                                 certificateAuthority: nil)
        let privateHeaders: Set<String> = ["set-cookie", "authorization", "proxy-authorization", "cookie"]
        let headers = ProxyHTTP.stripHopHeaders(response.headers).map { header in
            privateHeaders.contains(header.name) ? ProxyHeader(name: header.name, value: "[redacted]") : header
        }
        return APIClientResponse(status: response.status, headers: headers, body: response.body,
                                 elapsedMilliseconds: lab_now_ms() - start)
    }
}
#endif
