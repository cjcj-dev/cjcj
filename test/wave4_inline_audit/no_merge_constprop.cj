public func probe(seed: Int64): Int64 {
    var take = false
    if (!take) { return seed + 1 }
    return seed - 1
}

main(): Int64 {
    if (probe(3) != 4) { return 1 }
    return 0
}
