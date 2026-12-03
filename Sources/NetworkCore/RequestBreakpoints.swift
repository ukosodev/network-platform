#if os(macOS)
import Dispatch
import Foundation
import LoopbackSockets

public struct RequestBreakpoint: Equatable, Sendable {
    public let origin: ProxyOrigin
    public let method: String
    public let path: String

    public init(origin: ProxyOrigin, method: String, path: String) throws {
        guard ProxyHTTP.methods.contains(method), ProxyHTTP.validTarget(path), !path.contains("?") else {
            throw ProxyError.invalidRequest
        }
        self.origin = origin
        self.method = method
        self.path = path
    }
}

public struct PausedRequest: Identifiable, Sendable {
    public let id: UUID
    public let breakpoint: RequestBreakpoint
    public let expiresAt: Date
    public let hasQuery: Bool
    public let body: String?
}

public enum BreakpointDecision: Sendable {
    case forward(path: String, body: String?)
    case cancel
}

final class RequestBreakpoints: Sendable {
    private enum Outcome: Sendable {
        case forward(ProxyRequest)
        case cancelled
        case expired
    }

    private struct Hold: Sendable {
        let view: PausedRequest
        let request: ProxyRequest
        let target: String
        let deadline: DispatchTime
        let ready = DispatchSemaphore(value: 0)
        let outcome = Locked<Outcome?>(nil)

        func finish(_ decision: Outcome) {
            outcome.withValue { $0 = decision }
            ready.signal()
        }
    }

    private struct State: Sendable {
        var rule: RequestBreakpoint?
        var holds: [UUID: Hold] = [:]
        var closed = false
    }

    private let state = Locked(State())
    private let timeoutMilliseconds: Int

    init(timeoutMilliseconds: Int = 20_000) {
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    var rule: RequestBreakpoint? { state.withValue { $0.rule } }

    var pending: [PausedRequest] {
        state.withValue { $0.holds.values.map(\.view).sorted { $0.expiresAt < $1.expiresAt } }
    }

    func arm(_ rule: RequestBreakpoint?) throws {
        try state.withValue {
            guard !$0.closed else { throw ProxyError.busy }
            guard $0.rule != rule else { return }
            $0.rule = rule
            Self.cancelHolds(&$0)
        }
    }

    func stop() {
        state.withValue {
            $0.closed = true
            $0.rule = nil
            Self.cancelHolds(&$0)
        }
    }

    private static func cancelHolds(_ state: inout State) {
        for hold in state.holds.values { hold.finish(.cancelled) }
        state.holds.removeAll()
    }

    func intercept(_ request: ProxyRequest, allowBodyEditing: Bool, extendDeadline: (Int64) -> Void) throws -> ProxyRequest {
        let destination = try request.validated()
        let started = lab_now_ms()
        let path = ProxyRule.path(of: destination.target)
        let hold: Hold? = try state.withValue {
            guard !$0.closed else { throw ProxyError.busy }
            guard let rule = $0.rule, rule.origin == destination.origin, rule.path == path,
                  rule.method == request.method else { return nil }
            guard $0.holds.count < 2 else { throw ProxyError.busy }

            let id = UUID()
            let body = allowBodyEditing ? Self.editableBody(request) : nil
            let view = PausedRequest(id: id, breakpoint: rule,
                expiresAt: Date().addingTimeInterval(Double(timeoutMilliseconds) / 1_000),
                hasQuery: destination.target.contains("?"), body: body)
            let hold = Hold(view: view, request: request, target: destination.target,
                            deadline: .now() + .milliseconds(timeoutMilliseconds))
            $0.holds[id] = hold
            return hold
        }
        guard let hold else { return request }
        defer { extendDeadline(min(Int64(timeoutMilliseconds), lab_now_ms() - started)) }

        if hold.ready.wait(timeout: hold.deadline) == .timedOut {
            state.withValue {
                $0.holds.removeValue(forKey: hold.view.id)?.finish(.expired)
            }
        }
        switch hold.outcome.withValue({ $0 }) {
        case .forward(let edited): return edited
        case .cancelled: throw ProxyError.breakpointCancelled
        case .expired, nil: throw ProxyError.breakpointExpired
        }
    }

    func resolve(_ id: UUID, decision: BreakpointDecision) throws {
        try state.withValue {
            guard let hold = $0.holds[id] else { throw ProxyError.breakpointUnavailable }
            guard DispatchTime.now() < hold.deadline else {
                $0.holds.removeValue(forKey: id)?.finish(.expired)
                throw ProxyError.breakpointUnavailable
            }
            let outcome: Outcome
            switch decision {
            case .cancel:
                outcome = .cancelled
            case .forward(let path, let replacement):
                guard ProxyHTTP.validTarget(path), !path.contains("?") else { throw ProxyError.invalidRequest }
                var request = hold.request
                let query = hold.target.dropFirst(hold.view.breakpoint.path.count)
                request.url = hold.view.breakpoint.origin.description + path + query
                if let replacement, replacement != hold.view.body {
                    guard hold.view.body != nil, replacement.utf8.count <= ProxyHTTP.previewLimit,
                          !replacement.utf8.contains(0) else { throw ProxyError.invalidRequest }
                    request.body = Data(replacement.utf8)
                    let invalidated = ["content-digest", "content-md5", "digest", "repr-digest"]
                    request.headers.removeAll { invalidated.contains($0.name) }
                }
                _ = try request.validated()
                outcome = .forward(request)
            }
            $0.holds.removeValue(forKey: id)
            hold.finish(outcome)
        }
    }

    private static func editableBody(_ request: ProxyRequest) -> String? {
        guard request.method != "HEAD", request.body.count <= ProxyHTTP.previewLimit,
              request.headers.filter({ $0.name == "content-encoding" }).allSatisfy({
                  $0.value.lowercased() == "identity"
              }),
              !request.body.contains(0) else { return nil }
        return String(data: request.body, encoding: .utf8)
    }
}
#endif
