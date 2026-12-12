package generic_dependencies

private func oversized<T>(value: T, seed: Int64): Int64 {
    var n = seed
    n += 1
    n += 2
    n += 3
    n += 4
    n += 5
    n += 6
    n += 7
    n += 8
    n += 9
    n += 10
    n += 11
    n += 12
    n += 13
    n += 14
    n += 15
    n += 16
    n
}

public func forwarded<T>(value: T, seed: Int64): Int64 {
    oversized(value, seed)
}

private func leaf<T>(value: T): T { value }
private func middle<T>(value: T): T { leaf(value) }
public func tiny<T>(value: T): T { middle(value) }

private func cycleA<T>(value: T, n: Int64): T {
    if (n == 0) { return value }
    cycleB(value, n - 1)
}

private func cycleB<T>(value: T, n: Int64): T {
    cycleA(value, n)
}

public func cyclic<T>(value: T): T { cycleA(value, 2) }
