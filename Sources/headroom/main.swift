import Foundation
import HeadroomCore

let args = Array(CommandLine.arguments.dropFirst())
let json = args.contains("--json")
let usage = "usage: headroom [status|leftovers|clean [--all]|stop <pid>|chats [--close]|check <GB>|run|govern [--watch] [--scope PID]|learned|report|disk|hook [install|uninstall]] [--json]"
if args.first.map({ ["--help", "-h", "help"].contains($0) }) == true { print(usage); exit(0) }
let command = args.first { !$0.hasPrefix("-") } ?? "status"
let s = MemoryStatus.read()
var cachedReport: Report?
var report: Report { if cachedReport == nil { cachedReport = Report.take() }; return cachedReport! }

var keep: [DispatchSourceSignal] = []

/// A short note for the agent, only when it matters: memory is tight, or the command runs something
/// we know is heavy. Silence otherwise, so it never becomes noise.
func hookNote(command: String, status: MemoryStatus) -> String? {
    let reserve = Governor.defaultReserve(status.totalBytes)
    // Same strict figure the governor plans with, so the advice matches what it will allow.
    // Only the programs the command runs, named the way Headroom names jobs. Matched on words anywhere in the command,
    // a timer (`perl -e 'alarm 10; exec …'`) drew a note about a 2.8 GB `perl alarm`, and `echo blender` one about Blender.
    // A bare interpreter name ("node", "python") covers every script it runs, so its learned size says
    // nothing about this command. Only specific programs or scripts get a size note.
    // One note per program however it's capitalised (the watcher learns `Blender`, a batch learns `blender`): the biggest.
    let ran = Set(Runner.programs(command).map { $0.lowercased() })
    func mentioned(_ signature: String) -> Bool { ran.contains(signature.lowercased()) }
    let heavy = Dictionary(grouping: Profiles.heavyList().filter { mentioned($0.signature) }, by: { $0.signature.lowercased() }).values.compactMap { $0.max { $0.peak < $1.peak } }.sorted { $0.peak > $1.peak }
    var lines: [String] = []
    // Only when macOS itself says memory is under pressure; a busy Mac is often low on truly free
    // memory, and a note on every command would teach agents to ignore it.
    // At most once every 5 minutes, so it stays a signal and doesn't become noise.
    let warned = FastPath.stateDir + "/hook-warned"
    if status.pressure == .unknown {
        lines.append("Can't check memory pressure. Open Headroom before starting a heavy job.")
    } else if status.pressure != .normal, FastPath.now() - (FastPath.modified(warned) ?? 0) > 300 {
        FastPath.touch(warned)
        lines.append("Memory is tight. \(formatBytes(status.availableBytes)) free of \(formatBytes(status.totalBytes)). Let running jobs finish before starting more heavy work.")
    }
    if !heavy.isEmpty {
        let reserved = Runner.activeBatches().reduce(Int64(0)) { $0 + Int64($1.reserved) }
        let spare = status.pressure == .normal ? UInt64(max(0, Governor.plannable(status) - Int64(reserve) - reserved)) : 0
        for p in heavy.prefix(3) {
            let fit = Int(spare / max(p.peak, 1))
            lines.append("`\(p.signature)` peaks at about \(formatBytes(p.peak)) per process. " + (fit == 0 ? "Wait for other jobs to finish." : "About \(fit) can run at once right now."))
        }
    }
    // No advice to use `headroom run` for parallel launches: the watcher now holds crowds on its own,
    // and in a week of logs only 3 of the 15 sessions told about it ever used it.
    guard !lines.isEmpty else { return nil }
    return "Headroom: " + lines.joined(separator: " ")
}

extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// One word for `sh -c`, exactly as given.
func shellQuote(_ w: String) -> String {
    w.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:,+@%".contains($0) }) && !w.isEmpty ? w : "'" + w.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Where this program really is. The first argument can't be trusted: typed as plain `headroom` it is just
/// the name, which once pointed the hourly disk job at a file that didn't exist.
var myPath: String { (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path }

func printJSON<T: Encodable>(_ v: T) {
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
    print(String(decoding: try! enc.encode(v), as: UTF8.self))
}

switch command {
case "status":
    if json { printJSON(report); break }
    let swap = s.swapUsedBytes.map(formatBytes) ?? "unknown"
    print("\(formatBytes(s.availableBytes)) truly free of \(formatBytes(s.totalBytes))  ·  pressure \(s.pressure.rawValue)  ·  on disk \(swap)\n")
    for g in report.groups.prefix(12) {
        let top = g.members.prefix(3).map { "\($0.label) \(formatBytes($0.proc.footprint))" }.joined(separator: ", ")
        print(String(format: "%9@  %@", formatBytes(g.bytes), g.title), g.helperCount ?? (g.kind == .app ? "" : "  — \(top)"))
    }
    if !report.leftovers.isEmpty {
        let total = report.leftovers.reduce(0) { $0 + $1.bytes }
        print("\n\(report.leftovers.count) leftovers holding \(formatBytes(total)). Run `headroom clean` to stop them.")
    }
    print("\n\(Disk.summaryLine())  ·  `headroom disk` for more")

case "leftovers":
    if json { printJSON(report.leftovers); break }
    if report.leftovers.isEmpty { print("No leftovers. Nice.") }
    for l in report.leftovers {
        print("\(formatBytes(l.bytes))  \(l.root.label) (pid \(l.root.id))\(l.project.map { " · \($0)" } ?? "") — \(l.reason)")
    }

case "chats":
    // Every open Claude chat, what it holds, and whether it's finished. --close closes the finished ones now.
    if args.contains("--close") {
        let (closed, freed) = closeFinishedChats { print($0) }
        print(closed.isEmpty ? "No chat has been finished for \(Int(SessionUse.closeAfter / 60)) minutes." : "Closed \(closed.count) finished chat\(closed.count == 1 ? "" : "s"), freed \(formatBytes(freed)).")
        break
    }
    if json { printJSON(report.sessions); break }
    func ago(_ d: Date) -> String { let m = Int(Date().timeIntervalSince(d) / 60); return m >= 120 ? "\(m / 60) h" : "\(m) min" }
    let done = report.sessions.filter { $0.shouldClose() }
    if report.codexBytes > 0 { print("\(formatBytes(report.codexBytes))  Codex service (shared across chats)") }
    for c in report.sessions {
        let state = c.shouldClose() ? "finished \(ago(c.finishedSince!)) ago, will close"
            : c.finishedSince.map { "finished \(ago($0)) ago" }
            ?? (c.processes > 1 ? "has \(c.processes - 1) process\(c.processes == 2 ? "" : "es") running, stays open" : "working or open, stays open")
        print(String(format: "%9@  %@ — %@", formatBytes(c.bytes), c.name, state))
    }
    if !done.isEmpty { print("\n\(done.count) finished chats holding \(formatBytes(done.reduce(0) { $0 + $1.bytes })). They reopen when you click them. Run `headroom chats --close` to close them now.") }

case "clean":
    // Only this project's leftovers, unless --all: agents are told to run `headroom clean` for theirs, and it stopped
    // every leftover on the Mac, including another agent's dev server started with nohup.
    // "This project": a leftover working in this folder or below it, or in a folder this one is inside (not home or /).
    let here = FileManager.default.currentDirectoryPath, home = NSHomeDirectory()
    func ours(_ d: String) -> Bool { d == here || d.hasPrefix(here + "/") || (d != home && d != "/" && here.hasPrefix(d + "/")) }
    let mine = args.contains("--all") ? report.leftovers : report.leftovers.filter { $0.procs.contains { $0.cwd.map(ours) ?? false } }
    let others = report.leftovers.count - mine.count
    let freed = stop(mine.flatMap(\.procs))
    let note = others > 0 ? " \(others) more in other projects: see `headroom leftovers`, then `headroom stop <pid>` or `headroom clean --all`." : ""
    let count = mine.filter { !$0.root.proc.stillAlive }.count
    let message = count == 0 ? "Nothing stopped." : "Stopped \(count) leftover\(count == 1 ? "" : "s"), freed \(formatBytes(freed))."
    print((mine.isEmpty ? "Nothing to clean here." : message) + note)

case "stop":
    // Stop one leftover (and what it started) by pid.
    let pids = Set(args.dropFirst().compactMap { Int32($0) })
    let picked = report.leftovers.filter { pids.contains($0.id) }
    guard !picked.isEmpty else { print("No leftover with that pid. `headroom leftovers` lists them."); exit(1) }
    print("Freed \(formatBytes(stop(picked.flatMap(\.procs)))).")

case "govern":
    // Run the governor in this terminal (the menu bar app runs the same thing in the background).
    guard let gov = Governor() else { print("A governor is already running (probably the Headroom app)."); exit(1) }
    if let i = args.firstIndex(of: "--scope") {
        // A scope that isn't a process id used to govern every agent job instead of one.
        guard i + 1 < args.count, let pid = Int32(args[i + 1]), pid > 1 else { print("--scope needs a process id, like --scope 1234"); exit(2) }
        gov.scope = pid
    }
    gov.keepOnTime()
    gov.mode = args.contains("--watch") ? .watch : .enforce
    print("Governing \(gov.scope.map { "process \($0) and its children" } ?? "agent jobs"). Keeping \(formatBytes(gov.reserveBytes)) free. Ctrl-C to stop (paused jobs are resumed).")
    var shown = 0
    func flush(_ g: Governor) { for e in g.events.dropFirst(shown) { print(e.date.formatted(date: .omitted, time: .standard), e.text) }; shown = g.events.count; fflush(stdout) }
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { gov.resumeAll(reason: "governor stopped"); gov.profiles.flush(); flush(gov); exit(0) }
        src.resume(); keep.append(src)
    }
    gov.onBirth { gov.tick(); flush(gov) }
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in gov.tick(); flush(gov) }
    RunLoop.main.run()

case "hook" where ["install", "uninstall"].contains(args.dropFirst().first ?? ""):
    // Add or remove the hook in ~/.claude/settings.json, keeping everything else and a backup.
    let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
    // The file a link points to: written in place of the link, a symlinked settings.json became a plain copy.
    let url = home.appendingPathComponent(".claude/settings.json").resolvingSymlinksInPath()
    // Never write over settings that couldn't be read. A file that was cut short, unreadable, or not what Claude Code
    // writes was read as empty, and the hook was saved over it: every other setting was gone, with no backup after the first.
    func refuse(_ why: String) -> Never {
        print("Left ~/.claude/settings.json unchanged: \(why) Fix the file (or move it aside), then run this again.")
        exit(1)
    }
    var settings: [String: Any] = [:]
    if FileManager.default.fileExists(atPath: url.path) {
        guard let data = FileManager.default.contents(atPath: url.path) else { refuse("it can't be read.") }
        if !data.allSatisfy({ " \t\r\n".utf8.contains($0) }) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { refuse("it isn't valid JSON settings.") }
            settings = parsed
        }
    }
    let me = myPath
    guard settings["hooks"] == nil || settings["hooks"] is [String: Any] else { refuse("its \"hooks\" isn't in the form Claude Code uses.") }
    var hooks = settings["hooks"] as? [String: Any] ?? [:]
    guard hooks["PreToolUse"] == nil || hooks["PreToolUse"] is [[String: Any]] else { refuse("its \"PreToolUse\" hooks aren't in the form Claude Code uses.") }
    var pre = (hooks["PreToolUse"] as? [[String: Any]] ?? []).filter { entry in
        !((entry["hooks"] as? [[String: Any]]) ?? []).contains { c in
            ["headroom hook", "headroom' hook"].contains { (c["command"] as? String)?.hasSuffix($0) == true }
        }
    }
    if args.dropFirst().first == "install" {
        pre.append(["matcher": "Bash", "hooks": [["type": "command", "command": "\(shellQuote(me)) hook", "timeout": 5]]])
    }
    hooks["PreToolUse"] = pre.isEmpty ? nil : pre
    settings["hooks"] = hooks.isEmpty ? nil : hooks
    // Keep the first backup forever: it's the one from before Headroom ever touched the file.
    let backup = url.appendingPathExtension("before-headroom")
    if FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: backup.path) {
        try? FileManager.default.copyItem(at: url, to: backup)
    }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    // In one step, so a crash halfway can't leave half a file.
    do { try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: url, options: .atomic) }
    catch { print("Couldn't write \(url.path): \(error.localizedDescription). Nothing was changed."); exit(1) }
    print(args.dropFirst().first == "install"
          ? "Hook added to ~/.claude/settings.json (backup: settings.json.before-headroom). New Claude Code sessions pick it up."
          : "Hook removed from ~/.claude/settings.json (backup: settings.json.before-headroom).")

