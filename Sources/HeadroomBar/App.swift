import AppKit
import HeadroomCore
import SwiftUI

@main
struct HeadroomApp: App {
    @State private var model: Model

    init() {
        let args = CommandLine.arguments
        if args.contains("--install") {
            // Register the login agent; launchd then starts the real, supervised copy.
            do { try LoginAgent.install(); print("Installed: Headroom starts at login and is running now.") }
            catch { print("Could not register: \(error.localizedDescription)") }
            exit(0)
        }
        if args.contains("--uninstall") {
            LoginAgent.uninstall(); print("Headroom stopped and removed from login."); exit(0)
        }
        if !args.contains("--snapshot") {
            func another() -> Bool {
                NSRunningApplication.runningApplications(withBundleIdentifier: "dev.headroom.app").contains { $0.processIdentifier != getpid() && !$0.isTerminated }
            }
            // One copy only: a second governor would fight the first. launchd's copy gives a copy that is handing
            // over to it (below, or after turning on "Keep Headroom running") 5 seconds to go.
            if LoginAgent.startedByLaunchd { for _ in 0..<50 where another() { usleep(100_000) } }
            if another() { exit(0) }
            // Opened by hand after a Quit: let launchd run Headroom instead, so a crash is restarted and no held job
            // is left frozen. If launchd won't, this copy carries on.
            if !LoginAgent.startedByLaunchd, LoginAgent.isInstalled, LoginAgent.kickstart() { exit(0) }
        }
        // Made only now: `--install` and `--uninstall` used to build it first, and took the watcher's lock from the
        // copy launchd had just started.
        let model = Model()
        _model = State(initialValue: model)
        snapshotIfAsked(model)
    }

    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
                .onAppear { model.popoverOpen = true }
                .onDisappear { model.popoverOpen = false }
        } label: {
            Image(systemName: model.health.symbol)
            Text(formatBytes(model.report.status.availableBytes))
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView(model: model) }
    }
}

/// The one-line answer to "is my Mac OK?". Each state has its own word, icon shape and colour.
enum Health {
    case roomy, tight, out

    init(status: MemoryStatus, reserve: UInt64, swapping: Bool) {
        if status.pressure == .critical || swapping { self = .out }
        else if status.pressure == .warning || status.availableBytes < reserve { self = .tight }
        else { self = .roomy }
    }

    var word: String { switch self { case .roomy: "Plenty of room"; case .tight: "Getting tight"; case .out: "Swapping to disk" } }
    var symbol: String {
        switch self {
        case .roomy: "checkmark.circle.fill"
        case .tight: "exclamationmark.triangle.fill"
        case .out: "xmark.octagon.fill"
        }
    }
    var color: Color { switch self { case .roomy: Theme.success; case .tight: Theme.warning; case .out: Theme.danger } }
}

struct Panel: View {
    let model: Model

    var body: some View {
        let r = model.report
        VStack(alignment: .leading, spacing: Theme.Space.s5) {
            MemoryMap(model: model)
            if !r.leftovers.isEmpty { LeftoversCard(model: model) }
            if !model.batches.isEmpty { Batches(batches: model.batches) }
            AgentJobs(model: model)
            Chats(model: model, sessions: Array(r.sessions.prefix(5)))
            TopUsers(model: model, groups: Array(r.groups.filter { $0.kind != .other }.prefix(5)))
            Footer()
        }
        .padding(Theme.Space.s4)
        .frame(width: 360)
        .background(Theme.surface)
        .background(PinTop())
        .foregroundStyle(Theme.ink)
    }
}

