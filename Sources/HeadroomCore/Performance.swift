import Darwin
import Foundation

/// A single serial consumer of the menu's existing snapshots. Never scans folders or records arguments.
public final class Performance {
    private let queue = DispatchQueue(label: "dev.headroom.history", qos: .utility)
    private var last: Double?
    private var ticks: (busy: UInt64, idle: UInt64)?
    private var swap: UInt64?
    private var previous = [Int32: Counters]()
    private struct Counters {
        let start: Date
        let cpu, read, written, logical: UInt64
        init(_ p: Proc) {
            start = p.started
            cpu = p.cpuNanos
            read = p.bytesRead ?? 0
            written = p.bytesWritten ?? 0
            logical = p.logicalWrites ?? 0
        }
    }
    public init() {}
    public func record(_ report: Report) {
        let now = Date().timeIntervalSince1970
        queue.async { self.consume(report, now: now) }
    }
    private static let host = mach_host_self()
    private func cpuTicks() -> (busy: UInt64, idle: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(Self.host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        return (UInt64(t.0) + UInt64(t.1) + UInt64(t.3), UInt64(t.2))
    }
    private func consume(_ report: Report, now: Double) {
        let dt = now - (last ?? now)
        if last != nil && dt >= 0 && dt < 18 { return }
        let current = cpuTicks()
        let valid = dt > 0 && dt <= 65
        var next = [Int32: Counters]()
        var cpu = [String: Double](), io = [String: UInt64]()
        var read: UInt64 = 0, written: UInt64 = 0, logical: UInt64 = 0
        var browsers: UInt64 = 0
        for group in report.groups {
            if group.id == "a:test-browser" { browsers = group.bytes }
            for member in group.members {
                let p = member.proc
                guard p.bytesRead != nil else { continue }
                let c = Counters(p)
                next[p.pid] = c
                guard valid, let old = previous[p.pid], c.start == old.start,
                      c.cpu >= old.cpu, c.read >= old.read, c.written >= old.written, c.logical >= old.logical else { continue }
                let name: String
                if group.id == "a:test-browser" { name = "Test browsers" }
                else if ["bird","cloudd","fileproviderd"].contains(p.name) { name = "Cloud sync" }
                else if ["Spotlight","corespotlightd","mds","mds_stores"].contains(p.name) || p.name.hasPrefix("mdworker") { name = "Spotlight" }
                else { name = p.name }
                cpu[name, default: 0] += Double(c.cpu - old.cpu) / 1e7 / dt
                let r = c.read - old.read, w = c.written - old.written
                read += r
                written += w
                logical += c.logical - old.logical
                io[name, default: 0] += r + w
            }
        }
        let s = report.status
        defer { previous = next; ticks = current; last = now; swap = s.swapouts }
        guard valid, let a = ticks, let b = current, b.busy >= a.busy, b.idle >= a.idle else { return }
        let busy = b.busy - a.busy
        let total = busy + (b.idle - a.idle)
        guard total > 0 else { return }
        var leaders = [String: Int]()
        for (name, load) in cpu.sorted(by: { $0.value > $1.value }).prefix(5) where load >= 1 {
            leaders[name] = Int(load.rounded())
        }
        let baseline = min(swap ?? s.swapouts, s.swapouts)
        let topIO = io.max(by: { $0.value < $1.value })
        let row: [String: Any] = [
            "at": now, "seconds": Int(dt.rounded()), "cpu_pct": Int(100 * busy / total),
            "free_mib": s.availableBytes >> 20, "pressure": s.pressure.rawValue,
            "swapout_kib": (s.swapouts - baseline) * UInt64(vm_kernel_page_size) / 1024,
            "browser_mib": browsers >> 20, "read_kib": read >> 10, "write_kib": written >> 10,
            "logical_write_kib": logical >> 10, "leaders": leaders,
            "io_leader": (topIO?.value ?? 0) >= 1024 ? topIO?.key ?? "" : "",
            "cloud_pct": Int((cpu["Cloud sync"] ?? 0).rounded()),
            "spotlight_pct": Int((cpu["Spotlight"] ?? 0).rounded())
        ]
        Measure.append("performance.jsonl", row)
    }
}
