#if os(macOS)
import Foundation

public enum MockContentType: String, Codable, Sendable, CaseIterable {
    case text = "text/plain; charset=utf-8"
    case json = "application/json"
}

public struct ProxyRule: Sendable {
    public static let testCountryHeader = "x-test-country"
    public enum Action: Sendable {
        case requestHeader(ProxyHeader)
        case requestPath(String)
        case mapRemote(String)
        case requestBody(String)
        case responseHeader(ProxyHeader)
        case responseBody(String)
        case responseStatus(Int)
        case block
        case mock(status: Int, body: String, contentType: MockContentType = .text, delayMilliseconds: Int = 0)
    }

    public let origin: ProxyOrigin
    public let method: String?
    public let path: String
    public let country: String?
    public let action: Action

    public init(origin: ProxyOrigin, method: String? = nil, path: String, country: String? = nil, action: Action) throws {
        guard method.map(ProxyHTTP.methods.contains) ?? true,
              ProxyHTTP.validTarget(path), !path.contains("?") else {
            throw ProxyError.invalidRule("Use a supported method and an exact path without a query string.")
        }
        if let country {
            guard country.utf8.count == 2, country.utf8.allSatisfy({ (65...90).contains($0) }) else {
                throw ProxyError.invalidRule("Enter a two-letter uppercase test country code.")
            }
        }
        switch action {
        case .requestHeader(let header), .responseHeader(let header):
            guard header.isValid, header.value.utf8.count <= 4_096,
                  !ProxyHTTP.hopHeaders.contains(header.name),
                  !["content-encoding", "content-range"].contains(header.name) else {
                throw ProxyError.invalidRule("This header is invalid or reserved by the proxy.")
            }
        case .requestPath(let path):
            guard ProxyHTTP.validTarget(path), !path.hasPrefix("//"), !path.contains("?") else {
                throw ProxyError.invalidRule("Enter an absolute path on the same origin. The original query is preserved.")
            }
        case .mapRemote(let url):
            guard let method, ["GET", "HEAD"].contains(method) else {
                throw ProxyError.invalidRule("Select GET or HEAD to map a request to another URL.")
            }
            _ = try ProxyRequest(method: method, url: url).validated()
        case .requestBody(let body):
            guard let method, ["POST", "PUT", "PATCH"].contains(method) else {
                throw ProxyError.invalidRule("Select POST, PUT or PATCH to replace the request body.")
            }
            guard body.utf8.count <= 65_536 else { throw ProxyError.tooLarge }
        case .responseBody(let body):
            guard body.utf8.count <= 65_536 else { throw ProxyError.tooLarge }
        case .responseStatus(let status):
            guard (200...599).contains(status), status != 206 else {
                throw ProxyError.invalidRule("Use a final response status between 200 and 599, excluding partial content (206).")
            }
        case .block:
            break
        case .mock(let status, let body, _, let delayMilliseconds):
            guard (200...599).contains(status), body.utf8.count <= 65_536,
                  ![204, 205, 304].contains(status) || body.isEmpty else {
                throw ProxyError.invalidRule("Mock status must be 200–599. Statuses 204, 205 and 304 require an empty body.")
            }
            guard (0...2_000).contains(delayMilliseconds) else {
                throw ProxyError.invalidRule("Enter a mock delay between 0 and 2,000 ms.")
            }
        }
        self.origin = origin
        self.method = method
        self.path = path
        self.country = country
        self.action = action
    }

    public var summary: String {
        let detail: String
        switch action {
        case .requestHeader(let header): detail = "Set request header \(header.name)"
        case .requestPath(let path): detail = "Rewrite path to \(path)"
        case .mapRemote: detail = "Map to configured URL"
        case .requestBody: detail = "Replace request body"
        case .responseHeader(let header): detail = "Set response header \(header.name)"
        case .responseBody: detail = "Replace response body"
        case .responseStatus(let status): detail = "Set response status to \(status)"
        case .block: detail = "Block request"
        case .mock(let status, _, _, let delay):
            detail = delay == 0 ? "Mock HTTP \(status)" : "Mock HTTP \(status) after \(delay) ms"
        }
        let scope = country.map { " · Test country \($0)" } ?? ""
        return "\(method ?? "Any method") \(origin)\(path)\(scope) · \(detail)"
    }

    static func path(of target: String) -> String {
        String(target.prefix { $0 != "?" })
    }

    public func isAllowed(in origins: Set<ProxyOrigin>) -> Bool {
        guard origins.contains(origin) else { return false }
        if case .mapRemote(let url) = action {
            return (try? ProxyRequest(method: "GET", url: url).validated().origin).map(origins.contains) ?? false
        }
        return true
    }

    public static func conflicts(in rules: [Self]) -> [String] {
        var notices: [String] = []
        for (index, earlier) in rules.enumerated() {
            for (relativeIndex, later) in rules.dropFirst(index + 1).enumerated() {
                guard earlier.origin == later.origin, earlier.path == later.path,
                      earlier.method == nil || later.method == nil || earlier.method == later.method,
                      earlier.country == nil || later.country == nil || earlier.country == later.country,
                      earlier.action.conflictTarget == later.action.conflictTarget else { continue }
                notices.append("Rules \(index + 1) and \(index + relativeIndex + 2) overlap for \(earlier.path).")
            }
        }
        return notices
    }
}

