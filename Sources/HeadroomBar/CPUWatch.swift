import Foundation

/// Reuses process reports. Check at most once per 15 seconds even with the panel open.
struct CPUWatch {
    struct Sample {
        let pid: Int32
        let started: Date
        let nanos: UInt64
        let name: String
    }
    struct Alert: Identifiable {
        let id: Int32
        let name: String
        let percent: Int
        let minutes: Int
        let isNew: Bool
    }
    private struct State {
        var sample: Sample
        var busy: Double = 0
        var notified = false
    }
    private var previous: [Int32: State] = [:]
    private var last: Double?
    mutating func update(at now: Double, samples: @autoclosure () -> [Sample]) -> [Alert]? {
        let dt = now - (last ?? now)
        if last != nil && dt >= 0 && dt < 15 { return nil }
        last = now
        var next: [Int32: State] = [:]
        var alerts: [Alert] = []
        for p in samples() {
            var state = State(sample: p)
            if dt > 0, dt <= 60, let old = previous[p.pid],
               old.sample.started == p.started, p.nanos >= old.sample.nanos {
                let cores = Double(p.nanos - old.sample.nanos) / 1e9 / dt
                if cores >= 0.8 {
                    state.busy = old.busy + dt
                    if state.busy >= 300 {
                        alerts.append(Alert(id: p.pid, name: p.name, percent: Int(cores * 100),
                                            minutes: Int(state.busy / 60), isNew: !old.notified))
                        state.notified = true
                    }
                }
            }
            next[p.pid] = state
        }
        previous = next
        return alerts.sorted { $0.percent > $1.percent }
    }
}
