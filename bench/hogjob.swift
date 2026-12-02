// A stand-in for heavy work: takes `GB` of memory that can't be compressed, then works through it.
// The amount of work is fixed, so any slowdown comes from memory pressure, not from doing more.
//
// usage: hogjob GB [hold-seconds] [ramp-seconds] [-- child command...]
//   ramp:  take the memory gradually over this many seconds, like a program loading (default: at once)
//   child: then start this command and wait for it, like an agent running a compiler
//   hold:  then stay alive this long, like an agent waiting on a reply
import Darwin
import Foundation
let a = CommandLine.arguments
let split = a.firstIndex(of: "--") ?? a.count
let opts = Array(a[1..<split]), child = Array(a.dropFirst(split + 1))
let gb = Double(opts.first ?? "2") ?? 2
let hold = opts.count > 1 ? Double(opts[1]) ?? 0 : 0
let ramp = opts.count > 2 ? Double(opts[2]) ?? 0 : 0
let bytes = Int(gb * 1_073_741_824)
let start = Date.timeIntervalSinceReferenceDate
let p = UnsafeMutableRawPointer.allocate(byteCount: max(bytes, 16384), alignment: 16384)
let chunk = ramp > 0 ? 4 << 20 : 64 << 20
let pause = ramp > 0 ? ramp / Double(max(1, bytes / chunk)) : 0
var off = 0
while off < bytes {
    arc4random_buf(p + off, min(chunk, bytes - off)); off += chunk
    if pause > 0 { usleep(useconds_t(pause * 1e6)) }
}
if !child.isEmpty {
    var pid: pid_t = 0
    let argv = child.map { strdup($0) } + [nil]
    if posix_spawnp(&pid, child[0], nil, nil, argv, environ) == 0 { var s: Int32 = 0; waitpid(pid, &s, 0) }
}
let words = bytes / 8
let w = p.assumingMemoryBound(to: UInt64.self)
var acc: UInt64 = 0
for pass in 0..<8 {
    var i = 0
    while i < words { acc &+= w[i] &* 2654435761; w[i] = acc ^ UInt64(pass); i += 1 }
}
if hold > 0 { usleep(useconds_t(hold * 1e6)) }
print(String(format: "job done in %.1fs (%llu)", Date.timeIntervalSinceReferenceDate - start, acc & 1))
