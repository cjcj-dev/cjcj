// Two array views share storage while a mut method writes through both.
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

struct Win {
    var data: Array<Node>
    var pos: Int64 = 0
    init(data: Array<Node>) { this.data = data }
    mut func push(other: Array<Node>, v: Int64): Int64 {
        data[pos] = Node(v)
        let before = other[pos].v
        other[pos] = Node(v + 1)
        let after = data[pos].v
        pos = (pos + 1) % data.size
        if (v % 16 == 0) { gc() }
        before * 3 + after
    }
}
func work(a: Array<Node>, b: Array<Node>): UInt64 {
    var h: UInt64 = 1
    for (i in 1..a.size) {
        a[i] = b[i - 1]
        b[i].v += a[i].v
        h = mix(h, a[i].v)
    }
    h
}
main() {
    let base = Array<Node>(24, {i => Node(i)})
    var w = Win(base[4..20])
    let other = base[4..20]
    var h: UInt64 = 3
    for (i in 0..400) { h = mix(h, w.push(other, i)) }
    for (r in 0..20) { h = mix(h, Int64(work(base[0..16], base[1..17]) & 0xffff)); churn(200) }
    for (n in base) { h = mix(h, n.v & 0xffffffff) }
    println(h)
}
