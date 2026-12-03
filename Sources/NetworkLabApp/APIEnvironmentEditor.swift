import Foundation
import NetworkCore
import SwiftUI

struct APIEnvironmentEditorSetup: Identifiable {
    let id = UUID()
    var environment: APIEnvironment?
}

struct APIEnvironmentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var origin: String
    @State private var variables: String
    @State private var error: String?
    private let environment: APIEnvironment?
    private let save: (APIEnvironment) throws -> Void
    private let remove: (UUID) -> Void

    init(setup: APIEnvironmentEditorSetup, save: @escaping (APIEnvironment) throws -> Void,
         remove: @escaping (UUID) -> Void) {
        let environment = setup.environment
        self.environment = environment
        self.save = save
        self.remove = remove
        _name = State(initialValue: environment?.name ?? "")
        _origin = State(initialValue: environment?.origin.description ?? "")
        _variables = State(initialValue: environment.map { existing in
            existing.variables.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        } ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabPageTitle(environment == nil ? "New environment" : "Edit environment")
            TextField("Name", text: $name)
            TextField("Origin", text: $origin, prompt: Text("https://api.example.com"))
            Text("Use {{baseURL}} for the origin. Requests must stay on that origin.")
                .foregroundStyle(.secondary)
            Text("Variables · one name=value per line").font(.subheadline)
            TextEditor(text: $variables)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 125)
                .border(.quaternary)
                .accessibilityLabel("Environment variables")
            Text("Environments last until the app quits. Enter credentials in Auth for each environment.")
                .foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if let environment {
                    Button("Remove", role: .destructive) {
                        remove(environment.id)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: submit).keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 490)
    }

    private func submit() {
        do {
            guard variables.utf8.count <= 270_000 else { throw ProxyError.tooLarge }
            var values: [String: String] = [:]
            for line in variables.split(whereSeparator: \.isNewline) {
                guard let separator = line.firstIndex(of: "=") else {
                    throw ProxyError.invalidRule("Enter each variable as name=value.")
                }
                let key = line[..<separator].trimmingCharacters(in: .whitespaces)
                guard values[key] == nil else {
                    throw ProxyError.invalidRule("Each variable name must be unique within the environment.")
                }
                values[key] = String(line[line.index(after: separator)...])
            }
            let environment = try APIEnvironment(id: environment?.id ?? UUID(), name: name,
                origin: ProxyOrigin(origin.trimmingCharacters(in: .whitespaces)), variables: values)
            try save(environment)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
