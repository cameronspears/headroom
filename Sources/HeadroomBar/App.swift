import AppKit
import HeadroomCore
import SwiftUI

@main
struct HeadroomApp: App {
    @State private var model: Model

    init() {
        Theme.registerFonts()
        let args = CommandLine.arguments
        if args.contains("--install") {
            // Register the login agent; launchd then starts the real, supervised copy.
            do { try LoginAgent.install(); print("Installed: Headroom starts at login and is running now.") }
            // Non-zero, so install.sh stops instead of saying it's running when nothing is.
            catch { print("Could not register: \(error.localizedDescription)"); exit(1) }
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
            // launchd restarts its copy only after a failed exit, so a slow handover leaves with 75 ("try again later")
            // and launchd tries again in about 10 seconds. With 0, Headroom stayed gone once the other copy quit.
            if another() { exit(LoginAgent.startedByLaunchd ? 75 : 0) }
            // Opened by hand after a Quit: let launchd run Headroom instead, so a crash is restarted and no held job
            // is left frozen. If launchd won't, this copy carries on.
            if !LoginAgent.startedByLaunchd, LoginAgent.isInstalled, LoginAgent.kickstart() { exit(0) }
        }
        // Made only now: `--install` and `--uninstall` used to build it first, and took the watcher's lock from the
        // copy launchd had just started.
        let model = Model(live: !args.contains("--snapshot"))
        _model = State(initialValue: model)
        snapshotIfAsked(model)
    }

    var body: some Scene {
        MenuBarExtra {
            Panel(model: model)
                .onAppear { model.popoverOpen = true }
                .onDisappear { model.popoverOpen = false }
        } label: {
            let l = model.menuLabel
            Image(systemName: l.health.symbol).accessibilityHidden(true)
            Text(l.free).accessibilityLabel("\(l.health.word), \(l.free) free")
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView(model: model) }
    }
}

struct MenuLabel: Equatable { let health: Health; let free: String }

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
    var tint: Color { switch self { case .roomy: Theme.successTint; case .tight: Theme.warningTint; case .out: Theme.dangerTint } }
}

/// Miniature meter glyph: a horizontal trough with a Glacier blue threshold tick — Headroom's own mark.
struct HeadroomMark: View {
    var body: some View {
        ZStack(alignment: .leading) {
            Theme.fillet(2)
                .fill(Theme.surfaceSunken)
                .overlay(Theme.fillet(2).strokeBorder(Theme.borderStrong, lineWidth: 1))
                .frame(width: 16, height: 8)
            Theme.fillet(1)
                .fill(Theme.ink)
                .frame(width: 8, height: 4)
                .offset(x: 2)
            Rectangle()
                .fill(Theme.accent)
                .frame(width: 2, height: 12)
                .offset(x: 11)
        }
        .frame(width: 16, height: 12)
        .accessibilityHidden(true)
    }
}

/// Top instrument nameplate: brand mark on the left, live status annunciator pill on the right.
struct FaceplateHeader: View {
    let model: Model

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            HStack(spacing: Theme.Space.s2) {
                HeadroomMark()
                Text("HEADROOM")
                    .font(.ui(Theme.Size.caption, .semibold))
                    .tracking(1.0)
                    .foregroundStyle(Theme.inkMuted)
                if !model.isGoverning {
                    Text("STANDBY")
                        .font(.ui(Theme.Size.caption, .medium))
                        .tracking(0.6)
                        .foregroundStyle(Theme.inkMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.surfaceSunken, in: Theme.fillet(Theme.Radius.sm))
                } else if !model.enforcing {
                    Text("WATCH")
                        .font(.ui(Theme.Size.caption, .medium))
                        .tracking(0.6)
                        .foregroundStyle(Theme.inkMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.surfaceSunken, in: Theme.fillet(Theme.Radius.sm))
                }
            }
            Spacer(minLength: Theme.Space.s2)
            Label(model.health.word, systemImage: model.health.symbol)
                .font(.ui(Theme.Size.caption, .semibold))
                .foregroundStyle(model.health.color)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Theme.Space.s2)
                .padding(.vertical, 3)
                .background(model.health.tint, in: Theme.fillet(Theme.Radius.sm))
                .overlay(Theme.fillet(Theme.Radius.sm).strokeBorder(model.health.color.opacity(0.28), lineWidth: 1))
        }
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Theme.border).frame(height: 1)
    }
}

