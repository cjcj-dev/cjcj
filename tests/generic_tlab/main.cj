// Compile this fixture itself with the tested compiler. The SDK's precompiled
// TupleTypeInfo.construct would exercise the SDK compiler's lowering instead.
package std.reflect

import tlab.*
import std.runtime.*
import std.time.*

@Intrinsic
func getObjClass(obj: Any): CPointer<Unit>
@Intrinsic
func newAndInitEnumTupleObject(ti: CPointer<Unit>, args: Array<Any>): Any

struct Wrapper {
    Wrapper(public let ref: Cell<Int64>) {}
}

func stress() {
    let before = getGCCount()
    let t: Any = (Cell<Int64>(0), 0)
    let ti = getObjClass(t)
    let nestedSeed: Any = (Wrapper(Cell<Int64>(0)), 0)
    let nested = getObjClass(nestedSeed)
    for (i in 1..33) {
        let a = Cell<Int64>(i)
        let args: Array<Any> = [0, a, i + 7, 0]
        let pair = newAndInitEnumTupleObject(ti, args[1..3])
        let boxed: Array<Any> = [Wrapper(a), i]
        let record = newAndInitEnumTupleObject(nested, boxed)
        check<Wrapper>(Wrapper(a), i, {v => v.ref.value == i})
        check<Int64>(i, 2045 + i % 3, {v => v == i})
        check<Cell<Int64>>(a, i, {v => v.value == i})
        check<(Int64, Cell<Int64>)>((i, a), i, {v => v[0] == i && v[1].value == i})
        let r = (record as (Wrapper, Int64)).getOrThrow()
        if (r[0].ref.value != i || r[1] != i) { throw Exception("nested tuple") }
        let p = (pair as (Cell<Int64>, Int64)).getOrThrow()
        if (p[0].value != i || p[1] != i + 7) { throw Exception("tuple slice") }
    }
    check<UInt8>(123, 0, {v => v == 123})
    check<UInt8>(123, 16368, {v => v == 123})
    check<UInt16>(123, 8185, {v => v == 123})
    check<Int32>(123, 4091, {v => v == 123})
    if (getGCCount() <= before) { throw Exception("no collection") }
    println("ok")
}

func tuples(count: Int64): Int64 {
    let seed: Any = (0, 0)
    let ti = getObjClass(seed)
    let args: Array<Any> = [42, 43]
    let ring = Array<Any>(256, repeat: seed)
    for (i in 0..count) { ring[i % 256] = newAndInitEnumTupleObject(ti, args) }
    (ring[0] as (Int64, Int64)).getOrThrow()[0]
}

main(args: Array<String>) {
    if (args.isEmpty()) {
        stress()
        return
    }
    let count = 3000000
    let start = MonoTime.now()
    let result = match (args[0]) {
        case "objects" => objects<Int64>(42, count, {v => v == 42}).value
        case "arrays" => arrays<Int64>(42, count, {v => v == 42})[0]
        case "tuples" => tuples(count)
        case _ => throw Exception("unknown benchmark")
    }
    let elapsed = (MonoTime.now() - start).toNanoseconds()
    if (result != 42) { throw Exception("benchmark result") }
    println(elapsed)
}