/// SwiftUI's menu bar panel keeps its bottom edge still when its content changes height. So a panel that
/// shrinks while open (a crowd finishes, a row folds) drifts down the screen, away from the menu bar, and
/// one that grows slides up under it. This keeps the top edge where macOS put it when the panel opened.
struct PinTop: NSViewRepresentable {
    final class Pin: NSView {
        private var top: CGFloat?
        private var tokens: [Any] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver); tokens = []
            guard let w = window else { return }
            top = w.isVisible ? w.frame.maxY : nil
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.top = w.frame.maxY }
            })
            tokens.append(center.addObserver(forName: NSWindow.didResizeNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let top = self?.top else { return }
                    let pinned = min(top, w.screen?.visibleFrame.maxY ?? top)
                    if abs(w.frame.maxY - pinned) > 0.5 { w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: pinned)) }
                }
            })
        }
    }
    func makeNSView(context: Context) -> Pin { Pin() }
    func updateNSView(_ view: Pin, context: Context) {}
}

// MARK: - Memory map: the whole 16 GB at a glance, and the line Headroom keeps free.

struct MemoryMap: View {
    let model: Model

    var body: some View {
        let s = model.report.status
        let agent = min(model.agentBytes, s.totalBytes)
        let squeezed = min(s.compressedBytes, s.totalBytes - agent)
        let free = min(s.availableBytes, s.totalBytes - agent - squeezed)
        let apps = s.totalBytes - agent - squeezed - free
        let parts: [(String, UInt64, Color)] = [
            ("Apps", apps, Theme.inkMuted), ("Agent jobs", agent, Theme.ink),
            ("Squeezed", squeezed, Theme.borderStrong), ("Free", free, Theme.surfaceSunken),
        ]

        VStack(alignment: .leading, spacing: Theme.Space.s3) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s2) {
                Text(formatBytes(s.availableBytes)).font(.ui(Theme.Size.hero, .semibold))
                Text("free").font(.ui(Theme.Size.body)).foregroundStyle(Theme.inkMuted)
                Spacer()
                Label(model.health.word, systemImage: model.health.symbol)
                    .font(.ui(Theme.Size.small, .semibold))
                    .foregroundStyle(model.health.color)
            }
            .accessibilityElement(children: .combine)

            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    HStack(spacing: 2) {
                        ForEach(parts.indices, id: \.self) { i in
                            Rectangle().fill(parts[i].2)
                                .frame(width: max(0, w * CGFloat(parts[i].1) / CGFloat(s.totalBytes) - 2))
                        }
                    }
                    .frame(height: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.surfaceSunken))
                    // The reserve line: Headroom never lets memory fill past this point.
                    Rectangle().fill(Theme.ink).frame(width: 2, height: 20)
                        .offset(x: w * (1 - CGFloat(model.reserveBytes) / CGFloat(s.totalBytes)) - 1)
                }
            }
            .frame(height: 20)
            .accessibilityHidden(true)

            Grid(alignment: .leading, horizontalSpacing: Theme.Space.s4, verticalSpacing: Theme.Space.s1) {
                GridRow { legend(parts[0]); legend(parts[1]) }
                GridRow { legend(parts[2]); legend(parts[3]) }
            }

            Text(footnote(s)).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func legend(_ p: (String, UInt64, Color)) -> some View {
        HStack(spacing: Theme.Space.s2) {
            RoundedRectangle(cornerRadius: 2).fill(p.2).frame(width: 12, height: 12)
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(Theme.borderStrong, lineWidth: p.0 == "Free" ? 1 : 0))
            Text(p.0).font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
            Text(formatBytes(p.1)).font(.ui(Theme.Size.small, .medium))
        }
    }

    private func footnote(_ s: MemoryStatus) -> String {
        let disk = s.swapUsedBytes > 0 ? " \(formatBytes(s.swapUsedBytes)) is on disk." : ""
        return "The marker is the \(formatBytes(model.reserveBytes)) Headroom keeps free.\(disk)"
    }
}

// MARK: - Sections

struct SectionTitle: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.ui(Theme.Size.small, .semibold))
            Spacer()
            if let detail { Text(detail).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted) }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

struct LeftoversCard: View {
    let model: Model

