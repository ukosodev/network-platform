import AppKit
import NetworkCore
import SwiftUI

struct InspectorBodyPreview: View {
    private enum Format: String, CaseIterable { case formatted = "JSON", tree = "Tree", raw = "Raw" }

    let title: String
    let text: String
    @State private var format = Format.formatted
    @State private var search = ""
    @State private var showSearch = false

    var body: some View {
        let formatted = TrafficBodyPreview.formattedJSON(text)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                if formatted != nil {
                    Picker("Body format", selection: $format) {
                        ForEach(Format.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if format != .tree || formatted == nil {
                    Button { showSearch.toggle() } label: { Image(systemName: "magnifyingglass") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Find in payload")
                        .help("Find in payload")
                }
            }
            if showSearch && (format != .tree || formatted == nil) {
                TextField("Find in payload", text: $search).textFieldStyle(.roundedBorder)
            }
            if format == .tree, formatted != nil, let root = JSONPreviewNode.root(text) {
                JSONTreeRow(node: root)
            } else {
                Text(highlighted(format == .raw ? text : formatted ?? text))
                    .font(LabStyle.code).textSelection(.enabled)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LabStyle.panel, in: RoundedRectangle(cornerRadius: LabStyle.radius))
    }

    private func highlighted(_ source: String) -> AttributedString {
        let filter = showSearch ? search : ""
        guard !filter.isEmpty else { return AttributedString(source) }
        var result = AttributedString()
        var start = source.startIndex
        while let match = source.range(of: filter, options: [.caseInsensitive], range: start..<source.endIndex) {
            result += AttributedString(source[start..<match.lowerBound])
            var marked = AttributedString(source[match])
            marked.backgroundColor = LabStyle.accent.opacity(0.23)
            marked.font = LabStyle.code.bold()
            result += marked
            start = match.upperBound
        }
        result += AttributedString(source[start...])
        return result
    }
}

private struct JSONPreviewNode: Identifiable {
    let path: String
    let name: String
    let summary: String
    let children: [JSONPreviewNode]
    var id: String { path }

    static func root(_ source: String) -> Self? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(source.utf8), options: [.fragmentsAllowed]) else { return nil }
        return Self(name: "Root", path: "", value: value)
    }

    init(name: String, path: String, value: Any) {
        self.name = name
        self.path = path
        if let object = value as? [String: Any] {
            summary = "\(object.count) fields"
            children = object.sorted(by: { $0.key < $1.key }).map { key, item in
                let escaped = key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                return Self(name: key, path: path + "/" + escaped, value: item)
            }
        } else if let array = value as? [Any] {
            summary = "\(array.count) items"
            children = array.enumerated().map { index, item in
                Self(name: "[\(index)]", path: path + "/\(index)", value: item)
            }
        } else {
            let encoded = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            summary = encoded.map { String(decoding: $0, as: UTF8.self) } ?? "null"
            children = []
        }
    }
}

private struct JSONTreeRow: View {
    let node: JSONPreviewNode
    @State private var expanded = false

    var body: some View {
        Group {
            if node.children.isEmpty {
                label.padding(.leading, 14)
            } else {
                DisclosureGroup(isExpanded: $expanded) {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(node.children) { JSONTreeRow(node: $0) }
                    }
                } label: { label }
            }
        }
        .contextMenu {
            Button("Copy JSON pointer") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.path, forType: .string)
            }
        }
        .onAppear { if node.path.isEmpty { expanded = true } }
    }

    private var label: some View {
        HStack(spacing: 7) {
            Text(verbatim: node.name).font(LabStyle.code.weight(.semibold))
            Text(verbatim: node.summary).font(LabStyle.code).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .help(node.summary)
    }
}
