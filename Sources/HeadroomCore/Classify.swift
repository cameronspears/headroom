import Foundation
import SQLite3

/// Turns raw processes into things a person recognises. All the "what is this?" knowledge lives here.
enum Classify {
    static func isAgent(_ path: String, _ args: [String]) -> Bool {
        let exe = (path as NSString).lastPathComponent
        if ["claude", "agy", "codex", "cursor-agent", "opencode"].contains(exe) { return true }
        let cmd = ([path] + args.prefix(2)).joined(separator: " ")
        return Governor.agentMarkers.contains { cmd.contains($0) }
    }

    static func isCodex(_ path: String) -> Bool {
        (path as NSString).lastPathComponent == "codex"
    }

    // Attribution only. Never make browser helpers eligible for pausing or cleanup.
    static func testBrowserIDs(_ procs: [Proc]) -> Set<Int32> {
        var ids = Set<Int32>()
        for p in procs where p.path.hasSuffix("/Google Chrome") || p.path.hasSuffix("/Chromium") {
            let args = Proc.arguments(p.pid)
            if isTestBrowser(args) { ids.insert(p.pid) }
        }
        guard !ids.isEmpty else { return [] }
        let children = Dictionary(grouping: procs, by: \.ppid)
        var queue = Array(ids)
        while let pid = queue.popLast() {
            for child in children[pid] ?? [] where ids.insert(child.pid).inserted { queue.append(child.pid) }
        }
        return ids
    }

    static func isTestBrowser(_ args: [String]) -> Bool {
        guard args.contains(where: { $0 == "--remote-debugging-pipe" || $0.hasPrefix("--remote-debugging-port=") }) else { return false }
        return args.contains { arg in
            guard arg.hasPrefix("--user-data-dir=") else { return false }
            let path = String(arg.dropFirst("--user-data-dir=".count))
            return ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { path.hasPrefix($0) }
        }
    }

    static let home = NSHomeDirectory()

    /// Browsers and tools that live inside .app bundles but are really dev helpers, not apps you opened.
    /// "/claude-code" has no closing slash: the Claude app runs its chats from ".../Claude/claude-code-fixed/a/claude.app/".
    /// Python from Apple's command line tools runs from ".../Python3.framework/.../Python.app/".
    static let devBundleMarkers = ["/claude-code", "/ms-playwright/", "/puppeteer/", "/.cache/", "/node_modules/",
                                   "/Python.framework/", "/Python3.framework/"]

    static let devRuntimes: Set<String> = [
        "node", "bun", "deno", "npm", "npx", "pnpm", "yarn", "esbuild", "turbo", "vite",
        "python", "python3", "Python", "ruby", "uvicorn", "gunicorn", "go", "cargo",
        "chrome", "chromium", "Chromium", "headless_shell", "firefox", "pw_run.sh",
    ]

    static func isAppBundled(_ p: Proc) -> Bool { p.facts.isAppBundled }
    static func isDevRuntime(_ p: Proc) -> Bool { p.facts.isDevRuntime }
    static func appName(_ p: Proc) -> String? { p.facts.appName }
    static func label(_ p: Proc) -> String { p.facts.label }

    static func isAppBundled(path: String) -> Bool {
        bundle(path) != nil && !devBundleMarkers.contains { path.contains($0) }
    }

