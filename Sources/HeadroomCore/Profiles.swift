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
    private let file = Governor.stateDir.appendingPathComponent("profiles.json")
    private let lockFile = Governor.stateDir.appendingPathComponent("profiles.lock")

    public init() {
        entries = Self.read(file)
        byLowercase = Self.index(entries)
    }

    static let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

    /// One entry that can't be read is skipped, not the whole file.
    private struct Lenient: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }

    /// What's on disk. `setAside` (only while holding the profiles lock) keeps a file that isn't JSON at all (edited by
    /// hand, say) under a name of its own instead of letting the save replace it: read as empty, the save would have
    /// replaced everything learned with this process's few changes.
    private static func read(_ url: URL, setAside: Bool = false) -> [String: Entry] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [:] }
        guard let lenient = try? JSONDecoder().decode([String: Lenient].self, from: data) else {
            if setAside {
                let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
                if rename(url.path, aside.path) == 0 { Governor.appendLog("Couldn't read what Headroom had learned, so it was kept as \(aside.lastPathComponent) and learning starts over.") }
            }
            return [:]
        }
        var all = lenient.compactMapValues(\.entry)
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
        Dictionary((entries[signature]?.speed ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a }) // "2" and "02" in a hand-edited file crashed
    }

    /// Records one finished job. A run cut short only nudges the size down a tenth of the way, so it can't
    /// teach "this job is small", and one freak run doesn't mark a program heavy forever. Returns true the first time a kind of job is learned.
    @discardableResult
    public func record(_ signature: String, peak: UInt64, cores: Double?, seconds: Double, waited: Double = 0,
                       command: String? = nil, folder: String? = nil) -> Bool {
        // More cores than this Mac has is a counting error, never a measurement: one wrapped counter taught "72 billion".
        let cores = cores.flatMap { $0 <= Self.cores ? $0 : nil }
        if peak >= Governor.heavyBytes {
            appendHistory(signature, peak: peak, cores: cores, seconds: seconds, waited: waited, command: command, folder: folder)
        }
        let isNew = entries[signature] == nil
        change(signature) { e in
            // A run 8x bigger than a known job ever was waits for a second like it before it counts. A test reading
            // /dev/zero logged weft at 98.3 GB against 35 MB normally, and every weft run then waited behind it.
            // Replayed over 7,896 recorded heavy runs, this changed no other estimate.
            if var old = e, old.runs >= 2, old.setAside == nil, peak > 8 * old.peak {
                old.setAside = peak; old.runs += 1
                e = old
                return
            }
            let n = Double(min(e?.runs ?? 0, 9))
            func avg(_ a: Double?, _ b: Double?) -> Double? {
                guard let b else { return a }
                return a.map { ($0 * n + b) / (n + 1) } ?? b
            }
            // Like a peak meter: a bigger run raises the estimate at once, and each smaller run lowers it by a tenth
            // of the gap. One rare 1.2 GB `git` repack among 100,000 git runs had made every git command "heavy".
            let learned = e.map { max(peak, $0.peak - ($0.peak - min(peak, $0.peak)) / 10) } ?? peak
            e = Entry(peak: learned, runs: (e?.runs ?? 0) + 1,
                      cores: avg(e?.cores, cores), seconds: avg(e?.seconds, seconds > 0 ? seconds : nil), speed: e?.speed)
        }
        return isNew && entries[signature]?.setAside == nil
    }

    /// Records how long one job took while `concurrency` jobs of its kind ran side by side.
    public func recordSpeed(_ signature: String, concurrency: Int, seconds: Double) {
        guard concurrency > 0, seconds > 0, entries[signature] != nil else { return }
        change(signature) { e in
            guard var entry = e else { return }
            var speed = entry.speed ?? [:]
            let key = String(concurrency)
            if let old = speed[key] {
                let n = Double(min(old.runs, 9))
                speed[key] = Speed(seconds: (old.seconds * n + seconds) / (n + 1), runs: old.runs + 1)
            } else {
                speed[key] = Speed(seconds: seconds, runs: 1)
            }
            entry.speed = speed
            e = entry
        }
    }

    /// Applies a change now, and again at save time to whatever is on disk then. Saving this process's copy of an
    /// entry instead overwrote what others had learned since: the watcher recording a size wiped a batch's speeds.
    private func change(_ signature: String, _ apply: @escaping (inout Entry?) -> Void) {
        apply(&entries[signature])
        pending.append((signature, apply))
    }
    private var pending: [(String, (inout Entry?) -> Void)] = []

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
            Measure.appendBytes(data, to: url)
        }
    }

    private var savedAt = Date.distantPast
    /// Saves now, waiting up to 2 seconds for another writer.
    public func flush() { savedAt = .distantPast; saveIfNeeded(wait: 2); historyQueue.sync {} }

    /// Replays what this process learned onto whatever others wrote, under a lock, then adopts everyone's learning.
    /// Never waits for the lock unless asked: the watcher saves from its tick, and a batch stopped with Ctrl-Z while
    /// holding the lock had stopped every tick, so no waiting copy was let go.
    public func saveIfNeeded(wait: Double = 0) {
        guard !pending.isEmpty, Date().timeIntervalSince(savedAt) > 10 else { return }
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { return }
            usleep(20_000)
        }
        defer { flock(fd, LOCK_UN) }
        var merged = Self.read(file, setAside: true).filter { Self.keep($0.value) }
        for (key, apply) in pending { apply(&merged[key]) }
        guard (try? JSONEncoder().encode(merged).write(to: file, options: .atomic)) != nil else { return }
        entries = merged
        pending.removeAll()
        savedAt = Date()
        writeHeavyList()
    }

    /// Kinds of job big enough for the hook to mention, worked out once per save instead of on every agent command.
    static let heavyListFile = "heavy.tsv"
    public static let hookBytes: UInt64 = 500 << 20
    private func writeHeavyList() {
        let lines = entries.filter { $0.value.peak >= Self.hookBytes && Governor.isJobName($0.key) && !Governor.isGenericName($0.key) }
            .map { "\($0.value.peak)\t\($0.key)\n" }.sorted().joined()
        try? Data(lines.utf8).write(to: Governor.stateDir.appendingPathComponent(Self.heavyListFile), options: .atomic)
    }

    /// The hook's list: name and peak of every kind of job worth a warning. Built from the full record if it's missing.
    public static func heavyList() -> [(signature: String, peak: UInt64)] {
        // Rebuilt when missing, or older than the full record (written by an older Headroom, or edited by hand).
        let list = FastPath.stateDir + "/" + heavyListFile
        let fresh = (FastPath.modified(list) ?? 0) >= (FastPath.modified(FastPath.stateDir + "/profiles.json") ?? 0)
        guard fresh, let text = FastPath.read(list) else {
            let p = Profiles()
            p.writeHeavyList()
            return p.all.filter { $0.peak >= hookBytes && Governor.isJobName($0.signature) && !Governor.isGenericName($0.signature) }.map { ($0.signature, $0.peak) }
        }
        return text.split(separator: "\n").compactMap { line in
            guard let tab = line.firstIndex(of: "\t"), let peak = UInt64(line[..<tab]) else { return nil }
            return (String(line[line.index(after: tab)...]), peak)
        }
    }

    public var all: [(signature: String, peak: UInt64, runs: Int, cores: Double?, seconds: Double?)] {
        entries.map { ($0.key, $0.value.peak, $0.value.runs, $0.value.cores, $0.value.seconds) }.sorted { $0.peak > $1.peak }
    }
}

