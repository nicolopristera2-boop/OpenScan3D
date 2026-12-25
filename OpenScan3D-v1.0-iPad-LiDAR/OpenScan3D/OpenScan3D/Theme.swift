import SwiftUI

enum Theme {
    static let background = Color(red: 0.055, green: 0.063, blue: 0.071)   // #0E1012
    static let surface = Color(red: 0.090, green: 0.102, blue: 0.118)      // #171A1E
    static let elevated = Color(red: 0.125, green: 0.141, blue: 0.165)     // #20242A
    static let hairline = Color.white.opacity(0.09)
    static let textPrimary = Color(red: 0.949, green: 0.957, blue: 0.969)  // #F2F4F7
    static let textSecondary = Color(red: 0.557, green: 0.588, blue: 0.643)// #8E96A4
    static let accent = Color(red: 0.231, green: 0.510, blue: 0.965)       // #3B82F6
    static let success = Color(red: 0.204, green: 0.780, blue: 0.349)
    static let warning = Color(red: 0.961, green: 0.620, blue: 0.043)      // #F59E0B
    static let danger = Color(red: 0.937, green: 0.267, blue: 0.267)       // #EF4444

    static let uiBackground = UIColor(red: 0.055, green: 0.063, blue: 0.071, alpha: 1)
}

extension View {
    func studioPanel(cornerRadius: CGFloat = 16, padding: CGFloat = 16) -> some View {
        self
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Theme.surface.opacity(0.92))
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 1)
            )
    }
}

struct DockButton: View {
    let title: String
    let icon: String
    var active: Bool = false
    var primary: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(fillColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(active || primary ? Color.clear : Theme.hairline, lineWidth: 1)
                    )
                    .foregroundStyle(foregroundColor)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(disabled ? Theme.textSecondary.opacity(0.5) : Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.45 : 1)
        .disabled(disabled)
    }

    private var fillColor: Color {
        if primary { return Theme.accent }
        if active { return Color.white.opacity(0.18) }
        return Color.white.opacity(0.06)
    }

    private var foregroundColor: Color {
        if primary || active { return .white }
        return Theme.textPrimary
    }
}

func sanitizedFileName(_ s: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
    let mapped = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
    let trimmed = mapped.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? "Scansione" : trimmed
}
