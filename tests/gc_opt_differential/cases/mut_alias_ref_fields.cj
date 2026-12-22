// A mut receiver aliased by a global and a class field, with allocation between accesses.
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

var shared = S()

struct S {
    var n: Node = Node(1)
    var k: Int64 = 0
    var m: Node = Node(2)
    mut func viaGlobal(d: Int64): Int64 {
        if (d > 0) { return viaGlobal(d - 1) + k }
        n = Node(10)
        shared.n = Node(20)
        churn(50)
        let first = n.v
        k = 3
        shared.k = 4
        gc()
        first * 100 + k * 10 + shared.k
    }
    mut func viaHolder(h: Holder, d: Int64): Int64 {
        if (d > 0) { return viaHolder(h, d - 1) + h.s.k }
        let old = m
        h.s.m = Node(old.v + 1)
        let seen = m.v
        m = old
        gc()
        seen * 1000 + h.s.m.v
    }
    mut func swapFields(h: Holder): Unit {
        let t = n
        n = m
        h.s.m = t
    }
}
class Holder { var s: S = S() }
main() {
    let h = Holder()
    var hash: UInt64 = 7
    for (i in 0..60) {
        hash = mix(hash, shared.viaGlobal(i % 3))
        hash = mix(hash, h.s.viaHolder(h, i % 4))
        h.s.swapFields(h)
        hash = mix(hash, h.s.n.v * 31 + h.s.m.v)
        var local = shared
        hash = mix(hash, local.viaGlobal(2) + shared.n.v)
    }
    println(hash)
}
