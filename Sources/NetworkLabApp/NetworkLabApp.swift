import AppKit
import NetworkCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct NetworkLabApp: App {
    @NSApplicationDelegateAdaptor(LabAppDelegate.self) private var appDelegate
    @State private var showingPalette = false

    var body: some Scene {
        Window("Network Lab", id: "network-lab") {
            ProxyView(showingPalette: $showingPalette)
                .frame(minWidth: 980, minHeight: 650)
        }
        .defaultSize(width: 1260, height: 800)
        .commands {
            CommandGroup(after: .toolbar) {
                Button("Command Palette…") { showingPalette = true }
                    .keyboardShortcut("k", modifiers: .command)
            }
        }
    }
}

@MainActor
private enum MacCaptureLifecycle {
    static var session: SystemCapture?

    static func restore() throws {
        try session?.restore()
        session = nil
    }
}

private final class LabAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        do {
            try MacCaptureLifecycle.restore()
            return .terminateNow
        } catch {
            let alert = NSAlert(error: error)
            alert.informativeText = "Network Lab is still running. Restore macOS proxy settings before quitting."
            alert.runModal()
            return .terminateCancel
        }
    }
}

private enum SetupMode: Hashable, Identifiable {
    case client, macOS

    var id: Self { self }
}

private struct ScriptTestSetup: Identifiable {
    let id = UUID()
    let source: String
    let sample: ProxyRule?
}

private enum Workspace: String, CaseIterable {
    case inspector = "Live Traffic"
    case rules = "Rules"
    case scripts = "Scripts"

    var symbol: String {
        switch self {
        case .inspector: "waveform.path"
        case .rules: "line.3.horizontal.decrease.circle"
        case .scripts: "curlybraces"
        }
    }
}

private enum TrafficOrder: String, CaseIterable {
    case recent = "Newest first", latency = "Slowest first", size = "Largest response first"
}

private enum ExchangeSection: String, CaseIterable {
    case overview = "Overview", request = "Request", response = "Response"
}

private struct ProxyView: View {
    @Binding private var showingPalette: Bool
    @AppStorage("network-lab.workspace") private var workspace = Workspace.inspector
    @AppStorage("network-lab.workspace-tabs") private var openedWorkspaceIDs = Workspace.inspector.rawValue
    @AppStorage("network-lab.appearance") private var appearance = LabAppearance.system
    @AppStorage("network-lab.density") private var density = LabDensity.comfortable
    @AppStorage("network-lab.https-inspection-origins") private var savedInspectionOrigins = ""
    @AppStorage("network-lab.capture-on-launch") private var captureOnLaunch = true
    @AppStorage("network-lab.warp-local-proxy") private var useWarpLocalProxy = false
    @AppStorage("network-lab.warp-local-port") private var warpLocalPort = "40000"
    @AppStorage("network-lab.sidebar-visible") private var sidebarVisible = true
    @AppStorage("network-lab.traffic-columns") private var trafficColumns: TableColumnCustomization<ProxyExchange>
    @State private var showingPreferences = false
    @State private var recentCommands: [String] = []
    @FocusState private var searchFocused: Bool
    @State private var proxy: DevelopmentProxy?
    @State private var origins: [ProxyOrigin] = []
    @State private var rules: [ProxyRule] = []
    @State private var scriptRules: [ProxyRule] = []
    @State private var script = ProxyScript.example
    @State private var scriptDiagnostic: String?
    @State private var scriptDiagnosticChecked = false
    @State private var draft = RequestDraft()
    @State private var records: [ProxyExchange] = []
    @State private var selection: Set<UUID> = []
    @State private var pinned: Set<UUID> = []
    @State private var trafficOrder = TrafficOrder.recent
    @State private var exchangeSection = ExchangeSection.overview
    @State private var comparison: TrafficComparison?
    @State private var batchReplay: [ProxyRequest] = []
    @State private var confirmingReplay = false
    @State private var trafficFilter = TrafficFilter()
    @State private var recordingEnabled = true
    @State private var breakpoint: RequestBreakpoint?
    @State private var pausedRequests: [PausedRequest] = []
    @State private var responseBreakpoint: RequestBreakpoint?
    @State private var pausedResponses: [PausedResponse] = []
    @State private var editingResponse: PausedResponse?
    @State private var editingPausedRequest: PausedRequest?
    @State private var apiClientSetup: APIClientSetup?
    @State private var apiEnvironments: [APIEnvironment] = []
    @State private var showingMobileToolkit = false
    @State private var mobileScenarios: [MobileScenario] = []
    @State private var mobileScenarioName: String?
    @State private var mobileConnectivity = MobileConnectivity.direct
    @State private var mobileScenarioPlan: MobileScenarioPlan?
    @State private var configuring: SetupMode?
    @State private var didStartLaunchCapture = false
    @State private var systemCaptureActive = false
    @State private var inspectionOrigins: Set<ProxyOrigin> = []
    @State private var preparingInspection = false
    @State private var showInspectionDetails = false
    @State private var showingInspectionSetup = false
    @State private var inspectionHost = ""
    @State private var showingBrowserExtension = false
    @State private var restoringSystemCapture = false
    @State private var captureNetworkChanged = false
    @State private var needsRecovery = SystemCapture.needsRecovery
    @State private var scriptTestSetup: ScriptTestSetup?
    @State private var captureMockSetup: CaptureMockSetup?
    @State private var working = false
    @State private var sending = false
    @State private var message: String?
    @State private var error: String?

    init(showingPalette: Binding<Bool>) {
        _showingPalette = showingPalette
    }

