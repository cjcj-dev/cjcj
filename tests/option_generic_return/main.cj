import std.reflect.TypeInfo
import std.runtime.*

public interface Reader<T> {
    func read(): Option<T>
}

class Cell<T> <: Reader<T> {
    Cell(public var value: Option<T>) {}
    public func read(): Option<T> { value }
}

class Empty<T> <: Reader<T> {
    public func read(): Option<T> { None<T> }
}

// Keep a snapshot live across mutation and collection. The indirect call
// needs one dynamic result box, even when T has no static layout.
public func snapshot<T>(source: Reader<T>, reset: () -> Unit): Option<T> {
    let saved = source.read()
    reset()
    gc(heavy: true)
    return saved
}

interface Number {
    func number(): Int64
}

class Node <: Number {
    Node(let n: Int64) {}
    public func number(): Int64 { n }
}

struct Record {
    Record(let node: Node, let n: Int64) {}
}

func identity<T>(x: T): T { x }

// A bare generic return uses a different slot from an Option<T> return.
func roundTrip<T>(x: Option<T>): Option<T> {
    identity<Option<T>>(x)
}

func check<T>(value: Option<T>, present: Bool, valid: (T) -> Bool) {
    let cell = Cell<T>(value)
    let reader: Reader<T> = if (present) { cell } else { Empty<T>() }
    let saved = snapshot<T>(reader, { => cell.value = None<T> })
    if (cell.value.isSome() || saved.isSome() != present) { throw Exception("tag") }
    if (let Some(v) <- saved) {
        if (!valid(v)) { throw Exception("payload") }
    }
    let boxed: Any = saved
    if (TypeInfo.of(boxed) != TypeInfo.of<Option<T>>()) { throw Exception("TypeInfo") }
}

main() {
    let before = getGCCount()
    let node: Option<Node> = roundTrip<Node>(Some(Node(9)))
    let number: Option<Number> = roundTrip<Number>(Some<Number>(Node(10)))
    let nested: Option<Option<Node>> = roundTrip<Option<Node>>(Some(None<Node>))
    let absent: Option<Option<Number>> = roundTrip<Option<Number>>(None)
    gc(heavy: true)
    if (node.getOrThrow().number() != 9 || number.getOrThrow().number() != 10 ||
        nested.getOrThrow().isSome() || absent.isSome()) {
        throw Exception("concrete result")
    }
    check<Node>(Some(Node(11)), true, { v => v.number() == 11 })
    check<Number>(Some<Number>(Node(12)), true, { v => v.number() == 12 })
    check<Node>(None, false, { _ => false })
    check<Number>(None, false, { _ => false })
    check<Option<Node>>(None, false, { _ => false })
    check<Option<Node>>(Some(None<Node>), true, { v => v.isNone() })
    check<Option<Node>>(Some(Some(Node(13))), true, { v => v.getOrThrow().number() == 13 })
    check<Option<Number>>(None, false, { _ => false })
    check<Option<Number>>(Some(None<Number>), true, { v => v.isNone() })
    check<Option<Number>>(Some(Some<Number>(Node(14))), true, { v => v.getOrThrow().number() == 14 })
    check<Any>(Some<Any>(Node(15)), true, { v => (v as Node).getOrThrow().number() == 15 })
    check<Any>(Some<Any>(None<Node>), true, { v => (v as Option<Node>).getOrThrow().isNone() })
    check<Record>(Some(Record(Node(16), 17)), true, { v => v.node.number() == 16 && v.n == 17 })
    check<UInt16>(Some<UInt16>(65535), true, { v => v == 65535 })
    if (getGCCount() <= before) { throw Exception("no collection") }
    println("ok")
}
