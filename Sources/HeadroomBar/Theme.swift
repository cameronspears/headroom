import AppKit
import CoreText
import SwiftUI

/// Spears System (Glacier × Paul Tol — Empirical) for Headroom.
/// Measured to pass WCAG 2.2 AA/AAA and APCA (|Lc| >= 75 body, >= 60 muted/tags)
/// in both Daylight and Twilight. Views ask for `Theme.ink` or `Theme.accent`, never raw hex.
enum Theme {
    // MARK: Surfaces (chalk mist in Daylight, lifted basalt slate in Twilight)
    static let surface = Color(light: 0xF1F3F2, dark: 0x13171A)
    static let surfaceRaised = Color(light: 0xFAFBF9, dark: 0x1B2126)
    static let surfaceSunken = Color(light: 0xE4E8E7, dark: 0x0D1012)

    // MARK: Structural borders
    static let border = Color(light: 0xCDD5D4, dark: 0x2D363D)
    static let borderStrong = Color(light: 0x667274, dark: 0x74838E)

    // MARK: Ink (deep slate — never pure #000 or #FFF)
    static let ink = Color(light: 0x141B1F, dark: 0xE6ECEF)
    static let inkMuted = Color(light: 0x4B575E, dark: 0xACB9C2)
    static let inkInverse = Color(light: 0xFAFBF9, dark: 0x13171A)

    // MARK: Accent — Glacier blue (one per view)
    static let accent = Color(light: 0x1B658A, dark: 0x7AC4E6)
    static let onAccent = Color(light: 0xFAFBF9, dark: 0x13171A)
    static let accentTint = Color(light: 0xDFEEF5, dark: 0x152C38)
    static let accentInverse = Color(light: 0x7AC4E6, dark: 0x1B658A)
    static let focus = Color(light: 0x1B658A, dark: 0x7AC4E6)

    // MARK: Trail spectrum (Paul Tol Muted — colorblind-safe)
    static let success = Color(light: 0x1D6E5C, dark: 0x6CD4BF)
    static let successTint = Color(light: 0xDDF2EC, dark: 0x112C27)
    static let warning = Color(light: 0x8F5A0E, dark: 0xE5BD67)
    static let warningTint = Color(light: 0xFAF0D7, dark: 0x30250E)
    static let danger = Color(light: 0xA33A5A, dark: 0xF5A6BC)
    static let dangerTint = Color(light: 0xFBE7EE, dark: 0x361923)

    // MARK: Tactile machined depth (bevels, physical 2px bottom lips, ambient shadows)
    static let bevelTop = Color(light: 0xFFFFFF, lightAlpha: 0.75, dark: 0xFFFFFF, darkAlpha: 0.06)
    static let bevelButton = Color(light: 0xFFFFFF, lightAlpha: 0.35, dark: 0xFFFFFF, darkAlpha: 0.10)
    static let bevelAccent = Color(light: 0xFFFFFF, lightAlpha: 0.22, dark: 0xFFFFFF, darkAlpha: 0.28)
    static let pressLip = Color(light: 0x141B1F, lightAlpha: 0.16, dark: 0x000000, darkAlpha: 0.55)
    static let pressLipAccent = Color(light: 0x11445E, dark: 0x4489A8)
    static let accentBorder = Color(light: 0x151515, lightAlpha: 0.16, dark: 0xFFFFFF, darkAlpha: 0.14)
    static let shadowNear = Color(light: 0x141B1F, lightAlpha: 0.03, dark: 0x000000, darkAlpha: 0.35)
    static let shadowMid = Color(light: 0x141B1F, lightAlpha: 0.04, dark: 0x000000, darkAlpha: 0.28)
    static let shadowFar = Color(light: 0x141B1F, lightAlpha: 0.05, dark: 0x000000, darkAlpha: 0.22)
    // Floating popover elevation (--shadow-3): crisp separation over any wallpaper or app window.
    static let panelShadowNear = Color(light: 0x141B1F, lightAlpha: 0.08, dark: 0x000000, darkAlpha: 0.55)
    static let panelShadowMid = Color(light: 0x141B1F, lightAlpha: 0.11, dark: 0x000000, darkAlpha: 0.42)
    static let panelShadowFar = Color(light: 0x141B1F, lightAlpha: 0.14, dark: 0x000000, darkAlpha: 0.32)

    /// The classic typographer's scale. Nothing smaller than 12.
    enum Size {
        static let caption: CGFloat = 12, small: CGFloat = 14, body: CGFloat = 16, title: CGFloat = 21, hero: CGFloat = 36
    }

    /// 4px grid.
    enum Space {
        static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s5: CGFloat = 24, s6: CGFloat = 32
    }

    /// Spears Fillet radii (continuous squircle curvature).
    enum Radius {
        static let sm: CGFloat = 4, button: CGFloat = 8, card: CGFloat = 14
        /// Concentric nesting: `R_inner = max(2, R_outer - inset)`.
        static func nested(outer: CGFloat, inset: CGFloat) -> CGFloat { max(2, outer - inset) }
    }

    /// True CSS `corner-shape: squircle` (`superellipse(2)`, x⁴ + y⁴ = 1).
    static func fillet(_ radius: CGFloat) -> Squircle {
        Squircle(radius: radius)
    }

