// Loops leaving through break, continue, return and throw while allocating.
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

func find(xs: Array<Node>, k: Int64): ?Node {
    for (x in xs) { let t = Node(x.v); if (t.v == k) { return x }; if (t.v % 50 == 49) { gc() } }
    None
}
func skip(n: Int64): Node {
    var best = Node(-1)
    var i = 0
    while (i < n) {
        i++
        if (i % 3 == 0) { continue }
        let c = Node(i * 7 % 101)
        if (c.v > best.v) { best = c }
        if (best.v == 100) { break }
    }
    best
}
func outer(n: Int64): Int64 {
    var s = 0
    for (i in 0..n) {
        let keep = Node(i)
        for (j in 0..n) { if (j > i) { break }; s += Node(j).v * keep.v; if (s > 90000) { return s } }
        s ^= keep.v
    }
    s
}
main() {
    var h: UInt64 = 29
    let xs = Array<Node>(120, {i => Node(i)})
    for (i in 0..60) {
        h = mix(h, find(xs, i)?.v ?? -9)
        h = mix(h, skip(i))
        h = mix(h, outer(i % 60))
    }
    println(h)
}
func mix(h: UInt64, n: Node): UInt64 { mix(h, n.v) }
