package layout_fixture

public class Counter {
    public let value: Int64

    public init(value: Int64) {
        this.value = value
    }
}

private func increment(value: Int64): Int64 {
    value + 1
}

private func sharedHelper(value: Int64): Int64 {
    increment(value)
}

private func initOnly(value: Int64): Int64 {
    sharedHelper(value) * 2
}

public let initialCounter = Counter(initOnly(7))

public func nextCounter(value: Int64): Counter {
    Counter(sharedHelper(value))
}
