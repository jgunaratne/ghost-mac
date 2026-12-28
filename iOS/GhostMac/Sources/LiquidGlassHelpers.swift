import GhostMacShared
import SwiftUI

extension View {
    /// High-contrast control styling that stays legible over any content, including live video.
    /// Without a fill: black on near-white in Light Mode, white on near-black in Dark Mode.
    /// With a fill (use the solid GhostMacTheme fills): white on that color.
    func ghostSolidControl<S: InsettableShape>(in shape: S, fill: Color? = nil) -> some View {
        self
            .foregroundStyle(fill == nil ? Color.primary : Color.white)
            .background(fill ?? Color(.systemBackground).opacity(0.88), in: shape)
            .overlay(shape.strokeBorder(fill == nil ? Color.primary.opacity(0.25) : Color.white.opacity(0.3), lineWidth: 1))
            .contentShape(shape)
    }

    @ViewBuilder
    func ghostGlassCapsule(interactive: Bool = true, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(interactive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: .capsule)
            } else {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 0.75))
        }
    }

    @ViewBuilder
    func ghostGlassCard(cornerRadius: CGFloat = 18, interactive: Bool = false, tint: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(interactive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: shape)
            } else {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.75))
        }
    }

    @ViewBuilder
    func ghostGlassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                self.glassEffect(interactive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: .circle)
            } else {
                self.glassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.75))
        }
    }
}

struct GhostGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}
