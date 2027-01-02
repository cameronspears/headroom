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

    private var entries: [String: Entry]
    // Keep spellings, not a previously winning peak. A smaller measurement can change
    // the winner without changing the names. Exact spelling always wins.
    private var byLowercase: [String: [String]]
    private func entry(_ signature: String) -> Entry? {
        if let exact = entries[signature] { return exact }
        guard let names = byLowercase[signature.lowercased()] else { return nil }
        if names.count == 1 { return entries[names[0]] }
        return names.compactMap { entries[$0] }.max { $0.peak < $1.peak }
    }
    private let file = Governor.stateDir.appendingPathComponent("profiles.json")
    private let lockFile = Governor.stateDir.appendingPathComponent("profiles.lock")

    public init() {
        entries = Self.read(file)
        byLowercase = Dictionary(grouping: entries.keys) { $0.lowercased() }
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

    public func peak(_ signature: String) -> UInt64? {
        if signature == "python -" {
            return [entry(signature)?.peak, entry("Python")?.peak, entry("python3")?.peak].compactMap { $0 }.max()
        }
        return entry(signature)?.peak
    }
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
                       folder: String? = nil) -> Bool {
        // More cores than this Mac has is a counting error, never a measurement: one wrapped counter taught "72 billion".
        let cores = cores.flatMap { $0 <= Self.cores ? $0 : nil }
        if peak >= Governor.heavyBytes {
            appendHistory(signature, peak: peak, cores: cores, seconds: seconds, waited: waited, folder: folder)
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
        update(signature, apply)
        pending.append((signature, apply))
    }

    private func update(_ signature: String, _ apply: (inout Entry?) -> Void) {
        let new = entries[signature] == nil
        apply(&entries[signature])
        if new, entries[signature] != nil {
            byLowercase[signature.lowercased(), default: []].append(signature)
        }
    }
    private typealias Change = (String, (inout Entry?) -> Void)
    private var pending: [Change] = []

    /// History lines are written off the caller's thread: the watcher's tick must not wait on the disk
    /// (a late tick sees crowd copies too old to hold).
    private let historyQueue = DispatchQueue(label: "headroom.history", qos: .background)

    private func appendHistory(_ signature: String, peak: UInt64, cores: Double?, seconds: Double, waited: Double,
                               folder: String?) {
        let at = Date().timeIntervalSince1970
        historyQueue.async {
            var line: [String: Any] = ["at": at, "job": signature, "peak": peak, "cores": cores ?? 0, "ran": seconds, "waited": waited]
            if let folder { line["dir"] = folder }
            guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
            data.append(0x0A)
            let url = Governor.stateDir.appendingPathComponent("history.jsonl")
            Measure.appendBytes(data, to: url)
        }
    }

    private var savedAt = Date.distantPast
    // Only the owner accesses entries and pending. A worker gets an immutable prefix of
    // the replay log and publishes its result through the group, even on lock failure.
    private final class Save {
        let done = DispatchGroup()
        let count: Int
        var result: [String: Entry]?
        var completed = Date.distantPast
        init(count: Int) { self.count = count }
    }
    private var saving: Save?

    /// The governor shares a thread with fork notifications and pressure events.
    /// Never make those wait for a profile read, merge, encode or atomic rename.
    func saveFromTick() {
        if let saving, saving.done.wait(timeout: .now()) != .success { return }
        finishSaving()
        guard !pending.isEmpty, Date().timeIntervalSince(savedAt) > 10 else { return }
        let save = Save(count: pending.count)
        saving = save
        DispatchQueue.global(qos: .utility).async(group: save.done) { [pending, file, lockFile] in
            save.result = Self.merge(pending, file: file, lockFile: lockFile, wait: 0)
            save.completed = Date()
        }
    }

    /// On quit, call after resuming stopped jobs. No additional write is started.
    public func finishSaving() {
        guard let save = saving else { return }
        save.done.wait()
        saving = nil
        guard let result = save.result else { return } // retry the entire log on failure
        adopt(result, count: save.count, at: save.completed)
    }

    private func adopt(_ merged: [String: Entry], count: Int, at: Date) {
        entries = merged
        byLowercase = Dictionary(grouping: entries.keys) { $0.lowercased() }
        pending.removeFirst(count)
        // Preserve learning that arrived during the write, without repeating history events.
        for (key, apply) in pending { update(key, apply) }
        savedAt = at
    }

    public func flush() {
        finishSaving()
        savedAt = .distantPast
        saveIfNeeded(wait: 2)
        historyQueue.sync {}
    }

    /// Batches still save synchronously and immediately adopt other writers' learning.
    public func saveIfNeeded(wait: Double = 0) {
        finishSaving()
        guard !pending.isEmpty, Date().timeIntervalSince(savedAt) > 10,
              let merged = Self.merge(pending, file: file, lockFile: lockFile, wait: wait) else { return }
        adopt(merged, count: pending.count, at: Date())
    }

    private static func merge(_ pending: [Change], file: URL, lockFile: URL, wait: Double) -> [String: Entry]? {
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else { return nil }
            usleep(20_000)
        }
        defer { flock(fd, LOCK_UN) }
        var merged = Self.read(file, setAside: true).filter { Self.keep($0.value) }
        for (key, apply) in pending { apply(&merged[key]) }
        guard (try? JSONEncoder().encode(merged).write(to: file, options: .atomic)) != nil else { return nil }
        writeHeavyList(merged)
        return merged
    }

    /// Kinds of job big enough for the hook to mention, worked out once per save instead of on every agent command.
    static let heavyListFile = "heavy.tsv"
    public static let hookBytes: UInt64 = 500 << 20
    private static func writeHeavyList(_ entries: [String: Entry]) {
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
            writeHeavyList(p.entries)
            return p.all.filter { $0.peak >= hookBytes && Governor.isJobName($0.signature) && !Governor.isGenericName($0.signature) }.map { ($0.signature, $0.peak) }
        }
        return text.split(separator: "\n").compactMap { line in
            guard let tab = line.firstIndex(of: "\t"), let peak = UInt64(line[..<tab]) else { return nil }
            let signature = String(line[line.index(after: tab)...])
            guard !Governor.isGenericName(signature) else { return nil }
            return (signature, peak)
        }
    }

    public var all: [(signature: String, peak: UInt64, runs: Int, cores: Double?, seconds: Double?)] {
        entries.map { ($0.key, $0.value.peak, $0.value.runs, $0.value.cores, $0.value.seconds) }.sorted { $0.peak > $1.peak }
    }
}
