import NetworkCore
import SwiftUI

struct TrafficComparison: Identifiable {
    let id = UUID()
    let before: ProxyExchange
    let after: ProxyExchange
    var useBeforeRules = false
}

struct TrafficComparisonView: View {
    let comparison: TrafficComparison
    @Environment(\.dismiss) private var dismiss
    @State private var content = Content.response
    @State private var ignoredPaths = ""
    @State private var reveal = false

    private enum Content: String, CaseIterable { case request = "Request", response = "Response" }

    private var before: ProxyExchange { comparison.before }
    private var after: ProxyExchange { comparison.after }

    private func bodyPreview(_ exchange: ProxyExchange, beforeRules: Bool = false) -> String? {
        if beforeRules { return exchange.responseBeforeRulesPreview }
        return content == .request ? exchange.requestPreview : exchange.responsePreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                LabPageTitle("Compare traffic", detail: comparison.useBeforeRules ? "Response before and after rewrite" : "Two captured exchanges")
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !comparison.useBeforeRules {
                Picker("Content", selection: $content) {
                    ForEach(Content.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                HStack {
                    metric("Status", "\(before.status)", "\(after.status)")
                    metric("Latency", "\(before.elapsedMilliseconds) ms", "\(after.elapsedMilliseconds) ms")
                    metric("Body size", "\(size(before)) B", "\(size(after)) B")
                }
                .font(.subheadline)
            }
            bodyComparison
        }
        .padding(22)
        .tint(LabStyle.accent)
        .frame(minWidth: 700, minHeight: 470)
        .onChange(of: content) { reveal = false }
    }

    @ViewBuilder private var bodyComparison: some View {
        let previous = bodyPreview(before, beforeRules: comparison.useBeforeRules)
        let current = bodyPreview(after)
        if let previous, let current {
            HStack {
                TextField("Ignore JSON pointers, one per line", text: $ignoredPaths, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                    .disabled(reveal)
                Toggle("Show payloads", isOn: $reveal).toggleStyle(.switch).fixedSize()
            }
            if reveal {
                HSplitView {
                    payload(comparison.useBeforeRules ? "Before rules" : "Earlier capture", previous)
                    payload(comparison.useBeforeRules ? "After rules" : "Later capture", current)
                }
            } else {
                let ignored = Set(ignoredPaths.split(whereSeparator: \.isNewline).map(String.init))
                if let changes = TrafficJSONDiff.compare(previous, current, ignoring: ignored) {
                    if changes.isEmpty {
                        ContentUnavailableView("No JSON changes", systemImage: "equal.circle")
                    } else {
                        Table(changes) {
                            TableColumn("Change") { change in
                                Label(change.kind.rawValue, systemImage: symbol(change.kind))
                            }.width(min: 95, ideal: 110)
                            TableColumn("JSON pointer") { change in
                                Text(verbatim: change.path.isEmpty ? "(root)" : change.path)
                                    .font(LabStyle.code).textSelection(.enabled)
                            }
                        }
                        .tableStyle(.inset(alternatesRowBackgrounds: false))
                    }
                } else {
                    ContentUnavailableView(previous == current ? "Previews match" : "Text previews differ",
                        systemImage: previous == current ? "equal.circle" : "doc.text.magnifyingglass",
                        description: Text("Show payloads to inspect both text previews."))
                }
            }
        } else {
            ContentUnavailableView("Body comparison unavailable", systemImage: "eye.slash",
                description: Text("Both exchanges need a captured body preview."))
        }
        if !comparison.useBeforeRules { headerChanges }
    }

    private var headerChanges: some View {
        let left = Set(content == .request ? before.requestHeaderNames : before.responseHeaderNames)
        let right = Set(content == .request ? after.requestHeaderNames : after.responseHeaderNames)
        let added = right.subtracting(left).sorted()
        let removed = left.subtracting(right).sorted()
        return DisclosureGroup("Header names · \(added.count) added, \(removed.count) removed") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(added, id: \.self) { Label($0, systemImage: "plus.circle") }
                ForEach(removed, id: \.self) { Label($0, systemImage: "minus.circle") }
            }
            .font(LabStyle.code)
        }
    }

    private func metric(_ title: String, _ before: String, _ after: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(LabStyle.muted)
            Text(verbatim: "\(before) → \(after)").monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(LabStyle.panel, in: RoundedRectangle(cornerRadius: LabStyle.radius))
    }

    private func size(_ exchange: ProxyExchange) -> Int {
        content == .request ? exchange.requestBytes : exchange.responseBytes
    }

    private func payload(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ScrollView {
                Text(verbatim: TrafficBodyPreview.formattedJSON(text) ?? text)
                    .font(LabStyle.code).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(minWidth: 220)
    }

    private func symbol(_ kind: TrafficJSONDiff.Change.Kind) -> String {
        switch kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .changed: "arrow.trianglehead.clockwise"
        }
    }
}
