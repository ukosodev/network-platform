#if os(macOS)
import Dispatch
import Foundation
import LoopbackSockets

public struct PausedResponse: Identifiable, Sendable {
    public let id: UUID
    public let scope: RequestBreakpoint
    public let status: Int
    public let body: String?
    public let expiresAt: Date
}

public enum ResponseBreakpointDecision: Sendable {
    case forward(status: Int, body: String?)
    case cancel
}

final class ResponseBreakpoints: Sendable {
    private struct Hold: Sendable {
        let view: PausedResponse
        let original: ProxyResponse
        let deadline: DispatchTime
        let signal = DispatchSemaphore(value: 0)
        let result = Locked<Result<ProxyResponse, ProxyError>?>(nil)

        func finish(_ decision: Result<ProxyResponse, ProxyError>) {
            result.withValue { $0 = decision }
            signal.signal()
        }
    }

    private struct State: Sendable {
        var scope: RequestBreakpoint?
        var holds: [UUID: Hold] = [:]
        var closed = false

        mutating func cancelHolds() {
            for hold in holds.values { hold.finish(.failure(.breakpointCancelled)) }
            holds.removeAll()
        }
    }

    private let state = Locked(State())
    private let timeout = 20_000

    var scope: RequestBreakpoint? { state.withValue { $0.scope } }
    var pending: [PausedResponse] {
        state.withValue { $0.holds.values.map(\.view).sorted { $0.expiresAt < $1.expiresAt } }
    }

    func arm(_ scope: RequestBreakpoint?) throws {
        try state.withValue {
            guard !$0.closed else { throw ProxyError.busy }
            guard $0.scope != scope else { return }
            $0.cancelHolds()
            $0.scope = scope
        }
    }

    func stop() {
        state.withValue {
            $0.closed = true
            $0.scope = nil
            $0.cancelHolds()
        }
    }

    func intercept(_ response: ProxyResponse, origin: ProxyOrigin, path: String, method: String,
                   capturePreviews: Bool, extendDeadline: (Int64) -> Void) throws -> ProxyResponse {
        let started = lab_now_ms()
        let hold: Hold? = try state.withValue {
            guard !$0.closed else { throw ProxyError.busy }
            guard let scope = $0.scope, scope.origin == origin, scope.path == path, scope.method == method else { return nil }
            guard $0.holds.count < 2 else { throw ProxyError.busy }
            let editable = capturePreviews && ProxyPlan.responseAllowsBody(status: response.status, method: method)
                && response.status != 206 && response.body.count <= ProxyHTTP.previewLimit && !response.body.contains(0)
                && response.headers.filter { $0.name == "content-encoding" }.allSatisfy { $0.value.lowercased() == "identity" }
            let view = PausedResponse(id: UUID(), scope: scope, status: response.status,
                body: editable ? String(data: response.body, encoding: .utf8) : nil,
                expiresAt: Date().addingTimeInterval(Double(timeout) / 1_000))
            let hold = Hold(view: view, original: response, deadline: .now() + .milliseconds(timeout))
            $0.holds[view.id] = hold
            return hold
        }
        guard let hold else { return response }
        defer { extendDeadline(min(Int64(timeout), lab_now_ms() - started)) }

        if hold.signal.wait(timeout: hold.deadline) == .timedOut {
            state.withValue { $0.holds.removeValue(forKey: hold.view.id)?.finish(.failure(.breakpointExpired)) }
        }
        return try (hold.result.withValue { $0 } ?? .failure(.breakpointExpired)).get()
    }

    func resolve(_ id: UUID, decision: ResponseBreakpointDecision) throws {
        try state.withValue {
            guard let hold = $0.holds[id] else { throw ProxyError.breakpointUnavailable }
            guard DispatchTime.now() < hold.deadline else {
                $0.holds.removeValue(forKey: id)?.finish(.failure(.breakpointExpired))
                throw ProxyError.breakpointUnavailable
            }
            let outcome: Result<ProxyResponse, ProxyError>
            switch decision {
            case .cancel:
                outcome = .failure(.breakpointCancelled)
            case .forward(let status, let body):
                let method = hold.view.scope.method
                var response = hold.original
                if status != response.status {
                    let rule = try ProxyRule(origin: hold.view.scope.origin, path: hold.view.scope.path, action: .responseStatus(status))
                    try ProxyPlan(rules: [rule]).apply(to: &response, method: method)
                }
                if let body, body != hold.view.body {
                    guard hold.view.body != nil, ProxyPlan.responseAllowsBody(status: status, method: method),
                          body.utf8.count <= ProxyHTTP.previewLimit, !body.utf8.contains(0) else { throw ProxyError.invalidRequest }
                    response.body = Data(body.utf8)
                    let invalidated: Set<String> = ["accept-ranges", "content-length", "content-digest", "content-md5",
                                                    "digest", "repr-digest", "etag", "last-modified", "content-range"]
                    response.headers.removeAll { invalidated.contains($0.name) }
                }
                outcome = .success(response)
            }
            $0.holds.removeValue(forKey: id)
            hold.finish(outcome)
        }
    }
}
#endif
