import AppKit
import SwiftUI

enum LabAppearance: String, CaseIterable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

enum LabDensity: String, CaseIterable {
    case comfortable = "Comfortable"
    case compact = "Compact"

    var inset: CGFloat { self == .compact ? 14 : 22 }
    var spacing: CGFloat { self == .compact ? 8 : 13 }
    var tableSize: ControlSize { self == .compact ? .small : .regular }
}

enum LabStyle {
    static let radius: CGFloat = 10
    static let code = Font.system(.callout, design: .monospaced)
    static let muted = Color.secondary
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.61, green: 0.70, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.24, green: 0.32, blue: 0.75, alpha: 1)
    })
    static let sidebar = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1)
            : NSColor(srgbRed: 0.94, green: 0.95, blue: 0.98, alpha: 1)
    })
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor)

    static func statusColor(_ status: Int) -> Color {
        switch status {
        case 200...299: .primary
        case 400...499: .orange
        case 500...599: .pink
        default: .secondary
        }
    }
}

struct LabStatusBadge: View {
    let title: String
    let icon: String
    let color: Color

    var body: some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.10), in: Capsule())
            .lineLimit(1)
    }
}

struct LabPageTitle: View {
    let title: String
    let detail: String?

    init(_ title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 25, weight: .semibold)).tracking(-0.65)
                .accessibilityAddTraits(.isHeader)
            if let detail { Text(detail).font(.callout).foregroundStyle(LabStyle.muted) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LabNotice: View {
    let text: String
    let icon: String
    let color: Color

    var body: some View {
        Label(text, systemImage: icon)
            .font(.callout)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: LabStyle.radius))
            .accessibilityElement(children: .combine)
    }
}
