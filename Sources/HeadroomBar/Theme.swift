import AppKit
import CoreText
import SwiftUI

enum Theme {
    static let surface = Color(light: 0xFFFFFF, dark: 0x212121)
    static let surfaceSunken = Color(light: 0xF5F5F5, dark: 0x2F2F2F)
    static let border = Color(light: 0xE8E8E8, dark: 0x3D3D3D)
    static let track = Color(light: 0xDCDCDC, dark: 0x565656)
    static let switchOff = Color(light: 0x868686, dark: 0x818181)
    static let ink = Color(light: 0x171717, dark: 0xF5F5F5)
    static let inkMuted = Color(light: 0x626262, dark: 0xBBBBBB)
    static let success = Color(light: 0x08785A, dark: 0x6CD4B6)
    static let warning = Color(light: 0x925000, dark: 0xF4C16E)
    static let danger = Color(light: 0xB3261E, dark: 0xFFABA4)

    enum Face: String {
        case regular = "SpearsSans-Regular"
        case medium = "SpearsSans-Medium"
        case heading = "SpearsSansHeading-Medium"
        case semibold = "SpearsSans-SemiBold"
    }

    static let menuFont: NSFont? = {
        let size = NSFont.systemFontSize
        let descriptor = NSFontDescriptor(name: Face.medium.rawValue, size: size)
            .addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector
            ]]])
        return NSFont(descriptor: descriptor, size: size)
    }()

    enum Size {
        static let caption: CGFloat = 13, small: CGFloat = 14, body: CGFloat = 16, hero: CGFloat = 38
    }

    enum Space {
        static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16
        static let inset: CGFloat = 20, s5: CGFloat = 24
    }

    static func motionMicro(_ reduce: Bool) -> Animation? {
        reduce ? nil : .easeOut(duration: 0.1)
    }
    static func motionEnter(_ reduce: Bool) -> Animation? {
        reduce ? nil : .easeOut(duration: 0.2)
    }
    static func motionExit(_ reduce: Bool) -> Animation? {
        reduce ? nil : .easeInOut(duration: 0.16)
    }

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
    static func ui(_ size: CGFloat, _ face: Theme.Face = .regular) -> Font {
        .custom(face.rawValue, size: size).monospacedDigit()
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

extension View {
    func sectionHeading() -> some View {
        font(.ui(Theme.Size.small, .semibold)).tracking(-0.14)
    }

    func spearsPanelSurface() -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return self
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.ink.opacity(0.12), lineWidth: 0.5).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.09), radius: 2, y: 1)
            .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
    }
}
