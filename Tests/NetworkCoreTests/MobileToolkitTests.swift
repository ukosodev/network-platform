#if os(macOS)
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

private func mobileRequest(_ proxy: DevelopmentProxy, origin: ProxyOrigin, target: String,
                           method: String = "GET", headers: String = "", body: String = "") throws -> String {
    let credential = Data("\(DevelopmentProxy.username):\(proxy.password)".utf8).base64EncodedString()
    let wire = "\(method) \(origin)\(target) HTTP/1.1\r\nHost: \(origin.authority)\r\n"
        + "Proxy-Authorization: Basic \(credential)\r\n\(headers)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
    return String(decoding: try LocalHTTP.exchange(port: proxy.port, request: wire, deadline: lab_now_ms() + 8_000),
                  as: UTF8.self)
}

@Test func mobileScenariosCaptureOnlyClientRequestsAndCompareMetadata() throws {
    let demo = try ProxyDemo()
    defer { withExtendedLifetime(demo) {} }
    let proxy = demo.proxy
    let origin = demo.origin

    try proxy.beginMobileScenario(name: "Checkout", platform: .iOS, appVersion: "1.0")
    #expect(throws: ProxyError.busy) { try proxy.beginMobileScenario(name: "Other", platform: .iOS, appVersion: "") }
    _ = try proxy.replay(ProxyRequest(method: "GET", url: "\(origin)/composer"))
    _ = try mobileRequest(proxy, origin: origin, target: "/checkout")
    let baseline = try #require(proxy.finishMobileScenario())
    #expect(baseline.exchanges.map(\.path) == ["/checkout"])

    try proxy.beginMobileScenario(name: "Checkout", platform: .android, appVersion: "1.1")
    _ = try mobileRequest(proxy, origin: origin, target: "/checkout")
    _ = try mobileRequest(proxy, origin: origin, target: "/checkout")
    _ = try mobileRequest(proxy, origin: origin, target: "/checkout?token=private-query")
    _ = try mobileRequest(proxy, origin: origin, target: "/submit", method: "POST",
                          headers: "Authorization: Bearer private-token\r\n", body: "private-body")

    let recording = try #require(proxy.finishMobileScenario())
    let comparison = MobileScenario.compare(baseline: baseline, candidate: recording)
    let checkout = try #require(comparison.first { $0.endpoint.path == "/checkout" })
    #expect(checkout.baseline?.requests == 1)
    #expect(checkout.candidate?.requests == 3)
    #expect(checkout.extraCalls == 2)
    #expect(checkout.candidate?.possibleDuplicates == 1)
    let submit = try #require(comparison.first { $0.endpoint.path == "/submit" })
    #expect(submit.baseline == nil)
    #expect(submit.candidate?.requestBytes == "private-body".utf8.count)
    #expect(submit.candidate?.responseBytes ?? 0 > 0)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-scenario-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let data = try recording.export()
    let json = String(decoding: data, as: UTF8.self)
    #expect(!json.contains("private-"))
    #expect(!json.contains(proxy.password))
    try data.write(to: url, options: .atomic)
    let reloaded = try MobileScenario.read(from: url)
    #expect(reloaded.id == recording.id)
    #expect(reloaded.platform == .android)
    #expect(reloaded.appVersion == "1.1")
    #expect(reloaded.exchanges.map(\.hasQuery) == [false, false, true, false])

    let otherVersion = json.replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":2"#)
    try Data(otherVersion.utf8).write(to: url, options: .atomic)
    #expect(throws: ProxyError.self) { try MobileScenario.read(from: url) }
}

@Test func mobileConnectivitySimulatesDelayAndOfflineWithoutContactingUpstream() throws {
    let contacts = Locked(0)
    let upstream = try LocalListener(timeout: 4_000) { socket, deadline in
        let channel = ProxyChannel(socket: socket, deadline: deadline)
        guard (try? channel.readRequest()) != nil else { return }
        contacts.withValue { $0 += 1 }
        _ = channel.send(ProxyResponse(status: 200).wire(method: "GET"))
    }
    defer { withExtendedLifetime(upstream) {} }
    let origin = try ProxyOrigin("http://127.0.0.1:\(upstream.port)")
    let proxy = try DevelopmentProxy(origins: [origin])
    let request = ProxyRequest(method: "GET", url: "\(origin)/connectivity")
    proxy.setMobileConnectivity(.offline)
    #expect(try proxy.replay(request).status == 503)
    #expect(contacts.withValue { $0 } == 0)
    proxy.setMobileConnectivity(.delayed)
    #expect(try proxy.replay(request).elapsedMilliseconds >= 480)
    #expect(contacts.withValue { $0 } == 1)
    proxy.setMobileConnectivity(.direct)
    #expect(try proxy.replay(request).status == 200)
    #expect(contacts.withValue { $0 } == 2)
}

