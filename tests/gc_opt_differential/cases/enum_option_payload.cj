// Enums and nested Options carrying references, rewritten in place.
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

enum Tree { | Leaf | Fork(Tree, Node, Tree) }
enum Msg { | Empty | One(Node) | Two(Int32, Node) | Txt(String, ?Node) }
func insert(t: Tree, v: Int64): Tree {
    match (t) {
        case Leaf => Fork(Leaf, Node(v), Leaf)
        case Fork(l, n, r) => if (v < n.v) { Fork(insert(l, v), n, r) } else if (v > n.v) { Fork(l, n, insert(r, v)) } else { t }
    }
}
func sum(t: Tree): Int64 { match (t) { case Leaf => 1 case Fork(l, n, r) => (sum(l) * 3 + n.v * 5 + sum(r) * 7) % 1000003 } }
func msg(i: Int64): Msg { match (i % 4) { case 0 => Empty case 1 => One(Node(i)) case 2 => Two(Int32(i), Node(i * 2)) case _ => Txt("t${i}", if (i % 8 == 3) { None } else { Node(i) }) } }
func value(m: Msg): Int64 { match (m) { case Empty => 0 case One(n) => n.v case Two(k, n) => Int64(k) * n.v case Txt(s, o) => s.size + (o?.v ?? -3) } }
func nested(i: Int64): ??Node { if (i % 3 == 0) { None } else if (i % 3 == 1) { Some(None) } else { Some(Some(Node(i))) } }
main() {
    var h: UInt64 = 53
    var t = Leaf
    let ms = Array<Msg>(32, repeat: Empty)
    var seed = 12345
    for (i in 0..1200) {
        seed = (seed * 1103 + 12345) % 65521
        t = insert(t, seed)
        ms[i % 32] = msg(i)
        if (i % 60 == 0) { gc(); h = mix(h, sum(t)) }
        h = mix(h, value(ms[(i * 7) % 32]))
        h = mix(h, match (nested(i)) { case None => 1 case Some(None) => 2 case Some(Some(n)) => n.v })
    }
    println(h)
}
