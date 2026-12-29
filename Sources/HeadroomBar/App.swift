import AppKit
import HeadroomCore
import SwiftUI

@main
struct HeadroomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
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
        AppDelegate.pendingModel = model
    }

    var body: some Scene {
        Settings { SettingsView(model: model) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var pendingModel: Model?
    private var menuBar: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !CommandLine.arguments.contains("--snapshot"), let model = Self.pendingModel else { return }
        let controller = MenuBarController(model: model)
        controller.start()
        menuBar = controller
    }
}

struct MenuLabel: Equatable { let health: Health; let free: String; var cpu = false }

/// The one-line answer to "is my Mac OK?". Each state has its own word, icon shape and color.
enum Health {
    case roomy, tight, out, critical

    init(status: MemoryStatus, reserve: UInt64, swapping: Bool) {
        if swapping { self = .out }
        else if status.pressure == .critical { self = .critical }
        else if status.pressure != .normal || status.availableBytes < reserve { self = .tight }
        else { self = .roomy }
    }

    var word: String {
        switch self {
        case .roomy: "Memory OK"
        case .tight: "Low memory"
        case .out: "Swapping to disk"
        case .critical: "Memory critical"
        }
    }
    var symbol: String {
        switch self {
        case .roomy: "checkmark.circle.fill"
        case .tight: "exclamationmark.triangle.fill"
        case .out, .critical: "xmark.octagon.fill"
        }
    }
    var color: Color { switch self { case .roomy: Theme.success; case .tight: Theme.warning; case .out, .critical: Theme.danger } }
}

/// Keep memory and the controls visible while a long list of jobs scrolls.
struct Panel: View {
    let model: Model
    var onOpenSettings: () -> Void = {}
    @State var showsDetails = false
    @State private var middleHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 150

    var body: some View {
        let r = model.report
        let topGroups = Array(r.groups.filter { $0.kind != .other }.prefix(5))
        let sessions = Array(r.sessions.prefix(5))
        let chrome = headerHeight + 1 + Footer.height + MenuBarController.topGap + MenuBarController.shadowBottom
        let maxMiddle = (NSScreen.main?.visibleFrame.height ?? 800) - chrome - Theme.Space.s2
        VStack(spacing: 0) {
            VStack(spacing: Theme.Space.s4) {
                FaceplateHeader(model: model)
                MemoryMap(model: model, showsDetails: $showsDetails)
                if showsDetails { MemoryDetails(model: model) }
            }
            .padding(.top, Theme.Space.inset)
            .padding(.bottom, Theme.Space.s4)
            .padding(.horizontal, Theme.Space.inset)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

            Hairline().padding(.horizontal, Theme.Space.inset)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.s4) {
                    if !model.batches.isEmpty { Batches(batches: model.batches) }
                    AgentJobs(model: model)
                    if !r.leftovers.isEmpty { LeftoversCard(model: model) }
                    if !sessions.isEmpty || model.closedChats > 0 {
                        Chats(model: model, sessions: sessions)
                    }
                    if !topGroups.isEmpty {
                        TopUsers(model: model, groups: topGroups)
                    }
                }
                .padding(.horizontal, Theme.Space.inset)
                .padding(.vertical, Theme.Space.s4)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { middleHeight = $0 }
            }
            .frame(height: min(middleHeight, max(100, maxMiddle)))
            .scrollBounceBehavior(.basedOnSize)
            Footer(onOpenSettings: onOpenSettings)
        }
        .frame(width: MenuBarController.cardWidth)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Theme.border).frame(height: 1).accessibilityHidden(true)
    }
}

struct FaceplateHeader: View {
    let model: Model

