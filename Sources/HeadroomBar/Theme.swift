import AppKit
import SwiftUI

/// Design tokens from ~/.claude/DESIGN.md (the Canon starter set), by job, in light and dark.
/// Views ask for `Theme.ink` or `Theme.warning`, never a raw colour.
enum Theme {
    static let surface = Color(light: 0xF9FAFC, dark: 0x0F1113)
    static let surfaceRaised = Color(light: 0xFFFFFF, dark: 0x171A1D)
    static let surfaceSunken = Color(light: 0xEEF0F3, dark: 0x080A0D)
    static let border = Color(light: 0xD6D9DE, dark: 0x303337)
    static let borderStrong = Color(light: 0x7B8187, dark: 0x757B81)
    static let ink = Color(light: 0x151A1F, dark: 0xEEF0F3)
    static let inkMuted = Color(light: 0x555C63, dark: 0xA6ABB1)
    static let accent = Color(light: 0xF15F11, dark: 0xFF8F3F)
    static let onAccent = Color(light: 0x170D09, dark: 0x170D09)
    static let success = Color(light: 0x007083, dark: 0x72CEDE)
    static let warning = Color(light: 0x906106, dark: 0xF1C45E)
    /// A shade lighter than Canon's #FEF3D6, so the accent "Stop leftovers" button on it reaches 3:1 (3.06, was 2.98).
    static let warningTint = Color(light: 0xFFF6E0, dark: 0x31240E)
    static let danger = Color(light: 0xA91228, dark: 0xF17074)

    /// The classic typographer's scale. Nothing smaller than 12.
    enum Size {
        static let caption: CGFloat = 12, small: CGFloat = 14, body: CGFloat = 16, title: CGFloat = 21, hero: CGFloat = 36
    }

    /// 4px grid.
    enum Space {
        static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16, s5: CGFloat = 24, s6: CGFloat = 32
    }

    enum Radius { static let button: CGFloat = 8, card: CGFloat = 12 }

    /// Interface motion stays under 300 ms, and none at all with Reduce Motion on.
    static func motion(_ reduce: Bool) -> Animation? { reduce ? nil : .easeOut(duration: 0.2) }
}

extension Font {
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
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