    private var shell: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar.frame(width: 180)
                Divider()
            }
            VStack(spacing: 0) {
                header.padding(.horizontal, density.inset).padding(.vertical, 11)
                Divider()
                workspaceContent.padding(density.inset)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(appearance.scheme)
        .tint(LabStyle.accent)
        .onChange(of: workspace) { _, selected in
            if !openedWorkspaces.contains(selected) { setOpenWorkspaces(openedWorkspaces + [selected]) }
        }
        .sheet(isPresented: $showingPalette, onDismiss: runPendingCommand) {
            LabCommandPalette(commands: commands, recent: recentCommands) { command in
                recentCommands.removeAll { $0 == command.id }
                recentCommands.insert(command.id, at: 0)
                if recentCommands.count > 6 { recentCommands.removeLast() }
                pendingCommand = command
                showingPalette = false
            }
        }
    }

    @State private var pendingCommand: LabCommand?

    private func runPendingCommand() {
        let command = pendingCommand
        pendingCommand = nil
        command?.perform()
    }

    private var workspaceContent: some View {
        VStack(alignment: .leading, spacing: density.spacing) {
            if let error {
                LabNotice(text: error, icon: "exclamationmark.triangle", color: .orange)
            } else if let message {
                LabNotice(text: message, icon: "info.circle", color: LabStyle.accent)
            }
            if captureNetworkChanged && !restoringSystemCapture {
                Label("The active network changed. Stop capture and start it again to use the new network service.",
                      systemImage: "network.slash")
                    .foregroundStyle(.secondary)
            }
            if proxy != nil && !restoringSystemCapture {
                if let breakpoint { breakpointPanel(breakpoint) }
                if let responseBreakpoint { responseBreakpointPanel(responseBreakpoint) }
                if openedWorkspaces.count > 1 { workspaceTabs }
                ZStack {
                    ForEach(openedWorkspaces, id: \.self) { item in
                        workspacePane(item)
                            .opacity(workspace == item ? 1 : 0)
                            .allowsHitTesting(workspace == item)
                            .accessibilityHidden(workspace != item)
                            .disabled(workspace != item)
                    }
                }
            } else if restoringSystemCapture {
                ContentUnavailableView("Capture stopped", systemImage: "network.slash",
                    description: Text("Restore the macOS proxy settings to finish closing this session."))
            } else {
                ContentUnavailableView {
                    Label("Mac capture is off", systemImage: "network.slash")
                } actions: {
                    Button("Start Mac capture", action: startMacCapture).disabled(working)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var openedWorkspaces: [Workspace] {
        var tabs: [Workspace] = [.inspector]
        for id in openedWorkspaceIDs.split(separator: "|") {
            if let item = Workspace(rawValue: String(id)), !tabs.contains(item) { tabs.append(item) }
        }
        return tabs
    }

    private func setOpenWorkspaces(_ items: [Workspace]) {
        openedWorkspaceIDs = items.map(\.rawValue).joined(separator: "|")
    }

    private var workspaceTabs: some View {
        HStack(spacing: 5) {
            ForEach(openedWorkspaces, id: \.self) { item in
                HStack(spacing: 5) {
                    Button { workspace = item } label: { Label(item.rawValue, systemImage: item.symbol) }
                        .accessibilityAddTraits(workspace == item ? .isSelected : [])
                    if item != .inspector {
                        Button {
                            if workspace == item { workspace = .inspector }
                            setOpenWorkspaces(openedWorkspaces.filter { $0 != item })
                        } label: { Image(systemName: "xmark").font(.caption2) }
                        .accessibilityLabel("Close \(item.rawValue) tab")
                    }
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(workspace == item ? LabStyle.accent.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: LabStyle.radius))
            }
            Spacer()
        }
    }

    @ViewBuilder private func workspacePane(_ item: Workspace) -> some View {
        switch item {
        case .inspector: inspector
        case .rules:
            RuleView(origins: origins, rules: rules, add: { applyRules(rules + [$0], scriptRules) },
                     remove: { index in
                         var updated = rules
                         updated.remove(at: index)
                         applyRules(updated, scriptRules)
                     }, move: { from, to in
                         var updated = rules
                         let rule = updated.remove(at: from)
                         updated.insert(rule, at: to)
                         applyRules(updated, scriptRules)
                     }, export: { saveRules(rules) })
        case .scripts: scriptEditor
        }
    }

    var body: some View {
        shell
        .sheet(item: $configuring) { mode in
            SetupView(systemCapture: mode == .macOS) { settings in
                configuring = nil
                start(settings, systemCapture: mode == .macOS)
            }
        }
        .sheet(isPresented: $showingBrowserExtension) {
            BrowserTrafficView().padding(20).frame(minWidth: 700, minHeight: 470)
        }
        .sheet(isPresented: $showingInspectionSetup) {
            inspectionSetup
        }
        .sheet(item: $scriptTestSetup) { setup in
            ScriptDryRunView(source: setup.source, allowedOrigins: Set(origins), rules: rules, sample: setup.sample)
        }
        .sheet(item: $captureMockSetup) { setup in
            CaptureMockView(setup: setup, allowedOrigins: Set(origins), rules: rules, scriptRules: scriptRules,
                source: script, activate: { rule in
                    guard let proxy else { throw ProxyError.busy }
                    let updated = [rule] + rules
                    try proxy.replaceRules(updated, script: scriptRules)
                    rules = updated
                    error = nil
                    message = "Mock active for \(rule.method ?? "any method") \(rule.path)."
                }, editScript: { updated in
                    script = updated
                    workspace = .scripts
                    error = nil
                    message = "Mock added to the editor. Apply the script when ready."
                })
        }
        .sheet(item: $apiClientSetup) { setup in
            APIClientView(setup: setup, environments: $apiEnvironments)
        }
        .sheet(isPresented: $showingMobileToolkit) {
            MobileToolkitView(proxy: proxy, explicitProxy: !systemCaptureActive,
                scenarios: $mobileScenarios, activeName: $mobileScenarioName, connectivity: $mobileConnectivity,
                plan: $mobileScenarioPlan)
        }
        .sheet(item: $editingPausedRequest) { paused in
            BreakpointRequestView(paused: paused) { decision in
                guard let proxy else { throw ProxyError.breakpointUnavailable }
                try proxy.resolveBreakpoint(paused.id, decision: decision)
                pausedRequests = proxy.pausedRequests
            }
        }
        .task {
            if !didStartLaunchCapture {
                didStartLaunchCapture = true
                if captureOnLaunch { startMacCapture() }
            }
            while !Task.isCancelled {
                let updated = proxy?.exchanges ?? []
                if !zip(updated, records).allSatisfy({ $0.id == $1.id && $0.status == $1.status }) || updated.count != records.count {
                    records = updated
                    let ids = Set(updated.map(\.id))
                    pinned.formIntersection(ids)
                    selection.formIntersection(ids)
                }
                captureNetworkChanged = MacCaptureLifecycle.session?.networkChanged == true
                recordingEnabled = proxy?.isRecording ?? true
                breakpoint = proxy?.requestBreakpoint
                pausedRequests = proxy?.pausedRequests ?? []
                responseBreakpoint = proxy?.responseBreakpoint
                pausedResponses = proxy?.pausedResponses ?? []
                do { try await Task.sleep(for: .milliseconds(300)) } catch { break }
            }
        }
        .sheet(item: $editingResponse) { response in
            ResponseBreakpointView(response: response) { decision in
                guard let proxy else { throw ProxyError.breakpointUnavailable }
                try proxy.resolveResponseBreakpoint(response.id, decision: decision)
                pausedResponses = proxy.pausedResponses
            }
        }
        .sheet(item: $comparison) { comparison in
            TrafficComparisonView(comparison: comparison)
        }
        .confirmationDialog("Replay \(batchReplay.count) requests?", isPresented: $confirmingReplay, titleVisibility: .visible) {
            Button("Replay requests") { replayBatch() }
            Button("Cancel", role: .cancel) { batchReplay = [] }
        } message: {
            Text("Network Lab sends the selected drafts in capture order. Requests that change server data can repeat those changes.")
        }
    }


    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Network Lab", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)
                .foregroundStyle(LabStyle.accent)
                .padding(.horizontal, 10)
                .padding(.bottom, 20)
            ForEach(Workspace.allCases, id: \.self) { item in
                sidebarButton(item.rawValue, symbol: item.symbol, selected: (proxy == nil ? .inspector : workspace) == item) {
                    workspace = item
                }
                .disabled(item != .inspector && proxy == nil)
            }
            Divider().padding(.vertical, 8)
            sidebarButton("API Client", symbol: "arrow.left.arrow.right") { apiClientSetup = APIClientSetup() }
            sidebarButton("Mobile Toolkit", symbol: "iphone") { showingMobileToolkit = true }.disabled(working)
            Spacer()
            sidebarButton("Settings", symbol: "gearshape") { showingPreferences.toggle() }
                .popover(isPresented: $showingPreferences, arrowEdge: .trailing) { preferences }
        }
        .padding(13)
        .padding(.top, 9)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(LabStyle.sidebar)
    }

    private func sidebarButton(_ title: String, symbol: String, selected: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.callout.weight(selected ? .semibold : .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(selected ? LabStyle.accent.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: LabStyle.radius))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var preferences: some View {
        Form {
            Toggle("Capture Mac traffic on launch", isOn: $captureOnLaunch)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Use Cloudflare WARP Local Proxy", isOn: $useWarpLocalProxy)
                if useWarpLocalProxy {
                    TextField("WARP SOCKS5 port", text: $warpLocalPort)
                        .textFieldStyle(.roundedBorder)
                    Text("Public requests sent through this proxy fail if WARP is unavailable.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(proxy != nil || working)
            if proxy != nil {
                Text("Stop capture to change the upstream proxy.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Appearance", selection: $appearance) {
                ForEach(LabAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Density", selection: $density) {
                ForEach(LabDensity.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
        .padding(16)
        .frame(width: 310)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }
                .help(sidebarVisible ? "Hide sidebar" : "Show sidebar")
                .accessibilityLabel(sidebarVisible ? "Hide sidebar" : "Show sidebar")
            Spacer()
            Button { showingPalette = true } label: { Label("Commands", systemImage: "magnifyingglass") }
                .help("Command Palette (⌘K)")
            if working { ProgressView().controlSize(.small).accessibilityLabel("Updating capture") }
            if let proxy {
                let status = restoringSystemCapture ? "Restore pending" : recordingEnabled ? "Recording" : "Paused"
                LabStatusBadge(title: status, icon: restoringSystemCapture ? "exclamationmark.triangle" : "circle.fill",
                    color: recordingEnabled && !restoringSystemCapture ? .red : .secondary)
                Menu {
                    Text("Loopback: 127.0.0.1:\(proxy.port)")
                    Text(systemCaptureActive ? "macOS capture" : "Explicit proxy")
                    if systemCaptureActive && useWarpLocalProxy {
                        Text("WARP SOCKS5 · 127.0.0.1:\(warpLocalPort)")
                    }
                    Text("\(rules.count + scriptRules.count) active rules")
                    if systemCaptureActive && !restoringSystemCapture {
                        Button("HTTPS Inspection…") { showInspectionSetup() }.disabled(preparingInspection)
                    }
                    if origins.contains(where: { $0.scheme == "https" }) { Text("Selective HTTPS inspection enabled") }
                    ForEach(origins, id: \.self) { Text($0.description) }
                    if let mobileScenarioName { Text("Scenario: \(mobileScenarioName)") }
                    if !systemCaptureActive { Button("Copy curl command", action: copyCommand) }
                    Button("Browser extension…") { showingBrowserExtension = true }
                } label: { Label("Session", systemImage: "lock.shield") }
                    .fixedSize()
                Button(restoringSystemCapture ? "Restore macOS proxy" : "Stop capture", action: stop)
                    .disabled(working)
            } else {
                Menu("Proxy tools") {
                    Button("Configure proxy…") { configuring = .client }
                    Button("Start Mac capture", action: startMacCapture)
                    Button("Configure Mac capture with custom certificates…") { configuring = .macOS }.disabled(needsRecovery)
                    Button("Browser extension…") { showingBrowserExtension = true }
                    if needsRecovery { Button("Restore macOS proxy", action: recover) }
                }
                .disabled(working)
            }
        }
        .buttonStyle(.bordered)
    }

    private var commands: [LabCommand] {
        let active = proxy != nil && !restoringSystemCapture
        var result: [LabCommand] = [
            .init(id: "traffic", title: "Live Traffic", symbol: Workspace.inspector.symbol) { workspace = .inspector },
            .init(id: "api", title: "Open API Client", symbol: "arrow.left.arrow.right", keywords: "REST GraphQL environments") {
                apiClientSetup = APIClientSetup()
            },
            .init(id: "sidebar", title: sidebarVisible ? "Hide sidebar" : "Show sidebar", symbol: "sidebar.left") {
                sidebarVisible.toggle()
            }
        ]
        for option in LabAppearance.allCases {
            result.append(.init(id: "appearance-" + option.rawValue, title: "Appearance · \(option.rawValue)", symbol: "circle.lefthalf.filled") {
                appearance = option
            })
        }
        if active {
            for item in [Workspace.rules, .scripts] {
                result.append(.init(id: item.rawValue, title: "Open \(item.rawValue)", symbol: item.symbol) { workspace = item })
            }
            result.append(.init(id: "search", title: "Search traffic", symbol: "magnifyingglass", keywords: "filter requests") {
                workspace = .inspector
                Task { @MainActor in
                    await Task.yield()
                    searchFocused = true
                }
            })
        }
        for option in LabDensity.allCases {
            result.append(.init(id: "density-" + option.rawValue, title: "Density · \(option.rawValue)", symbol: "line.3.horizontal") {
                density = option
            })
        }
        if !working {
            result.append(.init(id: "mobile", title: "Open Mobile Toolkit", symbol: "iphone") { showingMobileToolkit = true })
            if proxy != nil {
                result.append(.init(id: "stop", title: restoringSystemCapture ? "Restore macOS proxy" : "Stop capture",
                                    symbol: "stop.circle", perform: stop))
            } else {
                result.append(.init(id: "configure", title: "Configure proxy", symbol: "slider.horizontal.3") { configuring = .client })
                result.append(.init(id: "mac", title: "Start Mac capture", symbol: "network", perform: startMacCapture))
                if !needsRecovery {
                    result.append(.init(id: "https-inspection", title: "Configure HTTPS inspection", symbol: "lock") {
                        configuring = .macOS
                    })
                }
            }
        }
        return result
    }


    private var inspector: some View {
        let visibleRecords = trafficFilter.apply(to: records).sorted(by: ordered)
        let selectedRecords = visibleRecords.filter { selection.contains($0.id) }
        let selected = selectedRecords.count == 1 ? selectedRecords.first : nil
        let replayDrafts = selectedRecords.sorted { $0.startedAt < $1.startedAt }.compactMap(\.draft)
        return VSplitView {
            VStack(alignment: .leading, spacing: density.spacing) {
                HStack {
                    LabPageTitle("Live Traffic", detail: "\(visibleRecords.count) of \(records.count) exchanges")
                    Button(recordingEnabled ? "Pause recording" : "Resume recording") {
                        guard let proxy else { return }
                        recordingEnabled = !proxy.isRecording
                        proxy.setRecording(recordingEnabled)
                    }.fixedSize()
                    Menu("Actions") {
                        Button("Replay selected…") {
                            batchReplay = replayDrafts
                            confirmingReplay = true
                        }.disabled(sending || selectedRecords.count < 2 || replayDrafts.count != selectedRecords.count)
                        Button("Compare selected…") { compare(selectedRecords) }.disabled(selectedRecords.count != 2)
                        Menu("Columns") {
                            Toggle("Origin", isOn: columnVisible("origin"))
                            Toggle("Time", isOn: columnVisible("time"))
                            Toggle("Size", isOn: columnVisible("size"))
                            Toggle("Source", isOn: columnVisible("source"))
                        }
                        Divider()
                        Button("Export HAR…") { exportTraffic(visibleRecords) }.disabled(visibleRecords.isEmpty)
                        Button("Clear", role: .destructive) {
                            proxy?.clear()
                            records = []
                            selection.removeAll()
                            pinned.removeAll()
                        }.disabled(records.isEmpty)
                    }.fixedSize()
                }
                HStack {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("Search origin or path", text: $trafficFilter.search)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                        if !trafficFilter.search.isEmpty {
                            Button { trafficFilter.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("Clear search")
                        }
                    }
                    .padding(7)
                    .background(LabStyle.panel, in: RoundedRectangle(cornerRadius: LabStyle.radius))
                    .overlay { RoundedRectangle(cornerRadius: LabStyle.radius).strokeBorder(LabStyle.border, lineWidth: 1) }
                    Picker("Method", selection: $trafficFilter.method) {
                        Text("All methods").tag(nil as String?)
                        ForEach(RequestDraft.methods + (systemCaptureActive ? ["CONNECT"] : []), id: \.self) { Text($0).tag(Optional($0)) }
                    }.labelsHidden().fixedSize()
                    Picker("Status", selection: $trafficFilter.statusClass) {
                        Text("All statuses").tag(nil as TrafficFilter.StatusClass?)
                        ForEach(TrafficFilter.StatusClass.allCases, id: \.self) { status in
                            Text(status.label).tag(Optional(status))
                        }
                    }.labelsHidden().fixedSize()
                    Picker("Sort by", selection: $trafficOrder) {
                        ForEach(TrafficOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                trafficTable(visibleRecords)
                if visibleRecords.isEmpty {
                    Text(records.isEmpty
                         ? systemCaptureActive ? "Open Safari or Chrome and browse to see traffic here." : "Waiting for traffic"
                         : "No exchanges match the current filters.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 9)
            .frame(minHeight: 175)

            HSplitView {
                VStack(alignment: .leading, spacing: 10) {
                    if let selected {
                        exchangeInspector(selected)
                    } else {
                        ContentUnavailableView(
                            selectedRecords.count > 1 ? "\(selectedRecords.count) selected" : "Select an exchange",
                            systemImage: selectedRecords.count > 1 ? "rectangle.stack" : "rectangle.and.text.magnifyingglass",
                            description: Text(selectedRecords.count == 2 ? "Compare the two captures." : "Request and response details appear here."))
                        if selectedRecords.count == 2 {
                            Button("Compare selected…") { compare(selectedRecords) }
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .frame(minWidth: 310, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if !origins.isEmpty {
                    requestComposer.padding(.leading, 12).frame(minWidth: 290)
                }
            }
            .padding(.top, 9)
            .frame(minHeight: 235)
        }
    }

    private func ordered(_ left: ProxyExchange, _ right: ProxyExchange) -> Bool {
        let leftPinned = pinned.contains(left.id)
        let rightPinned = pinned.contains(right.id)
        if leftPinned != rightPinned { return leftPinned }
        switch trafficOrder {
        case .latency where left.elapsedMilliseconds != right.elapsedMilliseconds:
            return left.elapsedMilliseconds > right.elapsedMilliseconds
        case .size where left.responseBytes != right.responseBytes:
            return left.responseBytes > right.responseBytes
        default:
            return left.startedAt > right.startedAt
        }
    }

    private func columnVisible(_ id: String) -> Binding<Bool> {
        Binding(get: { trafficColumns[visibility: id] != .hidden },
                set: { trafficColumns[visibility: id] = $0 ? .visible : .hidden })
    }

    private func trafficTable(_ visible: [ProxyExchange]) -> some View {
        Table(visible, selection: $selection, columnCustomization: $trafficColumns) {
            TableColumn("Method") { exchange in
                HStack(spacing: 4) {
                    if pinned.contains(exchange.id) { Image(systemName: "pin.fill").font(.caption2).accessibilityLabel("Pinned") }
                    Text(verbatim: exchange.method).font(.system(.caption, design: .monospaced, weight: .semibold))
                }
            }.width(min: 68, ideal: 76)
            TableColumn("Path") { exchange in
                Text(verbatim: exchange.isEncryptedTunnel ? exchange.origin.host : exchange.path)
                    .font(LabStyle.code).lineLimit(1).help(exchange.isEncryptedTunnel ? "Encrypted HTTPS connection" : exchange.path)
            }
            TableColumn("Origin") { exchange in
                Text(verbatim: exchange.origin.description).foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 111, ideal: 148).customizationID("origin")
            TableColumn("Status") { exchange in
                Text(exchange.isPending ? "Pending" : exchange.isEncryptedTunnel && exchange.status == 200
                     ? "Connected" : "\(exchange.status)")
                    .monospacedDigit().foregroundStyle(exchange.isPending ? Color.secondary : LabStyle.statusColor(exchange.status))
            }.width(min: 65, ideal: 85)
            TableColumn("Time") { Text("\($0.elapsedMilliseconds) ms").monospacedDigit() }
                .width(min: 55, ideal: 63).customizationID("time")
            TableColumn("Size") { Text("\($0.responseBytes) B").monospacedDigit() }
                .width(min: 48, ideal: 60).customizationID("size")
            TableColumn("Source") { Text($0.mocked ? "Mock" : $0.source.rawValue) }
                .width(min: 74, ideal: 82).customizationID("source")
        }
        .controlSize(density.tableSize)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: UUID.self) { ids in
            let targets = visible.filter { ids.contains($0.id) }
            if targets.count == 1, let exchange = targets.first { exchangeActions(exchange) }
            if targets.count == 2 { Button("Compare selected…") { compare(targets) } }
        }
    }

    @ViewBuilder private func exchangeActions(_ exchange: ProxyExchange) -> some View {
        Button(pinned.contains(exchange.id) ? "Unpin exchange" : "Pin exchange") {
            if pinned.contains(exchange.id) { pinned.remove(exchange.id) } else { pinned.insert(exchange.id) }
        }
        if exchange.isEncryptedTunnel {
            Button("Inspect HTTPS for \(exchange.origin.host)…") { showInspectionSetup(for: exchange.origin) }
                .disabled(preparingInspection || !systemCaptureActive || restoringSystemCapture)
        } else {
            httpExchangeActions(exchange)
        }
    }

    @ViewBuilder private func httpExchangeActions(_ exchange: ProxyExchange) -> some View {
        Button("Copy request as cURL") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(exchange.sanitizedCurlCommand, forType: .string)
            message = exchange.hasQuery ? "Copied method and URL without the query string." : "Copied method and URL."
            error = nil
        }
        Button("Edit and replay") {
            if let request = exchange.draft { draft = RequestDraft(request) }
        }.disabled(exchange.draft == nil)
        Button("Open in API Client") {
            apiClientSetup = APIClientSetup(request: StandaloneAPIClient.draft(from: exchange), omittedQuery: exchange.hasQuery)
        }
        if origins.contains(exchange.origin) {
            Divider()
            Button("Create Mock…") { captureMockSetup = CaptureMockSetup(exchange: exchange, destination: .rule) }
            Button("Create Script…") { captureMockSetup = CaptureMockSetup(exchange: exchange, destination: .script) }
            Button("Break on Request") { armBreakpoint(for: exchange) }
            Button("Break on Response") { armResponseBreakpoint(for: exchange) }
        }
        if exchange.responseBeforeRulesPreview != nil {
            Button("Compare rewrite…") {
                comparison = TrafficComparison(before: exchange, after: exchange, useBeforeRules: true)
            }
        }
    }

    private func compare(_ exchanges: [ProxyExchange]) {
        guard exchanges.count == 2 else { return }
        let ordered = exchanges.sorted { $0.startedAt < $1.startedAt }
        comparison = TrafficComparison(before: ordered[0], after: ordered[1])
    }

    private func exchangeInspector(_ exchange: ProxyExchange) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(verbatim: exchange.isEncryptedTunnel ? exchange.origin.host : "\(exchange.method) \(exchange.path)")
                    .font(LabStyle.code.weight(.semibold))
                    .lineLimit(1)
                    .help(exchange.path)
                Spacer()
                Menu("Exchange actions") { exchangeActions(exchange) }.fixedSize()
            }
            if exchange.isEncryptedTunnel {
                Label(exchange.isPending ? "Connecting" : exchange.status == 200
                      ? "Encrypted HTTPS connection" : "HTTPS connection failed", systemImage: "lock")
                Text("Enable HTTPS inspection for this host to see individual requests, paths and responses.")
                    .foregroundStyle(.secondary)
                Button("Inspect HTTPS for this host…") { showInspectionSetup(for: exchange.origin) }
                    .disabled(preparingInspection || !systemCaptureActive || restoringSystemCapture)
                Text(verbatim: exchange.origin.description).font(LabStyle.code).textSelection(.enabled)
                Spacer(minLength: 0)
            } else {
                Picker("Exchange section", selection: $exchangeSection) {
                    ForEach(ExchangeSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        switch exchangeSection {
                        case .overview:
                            Text(verbatim: exchange.origin.description).font(LabStyle.code).textSelection(.enabled)
                            HStack(spacing: 8) {
                                LabStatusBadge(title: exchange.isPending ? "Pending" : "HTTP \(exchange.status)",
                                               icon: "circle.fill", color: exchange.isPending ? .secondary : LabStyle.statusColor(exchange.status))
                                Text("\(exchange.elapsedMilliseconds) ms")
                                Text("\(exchange.responseBytes) B")
                            }.font(.caption.monospacedDigit())
                            Label(exchange.origin.scheme == "https" ? "HTTPS origin" : "HTTP origin",
                                  systemImage: exchange.origin.scheme == "https" ? "lock" : "lock.open")
                            if let target = exchange.inspectedTarget {
                                Text(verbatim: exchange.origin.description + target).font(LabStyle.code).textSelection(.enabled)
                            } else if exchange.hasQuery {
                                Text("Query string omitted").foregroundStyle(.secondary)
                            }
                            if exchange.mocked { Text("Mock response").foregroundStyle(.secondary) }
                        case .request:
                            headerNames("Request headers", exchange.requestHeaderNames, values: exchange.inspectedRequestHeaders)
                            if let text = exchange.requestPreview { InspectorBodyPreview(title: "Request body", text: text) }
                        case .response:
                            headerNames("Response headers", exchange.responseHeaderNames, values: exchange.inspectedResponseHeaders)
                            if let text = exchange.responsePreview { InspectorBodyPreview(title: "Response body", text: text) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(exchange.id)
                }
            }
        }
    }

    private func headerNames(_ title: String, _ names: [String], values: [ProxyHeader]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            if values.isEmpty {
                Text(verbatim: names.isEmpty ? "No recorded header names" : names.joined(separator: ", "))
                    .font(LabStyle.code).foregroundStyle(.secondary).textSelection(.enabled)
            } else {
                Text(verbatim: values.map { "\($0.name): \($0.value)" }.joined(separator: "\n"))
                    .font(LabStyle.code).textSelection(.enabled)
            }
        }
    }

    private var requestComposer: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Request composer").font(.headline)
                Spacer()
                Button("Send request", action: send).buttonStyle(.borderedProminent).disabled(sending)
            }
            HStack {
                Picker("Method", selection: $draft.method) {
                    ForEach(RequestDraft.methods, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize()
                TextField("Request URL", text: $draft.url).textFieldStyle(.roundedBorder)
            }
            Text("Headers · one Name: value per line").font(.caption).foregroundStyle(.secondary)
            editor(text: $draft.headers)
            Text("UTF-8 body").font(.caption).foregroundStyle(.secondary)
            editor(text: $draft.body)
        }
    }

    private func breakpointPanel(_ rule: RequestBreakpoint) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Breakpoint armed", systemImage: "pause.circle")
                Text(verbatim: "\(rule.method) \(rule.origin)\(rule.path)")
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                Spacer()
                Button("Disarm") {
                    do {
                        try proxy?.setRequestBreakpoint(nil)
                        breakpoint = nil
                        pausedRequests = []
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }
            }
            ForEach(Array(pausedRequests.enumerated()), id: \.element.id) { index, paused in
                HStack {
                    Label("Request \(index + 1) paused", systemImage: "pause.fill")
                    Spacer()
                    Button("Edit and Forward…") { editingPausedRequest = paused }
                }
            }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func armBreakpoint(for exchange: ProxyExchange) {
        do {
            let rule = try RequestBreakpoint(origin: exchange.origin, method: exchange.method, path: exchange.path)
            try proxy?.setRequestBreakpoint(rule)
            breakpoint = rule
            pausedRequests = proxy?.pausedRequests ?? []
            error = nil
            message = "Matching proxy requests will pause for up to 20 seconds."
        } catch { self.error = error.localizedDescription }
    }

    private func responseBreakpointPanel(_ scope: RequestBreakpoint) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("Response breakpoint", systemImage: "pause.circle")
                Text(verbatim: "\(scope.method) \(scope.origin)\(scope.path)")
                    .font(.system(.callout, design: .monospaced)).lineLimit(1)
                Spacer()
                Button("Disarm response breakpoint") {
                    do {
                        try proxy?.setResponseBreakpoint(nil)
                        responseBreakpoint = nil
                        pausedResponses = []
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }
            }
            ForEach(pausedResponses) { response in
                HStack {
                    Text("HTTP \(response.status) paused")
                    Spacer()
                    Button("Edit response…") { editingResponse = response }
                }
            }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func armResponseBreakpoint(for exchange: ProxyExchange) {
        do {
            let scope = try RequestBreakpoint(origin: exchange.origin, method: exchange.method, path: exchange.path)
            try proxy?.setResponseBreakpoint(scope)
            responseBreakpoint = scope
            pausedResponses = proxy?.pausedResponses ?? []
            error = nil
            message = "Matching responses will pause for up to 20 seconds."
        } catch { self.error = error.localizedDescription }
    }

    private var scriptEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabPageTitle("Scripts", detail: "Test a rule against a synthetic response before applying it to live traffic.")
            HStack {
                Text("\(scriptRules.count) active").foregroundStyle(.secondary)
                Spacer()
                Button("Open…", action: openScript)
                Button("Save…") {
                    do { saveRules(try ProxyScript.compile(script)) }
                    catch { self.error = error.localizedDescription }
                }
                Button("Format") {
                    do { script = String(decoding: try ProxyScript.export(ProxyScript.compile(script)), as: UTF8.self) }
                    catch { self.error = error.localizedDescription }
                }
                Button("Test script…") {
                    do {
                        let sample = try ProxyScript.compile(script).first
                        scriptTestSetup = ScriptTestSetup(source: script, sample: sample)
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }
                Button("Apply script") {
                    do { applyRules(rules, try ProxyScript.compile(script)) }
                    catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
            }
            HStack {
                Label("Declarative JSON · No script network or filesystem access", systemImage: "lock.shield")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("⌃Space completion · \(script.utf8.count) bytes").monospacedDigit().foregroundStyle(.secondary)
            }.font(.caption)
            RuleSourceEditor(source: $script)
                .background(LabStyle.panel, in: RoundedRectangle(cornerRadius: LabStyle.radius))
                .overlay {
                    RoundedRectangle(cornerRadius: LabStyle.radius).strokeBorder(LabStyle.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }

            if scriptDiagnosticChecked {
                if let scriptDiagnostic { LabNotice(text: scriptDiagnostic, icon: "exclamationmark.triangle", color: .orange) }
                else { Label("JSON rules validated", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .task(id: script) {
            scriptDiagnosticChecked = false
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            let source = script
            let diagnostic = await Task.detached { () -> String? in
                do { _ = try ProxyScript.compile(source); return nil }
                catch { return error.localizedDescription }
            }.value
            if !Task.isCancelled {
                scriptDiagnostic = diagnostic
                scriptDiagnosticChecked = true
            }
        }
    }

    private func openScript() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.message = "Opening a file replaces the text in the editor. Applied rules stay active until you apply the new script."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: ProxyScript.byteLimit + 1) ?? Data()
            guard bytes.count <= ProxyScript.byteLimit else { throw ProxyError.tooLarge }
            guard let source = String(data: bytes, encoding: .utf8) else { throw ProxyError.invalidRequest }
            _ = try ProxyScript.compile(source)
            script = source
            error = nil
            message = "Script opened. Apply it when ready."
        } catch { self.error = error.localizedDescription }
    }

    private func saveRules(_ rules: [ProxyRule]) {
        do {
            let bytes = try ProxyScript.export(rules)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "network-lab-rules.json"
            panel.message = "The file includes rule values and mock bodies. Review them before committing the file."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try bytes.write(to: url, options: .atomic)
            error = nil
            message = "Rules saved."
        } catch { self.error = error.localizedDescription }
    }

    private func applyRules(_ newRules: [ProxyRule], _ newScript: [ProxyRule]) {
        do {
            try proxy?.replaceRules(newRules, script: newScript)
            rules = newRules
            scriptRules = newScript
            error = nil
            let conflicts = ProxyRule.conflicts(in: newRules + newScript)
            message = conflicts.isEmpty ? nil : conflicts.prefix(3).joined(separator: " ")
        } catch { self.error = error.localizedDescription }
    }

    private var inspectionSetup: some View {
        VStack(alignment: .leading, spacing: 14) {
            LabPageTitle("HTTPS Inspection")
            Text("Enter the exact hosts used by your app to inspect their HTTPS requests. The first time, macOS may ask you to trust the Network Lab certificate for SSL on your account.")
                .foregroundStyle(.secondary)
            TextField("Hosts (one per line or comma-separated)", text: $inspectionHost, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
            Toggle("Record full URLs, header values, and text body previews", isOn: $showInspectionDetails)
                .onChange(of: showInspectionDetails) { _, enabled in proxy?.setHTTPSInspectionDetails(enabled) }
            ForEach(inspectionOrigins.sorted { $0.host < $1.host }, id: \.self) { origin in
                HStack {
                    Text(verbatim: inspectionHostLabel(origin))
                    Spacer()
                    Button("Disable") { disableInspection(origin) }
                }
            }
            HStack {
                Spacer()
                Button("Done") { showingInspectionSetup = false }.keyboardShortcut(.cancelAction)
                Button("Enable for Hosts", action: enableInspectionForEnteredHost)
                    .disabled(inspectionHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 455)
    }

    private func inspectionHostLabel(_ origin: ProxyOrigin) -> String {
        origin.port == 443 ? origin.host : "\(origin.host):\(origin.port)"
    }

    private func showInspectionSetup(for origin: ProxyOrigin? = nil) {
        inspectionHost = origin.map(inspectionHostLabel) ?? ""
        showingInspectionSetup = true
    }

    private func enableInspectionForEnteredHost() {
        guard let session = MacCaptureLifecycle.session, !preparingInspection else { return }
        guard #available(macOS 15, *) else {
            error = CertificateDiagnostics.DiagnosticError.unavailable.localizedDescription
            showingInspectionSetup = false
            return
        }
        let requested: [ProxyOrigin]
        do {
            requested = try InspectionAuthority.parseHosts(inspectionHost).filter { !inspectionOrigins.contains($0) }
        } catch {
            self.error = "Enter exact HTTPS hostnames with optional ports, separated by commas or newlines."
            showingInspectionSetup = false
            return
        }
        guard !requested.isEmpty else {
            showingInspectionSetup = false
            return
        }
        let proxy = session.proxy
        guard requested.allSatisfy(proxy.canInspectHTTPS), origins.count + requested.count <= 32 else {
            error = "Choose supported HTTPS hosts. Up to 32 development origins can be inspected per session."
            showingInspectionSetup = false
            return
        }
        preparingInspection = true
        showingInspectionSetup = false
        error = nil
        message = "Preparing HTTPS inspection…"
        Task {
            defer { preparingInspection = false }
            do {
                let identities = try await Task.detached {
                    guard let authority = try InspectionAuthority.load(createIfNeeded: true) else {
                        throw InspectionAuthority.Failure.untrusted
                    }
                    var installedTrust = false
                    return try requested.map { origin in
                        let identity = try authority.identity(for: origin)
                        if !installedTrust, try CertificateDiagnostics.inspect(identity, for: origin).systemTrust != .trusted {
                            try authority.installTrust()
                            installedTrust = true
                        }
                        guard try CertificateDiagnostics.inspect(identity, for: origin).systemTrust == .trusted else {
                            throw InspectionAuthority.Failure.untrusted
                        }
                        return (origin, identity)
                    }
                }.value
                guard MacCaptureLifecycle.session?.proxy === proxy else { return }
                try proxy.enableHTTPSInspection(Dictionary(uniqueKeysWithValues: identities))
                inspectionOrigins.formUnion(requested)
                origins.append(contentsOf: requested.filter { !origins.contains($0) })
                let saved = Set(savedInspectionOrigins.split(separator: "\n").map(String.init))
                    .union(requested.map(inspectionHostLabel))
                savedInspectionOrigins = saved.sorted().joined(separator: "\n")
                message = "HTTPS inspection enabled for \(requested.count) hosts. Reopen your app to capture new requests."
            } catch {
                guard MacCaptureLifecycle.session?.proxy === proxy else { return }
                self.error = error.localizedDescription
                message = nil
            }
        }
    }

    private func disableInspection(_ origin: ProxyOrigin) {
        proxy?.disableHTTPSInspection(for: origin)
        inspectionOrigins.remove(origin)
        origins.removeAll { $0 == origin }
        savedInspectionOrigins = savedInspectionOrigins.split(separator: "\n")
            .filter { $0 != inspectionHostLabel(origin) }.joined(separator: "\n")
        // Rules and breakpoints must stay within the currently inspected origins.
        let allowed = Set(origins)
        applyRules(rules.filter { $0.isAllowed(in: allowed) },
                   scriptRules.filter { $0.isAllowed(in: allowed) })
        if breakpoint?.origin == origin { try? proxy?.setRequestBreakpoint(nil) }
        if responseBreakpoint?.origin == origin { try? proxy?.setResponseBreakpoint(nil) }
    }

    private func restoreInspectionOrigins(on proxy: DevelopmentProxy) {
        let saved = savedInspectionOrigins.split(separator: "\n").compactMap { try? ProxyOrigin("https://" + $0) }
        guard #available(macOS 15, *), !saved.isEmpty else { return }
        preparingInspection = true
        Task {
            defer { preparingInspection = false }
            do {
                let identities = try await Task.detached {
                    guard let authority = try InspectionAuthority.load() else { throw InspectionAuthority.Failure.untrusted }
                    return try saved.map { origin in
                        let identity = try authority.identity(for: origin)
                        guard try CertificateDiagnostics.inspect(identity, for: origin).systemTrust == .trusted else {
                            throw InspectionAuthority.Failure.untrusted
                        }
                        return (origin, identity)
                    }
                }.value
                guard MacCaptureLifecycle.session?.proxy === proxy else { return }
                for (origin, identity) in identities where !origins.contains(origin) {
                    try proxy.enableHTTPSInspection(for: origin, identity: identity)
                    inspectionOrigins.insert(origin)
                    origins.append(origin)
                }
            } catch {
                guard MacCaptureLifecycle.session?.proxy === proxy else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func selectedWarpPort() throws -> UInt16 {
        guard useWarpLocalProxy else { return 0 }
        guard let port = UInt16(warpLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            throw ProxyError.invalidRule("Enter a WARP SOCKS5 port between 1 and 65535.")
        }
        return port
    }

    private func startMacCapture() {
        guard proxy == nil, !working else { return }
        working = true
        error = nil
        message = nil
        defer {
            working = false
            needsRecovery = SystemCapture.needsRecovery
        }
        do {
            if SystemCapture.needsRecovery { try SystemCapture.recover() }
            let session = try SystemCapture(capturesPublicTraffic: true, warpPort: selectedWarpPort())
            origins = []
            workspace = .inspector
            activateMacCapture(session)
        } catch { self.error = error.localizedDescription }
    }

    private func activateMacCapture(_ session: SystemCapture) {
        MacCaptureLifecycle.session = session
        proxy = session.proxy
        systemCaptureActive = true
        restoreInspectionOrigins(on: session.proxy)
    }

    private func start(_ settings: SetupSettings, systemCapture: Bool = false) {
        working = true
        error = nil
        message = nil
        Task {
            defer {
                working = false
                needsRecovery = SystemCapture.needsRecovery
            }
            do {
                let tls = try await Task.detached { try settings.tlsConfigurations() }.value
                let origins = Set(settings.origins)
                if systemCapture {
                    let session = try SystemCapture(origins: origins, tls: tls, capturePreviews: settings.previews,
                                                    capturesPublicTraffic: true, warpPort: selectedWarpPort())
                    self.origins = settings.origins
                    activateMacCapture(session)
                } else {
                    proxy = try await Task.detached {
                        try DevelopmentProxy(origins: origins, tls: tls, capturePreviews: settings.previews)
                    }.value
                }
                self.origins = settings.origins
                workspace = .inspector
                if let origin = origins.first {
                    draft = RequestDraft(ProxyRequest(method: "GET", url: origin.description + "/"))
                    script = ProxyScript.example.replacingOccurrences(of: "http://127.0.0.1:8080", with: origin.description)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func stop() {
        guard let proxy else { return }
        if let scenario = proxy.finishMobileScenario() {
            mobileScenarios.insert(scenario, at: 0)
            if mobileScenarios.count > 16 { mobileScenarios.removeLast() }
        }
        mobileScenarioName = nil
        if systemCaptureActive {
            do {
                try MacCaptureLifecycle.restore()
            } catch {
                restoringSystemCapture = MacCaptureLifecycle.session?.stopping == true
                self.error = error.localizedDescription
                return
            }
            systemCaptureActive = false
            inspectionOrigins = []
            showInspectionDetails = false
            restoringSystemCapture = false
            captureNetworkChanged = false
            needsRecovery = false
        }
        self.proxy = nil
        mobileConnectivity = .direct
        working = true
        records = []
        selection.removeAll()
        batchReplay = []
        breakpoint = nil
        pausedRequests = []
        responseBreakpoint = nil
        pausedResponses = []
        editingResponse = nil
        editingPausedRequest = nil
        rules = []
        scriptRules = []
        draft = RequestDraft()
        sending = false
        error = nil
        message = nil
        Task {
            await Task.detached { proxy.stop() }.value
            working = false
        }
    }

    private func recover() {
        do {
            try SystemCapture.recover()
            needsRecovery = false
            error = nil
            message = "macOS proxy settings restored."
        } catch { self.error = error.localizedDescription }
    }

    private func exportTraffic(_ exchanges: [ProxyExchange]) {
        let panel = NSSavePanel()
        panel.title = "Export visible traffic"
        panel.message = "Includes origins, paths, statuses, sizes and times. Query strings, headers and bodies are excluded."
        panel.nameFieldStringValue = "Network-Lab.har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har", conformingTo: .json) ?? .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CaptureExport.har(exchanges).write(to: url, options: .atomic)
            error = nil
            message = "Exported \(exchanges.count) exchanges."
        } catch { self.error = error.localizedDescription }
    }

    private func send() {
        guard let proxy else { return }
        do {
            let request = try draft.request()
            sending = true
            error = nil
            message = nil
            Task {
                defer { if self.proxy === proxy { sending = false } }
                do {
                    let result = try await Task.detached { try proxy.replay(request) }.value
                    guard self.proxy === proxy else { return }
                    records = proxy.exchanges
                    if !records.contains(where: { $0.id == result.id }) {
                        message = "Request returned HTTP \(result.status)."
                    } else if trafficFilter.apply(to: [result]).isEmpty {
                        message = "Request returned HTTP \(result.status). The current filters hide its exchange."
                    } else {
                        selection = [result.id]
                    }
                } catch {
                    if self.proxy === proxy { self.error = error.localizedDescription }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func replayBatch() {
        guard let proxy, !sending, !batchReplay.isEmpty else { return }
        let requests = batchReplay
        batchReplay = []
        sending = true
        error = nil
        message = nil
        Task {
            defer { if self.proxy === proxy { sending = false } }
            var completed = 0
            var httpErrors = 0
            for request in requests {
                guard self.proxy === proxy else { return }
                do {
                    let result = try await Task.detached { try proxy.replay(request) }.value
                    completed += 1
                    if result.status >= 400 { httpErrors += 1 }
                } catch {
                    if self.proxy === proxy {
                        self.error = "Replayed \(completed) of \(requests.count) requests. \(error.localizedDescription)"
                    }
                    return
                }
            }
            guard self.proxy === proxy else { return }
            message = "Replayed \(completed) requests. \(httpErrors) returned HTTP errors."
        }
    }

    private func copyCommand() {
        guard let proxy, let origin = origins.first else { return }
        let target = origin.description + "/"
        let trust = origin.scheme == "https" ? " --cacert '/path/to/client-ca.pem'" : ""
        let command = "curl --noproxy '' --proxy http://127.0.0.1:\(proxy.port) "
            + "--proxy-user '\(DevelopmentProxy.username):\(proxy.password)'\(trust) '\(target)'"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        message = "Copied a curl command with this session’s proxy password."
        error = nil
    }
}

struct RequestDraft {
    static let methods = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    var method = "GET"
    var url = ""
    var headers = ""
    var body = ""

    init() {}

    init(_ request: ProxyRequest) {
        method = request.method
        url = request.url
        headers = request.headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        body = String(decoding: request.body, as: UTF8.self)
    }

    func request() throws -> ProxyRequest {
        let parsed = try headers.split(whereSeparator: \.isNewline).map { line in
            guard let colon = line.firstIndex(of: ":") else { throw ProxyError.invalidRequest }
            return ProxyHeader(name: String(line[..<colon]),
                               value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return ProxyRequest(method: method, url: url, headers: parsed, body: Data(body.utf8))
    }
}

func editor(text: Binding<String>) -> some View {
    TextEditor(text: text)
        .font(LabStyle.code)
        .autocorrectionDisabled()
        .scrollContentBackground(.hidden)
        .padding(5)
        .background(LabStyle.panel, in: RoundedRectangle(cornerRadius: LabStyle.radius))
        .overlay {
            RoundedRectangle(cornerRadius: LabStyle.radius).strokeBorder(LabStyle.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
}