case "hook":
    // Claude Code PreToolUse hook: tell the agent about memory before it launches heavy work.
    let input = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any]
    let command = ((input?["tool_input"] as? [String: Any])?["command"] as? String) ?? ""
    let note = [hookNote(command: command, status: s), Disk.hookNote().map { "Headroom: " + $0 }].compactMap { $0 }.joined(separator: " ").nilIfEmpty
    if let note {
        let out = ["hookSpecificOutput": ["hookEventName": "PreToolUse", "additionalContext": note]]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
    }
    // Measurement: did it speak, why, and does this session use `headroom run`? Never the command itself.
    var said: [String] = []
    if note?.contains("Memory is tight") == true { said.append("tight") }
    if note?.contains("peaks at") == true { said.append("heavy") }
    if note?.contains("Disk is nearly full") == true { said.append("disk") }
    // Sessions working on Headroom itself are marked, so building Headroom doesn't skew its own numbers.
    let dev = ((input?["cwd"] as? String).map { ($0 as NSString).lastPathComponent == "headroom" }) ?? false
    FastPath.appendLog("hook.jsonl", ["session": (input?["session_id"] as? String) ?? "", "spoke": note != nil,
                                  "said": said, "used_run": command.contains("headroom run"), "dev": dev])

case "disk":
    // Disk space: store identical files once, start new worktrees shared, trim package caches. Never deletes your files.
    let me = myPath
    func say(_ t: String) { print(t); fflush(stdout) }
    let sub = args.dropFirst().first(where: { !$0.hasPrefix("-") }) ?? "status"
    if ["share", "adopt", "keep"].contains(sub), !Disk.configReadable {
        print("disk.json can't be read as settings, so Headroom doesn't know which folders are yours. Fix it or remove it: \(Governor.stateDir.path)/disk.json"); exit(1)
    }
    switch sub {
    case "status":
        if json { printJSON(Disk.state()) } else { print(Disk.statusText()) }
    case "share":
        let dry = args.contains("--dry-run")
        guard let r = Disk.share(apply: !dry, progress: say) else { print("Another disk job is running. Try again in a few minutes."); exit(1) }
        print(dry ? "Dry run, nothing changed: \(r.candidates.formatted()) file\(r.candidates == 1 ? "" : "s") could be stored once, freeing up to \(formatBytes(r.couldShare)). Already saving about \(formatBytes(r.state.sharedBytes))."
                  : "Stored \(r.newlyShared.formatted()) identical file\(r.newlyShared == 1 ? "" : "s") once, freeing about \(formatBytes(r.freed))\(r.skipped > 0 ? " (\(r.skipped) left alone: they changed or couldn't be read)" : ""). Sharing now saves about \(formatBytes(r.state.sharedBytes)). \(formatBytes(Disk.space().free)) free.")
    case "adopt":
        let n = Disk.adopt().adopted
        print(n == 0 ? "No new worktree needed node_modules." : "\(n) worktree\(n == 1 ? "" : "s") now share\(n == 1 ? "s" : "") node_modules with a matching checkout.")
    case "trim":
        guard let freed = Disk.trim(progress: say) else { print("Another disk job is running. Try again in a few minutes."); exit(1) }
        print("Trimmed package caches, freeing about \(formatBytes(freed)).")
    case "keep":
        Disk.keep()
    case "block":
        // For the proof: where a file's first block lives. Two files with the same number share storage.
        print(args.count > 2 ? Disk.firstBlock(args[2]) ?? -1 : -1)
    case "watch":
        // Add folders to look after: each a repo, or a folder of repos.
        guard Disk.configReadable else { print("Left \(Governor.stateDir.path)/disk.json unchanged: it isn't valid settings. Fix it or move it aside, then run this again."); exit(1) }
        var cfg = Disk.config()
        for p in args.dropFirst(2) where !p.hasPrefix("-") {
            let full = URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: full) else { print("No such folder: \(full)"); exit(2) }
            if !cfg.roots.contains(full) { cfg.roots.append(full) }
        }
        Disk.save(cfg)
        if Disk.isInstalled { try Disk.install(executable: me) }
        print("Watching: " + cfg.roots.joined(separator: ", "))
    case "install":
        if !FileManager.default.fileExists(atPath: Governor.stateDir.appendingPathComponent("disk.json").path) { Disk.save(Disk.config()) }
        try Disk.install(executable: me)
        print("Disk care is on: every hour, and whenever a new worktree appears. Watching: " + Disk.config().roots.joined(separator: ", "))
    case "uninstall":
        Disk.uninstall()
        print("Disk care is off. Files already stored once stay that way; nothing else changes.")
    default:
        print("usage: headroom disk [status|share [--dry-run]|adopt|trim|watch <folder>...|install|uninstall] [--json]")
        exit(2)
    }

case "report":
    let now = Date().timeIntervalSince1970
    let exits = Measure.read("helper-exits.jsonl").compactMap { row -> UInt64? in
        guard let at = row["at"] as? Double, (0..<86400).contains(now - at) else { return nil }
        return row["bytes"] as? UInt64
    }
    let total = exits.reduce(0, +)
    print("Headroom closed \(exits.count) Codex helper\(exits.count == 1 ? "" : "s") in the last 24 hours (\(formatBytes(total)) total before closing).")
    // Before and after crowd holding, judged by rules fixed in Measure.swift before the new data came in.
    // Only the fields the report uses, decoded in one pass: the decisions log holds tens of thousands of lines.
    struct Decision: Decodable { let v: Int?; let kind: String?; let waited_s: Int? }
    let all = Measure.read("episodes.jsonl")
    let decisions = Measure.decode(Decision.self, Measure.dir.appendingPathComponent("decisions.jsonl").path).filter { $0.v == 2 }
    let before = all.filter { $0["v"] == nil }, after = all.filter { $0["v"] as? Int == 2 }
    // From the first episode to the end of that period: now for "after", the first "after" record for "before". Ending
    // at the last episode made quiet weeks count as no time at all ("48 a day over 0.0 days", never final).
    let switchAt = after.compactMap { $0["at"] as? Double }.min()
    func days(_ e: [[String: Any]]) -> Double {
        let t = e.compactMap { $0["at"] as? Double }
        guard let first = t.min() else { return 1 / 24 }
        let end = e.first?["v"] as? Int == 2 ? Date().timeIntervalSince1970 : (switchAt ?? t.max()!)
        return max(end - first, 3600) / 86400
    }
    func line(_ name: String, _ e: [[String: Any]]) {
        let d = days(e), mb = e.compactMap { $0["mb"] as? Int }.reduce(0, +)
        print(String(format: "%@ %d swap episodes over %.1f days: %.0f a day, %.1f GB written to disk a day.",
                     name, e.count, d, Double(e.count) / d, Double(mb) / 1024 / d))
    }
    let spikes = Measure.read("spikes.jsonl")
    if let last = spikes.last, let program = last["program"] as? String, let rate = last["mib_per_s"] as? Int,
       let at = last["at"] as? Double {
        print("Headroom recorded \(spikes.count) memory spike\(spikes.count == 1 ? "" : "s"). The latest was at \(Date(timeIntervalSince1970: at).formatted()) when \(program) grew by \(rate) MB/s.")
    }
    guard !all.isEmpty else { print("No swap episodes recorded yet."); exit(0) }
    if !before.isEmpty { line("Before crowd holding:", before) }
    guard !after.isEmpty else { print("After crowd holding: no swap episodes recorded yet."); exit(0) }
    line("After crowd holding: ", after)

    // Who was using memory when each episode began, weighted by how much it swapped.
    var share: [String: Double] = [:], weight = 0.0
    for e in after {
        let w = Double(max(1, e["mb"] as? Int ?? 1)), parts = ["agent_work_mb", "sessions_mb", "claude_app_mb", "other_mb"]
        let total = Double(parts.map { e[$0] as? Int ?? 0 }.reduce(0, +))
        guard total > 0 else { continue }
        for k in parts { share[k, default: 0] += w * Double(e[k] as? Int ?? 0) / total }
        weight += w
    }
    if weight > 0 {
        let pct = { (k: String) in Int((share[k] ?? 0) / weight * 100) }
        print("  Memory when they began: agent work \(pct("agent_work_mb"))%, Claude sessions \(pct("sessions_mb"))%, the Claude app \(pct("claude_app_mb"))%, everything else \(pct("other_mb"))%.")
    }
    // Which chats keep turning up when swapping starts: worth closing first.
    var chatTimes: [String: Int] = [:], chatMB: [String: Int] = [:]
    for e in after { for c in e["chats"] as? [[String: Any]] ?? [] {
        guard let n = c["name"] as? String else { continue }
        chatTimes[n, default: 0] += 1; chatMB[n] = max(chatMB[n] ?? 0, c["mb"] as? Int ?? 0)
    } }
    if !chatTimes.isEmpty {
        print("  Heaviest Claude chats when swapping began:")
        for (n, t) in chatTimes.sorted(by: { ($0.value, chatMB[$0.key]!) > ($1.value, chatMB[$1.key]!) }).prefix(5) {
            print("    \(n): \(t) of \(after.count) times, up to \(formatBytes(UInt64(chatMB[n]!) << 20))")
        }
    }
    let holds = decisions.filter { $0.kind == "hold" }
    let waited = holds.compactMap(\.waited_s)
    print("  Crowd copies held at birth: \(holds.count), waiting \(waited.isEmpty ? 0 : waited.reduce(0, +) / waited.count)s on average, \(waited.max() ?? 0)s at most.")
    // Settled for good: the safety net is gone, and the pauses it made drop out of the capped log, so the result is kept here.
    print("  Safety net: removed on 2 Dec 2026 by the rule above, after 13 of its 14 mid-run pauses were wrong calls.")
    print("")

    let bDay = Double(before.compactMap { $0["mb"] as? Int }.reduce(0, +)) / days(before)
    let aDay = Double(after.compactMap { $0["mb"] as? Int }.reduce(0, +)) / days(after)
    let agentShare = weight > 0 ? (share["agent_work_mb"] ?? 0) / weight : 0
    let verdict: String
    if days(after) < 7 { verdict = String(format: "Not final until 7 days of data (%.1f so far).", days(after)) }
    else if agentShare > 0.25 { verdict = String(format: "Not solved: agent work was %.0f%% of memory when swapping began. The goal is under 25%%.", agentShare * 100) }
    else if !before.isEmpty, aDay > bDay / 4 { verdict = String(format: "Agent work is no longer the cause, but swapping only fell from %.1f to %.1f GB a day: the rest is apps and open sessions.", bDay / 1024, aDay / 1024) }
    else { verdict = "Solved: agent work isn't what swaps, swapping fell by at least 75%, and no wrong pauses." }
    print("Verdict: " + verdict)

case "bench-report":
    _ = Report.take()
    let loops = Int(ProcessInfo.processInfo.environment["LOOPS"] ?? "20") ?? 20
    let t0 = Date(); for _ in 0..<max(1, loops) { _ = Report.take() }
    print(String(format: "report: %.2f ms", Date().timeIntervalSince(t0) * 1000 / Double(max(1, loops))))
    let t1 = Date(); for _ in 0..<20 { _ = Proc.snapshot() }
    print(String(format: "  of which reading processes: %.2f ms", Date().timeIntervalSince(t1) * 50))

case "bench-name":
    // For the proof: the kind of job a batch command counts as.
    print(Runner.signature(args.dropFirst().joined(separator: " ")))

case "bench-tick":
    // CPU spent per watcher tick, ticking every 0.1 s like the app (back-to-back ticks hide the real cost).
    guard let gov = Governor() else {
        print("Another watcher (usually the Headroom app) is running. Measure beside it with HEADROOM_STATE_DIR=$(mktemp -d) headroom bench-tick"); exit(1)
    }
    gov.mode = .watch   // measures; never holds anything (it ran beside the real watcher, and exits without letting go)
    gov.tick()
    FileHandle.standardError.write("watching \(gov.jobs.count) agent processes\n".data(using: .utf8)!)
    let n = max(1, Int(ProcessInfo.processInfo.environment["LOOPS"] ?? "300") ?? 300)
    func cpu() -> Double { var t = timespec(); clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t); return Double(t.tv_sec) * 1e3 + Double(t.tv_nsec) / 1e6 }
    var ms: [Double] = []
    for _ in 0..<n { usleep(100_000); let a = cpu(); gov.tick(); ms.append(cpu() - a) }
    ms.sort()
    print(String(format: "tick: %.3f ms CPU on average, median %.3f, p95 %.3f (%d ticks 0.1 s apart)", ms.reduce(0, +) / Double(n), ms[n / 2], ms[n * 95 / 100], n))

