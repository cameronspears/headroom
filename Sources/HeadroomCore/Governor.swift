import Darwin
import Foundation

/// The watcher and separate batches see different processes. Share a short
/// warning so a new batch won't start on top of another job's sudden growth.
enum MemorySpike {
    static let seconds: TimeInterval = 2
    static let marker = FastPath.stateDir + "/spike-at"

    static func active(at now: Date) -> Bool {
        guard let last = FastPath.modified(marker) else { return false }
        return (0..<seconds).contains(now.timeIntervalSince1970 - last)
    }

    static func observe(_ rate: Double, job: String, room: Int64, now: Date) {
        guard rate >= Double(256 << 20) else { return }
        let available = room - Int64(Runner.reservedByOthers())
        guard rate * seconds >= Double(available) else { return }
        let age = now.timeIntervalSince1970 - (FastPath.modified(marker) ?? 0)
        if age >= 0 && age < 0.25 { return }
        FastPath.touch(marker)
        guard age < 0 || age >= seconds else { return }
        // Keep arguments, paths and inline code out of the log.
        let program = job.split(separator: " ").first.map(String.init) ?? "job"
        let name = job == "git grep" ? job : (program as NSString).lastPathComponent
        Measure.append("spikes.jsonl", ["at": now.timeIntervalSince1970,
            "program": Governor.isJobName(name) ? name : "job",
            "mib_per_s": Int(rate / 1_048_576), "room_mib": max(0, available) >> 20])
    }
}

/// Admission control for work that AI agents start.
///
/// What fills a 16 GB Mac is rarely one huge job. It's a crowd: an agent starts 48 copies of Claude,
/// 8 Blenders or a pool of test workers at once, each one modest, together far more than fits.
/// The governor finds crowds (copies of one program started by one parent) and decides when each
/// extra copy may start: only once the memory it will need is free. Copies that don't fit wait
/// from birth, before they've taken anything, and start oldest first as room appears.
///
/// It only holds new jobs. Freezing work that's running frees nothing.
/// Your own sessions and apps are never touched.
public final class Governor {
    public enum State: String, Codable { case running, paused }

    public struct Job: Codable, Identifiable {
        public let pid: Int32
        /// Refreshed every look: when the parent dies the job moves to launchd, and the old parent's pid can go to a
        /// stranger, whose hold would then have stopped this job as its "child".
        public internal(set) var ppid: Int32
        public let started: TimeInterval
        // These can change once, when a starting shell turns into the program it runs. It stays the same job,
        // so a copy held as a shell is still held, and tracked, as the program.
        public internal(set) var name: String
        public internal(set) var signature: String
        /// Copies one parent started at once: its pid and the burst. Nil for jobs that can't be part of a crowd.
        public internal(set) var crowd: String?
        /// Agents are observed for memory use and never held.
        public internal(set) var isAgent: Bool
        /// It has become its own program: its kind differs from its parent's. A copy just forked from a shell still
        /// carries the shell's name, and nothing learned about the shell says anything about what it will turn into.
        public internal(set) var hatched = false
        public internal(set) var footprint: UInt64 = 0
        public internal(set) var peak: UInt64 = 0
        /// This job plus everything it started.
        public internal(set) var tree: UInt64 = 0
        public internal(set) var treePeak: UInt64 = 0
        /// Its tree at the last look that updated rates: what growth is measured from.
        var rateTree: UInt64?
        /// When rateTree was read. Growth is divided by this job's own gap: a job first seen between ticks had its
        /// growth spread over time it wasn't watched.
        var rateAt: TimeInterval = 0
        public internal(set) var growthPerSec: Double = 0
        /// How fast it and everything it started are growing. A shell sits still while the program it ran fills memory.
        public internal(set) var treeGrowthPerSec: Double = 0
        /// Since when its tree has been calm (barely growing). Nil while it grows.
        var calmSince: TimeInterval?
        public internal(set) var cpuCores: Double = 0
        public internal(set) var state: State = .running
        public internal(set) var pausedAt: Date?
        public internal(set) var runSeconds: Double = 0
        public internal(set) var waitSeconds: Double = 0
        /// Decided at first sight: crowd copies are let in or held; everything else just runs.
        var seen = false
        /// It ran alongside another copy of itself. Only these teach sizes: a script's one-off forks (like
        /// `$(seq 16)`) finish at 1 MB and would make its background copies look small just before they grow.
        var inCrowd = false
        /// It really was sent SIGSTOP, whatever the mode is now. Waking follows this, not the mode: switching to
        /// watching first changed the mode, so the release that followed thought nothing had been stopped, and the
        /// held copies stayed frozen with no record left to wake them.
        var stopped = false
        var cpuNanos: UInt64 = 0
        var sampledAt: Date = .distantPast
        /// Its command line and folder, kept while it lives: once it's gone they can't be read.
        var args: [String] = []
        var folder: String?
        // Keep inline code out of profiles and logs. This key lasts only for this watcher.
        var isInline: Bool {
            guard let space = signature.firstIndex(of: " ") else { return false }
            return Governor.inlineFlags.contains(String(signature[signature.index(after: space)...]))
        }
        var estimateKey: String {
            guard args.count >= 3, let folder, isInline else { return signature }
            var hash = Hasher()
            hash.combine(folder)
            hash.combine(args)
            return signature + "\u{0}" + String(hash.finalize())
        }
        public var id: Int32 { pid }
    }

    public struct Event: Codable, Identifiable {
        public let date: Date
        public let text: String
        public var id: Date { date }
    }

    /// Memory to keep free at all times. Below this, macOS starts compressing hard, then swapping.
    public var reserveBytes: UInt64
    /// When set, govern only this process and what it starts (for `headroom run` and tests).
    public var scope: Int32?
    /// watch: decide and log, but never pause anything. enforce: actually hold and release.
    public enum Mode: String { case watch, enforce }
    public var mode: Mode = .enforce {
        didSet {
            guard mode != oldValue else { return }
            if mode == .watch { resumeAll(reason: "switched to watching") }
            else { for (pid, j) in jobs where j.state == .paused { jobs[pid]?.state = .running; jobs[pid]?.pausedAt = nil } }
            log(mode == .watch ? "Watching only: decisions are logged, nothing is held" : "Holding back crowds for real")
        }
    }
    public private(set) var jobs: [Int32: Job] = [:]
    public private(set) var events: [Event] = []
    public private(set) var status = MemoryStatus.read()
    public let profiles: Profiles

