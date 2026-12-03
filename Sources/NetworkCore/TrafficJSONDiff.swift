#if os(macOS)
import CoreFoundation
import Foundation

public enum TrafficJSONDiff {
    public struct Change: Identifiable, Equatable, Sendable {
        public enum Kind: String, Sendable { case added = "Added", removed = "Removed", changed = "Changed" }
        public let path: String
        public let kind: Kind
        public var id: String { path }
    }

    /// Returns JSON pointer paths only. Neither values nor an executable rendering leave the parser.
    public static func compare(_ before: String, _ after: String, ignoring paths: Set<String> = []) -> [Change]? {
        let fragments: JSONSerialization.ReadingOptions = [.fragmentsAllowed]
        guard TrafficBodyPreview.formattedJSON(before) != nil, TrafficBodyPreview.formattedJSON(after) != nil,
              supportsNumericComparison(before), supportsNumericComparison(after),
              let left = try? JSONSerialization.jsonObject(with: Data(before.utf8), options: fragments),
              let right = try? JSONSerialization.jsonObject(with: Data(after.utf8), options: fragments) else { return nil }

        var changes: [Change] = []
        func visit(_ left: Any?, _ right: Any?, at path: String) {
            guard !paths.contains(path) else { return }
            if let left = left as? [String: Any], let right = right as? [String: Any] {
                for key in Set(left.keys).union(right.keys).sorted() {
                    let escaped = key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                    visit(left[key], right[key], at: path + "/" + escaped)
                }
            } else if let left = left as? [Any], let right = right as? [Any] {
                for index in 0..<max(left.count, right.count) {
                    visit(left.indices.contains(index) ? left[index] : nil,
                          right.indices.contains(index) ? right[index] : nil, at: path + "/\(index)")
                }
            } else if left == nil {
                changes.append(Change(path: path, kind: .added))
            } else if right == nil {
                changes.append(Change(path: path, kind: .removed))
            } else if !equalScalar(left, right) {
                changes.append(Change(path: path, kind: .changed))
            }
        }
        visit(left, right, at: "")
        return changes
    }

    private static let jsonScalar = try? NSRegularExpression(
        pattern: #""(?:[^"\\]|\\.)*"|-?[0-9]+(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?"#)

    /// Fall back to the original text for numbers which may lose precision through Foundation.
    private static func supportsNumericComparison(_ text: String) -> Bool {
        guard let jsonScalar else { return false }
        let content = text as NSString
        return jsonScalar.matches(in: text, range: NSRange(location: 0, length: content.length)).allSatisfy { match in
            guard content.character(at: match.range.location) != 34 else { return true }
            let parts = content.substring(with: match.range).split { $0 == "e" || $0 == "E" }
            let digits = parts[0].filter { $0.isASCII && $0.isNumber }
            let significant = digits.drop { $0 == "0" }.count
            guard significant <= 15, digits.count <= 64 else { return false }
            if parts.count == 2, let exponent = Int(parts[1]) { return (-225...225).contains(exponent) }
            return parts.count == 1
        }
    }

    private static func equalScalar(_ before: Any?, _ after: Any?) -> Bool {
        if let before = before as? NSNumber, let after = after as? NSNumber {
            let firstIsBool = CFGetTypeID(before) == CFBooleanGetTypeID()
            let secondIsBool = CFGetTypeID(after) == CFBooleanGetTypeID()
            return firstIsBool == secondIsBool && before.compare(after) == .orderedSame
        }
        if let before = before as? String, let after = after as? String { return before == after }
        return before is NSNull && after is NSNull
    }
}
#endif
