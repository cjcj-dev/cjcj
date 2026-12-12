package generic_nominals

private struct Helper<T> {
    static func get(value: T): T { value }
}

public func second(value: Int64): Int64 {
    Helper<Int64>.get(value) + 1
}
