// References merged by PHIs on normal and exceptional edges, with debug locals.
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

func pick(i: Int64, a: Node, b: Node): Node { if (i % 5 == 0) { throw Exception("x") }; if (i % 2 == 0) { a } else { b } }
func merge(i: Int64): Int64 {
    var a = Node(i)
    var b = Node(i + 1)
    var cur = a
    var n = 0
    while (n < 6) {
        let before = cur
        try {
            cur = pick(i + n, a, b)
            let inner = Node(cur.v + n)
            a = inner
        } catch (_: Exception) {
            let t = a
            a = b
            b = t
            cur = before
        }
        if (n == 3) { gc() }
        let after = cur.v + a.v * 3 + b.v * 5
        cur.v = after % 1000
        n++
    }
    cur.v + a.v + b.v
}
func value(i: Int64): Node { let r = try { pick(i, Node(i), Node(-i)) } catch (_: Exception) { Node(42) }; churn(3); r }
main() {
    var h: UInt64 = 41
    for (i in 0..120) { h = mix(h, merge(i)); h = mix(h, value(i).v) }
    println(h)
}
