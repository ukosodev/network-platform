#if os(macOS)
import Dispatch
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

private func client(_ proxy: DevelopmentProxy, origin: ProxyOrigin, target: String,
                    method: String = "GET", body: String = "") throws -> String {
    let authentication = Data("\(DevelopmentProxy.username):\(proxy.password)".utf8).base64EncodedString()
    let wire = "\(method) \(origin)\(target) HTTP/1.1\r\nHost: \(origin.authority)\r\n"
        + "Proxy-Authorization: Basic \(authentication)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    return try String(decoding: LocalHTTP.exchange(port: proxy.port, request: wire,
        deadline: lab_now_ms() + 8_000), as: UTF8.self)
}

private func pending(_ proxy: DevelopmentProxy) throws -> PausedRequest {
    let until = DispatchTime.now() + .seconds(2)
    while proxy.pausedRequests.isEmpty && .now() < until {
        Thread.sleep(forTimeInterval: 0.005)
    }
    return try #require(proxy.pausedRequests.first)
}

@Test func liveBreakpointCanEditAndForwardTheOriginalRequest() throws {
    let demo = try ProxyDemo()
    let proxy = demo.proxy
    let origin = demo.origin
    defer { withExtendedLifetime(demo) {} }
    try proxy.setRequestBreakpoint(RequestBreakpoint(origin: origin, method: "POST", path: "/original"))

    let response = Locked<String?>(nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let wire = try? client(proxy, origin: origin, target: "/original?private=original", method: "POST", body: "before")
        response.withValue { $0 = wire }
        done.signal()
    }

    let hold = try pending(proxy)
    #expect(hold.breakpoint.path == "/original")
    #expect(hold.hasQuery)
    #expect(hold.body == "before")
    #expect(try client(proxy, origin: origin, target: "/unrelated").contains("GET /unrelated"))
    #expect(try proxy.replay(ProxyRequest(method: "POST", url: "\(origin)/original")).status == 200)
    #expect(throws: ProxyError.invalidRequest) {
        try proxy.resolveBreakpoint(hold.id, decision: .forward(path: "https://different.invalid/path", body: nil))
    }
    #expect(proxy.pausedRequests.first?.id == hold.id)
    try proxy.resolveBreakpoint(hold.id, decision: .forward(path: "/changed", body: "after"))
    try #require(done.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(response.withValue { $0 }?.contains("POST /changed\nx-demo: (unset)\nafter") == true)
    #expect(proxy.exchanges.first?.path == "/changed")
    #expect(proxy.exchanges.first?.hasQuery == true)
    #expect(proxy.pausedRequests.isEmpty)
    #expect(throws: ProxyError.breakpointUnavailable) {
        try proxy.resolveBreakpoint(hold.id, decision: .cancel)
    }
}

@Test func disarmingCancelsAPausedRequestWithoutForwarding() throws {
    let demo = try ProxyDemo()
    let proxy = demo.proxy
    let origin = demo.origin
    defer { withExtendedLifetime(demo) {} }

    try proxy.setRequestBreakpoint(RequestBreakpoint(origin: origin, method: "GET", path: "/stop"))
    let response = Locked<String?>(nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let wire = try? client(proxy, origin: origin, target: "/stop")
        response.withValue { $0 = wire }
        done.signal()
    }
    _ = try pending(proxy)
    try proxy.setRequestBreakpoint(nil)
    try #require(done.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(response.withValue { $0 }?.hasPrefix("HTTP/1.1 503") == true)
    #expect(proxy.exchanges.isEmpty)
}

@Test func expiredBreakpointDoesNotForwardOrExposeMetadataOnlyBody() throws {
    let breakpoints = RequestBreakpoints(timeoutMilliseconds: 50)
    let origin = try ProxyOrigin("https://test.invalid")
    let rule = try RequestBreakpoint(origin: origin, method: "POST", path: "/deadline")
    try breakpoints.arm(rule)
    let request = ProxyRequest(method: "POST", url: "\(origin)/deadline", body: Data("private".utf8))
    #expect(throws: ProxyError.breakpointExpired) {
        try breakpoints.intercept(request, allowBodyEditing: false) { _ in }
    }
    #expect(breakpoints.pending.isEmpty)
}

@Test func responseBreakpointCanEditStatusAndBodyBeforeForwardingAndRecording() throws {
    let demo = try ProxyDemo()
    let proxy = demo.proxy
    let origin = demo.origin
    defer { withExtendedLifetime(demo) {} }
    try proxy.setResponseBreakpoint(RequestBreakpoint(origin: origin, method: "GET", path: "/response"))
    defer { try? proxy.setResponseBreakpoint(nil) }
    let wire = Locked<String?>(nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let response = try? client(proxy, origin: origin, target: "/response")
        wire.withValue { $0 = response }
        done.signal()
    }
    let until = DispatchTime.now() + .seconds(2)
    while proxy.pausedResponses.isEmpty && .now() < until { Thread.sleep(forTimeInterval: 0.005) }
    let hold = try #require(proxy.pausedResponses.first)
    #expect(hold.status == 200)
    #expect(hold.body?.hasPrefix("GET /response") == true)
    #expect(proxy.exchanges.isEmpty)
    #expect(try proxy.replay(ProxyRequest(method: "GET", url: "\(origin)/response")).status == 200)
    #expect(throws: ProxyError.invalidRequest) {
        try proxy.resolveResponseBreakpoint(hold.id, decision: .forward(status: 204, body: "forbidden"))
    }
    try proxy.resolveResponseBreakpoint(hold.id, decision: .forward(status: 202, body: "edited response"))
    try #require(done.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(wire.withValue { $0 }?.hasPrefix("HTTP/1.1 202 ") == true)
    #expect(wire.withValue { $0 }?.hasSuffix("edited response") == true)
    #expect(proxy.exchanges.first?.status == 202)
    #expect(proxy.pausedResponses.isEmpty)
}
#endif
