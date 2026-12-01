import Foundation
import HeadroomCore

let args = Array(CommandLine.arguments.dropFirst())
let json = args.contains("--json")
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
    let spare = UInt64(max(0, Governor.plannable(status) - Int64(reserve)))
    let words = Set(command.split(whereSeparator: { " /;&|()\"'\n".contains($0) }).map { $0.lowercased() })
    // A bare interpreter name ("node", "python") covers every script it runs, so its learned size says
    // nothing about this command. Only specific programs or scripts get a size note.
    let heavy = Profiles().all.filter { p in
        p.peak >= 500 << 20 && !Governor.isGenericName(p.signature) && words.contains(p.signature.split(separator: " ").last.map { String($0).lowercased() } ?? "")
    }
    var lines: [String] = []
    // Only when macOS itself says memory is under pressure; a busy Mac is often low on truly free
    // memory, and a note on every command would teach agents to ignore it.
    // At most once every 5 minutes, so it stays a signal and doesn't become noise.
    let warned = Governor.stateDir.appendingPathComponent("hook-warned")
    let lastWarned = (try? FileManager.default.attributesOfItem(atPath: warned.path)[.modificationDate] as? Date) ?? .distantPast
    if status.pressure != .normal, Date().timeIntervalSince(lastWarned) > 300 {
        FileManager.default.createFile(atPath: warned.path, contents: nil)
        lines.append("Memory is tight on this Mac: \(formatBytes(status.availableBytes)) free of \(formatBytes(status.totalBytes)). Avoid starting new heavy processes; finish or stop running ones first.")
    }
    for p in heavy.prefix(3) {
        let fit = max(1, Int(spare / max(p.peak, 1)))
        lines.append("`\(p.signature)` peaks at about \(formatBytes(p.peak)) per process. About \(fit) can run at once right now.")
    }
    // Several things launched at once (`&`, xargs -P, parallel) is exactly what `headroom run` is for.
    let parallel = command.contains(" & ") || command.contains("&\n") || command.hasSuffix("&")
        || command.contains("xargs -P") || command.contains("parallel ")
    let usesRunner = command.contains("headroom run")
    guard !lines.isEmpty || (parallel && !usesRunner) else { return nil }
    if !usesRunner && (parallel || !heavy.isEmpty) {
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        lines.append("To run several heavy jobs, pipe one command per line into `\(me) run` instead of starting them in parallel: it runs as many as fit in memory, at the batch size that finishes fastest, and prints progress. Example: printf '%s\\n' 'cmd a' 'cmd b' | \(me) run. Use run_in_background for long batches.")
    }
    return "Headroom: " + lines.joined(separator: " ")
}

func printJSON<T: Encodable>(_ v: T) {
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
    print(String(decoding: try! enc.encode(v), as: UTF8.self))
}

switch command {
case "status":
    if json { printJSON(report); break }
    print("\(formatBytes(s.availableBytes)) truly free of \(formatBytes(s.totalBytes))  ·  pressure \(s.pressure.rawValue)  ·  on disk \(formatBytes(s.swapUsedBytes))\n")
    for g in report.groups.prefix(12) {
        let top = g.members.prefix(3).map { "\($0.label) \(formatBytes($0.proc.footprint))" }.joined(separator: ", ")
        print(String(format: "%9@  %@", formatBytes(g.bytes), g.title), g.kind == .app ? "" : "  — \(top)")
    }
    if !report.leftovers.isEmpty {
        let total = report.leftovers.reduce(0) { $0 + $1.bytes }
        print("\n\(report.leftovers.count) leftovers holding \(formatBytes(total)). Run `headroom clean` to stop them.")
    }

case "leftovers":
    if json { printJSON(report.leftovers); break }
    if report.leftovers.isEmpty { print("No leftovers. Nice.") }
    for l in report.leftovers {
        print("\(formatBytes(l.bytes))  \(l.root.label) (pid \(l.root.id))\(l.project.map { " · \($0)" } ?? "") — \(l.reason)")
    }

case "clean":
    let freed = stop(report.leftovers.flatMap(\.procs))
    print(report.leftovers.isEmpty ? "Nothing to clean." : "Stopped \(report.leftovers.count) leftovers, freed \(formatBytes(freed)).")

case "stop":
    // Stop one leftover (and what it started) by pid.
    let pids = Set(args.dropFirst().compactMap { Int32($0) })
    let picked = report.leftovers.filter { pids.contains($0.id) }
    print(picked.isEmpty ? "No leftover with that pid." : "Freed \(formatBytes(stop(picked.flatMap(\.procs)))).")

case "govern":
    // Run the governor in this terminal (the menu bar app runs the same thing in the background).
    guard let gov = Governor() else { print("A governor is already running (probably the Headroom app)."); exit(1) }
    if let i = args.firstIndex(of: "--scope"), i + 1 < args.count { gov.scope = Int32(args[i + 1]) }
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
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in gov.tick(); flush(gov) }
    RunLoop.main.run()

