import SwiftUI

extension Color {
    static let greencordEmerald = Color(red: 0.16, green: 0.72, blue: 0.45)
}

struct AdaptiveGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 14

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
                )
        }
    }
}

struct AdaptiveGlassPillModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(.primary.opacity(0.1), lineWidth: 0.75))
        }
    }
}

extension View {
    func adaptiveGlassCard(cornerRadius: CGFloat = 14) -> some View {
        modifier(AdaptiveGlassCardModifier(cornerRadius: cornerRadius))
    }

    func adaptiveGlassPill() -> some View {
        modifier(AdaptiveGlassPillModifier())
    }
}
