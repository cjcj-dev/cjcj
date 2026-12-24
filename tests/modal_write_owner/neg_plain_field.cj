// A local value never reaches a field of an owner without a mode: class, generic and struct fields all reject it.
class P {
    public var n: Int64 = 0
}

class Holder {
    public var p: P = P()
    public func put(q: P @local?): Unit { this.p = q }
}

class Box<T> {
    public var v: T
    public init(v: T) { this.v = v }
}

struct S {
    public var p: P = P()
    public mut func put(q: P @local?): Unit { this.p = q }
}

interface I {
    mut prop p: P
}

func viaInterface(i: I, q: P @local!): Unit { i.p = q }

func viaGeneric(b: Box<P>, q: P @local?): Unit { b.v = q }

func viaInit(q: P @local!): Unit { let _ = Box<P>(q) }

main(): Int64 { 0 }
