package internal_type_nodes

private class Hidden<T> {}

public func first(value: Object): Bool { value is Hidden<Int64> }
