import Darwin
import Foundation

/// How the kernel itself rates memory right now. This is the same signal macOS uses
/// to decide when to compress and swap, so we trust it over any "RAM used" math.
public enum Pressure: String, Codable, Comparable {
    case unknown, normal, warning, critical
    public static func < (a: Pressure, b: Pressure) -> Bool {
        let order: [Pressure] = [.unknown, .normal, .warning, .critical]
        return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }
}

public struct MemoryStatus: Codable {
    public let totalBytes: UInt64
    /// Memory macOS says it can hand out before it starts squeezing (kern.memorystatus_level).
    public let headroomBytes: UInt64
    public let swapUsedBytes: UInt64?
    public let compressedBytes: UInt64
    /// Memory you can have without squeezing anyone: free, plus caches the kernel can drop instantly.
    /// Stricter than headroomBytes, which assumes other apps can be compressed further.
    public let availableBytes: UInt64
    /// Running count of pages ever written to swap. Any increase means swapping is happening right now.
    public let swapouts: UInt64
    /// Memory macOS has taken from apps by compressing or swapping them. When this grows, "free" memory
    /// that appears was squeezed out of someone else, not freed.
    public let squeezedBytes: UInt64
    public let pressure: Pressure
    public enum Source: String, Codable { case system, watcher, unavailable }
    public let source: Source?

    public var headroomFraction: Double { Double(headroomBytes) / Double(totalBytes) }

    /// Read 10 times a second, so names are looked up once and nothing is allocated: looking each name up and
    /// allocating its buffer was 30% of the watcher's time.
    private static let total: UInt64 = sysctlValue("hw.memsize") ?? 0
    private static let levelMIB = SysctlMIB("kern.memorystatus_level")
    private static let pressureMIB = SysctlMIB("kern.memorystatus_vm_pressure_level")
    private static let swapMIB = SysctlMIB("vm.swapusage")
    /// Asked for once: each call adds a reference to the port that is never given back.
    private static let host = mach_host_self()

    // Some sandboxes allow VM statistics but hide the pressure and swap sysctls.
    // Share only machine counters. A reader must never republish its fallback.
    struct Sample: Codable {
        let at: Double
        let total, headroom, swap: UInt64
        let pressure: Pressure
        static let url = URL(fileURLWithPath: FastPath.stateDir + "/memory.json")

        static func latest(now: Double, total: UInt64) -> Sample? {
            guard let data = try? Data(contentsOf: url), data.count < 1024,
                  let s = try? JSONDecoder().decode(Self.self, from: data),
                  (0..<5).contains(now - s.at), total == s.total, total > 0, s.headroom <= total,
                  s.pressure != .unknown else { return nil }
            return s
        }
    }

    func publish(at now: Double) {
        guard source == .system, let swap = swapUsedBytes else { return }
        let sample = Sample(at: now, total: totalBytes, headroom: headroomBytes, swap: swap, pressure: pressure)
        try? JSONEncoder().encode(sample).write(to: Sample.url, options: .atomic)
    }

    /// The watcher skips the slower swap-size query between published samples.
    public static func read(swapSize: Bool = true) -> MemoryStatus {
        let total = Self.total
        let level: Int32? = levelMIB.read()
        let rawPressure: Int32? = pressureMIB.read()
        let swap: xsw_usage? = swapSize ? swapMIB.read() : nil
        let direct = rawPressure != nil && level != nil && (!swapSize || swap != nil)
        let shared = direct ? nil : Sample.latest(now: FastPath.now(), total: total)
        let pressure: Pressure = rawPressure.map { $0 >= 4 ? .critical : $0 >= 2 ? .warning : $0 == 1 ? .normal : .unknown }
            ?? shared?.pressure ?? .unknown

        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        let page = UInt64(vm_kernel_page_size)
        // free_count already includes speculative pages (vm_stat subtracts them to print "Pages free"), and so does
        // external_page_count (file-backed): adding speculative again counted it three times, about 2.4 GB too much.
        // This is Activity Monitor's free plus cached files.
        let cached = UInt64(vm.free_count) + UInt64(vm.purgeable_count) + UInt64(vm.external_page_count)
        let available = cached > UInt64(vm.speculative_count) ? cached - UInt64(vm.speculative_count) : 0

        return MemoryStatus(
            totalBytes: total,
            headroomBytes: level.map { total * UInt64(max(0, min(100, $0))) / 100 } ?? shared?.headroom ?? available * page,
            swapUsedBytes: swap?.xsu_used ?? shared?.swap,
            compressedBytes: UInt64(vm.compressor_page_count) * page,
            availableBytes: available * page,
            swapouts: vm.swapouts,
            squeezedBytes: (vm.total_uncompressed_pages_in_compressor + vm.swapouts) * page,
            pressure: pressure,
            source: direct ? .system : shared == nil ? .unavailable : .watcher
        )
    }
}

