import SwiftUI

struct LabCommand: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var keywords = ""
    var shortcut: String?
    let perform: () -> Void
}

struct LabCommandPalette: View {
    let commands: [LabCommand]
    let recent: [String]
    let perform: (LabCommand) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var selected = 0

    private var results: [LabCommand] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else {
            let recentCommands = recent.compactMap { id in commands.first { $0.id == id } }
            return recentCommands + commands.filter { !recent.contains($0.id) }
        }
        return commands.filter { command in
            let text = (command.title + " " + command.keywords).lowercased()
            return terms.allSatisfy { term in
                if text.contains(term) { return true }
                var remainder = text[...]
                for character in term {
                    guard let index = remainder.firstIndex(of: character) else { return false }
                    remainder = remainder[remainder.index(after: index)...]
                }
                return true
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(LabStyle.accent).accessibilityHidden(true)
                TextField("Search commands", text: $query).textFieldStyle(.plain)
                    .font(.title3)
                    .focused($searching)
                    .onChange(of: query) { selected = 0 }
                    .onSubmit { if results.indices.contains(selected) { perform(results[selected]) } }
                    .onMoveCommand { direction in
                        switch direction {
                        case .up: selected = max(0, selected - 1)
                        case .down: selected = min(max(0, results.count - 1), selected + 1)
                        default: break
                        }
                    }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(17)
            Divider()
            if results.isEmpty {
                ContentUnavailableView.search(text: query).padding()
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, command in
                                Button { perform(command) } label: {
                                    HStack {
                                        Label(command.title, systemImage: command.symbol)
                                        Spacer()
                                        if let shortcut = command.shortcut {
                                            Text(shortcut).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(index == selected ? LabStyle.accent.opacity(0.14) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: LabStyle.radius))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(index == selected ? .isSelected : [])
                                .id(command.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selected) { _, value in
                        if results.indices.contains(value) { reader.scrollTo(results[value].id) }
                    }
                }
            }
        }
        .frame(width: 520, height: 330)
        .background(LabStyle.panel)
        .onAppear { searching = true }
    }
}
