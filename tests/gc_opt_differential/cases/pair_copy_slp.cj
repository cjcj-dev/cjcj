// Adjacent reference fields copied and swapped in loops: SLP, MemCpyOpt, scalarization.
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

struct Pair { var a: Node; var b: Node; init(a: Node, b: Node) { this.a = a; this.b = b } }
struct Quad { var p: Pair; var q: Pair; init(p: Pair, q: Pair) { this.p = p; this.q = q } }
class Slot { var a: Node; var b: Node; var c: Node; var d: Node
    init(i: Int64) { a = Node(i); b = Node(i + 1); c = Node(i + 2); d = Node(i + 3) } }
func rotate(s: Slot, t: Slot): Unit {
    let a = s.a; let b = s.b; let c = s.c; let d = s.d
    churn(3)
    t.a = b; t.b = a; t.c = d; t.d = c
}
func swapHalves(xs: Array<Quad>): Unit {
    for (i in 0..xs.size) {
        let x = xs[i]
        xs[i] = Quad(x.q, Pair(x.p.b, x.p.a))
    }
}
main() {
    var h: UInt64 = 11
    let xs = Array<Quad>(37, {i => Quad(Pair(Node(i), Node(i * 2)), Pair(Node(i * 3), Node(i * 5)))})
    let ys = Array<Quad>(37, {i => xs[36 - i]})
    let ss = Array<Slot>(9, {i => Slot(i * 10)})
    for (r in 0..120) {
        swapHalves(xs)
        for (i in 0..xs.size) { ys[i] = xs[(i + r) % 37] }
        if (r % 5 == 0) { gc(heavy: r % 2 == 0) }
        for (i in 0..8) { rotate(ss[i], ss[i + 1]) }
        rotate(ss[8], ss[0])
        for (y in ys) { h = mix(mix(h, y.p.a.v + y.p.b.v * 3), y.q.a.v * 7 + y.q.b.v) }
        for (s in ss) { h = mix(h, s.a.v + s.b.v * 3 + s.c.v * 5 + s.d.v * 7) }
    }
    println(h)
}
