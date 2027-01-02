import AppKit
import HeadroomCore
import Observation
import ServiceManagement
import UserNotifications

@MainActor @Observable
final class Model {
    static weak var shared: Model?
    var report = Report.take()
    /// Pids being stopped right now, with how many stops include each, so overlapping stops never clear each other.
    private(set) var stopping: [Int32: Int] = [:]
    func isStopping(_ procs: [Proc]) -> Bool { procs.contains { stopping[$0.pid] != nil } }
    var autopilot = UserDefaults.standard.object(forKey: "autopilot") as? Bool ?? true {
        didSet { if savesSettings { UserDefaults.standard.set(autopilot, forKey: "autopilot") } }
    }
    /// On by default: chats that finished 30 minutes ago are closed, and reopen when you click them.
    var closeChats = UserDefaults.standard.object(forKey: "closeChats") as? Bool ?? true {
        didSet { if savesSettings { UserDefaults.standard.set(closeChats, forKey: "closeChats") } }
    }
    /// Chats closed since Headroom started, and what they held. Shown under "Claude chats".
    var closedChats = 0
    var closedBytes: UInt64 = 0
    /// Runs Headroom at login and restarts it within seconds if it ever crashes, so a paused job is
    /// never left frozen. Change it with `setLaunchAtLogin`, which warns first if waiting jobs would start.
    private(set) var launchAtLogin = LoginAgent.isInstalled
    /// Why turning on "Keep Headroom running" failed, shown under the switch until the next try.
    private(set) var loginError: String?
    private static let loginQueue = DispatchQueue(label: "dev.headroom.login")

