import NetworkCore
import SwiftUI

struct ResponseBreakpointView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var status: Int
    @State private var bodyText: String
    @State private var error: String?
    let response: PausedResponse
    let resolve: (ResponseBreakpointDecision) throws -> Void

    init(response: PausedResponse, resolve: @escaping (ResponseBreakpointDecision) throws -> Void) {
        self.response = response
        self.resolve = resolve
        _status = State(initialValue: response.status)
        _bodyText = State(initialValue: response.body ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabPageTitle("Paused response")
            Text(verbatim: "\(response.scope.method) \(response.scope.origin)\(response.scope.path)")
                .font(.system(.callout, design: .monospaced))
            TextField("HTTP status", value: $status, format: .number.grouping(.never)).frame(width: 140)
            if response.body != nil, ![204, 205, 304].contains(status) {
                Text("Response body").font(.headline)
                editor(text: $bodyText).frame(height: 130)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Cancel response", role: .destructive) { finish(.cancel) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Forward response") {
                    let replacement = response.body != nil && ![204, 205, 304].contains(status) ? bodyText : nil
                    finish(.forward(status: status, body: replacement))
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }

    private func finish(_ decision: ResponseBreakpointDecision) {
        do {
            try resolve(decision)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct BreakpointRequestView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var path: String
    @State private var bodyText: String
    @State private var error: String?
    private let paused: PausedRequest
    private let resolve: (BreakpointDecision) throws -> Void

    init(paused: PausedRequest, resolve: @escaping (BreakpointDecision) throws -> Void) {
        self.paused = paused
        self.resolve = resolve
        _path = State(initialValue: paused.breakpoint.path)
        _bodyText = State(initialValue: paused.body ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("Paused request")
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int(ceil(paused.expiresAt.timeIntervalSince(context.date))))
                    Text(seconds > 0 ? "\(seconds)s left" : "Expired").foregroundStyle(.secondary)
                }
            }
            Text(verbatim: "\(paused.breakpoint.method) \(paused.breakpoint.origin)")
                .font(.system(.callout, design: .monospaced))
            TextField("Path", text: $path)
            if paused.hasQuery {
                Text("The original query string stays with the request.").foregroundStyle(.secondary)
            }
            if paused.body != nil {
                Text("Request body").font(.headline)
                editor(text: $bodyText).frame(height: 130)
            }
            if let error { Text(error).foregroundStyle(.red) }

            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Cancel request") { finish(.cancel) }
                Button("Forward request") {
                    finish(.forward(path: path, body: paused.body == nil ? nil : bodyText))
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 580)
    }

    private func finish(_ decision: BreakpointDecision) {
        do {
            try resolve(decision)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
