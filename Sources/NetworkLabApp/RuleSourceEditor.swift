import AppKit
import NetworkCore
import SwiftUI

struct RuleSourceEditor: NSViewRepresentable {
    @Binding var source: String

    func makeCoordinator() -> Coordinator { Coordinator(source: $source) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let text = ShortcutTextView(frame: scroll.contentView.bounds)
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        text.drawsBackground = false
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.setAccessibilityLabel("Declarative JSON rules")
        text.delegate = context.coordinator
        scroll.documentView = text
        context.coordinator.update(text, source: source)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.source = $source
        if let text = scroll.documentView as? NSTextView, text.string != source {
            context.coordinator.update(text, source: source)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var source: Binding<String>
        private var updating = false
        private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        private let token = try? NSRegularExpression(
            pattern: #""(?:[^"\\]|\\.)*"|-?\b[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\b|\b(?:true|false|null)\b"#)
        private let fields = ["origin", "path", "action", "method", "country", "value", "status", "header",
                              "contentType", "delayMilliseconds", "requestHeader", "requestPath", "requestBody",
                              "responseHeader", "responseBody", "responseStatus", "mock", "block", "mapRemote"]

        init(source: Binding<String>) { self.source = source }

        func update(_ text: NSTextView, source: String) {
            updating = true
            let previous = text.selectedRange()
            text.string = source
            if NSMaxRange(previous) <= (source as NSString).length { text.setSelectedRange(previous) }
            recolor(text)
            updating = false
        }

        func textDidChange(_ notification: Notification) {
            guard !updating, let text = notification.object as? NSTextView else { return }
            source.wrappedValue = text.string
            recolor(text)
        }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange range: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let text = textView.string as NSString
            guard NSMaxRange(range) <= text.length else { return [] }
            let prefix = text.substring(with: range).lowercased()
            return fields.filter { $0.lowercased().hasPrefix(prefix) && $0.lowercased() != prefix }
        }

        private func recolor(_ text: NSTextView) {
            guard let storage = text.textStorage, let layout = text.layoutManager else { return }
            let string = storage.string as NSString
            let range = NSRange(location: 0, length: string.length)
            let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            text.typingAttributes = base
            storage.beginEditing()
            defer { storage.endEditing() }
            storage.setAttributes(base, range: range)
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            guard string.length <= ProxyScript.byteLimit, let token else { return }
            token.enumerateMatches(in: storage.string, range: range) { match, _, _ in
                guard let match else { return }
                let span = match.range
                let color: NSColor
                if string.character(at: span.location) == 34 {
                    var index = NSMaxRange(span)
                    while index < string.length, [9, 10, 13, 32].contains(string.character(at: index)) { index += 1 }
                    color = index < string.length && string.character(at: index) == 58 ? .systemIndigo : .systemTeal
                } else {
                    color = .systemPurple
                }
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span)
            }
        }
    }

    final class ShortcutTextView: NSTextView {
        override func keyDown(with event: NSEvent) {
            if event.charactersIgnoringModifiers == " ", event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control {
                complete(nil)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}
