import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// WCAG 2.1 AA/AAA high-contrast color tokens for buttons, badges, and status indicators.
public enum GhostMacTheme {
    // MARK: - Solid Button / Badge Fills (for pure #FFFFFF white text on top)

    /// Deep accessible royal blue (#0052CC) — 6.82:1 contrast with white text (WCAG AA+).
    public static let primaryAction = Color(red: 0.0 / 255.0, green: 82.0 / 255.0, blue: 204.0 / 255.0)

    /// Deep accessible crimson (#A61B1B) — 7.52:1 contrast with white text (WCAG AAA).
    public static let destructive = Color(red: 166.0 / 255.0, green: 27.0 / 255.0, blue: 27.0 / 255.0)

    /// Deep accessible emerald (#15803D) — 5.02:1 contrast with white text (WCAG AA).
    public static let success = Color(red: 21.0 / 255.0, green: 128.0 / 255.0, blue: 61.0 / 255.0)

    /// Deep accessible amber (#B45309) — 5.02:1 contrast with white text (WCAG AA).
    public static let warning = Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0)

    /// Accessible slate (#475569) — 7.58:1 contrast with white text (WCAG AAA).
    public static let neutral = Color(red: 71.0 / 255.0, green: 85.0 / 255.0, blue: 105.0 / 255.0)

    // MARK: - Adaptive Foreground Icon / Text Colors (high contrast in both Light & Dark Mode)

    /// Adaptive accessible blue: #0052CC in Light Mode (6.3:1 on #F5F5F5), #60A5FA in Dark Mode (5.6:1 on #262626).
    public static let primaryForeground = adaptive(
        light: (0, 82, 204),
        dark: (96, 165, 250)
    )

    /// Adaptive accessible red: #A61B1B in Light Mode (6.9:1 on #F5F5F5), #F87171 in Dark Mode (5.3:1 on #262626).
    public static let destructiveForeground = adaptive(
        light: (166, 27, 27),
        dark: (248, 113, 113)
    )

    /// Adaptive accessible green: #15803D in Light Mode (4.6:1 on #F5F5F5), #4ADE80 in Dark Mode (8.6:1 on #262626).
    public static let successForeground = adaptive(
        light: (21, 128, 61),
        dark: (74, 222, 128)
    )

    /// Adaptive accessible amber: #B45309 in Light Mode (4.6:1 on #F5F5F5), #FBBF24 in Dark Mode (8.5:1 on #262626).
    public static let warningForeground = adaptive(
        light: (180, 83, 9),
        dark: (251, 191, 36)
    )

    /// Bright accessible emerald (#4ADE80) for indicators on dark HUD pills (12.1:1 on black).
    public static let liveDot = Color(red: 74.0 / 255.0, green: 222.0 / 255.0, blue: 128.0 / 255.0)

    private static func adaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        #if canImport(AppKit)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0 / 255.0, green: c.1 / 255.0, blue: c.2 / 255.0, alpha: 1.0)
        })
        #elseif canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0 / 255.0, green: c.1 / 255.0, blue: c.2 / 255.0, alpha: 1.0)
        })
        #else
        return Color(red: light.0 / 255.0, green: light.1 / 255.0, blue: light.2 / 255.0)
        #endif
    }
}

/// High-contrast solid prominent button style that preserves guaranteed WCAG AA/AAA contrast
/// (pure white text on an opaque fill) even inside popovers or inactive macOS windows where
/// system `.borderedProminent` glass/tint styles wash out.
public struct GhostMacProminentButtonStyle: ButtonStyle {
    public let fill: Color
    @Environment(\.isEnabled) private var isEnabled

    public init(fill: Color) {
        self.fill = fill
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isEnabled ? fill : Color.primary.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.white.opacity(isEnabled ? 0.16 : 0.08), lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}