func sysctlValue<T>(_ name: String) -> T? {
    var size = MemoryLayout<T>.size
    let ptr = UnsafeMutablePointer<T>.allocate(capacity: 1)
    defer { ptr.deallocate() }
    guard sysctlbyname(name, ptr, &size, nil, 0) == 0 else { return nil }
    return ptr.pointee
}

/// A sysctl looked up by name once, then read by number.
struct SysctlMIB {
    private var mib: [Int32] = []
    init(_ name: String) {
        var m = [Int32](repeating: 0, count: Int(CTL_MAXNAME))
        var n = m.count
        if sysctlnametomib(name, &m, &n) == 0 { mib = Array(m.prefix(n)) }
    }
    func read<T>() -> T? {
        guard !mib.isEmpty else { return nil }
        return mib.withUnsafeBufferPointer { m -> T? in
            withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buf -> T? in
                var size = MemoryLayout<T>.size
                guard sysctl(UnsafeMutablePointer(mutating: m.baseAddress), u_int(m.count), buf.baseAddress, &size, nil, 0) == 0,
                      size == MemoryLayout<T>.size else { return nil }
                return buf[0]
            }
        }
    }
}

/// One running process, with the facts we need to decide who it belongs to.
public struct Proc: Codable, Identifiable {
    public let pid: Int32
    public let ppid: Int32
    let facts: Fixed
    public var name: String { facts.name }
    public var path: String { facts.path }
    public var args: [String] { facts.args }
    /// Read on every look, not cached: `cd` changes it while the process runs.
    public let cwd: String?
    /// "Memory" as Activity Monitor shows it: the pages this process is really responsible for.
    public let footprint: UInt64
    public let bytesRead, bytesWritten, logicalWrites: UInt64?
    public let cpuNanos: UInt64
    public let started: Date
    public var id: Int32 { pid }

    /// Every process owned by the current user. Other users' processes are the system's business.
    public static func snapshot() -> [Proc] {
        let uid = getuid()
        return myPids().compactMap { pid in
            guard pid > 0, let info = bsdInfo(pid), info.pbi_uid == uid else { return nil }
            return Proc(pid: pid, info: info)
        }
    }

    init(pid: Int32, info: proc_bsdinfo) {
        self.pid = pid
        ppid = Int32(info.pbi_ppid)
        started = Date(timeIntervalSince1970: startTime(info))
        facts = Proc.fixedFacts(pid, info)
        cwd = facts.isDev ? Proc.workingDirectory(pid) : nil
        let usage = Proc.usage(pid)
        footprint = usage?.ri_phys_footprint ?? 0
        bytesRead = usage?.ri_diskio_bytesread
        bytesWritten = usage?.ri_diskio_byteswritten
        logicalWrites = usage?.ri_logical_writes
        cpuNanos = usage.map { machToNanos($0.ri_user_time + $0.ri_system_time) } ?? 0
    }

