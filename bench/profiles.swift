// Run via bench/profiles.py, which provides fresh private state.
import Foundation
import Darwin

@main struct ProfileBench {
    static func main() throws {
        precondition(!Governor.isRealApp)
        let file = Governor.stateDir.appendingPathComponent("profiles.json")
        var entries = [String: Profiles.Entry]()
        for i in 0..<2406 {
            entries["node worker-\(i).mjs"] = Profiles.Entry(peak: UInt64(i < 331 ? 600 : 75) << 20,
                runs: 15, cores: 0.125, seconds: 4.8, speed: i < 1114 ? ["2": .init(seconds: 1.25, runs: 4)] : nil)
        }
        try JSONEncoder().encode(entries).write(to: file)
        for size in [1, 24] {
            for trial in 0..<4 {
                let p = Profiles()
                let a = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                let cpu = clock()
                for i in 0..<size {
                    p.record("node worker-\(500+i).mjs", peak: 90 << 20, cores: 1, seconds: 5)
                }
                let b = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                #if BASELINE
                p.saveIfNeeded()
                #else
                p.saveFromTick()
                #endif
                let c = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                // Alternate immediate drain with adoption one timer period later.
                if trial % 2 == 1 { usleep(100_000) }
                let drain = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                p.flush()
                let d = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                print(size, trial % 2, Double(b-a)/1e6, Double(c-a)/1e6, Double(d-drain)/1e6, Double(d-a)/1e6, Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC))
                precondition(Profiles().peak("NODE WORKER-500.MJS") == 90 << 20)
            }
        }
    }
}
