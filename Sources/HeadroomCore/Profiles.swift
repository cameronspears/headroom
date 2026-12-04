import CryptoKit
import Darwin
import Foundation

/// What Headroom has learned about each kind of job, shared by the app and every `headroom run`.
///
/// Several processes write this file at once, so each one only writes the job kinds it changed,
/// merged under a file lock. Nobody overwrites anyone else's learning.
public final class Profiles {
    struct Entry: Codable {
        var peak: UInt64
        var runs: Int
        /// A run far bigger than any before, set aside until a second one shows it's real.
        var setAside: UInt64?
        var cores: Double?
        var seconds: Double?
        /// Seconds per job at each batch size ("2" = two at a time). The tuner's raw data.
        var speed: [String: Speed]?
    }

    public struct Speed: Codable {
        public var seconds: Double
        public var runs: Int
    }

    /// Jobs smaller than this aren't worth remembering: their size never changes a decision, and
    /// remembering every `git` and `sleep` grew the file to 12,000 kinds and 1.6 MB, rewritten every few seconds.
    public static let worthLearning: UInt64 = 32 << 20
    static func keep(_ e: Entry) -> Bool { e.peak >= worthLearning || e.speed != nil }

    private var entries: [String: Entry] {
        didSet { byLowercase = Self.index(entries) }
    }
    /// Names match whatever the capitals: a batch typed as `blender` must find what the watcher learned as `Blender`.
    /// It missed, ran 5 Blender bakes at once as an unknown job, and the Mac wrote 20.8 GB to swap in 3 minutes.
    private var byLowercase: [String: String] = [:]
    private static func index(_ e: [String: Entry]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in e { let l = k.lowercased(); if out[l].map({ e[$0]!.peak < v.peak }) ?? true { out[l] = k } }
        return out
    }
    private func entry(_ signature: String) -> Entry? {
        entries[signature] ?? byLowercase[signature.lowercased()].flatMap { entries[$0] }
    }
    private var changed: Set<String> = []
    private let file = Governor.stateDir.appendingPathComponent("profiles.json")
    private let lockFile = Governor.stateDir.appendingPathComponent("profiles.lock")

    public init() {
        entries = Self.read(file)
        byLowercase = Self.index(entries)
    }

    static let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

