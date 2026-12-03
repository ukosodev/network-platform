import AppKit
import NetworkCore
import SwiftUI
import UniformTypeIdentifiers

enum CaptureMockDestination {
    case rule, script
}

struct CaptureMockSetup: Identifiable {
    let id = UUID()
    let exchange: ProxyExchange
    let destination: CaptureMockDestination
}

struct CaptureMockView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CaptureMockDraft
    @State private var verified: Preview?
    @State private var error: String?

    private struct Preview {
        let rule: ProxyRule
        let script: String?
        let result: ScriptDryRun.Result
    }

    private let destination: CaptureMockDestination
    private let allowedOrigins: Set<ProxyOrigin>
    private let rules: [ProxyRule]
    private let scriptRules: [ProxyRule]
    private let source: String
    private let activate: (ProxyRule) throws -> Void
    private let editScript: (String) -> Void

    init(setup: CaptureMockSetup, allowedOrigins: Set<ProxyOrigin>, rules: [ProxyRule], scriptRules: [ProxyRule],
         source: String, activate: @escaping (ProxyRule) throws -> Void, editScript: @escaping (String) -> Void) {
        _draft = State(initialValue: CaptureMockDraft(exchange: setup.exchange))
        destination = setup.destination
        self.allowedOrigins = allowedOrigins
        self.rules = rules
        self.scriptRules = scriptRules
        self.source = source
        self.activate = activate
        self.editScript = editScript
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabPageTitle(destination == .rule ? "Create mock" : "Create script from capture")
            Text(verbatim: "\(draft.request.method) \(draft.request.url)")
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            if draft.hasQuery {
                Text("This rule matches every query string for the same method and path.")
                    .foregroundStyle(.secondary)
            }
            if draft.originalText == nil {
                Text("The complete captured body is unavailable. Enter a response body or use a preset.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField("Status", value: $draft.status, format: .number.grouping(.never)).frame(width: 105)
                Picker("Body format", selection: $draft.contentType) {
                    Text("Text").tag(MockContentType.text)
                    Text("JSON").tag(MockContentType.json)
                }
                .fixedSize()
                Spacer()
                Menu("Presets") {
                    Button("500 Internal Server Error") {
                        preset(500, #"{"error":"Internal Server Error"}"#, .json)
                    }
                    Button("429 Too Many Requests") {
                        preset(429, #"{"error":"Too Many Requests"}"#, .json)
                    }
                    Button("204 No Content") { preset(204, "", .text) }
                    Divider()
                    Button("Feature flag enabled") { preset(200, #"{"flags":{"example_feature":true}}"#, .json) }
                    Button("Feature flag disabled") { preset(200, #"{"flags":{"example_feature":false}}"#, .json) }
                    Button("Country response") {
                        preset(200, #"{"country":"ES","currency":"EUR"}"#, .json)
                        draft.country = "ES"
                    }
                }
            }
            HStack {
                Text("Delay (ms)")
                TextField("Delay in milliseconds", value: $draft.delayMilliseconds, format: .number.grouping(.never))
                    .labelsHidden()
                    .frame(width: 105)
                TextField("Test country (optional)", text: $draft.country).frame(width: 160)
                if !draft.country.isEmpty {
                    Text("Matches X-Test-Country").foregroundStyle(.secondary)
                }
            }
            editor(text: $draft.body).frame(height: 115)
            if let error { Text(error).foregroundStyle(.red) }
            if let verified {
                if verified.result.delayMilliseconds > 0 {
                    Text("Live mock delay: \(verified.result.delayMilliseconds) ms").foregroundStyle(.secondary)
                }
                HStack(alignment: .top, spacing: 12) {
                    preview("Captured HTTP \(draft.originalStatus)", draft.originalText ?? "Body unavailable")
                    preview("Test result · HTTP \(verified.result.status)", verified.result.responseText)
                }
                .frame(height: 160)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Test mock", action: test)
                Button("Export mobile fixture…", action: exportFixture).disabled(verified == nil)
                Button(destination == .rule ? "Activate mock" : "Open in editor", action: confirm)
                    .buttonStyle(.borderedProminent)
                    .disabled(verified == nil)
            }
        }
        .padding(22)
        .frame(width: 685)
        .onChange(of: draft.status) { verified = nil }
        .onChange(of: draft.body) { verified = nil }
        .onChange(of: draft.contentType) { verified = nil }
        .onChange(of: draft.delayMilliseconds) { verified = nil }
        .onChange(of: draft.country) { verified = nil }
    }

    private func preview(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            ScrollView {
                Text(verbatim: text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func preset(_ status: Int, _ body: String, _ type: MockContentType) {
        draft.status = status
        draft.body = body
        draft.contentType = type
        draft.country = ""
    }

    private func test() {
        do {
            let rule = try draft.makeRule()
            let script = destination == .script ? try draft.appending(to: source) : nil
            let candidateRules = destination == .rule ? [rule] + rules : rules
            let candidateScriptRules = try script.map(ProxyScript.compile) ?? scriptRules
            var sample = draft.request
            if !draft.country.isEmpty {
                sample.headers.append(ProxyHeader(name: ProxyRule.testCountryHeader, value: draft.country))
            }
            let result = try ScriptDryRun.evaluate(request: sample, upstreamStatus: draft.originalStatus,
                upstreamText: draft.originalText ?? "", allowedOrigins: allowedOrigins,
                rules: candidateRules, scriptRules: candidateScriptRules)
            verified = Preview(rule: rule, script: script, result: result)
            error = nil
        } catch {
            verified = nil
            self.error = error.localizedDescription
        }
    }

    private func confirm() {
        guard let verified else { return }
        do {
            if let script = verified.script {
                editScript(script)
            } else {
                try activate(verified.rule)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func exportFixture() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "network-fixture.json"
        panel.message = "The fixture includes the mock body. Review it before adding it to a test target."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try draft.mobileFixture().write(to: url, options: .atomic)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
