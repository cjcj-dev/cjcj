package internal_type_nodes

private class Hidden<T> {}

public func second(value: Object): Bool {
    match (value) {
        case _: Hidden<Int64> => true
        case _ => false
    }
}
