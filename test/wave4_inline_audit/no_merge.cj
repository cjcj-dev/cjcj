public func applyTwice(f: (Int64) -> Int64, value: Int64): Int64 {
    f(value) + f(value + 1)
}

public func probe(n: Int64): Int64 {
    if (n < 0) { return 0 }
    applyTwice({ value: Int64 =>
        if (value >= 0) { value + n } else { 0 }
    }, n)
}

main(): Int64 {
    if (probe(3) != 13) { return 1 }
    return 0
}
