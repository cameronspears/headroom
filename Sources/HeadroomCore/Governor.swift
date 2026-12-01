import Darwin
import Foundation

/// Admission control for work that AI agents start.
///
/// macOS shares memory fairly between everything, so when an agent starts eight heavy jobs at once,
/// all eight fight, the Mac swaps, and everything slows to a crawl. The governor knows which processes
/// are agent batch work and can wait. It keeps a reserve of memory free by pausing the newest jobs
/// (SIGSTOP) and resuming them oldest-first as room appears, like a queue. It learns each kind of
/// job's peak memory, so the next run is held back *before* it overshoots instead of after.
public final class Governor {
    public enum State: String, Codable { case running, paused }

    public struct Job: Codable, Identifiable {
        public let pid: Int32
        public let started: TimeInterval
        public let name: String
        public let signature: String
        public internal(set) var footprint: UInt64 = 0
        public internal(set) var peak: UInt64 = 0
        public internal(set) var growthPerSec: Double = 0
        public internal(set) var cpuCores: Double = 0
        public internal(set) var state: State = .running
        public internal(set) var pausedAt: Date?
        public internal(set) var runSeconds: Double = 0
        public internal(set) var waitSeconds: Double = 0
        var cpuNanos: UInt64 = 0
        var sampledAt: Date = .distantPast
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
    /// watch: decide and log, but never pause anything. enforce: actually pause and resume.
    public enum Mode: String { case watch, enforce }
    public var mode: Mode = .watch {
        didSet {
            guard mode != oldValue else { return }
            if mode == .watch { resumeAll(reason: "switched to watching") }
            else { for (pid, j) in jobs where j.state == .paused { jobs[pid]?.state = .running; jobs[pid]?.pausedAt = nil } }
            log(mode == .watch ? "Watching only: decisions are logged, nothing is paused" : "Holding back agent jobs for real")
        }
    }
    public private(set) var jobs: [Int32: Job] = [:]
    public private(set) var events: [Event] = []
    public private(set) var status = MemoryStatus.read()
    public let profiles: Profiles

    static let heavyBytes: UInt64 = 150 << 20
    public static func defaultReserve(_ total: UInt64) -> UInt64 { max(1 << 30, total / 16) }
    /// What admission plans with: memory that's truly free or instantly droppable. Strict on purpose;
    /// starvation is prevented by maxWait and by always letting a lone big job run.
    public static func plannable(_ s: MemoryStatus) -> UInt64 { s.availableBytes }
    static let stateDir: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Headroom")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let hysteresis: Int64 = 512 << 20
    private let stateDir: URL
    private var pausedFile: URL { stateDir.appendingPathComponent("paused.json") }
    private var agentGroups: [Int32: Date] = [:]
    private struct Key: Hashable { let pid: Int32; let sec: UInt64; let usec: UInt64; let c0: UInt64; let c1: UInt64 }
    private struct Details {
        let path: String; let args: [String]; let agent: Bool
        let name: String; let signature: String
        /// A helper an app started for itself (browser tabs, renderers). Never ours to pause.
        let isApp: Bool
    }
    private var cache: [Key: Details] = [:]
    private var lastProgress = Date()
    private var lastInfo: [Int32: proc_bsdinfo] = [:]
    private var scans = 0
    private let lockFD: Int32

    /// Returns nil if another governor (the app or `headroom govern`) is already running.
    public init?(reserveBytes: UInt64? = nil) {
        stateDir = Governor.stateDir
        lockFD = open(stateDir.appendingPathComponent("governor.lock").path, O_CREAT | O_RDWR, 0o644)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return nil }
        let total = MemoryStatus.read().totalBytes
        self.reserveBytes = reserveBytes ?? Governor.defaultReserve(total)
        profiles = Profiles()
        recoverPaused()
    }

    deinit { resumeAll(reason: "Governor stopped"); profiles.flush(); close(lockFD) }

    // MARK: - The loop