    var body: some View {
        let health = model.health
        let title = Text("Headroom")
            .font(.ui(Theme.Size.body, .semibold))
            .tracking(-0.32)
            .accessibilityAddTraits(.isHeader)
        HStack(spacing: 0) {
            if model.isGoverning && model.enforcing {
                title
            } else {
                let mode = Text(model.isGoverning ? "Watch only" : "Standby")
                    .font(.ui(Theme.Size.caption))
                    .foregroundStyle(Theme.inkMuted)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.s2) { title; mode }
                    VStack(alignment: .leading, spacing: 2) { title; mode }
                }
            }
            Spacer(minLength: Theme.Space.s2)
            HStack(spacing: 5) {
                Image(systemName: health.symbol)
                    .foregroundStyle(health.color)
                    .accessibilityHidden(true)
                Text(health.word)
                    .foregroundStyle(health == .roomy ? Theme.inkMuted : health.color)
            }
            .font(.ui(Theme.Size.caption, .medium))
            .fixedSize()
        }
    }
}

// MARK: - Memory

private extension Model {
    // Governor.plannable budgets 80% of free memory before subtracting the reserve.
    var queueThreshold: UInt64? { isGoverning && enforcing ? reserveBytes * 5 / 4 : nil }
}

struct MemoryMap: View {
    let model: Model
    @Binding var showsDetails: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let s = model.report.status
        let total = max(s.totalBytes, 1)
        let free = formatBytes(s.availableBytes)
        let capacity = "free of \(Int((Double(s.totalBytes) / Double(1 << 30)).rounded())) GB"
        Button { showsDetails.toggle() } label: {
            VStack(spacing: Theme.Space.s2) {
                HStack(spacing: Theme.Space.s2) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s2) {
                        Text(free)
                            .font(.ui(Theme.Size.hero, .heading))
                            .tracking(-Theme.Size.hero / 64)
                        Text(capacity)
                            .font(.ui(Theme.Size.small))
                            .foregroundStyle(Theme.inkMuted)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .rotationEffect(.degrees(showsDetails ? 180 : 0))
                        .animation(Theme.motionEnter(reduceMotion), value: showsDetails)
                        .frame(width: 28, height: 28)
                        .background(hovering ? Theme.border : Theme.surfaceSunken, in: Circle())
                }
                MemoryMeter(free: CGFloat(min(s.availableBytes, total)) / CGFloat(total),
                            threshold: showsDetails ? model.queueThreshold.map { CGFloat($0) / CGFloat(total) } : nil)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(showsDetails ? "Hide memory details" : "Show memory details")
        .accessibilityLabel("Memory, \(free) \(capacity)")
        .accessibilityValue(showsDetails ? "Expanded" : "Collapsed")
        .onKeyPress(.return) { showsDetails.toggle(); return .handled }
        .onKeyPress(.rightArrow) { showsDetails = true; return .handled }
        .onKeyPress(.leftArrow) { showsDetails = false; return .handled }
    }
}

/// Marks the same free-memory threshold as the expanded explanation.
private struct MemoryMeter: View {
    let free: CGFloat
    let threshold: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track).frame(height: 7)
                Capsule().fill(Theme.ink).frame(width: width * free, height: 7)
                if let threshold, (0...1).contains(threshold) {
                    Capsule().fill(Theme.ink)
                        .frame(width: 2, height: 15)
                        .background(Capsule().fill(Theme.surface).padding(-1))
                        .offset(x: width * threshold - 1)
                }
            }
            .frame(height: 15)
        }
        .frame(height: 15)
        .accessibilityHidden(true)
    }
}

private struct MemoryDetails: View {
    let model: Model

