// Stores whose barrier depends on the mode of the owner. A heap reference written into a region slot must be
// registered as a root, so every value is read back after a collection.
import std.runtime.GC

class P {
    public var n: Int64
    public init(n: Int64) { this.n = n }
}

struct Slot {
    public var p: P
    public init(p: P) { this.p = p }
}

class Holder {
    public demode var direct: P
    public demode var inlined: Slot
    public exclave init(this @local!, p: P) {
        this.direct = p
        this.inlined = Slot(p)
    }
    public func set(this @local!, a: P, b: P): Unit {
        this.direct = a
        this.inlined.p = b
    }
}

class HeapHolder {
    public var p: P
    public var slot: Slot
    public init(p: P) {
        this.p = p
        this.slot = Slot(p)
    }
}

func churn(): Unit {
    var sink = Array<P>(4096, { i => P(i) })
    for (i in 0..64) { sink = Array<P>(4096, { j => P(i + j) }) }
    GC(heavy: true)
    if (sink.size != 4096) { println("unreachable") }
}

func region(): Int64 {
    let h = Holder(P(0)) @local!
    var bad = 0
    for (i in 1..=4) {
        h.set(P(i), P(i * 100))
        churn()
        if (h.direct.n != i || h.inlined.p.n != i * 100) { bad++ }
    }
    return bad
}

func heap(): Int64 {
    let h = HeapHolder(P(0))
    var bad = 0
    for (i in 1..=4) {
        h.p = P(i)
        h.slot.p = P(i * 100)
        churn()
        if (h.p.n != i || h.slot.p.n != i * 100) { bad++ }
    }
    return bad
}

main(): Int64 {
    println("region=${region()} heap=${heap()}")
    return 0
}
