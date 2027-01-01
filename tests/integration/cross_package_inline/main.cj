import inlinebase.*

public func simpleProbe(n: Int64): Int64 {
    step(n) + acquire(n).item
}

public func closureProbe(n: Int64): Int64 {
    let multiplier = n + 1
    let mapped = acquire(n).map({value: Int64 => value * multiplier})
    CallbackPair<Int64>(mapped, {value: Int64 => value + n}).total + captured(n)
}

public func dispatchProbe(n: Int64): Int64 {
    let adjust: Adjust = ConcreteAdjust()
    adjust.apply(n)
}

public func iteratorProbe(n: Int64): Int64 {
    var total = 0
    for (value in Countdown(n)) {
        total += value
    }
    total
}

main(): Int64 {
    for (n in 1..5) {
        if (simpleProbe(n) != 2 * n + 7 || closureProbe(n) != 2 * n * (n + 3) ||
            dispatchProbe(n) != n * 3 + 2 || iteratorProbe(n) != n * (n - 1) / 2 || escaping(n)() != n) {
            return 1
        }
    }
    println("inline checks passed")
    return 0
}
