// swiftc Sources/HeadroomCore/*.swift scripts/test-attribution.swift -o .build/test-attribution
// HEADROOM_STATE_DIR=$(mktemp -d) .build/test-attribution
import Foundation

@main struct AttributionChecks {
    static func main() {
        precondition(!Governor.isRealApp)
        let chain = "head -c 1 input && python3 worker.py"
        let names = ["head", "python worker.py"]
        for command in [chain, "sh -c '\(chain)'", "bash -lc '\(chain)'", "headroom run -- '\(chain)'",
                        "head $(python3 worker.py)", "head \"$(python3 worker.py)\"", "head `python3 worker.py`",
                        "head >$(python3 worker.py)", "head -c 1 input; python3 worker.py"] {
            precondition(Runner.programs(command) == names, command)
        }
        precondition(Runner.programs("head '$(python3 worker.py)'") == ["head"])
        precondition(Runner.programs("head 'a && b' 2>&1") == ["head"])
        precondition(Runner.programs("head -c 1 input >file") == ["head"])
        precondition(Runner.signature("JOBS=$(sysctl -n hw.ncpu) make") == "make")
        precondition(Runner.groupName(["head"]) == nil)
        let group = Runner.groupName(names)!
        precondition(group != Runner.groupName(names.reversed()))
        precondition(group != Runner.groupName(["head", "head"]))
        let long = String(repeating: "w", count: 90)
        precondition(Governor.isJobName(Runner.groupName([long, "A"])!))
        precondition(Runner.groupName([long, "A"]) != Runner.groupName([long, "B"]))
        let code = "head input && python3 -c 'print(123456789)'"
        let inline = Runner.groupName(Runner.programs(code))!
        precondition(!inline.contains("123456789"))
        let r = Runner(commands: [chain, "head -c 1 input", code], maxParallel: nil, label: nil, say: { _ in })
        precondition(r.signatures == [group, "head", inline])
        r.profiles.record(group, peak: 1 << 30, cores: nil, seconds: 1)
        precondition(r.budget("head") == nil)
        precondition(r.budget(group) == 1 << 30)
        r.profiles.record("python worker.py", peak: 3 << 30, cores: nil, seconds: 1)
        precondition(r.budget(group) == 3 << 30)
        r.profiles.record("head", peak: 4 << 30, cores: nil, seconds: 1)
        precondition(r.budget(group) == 4 << 30 && r.budget("head") == 4 << 30)
        precondition(r.budget(inline) == 4 << 30)
        print("Group identity, quoting, private arguments and component floors passed")
    }
}