struct Panel: View {
    let model: Model
    @State private var middleHeight: CGFloat = 0

    var body: some View {
        let r = model.report
        let topGroups = Array(r.groups.filter { $0.kind != .other }.prefix(5))
        let sessions = Array(r.sessions.prefix(5))
        // The middle scrolls once it would push Settings and Quit below the bottom of the screen.
        let maxMiddle = max(200, (NSScreen.main?.visibleFrame.height ?? 800) - 340)
        VStack(alignment: .leading, spacing: Theme.Space.s4) {
            FaceplateHeader(model: model)
            MemoryMap(model: model)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.s4) {
                    if !r.leftovers.isEmpty { LeftoversCard(model: model) }
                    if !model.batches.isEmpty {
                        Hairline()
                        Batches(batches: model.batches)
                    }
                    Hairline()
                    AgentJobs(model: model)
                    if !sessions.isEmpty || model.closedChats > 0 {
                        Hairline()
                        Chats(model: model, sessions: sessions)
                    }
                    if !topGroups.isEmpty {
                        Hairline()
                        TopUsers(model: model, groups: topGroups)
                    }
                }
                .padding(.top, 2)
                .padding(.bottom, 6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { middleHeight = $0 }
            }
            .frame(height: min(middleHeight, maxMiddle))
            .scrollBounceBehavior(.basedOnSize)
            Hairline()
            Footer()
        }
        .padding(Theme.Space.s4)
        .frame(width: 368)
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

// MARK: - Calibrated Headroom Meter: the whole Mac's memory as a precision studio instrument.

private struct NeedleCap: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

struct MemoryMap: View {
    let model: Model

    var body: some View {
        let s = model.report.status
        let agent = min(model.agentBytes, s.totalBytes)
        let squeezed = min(s.compressedBytes, s.totalBytes - agent)
        let free = min(s.availableBytes, s.totalBytes - agent - squeezed)
        let apps = s.totalBytes - agent - squeezed - free
        let totalGB = Int((Double(s.totalBytes) / Double(1 << 30)).rounded())
        // On standby nothing is watched, so agent jobs are unknown, not zero.
        let parts: [(String, String, Color)] = [
            ("Apps", formatBytes(apps), Theme.inkMuted), ("Agent jobs", !model.isGoverning ? "—" : formatBytes(agent), Theme.ink),
            ("Squeezed", formatBytes(squeezed), Theme.borderStrong), ("Free", formatBytes(free), Theme.surfaceSunken),
        ]
        let sizes = [apps, agent, squeezed, free]
        let holdFraction = 1 - CGFloat(holdLine) / CGFloat(max(s.totalBytes, 1))

        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            VStack(alignment: .leading, spacing: Theme.Space.s3) {
                // Hero readout: big Spears Sans figure grounded against total RAM.
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s2) {
                    Text(formatBytes(s.availableBytes))
                        .font(.ui(Theme.Size.hero, .bold))
                        .tracking(-0.8)
                    Text("free of \(totalGB) GB")
                        .font(.ui(Theme.Size.small))
                        .foregroundStyle(Theme.inkMuted)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)

                // Recessed calibrated meter trough with protected reserve zone and Glacier blue threshold needle.
                VStack(spacing: Theme.Space.s1) {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let holdX = max(4, min(w - 4, w * holdFraction))
                        ZStack(alignment: .leading) {
                            // Sunken trough + tinted headroom reserve zone on the right of the hold line.
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Theme.surfaceSunken)
                                Rectangle()
                                    .fill(Theme.accentTint)
                                    .frame(width: max(0, w - holdX))
                                    .offset(x: holdX)
                                HStack(spacing: 2) {
                                    ForEach(0..<3, id: \.self) { i in
                                        let segW = w * CGFloat(sizes[i]) / CGFloat(max(s.totalBytes, 1))
                                        if segW > 0.5 {
                                            Rectangle().fill(parts[i].2).frame(width: max(1, segW - 2))
                                        }
                                    }
                                }
                            }
                            .frame(height: 14)
                            .clipShape(Theme.fillet(Theme.Radius.sm))
                            .overlay(Theme.fillet(Theme.Radius.sm).strokeBorder(Theme.borderStrong, lineWidth: 1))
                            .offset(y: 4)

                            // Calibrated Glacier blue hold-line needle with triangular index cap.
                            VStack(spacing: 0) {
                                NeedleCap()
                                    .fill(Theme.accent)
                                    .frame(width: 8, height: 5)
                                Rectangle()
                                    .fill(Theme.accent)
                                    .frame(width: 2, height: 18)
                            }
                            .offset(x: holdX - 4, y: 0)
                        }
                    }
                    .frame(height: 24)
                    .accessibilityHidden(true)