    var body: some View {
        let list = model.report.leftovers
        let total = list.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: Theme.Space.s3) {
            HStack(alignment: .top, spacing: Theme.Space.s2) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    Text("\(list.count) leftover\(list.count == 1 ? "" : "s") holding \(formatBytes(total))")
                        .font(.ui(Theme.Size.body, .semibold))
                    Text("Still running, but whatever started \(list.count == 1 ? "it" : "them") has closed.")
                        .font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
                }
            }
            ForEach(list.prefix(3)) { l in
                Row(title: l.root.label, detail: l.project, value: formatBytes(l.bytes))
            }
            HStack {
                Spacer()
                Button(model.busy ? "Stopping…" : "Stop leftovers") { model.stop(list) }
                    .buttonStyle(PrimaryButton())
            }
        }
        .padding(Theme.Space.s3)
        .background(Theme.warningTint, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }
}

/// Batches started with `headroom run`: progress at a glance.
struct Batches: View {
    let batches: [Runner.Status]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            SectionTitle(title: "Batches")
            ForEach(batches, id: \.pid) { b in
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    HStack(spacing: Theme.Space.s2) {
                        Text(b.label).font(.ui(Theme.Size.small, .semibold)).lineLimit(1)
                        Text("\(b.done) of \(b.total) done · \(b.running) running").font(.ui(Theme.Size.caption))
                            .foregroundStyle(Theme.inkMuted).lineLimit(1)
                        Spacer(minLength: Theme.Space.s2)
                        if let eta = b.eta { Text("about \(Runner.duration(eta)) left").font(.ui(Theme.Size.caption)).fixedSize() }
                    }
                    ProgressView(value: Double(b.done), total: Double(max(b.total, 1))).tint(Theme.ink)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// One row per kind of job, not per process: nine copies of a script are one line.
struct AgentJobs: View {
    let model: Model

    struct Kind: Identifiable {
        let name: String, count: Int, waiting: Int, bytes: UInt64
        var id: String { name }
    }

    var body: some View {
        let kinds = Dictionary(grouping: model.agentJobs, by: \.name).map { name, js in
            Kind(name: name, count: js.count, waiting: js.filter { $0.state == .paused }.count, bytes: js.reduce(0) { $0 + $1.footprint })
        }.sorted { ($0.waiting, $0.bytes) > ($1.waiting, $1.bytes) }
        let waiting = kinds.reduce(0) { $0 + $1.waiting }
        let waitWord = model.enforcing ? "waiting" : "would wait"

        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            SectionTitle(title: "Agent jobs", detail: waiting > 0 ? "\(waiting) \(waitWord)" : nil)
            if model.governor == nil {
                Text("Another Headroom is already running, so this one is standing by.")
                    .font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
            } else if kinds.isEmpty {
                Text("Nothing heavy right now. Renders, builds and tests that Claude starts show up here.")
                    .font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(kinds.prefix(4)) { k in
                    let running = k.count - k.waiting
                    HStack(spacing: Theme.Space.s2) {
                        Image(systemName: k.waiting > 0 ? "pause.circle" : "play.circle.fill")
                            .foregroundStyle(k.waiting > 0 ? Theme.warning : Theme.success)
                        Text(k.name).font(.ui(Theme.Size.small)).lineLimit(1)
                        if k.count > 1 { Text("×\(k.count)").font(.ui(Theme.Size.small, .semibold)) }
                        Text(k.waiting == 0 ? "running" : running == 0 ? waitWord : "\(running) running, \(k.waiting) \(waitWord)")
                            .font(.ui(Theme.Size.caption))
                            .foregroundStyle(k.waiting > 0 ? Theme.warning : Theme.inkMuted)
                            .lineLimit(1)
                        Spacer(minLength: Theme.Space.s2)
                        Text(formatBytes(k.bytes)).font(.ui(Theme.Size.small)).fixedSize()
                    }
                    .frame(minHeight: 24)
                    .accessibilityElement(children: .combine)
                }
                if kinds.count > 4 {
                    Text("and \(kinds.count - 4) more kinds").font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                }
            }
        }
    }
}

/// Which Claude chat is holding memory, by the name you see in the sidebar. Each total counts the
/// session and everything it started: builds, dev servers, test browsers, renders.
/// Finished chats close on their own; the line under the list says how many and what that freed.
struct Chats: View {
    let model: Model
    let sessions: [SessionUse]

