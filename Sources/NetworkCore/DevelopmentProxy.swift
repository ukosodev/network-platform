#if os(macOS)
import Foundation
import LoopbackSockets
import ProxyTransport

public struct ProxyTLSConfiguration: Sendable {
    public let identity: Data
    public let password: String
    public let upstreamCAFile: String?

    public init(identity: Data, password: String, upstreamCAFile: String? = nil) {
        self.identity = identity
        self.password = password
        self.upstreamCAFile = upstreamCAFile
    }
}

public struct ProxyExchange: Identifiable, Sendable {
    public enum Source: String, Sendable { case client = "Proxy client", replay = "Composer" }

    public internal(set) var id = UUID()
    public let source: Source
    public let method: String
    public let origin: ProxyOrigin
    public let path: String
    public let hasQuery: Bool
    public let status: Int
    public let startedAt: Date
    public let elapsedMilliseconds: Int64
    public let requestBytes: Int
    public let responseBytes: Int
    public let mocked: Bool
    public let requestHeaderNames: [String]
    public let responseHeaderNames: [String]
    public let requestPreview: String?
    public let responsePreview: String?
    public let responseBeforeRulesPreview: String?
    public let draft: ProxyRequest?
    public internal(set) var inspectedTarget: String? = nil
    public internal(set) var inspectedRequestHeaders: [ProxyHeader] = []
    public internal(set) var inspectedResponseHeaders: [ProxyHeader] = []

    public var isPending: Bool { status == 0 }
    public var isEncryptedTunnel: Bool { method == "CONNECT" }
}

private final class TLSIdentity: @unchecked Sendable {
    let reference: OpaquePointer
    let upstreamCAFile: String?

    init(_ configuration: ProxyTLSConfiguration) throws {
        guard configuration.identity.count <= 131_072,
              !configuration.password.utf8.contains(0),
              let reference = configuration.identity.withUnsafeBytes({
                  proxy_import_identity($0.baseAddress, $0.count, configuration.password)
              }) else { throw ProxyError.invalidTLSIdentity }
        self.reference = reference
        upstreamCAFile = configuration.upstreamCAFile
    }

    deinit { proxy_free_identity(reference) }
}

public final class DevelopmentProxy: Sendable {
    public let port: UInt16
    public let password: String
    public static let username = "networklab"
    private let listener: LocalListener
    private let engine: ProxyEngine

    public convenience init(origins: Set<ProxyOrigin>, tls: [ProxyOrigin: ProxyTLSConfiguration] = [:],
                capturePreviews: Bool = false) throws {
        try self.init(origins: origins, tls: tls, capturePreviews: capturePreviews, requiresPassword: true)
    }

    init(origins: Set<ProxyOrigin>, tls: [ProxyOrigin: ProxyTLSConfiguration],
         capturePreviews: Bool, requiresPassword: Bool, capturesPublicTraffic: Bool = false, warpPort: UInt16 = 0) throws {
        guard capturesPublicTraffic ? (!requiresPassword && origins.count <= 32) : (1...32).contains(origins.count),
              Set(tls.keys) == origins.filter({ $0.scheme == "https" }) else {
            throw ProxyError.invalidTLSIdentity
        }
        let identities = try tls.mapValues(TLSIdentity.init)
        password = UUID().uuidString + UUID().uuidString
        let engine = ProxyEngine(origins: origins, identities: identities, password: password,
                                 capturePreviews: capturePreviews, requiresPassword: requiresPassword,
                                 capturesPublicTraffic: capturesPublicTraffic, warpPort: warpPort)
        self.engine = engine
        listener = try LocalListener(concurrency: capturesPublicTraffic ? 96 : 8, timeout: 8_000, handler: engine.handle)
        port = listener.port
    }

    deinit {
        engine.breakpoints.stop()
        engine.responseBreakpoints.stop()
    }

    public func canInspectHTTPS(_ origin: ProxyOrigin) -> Bool {
        engine.canInspectHTTPS(origin)
    }

    public func enableHTTPSInspection(for origin: ProxyOrigin, identity: ProxyTLSConfiguration) throws {
        try enableHTTPSInspection([origin: identity])
    }