    /// Asymmetric motion choreography (Emil Kowalski + Apple HIG): exits ~25% faster than enters.
    /// Zero motion when Reduce Motion is enabled.
    static func motionMicro(_ reduce: Bool) -> Animation? {
        reduce ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.10)
    }
    static func motionEnter(_ reduce: Bool) -> Animation? {
        reduce ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.24)
    }
    static func motionExit(_ reduce: Bool) -> Animation? {
        reduce ? nil : .timingCurve(0.4, 0, 1, 1, duration: 0.18)
    }
    static func motion(_ reduce: Bool) -> Animation? { motionEnter(reduce) }

    /// Registers bundled Spears Sans `.ttf` files for both the `.app` bundle and direct SwiftPM runs.
    private static var fontsRegistered = false
    static func registerFonts() {
        guard !fontsRegistered else { return }
        fontsRegistered = true
        let fm = FileManager.default
        if let appFonts = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
           let files = try? fm.contentsOfDirectory(at: appFonts, includingPropertiesForKeys: nil),
           !files.filter({ $0.pathExtension.lowercased() == "ttf" }).isEmpty {
            for url in files where url.pathExtension.lowercased() == "ttf" {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
            return
        }
        if let pkgFonts = Bundle.module.resourceURL?.appendingPathComponent("Fonts"),
           let files = try? fm.contentsOfDirectory(at: pkgFonts, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "ttf" {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }
}

extension Font {
    /// Spears Sans with tabular numerals (`tnum`) enabled so live GB counts never jitter.
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .bold, .heavy, .black: name = "SpearsSans-Bold"
        case .semibold: name = "SpearsSans-SemiBold"
        case .medium: name = "SpearsSans-Medium"
        default: name = "SpearsSans-Regular"
        }
        return .custom(name, size: size).monospacedDigit()
    }
}

extension Color {
    init(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) {
        func rgba(_ v: UInt32, _ a: CGFloat) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
        }
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgba(dark, darkAlpha) : rgba(light, lightAlpha)
        })
    }
}

/// CSS `corner-shape: squircle` (`superellipse(2)`, exponent n = 4: |x/r|⁴ + |y/r|⁴ = 1).
/// Matches the Spears System container curve rather than circular arcs or standard SwiftUI continuous rects.
struct Squircle: InsettableShape {
    var radius: CGFloat
    var insetAmount: CGFloat = 0

    func inset(by amount: CGFloat) -> Squircle {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: insetAmount, dy: insetAmount)
        guard box.width > 0, box.height > 0 else { return Path() }
        let r = max(0, min(radius - insetAmount, min(box.width, box.height) / 2))
        guard r > 0.25 else { return Path(box) }

        let steps = 16
        let minX = box.minX, maxX = box.maxX, minY = box.minY, maxY = box.maxY
        var path = Path()

        // Parametric superellipse(2): x = r * cos(t)^0.5, y = r * sin(t)^0.5 -> (x/r)^4 + (y/r)^4 = 1.
        func corner(cx: CGFloat, cy: CGFloat, sx: CGFloat, sy: CGFloat, from a0: Double, to a1: Double, start: Bool) {
            for i in 0...steps {
                let t = a0 + (a1 - a0) * Double(i) / Double(steps)
                let dx = r * CGFloat(pow(max(0, cos(t)), 0.5)) * sx
                let dy = r * CGFloat(pow(max(0, sin(t)), 0.5)) * sy
                let pt = CGPoint(x: cx + dx, y: cy + dy)
                if start && i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
        }

        // Top-right -> bottom-right -> bottom-left -> top-left
        corner(cx: maxX - r, cy: minY + r, sx: 1, sy: -1, from: .pi / 2, to: 0, start: true)
        corner(cx: maxX - r, cy: maxY - r, sx: 1, sy: 1, from: 0, to: .pi / 2, start: false)
        corner(cx: minX + r, cy: maxY - r, sx: -1, sy: 1, from: .pi / 2, to: 0, start: false)
        corner(cx: minX + r, cy: minY + r, sx: -1, sy: -1, from: 0, to: .pi / 2, start: false)
        path.closeSubpath()
        return path
    }
}

extension View {
    /// Machined Spears System card surface: continuous 14px fillet, 1px top inner highlight
    /// (`--bevel-top`), quiet 1px border, and graduated 3-layer ambient elevation (`--shadow-1`).
    func spearsCard(fill: Color = Theme.surfaceRaised, border: Color = Theme.border, radius: CGFloat = Theme.Radius.card) -> some View {
        let shape = Theme.fillet(radius)
        return self
            .background(fill, in: shape)
            .overlay(
                Theme.fillet(max(2, radius - 1))
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Theme.bevelTop, location: 0),
                                .init(color: Theme.bevelTop.opacity(0), location: 0.16),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                    .padding(1)
            )
            .overlay(shape.strokeBorder(border, lineWidth: 1))
            .shadow(color: Theme.shadowNear, radius: 1, x: 0, y: 0.7)
            .shadow(color: Theme.shadowMid, radius: 3, x: 0, y: 2.5)
            .shadow(color: Theme.shadowFar, radius: 8, x: 0, y: 6)
    }

    /// Floating menu bar panel shell: Spears System 14px `superellipse(2)` squircle (`--radius-lg`),
    /// concentric 13px top inner highlight (`--bevel-top`), crisp 1px border, and `--shadow-3` elevation.
    func spearsPanelSurface(radius: CGFloat = Theme.Radius.card) -> some View {
        let shape = Theme.fillet(radius)
        return self
            .clipShape(shape)
            .overlay(
                Theme.fillet(Theme.Radius.nested(outer: radius, inset: 1))
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: Theme.bevelTop, location: 0),
                                .init(color: Theme.bevelTop.opacity(0), location: 0.08),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
                    .padding(1)
                    .allowsHitTesting(false)
            )
            .overlay(
                shape
                    .strokeBorder(Theme.border, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: Theme.panelShadowNear, radius: 2, x: 0, y: 1)
            .shadow(color: Theme.panelShadowMid, radius: 7, x: 0, y: 5)
            .shadow(color: Theme.panelShadowFar, radius: 16, x: 0, y: 12)
    }
}