    /// Both directions end this copy: off stops Headroom, and on hands a copy you opened yourself over to launchd's.
    /// Either way every waiting job starts at once, so the Quit warning comes first.
    func setLaunchAtLogin(_ on: Bool) {
        let endsThisCopy = !on || !LoginAgent.startedByLaunchd
        guard on != launchAtLogin, !endsThisCopy || okToLetJobsGo(action: on ? "Restart anyway" : "Turn off anyway") else { return }
        launchAtLogin = on
        loginError = nil
        // Off the main thread: launchctl can take seconds, and stopping launchd's own copy sends it SIGTERM,
        // which the main thread must be free to handle (let every job go, then exit). One at a time, in order.
        Self.loginQueue.async {
            if !on {
                LoginAgent.uninstall() // ends launchd's copy; a copy you opened yourself quits below
                DispatchQueue.main.async { NSApp.terminate(nil) }
                return
            }
            do {
                try LoginAgent.install()
                // launchd's copy takes over (it waits for this one to go), so a crash from now on is restarted.
                if !LoginAgent.startedByLaunchd { DispatchQueue.main.async { NSApp.terminate(nil) } }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.launchAtLogin = false; self.loginError = message }
            }
        }
    }
    var popoverOpen = false { didSet { if popoverOpen { refresh() } } }

    /// The governor: holds crowds back so the Mac never swaps. nil while another copy (an older Headroom
    /// still quitting during an update, or `headroom govern`) holds it; Headroom keeps trying every 2 seconds.
    private(set) var governor: Governor?
    var demoActive = false
    var isGoverning: Bool { governor != nil || demoActive }
    var agentJobs: [Governor.Job] = []
    var batches: [Runner.Status] = []
    /// What the menu bar shows. From the governor's reading every 0.1 s when it runs, so it never lags;
    /// set only when the words change, so nothing redraws ten times a second.
    private(set) var menuLabel = MenuLabel(health: .roomy, free: "")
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
    /// Each leftover's CPU time, and since when it has used almost none (under 0.2 s).
    private var idleSince: [Int32: (cpu: UInt64, at: Date, started: Date)] = [:]
    @ObservationIgnored private var lastTightNote: Date?

    /// `live: false` is a screenshot copy: no governor, no timers, no notifications, no settings saved.
    init(live: Bool = true) {
        Model.shared = self
        savesSettings = live
        updateMenuLabel(report.status)
        guard live else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        // Wake instantly when the kernel says memory is tight, instead of polling hard.
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in Task { @MainActor in self?.pressureRose() } }
        source.activate()
        pressureSource = source
        // Test hook: lets us run the "memory is tight" path without root. Only when asked for at launch: any app
        // can post this notification, and it can stop leftovers.
        if ProcessInfo.processInfo.environment["HEADROOM_TEST_PRESSURE"] != nil {
            DistributedNotificationCenter.default().addObserver(forName: .init("dev.headroom.test-pressure"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.pressureRose(force: true) }
            }
        }
        Self.every(2) { [weak self] in self?.tick() }
        attachGovernor()
    }

    private func attachGovernor() {
        guard governor == nil, let governor = Governor() else { return }
        self.governor = governor
        governor.mode = enforcing ? .enforce : .watch
        governor.keepOnTime()
        governor.onBirth { [weak self] in MainActor.assumeIsolated { self?.govern() } }
        Self.every(0.1) { [weak self] in self?.govern() }
        // Never leave a job frozen: let everything go on quit, logout, or kill.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.governor?.resumeAll(reason: "Headroom quit")
                self?.governor?.profiles.finishSaving()
            }
        }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { governor.resumeAll(reason: "Headroom quit"); governor.profiles.finishSaving(); exit(0) }
            src.resume(); signalSources.append(src)
        }
    }

    /// A repeating timer that keeps firing while a menu is tracking, a window is resizing or the Quit dialog is open.
    /// A plain timer stops in those modes, and the watcher stopped letting waiting copies in until the dialog closed.
    private static func every(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { _ in MainActor.assumeIsolated { body() } }
        RunLoop.main.add(t, forMode: .common)
    }

    private func govern() {
        guard let governor else { return }
        governor.tick()
        updateMenuLabel(governor.status)
        let heavy = governor.jobs.values.filter { $0.peak >= 150 << 20 || $0.state == .paused }
            .sorted { ($0.state == .paused ? 1 : 0, $0.started) < ($1.state == .paused ? 1 : 0, $1.started) }
        // Only redraw when something a person would notice changed: a job, its name, its state, or its size by 4 MB.
        struct Shape: Equatable { let pid: Int32; let name: String; let state: Governor.State; let size: UInt64 }
        func shape(_ js: [Governor.Job]) -> [Shape] { js.map { Shape(pid: $0.pid, name: $0.name, state: $0.state, size: $0.footprint >> 22) } }
        if shape(heavy) != shape(agentJobs) { agentJobs = heavy }
    }

    private func updateMenuLabel(_ s: MemoryStatus) {
        let label = MenuLabel(health: Health(status: s, reserve: reserveBytes, swapping: swapping), free: formatBytes(s.availableBytes), cpu: !cpuAlerts.isEmpty)
        if label != menuLabel { menuLabel = label }
    }

    @ObservationIgnored private let performance = Performance()
    @ObservationIgnored private var cpuWatch = CPUWatch()
    private(set) var cpuAlerts: [CPUWatch.Alert] = []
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

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    /// Reads every process off the main thread, which the governor's 0.1 s tick shares, then shows the result.
    /// One read at a time: a call during a read asks for one more read after it, so nothing shows older news.
    /// Await the returned task to act on the fresh report.
    @discardableResult func refresh() -> Task<Void, Never> {
        refreshAgain = true
        if let refreshing { return refreshing }
        let task = Task {
            while refreshAgain {
                refreshAgain = false
                let (report, batches) = await Task.detached { (Report.take(), Runner.activeBatches()) }.value
                show(report, batches)
            }
            refreshing = nil
        }
        refreshing = task
        return task
    }

    private func show(_ fresh: Report, _ batches: [Runner.Status]) {
        self.batches = batches
        swapping = fresh.status.swapouts > report.status.swapouts + 64
        report = fresh
        if governor != nil { performance.record(fresh) }
        if let alerts = cpuWatch.update(at: Date().timeIntervalSince1970, samples: fresh.groups.flatMap { group in
            group.members.map { member in
                let p = member.proc
                let owner = member.session ?? group.title
                return CPUWatch.Sample(pid: p.pid, started: p.started, nanos: p.cpuNanos,
                                       name: owner == p.name ? owner : "\(owner) · \(p.name)")
            }
        }) {
            cpuAlerts = alerts
            let new = alerts.filter(\.isNew)
            if let first = new.first {
                let extra = new.count > 1 ? " and \(new.count - 1) more" : ""
                notify("Sustained CPU use", "\(first.name) (PID \(first.id))\(extra) used at least 80% of one core for 5 minutes. Check progress in Activity Monitor.")
            }
        }
        if governor == nil { updateMenuLabel(fresh.status) }
        // Idle means under 0.2 s of CPU since a moment at least 10 minutes ago. Comparing with the last look instead
        // judged a few seconds, or a few milliseconds when two looks came together, and busy dev servers looked idle.
        let now = Date()
        var next: [Int32: (cpu: UInt64, at: Date, started: Date)] = [:]
        for p in report.leftovers.map(\.root.proc) {
            if let old = idleSince[p.pid], old.started == p.started, p.cpuNanos &- old.cpu < 200_000_000 { next[p.pid] = old }
            else { next[p.pid] = (p.cpuNanos, now, p.started) }
        }
        idleSince = next
        // A client that has closed both pipes cannot reconnect. Give the
        // helper the same quiet period as other leftovers to finish writes.
        if autopilot, governor != nil, enforcing {
            let helpers = idleLeftovers.filter(\.isCodexHelper)
            if !helpers.isEmpty { stop(helpers, announce: "Headroom closed") }
        }
    }

    /// Leftovers safe to stop unasked: idle for 10 minutes, and nothing alive started them. One whose folder was
    /// deleted while the program that started it still runs (a terminal, an editor) is listed, but left for you to stop.
    private var idleLeftovers: [Leftover] {
        report.leftovers.filter { l in
            l.root.proc.ppid == 1 && !l.root.proc.isLaunchdService && !isStopping(l.procs)
                && (idleSince[l.id].map { Date().timeIntervalSince($0.at) >= 600 } ?? false)
        }
    }

    private func pressureRose(force: Bool = false) {
        Task {
            await refresh().value
            guard force || report.status.pressure > .normal else { return }
            if autopilot, !idleLeftovers.isEmpty {
                stop(idleLeftovers, announce: "Memory was getting tight, so Headroom stopped")
            } else if let top = report.groups.first(where: { $0.kind == .project }),
                      lastTightNote.map({ Date().timeIntervalSince($0) >= 30 * 60 }) ?? true {
                // At most once every 30 minutes: pressure can rise and fall many times an hour.
                lastTightNote = Date()
                notify("Memory is getting tight", "\(top.title) is using \(formatBytes(top.bytes)). Open Headroom to free some up.")
            }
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
        for p in procs { stopping[p.pid, default: 0] += 1 }
        Task.detached {
            let freed = HeadroomCore.stop(procs)
            await MainActor.run {
                for p in procs { self.stopping[p.pid] = (self.stopping[p.pid] ?? 1) > 1 ? self.stopping[p.pid]! - 1 : nil }
                self.refresh(); done?(freed)
            }
        }
    }

    private func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}
