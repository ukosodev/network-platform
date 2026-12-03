#if os(macOS)
import Foundation

public extension ProxyExchange {
    /// Copies the recorded method and path. Captured credentials, query strings and bodies are never exported.
    var sanitizedCurlCommand: String {
        Self.curlCommand(method: method, origin: origin, path: path)
    }

    internal static func curlCommand(method: String, origin: ProxyOrigin, path: String) -> String {
        let quotedURL = (origin.description + path).replacingOccurrences(of: "'", with: "'\\''")
        return "curl --globoff --request \(method) --url '\(quotedURL)'"
    }
}

public enum CaptureExport {
    /// A metadata-only HAR 1.2. The caller chooses which exchanges to include.
    public static func har(_ exchanges: [ProxyExchange]) throws -> Data {
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entries: [[String: Any]] = exchanges.filter { !$0.isEncryptedTunnel && !$0.isPending }.map { exchange in
            let time = max(0, exchange.elapsedMilliseconds)
            return [
                "startedDateTime": timestamp.string(from: exchange.startedAt),
                "time": time,
                "request": [
                    "method": exchange.method,
                    "url": exchange.origin.description + exchange.path,
                    "httpVersion": "HTTP/1.1",
                    "cookies": [],
                    "headers": [],
                    "queryString": [],
                    "headersSize": -1,
                    "bodySize": -1
                ],
                "response": [
                    "status": exchange.status,
                    "statusText": "",
                    "httpVersion": "HTTP/1.1",
                    "cookies": [],
                    "headers": [],
                    "content": ["size": exchange.responseBytes, "mimeType": ""],
                    "redirectURL": "",
                    "headersSize": -1,
                    "bodySize": exchange.responseBytes
                ],
                "cache": [:],
                "timings": ["send": 0, "wait": time, "receive": 0],
                "comment": "Network Lab exported metadata only. Detailed timing phases were not measured."
            ]
        }
        let archive = ["log": ["version": "1.2",
                               "creator": ["name": "Network Lab", "version": "1"],
                               "entries": entries] as [String: Any]]
        return try JSONSerialization.data(withJSONObject: archive, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}
#endif
