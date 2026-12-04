import Darwin
import Foundation

/// The measurement that decides whether crowd holding solved swapping on this Mac.
///
/// The rules were fixed before the new data came in, so the data can't be bent afterwards. After 7 days:
/// - Not solved if agent work was over 25% of memory when swapping began (weighted by how much it swapped).
/// - Remove the safety net if it made even one wrong mid-run pause (a process that lived under 2 minutes or
///   never passed 512 MB: a tool or quick task, not a render or build). Done 2 Dec 2026: 13 of 14 were wrong,
///   and none came within 2 minutes of the Mac swapping.
/// - Solved if neither, and swap written per day fell by at least 75% from before crowd holding.
/// Records without "v": 2 come from before crowd holding and are the baseline.
///
/// Everything is local, in ~/Library/Logs/Headroom. No commands or paths are stored for the hook.
public enum Measure {
    public static var dir: URL {
        Governor.isRealApp
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Headroom")
            : Governor.stateDir.appendingPathComponent("logs")
    }

    public static func append(_ file: String, _ record: [String: Any]) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var line = record
        line["at"] = line["at"] ?? Date().timeIntervalSince1970
        guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
        appendBytes(data, to: dir.appendingPathComponent(file))
    }

    /// Adds to the end of a file in one write, safe with other writers. Seeking to the end and then writing let two
    /// writers land on the same spot: 8 writers of 300 lines each left 1,285 readable lines of 2,400.
    static func appendBytes(_ data: Data, to url: URL) { appendBytes(data, toPath: url.path) }
    static func appendBytes(_ data: Data, toPath path: String) {
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { b in
            var off = 0
            while off < b.count {
                let n = write(fd, b.baseAddress! + off, b.count - off)
                if n > 0 { off += n } else if n < 0, errno == EINTR { continue } else { return }
            }
        }
    }

    public static func read(_ file: String) -> [[String: Any]] {
        guard let text = try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
}

/// Notices stretches of swapping and records who was using memory at the time.
final class EpisodeRecorder {
    private var lastSwapouts: UInt64?
    private var episode: (start: Date, startSwap: UInt64, lastSwapAt: Date, peakRate: Double, who: [String: Any], reacted: Bool)?
    private var lastDecision = Date.distantPast

    /// The watcher held or paused something just now.
    func decisionMade(at date: Date) {
        lastDecision = date
        if episode != nil { episode!.reacted = true }
    }

    func tick(_ status: MemoryStatus, agentPids: Set<Int32>, held: Int, now: Date) {
        defer { lastSwapouts = status.swapouts }
        guard let last = lastSwapouts else { return }
        let pages = status.swapouts > last ? status.swapouts - last : 0
        let mb = Double(pages) * Double(vm_kernel_page_size) / 1_048_576
        if mb >= 1 { // swapping right now
            if episode == nil {
                var who = Self.whoUses(agentPids); who["held"] = held
                episode = (now, last, now, 0, who, now.timeIntervalSince(lastDecision) < 30)
            }
            episode!.lastSwapAt = now
            episode!.peakRate = max(episode!.peakRate, mb * 10) // ticks are 0.1 s apart
        } else if let e = episode, now.timeIntervalSince(e.lastSwapAt) > 10 { // quiet for 10 s: it's over
            let written = Double(status.swapouts - e.startSwap) * Double(vm_kernel_page_size) / 1_048_576
            Measure.append("episodes.jsonl", e.who.merging([
                "at": e.start.timeIntervalSince1970, "seconds": e.lastSwapAt.timeIntervalSince(e.start),
                "mb": Int(written), "peak_mb_per_s": Int(e.peakRate), "watcher_reacted": e.reacted, "v": 2,
            ]) { $1 })
            episode = nil
        }
    }

    /// All memory at the start of an episode, split by who it belongs to, plus the 8 biggest processes.
    /// Totals, not just the biggest, because a crowd of 48 modest copies never shows up in a top 8.
    static func whoUses(_ agentPids: Set<Int32>) -> [String: Any] {
        let procs = Proc.snapshot()
        var mb: [String: UInt64] = ["agent_work_mb": 0, "sessions_mb": 0, "claude_app_mb": 0, "other_mb": 0]
        for p in procs {
            let cmd = p.path + " " + (p.args.first ?? "")
            let kind = agentPids.contains(p.pid) ? "agent_work_mb"
                : Governor.agentMarkers.contains(where: cmd.contains) || (p.path as NSString).lastPathComponent == "claude" ? "sessions_mb"
                : p.facts.appName == "Claude" ? "claude_app_mb" : "other_mb"
            mb[kind]! += p.footprint >> 20
        }
        var out: [String: Any] = mb.mapValues { Int($0) }
        out["top"] = procs.sorted { $0.footprint > $1.footprint }.prefix(8).map {
            ["name": $0.facts.appName ?? $0.name, "mb": Int($0.footprint >> 20), "agent": agentPids.contains($0.pid)]
        }
        // The 3 heaviest Claude chats by name, so the report can say which ones to close. Stays on this Mac.
        out["chats"] = Report(status: .read(), procs: procs).sessions.prefix(3).map { ["name": $0.name, "mb": Int($0.bytes >> 20)] }
        return out
    }
}