                    // Graduated GB scale ticks positioned at exact 0%, 25%, 50%, 75%, 100% of the meter width.
                    let ticks = scaleTicks(totalGB: totalGB)
                    GeometryReader { geo in
                        let w = geo.size.width
                        ZStack(alignment: .topLeading) {
                            ForEach(Array(ticks.enumerated()), id: \.offset) { idx, label in
                                let frac = CGFloat(idx) / CGFloat(max(ticks.count - 1, 1))
                                let x = frac * w
                                Rectangle()
                                    .fill(idx == 0 || idx == ticks.count - 1 ? Theme.borderStrong : Theme.border)
                                    .frame(width: 1, height: 4)
                                    .offset(x: idx == ticks.count - 1 ? w - 1 : x)
                                Text(label)
                                    .font(.ui(Theme.Size.caption))
                                    .foregroundStyle(Theme.inkMuted)
                                    .fixedSize()
                                    .position(
                                        x: idx == 0 ? 5 : idx == ticks.count - 1 ? w - 17 : x,
                                        y: 13
                                    )
                            }
                        }
                    }
                    .frame(height: 20)
                    .accessibilityHidden(true)
                }

                Hairline()

                Grid(alignment: .leading, horizontalSpacing: Theme.Space.s4, verticalSpacing: Theme.Space.s2) {
                    GridRow { legend(parts[0]); legend(parts[1]) }
                    GridRow { legend(parts[2]); legend(parts[3]) }
                }
            }
            .padding(Theme.Space.s3)
            .spearsCard()

            Text(footnote(s)).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func scaleTicks(totalGB: Int) -> [String] {
        guard totalGB >= 4 else { return ["0", "\(totalGB) GB"] }
        let q = totalGB / 4
        return ["0", "\(q)", "\(q * 2)", "\(q * 3)", "\(totalGB) GB"]
    }

    private func legend(_ p: (String, String, Color)) -> some View {
        HStack(spacing: Theme.Space.s2) {
            Theme.fillet(2).fill(p.2).frame(width: 10, height: 10)
                .overlay(Theme.fillet(2).stroke(Theme.borderStrong, lineWidth: p.0 == "Free" ? 1 : 0))
            Text(p.0).font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
            Text(p.1).font(.ui(Theme.Size.small, .medium))
                .accessibilityLabel(p.1 == "—" ? "not watched" : p.1)
        }
        .accessibilityElement(children: .combine)
    }

    /// The governor lets a crowd's copies use 80% of free memory, less the reserve (Governor.plannable). So holding
    /// starts when free memory would fall to the reserve divided by 0.8, and sooner while macOS squeezes other apps.
    private var holdLine: UInt64 { model.reserveBytes * 5 / 4 }

    private func footnote(_ s: MemoryStatus) -> String {
        let disk = s.swapUsedBytes > 0 ? " \(formatBytes(s.swapUsedBytes)) is on disk." : ""
        return "Crowds of agent jobs wait before free memory drops past the marker at \(formatBytes(holdLine)), and sooner if macOS starts squeezing apps.\(disk)"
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
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    Text("\(list.count) leftover\(list.count == 1 ? "" : "s") holding \(formatBytes(total))")
                        .font(.ui(Theme.Size.body, .semibold))
                    Text("Still running, but nothing is using \(list.count == 1 ? "it" : "them").")
                        .font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
                }
            }
            ForEach(list.prefix(3)) { l in
                VStack(alignment: .leading, spacing: 0) {
                    Row(title: l.root.label, detail: l.project, value: formatBytes(l.bytes))
                    Text(l.reason).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Spacer()
                let stopping = model.isStopping(list.map(\.root.proc))
                Button(stopping ? "Stopping…" : "Stop leftovers") { model.stop(list) }
                    .buttonStyle(PrimaryButton())
                    .disabled(stopping)
            }
        }
        .padding(Theme.Space.s3)
        .spearsCard(fill: Theme.warningTint, border: Theme.warning.opacity(0.35))
    }
}

