import CryptoKit
import Darwin
import Foundation

/// Runs a batch of commands the way a good dispatcher would: only as many at once as fit in memory,
/// at the batch size that finishes fastest. Nothing starts without room, so nothing has to be paused.
///
/// Every finished job teaches it: peak memory, CPU cores, and seconds per job at each batch size.
/// The next batch of the same kind starts from the fastest known batch size and occasionally tries
/// one more or one fewer, so it keeps getting better (a simple hill-climb).
public final class Runner {
    public struct Result {
        public let total: Int, failed: Int, seconds: Double
        public let logDir: URL
    }

    struct Job {
        let index: Int, signature: String, pid: pid_t, started: Date, reserved: UInt64
        let measuring: Bool
        let previousOutput: FileStamp?
        var footprint: UInt64 = 0, peak: UInt64 = 0, growthPerSec: Double = 0
        var cpuNanos: UInt64 = 0, cpuCores: Double = 0
        /// Most cores seen at once. On a busy Mac the average is squeezed by others; the peak shows what it wants.
        var maxCores: Double = 0
        var concurrencySum = 0, samples = 0, sampledAt = Date()
        /// When it was told to stop for taking too long. It gets 5 seconds to tidy up, then it's killed.
        var stoppedAt: Date?
    }

    let commands: [String]
    let signatures: [String]
    private let groups: [String: [String]]
    let maxParallel: Int?
    /// Only an explicit time limit may interrupt an active job.
    let timeout: Double?
    /// A file each job must write. A job that exits 0 without touching it didn't do its work: a retry that never
    /// started once left a 2-hour-old results file that looked like a fresh success.
    let expect: String?
    let label: String
    /// The most common job type in the batch: what the plan and estimates are about.
    let mainSignature: String
    let say: (String) -> Void
    let profiles: Profiles
    let reserve: UInt64
    public let logDir: URL
    private let statusFile: URL
    private var pending: [Int]
    private var running: [pid_t: Job] = [:]
    // Only exact repeats of an inline command in this batch may reuse its size.
    // Command text stays in memory. A new stdin stream always starts unknown.
    private var inlinePeaks = [String: UInt64]()
    private var done = 0, failed = 0
    private var exploring: [String: (k: Int, finishedAt: Int)] = [:]
    private var explored: Set<String> = []
    private var lastSwapouts: UInt64?
    /// How much macOS had squeezed out of apps, sampled once a second over the last minute.
    private var squeezeLog: [(at: Date, bytes: UInt64)] = []
    private var brakeUntil = Date.distantPast
    /// Why the next job in an idle batch is waiting, and since when.
    private enum Wait { case spike(Date), memory(Date) }
    private var waiting: Wait?
    private let started = Date()
    private let cores = ProcessInfo.processInfo.activeProcessorCount
    /// Why the batch was told to stop (a signal number), if it was.
    private var stopSignal: Int32?
    /// One kqueue wakes the loop the moment a job exits or a stop signal arrives. Polling every 0.25 s left each
    /// slot idle up to a quarter second per job: 40 jobs of 0.05 s took 1.6 s instead of 0.3.
    private let kq = kqueue()
    /// SIGQUIT (Ctrl-backslash) still escapes at once: every job's group is killed outright and the batch exits.
    /// Left alone, it ended the batch and left every job running (they're in their own sessions, out of the terminal's reach).
    static let stopSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]
    /// The stop signals this batch listens for. One that was already ignored when it started (`nohup`, a shell's
    /// background job) stays ignored, for the batch and its jobs: `nohup headroom run` must outlive its terminal.
    private var heard: [Int32] = []

    public init(commands: [String], maxParallel: Int?, label: String?, timeout: Double? = nil, expect: String? = nil, say: @escaping (String) -> Void) {
        self.timeout = timeout
        self.expect = expect
        self.commands = commands
        let profiles = Profiles()
        self.profiles = profiles
        var groups: [String: [String]] = [:]
        signatures = commands.map { command in
            let steps = Runner.programs(command)
            guard let group = Runner.groupName(steps) else { return steps.first ?? "job" }
            groups[group] = steps
            return group
        }
        self.groups = groups
        self.maxParallel = maxParallel
        mainSignature = Dictionary(grouping: signatures, by: { $0 }).max { $0.value.count < $1.value.count }?.key ?? "job"
        self.label = label ?? mainSignature
        self.say = say
        pending = Array(commands.indices)
        reserve = Governor.defaultReserve(MemoryStatus.read().totalBytes)
        // A private state folder (tests, proofs) gets private logs too: they used to land in the real ~/Library/Logs.
        let runs = URL(fileURLWithPath: FastPath.logsDir).appendingPathComponent("runs")
        // The pid keeps two batches of the same name started in the same second apart: they shared a folder, and each
        // one's job-1.log overwrote the other's.
        logDir = runs.appendingPathComponent("\(Runner.stamp(Date()))-\(String(self.label.filter { $0.isLetter || $0.isNumber }.prefix(60)))-\(getpid())")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        Runner.pruneRuns(runs)
        try? FileManager.default.createDirectory(at: Runner.batchDir, withIntermediateDirectories: true)
        statusFile = Runner.batchDir.appendingPathComponent("\(getpid()).json")
    }

    /// A folder name's date, which sorts in time order as text: 2026-12-07T22-52-01Z.
    static func stamp(_ d: Date) -> String { ISO8601DateFormatter().string(from: d).replacingOccurrences(of: ":", with: "-") }
    /// How long a batch's job logs are kept. Nothing removed them: one Mac had 1,146 batch folders after a week.
    static let keepRuns: TimeInterval = 14 * 86400
    /// Removes batch folders older than `keepRuns`, judged by the date in their name, so no folder needs a look of its own.
    static func pruneRuns(_ runs: URL, now: Date = Date()) {
        let cutoff = stamp(now.addingTimeInterval(-keepRuns))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []
        where name.count > cutoff.count && name.first?.isNumber == true && name.prefix(cutoff.count) < cutoff {
            try? FileManager.default.removeItem(at: runs.appendingPathComponent(name))
        }
    }

    // MARK: - The loop

    public func run() -> Result {
        if commands.count > 1, let expect, !expect.contains("{job}") {
            say("Give each job its own file. Use --expect 'result-{job}.json' for result-1.json, result-2.json, and so on.")
            close(kq)
            return Result(total: commands.count, failed: commands.count, seconds: 0, logDir: logDir)
        }
        // Signals arrive as kqueue events instead of handlers, so nothing runs inside a signal handler and the loop
        // notices at once. SIGHUP too: a closed terminal used to kill the batch and leave its jobs running unseen.
        heard = Self.stopSignals.filter { sig in
            var old = sigaction()
            sigaction(sig, nil, &old)
            return unsafeBitCast(old.__sigaction_u.__sa_handler, to: Int.self) != 1 // SIG_IGN is handler 1
        }
        for sig in heard { signal(sig, SIG_IGN) }
        // A reader that goes away (`headroom run … | head -3`, an agent's pipe closing) used to kill the batch on its next
        // line of output, leaving its jobs running with nobody counting their memory. Now the batch carries on unheard.
        signal(SIGPIPE, SIG_IGN)
        // Inherited "ignore child exits" makes macOS reap the jobs itself, and the batch never saw them finish.
        signal(SIGCHLD, SIG_DFL)
        var changes = heard.map { sig in
            kevent(ident: UInt(sig), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        }
        _ = kevent(kq, &changes, Int32(changes.count), nil, 0, nil)
        defer { close(kq); for sig in heard { signal(sig, SIG_DFL) } }
        say(plan())
        var lastSample = Date.distantPast, lastStatus = Date.distantPast
        while !pending.isEmpty || !running.isEmpty {
            if stopSignal == SIGQUIT {
                for pg in running.keys { kill(-pg, SIGKILL) }
                failed += running.count; running.removeAll(); break
            }
            if stopSignal != nil { stopAll(); break }
            reap()
            watchdog()
            // Sampling reads every process, so at most 10 times a second however fast jobs come and go.
            if Date().timeIntervalSince(lastSample) >= 0.1 { sample(); lastSample = Date() }
            if admit() || Date().timeIntervalSince(lastStatus) >= 1 { writeStatus(); lastStatus = Date() }
            nap(seconds: 0.25)
        }
        profiles.flush()
        try? FileManager.default.removeItem(at: statusFile)
        let total = Date().timeIntervalSince(started)
        let notStarted = pending.count
        say("finished \(done) of \(commands.count) in \(Runner.duration(total)), \(failed) failed\(notStarted > 0 ? ", \(notStarted) not started" : ""). Logs: \(logDir.path)")
        return Result(total: commands.count, failed: failed + pending.count, seconds: total, logDir: logDir)
    }

    /// Sleeps until a job exits, a stop signal comes, or the time is up (memory may have freed for the next job).
    private func nap(seconds: Double) {
        var events = Array(repeating: kevent(), count: 16)
        var timeout = timespec(tv_sec: 0, tv_nsec: Int(seconds * 1e9))
        let n = kevent(kq, nil, 0, &events, 16, &timeout)
        for e in events.prefix(Int(max(0, n))) where e.filter == Int16(EVFILT_SIGNAL) { stopSignal = Int32(e.ident) }
    }

    private static func variableStep(_ step: String) -> Bool {
        if step == "job" || Governor.anonymousPython(step) { return true }
        let parts = step.split(separator: " ", maxSplits: 1)
        return parts.count == 2 && Governor.inlineFlags.contains(String(parts[1]))
    }

    // A tree measurement belongs to the entire command. Keep existing component
    // estimates as floors, including legacy entries whose provenance is unknown.
    func budget(_ sig: String) -> UInt64? {
        guard let steps = groups[sig] else { return profiles.peak(sig) }
        var estimate = profiles.peak(sig)
        for step in steps {
            if Self.variableStep(step) {
                estimate = max(estimate ?? 0, UInt64(Governor.unknownCost))
            }
            if !Governor.anonymousPython(step), let peak = profiles.peak(step) {
                estimate = max(estimate ?? 0, peak)
            }
        }
        return estimate
    }

    private func plan() -> String {
        let sig = mainSignature
        let n = commands.count
        let limitNote = timeout.map { " Each may run \(Runner.duration($0)) before it's stopped." }
            ?? ""
        if Governor.anonymousPython(sig) || groups[sig]?.contains(where: Self.variableStep) == true {
            return "\(n) job\(n == 1 ? "" : "s") (\(sig)). Running one at a time because the script can change." + limitNote
        }
        guard profiles.peak(sig) != nil, let peak = budget(sig) else {
            return "\(n) job\(n == 1 ? "" : "s") (\(sig)). First time: running 1 to learn how much memory it needs, then as many as fit." + limitNote
        }
        var facts = [formatBytes(peak)]
        if let c = profiles.cores(sig) { facts.append(String(format: "%.1f cores", c)) }
        if let s = profiles.seconds(sig) { facts.append(Runner.duration(s)) }
        // What memory allows right now, not just what's fastest in theory.
        let room = Governor.plannable(MemoryStatus.read()) - Int64(reserve) - Int64(Runner.reservedByOthers())
        let fits = max(1, Int(room / max(Int64(peak), 1)))
        let fastest = target(sig, same: [], explore: false)
        let k = min(fastest, fits, n)
        let why = fits < min(fastest, n) ? " (memory is tight)" : ""
        let eta = estimate(sig, remaining: n, k: k).map { ", about \(Runner.duration($0))" } ?? ""
        return "\(n) job\(n == 1 ? "" : "s") (\(sig)). Learned: \(facts.joined(separator: ", ")) each. Plan: \(k) at a time\(why)\(eta)." + limitNote
    }

    // MARK: - Starting jobs

    /// Starts what fits. True if it started anything.
    @discardableResult
    private func admit() -> Bool {
        let status = MemoryStatus.read()
        let now = Date()
        if let last = lastSwapouts, status.swapouts > last + 64 { brakeUntil = now.addingTimeInterval(3) }
        lastSwapouts = status.swapouts
        if let fastest = running.values.max(by: { $0.growthPerSec < $1.growthPerSec }) {
            MemorySpike.observe(fastest.growthPerSec, job: fastest.signature,
                                room: Governor.plannable(status) - Int64(reserve), now: now)
        }
        let braking = now <= brakeUntil

        // Memory that appeared because macOS compressed or swapped other apps isn't free: using it pushes
        // the cost onto them. Count what was squeezed since this wave began or a minute ago, whichever is later
        // (the watcher's rule: counted for hours, it adds up to more than all the free memory).
        if running.isEmpty { squeezeLog = [] }
        if squeezeLog.last.map({ now.timeIntervalSince($0.at) >= 1 }) ?? true { squeezeLog.append((now, status.squeezedBytes)) }
        squeezeLog.removeAll { now.timeIntervalSince($0.at) > 60 }
        let base = squeezeLog.first?.bytes ?? status.squeezedBytes
        let squeezedSince = status.squeezedBytes > base ? status.squeezedBytes - base : 0
        guard !pending.isEmpty else { return false }
        // One batch decides at a time, and publishes what it took before letting the next decide.
        // Without this, two batches starting together both see the same free memory and both take it.
        // Waits at most 2 seconds: a batch stopped with Ctrl-Z while deciding keeps the lock, and waiting for it without a
        // limit stopped every other batch on the Mac until that one was resumed. A stopped batch starts nothing, so
        // deciding without it can't double-book what it would take.
        let lock = open(Governor.stateDir.appendingPathComponent("admission.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        let locked = lock >= 0 && Runner.lock(lock, within: 2)
        var started = false
        // What was taken is published before the next batch may decide.
        defer { if started { writeStatus() }; if locked { flock(lock, LOCK_UN) }; if lock >= 0 { close(lock) } }
        let others = Runner.activeBatches().filter { $0.pid != getpid() }
        let other = others.reduce(Int64(0)) { $0 + Int64($1.reserved) }
        // A nested batch runs in the session of the job that started it. It must
        // not wait for its own parent to finish before it can make progress.
        let session = getsid(0)
        var learning = running.values.contains { $0.measuring } ||
            others.contains { $0.measuring != nil && $0.measuring != session }
        var room = Governor.plannable(status, squeezedSince: squeezedSince) - Int64(reserve)
            - other - Int64(expectedGrowth())
        let spike = MemorySpike.active(at: Date())
        func probe(_ i: Int) -> Bool {
            let sig = signatures[i]
            return groups[sig] == nil && Governor.isProbe(sig) && (profiles.peak(sig) ?? 0) < Governor.tinyBytes
        }
        while let first = pending.first {
            if let cap = maxParallel, running.count >= cap { break }
            // A short check can pass a blocked job in a parallel batch. Keep
            // the order of explicitly serial batches and the original wait.
            var idx = first
            if maxParallel != 1, !probe(first),
               waiting != nil || braking || spike || room < Int64(budget(signatures[first]) ?? 0),
               let check = pending.first(where: probe) { idx = check }
            let sig = signatures[idx]
            let quick = probe(idx)
            if braking && !running.isEmpty && !quick { break }
            if spike && !quick {
                if !running.isEmpty { break }
                // Count from this job's first wait, even in a long-running batch.
                if waiting == nil { waiting = .spike(now) }
                if case let .spike(since) = waiting, now.timeIntervalSince(since) < MemorySpike.seconds { break }
            }
            let same = running.values.filter { $0.signature == sig }
            if same.count >= target(sig, same: same) { break }
            let need: Int64
            let measuring: Bool
            if Governor.anonymousPython(sig) {
                measuring = inlinePeaks[commands[idx]] == nil
                let peak = inlinePeaks[commands[idx]] ?? 0
                need = max(Governor.unknownCost, Int64(peak))
            } else if let steps = groups[sig] {
                // A small known step cannot make an unmeasured chain a quick check.
                // Stdin and anonymous scripts may change between identical-looking runs.
                measuring = profiles.peak(sig) == nil || steps.contains(where: Self.variableStep)
                need = max(Int64(budget(sig) ?? 0), measuring ? Governor.unknownCost : 0)
            } else if let p = profiles.peak(sig) {
                measuring = false
                need = Int64(p)
            } else {
                measuring = !quick
                need = quick ? 16 << 20 : Governor.unknownCost
            }
            if measuring && learning { break }
            if !quick && !running.isEmpty && need > room { break }
            if (!measuring || groups[sig] != nil) && Governor.needsRoom(need, room: room, pressure: status.pressure, braking: braking) {
                if !running.isEmpty { break }
                if case let .memory(since) = waiting {
                    if now.timeIntervalSince(since) < 600 { break }
                } else {
                    waiting = .memory(now)
                    say("Waiting for room. \(sig) needs about \(formatBytes(UInt64(need))).")
                    break
                }
            }
            if idx == first {
                waiting = nil
                pending.removeFirst()
            } else { pending.removeAll { $0 == idx } }
            guard launch(idx, reserved: UInt64(need), measuring: measuring) else { failed += 1; continue }
            if measuring { learning = true }
            room -= need
            started = true
            if braking { break }
        }
        return started
    }

    /// Takes an exclusive lock, waiting at most `seconds`. False if someone else kept it that long.
    static func lock(_ fd: Int32, within seconds: Double) -> Bool {
        let deadline = FastPath.now() + seconds
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, FastPath.now() < deadline else { return false }
            usleep(5_000)
        }
        return true
    }

    /// The batch size to aim for: the fastest one measured, or a guess from cores per job.
    /// Once per batch it tries one neighbour it hasn't measured yet, if the batch is big enough to tell.
    func target(_ sig: String, same: [Job], explore: Bool = true) -> Int {
        if Governor.anonymousPython(sig) { return 1 }
        if let e = exploring[sig] { return e.k }
        let speeds = profiles.speeds(sig)
        // A timing at 1 at a time says nothing about running side by side, so it alone doesn't make 1 the best.
        // (Learning a job one copy at a time first had locked every later batch to 1 or 2 at a time.)
        guard speeds.keys.contains(where: { $0 > 1 }),
              let best = Profiles.fastest(speeds) else {
            let c = profiles.cores(sig) ?? same.map(\.maxCores).max().flatMap { $0 > 0.3 ? $0 : nil }
            guard let c else { return Int.max } // nothing known yet: memory decides
            return max(1, Int((Double(cores) / max(c, 0.5)).rounded()))
        }
        let remaining = pending.filter { signatures[$0] == sig }.count + same.count
        // Once per batch, try a neighbour, until each has 3 measurements: on a busy Mac a single timing is noise.
        // Double first when nothing above the best has been tried (TCP slow start's idea): stepping up by one, five
        // batches could stall at 2 at a time when 4 was best.
        if explore, !explored.contains(sig) {
            explored.insert(sig)
            let untriedAbove = !speeds.keys.contains { $0 > best }
            let candidates = (untriedAbove && best > 1 ? [best * 2] : [best + 1, best - 1])
                // Runs count jobs, not batches: one wave of 4 at a time is 4 runs. Three waves make 3 measurements.
                .filter { $0 >= 1 && remaining >= $0 && (speeds[$0]?.runs ?? 0) < 3 * $0 }
            if let k = candidates.min(by: { (speeds[$0]?.runs ?? 0) / $0 < (speeds[$1]?.runs ?? 0) / $1 }) {
                exploring[sig] = (k, done)
                say("trying \(k) at a time to see if it's faster than \(best)")
                return k
            }
        }
        return best
    }

    private func launch(_ idx: Int, reserved: UInt64, measuring: Bool) -> Bool {
        let log = logDir.appendingPathComponent("job-\(idx + 1).log").path
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Own session, so its own group (stopping the group stops its children) and no terminal: in the terminal's
        // session but not its foreground group, a job that asked for input (ssh's passphrase, sudo, `zsh -i`) stopped
        // itself, and the batch waited on it forever. Now such a job fails at once and says why in its log.
        // Stop signals back to normal: the batch ignores them (it hears them through its kqueue), and an ignored signal
        // is inherited, so jobs would shrug off every polite stop.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in heard { sigaddset(&defaults, sig) }
        // The batch ignores SIGPIPE, and that was inherited: `yes | head -1` never ended and filled its log with errors.
        sigaddset(&defaults, SIGPIPE)
        sigaddset(&defaults, SIGQUIT)
        posix_spawnattr_setsigdefault(&attr, &defaults)

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sh"), strdup("-c"), strdup(commands[idx]), nil]
        defer { argv.forEach { free($0) } }
        let previous = outputPath(idx).flatMap(FileStamp.init)
        let start = Date()
        guard posix_spawn(&pid, "/bin/sh", &actions, &attr, argv, environ) == 0 else {
            say("[\(idx + 1)/\(commands.count)] could not start: \(commands[idx])")
            return false
        }
        running[pid] = Job(index: idx, signature: signatures[idx], pid: pid, started: start, reserved: reserved,
                           measuring: measuring, previousOutput: previous)
        // Wake the loop the moment it exits. If it already has, the next look reaps it anyway.
        var exit = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT, data: 0, udata: nil)
        _ = kevent(kq, &exit, 1, nil, 0, nil)
        say("[\(idx + 1)/\(commands.count)] started (\(running.count) running)")
        return true
    }

    // MARK: - Watching and learning

    private func outputPath(_ index: Int) -> String? {
        expect?.replacingOccurrences(of: "{job}", with: String(index + 1))
    }

    struct FileStamp: Equatable {
        let inode: ino_t, size: off_t, seconds: Int, nanos: Int
        init?(_ path: String) {
            var st = stat()
            guard stat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = st.st_ino
            size = st.st_size
            seconds = st.st_mtimespec.tv_sec
            nanos = st.st_mtimespec.tv_nsec
        }
    }

    private func staleOutput(_ path: String, for job: Job) -> String? {
        guard let file = FileStamp(path) else { return "no regular file" }
        if file == job.previousOutput { return "the file did not change" }
        return file.seconds < Int(job.started.timeIntervalSince1970) - 1 ? "the file predates the job" : nil
    }

    /// Stops jobs that run far past their limit, with everything they started: SIGTERM, then SIGKILL 5 seconds later.
    /// A benchmark once hung for 29 minutes (it takes 5) while the agent waited on it with nothing to tell it why.
    private func watchdog() {
        guard let limit = timeout else { return }
        let now = Date()
        for (pid, job) in running {
            if let at = job.stoppedAt {
                if now.timeIntervalSince(at) > 5 { kill(-pid, SIGKILL) }
            } else if now.timeIntervalSince(job.started) > limit {
                running[pid]?.stoppedAt = now
                kill(-pid, SIGTERM)
            }
        }
    }

    private func reap() {
        for (pid, job) in running {
            var status: Int32 = 0
            var usage = rusage()
            let got = wait4(pid, &status, WNOHANG, &usage)
            // Already reaped by someone else (ECHILD): it's gone, and how it ended can't be known, so it counts as failed.
            if got < 0, errno == ECHILD {
                running[pid] = nil; failed += 1
                say("[\(job.index + 1)/\(commands.count)] ended, but how couldn't be read. Counted as failed.")
                continue
            }
            guard got == pid else { continue }
            running[pid] = nil
            let wall = Date().timeIntervalSince(job.started)
            let exited = status & 0x7F == 0
            let code = exited ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
            let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            let logPath = logDir.appendingPathComponent("job-\(job.index + 1).log").path
            if let limit = timeout, job.stoppedAt != nil {
                // The shell may go while what it started lives on: a program that ignores the stop signal outlived it
                // in testing. Its group is still there, so finish it.
                kill(-pid, SIGKILL)
                failed += 1
                let usual = profiles.seconds(job.signature).map { "; it usually takes \(Runner.duration($0))" } ?? ""
                say("[\(job.index + 1)/\(commands.count)] stopped after \(Runner.duration(wall)): over its \(Runner.duration(limit)) limit\(usual). It may have hung. Log: \(logPath)")
            } else if code == 127 || code == 126 {
                failed += 1
                // The shell's own words, so a missing program can't hide in a log nobody reads.
                let last = (try? String(contentsOfFile: logPath, encoding: .utf8))?.split(separator: "\n").last.map(String.init) ?? ""
                say("[\(job.index + 1)/\(commands.count)] didn't start: \(code == 127 ? "command not found" : "not allowed to run")\(last.isEmpty ? "" : " (\(last))"). Check the name; on a Mac, GNU tools like `timeout` aren't there (use --timeout).")
            } else if code == 0, let path = outputPath(job.index), let stale = staleOutput(path, for: job) {
                failed += 1
                say("[\(job.index + 1)/\(commands.count)] exited 0 but didn't write \(path): \(stale). Don't trust its results. Log: \(logPath)")
            } else if code == 0 {
                done += 1
                // Too quick to be sampled even once: the kernel's own record of its largest size is all there is.
                // Without it a job that took 2 GB for a tenth of a second was learned as taking nothing.
                var job = job
                if job.samples == 0 { job.peak = max(job.peak, UInt64(max(0, usage.ru_maxrss))) }
                // Too quick to be sampled: judge by how many of its kind are running now (it was one of them).
                let k = job.samples > 0 ? Int((Double(job.concurrencySum) / Double(job.samples)).rounded())
                    : running.values.filter { $0.signature == job.signature }.count + 1
                profiles.record(job.signature, peak: job.peak, cores: wall > 0.5 ? max(cpu / wall, job.maxCores) : nil, seconds: wall,
                                folder: FileManager.default.currentDirectoryPath)
                if job.signature == "python -c" {
                    let command = commands[job.index]
                    inlinePeaks[command] = max(inlinePeaks[command] ?? 0, job.peak)
                }
                if job.signature != "job" && !Governor.anonymousPython(job.signature) {
                    profiles.recordSpeed(job.signature, concurrency: max(1, k), seconds: wall)
                }
                say("[\(job.index + 1)/\(commands.count)] done in \(Runner.duration(wall)), peak \(formatBytes(job.peak)), \(usage.ru_majflt) pages read back from disk")
            } else {
                failed += 1
                say("[\(job.index + 1)/\(commands.count)] failed (exit \(code)). Log: \(logDir.appendingPathComponent("job-\(job.index + 1).log").path)")
            }
            if let e = exploring[job.signature], done - e.finishedAt >= e.k { exploring[job.signature] = nil }
        }
        profiles.saveIfNeeded()
    }

    /// Memory of each job's whole process tree (the shell, the program, and anything it starts).
    private func sample() {
        guard !running.isEmpty else { return }
        var children: [Int32: [Int32]] = [:]
        for pid in Proc.myPids() { if let i = Proc.bsdInfo(pid) { children[Int32(i.pbi_ppid), default: []].append(pid) } }
        let now = Date()
        let counts = Dictionary(grouping: running.values, by: \.signature).mapValues(\.count)
        for (pid, var job) in running {
            var stack = [pid], footprint: UInt64 = 0, cpu: UInt64 = 0
            while let p = stack.popLast() {
                var usage = rusage_info_v4()
                if withUnsafeMutablePointer(to: &usage, {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V4, $0) }
                }) == 0 {
                    footprint += usage.ri_phys_footprint
                    cpu += machToNanos(usage.ri_user_time + usage.ri_system_time)
                }
                stack += children[p] ?? []
            }
            let dt = now.timeIntervalSince(job.sampledAt)
            if dt >= Governor.minRateGap {
                job.growthPerSec = 0.5 * job.growthPerSec + 0.5 * (Double(footprint) - Double(job.footprint)) / dt
                // The tree's CPU total drops when a process in it ends (a shell's `sleep`, say). Subtracting then
                // wrapped around and taught "72 billion cores", which ran every later batch 1 at a time.
                if job.samples > 0 && cpu >= job.cpuNanos {
                    job.cpuCores = Double(cpu - job.cpuNanos) / 1e9 / dt
                    job.maxCores = max(job.maxCores, job.cpuCores)
                }
            }
            job.footprint = footprint
            job.peak = max(job.peak, footprint)
            job.cpuNanos = cpu
            job.sampledAt = now
            job.concurrencySum += counts[job.signature] ?? 1
            job.samples += 1
            running[pid] = job
        }
    }

    /// Memory this batch's running jobs are still expected to take. Other batches subtract it.
    private func expectedGrowth() -> UInt64 {
        running.values.reduce(0) { sum, j in
            let est = Governor.anonymousPython(j.signature) ? j.reserved : max(j.reserved, budget(j.signature) ?? 0)
            return sum + max(est > j.footprint ? est - j.footprint : 0, UInt64(max(0, j.growthPerSec) * 2))
        }
    }

    func estimate(_ sig: String, remaining: Int, k: Int) -> Double? {
        let k = max(1, min(k, remaining))
        guard sig != "job", !Governor.anonymousPython(sig) else { return nil }
        guard let perJob = profiles.speeds(sig)[k]?.seconds ?? profiles.seconds(sig) else { return nil }
        return (Double(remaining) / Double(k)).rounded(.up) * perJob
    }

    /// Stops every running job and what it started: politely, then for good after 5 seconds. Jobs stopped or never
    /// started count as failed, so an interrupted batch never exits 0 (it used to say "0 failed").
    private func stopAll() {
        say("stopping \(running.count) running job\(running.count == 1 ? "" : "s")")
        failed += running.count
        // Each job's group, not just its shell: a shell that exits on SIGTERM can leave its children running.
        var groups = Set(running.keys)
        for pg in groups { kill(-pg, SIGTERM) }
        let deadline = Date().addingTimeInterval(5)
        while !groups.isEmpty {
            for pid in running.keys { var s: Int32 = 0; if waitpid(pid, &s, WNOHANG) == pid { running[pid] = nil } }
            groups = groups.filter { kill(-$0, 0) == 0 }
            // Something unkillable (stuck in the kernel) can't hold the batch forever either.
            if groups.isEmpty || Date() > deadline + 5 { break }
            // A job that ignores the polite stop (a trapped SIGTERM) can't hold the batch: kill it.
            if Date() > deadline { for pg in groups { kill(-pg, SIGKILL) } }
            nap(seconds: 0.05)
        }
        running.removeAll()
    }

    // MARK: - Status other batches and the app can see

    static let batchDir = Governor.stateDir.appendingPathComponent("batches")

    public struct Status: Codable {
        public let pid: Int32, label: String, total: Int, done: Int, failed: Int, running: Int
        public let reserved: UInt64, eta: Double?, updated: Date
        public let measuring: pid_t?
    }

    private func writeStatus() {
        let sig = mainSignature
        let eta = estimate(sig, remaining: pending.count + running.count, k: max(1, running.count))
        let s = Status(pid: getpid(), label: label, total: commands.count, done: done, failed: failed,
                       running: running.count, reserved: expectedGrowth(), eta: eta, updated: Date(),
                       measuring: running.values.first { $0.measuring }?.pid)
        try? JSONEncoder().encode(s).write(to: statusFile, options: .atomic)
    }

    /// Batches that are alive and fresh. Dead batches' files are ignored (and tidied up).
    public static func activeBatches() -> [Status] {
        let files = (try? FileManager.default.contentsOfDirectory(at: batchDir, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard let s = try? JSONDecoder().decode(Status.self, from: Data(contentsOf: url)) else { return nil }
            guard s.pid > 1, (kill(s.pid, 0) == 0 || errno == EPERM), Date().timeIntervalSince(s.updated) < 10 else {
                try? FileManager.default.removeItem(at: url); return nil
            }
            return s
        }
    }

    static func reservedByOthers() -> UInt64 {
        activeBatches().filter { $0.pid != getpid() }.reduce(0) { $0 + $1.reserved }
    }

    // MARK: - Naming

    /// Only normalized program kinds enter the key, never arguments or inline code.
    /// A digest distinguishes long names, step boundaries, ordering and repeated steps.
    public static func groupName(_ steps: [String]) -> String? {
        guard steps.count > 1 else { return nil }
        let data = Data(steps.joined(separator: "\0").lowercased().utf8)
        let id = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let label = steps.joined(separator: " + ").prefix(64)
        return "batch \(label) [\(id)]"
    }

    /// The same name the governor uses: the program, plus the script for interpreters. For a chain of steps, the
    /// heaviest program Headroom knows, else the first real one. `cd dir && blender …` was named "cd", counted as a
    /// new tiny job, and started a 6.5 GB Blender with 100 MB free while another Blender ran. The Mac froze.
    public static func signature(_ command: String, peak: (String) -> UInt64? = { _ in nil }) -> String {
        let all = programs(command, peak: peak)
        let steps = all.filter { !Governor.isCheck($0) && $0 != "headroom run" }
        func size(_ name: String) -> UInt64 { Governor.anonymousPython(name) ? 0 : peak(name) ?? 0 }
        return steps.max { size($0) < size($1) } ?? all.first ?? "job"
    }

    /// The kind of job each step of a command runs, in order: `cd x && nice blender -b a.blend | tee log` is
    /// ["blender", "tee"]. Words that are only arguments (`echo blender`) are never a program.
    public static func programs(_ command: String, peak: (String) -> UInt64? = { _ in nil }) -> [String] {
        shellSteps(command).flatMap { step -> [String] in
            var words = step[...]
            // FOO=bar, and wrappers with their own flags and values: `nice -n 19 blender` is blender, not "-n".
            var afterWrapper = false
            var wrapper = ""
            while let w = words.first {
                let name = (w as NSString).lastPathComponent // /usr/bin/time is time
                if wrappers.contains(name) { afterWrapper = true; wrapper = name }
                else if w.contains("=") && !w.hasPrefix("-") {}
                else if afterWrapper, w.hasPrefix("-") || w == "{}" || (w.first?.isNumber == true && w.allSatisfy({ $0.isNumber || ".smhd".contains($0) })) {
                    if wrapperValueFlags.contains(w) || ownValueFlags[wrapper]?.contains(w) == true { words = words.dropFirst() } // sudo -u bob, xargs -I %
                }
                else { break }
                words = words.dropFirst()
            }
            guard var first = words.first, !setup.contains(first), !first.hasPrefix("-") else { return [] }
            // Runners that fetch and run a package: `npx vitest` is vitest. Named npx, every tool shared one
            // 5-second record, and a 3-minute build was stopped as hung at 2 minutes.
            let exe = (first as NSString).lastPathComponent
            if exe == "headroom", words.dropFirst().first == "run", let dash = words.firstIndex(of: "--") {
                let rest = words.dropFirst(dash - words.startIndex + 1)
                if rest.count == 1, let script = rest.first { return programs(script, peak: peak) }
                if let tool = rest.first {
                    let name = Governor.signature(tool, Array(rest))
                    return [Governor.isJobName(name) ? name : "job"]
                }
            }
            // `pnpm run build` runs a script named build, not a program: it stays pnpm, like `npm run build`.
            let sub = words.dropFirst().first ?? ""
            if ["npx", "bunx", "uvx", "pipx"].contains(exe) || (["pnpm", "yarn", "bun", "uv"].contains(exe) && ["exec", "dlx", "x"].contains(sub))
                || (["bun", "uv"].contains(exe) && sub == "run") {
                words = words.dropFirst(["npx", "bunx", "uvx", "pipx"].contains(exe) ? 1 : 2)
                while let w = words.first, w.hasPrefix("-") {
                    words = words.dropFirst()
                    if ["-p", "--package", "--with", "--from"].contains(w) { words = words.dropFirst() } // npx -p typescript tsc
                }
                guard let next = words.first else { return Governor.isJobName(exe) ? [exe] : ["job"] }
                first = next
            }
            // A shell running a one-liner is named by what the one-liner runs.
            // Its flags may come first or be joined: `bash -lc "make"`, `bash -e -c "make"`.
            if ["sh", "bash", "zsh"].contains((first as NSString).lastPathComponent) {
                var rest = words.dropFirst()
                while let w = rest.first, w.hasPrefix("-"), !w.hasPrefix("--"), !w.contains("c") { rest = rest.dropFirst() }
                if let w = rest.first, w.hasPrefix("-"), !w.hasPrefix("--"), w.contains("c"), let script = rest.dropFirst().first {
                    let inner = programs(script, peak: peak)
                    if !inner.isEmpty { return inner }
                }
            }
            let sig = Governor.signature(first, Array(words))
            return Governor.isJobName(sig) ? [sig] : ["job"]
        }
    }

    /// A command line as the shell reads it: steps (split at ; & | and newlines) of words, with quotes honoured, so
    /// `"/Applications/Google Chrome.app/…"` is one word and `perl -e 'alarm 600; exec'` is one step.
    static func shellSteps(_ command: String) -> [[String]] {
        var steps: [[String]] = [], words: [String] = [], word = "", inWord = false
        var quote: Character?, escaped = false, target = false
        // A redirection's target is not a word of the command: `node build.js > out.log` is node, and `2>&1` neither
        // splits the step at its & nor leaves a stray "2" or "1" behind.
        func endWord() { if inWord { if target { target = false } else { words.append(word) } }; word = ""; inWord = false }
        func endStep() { endWord(); target = false; if !words.isEmpty { steps.append(words) }; words = [] }
        // Substitutions share the measured process tree. Keep the outer command
        // first for display, and restore its word, quote and redirect after each one.
        var substitutions: [[String]] = []
        var subs: [(steps: Int, words: [String], word: String, quote: Character?, target: Bool, tick: Bool)] = []
        var parens: [Bool] = []
        func open(tick: Bool) {
            subs.append((steps.count, words, word, quote, target, tick))
            words = []; word = ""; inWord = false; quote = nil; target = false
        }
        func close() {
            endStep()
            let s = subs.removeLast()
            substitutions.append(contentsOf: steps[s.steps...])
            steps.removeSubrange(s.steps...)
            words = s.words; word = s.word + "$"; inWord = true; quote = s.quote; target = s.target
        }
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            i += 1
            if escaped { word.append(c); inWord = true; escaped = false; continue }
            if quote == nil || quote == "\"" {
                if c == "$", i < chars.count, chars[i] == "(" {
                    i += 1; open(tick: false); parens.append(true); continue
                }
                if c == "`" {
                    if subs.last?.tick == true { close() } else { open(tick: true) }
                    continue
                }
            }
            if let q = quote {
                if c == q { quote = nil } else if c == "\\", q == "\"" { escaped = true } else { word.append(c) }
                continue
            }
            let next: Character? = i < chars.count ? chars[i] : nil
            switch c {
            case "\\": escaped = true
            case "'", "\"": quote = c; inWord = true
            case " ", "\t": endWord()
            case _ where c == ">" || c == "<" || (c == "&" && next == ">"):
                if inWord, word.allSatisfy(\.isNumber) { word = ""; inWord = false } else { endWord() } // 2> names a file descriptor
                while i < chars.count, "<>&|".contains(chars[i]) { i += 1 } // >>, >&, &>, >|, <<
                target = true
            case "(": endStep(); parens.append(false)
            case ")": if parens.popLast() == true, !subs.isEmpty { close() } else { endStep() }
            case ";", "&", "|", "\n": endStep()
            default: word.append(c); inWord = true
            }
        }
        while !subs.isEmpty { close() }   // an unclosed one
        endStep()
        return steps + substitutions
    }
    /// Words that run the next one: wrappers, and the shell's own `if`, `while`, `do`… (`while true; do node x; done`).
    private static let wrappers: Set<String> = ["nohup", "time", "exec", "env", "nice", "caffeinate", "sudo", "command",
                                                "xargs", "timeout", "gtimeout", "taskpolicy", "arch", "stdbuf", "",
                                                "if", "while", "until", "do", "then", "else", "elif", "!", "{", "eval", "builtin"]
    /// Wrapper flags that take the next word as their value.
    private static let wrapperValueFlags: Set<String> = ["-u", "-g", "-n", "-P", "-I", "-L", "-s", "-o", "-J"]
    /// Flags only one wrapper gives a value: `taskpolicy -c utility make` (a shared list would break `xargs -t`).
    private static let ownValueFlags: [String: Set<String>] = ["taskpolicy": ["-c", "-d", "-g", "-t", "-l"],
                                                              "timeout": ["-k"], "gtimeout": ["-k"]]
    private static let setup: Set<String> = [":", "local", "exit", "return", "cd", "pushd", "popd", "export", "source", ".", "set", "ulimit", "umask",
                                             "echo", "printf", "true", "mkdir", "rm", "cp", "mv", "test", "[", "trap", "wait", "sleep",
                                             "for", "case", "select", "function", "done", "fi", "esac", "}"]

    public static func duration(_ s: Double) -> String {
        let s = s.isFinite ? min(max(s, 0), 1e9) : 0   // Int() of a huge or infinite number crashed
        return s < 60 ? String(format: "%.0fs", s) : s < 3600 ? "\(Int(s) / 60)m\(String(format: "%02d", Int(s) % 60))s"
            : "\(Int(s) / 3600)h\(String(format: "%02d", Int(s) % 3600 / 60))m"
    }
}