    var body: some View {
        let s = model.report.status
        let used = s.totalBytes - min(s.availableBytes, s.totalBytes)
        let compressed = min(s.compressedBytes, used)
        let jobs = min(model.agentBytes, used - compressed)
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            detail(model.isGoverning ? "Apps and system" : "Apps, jobs, and system", used - compressed - jobs)
            if model.isGoverning { detail("Agent jobs", jobs) }
            detail("Compressed memory", compressed)
            detail("Swap on disk", s.swapUsedBytes)
            if model.isGoverning {
                Text(model.queueThreshold.map {
                    "Extra jobs may wait at about \(formatBytes($0)) free, or sooner if macOS has to compress more data."
                } ?? "Headroom logs which jobs would wait and lets them all run.")
                    .font(.ui(Theme.Size.caption))
                    .foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.Space.s1)
            }
        }
    }

    private func detail(_ title: String, _ bytes: UInt64?) -> some View {
        HStack {
            Text(title).foregroundStyle(Theme.inkMuted)
            Spacer()
            Text(bytes.map(formatBytes) ?? "Unknown")
        }
        .font(.ui(Theme.Size.small))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Activity

struct SectionTitle: View {
    let title: String
    var detail: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).sectionHeading()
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
        let single = list.count == 1 ? list.first : nil
        let stopping = model.isStopping(list.map(\.root.proc))
        let total = list.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            HStack(spacing: Theme.Space.s2) {
                VStack(alignment: .leading, spacing: Theme.Space.s1) {
                    HStack(spacing: Theme.Space.s2) {
                        Text(single?.root.label ?? "\(list.count) leftovers")
                            .lineLimit(1)
                            .help(single?.root.label ?? "Leftovers")
                            .sectionHeading()
                        Text(formatBytes(total))
                            .font(.ui(Theme.Size.small))
                            .foregroundStyle(Theme.inkMuted)
                            .fixedSize()
                    }
                    if let single {
                        Text([single.project, single.reason].compactMap { $0 }.joined(separator: " · "))
                            .font(.ui(Theme.Size.caption))
                            .foregroundStyle(Theme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button(stopping ? "Stopping…" : single == nil ? "Stop all" : "Stop job") { model.stop(list) }
                    .buttonStyle(PrimaryButton())
                    .fixedSize()
                    .disabled(stopping)
                    .accessibilityLabel(stopping ? "Stopping" : single.map { "Stop \($0.root.label)" } ?? "Stop all \(list.count) leftovers")
            }
            if single == nil {
                ForEach(list) { l in
                    VStack(alignment: .leading, spacing: 2) {
                        Row(title: l.root.label, detail: l.project, value: formatBytes(l.bytes))
                        Text(l.reason).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(Theme.Space.s4)
        .background(Theme.surfaceSunken, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Batches started with `headroom run`: progress at a glance.
struct Batches: View {
    let batches: [Runner.Status]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s2) {
            SectionTitle(title: "Batches")
            ForEach(batches, id: \.pid) { b in
                let label = Text(b.label).sectionHeading().lineLimit(1).help(b.label)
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

        VStack(alignment: .leading, spacing: Theme.Space.s3) {
            if !model.isGoverning {
                SectionTitle(title: "Agent jobs")
                Text("Another copy of Headroom is managing jobs.")
                    .font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
            } else if kinds.isEmpty {
                SectionTitle(title: "Agent jobs", detail: "No heavy jobs running")
            } else {
                SectionTitle(title: "Agent jobs", detail: kinds.count > 1 && waiting > 0 ? "\(waiting) \(waitWord)" : nil)
                ForEach(kinds.prefix(4)) { k in
                    let running = k.count - k.waiting
                    HStack(spacing: Theme.Space.s3) {
                        Image(systemName: k.waiting > 0 ? "hourglass" : "square.stack.3d.up")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 34, height: 34)
                            .background(Theme.surfaceSunken, in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(k.name).font(.ui(Theme.Size.small, .medium)).lineLimit(1).help(k.name)
                            Text(k.waiting == 0 ? "\(running) running" : running == 0 ? "\(k.waiting) \(waitWord)" : "\(running) running · \(k.waiting) \(waitWord)")
                                .font(.ui(Theme.Size.caption))
                                .foregroundStyle(Theme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Text(formatBytes(k.bytes)).font(.ui(Theme.Size.small)).fixedSize()
                    }
                    .accessibilityElement(children: .combine)
                }
                if kinds.count > 4 {
                    Text("And \(kinds.count - 4) more job type\(kinds.count == 5 ? "" : "s")")
                        .font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted)
                }
            }
            ForEach(model.cpuAlerts.prefix(3)) { alert in
                Row(title: alert.name, detail: "PID \(alert.id) · \(alert.minutes) min", value: "\(alert.percent)% CPU")
                    .foregroundStyle(Theme.warning)
            }
            if model.report.codexBytes > 0 {
                Row(title: "Codex", detail: "service", value: formatBytes(model.report.codexBytes))
            }
            ForEach(model.report.antigravityChats.prefix(5)) { chat in
                Row(title: chat.name, detail: chat.running ? "running" : "active", value: "Antigravity")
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
                    Text("Closed \(model.closedChats) finished chat\(model.closedChats == 1 ? "" : "s") and freed \(formatBytes(model.closedBytes)). Click a chat to reopen it.")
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
                SectionTitle(title: "Memory by app and project")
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
                        .rotationEffect(.degrees(isOpen ? 90 : 0)).foregroundStyle(Theme.inkMuted).frame(width: 20)
                    Row(title: g.title, detail: "project", value: formatBytes(g.bytes))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            .accessibilityHint(isOpen ? "Hide what's running" : "Show what's running")
            .onKeyPress(.rightArrow) { open.insert(g.id); return .handled }
            .onKeyPress(.leftArrow) { open.remove(g.id); return .handled }
            if isOpen {
                ForEach(g.members.filter { $0.proc.footprint > 5 << 20 }.prefix(5)) { m in
                    HStack(spacing: Theme.Space.s2) {
                        Row(title: m.label, detail: m.session, value: formatBytes(m.proc.footprint), small: true)
                        if m.label != "Claude Code session" && m.label != "Antigravity session" && m.label != "Shell" {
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
                if let icon = icon(g) { Image(nsImage: icon).resizable() } else { Image(systemName: "app").foregroundStyle(Theme.inkMuted) }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true) // the name beside it says the same
            Row(title: g.title, detail: g.helperCount, value: formatBytes(g.bytes))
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
    static let height: CGFloat = 52
    var onOpenSettings: () -> Void = {}

    var body: some View {
        HStack {
            Button { onOpenSettings() } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .buttonStyle(QuietButton())
            Spacer()
            Button("Quit Headroom") { confirmQuit() }
                .buttonStyle(QuietButton())
        }
        .padding(.horizontal, Theme.Space.s3)
        .frame(height: Self.height)
        .overlay(alignment: .top) { Hairline().padding(.horizontal, Theme.Space.inset) }
    }
}

struct SettingsView: View {
    let model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s4) {
            Text("Settings")
                .font(.ui(22, .semibold))
                .tracking(-0.55)
                .accessibilityAddTraits(.isHeader)
            setting("Queue extra jobs",
                    "When an agent starts several copies of a job, run only as many as fit in memory. Turn this off to let them all run and log which ones would wait.",
                    Binding(get: { model.enforcing }, set: { model.enforcing = $0 }))
            Hairline()
            setting("Close finished Claude chats",
                    "Chats close 30 minutes after they finish if their jobs have ended. You can reopen them with full history on your Mac. Closed chats aren’t available on your phone.",
                    Binding(get: { model.closeChats }, set: { model.closeChats = $0 }))
            Hairline()
            setting("Stop leftovers automatically",
                    "When memory runs low, stop jobs that have stayed idle for 10 minutes since their app closed.",
                    Binding(get: { model.autopilot }, set: { model.autopilot = $0 }))
            Hairline()
            setting("Keep Headroom running",
                    "Start at login and restart after a crash. Turning this off quits Headroom now.",
                    Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            if let error = model.loginError {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.ui(Theme.Size.small)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .onAppear { AccessibilityNotification.Announcement(error).post() }
            }
        }
        .padding(Theme.Space.s5)
        .frame(width: 460)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
    }

    private func setting(_ title: String, _ detail: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Theme.Space.s1) {
                Text(title).font(.ui(15, .medium)).tracking(-0.15)
                Text(detail).font(.ui(Theme.Size.small)).foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(TokenSwitch())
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
        .frame(minHeight: small ? 24 : 28)
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(title).font(.ui(Theme.Size.small)).foregroundStyle(small ? Theme.inkMuted : Theme.ink).lineLimit(1)
            .help([title, detail].compactMap { $0 }.joined(separator: " · "))
    }

    @ViewBuilder private var detailText: some View {
        if let detail, !detail.isEmpty {
            Text(detail).font(.ui(Theme.Size.caption)).foregroundStyle(Theme.inkMuted).lineLimit(1)
        }
    }
}

struct TokenSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { SwitchBody(configuration: configuration) }

    struct SwitchBody: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let on = configuration.isOn
            Button { withAnimation(Theme.motionMicro(reduceMotion)) { configuration.isOn.toggle() } } label: {
                HStack(alignment: .top, spacing: Theme.Space.s4) {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                    Capsule()
                        .fill(on ? Theme.ink : Theme.switchOff)
                        .overlay(alignment: on ? .trailing : .leading) {
                            Circle()
                                .fill(on ? Theme.surface : .white)
                                .frame(width: 16, height: 16)
                                .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
                                .padding(2)
                        }
                        .frame(width: 34, height: 20)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(on ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
        }
    }
}

struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(Theme.Size.caption, .medium))
            .foregroundStyle(Theme.surface)
            .padding(.horizontal, 15)
            .frame(minHeight: 30)
            .background(Theme.ink, in: Capsule())
            .opacity(!enabled ? 0.6 : configuration.isPressed ? 0.8 : 1)
            .offset(y: configuration.isPressed && !reduceMotion ? 2 : 0)
            .animation(Theme.motionMicro(reduceMotion), value: configuration.isPressed)
    }
}

struct QuietButton: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(Theme.Size.caption, .medium))
            .foregroundStyle(hovering || configuration.isPressed ? Theme.ink : Theme.inkMuted)
            .padding(.horizontal, Theme.Space.s2)
            .frame(minHeight: 30)
            .background(configuration.isPressed ? Theme.border : hovering ? Theme.surfaceSunken : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.6)
            .onHover { hovering = $0 }
    }
}

@MainActor func confirmQuit() { if okToLetJobsGo(action: "Quit anyway") { NSApp.terminate(nil) } }

/// Stopping this copy (Quit, or the "Keep Headroom running" switch) releases every waiting job at once, which can
/// itself cause swapping. Say so first. Watch-only mode holds nothing, so there's nothing to warn about.
@MainActor func okToLetJobsGo(action: String) -> Bool {
    guard let model = Model.shared, model.enforcing else { return true }
    let waiting = model.agentJobs.filter { $0.state == .paused }.count
    guard waiting > 0 else { return true }
    let alert = waitingAlert(waiting: waiting, action: action)
    NSApp.activate()
    return alert.runModal() == .alertSecondButtonReturn
}

@MainActor private func waitingAlert(waiting: Int, action: String) -> NSAlert {
    let title = "\(waiting) agent job\(waiting == 1 ? " is" : "s are") waiting their turn"
    let detail = "If Headroom stops now, they'll all start at once, and your Mac may slow down while they run."
    // AppKit owns the dialog and its default action. Size the text in the same face as the panel.
    let content = NSHostingView(rootView: VStack(alignment: .leading, spacing: Theme.Space.s2) {
        Text(title).sectionHeading().accessibilityAddTraits(.isHeader)
        Text(detail).font(.ui(Theme.Size.caption)).foregroundStyle(.secondary)
    }
    .frame(width: 228, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true))
    content.setFrameSize(content.fittingSize)

    let alert = NSAlert()
    alert.messageText = ""
    alert.accessoryView = content
    alert.addButton(withTitle: "Keep them waiting")
    alert.addButton(withTitle: action)
    for button in alert.buttons { button.font = Theme.menuFont }
    alert.window.setAccessibilityLabel(title)
    return alert
}
