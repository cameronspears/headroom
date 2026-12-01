// A CPU-heavy job with little memory: `threads` threads each do a fixed amount of arithmetic.
// Used to measure which batch size finishes a batch fastest.
import Foundation
let threads = Int(CommandLine.arguments.dropFirst().first ?? "4") ?? 4
let work = Int(CommandLine.arguments.dropFirst(2).first ?? "400000000") ?? 400_000_000
DispatchQueue.concurrentPerform(iterations: threads) { t in
    var x: UInt64 = UInt64(t) &+ 88172645463325252
    for _ in 0..<(work / threads) { x ^= x << 13; x ^= x >> 7; x ^= x << 17 }
    if x == 42 { print(x) }
}