    public func enableHTTPSInspection(_ identities: [ProxyOrigin: ProxyTLSConfiguration]) throws {
        try engine.enableHTTPSInspection(identities)
    }

    public func setHTTPSInspectionDetails(_ enabled: Bool) {
        engine.inspectionDetails.withValue { $0 = enabled }
    }

    public func disableHTTPSInspection(for origin: ProxyOrigin) {
        engine.disableHTTPSInspection(for: origin)
    }

    public var exchanges: [ProxyExchange] { engine.state.withValue { $0.exchanges.reversed() } }

    public func beginMobileScenario(name: String, platform: MobileScenario.Platform, appVersion: String) throws {
        let scenario = try MobileScenario(name: name, platform: platform, appVersion: appVersion)
        try beginMobileScenario(scenario, configuration: nil)
    }

    public func beginMobileScenario(plan: MobileScenarioPlan, platform: MobileScenario.Platform, appVersion: String) throws {
        try plan.validate()
        let origin = try ProxyOrigin(plan.origin)
        guard engine.origins.contains(origin) else { throw ProxyError.notAllowed }
        let scenario = try MobileScenario(name: plan.name, platform: platform, appVersion: appVersion)
        try beginMobileScenario(scenario, configuration: ProxyEngine.ScenarioConfiguration(
            origin: origin, rules: plan.proxyRules(), profile: plan.networkProfile))
    }

    private func beginMobileScenario(_ scenario: MobileScenario, configuration: ProxyEngine.ScenarioConfiguration?) throws {
        try engine.state.withValue {
            guard $0.active, $0.scenario == nil else { throw ProxyError.busy }
            $0.scenario = scenario
            $0.scenarioConfiguration = configuration
        }
    }

    public func finishMobileScenario() -> MobileScenario? {
        engine.state.withValue {
            let scenario = $0.scenario
            $0.scenario = nil
            $0.scenarioConfiguration = nil
            return scenario
        }
    }

    public func setMobileConnectivity(_ profile: MobileConnectivity) {
        engine.state.withValue { $0.connectivity = profile }
    }

    public var requestBreakpoint: RequestBreakpoint? { engine.breakpoints.rule }

    public var pausedRequests: [PausedRequest] { engine.breakpoints.pending }
    public var responseBreakpoint: RequestBreakpoint? { engine.responseBreakpoints.scope }
    public var pausedResponses: [PausedResponse] { engine.responseBreakpoints.pending }

    public func setResponseBreakpoint(_ scope: RequestBreakpoint?) throws {
        if let scope, !engine.origins.contains(scope.origin) { throw ProxyError.notAllowed }
        try engine.responseBreakpoints.arm(scope)
    }

    public func resolveResponseBreakpoint(_ id: UUID, decision: ResponseBreakpointDecision) throws {
        try engine.responseBreakpoints.resolve(id, decision: decision)
    }

    public func setRequestBreakpoint(_ breakpoint: RequestBreakpoint?) throws {
        if let breakpoint, !engine.origins.contains(breakpoint.origin) { throw ProxyError.notAllowed }
        try engine.breakpoints.arm(breakpoint)
    }

    public func resolveBreakpoint(_ id: UUID, decision: BreakpointDecision) throws {
        try engine.breakpoints.resolve(id, decision: decision)
    }

    public var isRecording: Bool { engine.state.withValue { $0.active && $0.recording } }

    public func setRecording(_ recording: Bool) {
        engine.state.withValue {
            guard $0.active, $0.recording != recording else { return }
            $0.recording = recording
            $0.generation &+= 1
        }
    }

    public func replaceRules(_ rules: [ProxyRule], script: [ProxyRule]) throws {
        guard rules.count <= 32, script.count <= 32 else { throw ProxyError.tooLarge }
        let combined = rules + script
        guard combined.allSatisfy({ $0.isAllowed(in: engine.origins) }) else { throw ProxyError.notAllowed }
        try engine.state.withValue {
            guard $0.active else { throw ProxyError.busy }
            $0.rules = combined
        }
    }