    /// One look at the system and one round of decisions. Call ~10 times a second; it costs ~1 ms.
    public func tick() {
        status = MemoryStatus.read()
        let now = Date()
        var next: [Int32: Job] = [:]
        var born: [Job] = []
        for lite in scanManaged() {
            var job: Job
            if let old = jobs[lite.pid], old.started == lite.started, old.signature == lite.signature { job = old } else {
                job = Job(pid: lite.pid, started: lite.started, name: lite.name, signature: lite.signature)
                setpriority(PRIO_PROCESS, id_t(lite.pid), 5) // let your own apps win the CPU
                born.append(job)
            }
            sample(&job, now: now)
            next[lite.pid] = job
        }
        // Learn from every job that finished, light or heavy, so the next run needs no guessing.
        for (pid, old) in jobs where (next[pid] == nil || next[pid]?.started != old.started || next[pid]?.signature != old.signature) && old.peak > 0 {
            let cores = old.runSeconds > 0.5 ? Double(old.cpuNanos) / 1e9 / old.runSeconds : nil
            if profiles.record(old, cores: cores), old.peak >= Self.heavyBytes {
                log("Learned: \(old.name) needs about \(formatBytes(old.peak))")
            }
        }
        profiles.saveIfNeeded()
        jobs = next
        if jobs.values.contains(where: { $0.state == .running && $0.cpuCores > 0.1 }) { lastProgress = now }
        decide(now: now, born: born.sorted { $0.started < $1.started })
    }

    static let growing = Double(20 << 20)   // bytes/s: still allocating
    /// Nothing smaller than this is ever paused. Claude waits on small tools (CLIs, hooks), and
    /// freezing one stalls a whole session. The governor is for render- and build-sized work.
    static let pauseMin: UInt64 = 256 << 20
    /// The longest any job waits. After this it's let back in, so nothing can starve.
    static let maxWait: TimeInterval = 120
    /// One line for everything: what counts as big, what can wait, what counts as running.
    /// Well above CLI tools (~100 MB), low enough that waiting copies don't hold much.
    static var provenHeavy: UInt64 { pauseMin }

    /// A job has "settled" once it has run a second and stopped growing. Its size is then a good guess.
    func settled(_ j: Job, now: Date) -> Bool {
        now.timeIntervalSince1970 - j.started > 1 && j.growthPerSec < Self.growing
    }

    /// Expected peak memory: learned from past runs, or from a settled copy running right now.
    func estimate(_ j: Job, now: Date) -> UInt64? {
        if let p = profiles.peak(j.signature) { return p }
        let peers = jobs.values.filter { $0.signature == j.signature && $0.state == .running && settled($0, now: now) }
        return peers.map(\.peak).max().map { $0 + $0 / 5 }
    }

    /// How much more memory a running job is still expected to take.
    func expectedGrowth(_ j: Job, now: Date) -> Int64 {
        if let est = estimate(j, now: now) { return max(0, Int64(est) - Int64(j.footprint)) }
        return Int64(max(0, j.growthPerSec)) // unknown: about one more second at its current pace
    }

    func isHeavy(_ j: Job) -> Bool {
        j.footprint >= Self.pauseMin || (profiles.peak(j.signature) ?? 0) >= Self.pauseMin
    }

    private var lastResume = Date.distantPast
    private var lastSwapouts: UInt64?
    private var brakeUntil = Date.distantPast

