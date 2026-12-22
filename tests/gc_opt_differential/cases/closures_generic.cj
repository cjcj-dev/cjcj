// Escaping closures over mutable cells, and generics over scalars, structs and references.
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

class Cell<T> { var x: T; init(x: T) { this.x = x } }
struct Two<A, B> { let a: A; let b: B; init(a: A, b: B) { this.a = a; this.b = b } }
func counter(c: Cell<Node>): () -> Int64 { let own = Node(1); { => c.x = Node(c.x.v + own.v); own.v += 1; c.x.v } }
func twice<T>(f: (T) -> T, x: T): T { f(f(x)) }
func swap<A, B>(t: Two<A, B>): Two<B, A> { Two<B, A>(t.b, t.a) }
func fold<T, R>(xs: Array<T>, z: R, f: (R, T) -> R): R { var r = z; for (x in xs) { r = f(r, x) }; r }
main() {
    var h: UInt64 = 43
    let cells = Array<Cell<Node>>(4, {i => Cell<Node>(Node(i))})
    let fs = Array<() -> Int64>(8, {i => counter(cells[i % 4])})
    for (r in 0..200) {
        for (f in fs) { h = mix(h, f() % 100003) }
        for (c in cells) { if (c.x.v > 1000000) { c.x = Node(r) } }
        if (r % 10 == 0) { gc() }
        let n = twice<Node>({x => Node(x.v * 2 + 1)}, Node(r))
        let t = swap(swap(swap(Two<Node, Int32>(n, Int32(r)))))
        h = mix(h, t.b.v + Int64(t.a))
        let s = fold<Node, String>([n, Node(r), n], "", {a, x => a + "${x.v},"})
        h = mix(h, s.size + fold<Cell<Node>, Int64>(cells, 0, {a, c => a ^ c.x.v}))
    }
    println(h)
}
