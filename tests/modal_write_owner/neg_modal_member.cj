// A mode cannot be spelled on a field, a type argument or a tuple element.
class P {
    public var n: Int64 = 0
}

class Holder {
    public var p: P @local? = P()
}

class Box<T> {
    public var v: T
    public init(v: T) { this.v = v }
}

func typeArgument(q: P @local?): Unit { let _ = Box<P @local?>(q) }

func tupleElement(q: P @local?): Unit { let _: (P @local?, Int64) = (q, 1) }

main(): Int64 { 0 }