/// Batches started with `headroom run`: progress at a glance.
struct Batches: View {
    let batches: [Runner.Status]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            SectionTitle(title: "Batches")
            ForEach(batches, id: \.pid) { b in
                let label = Text(b.label).font(.ui(Theme.Size.small, .semibold)).lineLimit(1)
                let progress = Text("\(b.done) of \(b.total) done · \(b.running) running").font(.ui(Theme.Size.caption))
                    .foregroundStyle(Theme.inkMuted).fixedSize()
                let eta = b.eta.map { Text("about \(Runner.duration($0)) left").font(.ui(Theme.Size.caption)).fixedSize() }
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    // One line when it all fits, otherwise the progress words get their own line: never a clipped "4 run…".
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Theme.Space.s2) { label.fixedSize(); progress; Spacer(minLength: Theme.Space.s2); eta }
                        VStack(alignment: .leading, spacing: Theme.Space.s1) {
                            HStack(spacing: Theme.Space.s2) { label; Spacer(minLength: Theme.Space.s2); eta }
                            progress
                        }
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
            if !model.isGoverning {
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
                            .accessibilityHidden(true)
                        Text(k.name).font(.ui(Theme.Size.small)).lineLimit(1)
                        if k.count > 1 {
                            Text("×\(k.count)").font(.ui(Theme.Size.small, .semibold)).accessibilityLabel("\(k.count) copies")
                        }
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
                    Text("and \(kinds.count - 4) more kind\(kinds.count == 5 ? "" : "s")").font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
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
                withAnimation(isOpen ? Theme.motionExit(reduceMotion) : Theme.motionEnter(reduceMotion)) {
                    open.formSymmetricDifference([g.id])
                }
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
                            // Its whole tree, as leftovers are: stopping only the top left its workers running.
                            let stopping = model.isStopping([m.proc])
                            Button(stopping ? "Stopping…" : "Stop") { model.stopProcs(model.report.tree(of: m.proc)) }
                                .buttonStyle(QuietButton())
                                .disabled(stopping)
                                .accessibilityLabel("Stop \(m.label)")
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
            .accessibilityHidden(true) // the name beside it says the same
            Row(title: g.title, detail: nil, value: formatBytes(g.bytes))
        }
    }

    /// The outermost bundle, ".app/" or Chrome's ".app.bundle/", as Classify names the app.
    private func icon(_ g: HeadroomCore.Group) -> NSImage? {
        guard let path = g.members.first?.proc.path,
              let r = [".app/", ".app.bundle/"].compactMap({ path.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound })
        else { return nil }
        return NSWorkspace.shared.icon(forFile: String(path[..<r.upperBound].dropLast()))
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
        VStack(alignment: .leading, spacing: Theme.Space.s4) {
            HStack(spacing: Theme.Space.s2) {
                HeadroomMark()
                Text("HEADROOM · SETTINGS")
                    .font(.ui(Theme.Size.caption, .semibold))
                    .tracking(1.0)
                    .foregroundStyle(Theme.inkMuted)
            }
            Hairline()
            setting("Hold back crowds",
                    "When an agent starts many copies of something at once, extra copies wait until there's memory for them, instead of pushing your Mac into swap. Your own sessions and single jobs are never held. Off means Headroom only watches and writes what it would do to ~/Library/Logs/Headroom.log.",
                    Binding(get: { model.enforcing }, set: { model.enforcing = $0 }))
            Hairline()
            setting("Close finished chats",
                    "Close a Claude chat 30 minutes after it finishes, if nothing it started is still running. It reopens with its full history when you click it, after a second or two. While closed, it can't be reached from your phone.",
                    Binding(get: { model.closeChats }, set: { model.closeChats = $0 }))
            Hairline()
            setting("Stop leftovers automatically",
                    "When memory gets tight, stop dev processes that have sat idle for 10 minutes after whatever started them closed.",
                    Binding(get: { model.autopilot }, set: { model.autopilot = $0 }))
            Hairline()
            setting("Keep Headroom running",
                    "Start at login, and restart within seconds if Headroom ever crashes, so a waiting job is never left paused. Turning this off quits Headroom now.",
                    Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            if let error = model.loginError {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.ui(Theme.Size.small)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .onAppear { AccessibilityNotification.Announcement(error).post() }
            }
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
            Button { withAnimation(Theme.motionMicro(reduceMotion)) { configuration.isOn.toggle() } } label: {
                HStack(spacing: Theme.Space.s3) {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                    ZStack(alignment: on ? .trailing : .leading) {
                        Capsule().fill(on ? Theme.accent : Theme.surfaceSunken)
                            .overlay(Capsule().strokeBorder(on ? Theme.accentBorder : Theme.borderStrong, lineWidth: 1))
                        Circle().fill(on ? Theme.onAccent : Theme.ink)
                            .frame(width: 16, height: 16)
                            .padding(3)
                    }
                    .frame(width: 40, height: 22)
                    .padding(.trailing, 2)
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

/// Tactile machined primary button: Glacier blue accent with Spears squircle fillet,
/// crisp 1px border, subtle top inner highlight (`--bevel-top`), and physical 2px bottom lip (`--shadow-press-accent`).
struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let pressed = configuration.isPressed
            let shape = Theme.fillet(Theme.Radius.button)
            configuration.label
                .font(.ui(Theme.Size.small, .semibold))
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, Theme.Space.s4)
                .frame(minHeight: 36)
                .background(
                    ZStack {
                        if !pressed {
                            shape.fill(Theme.pressLipAccent).offset(y: 2)
                        }
                        shape.fill(Theme.accent)
                    }
                )
                .overlay(
                    Theme.fillet(Theme.Radius.button - 1)
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: Theme.bevelAccent, location: 0),
                                    .init(color: Theme.bevelAccent.opacity(0), location: 0.35),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .padding(1)
                )
                .overlay(shape.strokeBorder(Theme.accentBorder, lineWidth: 1))
                .offset(y: pressed ? 1 : 0)
                .scaleEffect(pressed ? 0.985 : 1)
                .animation(Theme.motionMicro(reduceMotion), value: pressed)
        }
    }
}