case "run":
    // Run a batch: commands from stdin (one per line) or one command after `--`.
    var commands: [String] = []
    var cap: Int?, label: String?, timeout: Double?, expect: String?
    var i = args.index(after: args.firstIndex(of: "run")!)
    while i < args.count {
        switch args[i] {
        case "-j":
            // 0 or less started nothing and waited forever; a word was quietly ignored, and `-j -- make` lost `make`.
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 1 else { print("-j needs a number of 1 or more, like -j 4"); exit(2) }
            cap = n
        case "--label", "--expect":
            let flag = args[i]
            i += 1
            guard i < args.count, args[i] != "--" else { print("\(flag) needs a value, like \(flag) \(flag == "--label" ? "renders" : "results.json")"); exit(2) }
            if flag == "--label" { label = args[i] } else { expect = (args[i] as NSString).expandingTildeInPath }
        case "--timeout":
            i += 1
            guard i < args.count, let t = Double(args[i]), t.isFinite, t > 0, t <= 30 * 86400 else { print("--timeout needs a number of seconds up to 30 days, like --timeout 600"); exit(2) }
            timeout = t
        case "--":
            // One word is a shell command as written (`-- "make -j8 && make test"`). Several are a program and its
            // arguments, kept exactly: joined bare, `-- printf '[%s]' "my file.blend"` split the file name in two.
            let rest = Array(args[(i + 1)...])
            commands = [rest.count == 1 ? rest[0] : rest.map(shellQuote).joined(separator: " ")]; i = args.count
        default:
            // Ignored, `--timeout=1` ran with no limit and `headroom run make test` waited on stdin forever.
            print("Unknown option \"\(args[i])\". Put the command after --, like: headroom run -- make test"); exit(2)
        }
        i += 1
    }
    if commands.isEmpty || commands == [""] {
        // As bytes: a NUL cut a command short, and bytes that aren't UTF-8 reached the job changed.
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            print("The commands must be plain text (UTF-8, no NUL bytes)."); exit(2)
        }
        commands = text.split(omittingEmptySubsequences: true) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
    guard !commands.isEmpty else {
        print("usage: printf '%s\\n' 'cmd 1' 'cmd 2' | headroom run [-j N] [--timeout SECONDS] [--expect FILE] [--label NAME]\n       headroom run -- cmd args")
        exit(2)
    }
    // Lines go out on their own queue, so a reader that stops reading can't freeze the batch (a blocked write held the
    // loop, and the admission lock, until SIGKILL). Past 1000 waiting lines, more are dropped.
    let out = DispatchQueue(label: "say"), backlog = NSLock(), drained = DispatchGroup()
    var waiting = 0
    func say(_ line: String) {
        backlog.lock(); defer { backlog.unlock() }
        guard waiting < 1000 else { return }
        waiting += 1; drained.enter()
        out.async { print("headroom: " + line); fflush(stdout); backlog.lock(); waiting -= 1; backlog.unlock(); drained.leave() }
    }
    let result = Runner(commands: commands, maxParallel: cap, label: label, timeout: timeout, expect: expect, say: say).run()
    _ = drained.wait(timeout: .now() + 2)
    exit(result.failed == 0 ? 0 : 1)

