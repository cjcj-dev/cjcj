// Reversal, splitting and splicing of linked lists while the nodes move.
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

func build(n: Int64): ?Node { var h: ?Node = None; for (i in 0..n) { let x = Node(i); x.next = h; h = x }; h }
func reverse(l: ?Node): ?Node {
    var prev: ?Node = None; var cur = l
    while (let Some(c) <- cur) { let nx = c.next; c.next = prev; prev = c; cur = nx; if (c.v % 64 == 0) { gc() } }
    prev
}
func splice(l: ?Node): ?Node {
    var cur = l
    while (let Some(c) <- cur) {
        let fresh = Node(c.v * 2); fresh.next = c.next; c.next = fresh
        cur = fresh.next
        if (let Some(d) <- cur) { if (d.v % 3 == 0) { fresh.next = d.next; cur = d.next } }
    }
    l
}
main() {
    var h: UInt64 = 67
    for (r in 0..20) {
        var l = splice(reverse(splice(build(50 + r * 3))))
        while (let Some(x) <- l) { h = mix(h, x.v); l = x.next }
    }
    println(h)
}
