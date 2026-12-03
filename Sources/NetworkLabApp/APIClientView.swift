import AppKit
import Foundation
import NetworkCore
import SwiftUI

struct APIClientSetup: Identifiable {
    let id = UUID()
    var request: ProxyRequest?
    var omittedQuery = false
}

struct APIClientView: View {
    private enum Mode: String, CaseIterable {
        case rest = "REST"
        case graphQL = "GraphQL"
    }

    private enum Auth: String, CaseIterable {
        case none = "None"
        case basic = "Basic"
        case bearer = "Bearer"
    }

    @Environment(\.dismiss) private var dismiss
    @Binding private var environments: [APIEnvironment]
    @State private var draft: RequestDraft
    @State private var environmentID: UUID?
    @State private var environmentEditor: APIEnvironmentEditorSetup?
    @State private var mode = Mode.rest
    @State private var auth = Auth.none
    @State private var username = ""
    @State private var secret = ""
    @State private var query = ""
    @State private var variables = ""
    @State private var operation = ""
    @State private var response: APIClientResponse?
    @State private var productionRequest: PendingSend?
    @State private var confirmProduction = false
    @State private var running = false
    @State private var error: String?
    private let omittedQuery: Bool

    private struct PendingSend {
        let request: ProxyRequest
        let authentication: APIAuthentication
    }

    init(setup: APIClientSetup, environments: Binding<[APIEnvironment]>) {
        _environments = environments
        _draft = State(initialValue: setup.request.map(RequestDraft.init) ?? RequestDraft())
        omittedQuery = setup.omittedQuery
    }

    private var selectedEnvironment: APIEnvironment? {
        environments.first { $0.id == environmentID }
    }

