import AppKit
import NetworkCore
import SwiftUI
import UniformTypeIdentifiers

struct MobileToolkitView: View {
    @Environment(\.dismiss) private var dismiss
    var proxy: DevelopmentProxy?
    var explicitProxy: Bool
    @Binding var scenarios: [MobileScenario]
    @Binding var activeName: String?
    @Binding var connectivity: MobileConnectivity
    @Binding var plan: MobileScenarioPlan?

    @State private var tab = Tab.scenarios
    @State private var name = ""
    @State private var version = ""
    @State private var platform = MobileScenario.Platform.iOS
    @State private var candidateID: UUID?
    @State private var baselineID: UUID?
    @State private var sortBy = Sort.slowest
    @State private var targets: [MobileTarget] = []
    @State private var discoveryMessages: [String] = []
    @State private var targetID: String?
    @State private var link = ""
    @State private var working = false
    @State private var confirmingInspectionCertificate = false
    @State private var message: String?
    @State private var error: String?

    private enum Tab: String, CaseIterable { case scenarios = "Scenarios", devices = "Devices" }
    private enum Sort: String, CaseIterable { case slowest = "Slowest", largest = "Largest", duplicates = "Repeated calls" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("Mobile Toolkit")
                Spacer()
                Button("Done") { dismiss() }
            }
            Picker("Workspace", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
            switch tab {
            case .scenarios: scenarioControls
            case .devices: deviceControls
            }
        }
        .padding(22)
        .frame(minWidth: 820, minHeight: 520)
        .onAppear {
            candidateID = scenarios.first?.id
            link = plan?.link ?? ""
        }
        .onChange(of: tab) { resetNotice() }
        .confirmationDialog("Trust the Network Lab certificate?", isPresented: $confirmingInspectionCertificate,
                            titleVisibility: .visible) {
            Button("Trust in Simulator", action: installInspectionCertificate)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Install the public Network Lab CA in \(target?.name ?? "the selected simulator")’s trust store.")
        }
    }

    private var scenarioControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Load scenario plan…", action: loadPlan).disabled(activeName != nil)
                if let plan {
                    Text(verbatim: "\(plan.name) · \(plan.origin) · \(plan.networkProfile.rawValue)")
                        .foregroundStyle(.secondary)
                    Button("Unload") {
                        self.plan = nil
                        link = ""
                    }.disabled(activeName != nil)
                }
                Spacer()
            }
            if let activeName {
                HStack {
                    Label("Recording \(activeName)", systemImage: "record.circle").foregroundStyle(.red)
                    Spacer()
                    Button("Finish recording", action: finish)
                }
                Text("Records completed requests from proxy clients while inspector recording is enabled.")
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    if plan == nil { TextField("Scenario name", text: $name) }
                    Picker("Platform", selection: $platform) {
                        ForEach(MobileScenario.Platform.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .fixedSize()
                    TextField("App version", text: $version).frame(width: 125)
                    Button("Record scenario", action: begin)
                        .buttonStyle(.borderedProminent)
                        .disabled(proxy == nil || (plan == nil && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                .textFieldStyle(.roundedBorder)
                if proxy == nil { Text("Start a proxy session to record traffic.").foregroundStyle(.secondary) }
            }
            Picker("Proxy connectivity", selection: $connectivity) {
                ForEach(MobileConnectivity.allCases) { Text($0.rawValue).tag($0) }
            }
            .fixedSize()
            .disabled(proxy == nil || plan != nil)
            .onChange(of: connectivity) { proxy?.setMobileConnectivity(connectivity) }
            Divider()
            HStack {
                Picker("Recording", selection: $candidateID) {
                    Text("Choose…").tag(nil as UUID?)
                    ForEach(scenarios) { Text(label(for: $0)).tag(Optional($0.id)) }
                }
                Picker("Baseline", selection: $baselineID) {
                    Text("None").tag(nil as UUID?)
                    ForEach(scenarios.filter { $0.id != candidateID }) { Text(label(for: $0)).tag(Optional($0.id)) }
                }
                Spacer()
                Button("Import…", action: importScenario)
                Button("Export for bug report…", action: exportScenario).disabled(candidate == nil)
            }
            .onChange(of: candidateID) { if candidateID == baselineID { baselineID = nil } }
            if let candidate {
                if let plan {
                    let failures = plan.violations(in: candidate)
                    Label(failures.isEmpty ? "Traffic budget passed" : failures.joined(separator: " "),
                          systemImage: failures.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(failures.isEmpty ? .green : .orange)
                }
                if candidate.truncated || baseline?.truncated == true {
                    Label("A recording reached its limit. Counts and comparisons cover the retained requests.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("\(candidate.exchanges.count) requests")
                    if let baseline { Text("Baseline \(baseline.exchanges.count)") }
                    Spacer()
                    Picker("Order by", selection: $sortBy) {
                        ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.fixedSize()
                }
                Table(comparison(for: candidate)) {
                    TableColumn("Endpoint") { row in
                        VStack(alignment: .leading) {
                            Text(verbatim: "\(row.endpoint.method) \(row.endpoint.path)")
                            if baseline != nil && row.isNewEndpoint { Text("New endpoint").font(.caption).foregroundStyle(.orange) }
                            Text(verbatim: row.endpoint.origin).font(.caption).foregroundStyle(.secondary)
                        }
                        .help(row.endpoint.origin + row.endpoint.path)
                    }.width(min: 170, ideal: 235)
                    TableColumn("Calls") { Text(metric($0) { $0.requests }) }.width(min: 55, ideal: 62)
                    TableColumn("Extra calls") { row in
                        Text(baseline == nil ? "—" : String(row.extraCalls))
                            .foregroundStyle(baseline != nil && row.extraCalls > 0 ? .orange : .secondary)
                    }.width(min: 65, ideal: 74)
                    TableColumn("Sent bytes") { Text(metric($0) { $0.requestBytes }) }.width(min: 76, ideal: 84)
                    TableColumn("Received bytes") { Text(metric($0) { $0.responseBytes }) }.width(min: 86, ideal: 100)
                    TableColumn("Max ms") { Text(metric($0) { $0.slowestMilliseconds }) }.width(min: 65, ideal: 74)
                    TableColumn("Repeat candidates") { Text(metric($0) { $0.possibleDuplicates }) }.width(min: 94, ideal: 110)
                    TableColumn("Within 1 sec") { Text(metric($0) { $0.rapidRepeats }) }.width(min: 73, ideal: 84)
                    TableColumn("Errors") { Text(metric($0) { $0.failures }) }.width(min: 55, ideal: 62)
                }
                .frame(minHeight: 200)
                Text("Repeat candidates are successful GET or HEAD requests with the same origin and path and no query. Extra calls exceed the baseline count. Timing includes active proxy delays.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No recording selected", systemImage: "waveform.path",
                    description: Text("Record a scenario or import a saved recording."))
            }
        }
    }

    private var deviceControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Target", selection: $targetID) {
                    Text("Choose…").tag(nil as String?)
                    ForEach(targets) { item in
                        Text("\(item.kind.rawValue) · \(item.name) · \(item.state)").tag(Optional(item.id))
                    }
                }
                Button("Detect devices", action: refreshTargets).disabled(working)
                if working { ProgressView().controlSize(.small) }
            }
            ForEach(discoveryMessages, id: \.self) { Text($0).foregroundStyle(.secondary) }
            if let target {
                if target.kind == .simulator || target.kind == .emulator {
                    GroupBox("Proxy setup") {
                        VStack(alignment: .leading, spacing: 7) {
                            let host = target.kind == .simulator ? "127.0.0.1" : "10.0.2.2"
                            if let proxy, explicitProxy {
                                Text(verbatim: "\(host):\(proxy.port)").textSelection(.enabled)
                                Text("Set this proxy in your debug HTTP client and use the session’s Basic proxy credential. Copy curl command in the main window shows the credential.")
                            } else if target.kind == .simulator {
                                if proxy != nil {
                                    Text("Mac capture is active. Run your app or Safari in the simulator. Requests that use the system proxy appear in Live Traffic.")
                                } else {
                                    Text("Start Mac capture in the main window, then run your app or Safari in the simulator.")
                                }
                            } else {
                                Text("Start an explicit proxy with Configure… in the main window, then route your debug HTTP client to \(host) and the displayed port.")
                            }
                            if target.kind == .simulator {
                                HStack {
                                    Button("Trust Network Lab Certificate…") { confirmingInspectionCertificate = true }
                                        .disabled(!target.ready || working)
                                    Button("Copy test CA setup command…", action: copyCertificateCommand)
                                        .disabled(!target.ready || working)
                                }
                                Text("HTTPS connections appear without a certificate. To inspect encrypted requests, enable HTTPS Inspection for the host and trust its test CA in this simulator.")
                            } else {
                                Text("For HTTPS, reference the public test CA in your debuggable app’s Network Security Configuration.")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    HStack {
                        TextField("Universal Link, App Link or custom scheme", text: $link)
                            .textFieldStyle(.roundedBorder)
                        Button("Open link", action: openLink)
                            .disabled(!target.canOpenLink || working || link.isEmpty)
                    }
                } else {
                    Text("Physical device detected. This proxy binds to the Mac’s loopback interface.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView("No device selected", systemImage: "iphone",
                    description: Text("Detect local simulators, emulators and connected devices."))
            }
            Spacer(minLength: 0)
        }
    }

    private var target: MobileTarget? { targets.first { $0.id == targetID } }
    private var candidate: MobileScenario? { scenarios.first { $0.id == candidateID } }
    private var baseline: MobileScenario? { scenarios.first { $0.id == baselineID } }

    private func comparison(for scenario: MobileScenario) -> [MobileScenario.Comparison] {
        MobileScenario.compare(baseline: baseline, candidate: scenario, plan: plan).sorted { lhs, rhs in
            let lhsValue = sortValue(lhs)
            let rhsValue = sortValue(rhs)
            return lhsValue == rhsValue ? lhs.endpoint < rhs.endpoint : lhsValue > rhsValue
        }
    }

    private func sortValue(_ row: MobileScenario.Comparison) -> Int64 {
        let metrics = row.candidate ?? row.baseline
        switch sortBy {
        case .slowest: return metrics?.slowestMilliseconds ?? 0
        case .largest: return Int64((metrics?.requestBytes ?? 0) + (metrics?.responseBytes ?? 0))
        case .duplicates: return Int64(metrics?.possibleDuplicates ?? 0)
        }
    }

    private func metric<T: BinaryInteger>(_ row: MobileScenario.Comparison, _ value: (MobileScenario.Metrics) -> T) -> String {
        let current = row.candidate.map { String(value($0)) } ?? "—"
        guard baseline != nil else { return current }
        let previous = row.baseline.map { String(value($0)) } ?? "—"
        return "\(previous) → \(current)"
    }

    private func label(for scenario: MobileScenario) -> String {
        let version = scenario.appVersion.isEmpty ? "" : " \(scenario.appVersion)"
        return "\(scenario.name) · \(scenario.platform.rawValue)\(version)"
    }

    private func begin() {
        guard let proxy else { return }
        resetNotice()
        do {
            if let plan { try proxy.beginMobileScenario(plan: plan, platform: platform, appVersion: version) }
            else { try proxy.beginMobileScenario(name: name, platform: platform, appVersion: version) }
            proxy.setRecording(true)
            activeName = (plan?.name ?? name).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { self.error = error.localizedDescription }
    }

    private func finish() {
        if let scenario = proxy?.finishMobileScenario() {
            store(scenario)
        }
        activeName = nil
    }

    private func store(_ scenario: MobileScenario) {
        scenarios.removeAll { $0.id == scenario.id }
        scenarios.insert(scenario, at: 0)
        if scenarios.count > 16 { scenarios.removeLast() }
        candidateID = scenario.id
        if let baselineID, !scenarios.contains(where: { $0.id == baselineID }) { self.baselineID = nil }
    }

    private func importScenario() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        resetNotice()
        do { store(try MobileScenario.read(from: url)) }
        catch { self.error = error.localizedDescription }
    }

    private func loadPlan() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        resetNotice()
        do {
            let loaded = try MobileScenarioPlan.read(from: url)
            plan = loaded
            link = loaded.link ?? ""
        } catch { self.error = error.localizedDescription }
    }

    private func exportScenario() {
        guard let candidate else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Network-Lab-Mobile-Scenario.json"
        panel.message = "Includes origins and paths, timing, statuses, and byte counts. Review paths before sharing."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        resetNotice()
        do { try candidate.export().write(to: url, options: .atomic) }
        catch { self.error = error.localizedDescription }
    }

    private func refreshTargets() {
        working = true
        resetNotice()
        Task {
            let result = await Task.detached { MobileTargets.discover() }.value
            targets = result.targets
            discoveryMessages = result.messages
            if !targets.contains(where: { $0.id == targetID }) {
                targetID = (targets.first(where: \.canOpenLink) ?? targets.first)?.id
            }
            working = false
        }
    }

    private func openLink() {
        guard let target else { return }
        let url = link
        working = true
        resetNotice()
        Task {
            defer { working = false }
            do {
                try await Task.detached { try MobileTargets.openLink(url, on: target) }.value
                message = "Link dispatched to \(target.name)."
            } catch { self.error = error.localizedDescription }
        }
    }

    private func installInspectionCertificate() {
        guard let target else { return }
        working = true
        resetNotice()
        Task {
            defer { working = false }
            do {
                try await Task.detached { try MobileTargets.installInspectionCertificate(on: target) }.value
                message = "Network Lab certificate trusted in \(target.name). Enable HTTPS inspection for your app’s hosts and then reopen the app."
            } catch { self.error = error.localizedDescription }
        }
    }

    private func copyCertificateCommand() {
        guard let target else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["cer", "crt", "pem", "der"].compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.message = "Choose the public test CA certificate."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        resetNotice()
        do {
            let command = try MobileTargets.simulatorCertificateCommand(certificate: url, target: target)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            message = "Copied the test CA setup command for \(target.name)."
        } catch { self.error = error.localizedDescription }
    }

    private func resetNotice() {
        error = nil
        message = nil
    }
}
