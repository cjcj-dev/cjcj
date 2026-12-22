// Class and interface dispatch, including struct boxing, with allocating overrides.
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

interface Shape { func area(k: Node): Int64; func grow(): Shape }
abstract class Base <: Shape {
    let n: Node
    init(n: Node) { this.n = n }
    public open func area(k: Node): Int64 { n.v + k.v }
    public func grow(): Shape
}
class Sq <: Base { init(n: Node) { super(n) }
    public override func area(k: Node): Int64 { let t = Node(k.v); churn(3); t.v * n.v }
    public func grow(): Shape { Rc(n, Node(n.v + 1)) } }
class Rc <: Base { let m: Node; init(n: Node, m: Node) { super(n); this.m = m }
    public func grow(): Shape { Dot(m.v % 97, n) } }
struct Dot <: Shape { let k: Int64; let n: Node; init(k: Int64, n: Node) { this.k = k; this.n = n }
    public func area(q: Node): Int64 { k - q.v + n.v }
    public func grow(): Shape { Sq(Node(k + 1)) } }
main() {
    var h: UInt64 = 47
    let xs = Array<Shape>(20, {i => if (i % 2 == 0) { Sq(Node(i)) } else { Dot(i, Node(i * 2)) }})
    for (r in 0..200) {
        let k = Node(r)
        for (i in 0..20) {
            h = mix(h, xs[i].area(k))
            xs[i] = xs[i].grow()
            match (xs[i]) { case d: Dot => h = mix(h, d.k) case b: Base => h = mix(h, b.n.v) case _ => () }
        }
        if (r % 10 == 0) { gc() }
    }
    println(h)
}
