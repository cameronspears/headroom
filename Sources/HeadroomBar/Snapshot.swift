import AppKit
import HeadroomCore
import SwiftUI

/// `Headroom --snapshot out.png` draws the panel to an image and quits. Used to check the UI without clicking.
/// The copy that draws is never live: it holds no jobs and changes no settings.
@MainActor
func snapshotIfAsked(_ model: Model) {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
    if args.contains("--enforce") { model.enforcing = true }
    if args.contains("--demo") {
        loadDemo(into: model)
        render(model, to: args[i + 1])
        return
    }
    Task {
        await model.refresh().value // batches are only read by a refresh
        render(model, to: args[i + 1])
    }
}

/// Realistic, non-private example state for `--hero --demo` screenshots in docs.
@MainActor
private func loadDemo(into model: Model) {
    model.demoActive = true
    model.enforcing = true
    let reportJSON = """
    {
      "status": {
        "totalBytes": 17179869184,
        "headroomBytes": 3221225472,
        "swapUsedBytes": 3758096384,
        "compressedBytes": 1932735283,
        "availableBytes": 2791728742,
        "swapouts": 0,
        "squeezedBytes": 0,
        "pressure": "normal"
      },
      "groups": [],
      "sessions": [],
      "leftovers": [
        {
          "root": {
            "proc": {
              "pid": 4201,
              "ppid": 1,
              "facts": {
                "path": "/usr/local/bin/node",
                "name": "node",
                "args": ["node", "server.js"],
                "isDev": true,
                "label": "node",
                "appName": null,
                "isAppBundled": false,
                "isDevRuntime": true
              },
              "cwd": "/tmp/demo",
              "footprint": 433061888,
              "cpuNanos": 1000000,
              "started": 0
            },
            "label": "node",
            "session": null
          },
          "reason": "Idle since its terminal closed",
          "project": null,
          "procs": [
            {
              "pid": 4201,
              "ppid": 1,
              "facts": {
                "path": "/usr/local/bin/node",
                "name": "node",
                "args": ["node", "server.js"],
                "isDev": true,
                "label": "node",
                "appName": null,
                "isAppBundled": false,
                "isDevRuntime": true
              },
              "cwd": "/tmp/demo",
              "footprint": 433061888,
              "cpuNanos": 1000000,
              "started": 0
            }
          ]
        }
      ]
    }
    """
    let jobEntry: (Int, String, UInt64) -> String = { pid, state, fp in
        """
        {
          "pid": \(pid), "ppid": 4000, "started": 0, "name": "blender", "signature": "blender",
          "crowd": "4000:1", "isAgent": false, "hatched": true, "footprint": \(fp), "peak": \(fp),
          "tree": \(fp), "treePeak": \(fp), "rateAt": 0, "growthPerSec": 0, "treeGrowthPerSec": 0,
          "cpuCores": 1.0, "state": "\(state)", "runSeconds": 12, "waitSeconds": 4,
          "seen": true, "inCrowd": true, "frozen": [], "stopped": \(state == "paused"),
          "cpuNanos": 0, "sampledAt": 0, "args": ["blender"]
        }
        """
    }
    let jobsJSON = "[" + ([
        jobEntry(5001, "running", 3_590_000_000),
        jobEntry(5002, "paused", 12_000_000),
        jobEntry(5003, "paused", 12_000_000),
        jobEntry(5004, "paused", 12_000_000),
        jobEntry(5005, "paused", 12_000_000),
        jobEntry(5006, "paused", 12_000_000),
    ].joined(separator: ",")) + "]"
    let dec = JSONDecoder()
    do {
        model.report = try dec.decode(Report.self, from: Data(reportJSON.utf8))
        model.agentJobs = try dec.decode([Governor.Job].self, from: Data(jobsJSON.utf8))
    } catch {
        fail("Demo decode failed: \(error)")
    }
}

@MainActor
private func render(_ model: Model, to path: String) {
    // --hero draws only the top sections: no project or app names, safe for screenshots you publish.
    let view = CommandLine.arguments.contains("--hero")
        ? AnyView(
            VStack(alignment: .leading, spacing: Theme.Space.s4) {
                FaceplateHeader(model: model)
                MemoryMap(model: model)
                if !model.report.leftovers.isEmpty { LeftoversCard(model: model) }
                Hairline()
                AgentJobs(model: model)
            }
            .padding(Theme.Space.s4)
            .frame(width: MenuBarController.cardWidth)
            .background(Theme.surface)
            .foregroundStyle(Theme.ink)
            .spearsPanelSurface()
            .padding(.top, MenuBarController.topGap)
            .padding(.horizontal, MenuBarController.shadowSide)
            .padding(.bottom, MenuBarController.shadowBottom)
        )
        : CommandLine.arguments.contains("--settings") ? AnyView(SettingsView(model: model))
        : AnyView(
            Panel(model: model)
                .spearsPanelSurface()
                .padding(.top, MenuBarController.topGap)
                .padding(.horizontal, MenuBarController.shadowSide)
                .padding(.bottom, MenuBarController.shadowBottom)
        )
    let host = NSHostingView(rootView: view)
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
        host.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
    }
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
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