/// Tactile machined secondary button: 32px dense desktop height, Spears squircle fillet,
/// crisp 1px `--border-strong` edge, top inner highlight, and physical 2px bottom lip (`--shadow-press`).
struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let pressed = configuration.isPressed
            let shape = Theme.fillet(Theme.Radius.button)
            configuration.label
                .font(.ui(Theme.Size.small, .semibold))
                .padding(.horizontal, Theme.Space.s3)
                .frame(minHeight: 32)
                .background(
                    ZStack {
                        if !pressed {
                            shape.fill(Theme.pressLip).offset(y: 2)
                        }
                        shape.fill(pressed ? Theme.surfaceSunken : Theme.surfaceRaised)
                    }
                )
                .overlay(
                    Theme.fillet(Theme.Radius.button - 1)
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: Theme.bevelButton, location: 0),
                                    .init(color: Theme.bevelButton.opacity(0), location: 0.35),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .padding(1)
                )
                .overlay(shape.strokeBorder(Theme.borderStrong, lineWidth: 1))
                .offset(y: pressed ? 1 : 0)
                .scaleEffect(pressed ? 0.985 : 1)
                .animation(Theme.motionMicro(reduceMotion), value: pressed)
        }
    }
}

@MainActor func confirmQuit() { if okToLetJobsGo(action: "Quit anyway") { NSApp.terminate(nil) } }

/// Stopping this copy (Quit, or the "Keep Headroom running" switch) releases every waiting job at once, which can
/// itself cause swapping. Say so first. Watch-only mode holds nothing, so there's nothing to warn about.
@MainActor func okToLetJobsGo(action: String) -> Bool {
    guard let model = Model.shared, model.enforcing else { return true }
    let waiting = model.agentJobs.filter { $0.state == .paused }.count
    guard waiting > 0 else { return true }
    let alert = NSAlert()
    alert.messageText = "\(waiting) agent job\(waiting == 1 ? " is" : "s are") waiting their turn"
    alert.informativeText = "If Headroom stops now, they'll all start at once, and your Mac may slow down while they run."
    alert.addButton(withTitle: "Keep them waiting")
    alert.addButton(withTitle: action)
    NSApp.activate()
    return alert.runModal() == .alertSecondButtonReturn
}
