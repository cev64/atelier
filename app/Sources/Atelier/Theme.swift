import AppKit
import SwiftUI

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }

    /// A color that follows the effective appearance (light / dark).
    static func dynamic(light: UInt32, _ lightAlpha: CGFloat = 1,
                        dark: UInt32, _ darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha)
                : NSColor(hex: light, alpha: lightAlpha)
        }
    }
}

/// Claude-desktop-inspired palette. All colors are dynamic and follow the system appearance.
enum Theme {
    static let background = Color(nsColor: .dynamic(light: 0xFAF9F5, dark: 0x262624))
    static let sidebar = Color(nsColor: .dynamic(light: 0xF0EEE6, dark: 0x1F1E1D))
    static let surface = Color(nsColor: .dynamic(light: 0xFFFFFF, dark: 0x30302E))
    static let surfaceHover = Color(nsColor: .dynamic(light: 0xF5F4EE, dark: 0x3A3A37))
    static let border = Color(nsColor: .dynamic(light: 0x1F1E1D, 0.13, dark: 0xFFFFFF, 0.10))
    static let borderStrong = Color(nsColor: .dynamic(light: 0x1F1E1D, 0.22, dark: 0xFFFFFF, 0.18))
    static let text = Color(nsColor: .dynamic(light: 0x141413, dark: 0xFAF9F5))
    static let secondary = Color(nsColor: .dynamic(light: 0x73726C, dark: 0xA6A39A))
    static let tertiary = Color(nsColor: .dynamic(light: 0x73726C, 0.7, dark: 0xA6A39A, 0.65))
    static let accent = Color(nsColor: nsAccent)
    static let accentPressed = Color(nsColor: .dynamic(light: 0x267A4C, dark: 0x3C9465))
    static let accentDisabled = Color(nsColor: .dynamic(light: 0x9CCBB0, dark: 0x3F6B53))
    static let accentSoft = Color(nsColor: .dynamic(light: 0x2F8F5B, 0.12, dark: 0x48A874, 0.18))
    static let userBubble = Color(nsColor: .dynamic(light: 0xF0EEE6, dark: 0x141413))
    static let hoverFill = Color(nsColor: .dynamic(light: 0x1F1E1D, 0.06, dark: 0xFFFFFF, 0.07))
    static let selectedFill = Color(nsColor: .dynamic(light: 0x1F1E1D, 0.09, dark: 0xFFFFFF, 0.10))
    static let placeholder = Color(nsColor: .dynamic(light: 0xEDEBE3, dark: 0x2C2C2A))
    static let shimmer = Color(nsColor: .dynamic(light: 0xFFFFFF, 0.75, dark: 0xFFFFFF, 0.07))
    static let errorFill = Color(nsColor: .dynamic(light: 0xC2413A, 0.07, dark: 0xE5675F, 0.12))
    static let errorBorder = Color(nsColor: .dynamic(light: 0xC2413A, 0.25, dark: 0xE5675F, 0.30))
    static let errorText = Color(nsColor: .dynamic(light: 0x9F2F28, dark: 0xF0938C))
    static let ready = accent
    static let shadow = Color(nsColor: .dynamic(light: 0x000000, 0.07, dark: 0x000000, 0.35))
    /// Checkerboard behind transparent images (cutouts): barely-there squares in the canvas palette.
    static let checkerLight = Color(nsColor: .dynamic(light: 0xFFFFFF, dark: 0x3A3A37))
    static let checkerDark = Color(nsColor: .dynamic(light: 0xECEAE2, dark: 0x2E2E2C))

    /// Earthy green accent (brighter in dark mode so it reads on charcoal).
    /// Very light tint on the composer glass (cream-white in light mode, faint green in dark).
    static let composerTint = Color(nsColor: .dynamic(light: 0xFFFFFF, 0.55, dark: 0x30302E, 0.45))
    static let menuFill = Color(nsColor: .dynamic(light: 0xFFFFFF, 0.72, dark: 0x30302E, 0.72))
    static let chipText = Color(nsColor: .dynamic(light: 0x3D3C38, dark: 0xD9D6CC))

    static let nsAccent = NSColor.dynamic(light: 0x2F8F5B, dark: 0x48A874)

    static func serif(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

/// Accent sparkle used next to the greeting and as an accent glyph.
struct Sparkle: View {
    var size: CGFloat = 22
    var color: Color = Theme.accent
    var body: some View {
        SparkleShape()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A four-pointed curved sparkle (deliberately not a multi-ray starburst).
struct SparkleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let k = r * 0.16  // waist
        var p = Path()
        p.move(to: CGPoint(x: c.x, y: c.y - r))
        p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y - k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x + k, y: c.y + k))
        p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y + k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x - k, y: c.y - k))
        p.closeSubpath()
        return p
    }
}

/// Soft card styling shared by the composer, menus and cards.
struct SurfaceCard: ViewModifier {
    var radius: CGFloat = 16
    var shadow: Bool = true
    func body(content: Content) -> some View {
        content
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 0.75))
            .shadow(color: shadow ? Theme.shadow : .clear, radius: shadow ? 12 : 0, y: shadow ? 4 : 0)
    }
}

extension View {
    func surfaceCard(radius: CGFloat = 16, shadow: Bool = true) -> some View {
        modifier(SurfaceCard(radius: radius, shadow: shadow))
    }
}

/// Plain button style with a subtle hover/pressed fill — used for chips, rows and icon buttons.
struct SoftButtonStyle: ButtonStyle {
    var radius: CGFloat = 8
    var padding: EdgeInsets = EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8)
    var active: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        SoftButtonBody(configuration: configuration, radius: radius, padding: padding, active: active)
    }

    private struct SoftButtonBody: View {
        let configuration: Configuration
        let radius: CGFloat
        let padding: EdgeInsets
        let active: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(padding)
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(configuration.isPressed ? Theme.selectedFill
                              : (hovering || active) ? Theme.hoverFill : .clear)
                )
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}