    public func clear() {
        engine.state.withValue {
            $0.exchanges.removeAll()
            $0.generation &+= 1
        }
    }

    @discardableResult
    public func replay(_ request: ProxyRequest) throws -> ProxyExchange {
        guard let exchange = try engine.process(request, source: .replay).exchange else {
            throw ProxyError.busy
        }
        return exchange
    }

    public func stop() {
        engine.state.withValue {
            $0.active = false
            $0.exchanges.removeAll()
            $0.scenario = nil
            $0.scenarioConfiguration = nil
        }
        engine.breakpoints.stop()
        engine.responseBreakpoints.stop()
        listener.stop()
    }
}

private final class ProxyEngine: Sendable {
    struct ScenarioConfiguration: Sendable {
        let origin: ProxyOrigin
        let rules: [ProxyRule]
        let profile: MobileScenarioPlan.NetworkProfile
        var index = 0
    }

    struct State: Sendable {
        var exchanges: [ProxyExchange] = []
        var rules: [ProxyRule] = []
        var generation: UInt64 = 0
        var active = true
        var recording = true
        var scenario: MobileScenario?
        var scenarioConfiguration: ScenarioConfiguration?
        var connectivity = MobileConnectivity.direct
    }

    let state = Locked(State())
    let breakpoints = RequestBreakpoints()
    let responseBreakpoints = ResponseBreakpoints()
    private let configuredOrigins: Set<ProxyOrigin>
    private let identities: [ProxyOrigin: TLSIdentity]
    private let inspectionIdentities = Locked<[ProxyOrigin: TLSIdentity]>([:])
    let inspectionDetails = Locked(false)

    var origins: Set<ProxyOrigin> {
        inspectionIdentities.withValue { configuredOrigins.union($0.keys) }
    }
    private let credential: [UInt8]?
    private let capturePreviews: Bool
    private let capturesPublicTraffic: Bool
    private let warpPort: UInt16
    private var historyLimit: Int { capturesPublicTraffic ? 1_000 : 200 }
    private let upstreamSlots = DispatchSemaphore(value: 8)
    private let replayHeaders: Set<String> = ["accept", "accept-language", "content-type", "content-encoding"]

    init(origins: Set<ProxyOrigin>, identities: [ProxyOrigin: TLSIdentity], password: String, capturePreviews: Bool,
         requiresPassword: Bool, capturesPublicTraffic: Bool, warpPort: UInt16) {
        self.configuredOrigins = origins
        self.capturesPublicTraffic = capturesPublicTraffic
        self.warpPort = warpPort
        self.identities = identities
        let credentials = Data("\(DevelopmentProxy.username):\(password)".utf8).base64EncodedString()
        credential = requiresPassword ? Array(credentials.utf8) : nil
        self.capturePreviews = capturePreviews
    }

    func canInspectHTTPS(_ origin: ProxyOrigin) -> Bool {
        origin.scheme == "https" && automaticDestination(to: origin) != nil && !origin.host.hasPrefix("[") && !configuredOrigins.contains(origin)
    }

    func enableHTTPSInspection(_ identities: [ProxyOrigin: ProxyTLSConfiguration]) throws {
        guard identities.allSatisfy({ canInspectHTTPS($0.key) && $0.value.upstreamCAFile == nil }) else {
            throw ProxyError.notAllowed
        }
        let imported = try identities.mapValues(TLSIdentity.init)
        try inspectionIdentities.withValue { current in
            guard Set(current.keys).union(imported.keys).count + configuredOrigins.count <= 32 else {
                throw ProxyError.tooLarge
            }
            current.merge(imported) { _, replacement in replacement }
        }
    }

    func disableHTTPSInspection(for origin: ProxyOrigin) {
        _ = inspectionIdentities.withValue { $0.removeValue(forKey: origin) }
    }

