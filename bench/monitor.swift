// Appended to a disposable copy of Governor.swift by monitor.py for private access.
extension Governor {
    static let fixed = CommandLine.arguments[4] == "fixed"
    static var fixture: [Lite]?
    static func benchmark() {
        precondition(!isRealApp)
        let gov = Governor()!
        gov.mode = .watch
        let start = Date().timeIntervalSince1970 - 60
        let count = Int(CommandLine.arguments[1])!
        let backlog = Int(CommandLine.arguments[2])!
        if count >= 0 {
            fixture = (0..<count).map { n in
                let parent = Int32(100 + n / 4)
                let name = "worker\(n % 4)"
                return Lite(pid: Int32(1000+n), ppid: parent, started: start, name: name,
                            signature: name, crowd: parent, isAgent: false, hatched: true)
            }
        }
        gov.tick()
        if count > 0 {
            // Finished crowds and the most recent 32 sizes per command.
            for n in 0..<256 {
                var j = gov.jobs[1000 + Int32(n % count)]!
                j.crowd = "finished\(n)"
                j.inCrowd = true
                j.treePeak = UInt64(80 + n % 50) << 20
                gov.remember(j, now: Date())
            }
            // A large settled sibling prevents the tiny-group exemption. No actual allocation.
            for pid in gov.jobs.keys { gov.jobs[pid]?.treePeak = 100 << 20 }
            for n in 0..<backlog {
                let pid = Int32(1000 + n * 4)
                gov.jobs[pid]?.cpuNanos = 0
                gov.jobs[pid]?.peak = 0
                gov.hold(pid, why: "fixture")
            }
            precondition(gov.jobs.values.filter { $0.state == .paused }.count == backlog)
        }
        func clock(_ id: clockid_t) -> Double {
            var t = timespec()
            clock_gettime(id, &t)
            return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1e6
        }
        let before = Proc.usage(getpid())!
        var cpu = [Double](), wall = [Double]()
        let loops = Int(CommandLine.arguments[3])!
        for _ in 0..<loops {
            if !fixed { usleep(100000) }
            let a = clock(CLOCK_MONOTONIC), b = clock(CLOCK_THREAD_CPUTIME_ID)
            gov.tick()
            cpu.append(clock(CLOCK_THREAD_CPUTIME_ID) - b)
            wall.append(clock(CLOCK_MONOTONIC) - a)
        }
        let after = Proc.usage(getpid())!
        if count > 0 {
            precondition(gov.jobs.count == count && gov.jobs.values.allSatisfy { $0.inCrowd })
            precondition(gov.jobs.values.filter { $0.state == .paused }.count == backlog)
        }
        print(fixed ? "fixed" : "scan", count, backlog, gov.jobs.count, cpu.reduce(0,+)/Double(loops),
              cpu.sorted()[loops/2], wall.reduce(0,+)/Double(loops), wall.sorted()[loops*95/100],
              after.ri_interrupt_wkups - before.ri_interrupt_wkups, after.ri_resident_size)
        if count > 0 && backlog == 0 {
            precondition(!gov.squeezeLog.isEmpty && gov.lastSwapouts != nil)
            // An unseen worker must get an admission decision on the very next look.
            let pid: Int32 = 1000
            gov.jobs[pid]?.seen = false
            gov.tick()
            precondition(gov.jobs[pid]?.seen == true)
            // Reparenting updates the edge. PID reuse must discard previous job state.
            fixture![0] = Lite(pid: pid, ppid: 1, started: start, name: "worker0",
                               signature: "worker0", crowd: nil, isAgent: false, hatched: true)
            gov.tick()
            precondition(gov.jobs[pid]?.ppid == 1 && gov.jobs[pid]?.crowd == nil)
            fixture![0] = Lite(pid: pid, ppid: 1, started: start + 1, name: "replacement",
                               signature: "replacement", crowd: nil, isAgent: false, hatched: true)
            gov.tick()
            precondition(gov.jobs[pid]?.inCrowd == false && gov.jobs[pid]?.started == start + 1)
        }
        if backlog > 0 {
            // The last copy in each group should immediately progress, even without room.
            fixture = fixture!.filter { gov.jobs[$0.pid]?.state == .paused }
            gov.tick()
            precondition(gov.jobs.count == backlog && gov.jobs.values.allSatisfy { $0.state == .running })
        }
    }
}
@main struct Monitor { static func main() { Governor.benchmark() } }
