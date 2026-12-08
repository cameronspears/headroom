import Darwin
import Foundation

/// A labelled process inside a group.
public struct Member: Codable, Identifiable {
    public let proc: Proc
    public let label: String
    /// The Claude chat that started it, directly or through its children.
    public var session: String? = nil
    public var id: Int32 { proc.pid }
}

/// Everything one Claude chat is holding: the session itself plus every process it started.
public struct SessionUse: Codable, Identifiable {
    public let name: String
    public let bytes: UInt64
    public let processes: Int
    public let proc: Proc // the session's own process
    /// When it finished: its last turn ended, its transcript (and its subagents') went quiet, nothing it started is still running (no background task,
    /// watcher or dev server), and it's a Claude app chat, which reopens by itself when you click it.
    /// Nil while it's working, waiting on you, has work running, or couldn't come back.
    public let finishedSince: Date?
    public var id: Int32 { proc.pid } // so two chats with the same name stay apart

    /// How long a finished chat stays open. Measured on a 16 GB Mac: 34 chats sat finished for 12 to 27
    /// hours, holding 6.5 GB, while reopening one costs about 1.5 s. The Claude app's own idle timer is 15 min.
    public static let closeAfter: TimeInterval = 30 * 60
    public func shouldClose(now: Date = Date()) -> Bool { finishedSince.map { now.timeIntervalSince($0) >= Self.closeAfter } ?? false }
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
    /// Claude chats by memory held, biggest first.
    public let sessions: [SessionUse]

    /// Only a real "no such file" counts as deleted: a folder we may not look into, or one on a slow disk, is not.
    static func gone(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) != 0 && errno == ENOENT
    }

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

        let chats = Classify.chats(byPid)
        var sessionCache: [Int32: Int32?] = [:]
        func session(_ p: Proc) -> Int32? { // the pid of the chat that started it
            if let hit = sessionCache[p.pid] { return hit }
            let result = chats[p.pid] != nil ? p.pid : p.ppid > 1 ? byPid[p.ppid].flatMap(session) : nil
            sessionCache[p.pid] = result
            return result
        }

        var buckets: [String: (Group.Kind, String, String?, [Member])] = [:]
        var perSession: [Int32: (UInt64, Int)] = [:]
        for p in procs {
            let chat = session(p)
            let member = Member(proc: p, label: Classify.label(p), session: chat.flatMap { chats[$0]?.name })
            if let c = chat { perSession[c, default: (0, 0)].0 += p.footprint; perSession[c]!.1 += 1 }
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

        sessions = perSession.map { pid, use in
            let c = chats[pid]!
            return SessionUse(name: c.name, bytes: use.0, processes: use.1, proc: byPid[pid]!,
                              finishedSince: c.reopens && use.1 == 1 ? c.idleSince : nil)
        }
        .sorted { $0.bytes > $1.bytes }

        func subtree(_ p: Proc) -> [Proc] { [p] + (children[p.pid] ?? []).flatMap(subtree) }

        var found: [Leftover] = []
        for p in procs where !Classify.isAppBundled(p) && Classify.isDevRuntime(p) {
            let reason: String
            if let cwd = p.cwd, cwd != "/", Self.gone(cwd) {
                reason = "Its folder was deleted"
            } else if p.ppid == 1, !p.isLaunchdService {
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

/// Closes Claude chats that finished at least `SessionUse.closeAfter` ago, to free their memory until
/// they're needed again: the Claude app reopens a closed chat, history and all, the moment you click it
/// or send to it. Looks again right before closing, so a chat you just typed into is never touched.
/// Returns the chats it closed and the memory they held.
@discardableResult
public func closeFinishedChats(log: (String) -> Void = Governor.appendLog) -> (chats: [SessionUse], freed: UInt64) {
    let done = Report.take().sessions.filter { $0.shouldClose() }
    guard !done.isEmpty else { return ([], 0) }
    // SIGINT: an idle Claude exits with code 0, so the Claude app sees a normal end. SIGTERM (exit 143)
    // made the app log the chat as a failed query. Anything still alive after 5 s gets the usual stop.
    for c in done { kill(c.proc.pid, SIGINT) }
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, done.contains(where: \.proc.stillAlive) { usleep(100_000) }
    _ = stop(done.map(\.proc).filter(\.stillAlive))
    let closed = done.filter { !$0.proc.stillAlive }
    let freed = closed.reduce(0) { $0 + $1.bytes }
    for c in closed {
        let idle = Int(Date().timeIntervalSince(c.finishedSince!) / 60)
        log("Closed finished chat \"\(c.name)\" (\(formatBytes(c.bytes)), idle \(idle >= 120 ? "\(idle / 60) h" : "\(idle) min")). It reopens when you click it.")
    }
    return (closed, freed)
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