    private func decide(now: Date, born: [Job]) {
        let reserve = Int64(reserveBytes)
        let bornPids = Set(born.map(\.pid))
        var running: [Job] { jobs.values.filter { $0.state == .running }.sorted { $0.started < $1.started } }
        // Hard evidence beats any forecast: if pages are being written to swap right now, brake.
        let swapping = lastSwapouts.map { status.swapouts > $0 + 64 } ?? false
        lastSwapouts = status.swapouts
        if swapping { brakeUntil = now.addingTimeInterval(3) }
        var budget = Int64(status.availableBytes) - reserve
            - running.filter { !bornPids.contains($0.pid) }.reduce(0) { $0 + expectedGrowth($1, now: now) }
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        var coresUsed = running.filter { isHeavy($0) && !bornPids.contains($0.pid) }
            .reduce(0.0) { $0 + (profiles.cores($1.signature) ?? max(1, $1.cpuCores)) }
        func heavyRunning(except pid: Int32) -> Bool { running.contains { $0.pid != pid && isHeavy($0) } }
        var acted = false

        // 1. Known heavy jobs are admitted at birth only if their learned size and CPU fit.
        for j in born {
            guard let peak = profiles.peak(j.signature), peak >= Self.pauseMin else { continue }
            let jobCores = profiles.cores(j.signature) ?? 1
            if heavyRunning(except: j.pid), Int64(peak) > budget {
                pause(j.pid, why: "needs about \(formatBytes(peak)), waiting for room"); acted = true
            } else if heavyRunning(except: j.pid), coresUsed + jobCores > cores + 0.5 {
                pause(j.pid, why: "all \(Int(cores)) cores are busy, it'll finish sooner in turn"); acted = true
            } else { budget -= Int64(peak); coresUsed += jobCores }
        }

        // 2. Unknown kinds: once a second copy proves heavy while the first is still growing, it waits.
        //    Tiny commands never cross the line, so they're never touched.
        var learning: Set<String> = []
        for j in running where profiles.peak(j.signature) == nil && j.footprint >= Self.provenHeavy && !settled(j, now: now) {
            if learning.contains(j.signature) {
                pause(j.pid, why: "waiting to see how much memory the first one needs"); acted = true
            } else { learning.insert(j.signature) }
        }

        // 3. Emergency: forecast doesn't fit. Pause the newest job that is still growing (pausing a job
        //    that has finished allocating frees nothing). One per tick, then look again.
        if budget < 0 || swapping, running.filter(isHeavy).count > 1,
           let j = running.last(where: { isHeavy($0) && $0.growthPerSec > Self.growing }) {
            pause(j.pid, why: swapping ? "the Mac started swapping" : "only \(formatBytes(status.availableBytes)) truly free"); acted = true
        }

        // 4. Resume the longest-waiting job when its expected need fits. One at a time, with a short gap
        //    so the last decision shows up in the numbers before the next.
        let oldestWait = jobs.values.compactMap(\.pausedAt).min().map { now.timeIntervalSince($0) } ?? 0
        let stalled = now.timeIntervalSince(lastProgress) > 10 || oldestWait > Self.maxWait
        guard !acted, now > brakeUntil || stalled, now.timeIntervalSince(lastResume) > 0.3 || stalled,
              let j = jobs.values.filter({ $0.state == .paused }).min(by: { ($0.pausedAt ?? now) < ($1.pausedAt ?? now) })
        else { return }
        let nothingRunning = !heavyRunning(except: j.pid)
        let fits: Bool
        if let est = estimate(j, now: now) {
            fits = Int64(est) - Int64(j.footprint) < budget - Self.hysteresis
                && coresUsed + (profiles.cores(j.signature) ?? 1) <= cores + 0.5
        } else {
            // Size unknown and a copy is still showing us: wait for it.
            fits = !running.contains { $0.signature == j.signature } && budget > Self.hysteresis * 2
        }
        if nothingRunning || stalled || fits {
            resume(j.pid, why: oldestWait > Self.maxWait ? "waited 2 minutes, its turn regardless"
                   : stalled ? "running jobs were stuck waiting" : nothingRunning ? "its turn" : "room for it now")
            lastResume = now; lastProgress = now
        }
    }