@Test func mobileCountryFixturesOnlyOverrideTheMatchingTestCountry() throws {
    let demo = try ProxyDemo()
    defer { withExtendedLifetime(demo) {} }
    let exchange = try demo.proxy.replay(ProxyRequest(method: "GET", url: "\(demo.origin)/settings"))
    var draft = CaptureMockDraft(exchange: exchange)
    draft.country = "ES"
    draft.body = #"{"country":"ES","flags":{"test":true}}"#
    draft.contentType = .json
    let script = try draft.appending(to: "[]")
    let rules = try ProxyScript.compile(script)
    try demo.proxy.replaceRules([], script: rules)
    #expect(try mobileRequest(demo.proxy, origin: demo.origin, target: "/settings",
                              headers: "X-Test-Country: ES\r\n").hasSuffix(draft.body))
    #expect(try mobileRequest(demo.proxy, origin: demo.origin, target: "/settings",
                              headers: "X-Test-Country: FR\r\n").hasSuffix("x-demo: (unset)\n"))
    #expect(try mobileRequest(demo.proxy, origin: demo.origin, target: "/settings",
                              headers: "X-Test-Country: ES\r\nX-Test-Country: FR\r\n").hasSuffix("x-demo: (unset)\n"))
    let fixture = try #require(JSONSerialization.jsonObject(with: draft.mobileFixture()) as? [String: Any])
    #expect(fixture["path"] as? String == "/settings")
    #expect(fixture["country"] as? String == "ES")
    #expect(fixture["body"] as? String == draft.body)
    #expect(fixture["origin"] == nil)
}

@Test func mobileTargetDiscoveryParsesDeviceStatesAndRestrictsLinks() throws {
    let ios = #"""
    {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-0":[
      {"name":"iPhone","udid":"4484DFBD-237A-4E66-A95B-5C2311B23445","state":"Booted"},
      {"name":"iPad","udid":"551DF71C-3782-43EA-B603-AB2E0588D6FE","state":"Shutdown"}],
     "com.apple.CoreSimulator.SimRuntime.watchOS-11-0":[
      {"name":"Watch","udid":"024E69D7-C611-4865-9860-6975458ED491","state":"Booted"}]}}
    """#
    let simulators = try MobileTargets.simulators(from: Data(ios.utf8))
    #expect(simulators.map(\.name) == ["iPhone", "iPad"])
    #expect(simulators.map(\.canOpenLink) == [true, false])
    let android = """
    List of devices attached
    emulator-5554 device product:sdk model:Pixel_8 transport_id:1
    emulator-5556 offline
    ABC123 unauthorized
    """
    let devices = MobileTargets.androidDevices(from: android)
    #expect(devices.map(\.kind) == [.emulator, .emulator, .androidDevice])
    #expect(devices.map(\.canOpenLink) == [true, false, false])
    #expect(devices.first?.name == "Pixel 8")
    #expect(try MobileTargets.validatedLink("example://path?item=1&currency=EUR") == "example://path?item=1&currency=EUR")
    #expect(MobileTargets.shellQuote("https://example.test/a'b") == "'https://example.test/a'\\''b'")
    for url in ["file:///etc/hosts", "javascript:alert(1)", "https://name:password@example.test", "https://"] {
        #expect(throws: ProxyError.self) { try MobileTargets.validatedLink(url) }
    }
}


@Test func versionedMobilePlanAppliesOnlyDuringCaptureAndComparesNormalizedEndpoints() throws {
    let demo = try ProxyDemo()
    defer { withExtendedLifetime(demo) {} }
    let proxy = demo.proxy
    let origin = demo.origin
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("network-lab-plan-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("checkout.json")
    let planJSON = #"""
    {
      "schemaVersion": 1, "name": "Checkout", "origin": "\#(origin)",
      "link": "networklab-demo://checkout", "networkProfile": "intermittent",
      "routeTemplates": ["/orders/{id}"],
      "mocks": [{"method":"GET","path":"/settings","country":"ES","status":200,
                 "contentType":"application/json","body":"{\"checkout\":true}"}],
      "budget": {"maxRequests": 3, "maxResponseBytes": 1000, "maxRequestMilliseconds": 2000}
    }
    """#
    try Data(planJSON.utf8).write(to: file)
    let plan = try MobileScenarioPlan.read(from: file)
    try proxy.beginMobileScenario(name: "Checkout", platform: .iOS, appVersion: "1")
    _ = try mobileRequest(proxy, origin: origin, target: "/orders/123")
    let baseline = try #require(proxy.finishMobileScenario())

    try proxy.beginMobileScenario(plan: plan, platform: .android, appVersion: "2")
    #expect(try mobileRequest(proxy, origin: origin, target: "/settings",
                              headers: "X-Test-Country: ES\r\n").hasSuffix(#"{"checkout":true}"#))
    _ = try mobileRequest(proxy, origin: origin, target: "/orders/456")
    _ = try mobileRequest(proxy, origin: origin, target: "/orders/789")
    #expect(try mobileRequest(proxy, origin: origin, target: "/orders/123").contains("503"))
    let candidate = try #require(proxy.finishMobileScenario())
    #expect(plan.budget.violations(in: baseline).isEmpty)
    #expect(plan.budget.violations(in: candidate).count == 1)
    let comparison = MobileScenario.compare(baseline: baseline, candidate: candidate, plan: plan)
    let order = try #require(comparison.first { $0.endpoint.path == "/orders/{id}" })
    #expect(order.baseline?.requests == 1)
    #expect(order.candidate?.requests == 3)
    #expect(order.candidate?.failures == 1)
    #expect(order.candidate?.rapidRepeats == 0)
    #expect(comparison.first { $0.endpoint.path == "/settings" }?.isNewEndpoint == true)
    #expect(try mobileRequest(proxy, origin: origin, target: "/settings",
                              headers: "X-Test-Country: ES\r\n").hasSuffix("x-demo: (unset)\n"))

    try Data(planJSON.replacingOccurrences(of: "/orders/{id}", with: "/orders/order-{id}").utf8).write(to: file)
    #expect(throws: ProxyError.self) { try MobileScenarioPlan.read(from: file) }
}
#endif
