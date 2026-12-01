import Darwin
import Foundation

/// A labelled process inside a group.
public struct Member: Codable, Identifiable {
    public let proc: Proc
    public let label: String
    public var id: Int32 { proc.pid }
}

/// Memory rolled up the way a person thinks about it: by project or by app.
public struct Group: Codable, Identifiable {
    public enum Kind: String, Codable { case project, app, other }
    public let id: String
    public let kind: Kind
    public let title: String
    public let path: String?
    public let members: [Member]
    public var bytes: UInt64 { members.reduce(0) { $0 + $1.proc.footprint } }
}

/// Something still running that nobody is using: its parent is gone, or its folder is.
public struct Leftover: Codable, Identifiable {
    public let root: Member
    public let reason: String
    public let project: String?
    /// The root plus everything it started. Cleaning stops all of them.
    public let procs: [Proc]
    public var id: Int32 { root.id }
    public var bytes: UInt64 { procs.reduce(0) { $0 + $1.footprint } }
}

public struct Report: Codable {
    public let status: MemoryStatus
    public let groups: [Group]
    public let leftovers: [Leftover]

    public static func take() -> Report {
        let procs = Proc.snapshot()
        return Report(status: .read(), procs: procs)
    }

    init(status: MemoryStatus, procs: [Proc]) {
        self.status = status
        let byPid = Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) })
        let children = Dictionary(grouping: procs, by: \.ppid)
        var projectCache: [Int32: String?] = [:]

        // A dev process belongs to the project its working folder is in. Helpers that run
        // from "/" (test browsers, some servers) inherit the project of whoever started them.
        func project(_ p: Proc) -> String? {
            if let hit = projectCache[p.pid] { return hit }
            var result: String? = nil
            if !Classify.isAppBundled(p) {
                if let cwd = p.cwd, let root = Classify.projectRoot(cwd) { result = root }
                else if let parent = byPid[p.ppid], parent.pid > 1 { result = project(parent) }
            }
            projectCache[p.pid] = result
            return result
        }

        var buckets: [String: (Group.Kind, String, String?, [Member])] = [:]
        for p in procs {
            let member = Member(proc: p, label: Classify.label(p))
            let key: String, kind: Group.Kind, title: String, path: String?
            if let root = project(p) {
                (key, kind, title, path) = ("p:" + root, .project, Classify.projectName(root), root)
            } else if let app = Classify.appName(p) {
                (key, kind, title, path) = ("a:" + app, .app, app, nil)
            } else {
                (key, kind, title, path) = ("other", .other, "Background tools", nil)
            }
            buckets[key, default: (kind, title, path, [])].3.append(member)
        }
        groups = buckets.map { key, v in
            Group(id: key, kind: v.0, title: v.1, path: v.2, members: v.3.sorted { $0.proc.footprint > $1.proc.footprint })
        }
        .filter { $0.bytes > 0 }
        .sorted { $0.bytes > $1.bytes }

        func subtree(_ p: Proc) -> [Proc] { [p] + (children[p.pid] ?? []).flatMap(subtree) }

        var found: [Leftover] = []
        for p in procs where !Classify.isAppBundled(p) && Classify.isDevRuntime(p) {
            let reason: String
            if let cwd = p.cwd, cwd != "/", !FileManager.default.fileExists(atPath: cwd) {
                reason = "Its folder was deleted"
            } else if p.ppid == 1 {
                reason = "Whatever started it has closed"
            } else { continue }
            found.append(Leftover(root: Member(proc: p, label: Classify.label(p)), reason: reason,
                                  project: project(p).map(Classify.projectName), procs: subtree(p)))
        }
        // Keep only the top of each leftover tree.
        let leftoverPids = Set(found.map(\.root.proc.pid))
        func hasLeftoverAncestor(_ p: Proc) -> Bool {
            var cur = byPid[p.ppid]
            while let c = cur, c.pid > 1 { if leftoverPids.contains(c.pid) { return true }; cur = byPid[c.ppid] }
            return false
        }
        leftovers = found.filter { !hasLeftoverAncestor($0.root.proc) }.sorted { $0.bytes > $1.bytes }
    }
}

/// Stops processes politely, then firmly. Children go first so nothing respawns.
/// Returns the memory that was held by processes that are now gone.
public func stop(_ procs: [Proc], grace: TimeInterval = 3) -> UInt64 {
    let live = procs.filter(\.stillAlive)
    for p in live.reversed() { kill(p.pid, SIGTERM) }
    let deadline = Date().addingTimeInterval(grace)
    while Date() < deadline, live.contains(where: \.stillAlive) { usleep(100_000) }
    for p in live where p.stillAlive { kill(p.pid, SIGKILL) }
    usleep(200_000)
    return live.filter { !$0.stillAlive }.reduce(0) { $0 + $1.footprint }
}

public func formatBytes(_ b: UInt64) -> String {
    let gb = Double(b) / 1_073_741_824
    return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", Double(b) / 1_048_576)
}
