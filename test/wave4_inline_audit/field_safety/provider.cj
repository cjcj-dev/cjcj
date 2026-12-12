package field_safety

foreign func abs(value: Int32): Int32

public class ForeignField {
    public let value: Int32 = unsafe { abs(-7) }
    public init() {}
}

private func tick(n: Int64): Int64 { n + 1 }

public class BudgetField {
    public let first = tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(0))))))))))))
    public let second = tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(tick(1))))))))))))
    public init() {}
}

public class SmallField {
    public let value = tick(17)
    public init() {}
}
