// Header- and latch-counted loops, unusual strides and bounds, live references across polls.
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

func header(n: Int64, keep: Node): Int64 { var s = 0; for (i in 0..n) { s += i & keep.v }; s }
func latch(n: Int64, keep: Node): Int64 { var s = 0; var i = 0; do { s += i ^ keep.v; i += 3 } while (i < n); s }
func uncond(n: Int64, keep: Node): Int64 {
    var i = 0; var s = 0
    while (true) { if (i >= n) { break }; s += keep.v; i++ }
    s
}
func downward(n: Int64, xs: Array<Node>): Int64 { var s = 0; for (i in n..=0 : -7) { s += xs[i % xs.size].v }; s }
func nested(n: Int64, xs: Array<Node>): Int64 {
    var s = 0
    for (i in 0..n) { for (j in i..n : 2) { s += xs[j % xs.size].v; if (j == 77) { xs[i % xs.size] = Node(j) } } }
    s
}
func narrow(n: UInt8, keep: Node): Int64 { var s = 0; for (i in 0u8..=n) { s += Int64(i) * keep.v }; s }
main() {
    var h: UInt64 = 23
    let xs = Array<Node>(13, {i => Node(i)})
    let worker = spawn { var t = 0; for (i in 0..40) { gc(); t += churn(500) }; t }
    for (n in [0, 1, 2, 1023, 1024, 1025, 300000]) {
        let k = Node(n + 5)
        h = mix(h, header(n, k)); h = mix(h, latch(n, k)); h = mix(h, uncond(n, k)); h = mix(h, downward(n, xs))
    }
    h = mix(h, nested(300, xs))
    h = mix(h, narrow(255, xs[4])); h = mix(h, narrow(0, xs[4]))
    h = mix(h, worker.get())
    println(h)
}
