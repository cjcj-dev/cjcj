// Overlapping forward and backward copies: LoopIdiom must respect memmove direction.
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

func fwd(xs: Array<Node>, d: Int64): Unit { for (i in 0..(xs.size - d)) { xs[i + d] = xs[i] } }
func back(xs: Array<Node>, d: Int64): Unit { for (i in 0..(xs.size - d)) { xs[i] = xs[i + d] } }
func down(xs: Array<Node>, d: Int64): Unit {
    var i = xs.size - 1
    while (i >= d) { xs[i] = xs[i - d]; i-- }
}
func fwdInt(xs: Array<Int64>, d: Int64): Unit { for (i in 0..(xs.size - d)) { xs[i + d] = xs[i] } }
main() {
    var h: UInt64 = 17
    for (r in 0..90) {
        let xs = Array<Node>(60, {i => Node(i * r)})
        let zs = Array<Int64>(60, {i => i})
        let d = r % 5 + 1
        match (r % 3) {
            case 0 => fwd(xs, d)
            case 1 => back(xs, d)
            case _ => down(xs, d)
        }
        fwdInt(zs, d)
        churn(50)
        if (r % 6 == 0) { gc() }
        xs.copyTo(xs, 0, d, 40)
        xs.copyTo(xs, 10, 3, 30)
        let c = xs[5..50].clone()
        for (i in 0..c.size) { h = mix(h, c[i].v + zs[i]) }
    }
    println(h)
}
