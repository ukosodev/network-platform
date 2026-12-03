#if os(macOS)
import Dispatch
import Foundation
import LoopbackSockets
import Testing
@testable import NetworkCore

private func recordingRequest(_ proxy: DevelopmentProxy, origin: ProxyOrigin, path: String) throws -> String {
    let credential = Data("\(DevelopmentProxy.username):\(proxy.password)".utf8).base64EncodedString()
    let wire = "GET \(origin)\(path) HTTP/1.1\r\nHost: \(origin.authority)\r\nProxy-Authorization: Basic \(credential)\r\n\r\n"
    let bytes = try LocalHTTP.exchange(port: proxy.port, request: wire, deadline: lab_now_ms() + 8_000)
    return String(decoding: bytes, as: UTF8.self)
}

@Test func pausingRecordingPreservesForwardingAndPreviouslyCapturedExchanges() throws {
    let demo = try ProxyDemo()
    let proxy = demo.proxy
    let origin = demo.origin
    defer { withExtendedLifetime(demo) {} }

    #expect(proxy.isRecording)
    #expect(try recordingRequest(proxy, origin: origin, path: "/before").contains("200 OK"))
    proxy.setRecording(false)
    #expect(!proxy.isRecording)
    #expect(try recordingRequest(proxy, origin: origin, path: "/paused").contains("GET /paused"))
    let replay = try proxy.replay(ProxyRequest(method: "GET", url: "\(origin)/replay"))
    #expect(replay.status == 200)
    #expect(proxy.exchanges.map(\.path) == ["/before"])

    proxy.clear()
    #expect(!proxy.isRecording)
    #expect(proxy.exchanges.isEmpty)
    proxy.setRecording(true)
    #expect(try recordingRequest(proxy, origin: origin, path: "/after").contains("GET /after"))
    #expect(proxy.exchanges.map(\.path) == ["/after"])

    proxy.stop()
    proxy.setRecording(true)
    #expect(!proxy.isRecording)
    #expect(proxy.exchanges.isEmpty)
}

@Test func recordingToggleExcludesAnExchangeStillInFlightWhenResumed() throws {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let upstream = try LocalListener(timeout: 4_000) { socket, deadline in
        let channel = ProxyChannel(socket: socket, deadline: deadline)
        guard (try? channel.readRequest()) != nil else { return }
        entered.signal()
        guard release.wait(timeout: .now() + .seconds(2)) == .success else { return }
        _ = channel.send(ProxyResponse(status: 200).wire(method: "GET"))
    }
    let origin = try ProxyOrigin("http://127.0.0.1:\(upstream.port)")
    let proxy = try DevelopmentProxy(origins: [origin])
    let finished = DispatchSemaphore(value: 0)
    let result = Locked<String?>(nil)
    DispatchQueue.global().async {
        defer { finished.signal() }
        let response = try? recordingRequest(proxy, origin: origin, path: "/in-flight")
        result.withValue { $0 = response }
    }
    defer {
        release.signal()
        withExtendedLifetime(upstream) {}
    }
    try #require(entered.wait(timeout: .now() + .seconds(2)) == .success)
    proxy.setRecording(false)
    proxy.setRecording(true)
    release.signal()
    try #require(finished.wait(timeout: .now() + .seconds(2)) == .success)
    #expect(result.withValue { $0 }?.contains("200 OK") == true)
    #expect(proxy.isRecording)
    #expect(proxy.exchanges.isEmpty)
}
#endif
