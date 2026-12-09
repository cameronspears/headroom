import AppKit
import SwiftUI

/// `Headroom --snapshot out.png` draws the panel to an image and quits. Used to check the UI without clicking.
/// The copy that draws is never live: it holds no jobs and changes no settings.
@MainActor
func snapshotIfAsked(_ model: Model) {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
    if args.contains("--enforce") { model.enforcing = true }
    Task {
        await model.refresh().value // batches are only read by a refresh
        render(model, to: args[i + 1])
    }
}

@MainActor
private func render(_ model: Model, to path: String) {
    // --hero draws only the top sections: no project or app names, safe for screenshots you publish.
    let view = CommandLine.arguments.contains("--hero")
        ? AnyView(VStack(alignment: .leading, spacing: Theme.Space.s4) {
            FaceplateHeader(model: model)
            MemoryMap(model: model)
            if !model.report.leftovers.isEmpty { LeftoversCard(model: model) }
            Hairline()
            AgentJobs(model: model)
        }.padding(Theme.Space.s4).frame(width: 368).background(Theme.surface).foregroundStyle(Theme.ink))
        : CommandLine.arguments.contains("--settings") ? AnyView(SettingsView(model: model))
        : AnyView(Panel(model: model))
    let host = NSHostingView(rootView: view)
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
        host.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
    }
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    // Two passes: the panel measures its scrolling middle after the first layout, then settles to its real height.
    for _ in 0..<2 {
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
    host.frame.size = host.fittingSize
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fail("Could not draw the panel.") }
    host.cacheDisplay(in: host.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { fail("Could not make a PNG.") }
    do { try png.write(to: URL(fileURLWithPath: path)) } catch { fail("Could not save \(path): \(error.localizedDescription)") }
    exit(0)
}

private func fail(_ why: String) -> Never {
    FileHandle.standardError.write(Data((why + "\n").utf8))
    exit(1)
}