    static let heavyBytes: UInt64 = 150 << 20
    public static func defaultReserve(_ total: UInt64) -> UInt64 { max(1 << 30, total / 16) }
    /// The one rule for how much memory new jobs may take, shared by the watcher, `headroom run` and the hook.
    /// 80% of what's truly free: using all of it still makes macOS push other apps out (measured: 2.5 GB/min
    /// of other apps' swap). Minus anything macOS has squeezed out of other apps since `squeezedSince`'s
    /// baseline, because that memory appeared by pushing someone else out, not by being freed.
    public static func plannable(_ s: MemoryStatus, squeezedSince: UInt64 = 0) -> Int64 {
        Int64(s.availableBytes) * 4 / 5 - Int64(squeezedSince)
    }
    /// Where learning, locks and batch status live. HEADROOM_STATE_DIR overrides it, so tests run
    /// in a private folder and never touch what Headroom has learned about real work.
    /// The real app (default state folder), as opposed to a test copy with HEADROOM_STATE_DIR set.
    static let isRealApp = ProcessInfo.processInfo.environment["HEADROOM_STATE_DIR"] == nil
    /// Tests only: pretend agent work has exactly this much memory, so a small, safe crowd can prove
    /// the same decisions a real one would get, on any Mac, without ever filling real memory.
    static let testBudget: Int64? = isRealApp ? nil
        : ProcessInfo.processInfo.environment["HEADROOM_TEST_BUDGET_MB"].flatMap { Int64($0) }.map { $0 << 20 }
    public static let stateDir: URL = {
        let dir = ProcessInfo.processInfo.environment["HEADROOM_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Headroom")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private let stateDir: URL
    private var pausedFile: URL { stateDir.appendingPathComponent("paused.json") }
    /// Process groups agent work ran in: when last seen, and the start time of the group's leader then (nil if it had
    /// already ended).
    private var agentGroups: [Int32: (seen: Date, leader: TimeInterval?)] = [:]
    /// Which process a cached entry belongs to: start time and short name, since pids get reused and exec renames.
    private struct Key: Equatable { let sec: UInt64; let usec: UInt64; let c0: UInt64; let c1: UInt64 }
    private struct Details {
        let path: String; let args: [String]; let agent: Bool
        let name: String; let signature: String
        /// A helper an app started for itself (browser tabs, renderers). Never ours to pause.
        let isApp: Bool
        let isProofJob: Bool
        /// A `headroom run` batch: what it starts was admitted before it started.
        let isRunner: Bool
        let isHelper: Bool
        /// Its working folder: which repo, and so which code, it ran on.
        let folder: String?
    }
    private var cache: [Int32: (key: Key, details: Details)] = [:]
    private var lastInfo: [Int32: proc_bsdinfo] = [:]
    private let episodes = EpisodeRecorder()
    private var decisions: [Int32: (at: Date, mb: UInt64, mode: String, kind: String)] = [:]
    /// The biggest a copy in each crowd has been, kept after copies finish (that's when they're done growing).
    struct CrowdPeaks {
        var largest: UInt64?
        var byKind: [String: UInt64] = [:]
        var seen = Date.distantPast

        mutating func include(_ job: Job, now: Date) {
            seen = now
            largest = max(largest ?? 0, job.treePeak)
            guard job.hatched else { return }
            let key = job.estimateKey
            byKind[key] = max(byKind[key] ?? 0, job.treePeak)
        }
    }
    private var crowdPeaks: [String: CrowdPeaks] = [:]
    /// The last 32 sizes of each kind of job seen finishing in the last hour, small ones included. Kept in memory
    /// only: small jobs aren't saved to disk, and without this every new crowd of 2 MB `git status` calls was guessed
    /// at 256 MB each.
    private var recentPeaks: [String: (peaks: [UInt64], seen: Date)] = [:]
    /// A kind of job's recent size: the 90th percentile, so one outlier can't speak for the rest. A script and its
    /// own subshells share a name, and the script's total (all 96 of them) had made each 5 MB subshell look huge.
    private func recentPeak(_ signature: String, now: Date) -> UInt64? {
        guard let r = recentPeaks[signature], now.timeIntervalSince(r.seen) < 3600, !r.peaks.isEmpty else { return nil }
        let sorted = r.peaks.sorted()
        return sorted[sorted.count * 9 / 10]
    }
    private var scans = 0
    private var lastTick: Date?
    private var lastPublished = Date.distantPast
    /// Each parent's latest burst of children: when the last one was born, and the burst's name.
    private var bursts: [Int32: (last: TimeInterval, id: TimeInterval)] = [:]
    /// A crowd is the children one parent started within 2 s of each other, whatever they're called. A copy's name
    /// changes as it starts (a fork of the script, then `sh -c`, then the program), and on a busy Mac copies are first
    /// seen at any of those steps: grouped by name, one crowd of 16 split into 6, and each part let one in.
    private func burst(_ ppid: Int32, _ started: TimeInterval) -> String {
        let b = bursts[ppid]
        // Either side of the last birth: a copy first seen late can be older, but one from an hour ago isn't in this burst.
        let id = b.map { abs(started - $0.last) < 2 ? $0.id : started } ?? started
        bursts[ppid] = (max(b?.last ?? 0, started), id)
        return "\(ppid) \(id)"
    }
    /// When a copy that had waited 10 minutes was last let in without room.
    private var lastLongWait = Date.distantPast
    /// When each crowd last let a copy in. One that hasn't for a minute, while there is some room, lets its oldest in.
    private var lastProgress: [String: Date] = [:]
    private let lockFD: Int32

    /// Returns nil if another governor (the app or `headroom govern`) is already running.
    public init?(reserveBytes: UInt64? = nil) {
        stateDir = Governor.stateDir
        let fd = open(stateDir.appendingPathComponent("governor.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        lockFD = fd
        let total = MemoryStatus.read().totalBytes
        self.reserveBytes = reserveBytes ?? Governor.defaultReserve(total)
        profiles = Profiles()
        recoverPaused()
    }

    deinit { resumeAll(reason: "Governor stopped"); profiles.flush(); close(lockFD) }

    /// Keep the watcher on time: a copy has to be caught at birth, before it fills memory. Opts out of App Nap and
    /// timer coalescing, and asks for the highest priority. Under heavy CPU load a late look found 16 copies
    /// already 45 MB each, too late to hold.
    public func keepOnTime() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                         reason: "Holding crowds at birth needs a look every 0.1 s")
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    }
    private var activity: NSObjectProtocol?

    // MARK: - Births, the moment they happen

    private var kq: Int32 = -1
    private var birthSource: DispatchSourceRead?
    private var watched: Set<Int32> = []
    /// Processes the kernel said became a new program since the last scan.
    private var execed: Set<Int32> = []
    private var lastBirthLook = Date.distantPast, birthLookPending = false

    /// Calls `look` the instant a watched process starts a child, instead of waiting up to 0.1 s for the next tick.
    /// Under heavy CPU load the tick ran late and 16 copies were already 45 MB each when first seen, too late to hold.
    /// The kernel tells us (kqueue, NOTE_FORK, and NOTE_EXEC when a fork becomes its program); the ticks stay as a
    /// safety net. Looks are at most every 20 ms.
    public func onBirth(_ look: @escaping () -> Void) {
        kq = kqueue()
        guard kq >= 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: kq, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var events = Array(repeating: kevent(), count: 64), none = timespec()
            while true {
                let n = kevent(self.kq, nil, 0, &events, 64, &none)
                // A process that just became its program: re-read it now. Its old name was kept up to a second, so
                // the 0.3 s it gets to become its program ran out first, and short programs were learned as the shell.
                for e in events.prefix(Int(max(0, n))) where e.fflags & UInt32(NOTE_EXEC) != 0 { self.execed.insert(Int32(e.ident)) }
                if n < 64 { break }
            }
            guard !self.birthLookPending else { return }
            let wait = 0.02 - Date().timeIntervalSince(self.lastBirthLook)
            self.birthLookPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait)) {
                self.birthLookPending = false
                self.lastBirthLook = Date()
                look()
            }
        }
        source.resume()
        birthSource = source
    }

    /// Asks the kernel to report when any of these processes starts a child. Exited ones drop out by themselves.
    private func watchForBirths(_ pids: [Int32], alive: Set<Int32>?) {
        guard kq >= 0 else { return }
        if let alive { watched.formIntersection(alive) }
        let new = pids.filter { watched.insert($0).inserted }
        guard !new.isEmpty else { return }
        var changes = new.map { kevent(ident: UInt($0), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR | EV_RECEIPT),
                                       fflags: UInt32(NOTE_FORK | NOTE_EXEC), data: 0, udata: nil) }
        var receipts = changes
        _ = kevent(kq, &changes, Int32(changes.count), &receipts, Int32(receipts.count), nil)
    }

    // MARK: - The loop

    /// One look at the system and one round of decisions. Call ~10 times a second; `headroom bench-tick` measures its cost.
    public func tick() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastPublished)
        let publish = elapsed >= 2 || elapsed < 0
        let previous = status.pressure
        status = MemoryStatus.read(swapSize: publish)
        if publish || status.pressure != previous {
            if !publish { status = MemoryStatus.read() }
            status.publish(at: now.timeIntervalSince1970)
            lastPublished = now
        }
        episodes.tick(status, agentPids: Set(jobs.keys), held: jobs.values.filter { $0.state == .paused }.count, now: now)
        var next: [Int32: Job] = [:]
        for lite in scanManaged() {
            var job: Job
            if let old = jobs[lite.pid], old.started == lite.started {
                job = old
                (job.ppid, job.name, job.signature, job.isAgent, job.hatched) = (lite.ppid, lite.name, lite.signature, lite.isAgent, lite.hatched)
                (job.args, job.folder) = (lite.args, lite.folder)
                job.crowd = lite.crowd.map { job.crowd ?? burst($0, lite.started) }
            } else {
                job = Job(pid: lite.pid, ppid: lite.ppid, started: lite.started, name: lite.name, signature: lite.signature,
                          crowd: lite.crowd.map { burst($0, lite.started) }, isAgent: lite.isAgent, hatched: lite.hatched)
                (job.args, job.folder) = (lite.args, lite.folder)
                // Only a newborn can be held. Anything older when first seen (say, when Headroom starts) has
                // already begun its work, and holding it would be freezing it mid-task.
                job.seen = now.timeIntervalSince1970 - lite.started > 1
                if lite.crowd != nil, lite.hatched { setpriority(PRIO_PROCESS, id_t(lite.pid), 5) }
            }
            sample(&job, now: now)
            next[lite.pid] = job
        }
        // Each job's whole tree: a crowd copy's cost includes what it starts (a Claude and its compiler).
        var kids: [Int32: [Int32]] = [:]
        for j in next.values { kids[j.ppid, default: []].append(j.pid) }
        var memo: [Int32: UInt64] = [:]
        func tree(_ pid: Int32, _ depth: Int = 0) -> UInt64 {
            if let m = memo[pid] { return m }
            let t = (next[pid]?.footprint ?? 0) + (depth < 64 ? (kids[pid] ?? []).reduce(0) { $0 + tree($1, depth + 1) } : 0)
            memo[pid] = t
            return t
        }
        let dt = lastTick.map { now.timeIntervalSince($0) } ?? 0
        // Rates only from looks far enough apart. A birth look 5 ms after a tick read 5 MB as 1 GB/s, reserved that
        // for 2 seconds, and held copies that fit.
        let rateLook = lastTick == nil || dt >= Self.minRateGap
        if rateLook { lastTick = now }
        for pid in next.keys {
            let after = tree(pid)
            // Measured from the last look that updated rates. A job first seen now only gets a starting point: a 3 GB
            // job first seen at startup didn't grow 3 GB in a tenth of a second.
            let gap = now.timeIntervalSince1970 - next[pid]!.rateAt
            if let before = next[pid]!.rateTree {
                if rateLook, gap >= Self.minRateGap {
                    if gap < 30 {
                        next[pid]!.treeGrowthPerSec = next[pid]!.state == .paused ? 0
                            : 0.5 * next[pid]!.treeGrowthPerSec + 0.5 * (Double(after) - Double(before)) / gap
                    }
                    next[pid]!.rateTree = after
                    next[pid]!.rateAt = now.timeIntervalSince1970
                }
            } else { next[pid]!.rateTree = after; next[pid]!.rateAt = now.timeIntervalSince1970 }
            next[pid]!.tree = after
            next[pid]!.treePeak = max(next[pid]!.treePeak, after)
            let calm = next[pid]!.treeGrowthPerSec < max(Double(1 << 20), Double(after) / 20)
            next[pid]!.calmSince = calm ? next[pid]!.calmSince ?? now.timeIntervalSince1970 : nil
        }

        // A held job that stops counting as agent work must never drop off the list while stopped: nothing would
        // ever resume it. It happened to the last copy of an agent crowd, which then looks like a session you opened,
        // and it stayed frozen for 20 minutes. Let it go first. It's still running, so it teaches nothing yet.
        var letGo: Set<Int32> = []
        for (pid, old) in jobs where old.state == .paused && next[pid]?.crowd == nil {
            guard let i = Proc.bsdInfo(pid), startTime(i) == old.started else { continue }
            resume(pid, why: "it no longer counts as agent work")
            if next[pid] != nil { next[pid]?.state = .running; next[pid]?.stopped = false; next[pid]?.pausedAt = nil }
            letGo.insert(pid)
        }
        for (pid, old) in jobs where next[pid]?.started != old.started {
            if letGo.contains(pid) { decisions[pid] = nil; continue }
            // A finished copy has shown its crowd's true size, if it was a real copy: a script's one-off fork with the
            // same name (`$(seq 16)`) finished at 0 MB and let 12 waiting copies in at once.
            remember(old, now: now)
            // Learn from jobs big enough to matter, and only once they'd finished growing. One killed halfway
            // through filling memory would teach "this job is small", and the next crowd would overshoot.
            if old.peak >= Profiles.worthLearning, old.growthPerSec < Self.growing {
                let cores = old.runSeconds > 0.5 ? Double(old.cpuNanos) / 1e9 / old.runSeconds : nil
                if profiles.record(old.signature, peak: old.peak, cores: cores, seconds: old.runSeconds,
                                   waited: old.waitSeconds, folder: old.folder), old.peak >= Self.heavyBytes {
                    log("Learned: \(old.name) needs about \(formatBytes(old.peak))")
                }
            }
            // How each hold or pause turned out, for `headroom report`.
            if let d = decisions.removeValue(forKey: pid) {
                Measure.append("decisions.jsonl", ["at": d.at.timeIntervalSince1970, "name": old.name, "mode": d.mode,
                    "kind": d.kind, "mb_at_decision": Int(d.mb >> 20), "peak_mb": Int(old.treePeak >> 20),
                    "waited_s": Int(old.waitSeconds), "lived_s": Int(now.timeIntervalSince1970 - old.started), "v": 2])
            }
        }
        profiles.saveIfNeeded()
        // Most ticks expire nothing. Avoid rebuilding every finished crowd's dictionary.
        if crowdPeaks.values.contains(where: { now.timeIntervalSince($0.seen) >= 600 }) {
            crowdPeaks = crowdPeaks.filter { now.timeIntervalSince($0.value.seen) < 600 }
        }
        if scans % 600 == 0 {
            recentPeaks = recentPeaks.filter { now.timeIntervalSince($0.value.seen) < 3600 }
            bursts = bursts.filter { now.timeIntervalSince1970 - $0.value.last < 3600 }
        }
        jobs = next
        decide(now: now)
    }

    static let growing = Double(20 << 20)   // bytes/s: still allocating
    /// Looks closer together than this don't update growth rates.
    static let minRateGap = 0.05
    /// Guard against a large estimate even if it came from a sibling.
    static let bigBytes: Int64 = 1 << 30
    /// In 1.7 days, 46,653 of 48,885 holds hit jobs that never passed 32 MB (`weft`, `git`, `tail`),
    /// which waited 63 hours between them, mostly while 3 GB or more was truly free: the room sum had gone
    /// below zero on what running copies might still grow into.
    static let tinyBytes: Int64 = 32 << 20

    // A single small worker can finish before we see its short-lived child.
    // Don't waive the budget for a whole burst on that one measurement.
    static func tinyGroup(estimate: Int64, copies: Int) -> Bool {
        estimate < tinyBytes && estimate * Int64(copies) < Int64(heavyBytes)
    }

    /// A crowd copy whose size isn't known yet is counted as needing this much until it shows its size.
    static let unknownCost: Int64 = 256 << 20

    // Basic probes often share a pipe with a larger command. Holding either
    // end can strand the entire pipe. A real heavy measurement takes priority.
    static func isProbe(_ signature: String) -> Bool {
        isCheck(signature) || ["head", "tail", "date", "pwd", "wc", "grep", "tput", "jq",
            "git rev-parse", "git status", "git merge-base", "git check-ignore", "git ls-files"].contains(signature)
    }

    static func needsRoom(_ estimate: Int64, room: Int64, pressure: Pressure, braking: Bool) -> Bool {
        estimate >= Int64(heavyBytes) && (estimate > room || pressure != .normal || braking)
    }

    /// A job has "settled" once it has run half a second and all but stopped growing: under 5% of its
    /// size a second (a fixed speed would call a small job that loads slowly "done" halfway through).
    /// If it grows again later, the guess rises with it and the copies already let in reserve the difference.
    /// It must stay calm for a full second, not one look: a copy filling memory can pause for a moment midway.
    /// And it must have done some work (50 ms of CPU), or waited 10 s: on a busy Mac a starved copy sits at 0 MB,
    /// not growing, and counting it as settled let 12 waiting copies in at once (777 MB against a 315 MB limit).
    func settled(_ j: Job, now: Date) -> Bool {
        let t = now.timeIntervalSince1970, age = t - j.started
        return age > 0.5 && j.calmSince.map { t - $0 >= 1 } == true && (j.cpuNanos >= 50_000_000 || age > 10)
    }

    func remember(_ job: Job, now: Date) {
        let key = job.estimateKey
        if let crowd = job.crowd, job.inCrowd {
            crowdPeaks[crowd, default: CrowdPeaks()].include(job, now: now)
        }
        if job.signature == "python -" { return } // stdin has no identity to remember
        if job.isInline {
            guard key != job.signature, job.hatched, job.state == .running, job.cpuNanos > 0, job.treePeak > 0 else { return }
        } else if !job.inCrowd { return }
        let recent = recentPeaks[key].flatMap { now.timeIntervalSince($0.seen) < 3600 ? $0.peaks : nil } ?? []
        recentPeaks[key] = (Array((recent + [job.treePeak]).suffix(32)), now)
    }

    func cost(_ job: Job, peers: CrowdPeaks?, now: Date, canRefine: Bool) -> Int64? {
        let key = job.estimateKey
        let largest = peers?.largest
        let matching = peers?.byKind[key]
        // A copy that still looks like its parent (just forked from a script, not yet its own program) can't use what's
        // known about that name: the script's own short forks (`$(seq 16)`) finish at 0 MB, and on that word 11 copies
        // of a 55 MB job were let in at once (610 MB against a 315 MB limit).
        let history = job.hatched ? [recentPeak(key, now: now), profiles.peak(job.signature)].compactMap { $0 }.max() : nil
        if job.hatched, Self.isProbe(job.signature), (history ?? 0) < Self.tinyBytes {
            return Int64(max(16 << 20, history ?? 0))
        }
        // A different inline program or stdin stream can be arbitrarily large or small.
        // Never borrow another script's multi-GB peak, even during a warning.
        if job.hatched, Self.anonymousPython(job.signature) {
            var peak = largest ?? 0
            if let r = recentPeaks[key], key != job.signature, now.timeIntervalSince(r.seen) < 3600 {
                peak = max(peak, r.peaks.max() ?? 0)
            }
            return max(Self.unknownCost, Int64(peak) * 6 / 5)
        }
        // Two finished runs of this exact command can outweigh an unrelated inline script.
        // Still budget at least one unknown job, even for a one-line print.
        if job.isInline {
            if canRefine, job.hatched, let r = recentPeaks[key], now.timeIntervalSince(r.seen) < 3600, r.peaks.count >= 2 {
                return max(Self.unknownCost, Int64(max(matching ?? 0, r.peaks.max() ?? 0)) * 6 / 5)
            }
            return [largest, history].compactMap { $0 }.max().map { Int64($0) * 6 / 5 }
        }
        // A server and its sibling workers share a queue. Only discount the server's
        // size when both a settled worker and its own history support the estimate.
        if canRefine, let matching, let history, let largest, matching < largest {
            return Int64(min(largest, max(matching, history))) * 6 / 5
        }
        return (largest ?? history).map { Int64($0) * 6 / 5 }
    }

    /// How much macOS had squeezed out of other apps, sampled once a second over the last minute.
    private var squeezeLog: [(at: Date, bytes: UInt64)] = []
    private var lastSwapouts: UInt64?
    private var brakeUntil = Date.distantPast

    /// While deciding, holds and starts are saved once at the end instead of once per copy
    /// (a crowd of 200 copies rewrote the file 200 times in one tick).
    private var deciding = false, pausedChanged = false, pendingLog: [String] = []
    /// Holds decided this round, stopped only after the paused list is saved. Stopping first left a gap: a watcher
    /// killed in it left a copy frozen with no record of it, and the next watcher never woke it.
    private var pendingStops: [Int32: String] = [:]
    private func decide(now: Date) {
        deciding = true
        defer {
            if pausedChanged { pausedChanged = false; commitPaused() }
            deciding = false
            if !pendingLog.isEmpty { Self.appendLog(pendingLog); pendingLog = [] }
        }
        let crowdJobs = jobs.values.filter { $0.crowd != nil }
        // Include direct tool calls too. A single Git search can outgrow RAM
        // before a second copy starts. Never stop the process that's growing.
        if mode == .enforce, let fastest = jobs.values.max(by: { $0.growthPerSec < $1.growthPerSec }) {
            MemorySpike.observe(fastest.growthPerSec, job: fastest.signature,
                                room: Self.testBudget ?? (Self.plannable(status) - Int64(reserveBytes)), now: now)
        }
        let swapping = Self.testBudget == nil && (lastSwapouts.map { status.swapouts > $0 + 64 } ?? false)
        lastSwapouts = status.swapouts
        if swapping { brakeUntil = now.addingTimeInterval(3) }
        if crowdJobs.isEmpty { squeezeLog = []; return }

        // The room left: what's plannable, minus what every running crowd copy may still grow into.
        // Squeezing counts since the crowds began or a minute ago, whichever is later. Counting it since the first
        // crowd of the day made room vanish: on a busy Mac crowds never stop, and 2 GB squeezed over the hours
        // left -1.5 GB of "room" with 3.5 GB truly free, so every crowd ran one copy at a time.
        if squeezeLog.last.map({ now.timeIntervalSince($0.at) >= 1 }) ?? true { squeezeLog.append((now, status.squeezedBytes)) }
        squeezeLog.removeAll { now.timeIntervalSince($0.at) > 60 }
        // Even without admissions, siblings must teach future estimates and vanished
        // crowds must lose their progress clocks. Keep spike, swap and squeeze tracking above.
        let members = Dictionary(grouping: crowdJobs, by: { $0.crowd! })
        lastProgress = lastProgress.filter { members[$0.key] != nil }
        for (_, copies) in members where copies.count > 1 { for j in copies where !j.inCrowd { jobs[j.pid]?.inCrowd = true } }
        let waiting = crowdJobs.filter { !$0.seen || $0.state == .paused }
        guard !waiting.isEmpty else { return }
        let base = squeezeLog.first?.bytes ?? status.squeezedBytes
        let squeezed = status.squeezedBytes > base ? status.squeezedBytes - base : 0
        let reserved = Self.testBudget == nil ? Int64(Runner.reservedByOthers()) : 0
        let free = Int64(status.availableBytes) - reserved
        var room: Int64
        if let test = Self.testBudget { room = test - jobs.values.filter { $0.ppid == scope || jobs[$0.ppid] == nil }.reduce(0) { $0 + Int64($1.tree) } }
        else { room = Self.plannable(status, squeezedSince: squeezed) - Int64(reserveBytes) - reserved }
        // Collect settled sizes once per round, even for a burst of distinct commands.
        var peaks: [String: CrowdPeaks] = [:]
        for j in crowdJobs where j.state == .running && settled(j, now: now) {
            peaks[j.crowd!, default: crowdPeaks[j.crowd!] ?? CrowdPeaks()].include(j, now: now)
        }
        let spike = MemorySpike.active(at: Date())
        let canRefine = status.pressure == .normal && now >= brakeUntil && !spike
        var costs: [String: Int64?] = [:]
        // Remembered per kind of job within a group, not per group. A group is whatever one parent started in a burst,
        // and the estimate depends on the kind: kept per group, one unknown `sleep` in the burst made 24 known-tiny
        // copies beside it count as unknown too, and they waited.
        func costOf(_ j: Job) -> Int64? {
            let key = j.crowd! + "\u{0}" + j.estimateKey + (j.hatched ? "" : "\u{0}")
            if let c = costs[key] { return c }
            // A program with a tiny record of its own is counted at that size, whatever else is in its group: a 1 MB
            // `tail` started beside a 300 MB server was counted at 360 MB, and so was every small tool around it.
            // Only once it has become its own program, and at its real size, not zero (24 tools of 25 MB counted as
            // nothing overshot the proof's limit by 235 MB).
            var own: Int64?
            if j.hatched, let recent = recentPeak(j.signature, now: now) {
                let size = Int64(max(recent, profiles.peak(j.signature) ?? 0)) * 6 / 5
                if size < Self.tinyBytes { own = size }
            }
            let c = own ?? cost(j, peers: peaks[j.crowd!] ?? crowdPeaks[j.crowd!], now: now, canRefine: canRefine)
            costs[key] = c
            return c
        }
        func need(_ j: Job) -> Int64 {
            return max(0, (costOf(j) ?? Self.unknownCost) - Int64(j.tree))
        }
        for j in crowdJobs where j.seen && j.state == .running {
            room -= max(need(j), Int64(max(0, j.treeGrowthPerSec) * 2))
        }
        // How many copies of each crowd are running now; kept current as copies are let in or held below.
        var runningIn = members.mapValues { $0.filter { $0.seen && $0.state == .running }.count }
        func othersRunning(_ j: Job) -> Bool { runningIn[j.crowd!]! - (j.seen && j.state == .running ? 1 : 0) > 0 }

        // Nothing that is running is ever paused. A mid-run safety net used to pause the newest growing copy when
        // memory looked short: 13 of its 14 pauses froze a compile or script an agent was waiting on, and none came
        // within 2 minutes of the Mac swapping. Swapping now only stops new copies starting (the brake above).

        // Newcomers and waiting copies, oldest first. A copy starts if it fits, or if its crowd has
        // nothing else running (so every crowd always moves and nothing waits forever).
        let braking = now < brakeUntil
        for j in waiting.sorted(by: { $0.started < $1.started }) {
            // A copy caught the instant it forked is still a copy of its parent: holding it then freezes it before it
            // becomes its program, so it can never show what it is. Under load most of a 24-copy swarm was caught that
            // way, counted as a second, unknown crowd, and the two halves together overshot the limit by 50%; known-tiny
            // copies waited for room they didn't need. It gets 0.3 s to become its program (the kernel says when): 0.1 s
            // still caught 3 of 12 on a busy Mac. A shell fork is about 2 MB, and can't take much in that time.
            if !j.seen, !j.hatched, now.timeIntervalSince1970 - j.started < 0.3 { continue }
            let n = need(j)
            // Only when there is room, just less than the cautious guess: then a crowd mixing a long-running job with
            // workers can't wait forever. When memory is really full (48 agents that can't all fit), they keep waiting.
            // And once a copy has waited 10 minutes, room or not: a crowd beside a job that never ends (a dev server
            // started with its tests) kept the rest frozen for as long as memory stayed short. Still one a minute, and
            // not while the Mac is writing to swap, unless it has waited 30 minutes: a Mac that swaps a little all the
            // time kept the brake on, and the 10-minute rule never fired.
            let waited = now.timeIntervalSince1970 - j.started
            // One such copy a minute across all crowds, not one per crowd: 8 crowds held at once would let 8 go together.
            // And never one known to need 1 GB or more than is really free.
            let longWait = waited >= 600 && (!braking || waited >= 1800) && now.timeIntervalSince(lastLongWait) > 60
                && (n < Self.bigBytes || n <= free)
            let stuck = (room > 0 || longWait) && now.timeIntervalSince(lastProgress[j.crowd!] ?? now) > 60
            let alone = !othersRunning(j)
            // Only on the word of copies that have finished: a running copy that looks settled at 9 MB may be about
            // to load 50, and trusting it let a whole swarm through at once (1,313 MB against a 315 MB limit).
            let probe = Self.isProbe(j.signature)
            let tiny = j.hatched && (probe || recentPeak(j.signature, now: now) != nil)
                && (costOf(j).map { Self.tinyGroup(estimate: $0, copies: probe ? 1 : members[j.crowd!]!.count) } ?? false)
            let fits = tiny || (!braking && n <= room)
            // A known heavy job needs the same budget even when it runs alone.
            let known = profiles.peak(j.signature) != nil && !Self.isGenericName(j.signature)
            let tooBig = waited < 600 && ((n >= Self.bigBytes && n > free)
                || (known && Self.needsRoom(n, room: room, pressure: status.pressure, braking: braking)))
            let spikeWait = spike && n >= Self.tinyBytes && waited < MemorySpike.seconds
            if !spikeWait && !tooBig && (fits || alone || stuck) {
                if j.state == .paused {
                    resume(j.pid, why: fits ? (n <= room ? "room for it now" : "it's too small to be worth holding") : n >= Self.bigBytes || (!alone && room <= 0) ? "it waited 10 minutes, so it goes"
                        : alone ? "nothing else in its group is running" : "its group let nothing in for a minute, so one goes")
                }
                if !fits, !alone, room <= 0 { lastLongWait = now }
                lastProgress[j.crowd!] = now
                jobs[j.pid]?.seen = true
                runningIn[j.crowd!]! += 1
                room -= n
            } else if !j.seen {
                jobs[j.pid]?.seen = true
                if lastProgress[j.crowd!] == nil { lastProgress[j.crowd!] = now }
                let copies = members[j.crowd!]!.count
                hold(j.pid, why: spikeWait ? "memory use is rising quickly" : copies > 1 ? "waiting for room: \(copies) copies of \(j.name) started at once"
                    : "waiting for room to start a \(formatBytes(UInt64(n))) job")
                if jobs[j.pid]?.state == .running {
                    runningIn[j.crowd!]! += 1
                    room -= n
                }
            }
        }
    }

    private func sample(_ job: inout Job, now: Date) {
        guard let usage = Proc.usage(job.pid) else { return }
        let cpu = machToNanos(usage.ri_user_time + usage.ri_system_time)
        let dt = now.timeIntervalSince(job.sampledAt)
        // Too soon for a rate: note the peak only. Taking the footprint too would make the next rate compare
        // against a reading newer than sampledAt, and read real growth as none.
        if dt < Self.minRateGap, dt >= 0 { job.peak = max(job.peak, usage.ri_phys_footprint); return }
        if dt < 30 {
            let grow = (Double(usage.ri_phys_footprint) - Double(job.footprint)) / dt
            job.growthPerSec = job.state == .paused ? 0 : 0.5 * job.growthPerSec + 0.5 * grow
            job.cpuCores = Double(cpu &- job.cpuNanos) / 1e9 / dt
            if job.state == .running { job.runSeconds += dt } else { job.waitSeconds += dt }
        }
        job.footprint = usage.ri_phys_footprint
        job.peak = max(job.peak, job.footprint)
        job.cpuNanos = cpu
        job.sampledAt = now
    }

    // MARK: - Pause and resume

    /// A job with children has already started work. Never freeze its tree.
    func hold(_ pid: Int32, why: String) {
        guard var j = jobs[pid], j.state == .running, !j.isAgent, j.hatched,
              j.tree == j.footprint, j.cpuNanos < 50_000_000, j.peak < Self.tinyBytes else { return }
        j.state = .paused; j.pausedAt = Date(); j.growthPerSec = 0
        jobs[pid] = j
        // Recorded on disk before it's stopped, so a watcher that dies at any moment never strands it.
        if mode == .enforce { pendingStops[pid] = why }
        else { recordHold(j, why: why) }
        if deciding { pausedChanged = true } else { commitPaused() }
    }

    private func recordHold(_ j: Job, why: String) {
        log("\(mode == .watch ? "Would hold" : "Holding") \(j.name) (\(formatBytes(j.tree))) — \(why)")
        if decisions[j.pid] == nil { decisions[j.pid] = (Date(), j.tree, mode.rawValue, "hold") }
        episodes.decisionMade(at: Date())
    }

    public func resume(_ pid: Int32, why: String) {
        guard var j = jobs[pid], j.state == .paused else { return }
        // Held and let go in the same round: it was never stopped, so there's nothing to wake.
        if pendingStops.removeValue(forKey: pid) == nil, j.stopped, let i = Proc.bsdInfo(pid), startTime(i) == j.started {
            kill(pid, SIGCONT)
        }
        j.state = .running; j.pausedAt = nil; j.stopped = false
        jobs[pid] = j
        if deciding { pausedChanged = true } else { savePaused() }
        log("\(mode == .watch ? "Would start" : "Started") \(j.name) — \(why)")
    }

    public func resumeAll(reason: String) {
        for j in jobs.values where j.state == .paused { resume(j.pid, why: reason) }
    }

    /// If a previous governor died while holding jobs paused, let them go. Nothing stays frozen forever.
    private func recoverPaused() {
        guard let data = try? Data(contentsOf: pausedFile),
              let list = try? JSONDecoder().decode([[Double]].self, from: data) else { return }
        for entry in list where entry.count == 2 {
            // A damaged file must not crash every launch: Int32() traps on a number out of range.
            guard let pid = Int32(exactly: entry[0]) else { continue }
            if let info = Proc.bsdInfo(pid), startTime(info) == entry[1] { kill(pid, SIGCONT) }
        }
        try? FileManager.default.removeItem(at: pausedFile)
    }

    /// Saves the paused list, then stops what was held this round. If the list can't be saved (the folder was deleted,
    /// the disk is full), nothing is stopped: a copy stopped with no record would stay frozen if the watcher died.
    private func commitPaused() {
        let saved = savePaused()
        guard !pendingStops.isEmpty else { return }
        guard saved else {
            for pid in pendingStops.keys { jobs[pid]?.state = .running; jobs[pid]?.pausedAt = nil }
            log("Couldn't save the list of held jobs in \(stateDir.path), so \(pendingStops.count) held this round run instead")
            pendingStops.removeAll()
            return
        }
        var gone = false
        for (pid, why) in pendingStops {
            // A fork can exec or acquire a child while the recovery file is saved.
            guard let job = jobs[pid], stopNewborn(job) else {
                jobs[pid]?.state = .running; jobs[pid]?.pausedAt = nil; gone = true
                continue
            }
            jobs[pid]?.stopped = true
            recordHold(job, why: why)
        }
        pendingStops.removeAll()
        if gone { savePaused() }
    }

    private func stopNewborn(_ job: Job) -> Bool {
        let pid = job.pid
        guard let info = Proc.bsdInfo(pid), info.pbi_uid == getuid(),
              startTime(info) == job.started, Int32(info.pbi_ppid) == job.ppid,
              FastPath.now() - job.started < 1,
              let parent = Proc.bsdInfo(job.ppid), !isAgent(job.ppid, parent) else { return false }
        cache[pid] = nil
        let current = details(pid, info)
        guard !current.agent, !current.isHelper, !current.isRunner else { return false }
        // A shell can turn into its worker during the disk write. Let the next
        // scan check the new executable against the same age and activity limits.
        guard current.signature == job.signature, current.args == job.args, !current.path.isEmpty else {
            execed.insert(pid)
            jobs[pid]?.seen = false
            return false
        }
        guard let usage = Proc.usage(pid), usage.ri_phys_footprint < Self.tinyBytes,
              machToNanos(usage.ri_user_time + usage.ri_system_time) < 50_000_000,
              !Proc.hasChildren(pid) else { return false }
        return kill(pid, SIGSTOP) == 0
    }

    /// True once it's on disk. The folder is made again if it was deleted while running, then it tries once more.
    @discardableResult private func savePaused() -> Bool {
        // What is stopped, or about to be: written before the stop, so a watcher that dies at any moment strands nothing.
        let list = jobs.values.filter { $0.state == .paused && ($0.stopped || pendingStops[$0.pid] != nil) }
            .map { [Double($0.pid), $0.started] }
        guard let data = try? JSONEncoder().encode(list) else { return false }
        if (try? data.write(to: pausedFile, options: .atomic)) != nil { return true }
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        return (try? data.write(to: pausedFile, options: .atomic)) != nil
    }

    /// Tests log into their private folder, so they never clutter the log you read.
    private static let logURL = isRealApp ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Headroom.log")
        : stateDir.appendingPathComponent("Headroom.log")
    private static let stamp = ISO8601DateFormatter()
    public static func appendLog(_ text: String) { appendLog([text]) }
    static func appendLog(_ texts: [String]) {
        let at = stamp.string(from: Date())
        let line = texts.map { "\(at) \($0)\n" }.joined()
        Measure.appendBytes(Data(line.utf8), to: logURL)
    }
    private func log(_ text: String) {
        if deciding { pendingLog.append(text) } else { Self.appendLog(text) }
        events.append(Event(date: Date(), text: text))
        if events.count > 100 { events.removeFirst(events.count - 100) }
    }

    // MARK: - Who counts as agent work

    struct Lite { let pid: Int32; let ppid: Int32; let started: TimeInterval; let name: String; let signature: String; let crowd: Int32?; let isAgent: Bool; let hatched: Bool; var args: [String] = []; var folder: String? = nil }

    /// Processes started by an AI agent: anything below an agent in the process tree (including agents
    /// that scripts start, like 48 copies of `claude -p`), plus jobs that were disowned (parent gone) but
    /// still carry the process group of the shell that started them. The sessions you opened are never
    /// included, and apps you open yourself are their own group leaders, so they never match.
    private var lastScan: (pids: [Int32], scope: Int32?, result: [Lite]) = ([], nil, [])
    private func scanManaged() -> [Lite] {
        let uid = getuid(), me = getpid()
        var result: [Lite] = []
        // Ask the kernel only about processes we haven't seen; refresh everything once a second
        // (parents change when a job is disowned, and pids get reused).
        scans += 1
        let full = scans % 10 == 0
        let pids = Proc.myPids()
        // Between full refreshes, known processes keep their last facts. So if no process started or ended,
        // this scan would give exactly the last answer: reuse it. Most ticks end here.
        if !full, execed.isEmpty, pids == lastScan.pids, scope == lastScan.scope { return lastScan.result }
        defer { lastScan = (pids, scope, result) }
        var info = [Int32: proc_bsdinfo](minimumCapacity: lastInfo.count + 32)
        let fresh = execed
        execed = []
        for pid in pids {
            if !full, !fresh.contains(pid), let known = lastInfo[pid] { info[pid] = known }
            else if let i = Proc.bsdInfo(pid), i.pbi_uid == uid { info[pid] = i }
        }
        lastInfo = info

        var agentMemo = [Int32: Bool](minimumCapacity: info.count)
        func underAgent(_ pid: Int32, depth: Int = 0) -> Bool {
            if let hit = agentMemo[pid] { return hit }
            guard depth < 64, let i = info[pid], pid > 1 else { return false }
            let r = isAgent(pid, i) || underAgent(Int32(i.pbi_ppid), depth: depth + 1)
            agentMemo[pid] = r
            return r
        }

        // A batch already admitted its own jobs. Plug-ins and their workers
        // belong to the client until it disconnects.
        var runnerMemo = [Int32: Bool](minimumCapacity: info.count)
        func underRunner(_ pid: Int32, depth: Int = 0) -> Bool {
            if !Self.isRealApp, pid == scope { return false }
            if let hit = runnerMemo[pid] { return hit }
            guard depth < 64, let i = info[pid], pid > 1 else { return false }
            let d = details(pid, i)
            let r = d.isRunner || d.isHelper || underRunner(Int32(i.pbi_ppid), depth: depth + 1)
            runnerMemo[pid] = r
            return r
        }

        let now = Date()
        // A group's number goes to a new process once every process in the group has ended. Forget a group with no
        // process left, or whose leader is now a different process: your own terminal build that got the number was
        // treated as agent work, and held.
        let liveGroups = Set(info.values.map { Int32($0.pbi_pgid) })
        agentGroups = agentGroups.filter { pgid, g in
            liveGroups.contains(pgid) && now.timeIntervalSince(g.seen) < 6 * 3600 && (info[pgid].map { startTime($0) == g.leader } ?? true)
        }
        result = []
        var forkWatch: [Int32] = []
        // A session you opened: an agent that has a parent to itself (the Claude app gives each session its
        // own wrapper; each terminal tab has its own shell), or was opened by an app. Many agents under one
        // parent are a script's swarm, and agents started by agents are sub-agents: both are agent work.
        // A session's own tool calls are never a crowd (Claude waits on each one); copies further down are.
        var agentsUnder: [Int32: Int] = [:]
        for (pid, i) in info where isAgent(pid, i) { agentsUnder[Int32(i.pbi_ppid), default: 0] += 1 }
        func isSession(_ pid: Int32) -> Bool {
            guard let i = info[pid], isAgent(pid, i) else { return false }
            let ppid = Int32(i.pbi_ppid)
            if underAgent(ppid) { return false }
            guard ppid > 1, let parent = info[ppid], !details(ppid, parent).isApp else { return true }
            return agentsUnder[ppid, default: 0] < 2
        }
        func lite(_ pid: Int32, _ i: proc_bsdinfo) -> Lite {
            let d = details(pid, i), ppid = Int32(i.pbi_ppid), pgid = Int32(i.pbi_pgid)
            // The parent (tick() adds which burst). A disowned job has lost its parent, so the shell's group stands in.
            let protected = d.agent || (info[ppid].map { isAgent(ppid, $0) } ?? false)
            let crowd: Int32? = protected ? nil : ppid > 1 ? ppid : pgid != pid && pgid > 1 ? -pgid : nil
            // A shell running a one-liner usually replaces itself with its worker.
            // Wait for that executable so the worker gets the admission decision.
            let wrapper = ["sh", "bash", "zsh"].contains((d.path as NSString).lastPathComponent)
                && (d.args.count <= 1 || d.args.dropFirst().first == "-c")
            let hatched = !wrapper && !d.path.isEmpty && !d.args.isEmpty
                && (info[ppid].map { details(ppid, $0).signature != d.signature } ?? false)
            if !hatched, now.timeIntervalSince1970 - startTime(i) < 0.3 { execed.insert(pid) }
            return Lite(pid: pid, ppid: ppid, started: startTime(i), name: d.name, signature: d.signature, crowd: crowd, isAgent: d.agent,
                        hatched: hatched, args: d.args, folder: d.folder)
        }
        for (pid, i) in info where pid != me {
            let ppid = Int32(i.pbi_ppid), pgid = Int32(i.pbi_pgid)
            // Cheapest test first: almost every process is nowhere near an agent. All the tests below must pass
            // anyway, so asking this one first changes no answer, only skips work.
            let inTree = scope == nil && underAgent(ppid)
            let disowned = ppid == 1 && pgid != pid && pgid > 1
            if scope == nil, !inTree, !disowned, agentGroups[pgid] == nil, !isAgent(pid, i) { continue }
            if scope == nil { forkWatch.append(pid) } // agent work and its sessions: where crowds are born
            guard !isSession(pid), !underRunner(pid),
                  !(Self.isRealApp && details(pid, i).isProofJob) else { continue } // keep proof jobs out of real learning, but never hide them from the watcher under test
            if let parent = info[ppid], details(ppid, parent).isApp { continue }
            // An app you opened. An app an agent started and then disowned (`blender … &` from a shell that exits) is
            // agent work, and still carries that shell's group: skipping it let a 6.4 GB Blender run unseen, and the Mac froze.
            if details(pid, i).isApp, ppid == 1, !disowned { continue }
            if let scope {
                var cur = ppid, hops = 0, inside = false
                while cur > 1, hops < 64, let ci = info[cur] { if cur == scope { inside = true; break }; cur = Int32(ci.pbi_ppid); hops += 1 }
                guard inside else { continue }
            }
            if inTree { agentGroups[pgid] = (now, agentGroups[pgid]?.leader ?? info[pgid].map(startTime)) }
            if scope != nil { forkWatch.append(pid) }
            result.append(lite(pid, i))
        }
        if let scope { forkWatch.append(scope) }
        watchForBirths(forkWatch, alive: full ? Set(pids) : nil)
        return result
    }

    static let agentMarkers = ["/claude-code/", "@anthropic-ai/claude-code", "@openai/codex", "/codex", "gemini-cli", "cursor-agent", "opencode",
                               "/Antigravity.app/Contents/Resources/bin/language_server", "/.gemini/antigravity/bin/", "/antigravity-cli/"]

    private func isAgent(_ pid: Int32, _ i: proc_bsdinfo) -> Bool { details(pid, i).agent }

    /// Path and arguments never change for a given process, so read them once.
    private func details(_ pid: Int32, _ i: proc_bsdinfo) -> Details {
        var comm = i.pbi_comm
        let (c0, c1) = withUnsafeBytes(of: &comm) { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        let key = Key(sec: i.pbi_start_tvsec, usec: i.pbi_start_tvusec, c0: c0, c1: c1)
        if let hit = cache[pid], hit.key == key { return hit.details }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        let args = Proc.arguments(pid)
        let exe = (path as NSString).lastPathComponent
        let agent = Classify.isAgent(path, args)
        let isApp = !agent && path.contains(".app/") && !Classify.devBundleMarkers.contains { path.contains($0) }
        let folder = Proc.workingDirectory(pid)
        let value = Details(path: path, args: args, agent: agent, name: displayName(path, args), signature: Self.signature(path, args),
                            isApp: isApp, isProofJob: ([path] + args).contains { $0.contains("/headroom-proof.") },
                            isRunner: exe == "headroom" && args.dropFirst().first == "run",
                            isHelper: folder?.hasPrefix(CodexHelper.cache) == true || args.prefix(2).contains { $0.contains("/mcp/") },
                            folder: folder)
        if cache.count > 5000 { cache.removeAll() }
        // A path that couldn't be read while the process was starting (mid-exec) is asked again, not kept as "". One
        // that can never be read (some processes refuse) is kept, or it would be read again on every look.
        if !path.isEmpty || FastPath.now() - startTime(i) > 2 { cache[pid] = (key, value) }
        return value
    }

    /// True for a bare interpreter or shell name, which says nothing about the work it's doing.
    public static func isGenericName(_ signature: String) -> Bool {
        interpreters.contains(signature.lowercased()) || anonymousPython(signature) || signature == "headroom"
    }
    static let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "java", "perl", "sh", "bash", "zsh"]

    static func anonymousPython(_ signature: String) -> Bool {
        signature == "python -" || signature == "python -c"
    }

    static func isCheck(_ signature: String) -> Bool {
        switch signature {
        case "headroom check", "headroom status", "headroom hook", "headroom leftovers": return true
        default: return false
        }
    }

    /// "What kind of job is this", stable across runs: the program, plus the script for interpreters, plus the
    /// subcommand for git (a 2 MB `git status` and a 1.2 GB `git repack` aren't the same kind of job).
    public static func signature(_ path: String, _ args: [String]) -> String {
        let exe = (path as NSString).lastPathComponent
        if exe == "headroom" {
            let verb = args.dropFirst().first { !$0.hasPrefix("-") } ?? "status"
            switch verb {
            case "check", "status", "hook", "leftovers", "run", "report", "history", "chats", "learned":
                return "headroom " + verb
            case "disk":
                let action = args.dropFirst(2).first ?? "status"
                return ["share", "keep", "adopt", "trim"].contains(action) ? "headroom disk " + action : "headroom disk"
            default: return exe
            }
        }
        if exe == "git" {
            var rest = args.dropFirst()[...]
            while let a = rest.first, a.hasPrefix("-") { rest = rest.dropFirst(a == "-C" || a == "-c" ? 2 : 1) }
            return rest.first.map { "git " + $0 } ?? exe
        }
        // One name for one interpreter. On a Mac `python3` becomes a stub, then python3, then a binary called `Python`:
        // judged by that last name every Python script was one kind of job, and each copy changed name as it started,
        // so what one wave of a crowd taught never applied to the next.
        let lower = exe.lowercased(), interp = lower.hasPrefix("python") ? "python" : lower
        guard Self.interpreters.contains(interp) else { return exe }
        // The script is the first word that isn't a flag or a flag's value. Code given inline (`node -e '…'`,
        // `python -c '…'`) is one kind of job, not a name: 30 lines of JavaScript had become a job's name.
        var rest = args.dropFirst()[...]
        while let a = rest.first, a.hasPrefix("-") || a.allSatisfy(\.isNumber) {
            if interp == "python", a == "-" { return "python -" }
            // A shell's one-liner is named by what it runs, the way a batch names it: `sh -c 'cd x && make'` is
            // "sh -c make". Named by its text, every one-liner was a new, unknown kind of job.
            if a == "-c", ["sh", "bash", "zsh"].contains(interp), let script = rest.dropFirst().first {
                let inner = Runner.signature(script)
                return interp + " -c" + (inner == "job" ? "" : " " + inner)
            }
            if inlineFlags.contains(a) { return interp + " " + a }
            if a == "-m", rest.count > 1 { return interp + " " + rest.dropFirst().first! } // python -m pytest
            rest = rest.dropFirst(valueFlags.contains(a) ? 2 : 1)
        }
        guard let script = rest.first else { return interp == "python" ? "python -" : exe }
        return interp + " " + (script as NSString).lastPathComponent
    }
    /// Flags whose value is code to run, not a script file.
    static let inlineFlags: Set<String> = ["-e", "-c", "-p", "--eval", "--print"]
    /// Flags that take the next word as their value (node's `-r ts-node/register`, python's `-W ignore`).
    static let valueFlags: Set<String> = ["-r", "--require", "--import", "--loader", "-W", "-X", "--inspect-port", "--title"]

    /// A real kind of job, not a fragment of a command line. Flags (`-n` from `nice -n 19 blender`) and shell
    /// punctuation got learned as job names, and the hook then warned about every `sed -n` that a 2.6 GB job was coming.
    public static func isJobName(_ signature: String) -> Bool {
        guard let first = signature.first, first != "-", signature.count <= 100 else { return false }
        return !signature.contains { "\n;{}'\"`$<>|&,".contains($0) }
    }

    private func displayName(_ path: String, _ args: [String]) -> String {
        let sig = Self.signature(path, args)
        guard let sp = sig.firstIndex(of: " "), Self.interpreters.contains(String(sig[..<sp])) else { return sig }
        return "\(sig[sig.index(after: sp)...]) (\(sig[..<sp]))"
    }
}

func startTime(_ i: proc_bsdinfo) -> TimeInterval {
    TimeInterval(i.pbi_start_tvsec) + TimeInterval(i.pbi_start_tvusec) / 1e6
}

