import generic_dependencies.*

public func tinyProbe(n: Int64): Int64 { tiny(n) }

main(): Int64 {
    if (forwarded("consumer", 4) != 140 || tinyProbe(23) != 23 || cyclic(37) != 37) { return 1 }
    return 0
}
