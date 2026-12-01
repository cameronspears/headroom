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
    let room = Governor.plannable(status)
    let spare = room > reserve ? room - reserve : 0
    let words = Set(command.split(whereSeparator: { " /;&|()\"'\n".contains($0) }).map { $0.lowercased() })
    let heavy = Profiles().all.filter { p in
        p.peak >= 500 << 20 && words.contains(p.signature.split(separator: " ").last.map { String($0).lowercased() } ?? "")
    }
    var lines: [String] = []
    // Only when macOS itself says memory is under pressure; a busy Mac is often low on truly free
    // memory, and a note on every command would teach agents to ignore it.
    if status.pressure != .normal {
        lines.append("Memory is tight on this Mac: \(formatBytes(status.availableBytes)) free of \(formatBytes(status.totalBytes)). Avoid starting new heavy processes; finish or stop running ones first.")
    }
    for p in heavy.prefix(3) {
        let fit = max(1, Int(spare / max(p.peak, 1)))
        lines.append("`\(p.signature)` peaks at about \(formatBytes(p.peak)) per process. About \(fit) can run at once right now.")
    }
    guard !lines.isEmpty else { return nil }
    let enforcing = UserDefaults(suiteName: "dev.headroom.app")?.bool(forKey: "enforcing") ?? false
    lines.append(enforcing
        ? "Headroom pauses extra agent jobs and resumes them in order, so launching more in parallel won't finish sooner. Run long jobs with run_in_background, since a paused job can outlast a foreground timeout."
        : "Launching more than that in parallel will push the Mac into swap and make everything slower.")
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
    if let note = hookNote(command: command, status: s) {
        let out = ["hookSpecificOutput": ["hookEventName": "PreToolUse", "additionalContext": note]]
        print(String(decoding: try! JSONSerialization.data(withJSONObject: out), as: UTF8.self))
    }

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

case "learned":
    let all = Profiles().all
    if all.isEmpty { print("Nothing learned yet. Headroom learns each job's peak memory as agent jobs finish.") }
    for p in all where p.peak >= 100 << 20 {
        let cpu = p.cores.map { String(format: ", %.1f cores", $0) } ?? ""
        let time = p.seconds.map { String(format: ", %.0fs", $0) } ?? ""
        print("\(formatBytes(p.peak))\(cpu)\(time)  \(p.signature)  (\(p.runs) run\(p.runs == 1 ? "" : "s"))")
    }

case "check":
    // For scripts and agents: `headroom check 3` fails if less than 3 GB is free to use.
    let needGB = Double(args.dropFirst().first { Double($0) != nil } ?? "2") ?? 2
    let ok = Double(s.availableBytes) / 1_073_741_824 >= needGB && s.pressure == .normal
    print(ok ? "ok: \(formatBytes(s.availableBytes)) free" : "low: \(formatBytes(s.availableBytes)) free, pressure \(s.pressure.rawValue)")
    exit(ok ? 0 : 1)

default:
    print("usage: headroom [status|leftovers|clean|stop <pid>|check <GB>|govern [--watch]|learned|hook [install|uninstall]] [--json]")
}
