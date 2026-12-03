#if os(macOS)
import Foundation

public struct APIEnvironment: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let origin: ProxyOrigin
    public let variables: [String: String]

    public init(id: UUID = UUID(), name: String, origin: ProxyOrigin, variables: [String: String]) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80, !name.contains(where: \.isNewline) else {
            throw ProxyError.invalidRule("Enter an environment name of up to 80 bytes on one line.")
        }
        guard variables.count <= 64, variables.values.allSatisfy({ $0.utf8.count <= 4_096 }) else {
            throw ProxyError.invalidRule("Use up to 64 variables with values of up to 4,096 bytes each.")
        }
        guard variables["baseURL"] == nil, variables.keys.allSatisfy(Self.isVariableName) else {
            throw ProxyError.invalidRule("Use letters, numbers and underscores in variable names, starting with a letter or underscore. baseURL is reserved.")
        }
        self.id = id
        self.name = name
        self.origin = origin
        self.variables = variables
    }

    public func resolveURL(_ template: String) throws -> String {
        guard template.utf8.count <= ProxyHTTP.targetLimit else { throw ProxyError.tooLarge }
        let url = try expand(template, limit: ProxyHTTP.targetLimit)
        let target = try ProxyRequest(method: "GET", url: url).validated()
        guard target.origin == origin else {
            throw ProxyError.invalidRule("The request URL must match the selected environment’s origin.")
        }
        return url
    }

    public func resolve(_ template: ProxyRequest) throws -> ProxyRequest {
        var request = template
        request.url = try resolveURL(template.url)
        guard ProxyHTTP.validHeaders(template.headers), template.body.count <= ProxyHTTP.bodyLimit,
              let body = String(data: template.body, encoding: .utf8) else { throw ProxyError.invalidRequest }
        var remainingHeaderBytes = ProxyHTTP.headerLimit
        request.headers = try template.headers.map { header in
            remainingHeaderBytes -= header.name.utf8.count + 4
            let value = try expand(header.value, limit: remainingHeaderBytes)
            remainingHeaderBytes -= value.utf8.count
            return ProxyHeader(name: header.name, value: value)
        }
        request.body = Data(try resolveBody(body).utf8)
        _ = try request.validated()
        return request
    }

    public func resolveBody(_ template: String) throws -> String {
        guard template.utf8.count <= ProxyHTTP.bodyLimit else { throw ProxyError.tooLarge }
        return try expand(template, limit: ProxyHTTP.bodyLimit)
    }

    private func expand(_ template: String, limit: Int) throws -> String {
        var remaining = template[...]
        var result = ""
        var available = limit

        func append(_ value: some StringProtocol) throws {
            let length = value.utf8.count
            guard length <= available else { throw ProxyError.tooLarge }
            result.append(contentsOf: value)
            available -= length
        }

        while let open = remaining.range(of: "{{") {
            try append(remaining[..<open.lowerBound])
            let field = remaining[open.upperBound...]
            guard let close = field.range(of: "}}") else {
                throw ProxyError.invalidRule("Close environment variables with }}.")
            }
            let key = String(field[..<close.lowerBound])
            guard Self.isVariableName(key) else {
                throw ProxyError.invalidRule("Use {{name}} for environment variables.")
            }
            guard let value = key == "baseURL" ? origin.description : variables[key] else {
                throw ProxyError.invalidRule("Define the variable \(key) in the selected environment.")
            }
            try append(value)
            remaining = field[close.upperBound...]
        }
        try append(remaining)
        return result
    }

    private static func isVariableName(_ name: String) -> Bool {
        guard (1...64).contains(name.utf8.count), let first = name.utf8.first,
              isLetterOrUnderscore(first) else { return false }
        return name.utf8.allSatisfy { isLetterOrUnderscore($0) || (48...57).contains($0) }
    }

    private static func isLetterOrUnderscore(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95
    }
}
#endif
