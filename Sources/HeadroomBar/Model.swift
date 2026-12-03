import AppKit
import HeadroomCore
import Observation
import ServiceManagement
import UserNotifications

@MainActor @Observable
final class Model {
    static weak var shared: Model?
    var report = Report.take()
    var busy = false
    var autopilot = UserDefaults.standard.object(forKey: "autopilot") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autopilot, forKey: "autopilot") }
    }
    /// On by default: chats that finished 30 minutes ago are closed, and reopen when you click them.
    var closeChats = UserDefaults.standard.object(forKey: "closeChats") as? Bool ?? true {
        didSet { if savesSettings { UserDefaults.standard.set(closeChats, forKey: "closeChats") } }
    }
    /// Chats closed since Headroom started, and what they held. Shown under "Claude chats".
    var closedChats = 0
    var closedBytes: UInt64 = 0
    /// Runs Headroom at login and restarts it within seconds if it ever crashes, so a paused job is
    /// never left frozen. Turning it off stops Headroom, which lets every waiting job go first.
    var launchAtLogin = LoginAgent.isInstalled {
        didSet { if launchAtLogin { try? LoginAgent.install() } else { LoginAgent.uninstall() } }
    }
    var popoverOpen = false { didSet { if popoverOpen { refresh() } } }

    /// The governor: holds crowds back so the Mac never swaps. nil while another copy (an older Headroom
    /// still quitting during an update, or `headroom govern`) holds it; Headroom keeps trying every 2 seconds.
    private(set) var governor: Governor?
    var agentJobs: [Governor.Job] = []
    var batches: [Runner.Status] = []
    var reasons: [Int32: String] = [:]
    /// On by default: crowds wait from birth instead of swapping. Off = watch only (decide and log).
    /// A new key, because the old "enforcing" choice was made about the old rules (pausing big jobs mid-run).
    /// The governor's mode is the one source of truth; this mirrors it for the UI and saves your choice.
    var enforcing = UserDefaults.standard.object(forKey: "holdCrowds") as? Bool ?? true {
        didSet {
            governor?.mode = enforcing ? .enforce : .watch
            if savesSettings { UserDefaults.standard.set(enforcing, forKey: "holdCrowds") }
        }
    }
    /// Off for screenshots, so a preview never changes the real app's settings.
    var savesSettings = true
    private var signalSources: [DispatchSourceSignal] = []

    private var pressureSource: DispatchSourceMemoryPressure?
    private var lastCPU: [Int32: UInt64] = [:]

    init() {
        Model.shared = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        // Wake instantly when the kernel says memory is tight, instead of polling hard.
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor in self?.pressureRose() } }
        source.activate()
        pressureSource = source
        // Test hook: lets us run the "memory is tight" path without root.
        DistributedNotificationCenter.default().addObserver(forName: .init("dev.headroom.test-pressure"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pressureRose(force: true) }
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        attachGovernor()
    }

    private func attachGovernor() {
        guard governor == nil, let governor = Governor() else { return }
        self.governor = governor
        governor.mode = enforcing ? .enforce : .watch
        governor.keepOnTime()
        governor.onBirth { [weak self] in MainActor.assumeIsolated { self?.govern() } }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.govern() }
        }
        // Never leave a job frozen: let everything go on quit, logout, or kill.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { governor.resumeAll(reason: "Headroom quit") }
        }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { governor.resumeAll(reason: "Headroom quit"); exit(0) }
            src.resume(); signalSources.append(src)
        }
    }

    @ObservationIgnored private var lastEventCount = 0
    private func govern() {
        guard let governor else { return }
        governor.tick()
        let heavy = governor.jobs.values.filter { $0.peak >= 150 << 20 || $0.state == .paused }
            .sorted { ($0.state == .paused ? 1 : 0, $0.started) < ($1.state == .paused ? 1 : 0, $1.started) }
        // Only redraw when something a person would notice changed.
        struct Shape: Equatable { let pid: Int32; let state: Governor.State; let size: UInt64 }
        func shape(_ js: [Governor.Job]) -> [Shape] { js.map { Shape(pid: $0.pid, state: $0.state, size: $0.footprint >> 26) } }
        if shape(heavy) != shape(agentJobs) { agentJobs = heavy }
        if governor.events.count != lastEventCount {
            lastEventCount = governor.events.count
            for e in governor.events.suffix(20) {
                if let pid = agentJobs.first(where: { e.text.contains($0.name) && $0.state == .paused })?.pid { reasons[pid] = e.text }
            }
        }
    }

    @ObservationIgnored private var ticks = 0
    private func tick() {
        ticks += 1
        attachGovernor()
        // Every 2s while you're looking, every 20s in the background.
        if popoverOpen || ticks % 10 == 0 { refresh() }
        if closeChats, ticks % 30 == 0, report.sessions.contains(where: { $0.shouldClose() }) { closeFinished() }
    }

    /// Off the main thread: closing waits up to 5 s for each chat to exit cleanly.
    private func closeFinished() {
        Task.detached {
            let (closed, freed) = closeFinishedChats()
            await MainActor.run {
                self.closedChats += closed.count; self.closedBytes += freed
                if !closed.isEmpty { self.refresh() }
            }
        }
    }

    /// True when pages were written to swap since the last look.
    private(set) var swapping = false
    var health: Health { Health(status: report.status, reserve: reserveBytes, swapping: swapping) }
    var reserveBytes: UInt64 { governor?.reserveBytes ?? Governor.defaultReserve(report.status.totalBytes) }
    var agentBytes: UInt64 { agentJobs.reduce(0) { $0 + $1.footprint } }

    func refresh() {
        batches = Runner.activeBatches()
        let previous = Dictionary(uniqueKeysWithValues: report.leftovers.flatMap(\.procs).map { ($0.pid, $0.cpuNanos) })
        let before = report.status.swapouts
        report = Report.take()
        swapping = report.status.swapouts > before + 64
        lastCPU = previous
    }

    /// Leftovers that sat idle since the last look and are at least 10 minutes old. Safe to stop unasked.
    private var idleLeftovers: [Leftover] {
        report.leftovers.filter { l in
            guard Date().timeIntervalSince(l.root.proc.started) > 600, let before = lastCPU[l.id] else { return false }
            return l.root.proc.cpuNanos &- before < 200_000_000
        }
    }

    private func pressureRose(force: Bool = false) {
        refresh()
        guard force || report.status.pressure > .normal else { return }
        if autopilot, !idleLeftovers.isEmpty {
            stop(idleLeftovers, announce: "Memory was getting tight, so Headroom stopped")
        } else if let top = report.groups.first(where: { $0.kind == .project }) {
            notify("Memory is getting tight", "\(top.title) is using \(formatBytes(top.bytes)). Open Headroom to free some up.")
        }
    }

    func stop(_ leftovers: [Leftover], announce: String? = nil) {
        stopProcs(leftovers.flatMap(\.procs)) { freed in
            if let announce, freed > 0 {
                self.notify("Freed \(formatBytes(freed))", "\(announce) \(leftovers.count) leftover\(leftovers.count == 1 ? "" : "s").")
            }
        }
    }

    func stopProcs(_ procs: [Proc], then done: ((UInt64) -> Void)? = nil) {
        busy = true
        Task.detached {
            let freed = HeadroomCore.stop(procs)
            await MainActor.run { self.busy = false; self.refresh(); done?(freed) }
        }
    }

    private func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