case "hook" where ["install", "uninstall"].contains(args.dropFirst().first ?? ""):
    // Add or remove the hook in ~/.claude/settings.json, keeping everything else and a backup.
    let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
    let url = home.appendingPathComponent(".claude/settings.json")
    var settings = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    var hooks = settings["hooks"] as? [String: Any] ?? [:]
    var pre = (hooks["PreToolUse"] as? [[String: Any]] ?? []).filter { entry in
        !((entry["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.hasSuffix("headroom hook") == true }
    }
    if args.dropFirst().first == "install" {
        pre.append(["matcher": "Bash", "hooks": [["type": "command", "command": "\(me) hook", "timeout": 5]]])
    }
    hooks["PreToolUse"] = pre.isEmpty ? nil : pre
    settings["hooks"] = hooks.isEmpty ? nil : hooks
    // Keep the first backup forever: it's the one from before Headroom ever touched the file.
    let backup = url.appendingPathExtension("before-headroom")
    if FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: backup.path) {
        try? FileManager.default.copyItem(at: url, to: backup)
    }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: url)
    print(args.dropFirst().first == "install"
          ? "Hook added to ~/.claude/settings.json (backup: settings.json.before-headroom). New Claude Code sessions pick it up."
          : "Hook removed from ~/.claude/settings.json (backup: settings.json.before-headroom).")

case "hook":
    // Claude Code PreToolUse hook: tell the agent about memory before it launches heavy work.
    let input = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())) as? [String: Any]
    let command = ((input?["tool_input"] as? [String: Any])?["command"] as? String) ?? ""
    let note = hookNote(command: command, status: s)
    if let note {
        let out = ["hookSpecificOutput": ["hookEventName": "PreToolUse", "additionalContext": note]]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
    }
    // Measurement: did it speak, why, and does this session use `headroom run`? Never the command itself.
    var said: [String] = []
    if note?.contains("Memory is tight") == true { said.append("tight") }
    if note?.contains("peaks at") == true { said.append("heavy") }
    if note?.contains("pipe one command") == true { said.append("advice") }
    // Sessions working on Headroom itself are marked, so building Headroom doesn't skew its own numbers.
    let dev = ((input?["cwd"] as? String).map { ($0 as NSString).lastPathComponent == "headroom" }) ?? false
    Measure.append("hook.jsonl", ["session": (input?["session_id"] as? String) ?? "", "spoke": note != nil,
                                  "said": said, "used_run": command.contains("headroom run"), "dev": dev])

case "report":
    // The week-long measurement, judged by the rules fixed in Measure.swift before any data came in.
    let episodes = Measure.read("episodes.jsonl"), decisions = Measure.read("decisions.jsonl")
    let hooks = Measure.read("hook.jsonl").filter { ($0["dev"] as? Bool) != true }
    let times = (episodes + decisions + hooks).compactMap { $0["at"] as? Double }
    guard let start = times.min() else { print("No measurements yet. Headroom records swap episodes, watcher decisions and hook use as you work."); exit(0) }
    let days = max(Date().timeIntervalSince1970 - start, 3600) / 86400
    func perDay(_ n: Int) -> String { String(format: "%.1f a day", Double(n) / days) }
    print(String(format: "Measured for %.1f days (the verdict is final after 7).\n", days))

    let mb = episodes.compactMap { $0["mb"] as? Int }
    print("Swap episodes: \(episodes.count) (\(perDay(episodes.count))), \(mb.reduce(0, +)) MB written in all, biggest \(mb.max() ?? 0) MB.")
    var causes: [String: Int] = [:]
    for e in episodes { for t in ((e["top"] as? [[String: Any]]) ?? []).prefix(3) {
        let name = (t["name"] as? String ?? "?") + ((t["agent"] as? Bool) == true ? " (agent job)" : "")
        causes[name, default: 0] += 1 } }
    if !causes.isEmpty {
        print("  Most often among the 3 biggest at the time: " + causes.sorted { $0.value > $1.value }.prefix(5).map { "\($0.key) \($0.value)" }.joined(separator: ", "))
    }
    let reacted = episodes.filter { ($0["watcher_reacted"] as? Bool) == true }.count
    print("  The watcher reacted to \(reacted) of them (\(perDay(reacted))).\n")

    let wrong = decisions.filter { (($0["lived_s"] as? Int) ?? 0) < 120 || (($0["peak_mb"] as? Int) ?? 0) < 512 }
    print("Would-pause decisions that have finished: \(decisions.count). Wrong calls (lived under 2 minutes or stayed under 512 MB): \(wrong.count).")
    let wrongNames = Dictionary(grouping: wrong, by: { $0["name"] as? String ?? "?" }).mapValues(\.count)
    if !wrongNames.isEmpty { print("  Wrong calls by program: " + wrongNames.sorted { $0.value > $1.value }.prefix(5).map { "\($0.key) \($0.value)" }.joined(separator: ", ")) }
    print("")

    let spoke = hooks.filter { ($0["spoke"] as? Bool) == true }
    let advised = Set(hooks.filter { (($0["said"] as? [String]) ?? []).contains("advice") }.compactMap { $0["session"] as? String })
    let usedRun = Set(hooks.filter { ($0["used_run"] as? Bool) == true }.compactMap { $0["session"] as? String })
    print("Hook: ran on \(hooks.count) commands and spoke on \(spoke.count) (\(hooks.isEmpty ? 0 : spoke.count * 100 / hooks.count)%).")
    print("  Sessions told about headroom run: \(advised.count). Of those, used it afterwards: \(advised.intersection(usedRun).count).\n")

    let verdict: String
    if !wrong.isEmpty { verdict = "Remove pausing: it would have made \(wrong.count) wrong call\(wrong.count == 1 ? "" : "s"). The rule allows none." }
    else if Double(reacted) / days < 1 { verdict = String(format: "Remove pausing: it reacted to %.1f swap episodes a day. The rule needs at least 1.", Double(reacted) / days) }
    else { verdict = "Keep pausing and switch it on: no wrong calls, and it handled at least 1 swap episode a day." }
    print((days < 7 ? "Provisional verdict: " : "Verdict: ") + verdict)