    var body: some View {
        if !sessions.isEmpty || model.closedChats > 0 {
            VStack(alignment: .leading, spacing: Theme.Space.s1) {
                SectionTitle(title: "Claude chats")
                ForEach(sessions) { s in
                    Row(title: s.name, detail: s.finishedSince != nil ? "finished" : s.processes > 1 ? "\(s.processes) processes" : nil, value: formatBytes(s.bytes))
                }
                if model.closedChats > 0 {
                    Text("Closed \(model.closedChats) finished chat\(model.closedChats == 1 ? "" : "s"), freed \(formatBytes(model.closedBytes)). Each reopens when you click it.")
                        .font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Projects and apps in one list: both answer "what's using my memory?".
struct TopUsers: View {
    let model: Model
    let groups: [HeadroomCore.Group]
    @State private var open: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.s1) {
                SectionTitle(title: "Using the most")
                ForEach(groups) { g in
                    if g.kind == .project { project(g) } else { app(g) }
                }
            }
        }
    }

    private func project(_ g: HeadroomCore.Group) -> some View {
        let isOpen = open.contains(g.id)
        return VStack(alignment: .leading, spacing: Theme.Space.s1) {
            Button {
                withAnimation(Theme.motion(reduceMotion)) { open.formSymmetricDifference([g.id]) }
            } label: {
                HStack(spacing: Theme.Space.s2) {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .rotationEffect(.degrees(isOpen ? 90 : 0)).foregroundStyle(Theme.inkMuted).frame(width: 16)
                    Row(title: g.title, detail: "project", value: formatBytes(g.bytes))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Hide what's running" : "Show what's running")
            if isOpen {
                ForEach(g.members.filter { $0.proc.footprint > 5 << 20 }.prefix(5)) { m in
                    HStack(spacing: Theme.Space.s2) {
                        Row(title: m.label, detail: m.session, value: formatBytes(m.proc.footprint), small: true)
                        if m.label != "Claude Code session" && m.label != "Shell" {
                            Button("Stop") { model.stopProcs([m.proc]) }.buttonStyle(QuietButton())
                        }
                    }
                    .padding(.leading, 24)
                }
            }
        }
    }

    private func app(_ g: HeadroomCore.Group) -> some View {
        HStack(spacing: Theme.Space.s2) {
            Group {
                if let icon = icon(g) { Image(nsImage: icon).resizable() } else { Color.clear }
            }
            .frame(width: 16, height: 16)
            Row(title: g.title, detail: nil, value: formatBytes(g.bytes))
        }
    }

    private func icon(_ g: HeadroomCore.Group) -> NSImage? {
        guard let path = g.members.first?.proc.path, let r = path.range(of: ".app/") else { return nil }
        return NSWorkspace.shared.icon(forFile: String(path[..<r.lowerBound]) + ".app")
    }
}

/// Settings live in their own window: rarely changed, and they need room for full labels.
struct Footer: View {
    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            SettingsLink { Text("Settings…") }
                .buttonStyle(QuietButton())
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate() })
            Spacer()
            Button("Quit Headroom") { confirmQuit() }.buttonStyle(QuietButton())
        }
    }
}

struct SettingsView: View {
    let model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s5) {
            setting("Hold back crowds",
                    "When an agent starts many copies of something at once, extra copies wait until there's memory for them, instead of pushing your Mac into swap. Your own sessions and single jobs are never held. Off means Headroom only watches and writes what it would do to ~/Library/Logs/Headroom.log.",
                    Binding(get: { model.enforcing }, set: { model.enforcing = $0 }))
            setting("Close finished chats",
                    "Close a Claude chat 30 minutes after it finishes, if nothing it started is still running. It reopens with its full history when you click it, after a second or two. While closed, it can't be reached from your phone.",
                    Binding(get: { model.closeChats }, set: { model.closeChats = $0 }))
            setting("Stop leftovers automatically",
                    "When memory gets tight, stop dev processes that have sat idle for 10 minutes after whatever started them closed.",
                    Binding(get: { model.autopilot }, set: { model.autopilot = $0 }))
            setting("Keep Headroom running",
                    "Start at login, and restart within seconds if Headroom ever crashes, so a waiting job is never left paused.",
                    Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
        }
        .padding(Theme.Space.s5)
        .frame(width: 440)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
    }

