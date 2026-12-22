// Stack structs with references initialized by calls and constructors: DSE and allocation removal.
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

struct Big {
    var a: Node; var x: Int64; var b: Node; var y: Int64; var c: ?Node; var t: (Node, Int64)
    init(i: Int64) { a = Node(i); x = churn(5); b = Node(i + 1); y = i; c = None; t = (Node(i + 2), i) }
}
func build(i: Int64): Big { var b = Big(i); if (i % 2 == 0) { b.c = b.a }; b }
func overwrite(i: Int64): Big {
    var b = build(i)
    b = build(i + 1)
    let old = b
    b.a = Node(i + 50)
    b.t = (old.a, old.x)
    b
}
func deadObject(i: Int64): Int64 { let n = Node(i); n.next = Node(i + 1); n.v = 4; if (i < 0) { return n.v }; i }
func partial(i: Int64): Int64 {
    var b = build(i)
    try { b.x = 77; if (i % 5 == 0) { throw Exception("p") }; b.x = 78 } catch (_: Exception) { b.y = b.x + 1 }
    b.x + b.y + b.t[0].v
}
main() {
    var h: UInt64 = 31
    for (i in 0..500) {
        let b = overwrite(i)
        if (i % 25 == 0) { gc() }
        h = mix(h, b.a.v + b.x * 3 + b.b.v * 5 + b.y * 7 + (b.c?.v ?? 1) + b.t[0].v * 11 + b.t[1])
        h = mix(h, deadObject(i) + partial(i))
    }
    println(h)
}
