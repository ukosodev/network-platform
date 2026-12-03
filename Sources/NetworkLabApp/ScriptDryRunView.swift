import NetworkCore
import SwiftUI

struct ScriptDryRunView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var method: String
    @State private var url: String
    @State private var country: String
    @State private var status = 200
    @State private var response = "Synthetic upstream response"
    @State private var result: ScriptDryRun.Result?
    @State private var error: String?

    private let source: String
    private let allowedOrigins: Set<ProxyOrigin>
    private let rules: [ProxyRule]

    init(source: String, allowedOrigins: Set<ProxyOrigin>, rules: [ProxyRule], sample: ProxyRule?) {
        self.source = source
        self.allowedOrigins = allowedOrigins
        self.rules = rules
        _url = State(initialValue: sample.map { $0.origin.description + $0.path }
            ?? allowedOrigins.min { $0.description < $1.description }.map { $0.description + "/" }
            ?? "")
        _method = State(initialValue: sample?.method ?? "GET")
        _country = State(initialValue: sample?.country ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("Test script")
                Spacer()
                Button("Done") { dismiss() }
            }
            Text("Evaluate the editor and visual rules using a synthetic response. No request is sent.")
                .foregroundStyle(.secondary)
            HStack {
                Picker("Method", selection: $method) {
                    ForEach(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"], id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .fixedSize()
                TextField("Request URL", text: $url)
                TextField("Test country (optional)", text: $country).frame(width: 160)
            }
            HStack {
                Text("Synthetic upstream response").font(.headline)
                Spacer()
                TextField("Status", value: $status, format: .number.grouping(.never)).frame(width: 105)
            }
            editor(text: $response).frame(height: 75)
            Button("Run test", action: run).buttonStyle(.borderedProminent)
                .disabled(url.isEmpty)
            if let error { Text(error).foregroundStyle(.red) }
            if let result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(result.mocked ? "Mock · HTTP \(result.status)" : "HTTP \(result.status)")
                            .font(.headline)
                        if result.delayMilliseconds > 0 {
                            Text("Live mock delay: \(result.delayMilliseconds) ms").foregroundStyle(.secondary)
                        }
                        if result.matchedRules.isEmpty {
                            Text("No rules matched.").foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(result.matchedRules.enumerated()), id: \.offset) { _, summary in
                                Text(verbatim: summary).foregroundStyle(.secondary)
                            }
                        }
                        Text(verbatim: "Request \(result.requestOrigin)\(result.requestPath) · \(result.requestBytes) body bytes")
                        if !result.requestHeaderNames.isEmpty {
                            Text("Request headers").font(.subheadline.bold())
                            Text(verbatim: result.requestHeaderNames.joined(separator: ", "))
                        }
                        if !result.responseHeaderNames.isEmpty {
                            Text("Response headers").font(.subheadline.bold())
                            Text(verbatim: result.responseHeaderNames.joined(separator: ", "))
                        }
                        let changed = Array(Set(result.changedRequestHeaderNames + result.changedResponseHeaderNames)).sorted()
                        if !changed.isEmpty {
                            Text("Changed header names").font(.subheadline.bold())
                            Text(verbatim: changed.joined(separator: ", "))
                        }
                        Text("Response body").font(.subheadline.bold())
                        Text(verbatim: result.responseText)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 230)
            }
        }
        .padding(22)
        .frame(width: 660)
    }

    private func run() {
        do {
            let headers = country.isEmpty ? [] : [ProxyHeader(name: ProxyRule.testCountryHeader, value: country)]
            result = try ScriptDryRun.run(script: source, request: ProxyRequest(method: method, url: url, headers: headers),
                upstreamStatus: status, upstreamText: response, allowedOrigins: allowedOrigins, rules: rules)
            error = nil
        } catch {
            result = nil
            self.error = error.localizedDescription
        }
    }
}