    private var isProduction: Bool {
        guard let name = selectedEnvironment?.name.lowercased() else { return false }
        return ["production", "prod"].contains(name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LabPageTitle("API Client")
                Spacer()
                Button("Done") { dismiss() }
            }
            HStack {
                Picker("Protocol", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
                Spacer()
                Button("Save collection…", action: saveCollection).disabled(running || draft.url.isEmpty)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(running || draft.url.isEmpty)
            }
            HStack {
                Picker("Environment", selection: $environmentID) {
                    Text("None").tag(nil as UUID?)
                    ForEach(environments) { environment in
                        Text(environment.name).tag(Optional(environment.id))
                    }
                }
                .fixedSize()
                Button("New…") { environmentEditor = APIEnvironmentEditorSetup() }
                    .disabled(environments.count >= 32)
                if let selectedEnvironment {
                    Button("Edit…") { environmentEditor = APIEnvironmentEditorSetup(environment: selectedEnvironment) }
                    Text(verbatim: selectedEnvironment.origin.description)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                if isProduction { LabStatusBadge(title: "Production", icon: "exclamationmark.triangle", color: .orange) }
                Spacer()
            }
            .disabled(running)
            HStack {
                if mode == .rest {
                    Picker("Method", selection: $draft.method) {
                        ForEach(RequestDraft.methods, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                } else {
                    Text("POST").font(.system(.body, design: .monospaced))
                }
                TextField("Request URL", text: $draft.url)
                    .textFieldStyle(.roundedBorder)
            }
            if omittedQuery {
                Text("This capture omitted query values. Add any parameters you need before sending.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Picker("Auth", selection: $auth) {
                    ForEach(Auth.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                if auth == .basic { TextField("Username", text: $username) }
                if auth != .none { SecureField(auth == .basic ? "Password" : "Token", text: $secret) }
            }
            HSplitView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Headers").font(.headline)
                    editor(text: $draft.headers).frame(minHeight: 65)
                    if mode == .rest {
                        Text("Request body").font(.headline)
                        editor(text: $draft.body).frame(minHeight: 95)
                    } else {
                        Text("GraphQL operation").font(.headline)
                        editor(text: $query).frame(minHeight: 80)
                        TextField("Operation name (optional)", text: $operation)
                        Text("Variables (JSON)").font(.headline)
                        editor(text: $variables).frame(minHeight: 55)
                    }
                }
                .frame(minWidth: 310)
                ScrollView {
                    if running {
                        ProgressView("Sending…")
                    } else if let error {
                        Text(error).foregroundStyle(.red)
                    } else if let response {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("HTTP \(response.status) · \(response.elapsedMilliseconds) ms").font(.headline)
                            Text(verbatim: response.headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n"))
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            InspectorBodyPreview(title: "Response body · \(response.body.count) bytes", text: preview(response.body))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("Send a request to inspect its response.").foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 8)
                .frame(minWidth: 310)
            }
        }
        .padding(22)
        .frame(minWidth: 750, minHeight: 555)
        .confirmationDialog("Send to production?", isPresented: $confirmProduction, titleVisibility: .visible) {
            Button("Send request", role: .destructive) {
                if let productionRequest { execute(productionRequest) }
                productionRequest = nil
            }
            Button("Cancel", role: .cancel) { productionRequest = nil }
        } message: {
            Text("This request may change data in the selected production environment.")
        }
        .onChange(of: confirmProduction) { _, visible in
            if !visible { productionRequest = nil }
        }
        .sheet(item: $environmentEditor) { setup in
            APIEnvironmentEditor(setup: setup, save: saveEnvironment, remove: removeEnvironment)
        }
        .onChange(of: auth) { clearCredentials() }
        .onChange(of: environmentID) {
            clearCredentials()
            response = nil
            error = nil
        }
        .onChange(of: draft.url) { old, new in
            if authority(of: old) != authority(of: new) { clearCredentials() }
        }
    }

    private func saveEnvironment(_ environment: APIEnvironment) throws {
        guard !environments.contains(where: {
            $0.id != environment.id && $0.name.compare(environment.name, options: .caseInsensitive) == .orderedSame
        }) else { throw ProxyError.invalidRule("An environment already uses this name.") }

        if let index = environments.firstIndex(where: { $0.id == environment.id }) {
            if environments[index].origin != environment.origin { clearCredentials() }
            environments[index] = environment
        } else {
            environments.append(environment)
        }
        environmentID = environment.id
        response = nil
        error = nil
    }

    private func removeEnvironment(_ id: UUID) {
        environments.removeAll { $0.id == id }
        environmentID = nil
    }

    private func clearCredentials() {
        username = ""
        secret = ""
    }

    private func authority(of address: String) -> String? {
        let resolved: String
        if let selectedEnvironment {
            guard let url = try? selectedEnvironment.resolveURL(address) else { return nil }
            resolved = url
        } else {
            resolved = address
        }
        guard let components = URLComponents(string: resolved),
              let scheme = components.scheme?.lowercased(), let host = components.host?.lowercased() else {
            return nil
        }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    private func preview(_ body: Data) -> String {
        let prefix = body.prefix(32_768)
        guard !prefix.contains(0), let text = String(data: prefix, encoding: .utf8) else {
            return "Text preview unavailable."
        }
        if prefix.count < body.count { return text + "\n[preview truncated]" }
        return text
    }

    private func preparedRequest() throws -> ProxyRequest {
        var input = try draft.request()
        if mode == .graphQL {
            input.method = "POST"
            input.body = Data()
        }
        let environment = selectedEnvironment
        if let environment { input = try environment.resolve(input) }
        guard mode == .graphQL else { return input }
        return try StandaloneAPIClient.graphQL(url: input.url, headers: input.headers, query: query,
            variables: environment?.resolveBody(variables) ?? variables, operation: operation)
    }

    private func saveCollection() {
        do {
            let request = try preparedRequest()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "network-lab-collection.json"
            panel.message = "The collection includes the endpoint path and standard content headers. Query values and authentication are omitted."
            let includeBody = NSButton(checkboxWithTitle: "Include the request body after reviewing it for secrets",
                                       target: nil, action: nil)
            includeBody.sizeToFit()
            if !request.body.isEmpty { panel.accessoryView = includeBody }
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let collection = try APICollection.single(from: request, expectedStatus: response?.status ?? 200,
                                                       includeBody: includeBody.state == .on)
            try collection.export().write(to: url, options: .atomic)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func send() {
        do {
            let request = try preparedRequest()
            let authentication: APIAuthentication
            switch auth {
            case .none: authentication = .none
            case .basic: authentication = .basic(username: username, password: secret)
            case .bearer: authentication = .bearer(secret)
            }
            let pending = PendingSend(request: request, authentication: authentication)
            if isProduction && ["POST", "PUT", "PATCH", "DELETE"].contains(request.method) {
                productionRequest = pending
                confirmProduction = true
            } else {
                execute(pending)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func execute(_ input: PendingSend) {
        let request = input.request
        let authentication = input.authentication
        error = nil
        response = nil
        running = true
        Task {
            defer { running = false }
            do {
                response = try await Task.detached {
                    try StandaloneAPIClient.execute(request, authentication: authentication)
                }.value
            } catch { self.error = error.localizedDescription }
        }
    }
}
