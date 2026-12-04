import Darwin
import Foundation

/// File work with plain system calls, for the hook: it runs before every command an agent starts, and the first use
/// of Foundation's file manager and home-folder lookup cost about 3 ms of its 7.
public enum FastPath {
    static let home: String = getenv("HOME").map { String(cString: $0) } ?? String(cString: getpwuid(getuid()).pointee.pw_dir)
    /// Same folder as Governor.stateDir, without creating it.
    public static let stateDir: String = getenv("HEADROOM_STATE_DIR").map { String(cString: $0) } ?? home + "/Library/Application Support/Headroom"
    /// Same folder as Measure.dir.
    static var logsDir: String { Governor.isRealApp ? home + "/Library/Logs/Headroom" : stateDir + "/logs" }

    /// Seconds since 1970, without Foundation's Date (its first use costs about half a millisecond).
    public static func now() -> Double {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    public static func modified(_ path: String) -> Double? {
        var st = stat()
        return stat(path, &st) == 0 ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : nil
    }

    public static func touch(_ path: String) {
        let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return }
        futimes(fd, nil)
        close(fd)
    }

    public static func read(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 { bytes += chunk[..<n] } else if n < 0, errno == EINTR { continue } else { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Adds one line to a log in Measure.dir.
    public static func appendLog(_ file: String, _ record: [String: Any]) {
        var line = record
        line["at"] = line["at"] ?? now()
        // Keys unsorted: sorting them cost 2.5 ms on first use, a third of the hook's time.
        guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
        data.append(0x0A)
        let dir = logsDir
        if access(dir, F_OK) != 0 { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        Measure.appendBytes(data, toPath: dir + "/" + file)
    }

    /// Free and total bytes on the disk holding your home folder.
    public static func disk() -> (free: UInt64, total: UInt64) {
        var s = statfs()
        guard statfs(home, &s) == 0 else { return (0, 0) }
        return (UInt64(s.f_bavail) * UInt64(s.f_bsize), UInt64(s.f_blocks) * UInt64(s.f_bsize))
    }
}
