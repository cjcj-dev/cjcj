var calls = 0

func observe(value: Int64): Int64 {
    calls++
    return value + calls
}

@OverflowWrapping
func combine(depth: Int64, value: Int64): Int64 {
    if (depth <= 0) { return value + 1 }
    return combine(0, combine(depth - 1, observe(value)))
}

func countBase(depth: Int64): Int64 {
    if (depth <= 0) {
        calls++
        return calls
    }
    return countBase(depth - 1)
}

@OverflowThrowing
func checked(depth: Int64, value: Int64): Int64 {
    if (depth == 0) { return value + 1 }
    return checked(depth - 1, value)
}

open class Operation {
    public open func apply(value: Int64): Int64 { return value }
}

class Increment <: Operation {
    public override func apply(value: Int64): Int64 { return value + 1 }
}

class Decrement <: Operation {
    public override func apply(value: Int64): Int64 { return value - 1 }
}

main(): Int64 {
    if (combine(3, 10) != 20 || calls != 3) { return 1 }
    if (countBase(4) != 4 || calls != 4) { return 2 }
    if (combine(1, Int64.Max - 5) != Int64.Min + 1 || calls != 5) { return 3 }
    try {
        checked(2, Int64.Max)
        return 4
    } catch (_: ArithmeticException) {}

    let operations: Array<Operation> = [Increment(), Operation(), Decrement()]
    // The overrides and the base fallback must each evaluate observe once.
    for (i in 0..operations.size) {
        if (operations[i].apply(observe(10)) != 17) { return 5 }
    }
    if (calls != 8) { return 6 }
    return 0
}
