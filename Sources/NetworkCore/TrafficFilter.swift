#if os(macOS)
import Foundation

public struct TrafficFilter: Sendable {
    public enum StatusClass: Int, CaseIterable, Sendable {
        case informational = 1, success, redirection, clientError, serverError

        public var label: String { "\(rawValue)xx" }

        public func contains(_ status: Int) -> Bool { status / 100 == rawValue }
    }

    public var search = ""
    public var method: String?
    public var statusClass: StatusClass?

    public init() {}

    public func apply(to exchanges: [ProxyExchange]) -> [ProxyExchange] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return exchanges.filter { exchange in
            guard method == nil || exchange.method == method,
                  statusClass?.contains(exchange.status) != false else { return false }
            guard !query.isEmpty else { return true }
            let origin = exchange.origin
            let address = origin.description + exchange.path
            if address.localizedCaseInsensitiveContains(query) { return true }
            let defaultPort = origin.scheme == "https" ? 443 : 80
            return origin.port == defaultPort
                && "\(origin.scheme)://\(origin.host)\(exchange.path)".localizedCaseInsensitiveContains(query)
        }
    }
}

public enum TrafficBodyPreview {
    /// Validates the captured preview and adds layout without re-encoding numbers, strings or keys.
    public static func formattedJSON(_ text: String) -> String? {
        guard text.utf8.count <= 8_192, !text.utf8.contains(0),
              (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil else {
            return nil
        }

        var result: [UInt8] = []
        var depth = 0
        var previous: UInt8?
        var inString = false
        var escaped = false

        for byte in text.utf8 {
            if inString {
                result.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 92 {
                    escaped = true
                } else if byte == 34 {
                    inString = false
                }
                continue
            }
            if [9, 10, 13, 32].contains(byte) { continue }

            if byte == 125 || byte == 93 {
                guard depth > 0 else { return nil }
                depth -= 1
                let opening: UInt8 = byte == 125 ? 123 : 91
                if previous != opening { indent(depth, into: &result) }
            } else if previous == 123 || previous == 91 || previous == 44 {
                indent(depth, into: &result)
            }

            result.append(byte)
            switch byte {
            case 123, 91:
                depth += 1
                guard depth <= 48 else { return nil }
            case 58: result.append(32)
            case 34: inString = true
            default: break
            }
            previous = byte
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func indent(_ depth: Int, into bytes: inout [UInt8]) {
        bytes.append(10)
        bytes.append(contentsOf: repeatElement(32, count: depth * 2))
    }
}
#endif