    private static func read(_ url: URL) -> [String: Entry] {
        var all = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: url))) ?? [:]
        // Fragments of command lines learned as job names before names were checked (`-n`, half a `node -e` script).
        all = all.filter { Governor.isJobName($0.key) }
        all["git"] = nil // learned before git was split by subcommand: it mixed 2 MB `status` with 1.2 GB repacks
        // Core counts above what this Mac has came from a counting bug (up to 72 billion). Forget them.
        for (k, e) in all where (e.cores ?? 0) > cores { all[k]?.cores = nil }
        return all
    }

    public func peak(_ signature: String) -> UInt64? { entry(signature)?.peak }
    public func cores(_ signature: String) -> Double? { entry(signature)?.cores }
    public func seconds(_ signature: String) -> Double? { entry(signature)?.seconds }

    /// The batch size to use: the smallest within 10% of the fastest measured. Past the cores, sizes tie within
    /// noise, and the larger one only takes over the Mac (12 CPU-heavy jobs at once "won" by a hair).
    public static func fastest(_ speeds: [Int: Speed]) -> Int? {
        func jobsPerSecond(_ k: Int) -> Double { Double(k) / speeds[k]!.seconds }
        guard let top = speeds.keys.map(jobsPerSecond).max() else { return nil }
        return speeds.keys.sorted().first { jobsPerSecond($0) >= 0.9 * top }
    }

    public func speeds(_ signature: String) -> [Int: Speed] {
        Dictionary(uniqueKeysWithValues: (entries[signature]?.speed ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } })
    }

    /// Records one finished job. A run cut short only nudges the size down a tenth of the way, so it can't
    /// teach "this job is small", and one freak run doesn't mark a program heavy forever. Returns true the first time a kind of job is learned.
    @discardableResult
    public func record(_ signature: String, peak: UInt64, cores: Double?, seconds: Double, waited: Double = 0,
                       command: String? = nil, folder: String? = nil) -> Bool {
        let old = entries[signature]
        // More cores than this Mac has is a counting error, never a measurement: one wrapped counter taught "72 billion".
        let cores = cores.flatMap { $0 <= Self.cores ? $0 : nil }
        if peak >= Governor.heavyBytes {
            appendHistory(signature, peak: peak, cores: cores, seconds: seconds, waited: waited, command: command, folder: folder)
        }
        // A run 8x bigger than a known job ever was waits for a second like it before it counts. A test reading
        // /dev/zero logged weft at 98.3 GB against 35 MB normally, and every weft run then waited behind it.
        // Replayed over 7,896 recorded heavy runs, this changed no other estimate.
        if var e = old, e.runs >= 2, e.setAside == nil, peak > 8 * e.peak {
            e.setAside = peak; e.runs += 1
            entries[signature] = e; changed.insert(signature)
            return false
        }
        let n = Double(min(old?.runs ?? 0, 9))
        func avg(_ a: Double?, _ b: Double?) -> Double? {
            guard let b else { return a }
            return a.map { ($0 * n + b) / (n + 1) } ?? b
        }
        // Like a peak meter: a bigger run raises the estimate at once, and each smaller run lowers it by a tenth
        // of the gap. One rare 1.2 GB `git` repack among 100,000 git runs had made every git command "heavy".
        let learned = old.map { max(peak, $0.peak - ($0.peak - min(peak, $0.peak)) / 10) } ?? peak
        entries[signature] = Entry(peak: learned, runs: (old?.runs ?? 0) + 1,
                                   cores: avg(old?.cores, cores), seconds: avg(old?.seconds, seconds > 0 ? seconds : nil),
                                   speed: old?.speed)
        changed.insert(signature)
        return old == nil
    }

    /// Records how long one job took while `concurrency` jobs of its kind ran side by side.
    public func recordSpeed(_ signature: String, concurrency: Int, seconds: Double) {
        guard concurrency > 0, seconds > 0, var e = entries[signature] else { return }
        var speed = e.speed ?? [:]
        let key = String(concurrency)
        if let old = speed[key] {
            let n = Double(min(old.runs, 9))
            speed[key] = Speed(seconds: (old.seconds * n + seconds) / (n + 1), runs: old.runs + 1)
        } else {
            speed[key] = Speed(seconds: seconds, runs: 1)
        }
        e.speed = speed
        entries[signature] = e
        changed.insert(signature)
    }

    /// History lines are written off the caller's thread: reading a repo's state takes git a moment, and the
    /// watcher's tick must not wait on it (a late tick sees crowd copies too old to hold).
    private let historyQueue = DispatchQueue(label: "headroom.history", qos: .background)

    private func appendHistory(_ signature: String, peak: UInt64, cores: Double?, seconds: Double, waited: Double,
                               command: String?, folder: String?) {
        let at = Date().timeIntervalSince1970
        historyQueue.async {
            var line: [String: Any] = ["at": at, "job": signature, "peak": peak, "cores": cores ?? 0, "ran": seconds, "waited": waited]
            // Which command, on which exact code: two lines with the same "cmd" and "code" did the same work twice.
            // The command is stored as a hash, so a token on a command line never lands in this file.
            if let command { line["cmd"] = CodeVersion.hash(command) }
            if let folder {
                line["dir"] = folder
                if let code = CodeVersion.of(folder) { line["code"] = code }
            }
            guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
            data.append(0x0A)
            let url = Governor.stateDir.appendingPathComponent("history.jsonl")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
            else { try? data.write(to: url) }
        }
    }

    private var savedAt = Date.distantPast
    public func flush() { savedAt = .distantPast; saveIfNeeded(); historyQueue.sync {} }

    /// Writes only what this process changed, merged into whatever others wrote, under a lock.
    /// Then adopts everyone else's learning too.
    public func saveIfNeeded() {
        guard !changed.isEmpty, Date().timeIntervalSince(savedAt) > 10 else { return }
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN); close(fd) }
        var merged = Self.read(file).filter { Self.keep($0.value) }
        for key in changed { merged[key] = entries[key] }
        try? JSONEncoder().encode(merged).write(to: file, options: .atomic)
        entries = merged
        changed.removeAll()
        savedAt = Date()
    }

    public var all: [(signature: String, peak: UInt64, runs: Int, cores: Double?, seconds: Double?)] {
        entries.map { ($0.key, $0.value.peak, $0.value.runs, $0.value.cores, $0.value.seconds) }.sorted { $0.peak > $1.peak }
    }
}

/// The exact code a job ran on, as one short key: the commit, plus every uncommitted change and new file.
/// The same code in two worktrees gets the same key, so work repeated across agents shows up as a repeat.
/// Only reads: git is told not to refresh its index, so it never takes a lock another agent's git is waiting on.
enum CodeVersion {
    static func hash(_ s: String) -> String { hash(Data(s.utf8)) }
    static func hash(_ d: Data) -> String { SHA256.hash(data: d).prefix(8).map { String(format: "%02x", $0) }.joined() }

    /// Plumbing only: `git diff` rewrites the index when a file was edited and changed back, even with
    /// GIT_OPTIONAL_LOCKS=0. A changed file counts only if its content differs from the commit's.
    static let script = """
        cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && git rev-parse HEAD || exit 1
        git diff-index --name-only HEAD | while IFS= read -r f; do
          if [ -e "$f" ]; then h=$(git hash-object -- "$f"); else h=deleted; fi
          [ "$h" = "$(git rev-parse -q --verify "HEAD:$f" 2>/dev/null)" ] || printf '%s %s\\n' "$h" "$f"
        done
        u=$(git ls-files -o --exclude-standard); [ -n "$u" ] || exit 0
        printf '%s\\n' "$u"; printf '%s\\n' "$u" | git hash-object --stdin-paths
        """

    /// Nil outside a git repo, or if git takes more than 10 seconds (a huge untracked build folder).
    static func of(_ folder: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: folder)
        p.environment = ProcessInfo.processInfo.environment.merging(["GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"]) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        p.qualityOfService = .background
        guard (try? p.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return p.terminationStatus == 0 && !data.isEmpty ? hash(data) : nil
    }
}
