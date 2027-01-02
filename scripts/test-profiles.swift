// swiftc Sources/HeadroomCore/*.swift scripts/test-profiles.swift -o .build/test-profiles
// HEADROOM_STATE_DIR=$(mktemp -d) .build/test-profiles
import Foundation
import Darwin

@main struct ProfileTests {
    static func main() throws {
        precondition(!Governor.isRealApp)
        let root = Governor.stateDir
        precondition(tryEmpty(root))
        let mib: UInt64 = 1 << 20
        let governor = Profiles()
        governor.record("Worker", peak: 100*mib, cores: nil, seconds: 1)
        governor.record("worker", peak: 95*mib, cores: nil, seconds: 1)
        precondition(governor.peak("WORKER") == 100*mib && governor.peak("worker") == 95*mib)
        governor.record("Worker", peak: 40*mib, cores: nil, seconds: 2)
        precondition(governor.peak("WORKER") == 95*mib && governor.peak("Worker") == 94*mib)
        governor.flush()

        let first = Profiles()
        let second = Profiles()
        second.recordSpeed("Worker", concurrency: 3, seconds: 1)
        second.flush()
        first.record("Worker", peak: 110*mib, cores: 1, seconds: 2)
        first.saveFromTick()
        first.record("Worker", peak: 120*mib, cores: 1, seconds: 2)
        first.record("NewKind", peak: 600*mib, cores: 1, seconds: 3)
        first.recordSpeed("Worker", concurrency: 4, seconds: 2)
        first.finishSaving()
        precondition(first.peak("WORKER") == 120*mib && first.peak("newkind") == 600*mib)
        precondition(first.speeds("Worker").count == 2)
        precondition(Profiles().peak("Worker") == 110*mib)
        // A second writer updated the same entry after the async merge.
        second.recordSpeed("Worker", concurrency: 5, seconds: 3)
        second.flush()
        first.flush()
        let read = Profiles()
        precondition(read.speeds("Worker").count == 3)
        precondition(read.all.first { $0.signature == "Worker" }!.runs == 4)
        precondition(Profiles.heavyList().contains { $0.signature == "NewKind" })
        let lines = try String(contentsOf: root.appendingPathComponent("history.jsonl"), encoding: .utf8)
        precondition(lines.split(separator: "\n").count == 1)

        // A busy writer cannot stall a tick or lose pending measurements.
        let fd = open(root.appendingPathComponent("profiles.lock").path, O_RDWR)
        precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
        read.record("Retry", peak: 80*mib, cores: nil, seconds: 1)
        read.saveFromTick()
        read.finishSaving()
        precondition(Profiles().peak("Retry") == nil)
        close(fd)
        read.saveFromTick()
        read.record("Retry", peak: 90*mib, cores: nil, seconds: 1)
        read.flush()
        let retry = Profiles().all.first { $0.signature == "Retry" }!
        precondition(retry.runs == 2 && retry.peak == 90*mib)
        print("Profile replay, lock retry, simultaneous writers, case matching and hook checks passed")
    }

    static func tryEmpty(_ root: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty) == true
    }
}
