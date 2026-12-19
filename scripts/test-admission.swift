// swiftc Sources/HeadroomCore/*.swift scripts/test-admission.swift -o /tmp/check-admission
// HEADROOM_STATE_DIR=$(mktemp -d) /tmp/check-admission
import Foundation

@main struct AdmissionChecks {
    static func main() {
        precondition(!Governor.isRealApp)
        let governor = Governor()!
        let now = Date(), mib: UInt64 = 1 << 20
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
        governor.remember(script, now: now)
        precondition(estimate(script) > 4096)
        governor.remember(script, now: now)
        precondition(estimate(script) == 256)
        precondition(estimate(script, safe: false) > 4096)
        precondition(estimate(script, after: 3601) > 4096)
        var other = script
        other.folder = "/other"
        precondition(estimate(other) > 4096)
        other = script
        other.args[2] = "print(2)"
        precondition(estimate(other) > 4096)
        script.treePeak = 3072 * mib
        governor.remember(script, now: now)
        precondition(estimate(script) >= 3072)

        var peers = Governor.CrowdPeaks()
        var worker = script
        worker.signature = "node"
        worker.treePeak = 1969 * mib
        peers.include(worker, now: now)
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
    }
}
