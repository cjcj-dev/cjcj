@JSExport
public func add(a: Int64, b: Int64): Int64 {
    return a + b
}

@JSExport
public func scale(value: Float64, factor: Float64): Float64 {
    return value * factor
}

@JSExport
public class Counter {
    private var value: Int32
    public init(start: Int32) {
        value = start
    }
    public func increment(by: Int32): Int32 {
        value += by
        return value
    }
    public func current(): Int32 {
        return value
    }
}

main(): Int64 {
    let c = Counter(40)
    println("counter=${c.increment(2)}")
    println("add=${add(20, 22)}")
    return 0
}