    private func sample(_ job: inout Job, now: Date) {
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(job.pid, RUSAGE_INFO_V4, $0) }
        } == 0
        guard ok else { return }
        let cpu = machToNanos(usage.ri_user_time + usage.ri_system_time)
        let dt = now.timeIntervalSince(job.sampledAt)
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

    public func pause(_ pid: Int32, why: String) {
        guard var j = jobs[pid], j.state == .running else { return }
        if mode == .enforce { guard kill(pid, SIGSTOP) == 0 else { return } }
        j.state = .paused; j.pausedAt = Date(); j.growthPerSec = 0
        jobs[pid] = j
        savePaused()
        log("\(mode == .watch ? "Would pause" : "Paused") \(j.name) (\(formatBytes(j.footprint))) — \(why)")
    }

    public func resume(_ pid: Int32, why: String) {
        guard var j = jobs[pid], j.state == .paused else { return }
        if mode == .enforce { kill(pid, SIGCONT) }
        j.state = .running; j.pausedAt = nil
        jobs[pid] = j
        savePaused()
        log("\(mode == .watch ? "Would resume" : "Resumed") \(j.name) — \(why)")
    }

    public func resumeAll(reason: String) {
        for j in jobs.values where j.state == .paused { resume(j.pid, why: reason) }
    }

    /// If a previous governor died while holding jobs paused, let them go. Nothing stays frozen forever.
    private func recoverPaused() {
        guard let data = try? Data(contentsOf: pausedFile),
              let list = try? JSONDecoder().decode([[Double]].self, from: data) else { return }
        for entry in list where entry.count == 2 {
            let pid = Int32(entry[0])
            if let info = Proc.bsdInfo(pid), startTime(info) == entry[1] { kill(pid, SIGCONT) }
        }
        try? FileManager.default.removeItem(at: pausedFile)
    }

    private func savePaused() {
        let list = mode == .watch ? [] : jobs.values.filter { $0.state == .paused }.map { [Double($0.pid), $0.started] }
        try? JSONEncoder().encode(list).write(to: pausedFile, options: .atomic)
    }

    private static let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Headroom.log")
    private func log(_ text: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        if let h = try? FileHandle(forWritingTo: Self.logURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: Self.logURL) }
        events.append(Event(date: Date(), text: text))
        if events.count > 100 { events.removeFirst(events.count - 100) }
    }

    // MARK: - Who counts as agent work

    struct Lite { let pid: Int32; let started: TimeInterval; let name: String; let signature: String }

    /// Processes started by an AI agent: anything below an agent in the process tree, plus jobs that were
    /// disowned (parent gone) but still carry the process group of the shell that started them.
    /// Apps you open yourself are their own group leaders, so they never match.
    private func scanManaged() -> [Lite] {
        let uid = getuid(), me = getpid()
        // Ask the kernel only about processes we haven't seen; refresh everything once a second
        // (parents change when a job is disowned, and pids get reused).
        scans += 1
        let full = scans % 10 == 0
        var info = [Int32: proc_bsdinfo](minimumCapacity: lastInfo.count + 32)
        for pid in Proc.myPids() {
            if !full, let known = lastInfo[pid] { info[pid] = known }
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

        let now = Date()
        var result: [Lite] = []
        for (pid, i) in info where pid != me && !isAgent(pid, i) {
            let pgid = Int32(i.pbi_pgid)
            if let parent = info[Int32(i.pbi_ppid)], details(Int32(i.pbi_ppid), parent).isApp { continue }
            if details(pid, i).isApp, i.pbi_ppid == 1 { continue } // an app you opened
            if let scope {
                var cur = Int32(i.pbi_ppid), hops = 0, inside = false
                while cur > 1, hops < 64, let ci = info[cur] { if cur == scope { inside = true; break }; cur = Int32(ci.pbi_ppid); hops += 1 }
                guard inside else { continue }
                let d = details(pid, i)
                result.append(Lite(pid: pid, started: startTime(i), name: d.name, signature: d.signature))
                continue
            }
            let inTree = underAgent(Int32(i.pbi_ppid))
            if inTree { agentGroups[pgid] = now }
            let disowned = i.pbi_ppid == 1 && pgid != pid && pgid > 1
            guard inTree || disowned || agentGroups[pgid] != nil else { continue }
            let d = details(pid, i)
            result.append(Lite(pid: pid, started: startTime(i), name: d.name, signature: d.signature))
        }
        agentGroups = agentGroups.filter { now.timeIntervalSince($0.value) < 6 * 3600 }
        return result
    }

    private static let agentMarkers = ["/claude-code/", "@anthropic-ai/claude-code", "@openai/codex", "/codex", "gemini-cli", "cursor-agent", "opencode"]

    private func isAgent(_ pid: Int32, _ i: proc_bsdinfo) -> Bool { details(pid, i).agent }

    /// Path and arguments never change for a given process, so read them once.
    private func details(_ pid: Int32, _ i: proc_bsdinfo) -> Details {
        var comm = i.pbi_comm
        let (c0, c1) = withUnsafeBytes(of: &comm) { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        let key = Key(pid: pid, sec: i.pbi_start_tvsec, usec: i.pbi_start_tvusec, c0: c0, c1: c1)
        if let hit = cache[key] { return hit }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        let args = Proc.arguments(pid)
        let cmd = ([path] + args.prefix(2)).joined(separator: " ")
        let agent = Self.agentMarkers.contains { cmd.contains($0) } || (path as NSString).lastPathComponent == "claude"
        let isApp = !agent && path.contains(".app/") && !Classify.devBundleMarkers.contains { path.contains($0) }
        let value = Details(path: path, args: args, agent: agent, name: displayName(path, args), signature: signature(path, args), isApp: isApp)
        if cache.count > 5000 { cache.removeAll() }
        cache[key] = value
        return value
    }

    private static let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "java", "perl", "sh", "bash", "zsh"]

    /// "What kind of job is this", stable across runs: the program, plus the script for interpreters.
    func signature(_ path: String, _ args: [String]) -> String {
        let exe = (path as NSString).lastPathComponent
        guard Self.interpreters.contains(exe),
              let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return exe }
        return exe + " " + (script as NSString).lastPathComponent
    }

    private func displayName(_ path: String, _ args: [String]) -> String {
        let exe = (path as NSString).lastPathComponent
        let sig = signature(path, args)
        return sig == exe ? exe : sig.replacingOccurrences(of: exe + " ", with: "") + " (\(exe))"
    }
}

