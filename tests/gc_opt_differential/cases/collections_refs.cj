// Standard collections holding mixed tuples; keys are visited in a fixed order.
import std.collection.*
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

main() {
    var h: UInt64 = 71
    let m = HashMap<Int64, (Node, String)>()
    let l = ArrayList<(Int32, Node)>()
    let q = ArrayDeque<?Node>(2)
    for (i in 0..1500) {
        m[i % 211] = (Node(i), "v${i}")
        l.add((Int32(i), Node(i * 2)))
        q.addFirst(if (i % 4 == 0) { None } else { Node(i) })
        if (i % 7 == 0) { q.addLast(Node(-i)) }
        if (i % 3 == 0) { h = mix(h, (q.removeLast() ?? None)?.v ?? 8) }
        if (i % 100 == 0) { gc() }
        if (l.size > 300) { l.remove(at: i % 200); l.reverse(); for (x in l) { h = mix(h, Int64(x[0]) + x[1].v) }; l.clear() }
    }
    for (i in 0..211) { let (n, s) = m[i]; h = mix(h, n.v * s.size) }
    println(h)
}
