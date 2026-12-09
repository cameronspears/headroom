import AppKit
import CoreText
import SwiftUI

/// Headroom's visual system: warm anodized-aluminum neutrals, Braun/studio instrument cobalt,
/// and Spears Sans across every weight. Views ask for `Theme.ink` or `Theme.accent`, never raw hex.
enum Theme {
    static let surface = Color(light: 0xF5F4F0, dark: 0x121210)
    static let surfaceRaised = Color(light: 0xFFFFFF, dark: 0x1B1B18)
    static let surfaceSunken = Color(light: 0xE8E6DF, dark: 0x0A0A09)
    static let border = Color(light: 0xD7D4CB, dark: 0x2E2D29)
    static let borderStrong = Color(light: 0x6E6C65, dark: 0x7D7A72)
    static let ink = Color(light: 0x181816, dark: 0xF0EEE9)
    static let inkMuted = Color(light: 0x57554F, dark: 0xA6A39B)

    /// The one accent: studio-instrument cobalt (6.61:1 light, 7.41:1 dark on-accent).
    static let accent = Color(light: 0x1B56C4, dark: 0x6BA3FF)
    static let onAccent = Color(light: 0xFFFFFF, dark: 0x0B1220)
    static let accentTint = Color(light: 0xE6EFFD, dark: 0x132544)

    static let success = Color(light: 0x006B7D, dark: 0x6CD0E0)
    static let successTint = Color(light: 0xDFF3F6, dark: 0x0B2A30)
    static let warning = Color(light: 0x8A5A00, dark: 0xF1C45E)
    static let warningTint = Color(light: 0xFFF5DC, dark: 0x2C220E)
    static let danger = Color(light: 0xA91228, dark: 0xF37478)
    static let dangerTint = Color(light: 0xFDE8EA, dark: 0x3A181B)

    /// The classic typographer's scale. Nothing smaller than 12.
    enum Size {
        static let caption: CGFloat = 12, small: CGFloat = 14, body: CGFloat = 16, title: CGFloat = 21, hero: CGFloat = 36
    }

    /// 4px grid.
    enum Space {
        static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s5: CGFloat = 24, s6: CGFloat = 32
    }

    enum Radius {
        static let sm: CGFloat = 4, button: CGFloat = 8, card: CGFloat = 12
    }

    /// Interface motion stays under 300 ms, and none at all with Reduce Motion on.
    static func motion(_ reduce: Bool) -> Animation? { reduce ? nil : .easeOut(duration: 0.2) }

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
    init(light: UInt32, dark: UInt32) {
        func rgb(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? rgb(dark) : rgb(light)
        })
    }
}
