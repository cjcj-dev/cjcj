// A generic ring buffer growing while its elements are relocated.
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

class Ring<T> {
    var buf: Array<?T>
    var head: Int64 = 0
    var len: Int64 = 0
    init(cap: Int64) { buf = Array<?T>(cap, repeat: None) }
    func push(x: T): Unit {
        if (len == buf.size) {
            let next = Array<?T>(buf.size * 2, repeat: None)
            for (i in 0..len) { next[i] = buf[(head + i) % buf.size] }
            buf = next
            head = 0
        }
        buf[(head + len) % buf.size] = x
        len++
    }
    func pop(): ?T {
        if (len == 0) { return None }
        let x = buf[head]
        buf[head] = None
        head = (head + 1) % buf.size
        len--
        x
    }
}
main() {
    var h: UInt64 = 19
    for (r in 0..12) {
        let a = Ring<Node>(2)
        let b = Ring<(Int64, Node, String)>(3)
        for (i in 0..700) {
            a.push(Node(i))
            b.push((i, Node(-i), "s${i % 10}"))
            if (i % 3 == 0) {
                h = mix(h, a.pop()?.v ?? 5)
                match (b.pop()) { case Some((x, n, s)) => h = mix(h, x * n.v + s.size) case None => h = mix(h, 1) }
            }
            if (i % 100 == 99) { gc() }
        }
        while (let Some(n) <- a.pop()) { h = mix(h, n.v) }
    }
    println(h)
}