    /// The outermost app bundle in a path. Chrome's main process can run from "Google Chrome.app.bundle/".
    static func bundle(_ path: String) -> Range<String.Index>? {
        [".app/", ".app.bundle/"].compactMap { path.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
    }

    static func isDevRuntime(name: String, path: String) -> Bool {
        devRuntimes.contains(name) || devRuntimes.contains((path as NSString).lastPathComponent)
            || path.contains("/ms-playwright/") || path.contains("/puppeteer/")
    }

    /// The outermost .app in the path, so every Chrome helper counts as "Google Chrome".
    static func appName(path: String) -> String? {
        guard isAppBundled(path: path), let r = bundle(path) else { return nil }
        return (String(path[..<r.lowerBound]) as NSString).lastPathComponent
    }

    private static var rootCache: [String: String?] = [:]
    private static let lock = NSLock()

    /// Nearest folder above `cwd` that looks like a project. Home and "/" are never projects.
    static func projectRoot(_ cwd: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let hit = rootCache[cwd] { return hit }
        var result: String? = nil
        if cwd.hasPrefix(home + "/") {
            let fm = FileManager.default
            var dir = cwd
            while dir.hasPrefix(home + "/") {
                if ["/.git", "/package.json", "/Package.swift", "/pyproject.toml", "/Cargo.toml", "/go.mod"]
                    .contains(where: { fm.fileExists(atPath: dir + $0) }) { result = dir; break }
                dir = (dir as NSString).deletingLastPathComponent
            }
            // No marker: a folder deep in home is still the best guess, but not ~/Library internals.
            if result == nil, !cwd.hasPrefix(home + "/Library/") || cwd.contains("scratch-workspaces") { result = cwd }
        }
        // Capped like the other caches: the app runs for weeks, and every folder any process ever worked in was kept.
        if rootCache.count > 5000 { rootCache.removeAll() }
        rootCache[cwd] = result
        return result
    }

    /// What Claude says about each open session, by its process id. Claude writes one small file per open
    /// session to ~/.claude/sessions. A file whose process has gone, or whose pid now belongs to a newer
    /// process, is ignored.
    struct Chat { let name: String; let idleSince: Date?; let reopens: Bool }
    static func chats(_ byPid: [Int32: Proc]) -> [Int32: Chat] {
        let dir = home + "/.claude/sessions"
        var out: [Int32: Chat] = [:]
        for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: dir + "/" + file),
                  let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (d["pid"] as? NSNumber)?.int32Value, let p = byPid[pid],
                  let ms = d["startedAt"] as? Double, abs(p.started.timeIntervalSince1970 - ms / 1000) < 120
            else { continue }
            let folder = (d["cwd"] as? String).flatMap(projectRoot).map(projectName)
            let name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled chat" + (folder.map { " in " + $0 } ?? "")
            // "idle" means its last turn ended. "busy" and "waiting" (on you) are never idle.
            // The idle clock starts at the latest of: the status change, this process starting, and the last
            // write to its transcript or its subagents' (background agents keep writing while it says "idle").
            var idle = d["status"] as? String == "idle" ? (d["statusUpdatedAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } : nil
            if let since = idle, p.name == "claude",
               let last = lastWrite(cwd: d["cwd"] as? String, id: d["sessionId"] as? String) {
                idle = max(since, p.started, last)
            } else {
                idle = nil
            }
            // Only the Claude app reopens a closed chat by itself when you click it or send to it.
            // A chat in a terminal would just be gone.
            out[pid] = Chat(name: name, idleSince: idle, reopens: d["entrypoint"] as? String == "claude-desktop")
        }
        return out
    }

    /// When Claude last wrote to a chat's transcript (projects/<folder with every non-letter as "-">/<id>.jsonl)
    /// or to anything under its <id>/ folder, where subagents keep their own transcripts.
    static func lastWrite(cwd: String?, id: String?) -> Date? {
        guard let id, !id.isEmpty, !id.contains("/") else { return nil }
        let projects = home + "/.claude/projects/"
        var dirs: [String] = []
        if let cwd { dirs.append(projects + String(cwd.map { $0.isLetter && $0.isASCII || $0.isNumber && $0.isASCII ? $0 : "-" })) }
        let fm = FileManager.default
        if dirs.isEmpty || !fm.fileExists(atPath: dirs[0] + "/" + id + ".jsonl") { // folder named another way: find it
            dirs = ((try? fm.contentsOfDirectory(atPath: projects)) ?? []).map { projects + $0 }
                .filter { fm.fileExists(atPath: $0 + "/" + id + ".jsonl") }
        }
        var latest: Date? = nil
        func see(_ path: String) {
            if let m = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date { latest = max(latest ?? m, m) }
        }
        for dir in dirs {
            see(dir + "/" + id + ".jsonl")
            let sub = dir + "/" + id
            guard let walk = fm.enumerator(atPath: sub) else { continue }
            see(sub)
            while let rel = walk.nextObject() as? String { see(sub + "/" + rel) }
        }
        return latest
    }

    /// Active top-level Antigravity conversations, read from ~/.gemini/antigravity/conversation_summaries.db.
    static func antigravityChats(_ procs: [Proc]) -> [AntigravityChat] {
        guard procs.contains(where: { $0.path.contains("/Antigravity.app/Contents/Resources/bin/language_server") }) else { return [] }
        let path = home + "/.gemini/antigravity/conversation_summaries.db"
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 50)
        let sql = """
            SELECT conversation_id, title, status
            FROM conversation_summaries
            WHERE killed = 0 AND parent_conversation_id = ''
              AND (status = 'CASCADE_RUN_STATUS_RUNNING' OR not_fully_idle = 1)
            ORDER BY last_modified_time DESC
            LIMIT 10
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [AntigravityChat] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            guard !id.isEmpty else { continue }
            let rawTitle = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            out.append(AntigravityChat(id: id, name: title.isEmpty ? "Untitled chat" : title,
                                       running: status == "CASCADE_RUN_STATUS_RUNNING"))
        }
        return out
    }

    static func projectName(_ root: String) -> String {
        if root.contains("scratch-workspaces") { return "Claude scratch folder" }
        if root.contains("/.gemini/antigravity/") { return "Antigravity scratch folder" }
        return (root as NSString).lastPathComponent
    }

    /// A human name for what the process is doing, read from its command line.
    static func label(name: String, path: String, args: [String]) -> String {
        if ["zsh", "bash", "sh", "fish", "login"].contains(name) { return "Shell" }
        let cmd = ([path] + args).joined(separator: " ").lowercased()
        let rules: [(String, String)] = [
            ("/claude-code", "Claude Code session"),
            ("/antigravity.app/contents/resources/bin/language_server", "Antigravity session"),
            ("/.gemini/antigravity/bin/", "Antigravity session"),
            ("next dev", "Next.js dev server"), ("next-server", "Next.js dev server"), ("next/dist", "Next.js"),
            ("vitest", "Test runner (Vitest)"), ("vite", "Vite dev server"), ("astro dev", "Astro dev server"), ("expo start", "Expo"),
            ("tsserver", "TypeScript checker"), ("typescript-language-server", "TypeScript checker"),
            ("eslint", "ESLint"), ("esbuild", "esbuild bundler"), ("turbo", "Turborepo"),
            ("playwright", "Test runner (Playwright)"), ("/ms-playwright/", "Test browser (Playwright)"),
            ("/puppeteer/", "Test browser (Puppeteer)"), ("mcp", "MCP server"),
            ("http.server", "Python web server"), ("uvicorn", "Python web server"),
        ]
        for (needle, name) in rules where cmd.contains(needle) {
            if name == "MCP server", let pkg = args.first(where: { $0.contains("mcp") }) {
                return "MCP server · " + ((pkg as NSString).lastPathComponent)
            }
            return name
        }
        return name
    }
}
