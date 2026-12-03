import SwiftUI

@main
struct TrafficPlaygroundApp: App {
    var body: some Scene {
        WindowGroup { TrafficPlaygroundView() }
    }
}

private struct TrafficPlaygroundView: View {
    private struct CaseResult: Sendable {
        let id: String
        let status: Int?
        let elapsed: Int?
        let details: String
    }

    private let configuredProxy = ProxySession.fromLaunchEnvironment(ProcessInfo.processInfo.environment)
    @State private var testOrigin = ProcessInfo.processInfo.environment["PLAYGROUND_ORIGIN"] ?? TrafficCase.demoOrigin
    @State private var useProxy = ProxySession.fromLaunchEnvironment(ProcessInfo.processInfo.environment) != nil
    @State private var results: [String: CaseResult] = [:]
    @State private var running = false
    @State private var selected: TrafficCase?

    var body: some View {
        NavigationStack {
            List {
                Section("Connection") {
                    TextField("Test origin", text: $testOrigin)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(running)
                    if configuredProxy != nil {
                        Toggle("Send local tests through Network Lab", isOn: $useProxy).disabled(running)
                    } else {
                        Label("Direct connection", systemImage: "network")
                        Text("Launch from Network Lab to capture the local tests.")
                            .foregroundStyle(.secondary).font(.footnote)
                    }
                }
                Section("Run tests") {
                    Button { run(TrafficCase.all.filter { $0.group != .publicAPI }) } label: {
                        Label("Run local suite", systemImage: "play.fill")
                    }.disabled(running)
                    Button { run(Array(TrafficCase.all.filter { $0.group == .reads }.prefix(4)), parallel: true) } label: {
                        Label("Send four requests in parallel", systemImage: "bolt")
                    }.disabled(running)
                    if running { ProgressView("Sending requests…") }
                }
                ForEach(TrafficCase.Group.allCases, id: \.self) { group in
                    Section(group.rawValue) {
                        ForEach(TrafficCase.all.filter { $0.group == group }) { test in
                            Button { selected = test } label: { testRow(test) }
                                .buttonStyle(.plain)
                        }
                        if group == .publicAPI {
                            Text("Read-only public examples use a direct connection.")
                                .foregroundStyle(.secondary).font(.footnote)
                        }
                    }
                }
            }
            .navigationTitle("Traffic Playground")
            .sheet(item: $selected) { test in
                NavigationStack {
                    List {
                        Section("Request") {
                            Text(test.method + " " + test.path).font(.system(.body, design: .monospaced))
                            Button("Send request") { run([test]) }.disabled(running)
                            if running { ProgressView() }
                        }
                        if let result = results[test.id] {
                            Section("Result") {
                                if let status = result.status { Label("HTTP \(status)", systemImage: status == test.expected ? "checkmark.circle" : "exclamationmark.triangle") }
                                Text(verbatim: result.details).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                    .navigationTitle(test.name)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { selected = nil } } }
                }
            }
        }
    }

    private func testRow(_ test: TrafficCase) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(test.name).font(.body.weight(.medium))
                Text(test.method + " " + test.path)
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let result = results[test.id] {
                if let status = result.status, let elapsed = result.elapsed {
                    Label("\(status)", systemImage: status == test.expected ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(status == test.expected ? Color.green : Color.orange)
                        .accessibilityLabel("HTTP \(status) in \(elapsed) milliseconds")
                } else {
                    Label("Failed", systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func run(_ tests: [TrafficCase], parallel: Bool = false) {
        guard !running else { return }
        let origin = testOrigin
        let client = TrafficClient(proxy: useProxy ? configuredProxy : nil)
        running = true
        for test in tests { results[test.id] = nil }
        Task {
            defer { running = false }
            if parallel {
                await withTaskGroup(of: CaseResult.self) { group in
                    for test in tests { group.addTask { await Self.execute(client, test, origin: origin) } }
                    for await result in group { results[result.id] = result }
                }
            } else {
                for test in tests {
                    let result = await Self.execute(client, test, origin: origin)
                    results[result.id] = result
                }
            }
        }
    }

    nonisolated private static func execute(_ client: TrafficClient, _ test: TrafficCase, origin: String) async -> CaseResult {
        do {
            let response = try await client.run(test, origin: origin)
            let contentType = response.headers["content-type"] ?? "Unspecified content type"
            let info = "\(response.elapsed) ms · \(response.body.count) bytes\n\(contentType)\n\n\(response.preview)"
            return CaseResult(id: test.id, status: response.status, elapsed: response.elapsed, details: info)
        } catch {
            return CaseResult(id: test.id, status: nil, elapsed: nil, details: error.localizedDescription)
        }
    }
}
