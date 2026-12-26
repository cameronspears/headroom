// swiftc Sources/HeadroomCore/*.swift scripts/test-admission.swift -o /tmp/check-admission
// HEADROOM_STATE_DIR=$(mktemp -d) /tmp/check-admission
import Foundation

@main struct AdmissionChecks {
    static func main() {
        precondition(!Governor.isRealApp)
        let governor = Governor()!
        let now = Date(), mib: UInt64 = 1 << 20
        governor.profiles.record("headroom", peak: 3500 * mib, cores: nil, seconds: 4)
        governor.profiles.record("headroom check", peak: 6 * mib, cores: nil, seconds: 0.01)
        func kind(_ command: String) -> String { Runner.signature(command, peak: governor.profiles.peak) }
        precondition(kind("headroom") == "headroom status")
        precondition(kind("headroom check 3") == "headroom check")
        precondition(kind("headroom hook") == "headroom hook")
        precondition(kind("headroom disk share") == "headroom disk share")
        precondition(kind("headroom check 3 && python3 work.py") == "python work.py")
        precondition(kind("headroom run -j 1 -- python3 work.py") == "python work.py")
        precondition(kind("python3 - other.py") == "python -")
        precondition(kind("python3 -u -") == "python -")
        precondition(kind("python3 -m pytest") == "python pytest")
        var script = Governor.Job(pid: 1, ppid: 0, started: 0, name: "python", signature: "python -c",
                                  crowd: "batch", isAgent: false, hatched: true)
        script.args = ["python", "-c", "print(1)"]
        script.folder = "/tmp"
        script.treePeak = 10 * mib
        script.cpuNanos = 1_000_000
        governor.profiles.record(script.signature, peak: 3894904944, cores: nil, seconds: 4)
        func estimate(_ job: Governor.Job, _ peers: Governor.CrowdPeaks? = nil, after: Double = 0, safe: Bool = true) -> Int64 {
            governor.cost(job, peers: peers, now: now.addingTimeInterval(after), canRefine: safe)! >> 20
        }
        precondition(estimate(script) == 256)
        governor.remember(script, now: now)
        precondition(estimate(script) == 256)
        precondition(estimate(script, safe: false) > 4096)
        script.treePeak = 3072 * mib
        governor.remember(script, now: now)
        precondition(estimate(script) >= 3072)
        precondition(estimate(script, after: 3601) == 256)
        var other = script
        other.folder = "/other"
        precondition(estimate(other) == 256)
        other = script
        other.args[2] = "print(2)"
        precondition(estimate(other) == 256)
        governor.profiles.record("Python", peak: 5426 * mib, cores: nil, seconds: 1)
        other.signature = "python -"
        precondition(estimate(other) == 256)
        precondition(estimate(other, safe: false) > 6144)
        other.signature = "headroom check"
        precondition(estimate(other) < 32)

        var peers = Governor.CrowdPeaks()
        var worker = script
        worker.signature = "node"
        worker.treePeak = 1969 * mib
        peers.include(worker, now: now)
        precondition(estimate(script, peers) >= 3072)
        precondition(estimate(other, peers) < 32)
        worker.signature = "node processChild.js"
        worker.treePeak = 213 * mib
        governor.profiles.record(worker.signature, peak: 193335889, cores: nil, seconds: 4)
        precondition(estimate(worker, peers) > 1969)
        peers.include(worker, now: now)
        precondition(estimate(worker, peers) == 255)
        precondition(estimate(worker, peers, safe: false) > 1969)
        worker.treePeak = 1500 * mib
        peers.include(worker, now: now)
        precondition(estimate(worker, peers) == 1800)
        worker.hatched = false
        precondition(estimate(worker, peers) > 1969)

        // Growth must be both fast and likely to consume the remaining budget.
        let room = Int64(512 * mib)
        MemorySpike.observe(Double(100 * mib), job: "slow", room: 0, now: now)
        MemorySpike.observe(Double(300 * mib), job: "fits", room: room * 2, now: now)
        precondition(!MemorySpike.active(at: now))
        let spike = Date()
        MemorySpike.observe(Double(300 * mib), job: "git grep", room: room, now: spike)
        precondition(MemorySpike.active(at: Date().addingTimeInterval(0.1)))
        precondition(!MemorySpike.active(at: Date().addingTimeInterval(2.1)))
        MemorySpike.observe(Double(500 * mib), job: "python -c", room: room, now: spike.addingTimeInterval(0.5))
        let events = Measure.read("spikes.jsonl")
        precondition(events.count == 1 && events[0]["program"] as? String == "git grep")
    }
}
