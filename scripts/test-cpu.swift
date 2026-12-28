import Foundation

@main struct Check {
    static func main() {
        var watch = CPUWatch()
        func sample(_ t: Int, _ cpu: Int, start: Int = 0) -> [CPUWatch.Alert]? {
            watch.update(at: Double(t), samples: [.init(pid: 7, started: Date(timeIntervalSince1970: Double(start)),
                nanos: UInt64(cpu) * 1_000_000_000, name: "Claude")])
        }
        for t in stride(from: 0, to: 300, by: 20) { precondition(sample(t,t)!.isEmpty) }
        precondition(sample(300,300)!.first?.isNew == true)
        precondition(sample(302,302) == nil)
        precondition(sample(320,320)!.first?.isNew == false)
        precondition(sample(340,320)!.isEmpty)
        for t in stride(from: 360, to: 640, by: 20) { precondition(sample(t,t)!.isEmpty) }
        precondition(sample(640,640,start: 1)!.isEmpty)
        precondition(sample(1040,1040,start: 1)!.isEmpty)
        precondition(sample(1060,1,start: 1)!.isEmpty)
        precondition(watch.update(at: 1080, samples: [])!.isEmpty)
        print("CPU checks passed")
    }
}
