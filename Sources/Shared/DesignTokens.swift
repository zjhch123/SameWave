import AppKit
import SwiftUI

/// Adaptive macOS 26 (Tahoe) Light & Dark semantic design tokens shared across SwiftUI and AppKit views.
enum SameWaveColors {
    static func dynamicNS(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: dynamicNS(light: light, dark: dark))
    }

    // MARK: - Surfaces

    /// Main reading canvas (live captions & history transcript).
    static let canvasNS = dynamicNS(
        light: NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.090, green: 0.094, blue: 0.110, alpha: 1.0)
    )
    static let canvas = Color(nsColor: canvasNS)

    /// Sidebar and chrome rail surface.
    static let sidebarSurfaceNS = dynamicNS(
        light: NSColor(srgbRed: 0.961, green: 0.963, blue: 0.972, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.118, green: 0.125, blue: 0.149, alpha: 1.0)
    )
    static let sidebarSurface = Color(nsColor: sidebarSurfaceNS)

    /// Inspector rail surface — softly distinguished from the reading canvas.
    static let inspectorSurfaceNS = dynamicNS(
        light: NSColor(srgbRed: 0.980, green: 0.982, blue: 0.988, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.106, green: 0.112, blue: 0.133, alpha: 1.0)
    )
    static let inspectorSurface = Color(nsColor: inspectorSurfaceNS)

    /// Elevated card surface (preparation cards, grouped panels).
    static let cardSurfaceNS = dynamicNS(
        light: NSColor(srgbRed: 0.965, green: 0.967, blue: 0.976, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.137, green: 0.145, blue: 0.173, alpha: 1.0)
    )
    static let cardSurface = Color(nsColor: cardSurfaceNS)

    /// Nested chip/pill surface inside cards (e.g. vocabulary pills).
    static let cardInnerNS = dynamicNS(
        light: NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.180, green: 0.192, blue: 0.227, alpha: 1.0)
    )
    static let cardInner = Color(nsColor: cardInnerNS)

    /// Subtle interactive hover fill.
    static let hoverFill = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.045),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.065)
    )

    /// Subtle neutral pill fill.
    static let subtlePillFill = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.05),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.09)
    )

    /// Subtle shimmer/skeleton fills for optimistic loading states.
    static let skeletonFill = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.065),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085)
    )

    static let skeletonHighlight = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.12),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.16)
    )

    /// Transcript search match highlights (Light & Dark adaptive).
    static let searchMatchFillNS = dynamicNS(
        light: NSColor(srgbRed: 1.000, green: 0.855, blue: 0.278, alpha: 0.36),
        dark:  NSColor(srgbRed: 0.961, green: 0.753, blue: 0.220, alpha: 0.28)
    )
    static let searchMatchFill = Color(nsColor: searchMatchFillNS)

    static let searchActiveMatchFillNS = dynamicNS(
        light: NSColor(srgbRed: 0.988, green: 0.565, blue: 0.145, alpha: 0.48),
        dark:  NSColor(srgbRed: 1.000, green: 0.620, blue: 0.180, alpha: 0.50)
    )
    static let searchActiveMatchFill = Color(nsColor: searchActiveMatchFillNS)

    // MARK: - Typography

    static let primaryTextNS = dynamicNS(
        light: NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.945, green: 0.953, blue: 0.973, alpha: 1.0)
    )
    static let primaryText = Color(nsColor: primaryTextNS)

    static let secondaryTextNS = dynamicNS(
        light: NSColor(srgbRed: 0.365, green: 0.369, blue: 0.396, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.651, green: 0.667, blue: 0.722, alpha: 1.0)
    )
    static let secondaryText = Color(nsColor: secondaryTextNS)

    static let tertiaryTextNS = dynamicNS(
        light: NSColor(srgbRed: 0.490, green: 0.498, blue: 0.525, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.506, green: 0.525, blue: 0.584, alpha: 1.0)
    )
    static let tertiaryText = Color(nsColor: tertiaryTextNS)

    // MARK: - Borders & Hairlines

    static let borderSubtleNS = dynamicNS(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.085),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.105)
    )
    static let borderSubtle = Color(nsColor: borderSubtleNS)

    static let borderStrong = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.14),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.18)
    )

    /// Specular inner highlight for floating glass controls.
    static let dockHighlightTop = dynamic(
        light: NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24)
    )

    static let dockHighlightBottom = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.10),
        dark:  NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.08)
    )

    static let dockShadow = dynamic(
        light: NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.12),
        dark:  NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.52)
    )

    // MARK: - Semantic Accents

    static let accentNS = dynamicNS(
        light: NSColor(srgbRed: 0.000, green: 0.431, blue: 0.890, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.329, green: 0.659, blue: 1.000, alpha: 1.0)
    )
    static let accent = Color(nsColor: accentNS)

    static let dangerNS = dynamicNS(
        light: NSColor(srgbRed: 0.851, green: 0.149, blue: 0.149, alpha: 1.0),
        dark:  NSColor(srgbRed: 1.000, green: 0.376, blue: 0.388, alpha: 1.0)
    )
    static let danger = Color(nsColor: dangerNS)

    static let success = dynamic(
        light: NSColor(srgbRed: 0.114, green: 0.541, blue: 0.306, alpha: 1.0),
        dark:  NSColor(srgbRed: 0.251, green: 0.847, blue: 0.549, alpha: 1.0)
    )

    static let warning = dynamic(
        light: NSColor(srgbRed: 0.780, green: 0.416, blue: 0.000, alpha: 1.0),
        dark:  NSColor(srgbRed: 1.000, green: 0.702, blue: 0.251, alpha: 1.0)
    )

    // MARK: - Speaker Palettes

    static func speakerNSColor(for speaker: Speaker) -> NSColor {
        switch speaker {
        case .mine:
            return accentNS
        case .remote(let label):
            guard let label, !label.isEmpty else { return tertiaryTextNS }
            let digits = label.filter(\.isNumber)
            let number = Int(digits) ?? 1
            let palette: [NSColor] = [
                dynamicNS(
                    light: NSColor(srgbRed: 0.733, green: 0.400, blue: 0.000, alpha: 1.0),
                    dark:  NSColor(srgbRed: 0.961, green: 0.718, blue: 0.278, alpha: 1.0)
                ), // S1 amber
                dynamicNS(
                    light: NSColor(srgbRed: 0.043, green: 0.471, blue: 0.596, alpha: 1.0),
                    dark:  NSColor(srgbRed: 0.349, green: 0.808, blue: 0.941, alpha: 1.0)
                ), // S2 teal
                dynamicNS(
                    light: NSColor(srgbRed: 0.133, green: 0.514, blue: 0.255, alpha: 1.0),
                    dark:  NSColor(srgbRed: 0.443, green: 0.890, blue: 0.616, alpha: 1.0)
                ), // S3 emerald
                dynamicNS(
                    light: NSColor(srgbRed: 0.725, green: 0.180, blue: 0.427, alpha: 1.0),
                    dark:  NSColor(srgbRed: 0.969, green: 0.569, blue: 0.718, alpha: 1.0)
                ), // S4 rose
                dynamicNS(
                    light: NSColor(srgbRed: 0.431, green: 0.267, blue: 0.725, alpha: 1.0),
                    dark:  NSColor(srgbRed: 0.769, green: 0.651, blue: 1.000, alpha: 1.0)
                ), // S5 violet
            ]
            return palette[(max(1, number) - 1) % palette.count]
        }
    }

    static func speakerColor(for speaker: Speaker) -> Color {
        Color(nsColor: speakerNSColor(for: speaker))
    }

    /// High-contrast luminous badge tones for dark translucent floating subtitle surfaces.
    static func overlaySpeakerBadgeColor(for speaker: Speaker) -> Color {
        switch speaker {
        case .mine:
            return Color(red: 0.380, green: 0.714, blue: 1.000)     // sky blue
        case .remote(let label):
            guard let label, !label.isEmpty else {
                return Color(red: 0.745, green: 0.780, blue: 0.835)
            }
            let digits = label.filter(\.isNumber)
            let number = Int(digits) ?? 1
            let palette: [Color] = [
                Color(red: 0.980, green: 0.733, blue: 0.282),      // warm amber
                Color(red: 0.412, green: 0.843, blue: 0.945),      // cyan
                Color(red: 0.525, green: 0.898, blue: 0.651),      // mint
                Color(red: 0.976, green: 0.608, blue: 0.749),      // rose
                Color(red: 0.784, green: 0.690, blue: 0.988),      // lavender
            ]
            return palette[(max(1, number) - 1) % palette.count]
        }
    }
}