func startTime(_ i: proc_bsdinfo) -> TimeInterval {
    TimeInterval(i.pbi_start_tvsec) + TimeInterval(i.pbi_start_tvusec) / 1e6
}

/// Peak memory per kind of job, remembered across runs.
public final class Profiles {
    struct Entry: Codable { var peak: UInt64; var runs: Int; var cores: Double?; var seconds: Double? }
    private var entries: [String: Entry]
    private let file: URL

    public init() {
        file = Governor.stateDir.appendingPathComponent("profiles.json")
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    public func peak(_ signature: String) -> UInt64? { entries[signature]?.peak }
    public func cores(_ signature: String) -> Double? { entries[signature]?.cores }

    /// Leans toward the larger of past and present, so one light run doesn't erase a heavy history.
    /// Heavy jobs also go into a history log, the raw data for smarter scheduling later.
    /// Returns true when this is the first thing learned about the job.
    @discardableResult
    func record(_ job: Governor.Job, cores: Double?) -> Bool {
        let old = entries[job.signature]
        let n = Double(old?.runs ?? 0)
        func avg(_ a: Double?, _ b: Double?) -> Double? {
            guard let b else { return a }
            return a.map { ($0 * min(n, 9) + b) / (min(n, 9) + 1) } ?? b
        }
        entries[job.signature] = Entry(
            peak: max(old?.peak ?? 0, job.peak), // a job killed early must not teach "it's small"
            runs: (old?.runs ?? 0) + 1,
            cores: avg(old?.cores, cores),
            seconds: avg(old?.seconds, job.runSeconds > 0 ? job.runSeconds : nil))
        dirty = true
        if job.peak >= Governor.heavyBytes { appendHistory(job, cores: cores) }
        return old == nil
    }

    private func appendHistory(_ job: Governor.Job, cores: Double?) {
        let line: [String: Any] = ["at": Date().timeIntervalSince1970, "job": job.signature, "peak": job.peak,
                                   "cores": cores ?? 0, "ran": job.runSeconds, "waited": job.waitSeconds]
        guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
        let url = file.deletingLastPathComponent().appendingPathComponent("history.jsonl")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }

    public func flush() { savedAt = .distantPast; saveIfNeeded() }
    private var dirty = false
    private var savedAt = Date.distantPast
    func saveIfNeeded() {
        guard dirty, Date().timeIntervalSince(savedAt) > 2 else { return }
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
        dirty = false; savedAt = Date()
    }

    public var all: [(signature: String, peak: UInt64, runs: Int, cores: Double?, seconds: Double?)] {
        entries.map { ($0.key, $0.value.peak, $0.value.runs, $0.value.cores, $0.value.seconds) }.sorted { $0.peak > $1.peak }
    }
}
