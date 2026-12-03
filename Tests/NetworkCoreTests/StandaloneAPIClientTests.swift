#if os(macOS)
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

@Test func standaloneClientExecutesEditableGraphQLWithInMemoryCredentials() throws {
    let observed = Locked<IncomingRequest?>(nil)
    let fixture = try LocalListener(timeout: 2_000) { socket, deadline in
        let channel = ProxyChannel(socket: socket, deadline: deadline)
        guard let request = try? channel.readRequest() else { return }
        observed.withValue { $0 = request }
        let response = ProxyResponse(status: 200, headers: [
            ProxyHeader(name: "content-type", value: "application/json"),
            ProxyHeader(name: "set-cookie", value: "test-session=hidden")
        ], body: Data(#"{"data":{"item":true}}"#.utf8))
        _ = channel.send(response.wire(method: request.method))
    }
    defer { withExtendedLifetime(fixture) {} }
    let request = try StandaloneAPIClient.graphQL(url: "http://127.0.0.1:\(fixture.port)/graphql",
        headers: [ProxyHeader(name: "x-fixture", value: "editable")],
        query: "query Test($id: ID!) { item(id: $id) }",
        variables: #"{"id":1234567890123456789012345}"#, operation: "Test")
    let result = try StandaloneAPIClient.execute(request, authentication: .bearer("test-token"))
    let received = try #require(observed.withValue { $0 })
    #expect(received.method == "POST")
    #expect(received.values("content-type") == ["application/json"])
    #expect(received.values("authorization") == ["Bearer test-token"])
    #expect(received.values("x-fixture") == ["editable"])
    #expect(String(decoding: received.body, as: UTF8.self).contains("1234567890123456789012345"))
    #expect(result.headers.contains(ProxyHeader(name: "set-cookie", value: "[redacted]")))
    #expect(result.status == 200)
    #expect(String(decoding: result.body, as: UTF8.self) == #"{"data":{"item":true}}"#)
}

@Test func standaloneRESTCanExecuteADraftFromCapturedTraffic() throws {
    let demo = try ProxyDemo()
    defer { withExtendedLifetime(demo) {} }
    let exchange = try demo.proxy.replay(ProxyRequest(method: "GET", url: "\(demo.origin)/old?token=hidden",
        headers: [ProxyHeader(name: "authorization", value: "Bearer not-in-the-draft")]))
    var draft = StandaloneAPIClient.draft(from: exchange)
    #expect(draft.url == "\(demo.origin)/old")
    #expect(draft.headers.isEmpty)

    draft.url = "\(demo.origin)/new"
    draft.method = "POST"
    draft.headers = [ProxyHeader(name: "x-demo", value: "from-client")]
    draft.body = Data("updated".utf8)
    let result = try StandaloneAPIClient.execute(draft)
    #expect(result.status == 200)
    #expect(String(decoding: result.body, as: UTF8.self) == "POST /new\nx-demo: from-client\nupdated")
    #expect(demo.proxy.exchanges.count == 1)
}

@Test func standaloneClientRejectsAmbiguousAuthAndInvalidGraphQLVariables() throws {
    let address = "http://test.invalid/api"
    let request = ProxyRequest(method: "GET", url: address)
    #expect(throws: ProxyError.invalidRule("Use HTTPS to send credentials to a remote API.")) {
        try StandaloneAPIClient.execute(request, authentication: .basic(username: "test", password: "example"))
    }
    #expect(throws: ProxyError.invalidRule("Use the authorization field or the Authorization header.")) {
        try StandaloneAPIClient.execute(ProxyRequest(method: "GET", url: address,
                headers: [ProxyHeader(name: "authorization", value: "Bearer example")]),
            authentication: .bearer("example"))
    }
    #expect(throws: ProxyError.invalidRule("GraphQL variables must be a JSON object.")) {
        try StandaloneAPIClient.graphQL(url: address, headers: [], query: "query { item }", variables: "[]")
    }
}