    func handle(socket: Int32, deadline: Int64) {
        var channel = ProxyChannel(socket: socket, deadline: deadline)
        defer { if let tls = channel.tls { proxy_tls_close(tls) } }
        var method = "GET"
        var dynamicInspectionOrigin: ProxyOrigin?
        do {
            let outer = try channel.readRequest { request in
                guard authorized(request.values("proxy-authorization").first) else {
                    throw ProxyError.authenticationRequired
                }
                if request.method != "CONNECT" {
                    let origin = try request.request(tunnel: nil).validated().origin
                    guard origin.scheme == "http", origins.contains(origin) || automaticDestination(to: origin) != nil else {
                        throw ProxyError.notAllowed
                    }
                }
            }
            let request: ProxyRequest
            if outer.method == "CONNECT" {
                let origin = try ProxyOrigin("https://" + outer.target)
                let host = try ProxyOrigin("https://" + outer.values("host")[0])
                guard outer.target.hasSuffix(":\(origin.port)"), host == origin else { throw ProxyError.notAllowed }
                let generatedIdentity = inspectionIdentities.withValue { $0[origin] }
                guard let identity = identities[origin] ?? generatedIdentity else {
                    guard let policy = automaticDestination(to: origin) else { throw ProxyError.notAllowed }
                    relayHTTPS(channel, origin: origin, policy: policy)
                    return
                }
                if generatedIdentity != nil { dynamicInspectionOrigin = origin }
                guard channel.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)),
                      let tls = proxy_tls_accept(socket, deadline, identity.reference) else { return }
                channel.tls = tls
                let inner = try channel.readRequest {
                    _ = try $0.request(tunnel: origin)
                }
                request = try inner.request(tunnel: origin)
            } else {
                request = try outer.request(tunnel: nil)
            }
            method = request.method
            let destination = try request.validated()
            if !configuredOrigins.contains(destination.origin), dynamicInspectionOrigin == nil {
                guard let policy = automaticDestination(to: destination.origin) else { throw ProxyError.notAllowed }
                recordAutomaticHTTP(request, origin: destination.origin, target: destination.target, policy: policy, channel: channel)
                return
            }
            let outgoing = try breakpoints.intercept(request, allowBodyEditing: capturesBodies(for: destination.origin)) { pausedTime in
                channel.extendDeadline(by: pausedTime)
            }
            let result = try process(outgoing, source: .client) { channel.extendDeadline(by: $0) }
            _ = channel.send(result.response.wire(method: method))
        } catch {
            let response: ProxyResponse
            switch error {
            case ProxyError.authenticationRequired:
                let status = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Network Lab\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = channel.send(Data(status.utf8))
                return
            case ProxyError.notAllowed: response = ProxyResponse(status: 403)
            case ProxyError.tooLarge: response = ProxyResponse(status: 413)
            case ProxyError.busy, ProxyError.breakpointCancelled: response = ProxyResponse(status: 503)
            case ProxyError.breakpointExpired: response = ProxyResponse(status: 504)
            default: response = ProxyResponse(status: 400)
            }
            _ = channel.send(response.wire(method: method))
        }
    }

    private func automaticDestination(to origin: ProxyOrigin) -> proxy_destination_policy? {
        guard capturesPublicTraffic else { return nil }
        switch SystemCaptureRoute.destination(for: origin.host) {
        case .local: return PROXY_DESTINATION_LOCAL
        case .publicWeb: return PROXY_DESTINATION_PUBLIC
        case nil: return nil
        }
    }

    private struct RelayContext {
        let engine: ProxyEngine
        let origin: ProxyOrigin

        var keepOpen: Bool {
            engine.state.withValue { $0.active } && engine.inspectionIdentities.withValue { $0[origin] == nil }
        }
    }

    private func relayHTTPS(_ channel: ProxyChannel, origin: ProxyOrigin, policy: proxy_destination_policy) {
        let startedAt = Date()
        let start = lab_now_ms()
        let generation = state.withValue { $0.generation }
        let row = automaticExchange(method: "CONNECT", origin: origin, target: "", status: 0,
                                    startedAt: startedAt, elapsed: 0)
        appendAutomaticExchange(row, generation: generation)
        // Connect to the destination's TCP socket. TLS stays entirely between the browser and the server.
        let tunnel = proxy_tunnel_open("http://" + origin.authority, policy, warpPort)
        let status = tunnel == nil ? 502 : 200
        let established = tunnel.map { _ in channel.send(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) } ?? false
        if tunnel == nil { _ = channel.send(ProxyResponse(status: status).wire(method: "CONNECT")) }
        var result = automaticExchange(method: "CONNECT", origin: origin, target: "", status: established ? 200 : 502,
                                       startedAt: startedAt, elapsed: lab_now_ms() - start)
        result.id = row.id
        appendAutomaticExchange(result, generation: generation)
        if let tunnel {
            defer { proxy_tunnel_close(tunnel) }
            if established {
                var context = RelayContext(engine: self, origin: origin)
                withUnsafeMutablePointer(to: &context) { pointer in
                    proxy_tunnel_relay(tunnel, channel.socket, { raw in
                        guard let raw else { return 0 }
                        return raw.assumingMemoryBound(to: RelayContext.self).pointee.keepOpen ? 1 : 0
                    }, pointer)
                }
            }
        }
    }

    private func recordAutomaticHTTP(_ request: ProxyRequest, origin: ProxyOrigin, target: String,
                                     policy: proxy_destination_policy, channel: ProxyChannel) {
        let startedAt = Date()
        let start = lab_now_ms()
        let generation = state.withValue { $0.generation }
        let row = automaticExchange(method: request.method, origin: origin, target: target, status: 0,
                                    startedAt: startedAt, elapsed: 0, requestBytes: request.body.count)
        appendAutomaticExchange(row, generation: generation)
        let result = ProxyUpstream.streamHTTP(request, origin: origin, target: target, policy: policy, warpPort: warpPort) { data in
            var channel = channel
            channel.deadline = lab_now_ms() + 2_000
            return self.state.withValue { $0.active } && channel.send(data)
        }
        var completed = automaticExchange(method: request.method, origin: origin, target: target, status: result.status,
                                          startedAt: startedAt, elapsed: lab_now_ms() - start,
                                          requestBytes: request.body.count, responseBytes: result.bytes)
        completed.id = row.id
        appendAutomaticExchange(completed, generation: generation)
    }

    private func automaticExchange(method: String, origin: ProxyOrigin, target: String, status: Int,
                                   startedAt: Date, elapsed: Int64, requestBytes: Int = 0,
                                   responseBytes: Int = 0) -> ProxyExchange {
        ProxyExchange(source: .client, method: method, origin: origin, path: ProxyRule.path(of: target),
                      hasQuery: target.contains("?"), status: status, startedAt: startedAt, elapsedMilliseconds: elapsed,
                      requestBytes: requestBytes, responseBytes: responseBytes, mocked: false, requestHeaderNames: [],
                      responseHeaderNames: [], requestPreview: nil, responsePreview: nil,
                      responseBeforeRulesPreview: nil, draft: nil)
    }

    private func appendAutomaticExchange(_ exchange: ProxyExchange, generation: UInt64) {
        state.withValue {
            if let index = $0.exchanges.firstIndex(where: { $0.id == exchange.id }) {
                // A row that was visible before pausing may finish updating. Clear removes the row and its generation.
                $0.exchanges[index] = exchange
            } else if exchange.isPending && $0.active && $0.recording && $0.generation == generation {
                if $0.exchanges.count == historyLimit { $0.exchanges.removeFirst() }
                $0.exchanges.append(exchange)
            }
        }
    }

    private func authorized(_ value: String?) -> Bool {
        guard let credential else { return true }
        guard let value else { return false }
        let pieces = value.split(separator: " ", maxSplits: 1)
        guard pieces.count == 2, pieces[0].lowercased() == "basic" else { return false }
        let candidate = Array(pieces[1].utf8)
        guard candidate.count == credential.count else { return false }
        return zip(candidate, credential).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func capturesBodies(for origin: ProxyOrigin) -> Bool {
        capturePreviews || (inspectionDetails.withValue { $0 } && inspectionIdentities.withValue { $0[origin] != nil })
    }

    func process(_ request: ProxyRequest, source: ProxyExchange.Source,
                 extendDeadline: (Int64) -> Void = { _ in }) throws -> (exchange: ProxyExchange?, response: ProxyResponse) {
        let start = lab_now_ms()
        let startedAt = Date()
        let validated = try request.validated()
        guard origins.contains(validated.origin) else { throw ProxyError.notAllowed }
        guard upstreamSlots.wait(timeout: .now()) == .success else { throw ProxyError.busy }
        defer { upstreamSlots.signal() }
        let path = ProxyRule.path(of: validated.target)
        let recordsPublicDetails = !configuredOrigins.contains(validated.origin) && inspectionDetails.withValue { $0 }
        let capturePreviews = self.capturePreviews || recordsPublicDetails
        let (plan, generation, scenarioID, connectivity, profile, index) = try state.withValue { state in
            guard state.active else { throw ProxyError.busy }
            let configuration = state.scenarioConfiguration
            let matchesScenario = source == .client && (configuration?.origin ?? validated.origin) == validated.origin
            let applied = matchesScenario ? configuration : nil
            if applied != nil { state.scenarioConfiguration?.index += 1 }
            let rules = (applied?.rules ?? []) + state.rules
            let plan = ProxyPlan(matching: rules, origin: validated.origin, path: path, request: request)
            return (plan, state.generation, matchesScenario ? state.scenario?.id : nil,
                    state.connectivity, applied?.profile, (applied?.index ?? 0) + 1)
        }
        var outgoing = request
        outgoing.headers = ProxyHTTP.stripHopHeaders(outgoing.headers)
        let offline = profile?.blocksRequest(index) ?? (connectivity == .offline)
        let mock = offline ? nil : try plan.prepare(&outgoing)
        var response: ProxyResponse
        var responseBeforeRules: Data?
        if offline {
            response = ProxyResponse(status: 503)
        } else {
            do {
                if let mock { response = mock }
                else {
                    let destination = try outgoing.validated()
                    guard origins.contains(destination.origin) else { throw ProxyError.notAllowed }
                    if recordsPublicDetails { outgoing.headers.removeAll { $0.name == "accept-encoding" } }
                    let automatic = automaticDestination(to: destination.origin)
                    response = try ProxyUpstream.forward(outgoing, origin: destination.origin, target: destination.target,
                        certificateAuthority: identities[destination.origin]?.upstreamCAFile,
                        publicOnly: automatic == PROXY_DESTINATION_PUBLIC &&
                            (warpPort != 0 || !configuredOrigins.contains(destination.origin)),
                        localOnly: automatic == PROXY_DESTINATION_LOCAL && !configuredOrigins.contains(destination.origin),
                        warpPort: warpPort)
                }
                let originalBody: Data? = capturePreviews ? response.body : nil
                try plan.apply(to: &response, method: request.method)
                if let originalBody, originalBody != response.body {
                    responseBeforeRules = originalBody
                }
            } catch {
                response = ProxyResponse(status: 502)
            }
        }
        if !ProxyPlan.responseAllowsBody(status: response.status, method: request.method) {
            response.body = Data()
        }
        let simulatedDelay = profile?.delayMilliseconds(index: index, responseBytes: response.body.count)
            ?? (connectivity == .delayed ? 500 : 0)
        let delay = response.delayMilliseconds + simulatedDelay
        if delay > 0 {
            Thread.sleep(forTimeInterval: Double(delay) / 1_000)
        }
        if source == .client, !offline, !plan.blocksRequest {
            response = try responseBreakpoints.intercept(response, origin: validated.origin, path: path,
                method: request.method, capturePreviews: capturePreviews, extendDeadline: extendDeadline)
        }
        let exchange = state.withValue { state -> ProxyExchange? in
            let shouldRecord = state.active && state.recording && state.generation == generation
            let shouldRecordScenario = shouldRecord && source == .client && scenarioID != nil && state.scenario?.id == scenarioID
            // Explicit replay still returns its response when recording is paused.
            guard shouldRecord || source == .replay else { return nil }
            var exchange = record(request, response: response, responseBeforeRules: responseBeforeRules,
                                  origin: validated.origin, path: path,
                                  hasQuery: validated.target.contains("?"), mocked: mock != nil,
                                  startedAt: startedAt, start: start, source: source, capturePreviews: capturePreviews)
            if recordsPublicDetails {
                exchange.inspectedTarget = validated.target
                exchange.inspectedRequestHeaders = inspectionHeaders(request.headers)
                exchange.inspectedResponseHeaders = inspectionHeaders(response.headers)
            }
            if shouldRecord {
                if state.exchanges.count == historyLimit { state.exchanges.removeFirst() }
                state.exchanges.append(exchange)
            }
            if shouldRecordScenario { state.scenario?.record(exchange) }
            return exchange
        }
        return (exchange, response)
    }

    private func record(_ request: ProxyRequest, response: ProxyResponse, responseBeforeRules: Data?,
                        origin: ProxyOrigin,
                        path: String, hasQuery: Bool, mocked: Bool, startedAt: Date, start: Int64,
                        source: ProxyExchange.Source, capturePreviews: Bool) -> ProxyExchange {
        let requestPreview = capturePreviews ? preview(request.body) : nil
        let responsePreview = capturePreviews ? preview(response.body) : nil
        let replayable = !hasQuery && (request.body.isEmpty || (request.body.count <= ProxyHTTP.previewLimit && requestPreview != nil))
        let draft = replayable ? ProxyRequest(method: request.method, url: origin.description + path,
            headers: capturePreviews ? request.headers.filter { replayHeaders.contains($0.name) } : [],
            body: request.body) : nil
        return ProxyExchange(source: source, method: request.method, origin: origin, path: path, hasQuery: hasQuery,
            status: response.status, startedAt: startedAt, elapsedMilliseconds: lab_now_ms() - start,
            requestBytes: request.body.count, responseBytes: response.body.count,
            mocked: mocked, requestHeaderNames: Array(Set(ProxyHTTP.stripHopHeaders(request.headers).map(\.name))).sorted(),
            responseHeaderNames: Array(Set(ProxyHTTP.stripHopHeaders(response.headers).map(\.name))).sorted(),
            requestPreview: requestPreview, responsePreview: responsePreview,
            responseBeforeRulesPreview: responseBeforeRules.flatMap { $0.isEmpty ? "" : preview($0) },
            draft: draft)
    }

    private func inspectionHeaders(_ headers: [ProxyHeader]) -> [ProxyHeader] {
        let secrets: Set<String> = ["authorization", "cookie", "set-cookie", "x-api-key", "api-key",
                                    "x-auth-token", "x-access-token", "x-csrf-token"]
        return ProxyHTTP.stripHopHeaders(headers).map { header in
            secrets.contains(header.name) ? ProxyHeader(name: header.name, value: "[redacted]") : header
        }
    }

    private func preview(_ value: Data) -> String? {
        guard !value.isEmpty else { return nil }
        let prefix = value.prefix(ProxyHTTP.previewLimit)
        guard let text = String(data: prefix, encoding: .utf8), !text.utf8.contains(0) else { return nil }
        return value.count > prefix.count ? text + "\n[preview truncated]" : text
    }
}

public final class ProxyDemo: Sendable {
    public let proxy: DevelopmentProxy
    public let origin: ProxyOrigin
    private let fixture: LocalListener

    public init() throws {
        fixture = try LocalListener(concurrency: 4, timeout: 2_000) { socket, deadline in
            let channel = ProxyChannel(socket: socket, deadline: deadline)
            guard let request = try? channel.readRequest() else { return }
            let label = request.values("x-demo").first ?? "(unset)"
            let body = "\(request.method) \(ProxyRule.path(of: request.target))\nx-demo: \(label)\n\(String(decoding: request.body, as: UTF8.self))"
            let bytes = Data(body.utf8)
            let response = ProxyResponse(status: 200, headers: [
                ProxyHeader(name: "content-type", value: "text/plain; charset=utf-8"),
                ProxyHeader(name: "content-length", value: String(bytes.count))
            ], body: bytes)
            _ = channel.send(response.wire(method: request.method))
        }
        origin = try ProxyOrigin("http://127.0.0.1:\(fixture.port)")
        proxy = try DevelopmentProxy(origins: [origin], capturePreviews: true)
    }
}
#endif
