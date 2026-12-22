// String slicing, interpolation and concatenation under collection.
import std.runtime.*

@OverflowWrapping
func mix(h: UInt64, v: Int64): UInt64 { (h ^ UInt64(v)) * 1099511628211 }

class Node {
    var v: Int64
    var next: ?Node = None
    init(v: Int64) { this.v = v }
}

func churn(n: Int64): Int64 {
    var last = Node(0)
    for (i in 0..n) { last = Node(i) }
    last.v
}

func rep(s: String, n: Int64): String { var r = ""; for (_ in 0..n) { r = r + s }; r }
main() {
    var h: UInt64 = 61
    let keep = Array<(String, Int64, String)>(10, repeat: ("", 0, ""))
    for (i in 0..500) {
        let s = "k${i}-${i * i}"
        keep[i % 10] = (s, i, rep(s[1..s.size], i % 5))
        if (i % 50 == 0) { gc() }
        let (a, n, b) = keep[(i * 3) % 10]
        for (c in a) { h = mix(h, Int64(c)) }
        for (c in b) { h = mix(h, Int64(c) + n) }
        h = mix(h, if (a < b) { 1 } else if (a == b) { 2 } else { 3 })
    }
    println(h)
    println(keep[4][2])
}
