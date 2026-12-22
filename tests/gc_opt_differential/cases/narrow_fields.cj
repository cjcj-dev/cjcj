// Adjacent narrow fields next to references: store merging must not touch neighbours.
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

struct Rec { var a: Int8 = 1; var b: UInt8 = 2; var c: Int16 = 3; var d: Int32 = 4; var n: Node = Node(5); var e: Bool = true; var f: Float64 = 0.5; var m: Node = Node(6) }
class Own { var r: Rec = Rec(); var s: Rec = Rec() }
@OverflowWrapping
func touch(o: Own, i: Int64): Unit {
    o.r.a = Int8(i); o.r.b = UInt8(i + 1); o.r.c = Int16(i * 300); o.r.d = Int32(i * 70000)
    o.s = o.r
    o.s.n = Node(i); o.s.e = i % 2 == 0; o.s.f = Float64(i % 64) * 0.25
    churn(5)
    o.r.m = o.s.n; o.r.c = o.s.c + 1
}
func sum(r: Rec): Int64 { Int64(r.a) + Int64(r.b) * 3 + Int64(r.c) * 5 + Int64(r.d) * 7 + r.n.v * 11 + (if (r.e) { 13 } else { 0 }) + Int64(r.f * 4.0) + r.m.v * 17 }
main() {
    var h: UInt64 = 73
    let os = Array<Own>(16, {_ => Own()})
    for (i in 0..2000) {
        let o = os[i % 16]
        touch(o, i)
        if (i % 100 == 0) { gc() }
        h = mix(h, sum(o.r)); h = mix(h, sum(o.s)); os[(i + 5) % 16].r = o.s
    }
    println(h)
}
