// A stand-in for a heavy render: takes `GB` of memory that can't be compressed, then works through it.
// The amount of work is fixed, so any slowdown comes from memory pressure, not from doing more.
import Darwin
import Foundation
let gb = Double(CommandLine.arguments[1]) ?? 2
let bytes = Int(gb * 1_073_741_824)
let start = Date.timeIntervalSinceReferenceDate
let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16384)
var off = 0
while off < bytes { arc4random_buf(p + off, min(64 << 20, bytes - off)); off += 64 << 20 }
let words = bytes / 8
let w = p.assumingMemoryBound(to: UInt64.self)
var acc: UInt64 = 0
for pass in 0..<8 {
    var i = 0
    while i < words { acc &+= w[i] &* 2654435761; w[i] = acc ^ UInt64(pass); i += 1 }
}
print(String(format: "job done in %.1fs (%llu)", Date.timeIntervalSinceReferenceDate - start, acc & 1))
