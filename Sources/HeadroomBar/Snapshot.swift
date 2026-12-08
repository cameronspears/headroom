import AppKit
import SwiftUI

/// `Headroom --snapshot out.png` draws the panel to an image and quits. Used to check the UI without clicking.
@MainActor
func snapshotIfAsked(_ model: Model) {
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--scope"), i + 1 < args.count { model.governor?.scope = Int32(args[i + 1]) }
    if args.contains("--enforce") { model.savesSettings = false; model.enforcing = true }
    guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
    let delay = args.firstIndex(of: "--delay").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 0
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { render(model, to: args[i + 1]) }
}

@MainActor
private func render(_ model: Model, to path: String) {
    // --hero draws only the top sections: no project or app names, safe for screenshots you publish.
    let view = CommandLine.arguments.contains("--hero")
        ? AnyView(VStack(alignment: .leading, spacing: Theme.Space.s5) {
            MemoryMap(model: model)
            if !model.report.leftovers.isEmpty { LeftoversCard(model: model) }
            AgentJobs(model: model)
        }.padding(Theme.Space.s4).frame(width: 360).background(Theme.surface).foregroundStyle(Theme.ink))
        : CommandLine.arguments.contains("--settings") ? AnyView(SettingsView(model: model))
        : AnyView(Panel(model: model))
    let host = NSHostingView(rootView: view)
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
        host.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
    }
    host.frame.size = host.fittingSize
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    model.governor?.resumeAll(reason: "snapshot done")
    exit(0)
}
