import Foundation
import NetworkCore
import SwiftUI

struct SetupSettings: Sendable {
    struct Certificate: Sendable {
        var path = ""
        var password = ""
        var upstreamCA = ""

        func tlsConfiguration() throws -> ProxyTLSConfiguration {
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath).resolvingSymlinksInPath()
            let resource = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard resource.isRegularFile == true, let size = resource.fileSize, (1...131_072).contains(size) else {
                throw CertificateDiagnostics.DiagnosticError.invalidIdentity
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: 131_073) ?? Data()
            return ProxyTLSConfiguration(identity: bytes, password: password,
                upstreamCAFile: upstreamCA.isEmpty ? nil : NSString(string: upstreamCA).expandingTildeInPath)
        }
    }

    let origins: [ProxyOrigin]
    let certificates: [ProxyOrigin: Certificate]
    let previews: Bool

    func tlsConfigurations() throws -> [ProxyOrigin: ProxyTLSConfiguration] {
        try certificates.mapValues { try $0.tlsConfiguration() }
    }
}

struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var certificates: [ProxyOrigin: SetupSettings.Certificate] = [:]
    @State private var previews = false
    @State private var error: String?
    let systemCapture: Bool
    let start: (SetupSettings) -> Void

    init(systemCapture: Bool, start: @escaping (SetupSettings) -> Void) {
        self.systemCapture = systemCapture
        self.start = start
        _text = State(initialValue: systemCapture ? "" : "http://127.0.0.1:8080")
    }

    private var lines: [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var httpsOrigins: [ProxyOrigin] {
        Array(Set(lines.compactMap { try? ProxyOrigin($0) }.filter { $0.scheme == "https" }))
            .sorted { $0.description < $1.description }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabPageTitle(systemCapture ? "Configure HTTPS inspection" : "Configure proxy")
            if systemCapture {
                Text("Add the development origins you want to inspect. Network Lab also records public web traffic in this session.")
                    .foregroundStyle(.secondary)
            }
            Text("Allowed origins · one URL per line").font(.headline)
            editor(text: $text).frame(height: 95)
            if !httpsOrigins.isEmpty {
                if systemCapture {
                    Text("For HTTPS, select a leaf identity signed by a test CA your browser already trusts.")
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(httpsOrigins, id: \.self) { origin in
                            let certificate = Binding(get: { certificates[origin] ?? .init() },
                                set: { certificates[origin] = $0 })
                            TLSCertificateFields(origin: origin, certificate: certificate)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
            Toggle("Capture text body previews in memory", isOn: $previews)
            if previews {
                Text("Body previews can contain sensitive data. Use this option with test traffic.")
                    .foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(systemCapture ? "Start capture" : "Start proxy") {
                    do {
                        let origins = try lines.map(ProxyOrigin.init)
                        guard (1...32).contains(origins.count) else {
                            throw ProxyError.invalidRule("Enter between 1 and 32 origins.")
                        }
                        var tls: [ProxyOrigin: SetupSettings.Certificate] = [:]
                        for origin in httpsOrigins {
                            guard let certificate = certificates[origin], !certificate.path.isEmpty else {
                                throw ProxyError.invalidTLSIdentity
                            }
                            tls[origin] = certificate
                        }
                        start(SetupSettings(origins: origins, certificates: tls, previews: previews))
                    } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}

private struct TLSCertificateFields: View {
    let origin: ProxyOrigin
    @Binding var certificate: SetupSettings.Certificate
    @State private var diagnosis: CertificateDiagnostics?
    @State private var error: String?
    @State private var check: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(origin.description).font(.headline)
            TextField("PKCS#12 leaf identity path", text: $certificate.path)
            SecureField("PKCS#12 password", text: $certificate.password)
            TextField("Upstream CA PEM path (optional)", text: $certificate.upstreamCA)
            HStack {
                Button("Check leaf identity", action: diagnose)
                    .disabled(certificate.path.isEmpty || check != nil)
                if check != nil { ProgressView().controlSize(.small) }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            if let diagnosis { result(diagnosis) }
        }
        .onChange(of: certificate.path) { reset() }
        .onChange(of: certificate.password) { reset() }
        .onDisappear(perform: reset)
    }

    private func result(_ diagnosis: CertificateDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("SHA-256 fingerprint").font(.caption).foregroundStyle(.secondary)
            Text(diagnosis.sha256Fingerprint)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            switch diagnosis.hostMatch {
            case .matches: Label("Hostname matches \(origin.host).", systemImage: "checkmark.circle")
            case .mismatch:
                Label("Select a leaf certificate for \(origin.host).", systemImage: "xmark.circle")
                    .foregroundStyle(.red)
            case .inconclusive:
                Label("macOS could not verify the hostname. Check the leaf identity.", systemImage: "exclamationmark.triangle")
            }
            switch diagnosis.systemTrust {
            case .trusted: Label("Trusted by macOS for this host.", systemImage: "checkmark.shield")
            case .rejected(let reason):
                Label(reason, systemImage: "exclamationmark.shield").foregroundStyle(.red)
            }
            Text("This offline check uses local macOS trust for the certificate presented to clients. Browsers can apply additional requirements.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func diagnose() {
        reset()
        let input = certificate
        let origin = origin
        check = Task {
            let result = await Task.detached {
                Result { try CertificateDiagnostics.inspect(input.tlsConfiguration(), for: origin) }
            }.value
            guard !Task.isCancelled, input.path == certificate.path, input.password == certificate.password else { return }
            check = nil
            switch result {
            case .success(let value): diagnosis = value
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func reset() {
        check?.cancel()
        check = nil
        diagnosis = nil
        error = nil
    }
}

struct RuleView: View {
    private enum Action: String, CaseIterable {
        case requestHeader = "Set request header"
        case requestPath = "Rewrite request path"
        case mapRemote = "Map Remote"
        case requestBody = "Replace request body"
        case responseHeader = "Set response header"
        case responseBody = "Replace response body"
        case responseStatus = "Set response status"
        case block = "Block request"
        case mock = "Mock response"

        var usesHeader: Bool { self == .requestHeader || self == .responseHeader }
    }

    let origins: [ProxyOrigin]
    let rules: [ProxyRule]
    let add: (ProxyRule) -> Void
    let remove: (Int) -> Void
    let move: (Int, Int) -> Void
    let export: () -> Void
    @State private var origin: ProxyOrigin?
    @State private var method = "GET"
    @State private var path = "/echo"
    @State private var action = Action.responseHeader
    @State private var name = "x-network-lab"
    @State private var value = ""
    @State private var status = 200
    @State private var mockType = MockContentType.text
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabPageTitle("Rules", detail: "Match an origin, path and method to change live traffic.")
            HStack {
                Picker("Origin", selection: $origin) {
                    ForEach(origins, id: \.self) { Text($0.description).tag(Optional($0)) }
                }
                Picker("Method", selection: $method) {
                    ForEach(["Any", "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"], id: \.self) {
                        Text($0).tag($0)
                    }
                }
                TextField("Exact path", text: $path)
            }
            HStack {
                Picker("Action", selection: $action) {
                    ForEach(Action.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if action.usesHeader { TextField("Header name", text: $name) }
                if action == .mock || action == .responseStatus {
                    TextField("Status", value: $status, format: .number.grouping(.never)).frame(width: 80)
                }
            }
            switch action {
            case .requestPath: TextField("New path on the same origin", text: $value)
            case .mapRemote: TextField("URL on a configured origin", text: $value)
            case .block, .responseStatus: EmptyView()
            case .mock:
                HStack {
                    Picker("Content type", selection: $mockType) {
                        Text("Text").tag(MockContentType.text)
                        Text("JSON").tag(MockContentType.json)
                    }
                    Button("Map Local…", action: loadMockFile)
                }
                editor(text: $value).frame(height: 75)
            default:
                Text(action.usesHeader ? "Header value" : action == .requestBody ? "Request body" : "Response body").font(.caption)
                editor(text: $value).frame(height: 75)
            }
            HStack {
                Button("Add rule", action: addRule).disabled(origin == nil)
                Button("Export rules…", action: export).disabled(rules.isEmpty)
            }
            if let error { Text(error).foregroundStyle(.red) }
            List {
                ForEach(rules.indices, id: \.self) { index in
                    HStack {
                        Text(rules[index].summary)
                        Spacer()
                        Button { move(index, index - 1) } label: { Image(systemName: "chevron.up") }
                            .help("Move rule up").disabled(index == rules.startIndex)
                        Button { move(index, index + 1) } label: { Image(systemName: "chevron.down") }
                            .help("Move rule down").disabled(index + 1 == rules.endIndex)
                        Button("Remove") { remove(index) }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .onAppear { if !origins.contains(where: { $0 == origin }) { origin = origins.first } }
    }

    private func addRule() {
        guard let origin else { return }
        let effect: ProxyRule.Action
        switch action {
        case .requestHeader: effect = .requestHeader(.init(name: name, value: value))
        case .requestPath: effect = .requestPath(value)
        case .mapRemote: effect = .mapRemote(value)
        case .requestBody: effect = .requestBody(value)
        case .responseHeader: effect = .responseHeader(.init(name: name, value: value))
        case .responseBody: effect = .responseBody(value)
        case .responseStatus: effect = .responseStatus(status)
        case .block: effect = .block
        case .mock: effect = .mock(status: status, body: value, contentType: mockType)
        }
        do {
            let rule = try ProxyRule(origin: origin, method: method == "Any" ? nil : method, path: path, action: effect)
            add(rule)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func loadMockFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .json]
        panel.canChooseDirectories = false
        panel.message = "The file contents will be copied into the mock."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 65_537) ?? Data()
            guard data.count <= 65_536 else { throw ProxyError.tooLarge }
            guard let body = String(data: data, encoding: .utf8) else {
                throw ProxyError.invalidRule("Select a UTF-8 text or JSON file.")
            }
            value = body
            mockType = url.pathExtension.lowercased() == "json" ? .json : .text
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