private extension ProxyRule.Action {
    var conflictTarget: String {
        switch self {
        case .requestHeader(let header): return "request header \(header.name)"
        case .responseHeader(let header): return "response header \(header.name)"
        case .requestPath, .mapRemote: return "request path"
        case .requestBody: return "request body"
        case .responseBody: return "response body"
        case .responseStatus: return "response status"
        case .block, .mock: return "synthetic response"
        }
    }
}

/// A script is a JSON array of data-only rules. No evaluator, interpolation or callbacks are available.
public enum ProxyScript {
    public static let byteLimit = 65_536
    public static let example = """
    [
      {
        "origin": "http://127.0.0.1:8080",
        "method": "GET",
        "path": "/script",
        "action": "mock",
        "status": 200,
        "value": "Hello from the script editor"
      }
    ]
    """

    public static func compile(_ source: String) throws -> [ProxyRule] {
        guard source.utf8.count <= byteLimit else { throw ProxyError.tooLarge }
        let rows: [[String: StringOrNumber]]
        do { rows = try JSONDecoder().decode([[String: StringOrNumber]].self, from: Data(source.utf8)) }
        catch { throw ProxyError.invalidRule("Expected a JSON array of rule objects with text fields and integer statuses.") }
        guard rows.count <= 32 else { throw ProxyError.invalidRule("A script can contain up to 32 rules.") }
        return try rows.enumerated().map { index, row in
            do {
                guard let origin = row["origin"]?.string, let path = row["path"]?.string,
                      let command = row["action"]?.string,
                      row["method"] == nil || row["method"]?.string != nil,
                      row["country"] == nil || row["country"]?.string != nil else { throw ScriptError.syntax }
                let base: Set<String> = ["origin", "path", "method", "country", "action"]
                let action: ProxyRule.Action
                switch command {
                case "requestHeader", "responseHeader":
                    guard Set(row.keys).isSubset(of: base.union(["header", "value"])),
                          let name = row["header"]?.string, let value = row["value"]?.string else { throw ScriptError.syntax }
                    let header = ProxyHeader(name: name, value: value)
                    action = command == "requestHeader" ? .requestHeader(header) : .responseHeader(header)
                case "requestPath", "mapRemote", "requestBody", "responseBody":
                    guard Set(row.keys).isSubset(of: base.union(["value"])),
                          let value = row["value"]?.string else { throw ScriptError.syntax }
                    switch command {
                    case "requestPath": action = .requestPath(value)
                    case "mapRemote": action = .mapRemote(value)
                    case "requestBody": action = .requestBody(value)
                    default: action = .responseBody(value)
                    }
                case "responseStatus":
                    guard Set(row.keys).isSubset(of: base.union(["status"])),
                          let status = row["status"]?.number else { throw ScriptError.syntax }
                    action = .responseStatus(status)
                case "block":
                    guard Set(row.keys).isSubset(of: base) else { throw ScriptError.syntax }
                    action = .block
                case "mock":
                    guard Set(row.keys).isSubset(of: base.union(["status", "value", "contentType", "delayMilliseconds"])),
                          let status = row["status"]?.number, let value = row["value"]?.string else { throw ScriptError.syntax }
                    let contentType: MockContentType
                    if let supplied = row["contentType"] {
                        guard let raw = supplied.string, let supported = MockContentType(rawValue: raw) else {
                            throw ScriptError.syntax
                        }
                        contentType = supported
                    } else {
                        contentType = .text
                    }
                    let delay: Int
                    if let supplied = row["delayMilliseconds"] {
                        guard let value = supplied.number else { throw ScriptError.syntax }
                        delay = value
                    } else {
                        delay = 0
                    }
                    action = .mock(status: status, body: value, contentType: contentType, delayMilliseconds: delay)
                default:
                    throw ScriptError.syntax
                }
                return try ProxyRule(origin: ProxyOrigin(origin), method: row["method"]?.string, path: path,
                                     country: row["country"]?.string, action: action)
            } catch {
                throw ProxyError.invalidRule("Rule \(index + 1): \(error is ScriptError ? "Invalid fields or action." : error.localizedDescription)")
            }
        }
    }

