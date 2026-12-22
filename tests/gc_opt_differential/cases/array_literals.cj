// Object, struct and Option array literals whose elements allocate.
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

struct P { let a: Node; let k: Int64; init(k: Int64) { a = Node(k); this.k = k + churn(2) } }
func some(i: Int64): ?Node { if (i % 3 == 0) { None } else { Node(i) } }
func lits(i: Int64): (Array<Node>, Array<P>, Array<?Node>, Array<String>) {
    ([Node(i), Node(i + 1), Node(i + 2), Node(i + 3), Node(i + 4)],
        [P(i), P(i + 7)], [some(i), some(i + 1), None, some(i + 2)], ["a${i}", "b", "c${i * i}"])
}
main() {
    var h: UInt64 = 9
    let keep = Array<(Array<Node>, Array<P>, Array<?Node>, Array<String>)>(8, {i => lits(i)})
    for (r in 0..600) {
        keep[r % 8] = lits(r)
        if (r % 40 == 0) { gc() }
        let (n, p, o, s) = keep[(r + 3) % 8]
        for (x in n) { h = mix(h, x.v) }
        for (x in p) { h = mix(h, x.a.v * x.k) }
        for (x in o) { h = mix(h, x?.v ?? -1) }
        for (x in s) { h = mix(h, x.size) }
    }
    println(h)
}