/// The exact code a job ran on, as one short key: the commit, plus every uncommitted change and new file.
/// The same code in two worktrees gets the same key, so work repeated across agents shows up as a repeat.
/// Only reads: git is told not to refresh its index, so it never takes a lock another agent's git is waiting on.
/// New files are read only up to 1 MB each; bigger ones count by name and size. Code is small, and reading every
/// render a batch had written so far, after each job, made the work grow with the square of the batch.
enum CodeVersion {
    static func hash(_ s: String) -> String { hash(Data(s.utf8)) }
    static func hash(_ d: Data) -> String { SHA256.hash(data: d).prefix(8).map { String(format: "%02x", $0) }.joined() }

    /// Plumbing only: `git diff` rewrites the index when a file was edited and changed back, even with
    /// GIT_OPTIONAL_LOCKS=0. A changed file counts only if its content differs from the commit's.
    /// Names come unquoted (core.quotePath=false): quoted, `café.txt` was never found and its edits never counted.
    /// Changed files are hashed in one git call against the commit's own blob (from the raw diff): one call each took
    /// 11 ms a file, and a formatter touching 2,000 files passed the 10-second limit. Links, folders and submodules
    /// count by what they point at; hashing them stopped the whole script.
    static let script = """
        cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && git rev-parse HEAD || exit 1
        t=$(mktemp -d) || exit 1; trap 'rm -rf "$t"' EXIT; tab=$(printf '\\t')
        git -c core.quotePath=false diff-index HEAD | while IFS="$tab" read -r meta f; do
          set -- $meta
          if [ "$2" = 160000 ]; then printf 'module %s %s\\n' "$(git -C "$f" rev-parse HEAD 2>/dev/null)" "$f"
          elif [ -L "$f" ]; then printf 'link %s %s\\n' "$(readlink "$f")" "$f"
          elif [ -f "$f" ]; then printf '%s\\n' "$3" >> "$t/old"; printf '%s\\n' "$f" >> "$t/paths"
          else printf 'deleted %s\\n' "$f"; fi
        done
        if [ -s "$t/paths" ]; then
          git hash-object --stdin-paths < "$t/paths" > "$t/new" || exit 1
          paste -d "$tab" "$t/old" "$t/new" "$t/paths" | awk -F "$tab" '$1 != $2 { print $2 " " $3 }'
        fi
        git -c core.quotePath=false ls-files -o --exclude-standard | while IFS= read -r p; do
          if [ -L "$p" ]; then printf 'link %s %s\\n' "$(readlink "$p")" "$p"
          elif [ -f "$p" ]; then printf '%s\\0' "$p" >> "$t/u"
          else printf 'other %s\\n' "$p"; fi
        done
        [ -s "$t/u" ] || exit 0
        xargs -0 stat -f '%z %N' -- < "$t/u"
        xargs -0 stat -f '%z %N' -- < "$t/u" | awk '$1 <= 1048576 { sub(/^[0-9]+ /, ""); print }' | git hash-object --stdin-paths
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