    public static func export(_ rules: [ProxyRule]) throws -> Data {
        guard rules.count <= 32 else { throw ProxyError.tooLarge }
        let rows: [[String: Any]] = rules.map { rule in
            var row: [String: Any] = ["origin": rule.origin.description, "path": rule.path]
            if let method = rule.method { row["method"] = method }
            if let country = rule.country { row["country"] = country }
            switch rule.action {
            case .requestHeader(let header), .responseHeader(let header):
                if case .requestHeader = rule.action { row["action"] = "requestHeader" }
                else { row["action"] = "responseHeader" }
                row["header"] = header.name
                row["value"] = header.value
            case .requestPath(let path): row["action"] = "requestPath"; row["value"] = path
            case .mapRemote(let url): row["action"] = "mapRemote"; row["value"] = url
            case .requestBody(let body): row["action"] = "requestBody"; row["value"] = body
            case .responseBody(let body): row["action"] = "responseBody"; row["value"] = body
            case .responseStatus(let status): row["action"] = "responseStatus"; row["status"] = status
            case .block: row["action"] = "block"
            case .mock(let status, let body, let type, let delay):
                row["action"] = "mock"
                row["status"] = status
                row["value"] = body
                row["contentType"] = type.rawValue
                row["delayMilliseconds"] = delay
            }
            return row
        }
        let file = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard file.count <= byteLimit else { throw ProxyError.tooLarge }
        return file
    }

    private enum ScriptError: Error { case syntax }

    private enum StringOrNumber: Decodable {
        case text(String), integer(Int)

        var string: String? {
            guard case .text(let value) = self else { return nil }
            return value
        }

        var number: Int? {
            guard case .integer(let value) = self else { return nil }
            return value
        }

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let text = try? value.decode(String.self) { self = .text(text) }
            else { self = .integer(try value.decode(Int.self)) }
        }
    }
}

struct ProxyPlan {
    let rules: [ProxyRule]

    func prepare(_ request: inout ProxyRequest) throws -> ProxyResponse? {
        if blocksRequest { return ProxyResponse(status: 403) }
        var remapped = false
        for rule in rules {
            switch rule.action {
            case .requestHeader(let header):
                request.headers.removeAll { $0.name == header.name }
                request.headers.append(header)
            case .requestPath(let path):
                let destination = try request.validated()
                let query = destination.target.dropFirst(ProxyRule.path(of: destination.target).count)
                request.url = destination.origin.description + path + query
            case .mapRemote(let url):
                guard request.body.isEmpty else { throw ProxyError.invalidRequest }
                request.url = url
                remapped = true
            case .requestBody(let body):
                request.body = Data(body.utf8)
                let replaced: Set<String> = ["content-encoding", "content-digest", "content-md5", "content-length", "content-type", "digest"]
                request.headers.removeAll { replaced.contains($0.name) }
                request.headers.append(ProxyHeader(name: "content-type", value: "text/plain; charset=utf-8"))
            case .mock(let status, let body, let contentType, let delayMilliseconds):
                let data = Data(body.utf8)
                return ProxyResponse(status: status, headers: [
                    ProxyHeader(name: "content-type", value: contentType.rawValue),
                    ProxyHeader(name: "content-length", value: String(data.count))
                ], body: data, delayMilliseconds: delayMilliseconds)
            case .responseHeader, .responseBody, .responseStatus, .block:
                break
            }
        }
        if remapped { request.headers = [] }
        guard ProxyHTTP.validHeaders(request.headers) else { throw ProxyError.tooLarge }
        _ = try request.validated()
        return nil
    }

    func apply(to response: inout ProxyResponse, method: String) throws {
        guard !blocksRequest else { return }
        for rule in rules {
            switch rule.action {
            case .responseStatus(let status):
                guard response.status != status else { break }
                response.status = status
                response.headers.removeAll { $0.name == "content-range" }
                if [204, 205, 304].contains(status) {
                    response.body = Data()
                    response.headers.removeAll { ["content-length", "content-encoding", "content-digest", "content-md5", "digest"].contains($0.name) }
                }
            case .responseHeader(let header):
                response.headers.removeAll { $0.name == header.name }
                response.headers.append(header)
            case .responseBody(let body) where response.status == 200:
                let replacement = Data(body.utf8)
                let stale: Set<String> = [
                    "accept-ranges", "content-digest", "content-encoding", "content-length", "content-md5",
                    "content-type", "digest", "etag", "last-modified", "repr-digest"
                ]
                response.headers.removeAll { stale.contains($0.name) }
                response.headers.append(ProxyHeader(name: "content-type", value: "text/plain; charset=utf-8"))
                response.headers.append(ProxyHeader(name: "content-length", value: String(replacement.count)))
                response.body = method == "HEAD" ? Data() : replacement
            default:
                break
            }
        }
        guard ProxyHTTP.validHeaders(response.headers) else { throw ProxyError.tooLarge }
    }

    var blocksRequest: Bool {
        rules.contains { rule in
            if case .block = rule.action { return true }
            return false
        }
    }
}

extension ProxyPlan {
    init(matching rules: [ProxyRule], origin: ProxyOrigin, path: String, request: ProxyRequest) {
        let countries = ProxyHTTP.stripHopHeaders(request.headers)
            .filter { $0.name == ProxyRule.testCountryHeader }.map(\.value)
        self.init(rules: rules.filter {
            $0.origin == origin && $0.path == path && ($0.method == nil || $0.method == request.method)
                && ($0.country.map { countries == [$0] } ?? true)
        })
    }

    static func responseAllowsBody(status: Int, method: String) -> Bool {
        method != "HEAD" && ![204, 205, 304].contains(status)
    }
}
#endif
