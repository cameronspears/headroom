import Darwin
import Foundation

/// The week-long measurement that decides whether the watcher should ever pause anything.
///
/// The rules were fixed before any data was collected, so the data can't be bent afterwards:
/// - Remove pausing if it would have hit even one task Claude was likely waiting on (a wrong pause),
///   or if it reacted to fewer than 1 swap episode a day.
/// - Keep it, and switch it on, only with zero wrong pauses and at least 1 swap episode a day handled.
/// A "wrong pause" is a process that lived under 2 minutes or never passed 512 MB: a tool or quick
/// task, not a render or build. A swap episode is a stretch of the Mac writing to swap.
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
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let url = dir.appendingPathComponent(file)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }

    public static func read(_ file: String) -> [[String: Any]] {
        guard let text = try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
}

/// Notices stretches of swapping and records what was going on at the time.
final class EpisodeRecorder {
    private var lastSwapouts: UInt64?
    private var episode: (start: Date, startSwap: UInt64, lastSwapAt: Date, peakRate: Double, top: [[String: Any]], reacted: Bool)?
    private var lastDecision = Date.distantPast

    /// The watcher would have paused something just now.
    func decisionMade(at date: Date) {
        lastDecision = date
        if episode != nil { episode!.reacted = true }
    }

    func tick(_ status: MemoryStatus, agentPids: Set<Int32>, now: Date) {
        defer { lastSwapouts = status.swapouts }
        guard let last = lastSwapouts else { return }
        let pages = status.swapouts > last ? status.swapouts - last : 0
        let mb = Double(pages) * Double(vm_kernel_page_size) / 1_048_576
        if mb >= 1 { // swapping right now
            if episode == nil {
                episode = (now, last, now, 0, snapshot(agentPids), now.timeIntervalSince(lastDecision) < 30)
            }
            episode!.lastSwapAt = now
            episode!.peakRate = max(episode!.peakRate, mb * 10) // ticks are 0.1 s apart
        } else if let e = episode, now.timeIntervalSince(e.lastSwapAt) > 10 { // quiet for 10 s: it's over
            let written = Double(status.swapouts - e.startSwap) * Double(vm_kernel_page_size) / 1_048_576
            Measure.append("episodes.jsonl", [
                "at": e.start.timeIntervalSince1970, "seconds": e.lastSwapAt.timeIntervalSince(e.start),
                "mb": Int(written), "peak_mb_per_s": Int(e.peakRate), "top": e.top, "watcher_reacted": e.reacted,
            ])
            episode = nil
        }
    }

    /// The 8 biggest processes, and whether each was an agent job.
    private func snapshot(_ agentPids: Set<Int32>) -> [[String: Any]] {
        Proc.snapshot().sorted { $0.footprint > $1.footprint }.prefix(8).map {
            ["name": $0.facts.appName ?? $0.name, "mb": Int($0.footprint >> 20), "agent": agentPids.contains($0.pid)]
        }
    }
}