case "learned":
    let all = Profiles().all.filter { $0.peak >= 100 << 20 }
    if all.isEmpty { print("Nothing of 100 MB or more learned yet. Headroom learns each job's peak memory as agent jobs finish.") }
    let profiles = Profiles()
    for p in all where p.peak >= 100 << 20 {
        let cpu = p.cores.map { String(format: ", %.1f cores", $0) } ?? ""
        let time = p.seconds.map { String(format: ", %.0fs", $0) } ?? ""
        print("\(formatBytes(p.peak))\(cpu)\(time)  \(p.signature)  (\(p.runs) run\(p.runs == 1 ? "" : "s"))")
        let speeds = profiles.speeds(p.signature).sorted { $0.key < $1.key }
        if !speeds.isEmpty {
            let best = Profiles.fastest(profiles.speeds(p.signature))
            print("    " + speeds.map { "\($0.key) at a time: \(String(format: "%.0f", $0.value.seconds))s each\($0.key == best ? " (fastest)" : "")" }.joined(separator: " · "))
        }
    }

case "check":
    // For scripts and agents: `headroom check 3` fails if less than 3 GB is free to use.
    // A word like "3GB" was skipped and the default 2 checked instead, so `check 12GB` said ok with 9 GB free.
    let given = args.dropFirst().first { !$0.hasPrefix("--") }
    guard let needGB = given.map(Double.init) ?? 2, needGB.isFinite, needGB >= 0 else {
        print("check needs a number of gigabytes, like headroom check 3"); exit(2)
    }
    guard s.pressure != .unknown else {
        print("Can't check memory pressure. Open Headroom and try again.")
        exit(1)
    }
    let ok = Double(s.availableBytes) / 1_073_741_824 >= needGB && s.pressure == .normal
    print(ok ? "ok: \(formatBytes(s.availableBytes)) free" : "low: \(formatBytes(s.availableBytes)) free, pressure \(s.pressure.rawValue)")
    exit(ok ? 0 : 1)

default:
    // A typo must not pass: `headroom chek 3 && make` ran make.
    FileHandle.standardError.write("Unknown command \"\(command)\".\n\(usage)\n".data(using: .utf8)!)
    exit(2)
}