@Test func standaloneClientSendsTheSameDraftToTwoEnvironments() throws {
    let first = try ProxyDemo()
    let second = try ProxyDemo()
    defer { withExtendedLifetime((first, second)) {} }
    let draft = ProxyRequest(method: "POST", url: "{{baseURL}}/{{route}}?source=client",
        headers: [ProxyHeader(name: "x-demo", value: "{{label}}")],
        body: Data(#"{"id":{{itemID}}}"#.utf8))

    let environments = [
        try APIEnvironment(name: "Dev", origin: first.origin,
                           variables: ["label": "dev", "route": "local", "itemID": "1"]),
        try APIEnvironment(name: "Staging", origin: second.origin,
                           variables: ["label": "staging", "route": "preview", "itemID": "2"])
    ]
    let firstRequest = try environments[0].resolve(draft)
    let secondRequest = try environments[1].resolve(draft)
    #expect(firstRequest.url == "\(first.origin)/local?source=client")
    #expect(secondRequest.url == "\(second.origin)/preview?source=client")
    let firstResponse = try StandaloneAPIClient.execute(firstRequest)
    let secondResponse = try StandaloneAPIClient.execute(secondRequest)
    #expect(String(decoding: firstResponse.body, as: UTF8.self) == "POST /local\nx-demo: dev\n{\"id\":1}")
    #expect(String(decoding: secondResponse.body, as: UTF8.self) == "POST /preview\nx-demo: staging\n{\"id\":2}")
    #expect(draft.url == "{{baseURL}}/{{route}}?source=client")
}

@Test func environmentRejectsOtherOriginsAndInvalidTemplatesBeforeSending() throws {
    let origin = try ProxyOrigin("https://api.example.test")
    let largeValue = String(repeating: "a", count: 4_096)
    let environment = try APIEnvironment(name: "Dev", origin: origin,
        variables: ["dest": "https://outside.test", "large": largeValue, "line": "a\r\nX-Other: b"])
    #expect(try environment.resolveURL("https://api.example.test/items") == "https://api.example.test/items")
    for template in ["{{dest}}/items", "{{baseURL}}.outside.test/items", "{{baseURL}}@outside.test/items",
                     "https://api.example.test:444/items", "http://api.example.test/items", "{{missing}}/items"] {
        #expect(throws: ProxyError.self) { try environment.resolveURL(template) }
    }
    #expect(throws: ProxyError.tooLarge) { try environment.resolveURL("{{baseURL}}/{{large}}") }
    #expect(throws: ProxyError.self) { try environment.resolveBody("{{open") }
    #expect(throws: ProxyError.self) {
        try environment.resolve(ProxyRequest(method: "GET", url: "{{baseURL}}",
            headers: [ProxyHeader(name: "x-demo", value: "{{line}}")]))
    }
    #expect(throws: ProxyError.self) {
        try APIEnvironment(name: "Dev", origin: origin, variables: ["baseURL": "https://outside.test"])
    }
}

@Test func environmentExpandsGraphQLVariablesBeforeJSONValidation() throws {
    let origin = try ProxyOrigin("https://api.example.test")
    let environment = try APIEnvironment(name: "Dev", origin: origin, variables: ["id": "42", "label": "{{id}}"])
    let variables = try environment.resolveBody(#"{"id":{{id}},"label":"{{label}}"}"#)
    let request = try StandaloneAPIClient.graphQL(url: environment.resolveURL("{{baseURL}}/graphql"),
        headers: [], query: "query { item }", variables: variables)
    #expect(String(decoding: request.body, as: UTF8.self).contains(#""variables":{"id":42,"label":"{{id}}"}"#))
}

@Test func apiCollectionExportsSanitizedDraftAndRunsOrderedAssertions() throws {
    let demo = try ProxyDemo()
    defer { withExtendedLifetime(demo) {} }
    let request = ProxyRequest(method: "POST", url: "\(demo.origin)/old?token=hidden", headers: [
        ProxyHeader(name: "authorization", value: "Bearer hidden"),
        ProxyHeader(name: "content-type", value: "text/plain")
    ], body: Data("private-body".utf8))
    let exported = try APICollection.single(from: request, expectedStatus: 200, includeBody: false).export()
    let text = String(decoding: exported, as: UTF8.self)
    #expect(!text.contains("hidden"))
    #expect(!text.contains("private-body"))
    #expect(text.contains("content-type"))

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-api-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let json = #"""
    {"schemaVersion":1,"name":"Example","origin":"http://example.invalid",
     "variables":{"route":"checkout"},"requests":[
       {"name":"Correct body","folder":"Orders","method":"POST","target":"/{{route}}",
        "body":"test body","expect":{"status":200,"bodyContains":"test body"}},
       {"name":"Wrong status","method":"GET","target":"/check","expect":{"status":201}}
     ]}
    """#
    try Data(json.utf8).write(to: file)
    let results = try APICollection.read(from: file).run(originOverride: demo.origin)
    #expect(results.map(\.name) == ["Orders / Correct body", "Wrong status"])
    #expect(results[0].failure == nil)
    #expect(results[1].failure == "Expected HTTP 201.")
}
#endif