    private func setting(_ title: String, _ detail: String, _ isOn: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s1) {
            Switch(title, isOn: isOn)
            Text(detail).font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Building blocks

struct Row: View {
    let title: String
    let detail: String?
    let value: String
    var small = false

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            // Show the detail only if it fits whole; never a clipped fragment.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.s2) { titleText; detailText.fixedSize() }
                HStack(spacing: Theme.Space.s2) { titleText.fixedSize(); detailText }
                titleText
            }
            Spacer(minLength: Theme.Space.s2)
            Text(value).font(.ui(Theme.Size.small)).foregroundStyle(small ? Theme.inkMuted : Theme.ink)
                .lineLimit(1).fixedSize().layoutPriority(2) // numbers never shrink or wrap
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(title).font(.ui(Theme.Size.small)).foregroundStyle(small ? Theme.inkMuted : Theme.ink).lineLimit(1)
    }

    @ViewBuilder private var detailText: some View {
        if let detail, !detail.isEmpty {
            Text(detail).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted).lineLimit(1)
        }
    }
}

struct Switch: View {
    let title: String
    let isOn: Binding<Bool>
    init(_ title: String, isOn: Binding<Bool>) { self.title = title; self.isOn = isOn }

    var body: some View {
        Toggle(isOn: isOn) { Text(title).font(.ui(Theme.Size.body, .semibold)) }
            .toggleStyle(TokenSwitch())
    }
}

/// A switch drawn from the tokens: on is a filled ink track, off is an outlined empty one,
/// so the state reads from shape and fill, not colour alone. Takes effect immediately.
struct TokenSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { SwitchBody(configuration: configuration) }

    struct SwitchBody: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let on = configuration.isOn
            Button { withAnimation(Theme.motion(reduceMotion)) { configuration.isOn.toggle() } } label: {
                HStack(spacing: Theme.Space.s3) {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                    ZStack(alignment: on ? .trailing : .leading) {
                        Capsule().fill(on ? Theme.ink : Theme.surfaceSunken)
                            .overlay(Capsule().strokeBorder(Theme.borderStrong, lineWidth: on ? 0 : 1))
                        Circle().fill(on ? Theme.surface : Theme.borderStrong).padding(3)
                    }
                    .frame(width: 36, height: 20)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(on ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
        }
    }
}

/// The one accent on the screen. Dark text on the accent, because white on orange fails contrast.
struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(Theme.Size.small, .semibold))
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, Theme.Space.s3)
            .frame(minHeight: 32)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: Theme.Radius.button))
    }
}

struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(Theme.Size.small))
            .padding(.horizontal, Theme.Space.s2)
            .frame(minHeight: 24)
            .background(configuration.isPressed ? Theme.surfaceSunken : Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.button))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.button).stroke(Theme.borderStrong, lineWidth: 1))
    }
}

/// Quitting releases every waiting job at once, which can itself cause swapping. Say so first.
@MainActor func confirmQuit() {
    let waiting = Model.shared?.agentJobs.filter { $0.state == .paused }.count ?? 0
    guard waiting > 0 else { NSApp.terminate(nil); return }
    let alert = NSAlert()
    alert.messageText = "\(waiting) agent job\(waiting == 1 ? " is" : "s are") waiting their turn"
    alert.informativeText = "If you quit, they'll all start at once, and your Mac may slow down while they run."
    alert.addButton(withTitle: "Keep Headroom running")
    alert.addButton(withTitle: "Quit anyway")
    NSApp.activate()
    if alert.runModal() == .alertSecondButtonReturn { NSApp.terminate(nil) }
}
