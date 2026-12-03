import Foundation

struct TrafficCase: Identifiable, Sendable {
    enum Group: String, CaseIterable {
        case reads = "Read and inspect"
        case writes = "Write and upload"
        case responses = "Responses and failures"
        case publicAPI = "Public API"
    }

    let id: String
    let name: String
    let method: String
    let path: String
    let group: Group
    var expected: Int = 200
    var headers: [String: String] = [:]
    var payload: Data?
    var followsRedirect = false

    static let publicOrigin = "https://jsonplaceholder.typicode.com"
    static let demoOrigin = "http://localhost:8765"
    static let uploadBoundary = "TrafficPlaygroundSyntheticBoundary"

    private static let jsonHeader = ["Content-Type": "application/json"]
    private static let jsonBody = Data(#"{"item":"sample","quantity":2}"#.utf8)
    private static let multipart = Data(("--\(uploadBoundary)\r\n"
        + "Content-Disposition: form-data; name=\"note\"\r\n\r\nSynthetic upload\r\n"
        + "--\(uploadBoundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"demo.txt\"\r\n"
        + "Content-Type: text/plain\r\n\r\nTraffic Playground fixture\r\n--\(uploadBoundary)--\r\n").utf8)

    static let all: [Self] = [
        .init(id: "query", name: "Query parameters", method: "GET", path: "/echo?category=demo&limit=2", group: .reads),
        .init(id: "headers", name: "Synthetic auth and cookies", method: "GET", path: "/echo", group: .reads,
              headers: ["Authorization": "Bearer synthetic-demo-token", "Cookie": "playground=synthetic", "X-Request-ID": "demo-123"]),
        .init(id: "head", name: "Response headers only", method: "HEAD", path: "/echo", group: .reads),
        .init(id: "options", name: "Allowed methods", method: "OPTIONS", path: "/echo", group: .reads, expected: 204),
        .init(id: "xml", name: "XML response", method: "GET", path: "/xml", group: .reads),
        .init(id: "html", name: "HTML response", method: "GET", path: "/html", group: .reads),
        .init(id: "image", name: "PNG image", method: "GET", path: "/image", group: .reads),
        .init(id: "download", name: "Binary download · 64 KB", method: "GET", path: "/binary", group: .reads),
        .init(id: "post", name: "Create with JSON", method: "POST", path: "/items", group: .writes,
              expected: 201, headers: jsonHeader, payload: jsonBody),
        .init(id: "form", name: "URL-encoded form", method: "POST", path: "/form", group: .writes,
              headers: ["Content-Type": "application/x-www-form-urlencoded"], payload: Data("name=demo+user&quantity=2".utf8)),
        .init(id: "multipart", name: "Multipart file upload", method: "POST", path: "/upload", group: .writes,
              headers: ["Content-Type": "multipart/form-data; boundary=\(uploadBoundary)"], payload: multipart),
        .init(id: "upload", name: "Binary upload · 64 KB", method: "POST", path: "/upload", group: .writes,
              headers: ["Content-Type": "application/octet-stream"], payload: Data(repeating: 0xA5, count: 65_536)),
        .init(id: "put", name: "Replace with PUT", method: "PUT", path: "/items/42", group: .writes, headers: jsonHeader, payload: jsonBody),
        .init(id: "patch", name: "Update with PATCH", method: "PATCH", path: "/items/42", group: .writes, headers: jsonHeader,
              payload: Data(#"{"quantity":3}"#.utf8)),
        .init(id: "delete", name: "Delete a synthetic item", method: "DELETE", path: "/items/42", group: .writes, expected: 204),
        .init(id: "graphql", name: "GraphQL query", method: "POST", path: "/graphql", group: .writes, headers: jsonHeader,
              payload: Data(#"{"query":"query Item($id: ID!) { item(id: $id) { id name } }","variables":{"id":"42"}}"#.utf8)),
        .init(id: "redirect", name: "Follow a same-origin redirect", method: "GET", path: "/redirect", group: .responses, followsRedirect: true),
        .init(id: "slow", name: "Delayed response", method: "GET", path: "/slow", group: .responses),
        .init(id: "not-modified", name: "Conditional GET · 304", method: "GET", path: "/cache", group: .responses,
              expected: 304, headers: ["If-None-Match": "\"playground-v1\""]),
        .init(id: "401", name: "Unauthorized", method: "GET", path: "/status/401", group: .responses, expected: 401),
        .init(id: "404", name: "Not found", method: "GET", path: "/status/404", group: .responses, expected: 404),
        .init(id: "429", name: "Rate limited", method: "GET", path: "/status/429", group: .responses, expected: 429),
        .init(id: "500", name: "Upstream error", method: "GET", path: "/status/500", group: .responses, expected: 500),
        .init(id: "public-one", name: "JSONPlaceholder · single post", method: "GET", path: "/posts/1", group: .publicAPI),
        .init(id: "public-list", name: "JSONPlaceholder · filtered list", method: "GET", path: "/posts?userId=1", group: .publicAPI)
    ]

    func makeRequest(localOrigin: String) throws -> URLRequest {
        let value = group == .publicAPI ? Self.publicOrigin : localOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var origin = URLComponents(string: value),
              let scheme = origin.scheme, ["http", "https"].contains(scheme),
              let host = origin.host, !host.isEmpty, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil, ["", "/"].contains(origin.percentEncodedPath),
              origin.port.map({ (1...65535).contains($0) }) != false,
              let target = URLComponents(string: path) else { throw PlaygroundError.invalidOrigin }
        origin.percentEncodedPath = target.percentEncodedPath
        origin.percentEncodedQuery = target.percentEncodedQuery
        guard let url = origin.url else { throw PlaygroundError.invalidOrigin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpMethod = method
        request.httpBody = payload
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}
