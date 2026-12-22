// Tuples mixing scalars of several widths with references.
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

func make(i: Int64): (Int8, Node, Int32, Node, Bool) {
    (Int8(i % 100), Node(i), Int32(i * 3), Node(i + 1), i % 3 == 0)
}
func flip(t: (Int8, Node, Int32, Node, Bool)): (Int8, Node, Int32, Node, Bool) { (t[0], t[3], t[2], t[1], !t[4]) }
func sum(t: (Int8, Node, Int32, Node, Bool)): Int64 {
    Int64(t[0]) + t[1].v * 3 + Int64(t[2]) * 5 + t[3].v * 7 + (if (t[4]) { 1 } else { 0 })
}
main() {
    var h: UInt64 = 5
    let xs = Array<(Int8, Node, Int32, Node, Bool)>(64, {i => make(i)})
    for (r in 0..80) {
        for (i in 0..64) { xs[i] = flip(xs[63 - i]) }
        xs[r % 64] = make(r)
        if (r % 4 == 1) { gc() }
        churn(100)
        var acc = make(0)
        for (x in xs) { acc = if (x[4]) { x } else { flip(acc) }; h = mix(h, sum(acc)) }
    }
    println(h)
}