    static func usage(_ pid: Int32) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        } == 0
        return ok ? usage : nil
    }

    /// Start time and short name: pids get reused, and a fork seen before it becomes its program (exec) still has its
    /// parent's name, path and arguments. Keyed on pid alone, it kept them forever.
    private struct Key: Hashable { let pid: Int32; let sec: UInt64; let usec: UInt64; let c0: UInt64; let c1: UInt64 }
    /// Everything about a process that can't change until it becomes another program, worked out once.
    final class Fixed: Codable {
        let path: String, name: String, args: [String], isDev: Bool
        let label: String, appName: String?, isAppBundled: Bool, isDevRuntime: Bool
        init(path: String, name: String, args: [String], isDev: Bool, label: String, appName: String?, isAppBundled: Bool, isDevRuntime: Bool) {
            (self.path, self.name, self.args, self.isDev) = (path, name, args, isDev)
            (self.label, self.appName, self.isAppBundled, self.isDevRuntime) = (label, appName, isAppBundled, isDevRuntime)
        }
    }
    private static var cache: [Key: Fixed] = [:]
    private static let cacheLock = NSLock()

    /// Path, name and arguments don't change until a process becomes another program, so read them once.
    /// Command line and folder are only read for processes that could be dev work: reading them for
    /// the ~400 macOS system processes was most of the cost of a scan.
    private static func fixedFacts(_ pid: Int32, _ info: proc_bsdinfo) -> Fixed {
        var comm = info.pbi_comm
        let (c0, c1) = withUnsafeBytes(of: &comm) { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        let key = Key(pid: pid, sec: info.pbi_start_tvsec, usec: info.pbi_start_tvusec, c0: c0, c1: c1)
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let hit = cache[key] { return hit }
        var bsdName = info.pbi_name
        let short = withUnsafeBytes(of: &bsdName) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let path = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 ? String(cString: pathBuf) : short
        let dev = mightBeDev(path)
        let name = short.isEmpty ? (path as NSString).lastPathComponent : short
        let args = dev ? arguments(pid) : []
        let fixed = Fixed(path: path, name: name, args: args, isDev: dev,
                          label: Classify.label(name: name, path: path, args: args),
                          appName: Classify.appName(path: path), isAppBundled: Classify.isAppBundled(path: path),
                          isDevRuntime: Classify.isDevRuntime(name: name, path: path))
        if cache.count > 4000 { cache.removeAll() }
        cache[key] = fixed
        return fixed
    }

    static func mightBeDev(_ path: String) -> Bool {
        for system in ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"] where path.hasPrefix(system) { return false }
        return !path.contains(".app/") || Classify.devBundleMarkers.contains { path.contains($0) }
    }

    /// Only this user's processes, straight from the kernel. Skips querying ~300 system processes.
    static func myPids() -> [Int32] {
        let uid = UInt32(getuid())
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.size + 64)
        let got = proc_listpids(UInt32(PROC_UID_ONLY), uid, &pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return pids.prefix(Int(max(0, got)) / MemoryLayout<Int32>.size).filter { $0 > 0 }
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    static func hasChildren(_ pid: Int32) -> Bool {
        var child: Int32 = 0
        errno = 0
        return proc_listchildpids(pid, &child, Int32(MemoryLayout.size(ofValue: child))) != 0 || errno != 0
    }

    static func workingDirectory(_ pid: Int32) -> String? {
        var vpi = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, size) == size else { return nil }
        let path = withUnsafeBytes(of: &vpi.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        return path.isEmpty ? nil : path
    }

    static func arguments(_ pid: Int32) -> [String] { commandLine(pid)?.args ?? [] }

    /// A process's arguments, and its environment if asked, as the kernel keeps them. Nil if macOS won't show them:
    /// it hides its own programs' (platform binaries).
    /// Layout (xnu's exec_extract_strings): argc, the exec path, NULs padding it to an 8-byte boundary, then exactly argc
    /// strings, each ending in a NUL (empty ones too), then the environment. Skipping every NUL after the path swallowed
    /// an empty first argument, so environment strings, tokens included, showed up as arguments.
    static func commandLine(_ pid: Int32, environment: Bool = false) -> (args: [String], env: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }
        i += 1
        while i < size, (i - 4) % 8 != 0, buf[i] == 0 { i += 1 }
        func next() -> String {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            defer { i += 1 }
            return String(decoding: buf[start..<min(i, size)], as: UTF8.self)
        }
        var args: [String] = [], env: [String] = []
        args.reserveCapacity(max(0, min(argc, 256)))
        while args.count < argc, i < size { args.append(next()) }
        while environment, i < size, buf[i] != 0 { env.append(next()) }
        return (args, env)
    }

    /// A service launchd runs on purpose (a launch agent, `brew services`): launchd names each job it starts in
    /// XPC_SERVICE_NAME. What apps start carries the app's name ("application.…"), and terminals "0". Such a service has
    /// no parent but launchd, like a leftover, and was stopped as one when memory got tight.
    /// One whose environment can't be read counts as a service: macOS hides it for its own programs, and a guess of
    /// "leftover" would offer to stop something the Mac runs on purpose.
    public var isLaunchdService: Bool {
        guard ppid == 1 else { return false }
        guard let env = Proc.commandLine(pid, environment: true)?.env else { return true }
        guard let job = env.first(where: { $0.hasPrefix("XPC_SERVICE_NAME=") })?.dropFirst(17) else { return false }
        return !job.isEmpty && job != "0" && !job.hasPrefix("application.")
    }

    /// True if this pid still refers to the same process we saw (pids get reused).
    public var stillAlive: Bool {
        guard pid > 1, let info = Proc.bsdInfo(pid), info.pbi_uid == getuid() else { return false }
        return Date(timeIntervalSince1970: startTime(info)) == started
    }
}

/// CPU times from the kernel are in Mach ticks, which aren't nanoseconds on Apple silicon.
func machToNanos(_ ticks: UInt64) -> UInt64 {
    struct TB { static let v: (UInt64, UInt64) = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return (UInt64(t.numer), UInt64(t.denom)) }() }
    return ticks &* TB.v.0 / TB.v.1
}
