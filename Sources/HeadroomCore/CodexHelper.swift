import Darwin
import Foundation

/// A quiet stdio server can still belong to an open chat. Only a broken
/// connection is evidence that its client has gone away.
enum CodexHelper {
    static let prefix = "a:codex-plugin:"
    static let cache = (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? FastPath.home + "/.codex")
        + "/plugins/cache/"

    static func plugin(_ p: Proc) -> String? {
        guard p.name == "node", let cwd = p.cwd, cwd.hasPrefix(cache) else { return nil }
        let parts = cwd.dropFirst(cache.count).split(separator: "/")
        guard parts.count >= 3 else { return nil }
        return String(parts[1])
    }

    static func title(_ slug: String) -> String {
        slug.replacingOccurrences(of: "-", with: " ").capitalized
    }

    static func isServer(_ p: Proc) -> Bool {
        plugin(p) != nil || p.facts.label.hasPrefix("MCP server")
    }

    // Only the known stdio launcher. A different server might also serve
    // HTTP clients, use a database or have a worker finishing a request.
    static func detached(_ p: Proc) -> Bool {
        guard p.ppid == 1, !p.isLaunchdService, plugin(p) == "creative-production",
              let cwd = p.cwd, p.args.count == 2, p.args[1] == "./mcp/server.bundle.mjs",
              Proc.workingDirectory(p.pid) == cwd, Proc.arguments(p.pid) == p.args,
              let info = Proc.bsdInfo(p.pid), info.pbi_ppid == 1, p.stillAlive,
              !Proc.hasChildren(p.pid) else { return false }
        return disconnected(p.pid, STDIN_FILENO) && disconnected(p.pid, STDOUT_FILENO)
    }

    private static func disconnected(_ pid: Int32, _ fd: Int32) -> Bool {
        var pipe = pipe_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: pipe))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDPIPEINFO, &pipe, size) == size else { return false }
        return pipe.pipeinfo.pipe_handle != 0 && pipe.pipeinfo.pipe_peerhandle == 0
            && pipe.pipeinfo.pipe_stat.vst_size == 0
    }
}
