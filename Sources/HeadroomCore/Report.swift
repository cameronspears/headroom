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
    public var helperCount: String? {
        guard id.hasPrefix(CodexHelper.prefix) else { return nil }
        return members.count == 1 ? "1 Codex helper" : "\(members.count) Codex helpers"
    }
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
    public var isCodexHelper: Bool { CodexHelper.plugin(root.proc) != nil }
}

/// An active Antigravity conversation (all conversations share one language_server process).
public struct AntigravityChat: Codable, Identifiable {
    public let id: String
    public let name: String
    public let running: Bool
}

public struct Report: Codable {
    public let status: MemoryStatus
    public let groups: [Group]
    public let leftovers: [Leftover]
    /// Claude chats by memory held, biggest first.
    public let sessions: [SessionUse]
    /// Active Antigravity chats currently running.
    public let antigravityChats: [AntigravityChat]

    /// Only a real "no such file" counts as deleted: a folder we may not look into, or one on a slow disk, is not.
    static func gone(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) != 0 && errno == ENOENT
    }

    // Desktop shares one Codex service across chats. Count its memory only once.
    public var codexBytes: UInt64 {
        groups.first { $0.id == "a:codex-service" }?.bytes ?? 0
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
        // The list isn't read in one instant, so a reused pid can make a parent loop: every walk up stops after 64 steps.
        func project(_ p: Proc, _ depth: Int = 0) -> String? {
            if let hit = projectCache[p.pid] { return hit }
            var result: String? = nil
            if !Classify.isAppBundled(p), depth < Self.maxDepth {
                if let cwd = p.cwd, let root = Classify.projectRoot(cwd) { result = root }
                else if let parent = byPid[p.ppid], parent.pid > 1 { result = project(parent, depth + 1) }
            }
            projectCache[p.pid] = result
            return result
        }

        let browsers = Classify.testBrowserIDs(procs)
        let chats = Classify.chats(byPid)
        var sessionCache: [Int32: Int32?] = [:]
        func session(_ p: Proc, _ depth: Int = 0) -> Int32? { // the pid of the chat that started it
            if let hit = sessionCache[p.pid] { return hit }
            let result = chats[p.pid] != nil ? p.pid
                : p.ppid > 1 && depth < Self.maxDepth ? byPid[p.ppid].flatMap { session($0, depth + 1) } : nil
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
            if browsers.contains(p.pid) {
                (key, kind, title, path) = ("a:test-browser", .app, "Test browsers", nil)
            } else if Classify.isCodex(p.path) {
                (key, kind, title, path) = ("a:codex-service", .app, "Codex service", nil)
            } else if let slug = CodexHelper.plugin(p) {
                (key, kind, title, path) = (CodexHelper.prefix + slug, .app, CodexHelper.title(slug), nil)
            } else if let root = project(p) {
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

        antigravityChats = Classify.antigravityChats(procs)

        var found: [Leftover] = []
        for p in procs where !Classify.isAppBundled(p) && Classify.isDevRuntime(p) {
            let reason: String
            if CodexHelper.isServer(p) {
                guard children[p.pid] == nil, CodexHelper.detached(p) else { continue }
                reason = "Codex closed both connections"
            } else if let cwd = p.cwd, cwd != "/", Self.gone(cwd) {
                reason = "Its folder was deleted"
            } else if p.ppid == 1, !p.isLaunchdService {
                reason = "Whatever started it has closed"
            } else { continue }
            let tree = Self.tree(p, children)
            guard !tree.contains(where: { Classify.isAgent($0.path, $0.args) || ($0.pid != p.pid && CodexHelper.isServer($0)) }) else { continue }
            var ancestor = byPid[p.ppid], depth = 0
            while let parent = ancestor, depth < Self.maxDepth {
                if Classify.isAgent(parent.path, parent.args) || CodexHelper.isServer(parent) { break }
                ancestor = byPid[parent.ppid]
                depth += 1
            }
            guard ancestor == nil else { continue }
            let label = CodexHelper.plugin(p).map(CodexHelper.title) ?? Classify.label(p)
            found.append(Leftover(root: Member(proc: p, label: label), reason: reason,
                                  project: project(p).map(Classify.projectName), procs: tree))
        }
        // Keep only the top of each leftover tree.
        let leftoverPids = Set(found.map(\.root.proc.pid))
        func hasLeftoverAncestor(_ p: Proc) -> Bool {
            var cur = byPid[p.ppid], steps = 0
            while let c = cur, c.pid > 1, steps < Self.maxDepth {
                if leftoverPids.contains(c.pid) { return true }
                cur = byPid[c.ppid]; steps += 1
            }
            return false
        }
        leftovers = found.filter { !hasLeftoverAncestor($0.root.proc) }.sorted { $0.bytes > $1.bytes }
    }

    static let maxDepth = 64

    /// A process and everything it started, parents before children (`stop` ends children first). Each pid once,
    /// so a parent loop in a list that wasn't read in one instant can't go round forever.
    static func tree(_ root: Proc, _ children: [Int32: [Proc]]) -> [Proc] {
        var out: [Proc] = [], seen: Set<Int32> = [], i = 0
        out.append(root); seen.insert(root.pid)
        while i < out.count {
            for c in children[out[i].pid] ?? [] where seen.insert(c.pid).inserted { out.append(c) }
            i += 1
        }
        return out
    }

    /// What "Stop" on one process ends: it and everything it started, so a dev server's workers don't keep running.
    public func tree(of root: Proc) -> [Proc] {
        Self.tree(root, Dictionary(grouping: groups.flatMap { $0.members.map(\.proc) }, by: \.ppid))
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
    // A new turn can arrive after the first scan. Recheck each session, and
    // never escalate to a forced stop if the app doesn't close it.
    let requested = done.filter { c in
        guard let fresh = Report.take().sessions.first(where: { $0.id == c.id }),
              fresh.proc.started == c.proc.started, fresh.shouldClose(), !Proc.hasChildren(c.id),
              c.proc.stillAlive else { return false }
        return kill(c.id, SIGINT) == 0
    }
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, requested.contains(where: \.proc.stillAlive) { usleep(100_000) }
    let closed = requested.filter { !$0.proc.stillAlive }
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
    guard !procs.isEmpty else { return 0 }
    let current = Proc.snapshot()
    let byPID = Dictionary(uniqueKeysWithValues: current.map { ($0.pid, $0) })
    let children = Dictionary(grouping: current, by: \.ppid)
    let ids = Set(procs.map(\.pid))
    var live: [Proc] = []
    for old in procs {
        guard let p = byPID[old.pid], p.started == old.started, p.path == old.path,
              p.ppid == old.ppid, !Classify.isAgent(p.path, p.args),
              children[p.pid]?.allSatisfy({ ids.contains($0.pid) }) ?? true,
              !CodexHelper.isServer(old) || CodexHelper.detached(p) else { return 0 }
        live.append(p)
    }
    live = live.reversed().filter { p in
        guard !CodexHelper.isServer(p) || CodexHelper.detached(p) else { return false }
        return p.stillAlive && kill(p.pid, SIGTERM) == 0
    }
    let deadline = Date().addingTimeInterval(grace)
    while Date() < deadline, live.contains(where: \.stillAlive) { usleep(100_000) }
    for p in live where !CodexHelper.isServer(p) && !Proc.hasChildren(p.pid) && p.stillAlive { kill(p.pid, SIGKILL) }
    usleep(200_000)
    // Count only confirmed exits. A missing or unreadable process snapshot
    // alone isn't evidence of a saving. Never log commands, chats or paths.
    let gone = live.filter { kill($0.pid, 0) != 0 && errno == ESRCH }
    for p in gone where CodexHelper.plugin(p) != nil {
        Measure.append("helper-exits.jsonl", ["bytes": p.footprint])
    }
    return gone.reduce(0) { $0 + $1.footprint }
}

public func formatBytes(_ b: UInt64) -> String {
    let gb = Double(b) / 1_073_741_824
    // From 1023.5 MB up, "%.0f MB" would round to "1024 MB": say "1.0 GB" instead.
    return b >= 1_073_217_536 ?String(format: "%.1f GB", gb) : String(format: "%.0f MB", Double(b) / 1_048_576)
}