case "bench-report":
    _ = Report.take()
    let loops = Int(ProcessInfo.processInfo.environment["LOOPS"] ?? "20") ?? 20
    let t0 = Date(); for _ in 0..<loops { _ = Report.take() }
    print(String(format: "report: %.2f ms", Date().timeIntervalSince(t0) * 50))
    let t1 = Date(); for _ in 0..<20 { _ = Proc.snapshot() }
    print(String(format: "  of which reading processes: %.2f ms", Date().timeIntervalSince(t1) * 50))

case "bench-tick":
    guard let gov = Governor() else { exit(1) }
    gov.tick()
    let t0 = Date(); let n = Int(ProcessInfo.processInfo.environment["LOOPS"] ?? "100") ?? 100; for _ in 0..<n { gov.tick() }
    print(String(format: "tick: %.2f ms", Date().timeIntervalSince(t0) * 1000 / Double(n)))

case "run":
    // Run a batch: commands from stdin (one per line) or one command after `--`.
    var commands: [String] = []
    var cap: Int?, label: String?
    var i = args.index(after: args.firstIndex(of: "run")!)
    while i < args.count {
        switch args[i] {
        case "-j": i += 1; cap = i < args.count ? Int(args[i]) : nil
        case "--label": i += 1; label = i < args.count ? args[i] : nil
        case "--": commands = [args[(i + 1)...].joined(separator: " ")]; i = args.count
        default: break
        }
        i += 1
    }
    if commands.isEmpty || commands == [""] {
        commands = (readLine(strippingNewline: true).map { [$0] } ?? [])
        while let line = readLine(strippingNewline: true) { commands.append(line) }
        commands = commands.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
    guard !commands.isEmpty else {
        print("usage: printf '%s\\n' 'cmd 1' 'cmd 2' | headroom run [-j N] [--label NAME]\n       headroom run -- cmd args")
        exit(2)
    }
    signal(SIGINT) { _ in Runner.stopRequested = true }
    signal(SIGTERM) { _ in Runner.stopRequested = true }
    let runner = Runner(commands: commands, maxParallel: cap, label: label) { print("headroom: " + $0); fflush(stdout) }
    exit(runner.run().failed == 0 ? 0 : 1)

case "learned":
    let all = Profiles().all
    if all.isEmpty { print("Nothing learned yet. Headroom learns each job's peak memory as agent jobs finish.") }
    let profiles = Profiles()
    for p in all where p.peak >= 100 << 20 {
        let cpu = p.cores.map { String(format: ", %.1f cores", $0) } ?? ""
        let time = p.seconds.map { String(format: ", %.0fs", $0) } ?? ""
        print("\(formatBytes(p.peak))\(cpu)\(time)  \(p.signature)  (\(p.runs) run\(p.runs == 1 ? "" : "s"))")
        let speeds = profiles.speeds(p.signature).sorted { $0.key < $1.key }
        if !speeds.isEmpty {
            let best = speeds.max { Double($0.key) / $0.value.seconds < Double($1.key) / $1.value.seconds }!.key
            print("    " + speeds.map { "\($0.key) at a time: \(String(format: "%.0f", $0.value.seconds))s each\($0.key == best ? " (fastest)" : "")" }.joined(separator: " · "))
        }
    }

case "check":
    // For scripts and agents: `headroom check 3` fails if less than 3 GB is free to use.
    let needGB = Double(args.dropFirst().first { Double($0) != nil } ?? "2") ?? 2
    let ok = Double(s.availableBytes) / 1_073_741_824 >= needGB && s.pressure == .normal
    print(ok ? "ok: \(formatBytes(s.availableBytes)) free" : "low: \(formatBytes(s.availableBytes)) free, pressure \(s.pressure.rawValue)")
    exit(ok ? 0 : 1)

default:
    print("usage: headroom [status|leftovers|clean|stop <pid>|check <GB>|run|govern [--watch]|learned|report|hook [install|uninstall]] [--json]")
}
