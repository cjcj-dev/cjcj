// Repeat, initializer and in-place fills of arrays of references and mixed structs.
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

struct Mix { var i: Int32; var n: Node; var o: ?Node; init(i: Int32, n: Node, o: ?Node) { this.i = i; this.n = n; this.o = o } }
func fill(xs: Array<Mix>, m: Mix): Unit { for (i in 0..xs.size) { xs[i] = m } }
func fillRef(xs: Array<Node>, n: Node): Unit { for (i in 0..xs.size) { xs[i] = n } }
main() {
    var h: UInt64 = 13
    for (r in 0..100) {
        let n = Node(r)
        let xs = Array<Mix>(r % 50 + 1, repeat: Mix(Int32(r), n, None))
        let ys = Array<Node>(r % 70 + 1, repeat: n)
        churn(100)
        n.v += 1
        fill(xs[0..(xs.size / 2)], Mix(-1, Node(r * 2), n))
        fillRef(ys[(ys.size / 3)..], Node(r * 3))
        if (r % 5 == 0) { gc() }
        for (x in xs) { h = mix(h, Int64(x.i) + x.n.v + (x.o?.v ?? 17)) }
        for (y in ys) { h = mix(h, y.v) }
        let z = Array<Int64>(r + 1, repeat: 0)
        for (i in 0..z.size) { z[i] = -1 }
        h = mix(h, z[r] + z[0])
    }
    println(h)
}
