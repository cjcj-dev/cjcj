// Concurrent allocation and collection; results are joined in a fixed order.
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

class Box { var p: (Node, Node); init(i: Int64) { p = (Node(i), Node(i + 1)) } }
func task(id: Int64): UInt64 {
    var h = UInt64(id)
    let xs = Array<Box>(32, {i => Box(i * id)})
    for (r in 0..250) {
        let i = r % 32
        let (a, b) = xs[i].p
        xs[i].p = (b, Node(a.v + r))
        h = mix(h, xs[(i * 5) % 32].p[0].v)
        if (r % 50 == id) { gc() }
        churn(40)
    }
    for (x in xs) { h = mix(h, x.p[0].v * 3 + x.p[1].v) }
    h
}
main() {
    var h: UInt64 = 59
    for (r in 0..3) {
        let fs = Array<Future<UInt64>>(4, {i => spawn { task(i + r) }})
        for (f in fs) { let x = f.get(); println(x); h = mix(h, Int64(x & 0xffffffff)) }
    }
    println(h)
}
