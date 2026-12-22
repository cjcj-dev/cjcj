// Nested try/catch/finally with collections in every region.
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

class Mine <: Exception { let n: Node; init(n: Node) { super("mine${n.v}"); this.n = n } }
func risky(i: Int64, n: Node): Int64 {
    if (i % 4 == 0) { throw Mine(n) }
    if (i % 7 == 0) { throw IllegalArgumentException("bad${i}") }
    n.v
}
func layered(i: Int64): Int64 {
    let keep = Node(i)
    var s = 0
    try {
        try { s += risky(i, Node(i * 2)); s += keep.v } finally { gc(); s += keep.v * 3 }
        s += 1000
    } catch (e: Mine) {
        churn(20); s += e.n.v * 5 + e.message.size
    } catch (e: Exception) {
        s -= keep.v + e.message.size
    } finally { s ^= keep.v }
    s
}
func returning(i: Int64): Int64 {
    let keep = Node(i)
    for (j in 0..10) { try { if (j == i % 10) { return keep.v + risky(i, keep) } } catch (e: Mine) { return -e.n.v } finally { churn(5); keep.v += 2 } }
    keep.v
}
func builtin(i: Int64, xs: Array<Node>): Int64 {
    try { return xs[i].v / (i - 3) } catch (e: IndexOutOfBoundsException) { return -1 } catch (e: ArithmeticException) { return -2 }
}
main() {
    var h: UInt64 = 37
    let xs = Array<Node>(9, {i => Node(i * 100)})
    for (i in 0..120) {
        h = mix(h, layered(i))
        h = mix(h, try { returning(i) } catch (e: Exception) { e.message.size })
        h = mix(h, builtin(i % 12, xs))
    }
    println(h)
}
