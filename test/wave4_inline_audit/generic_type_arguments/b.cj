package generic_type_arguments

private struct Hidden<T> {}

public func second(): Int64 { constant<Hidden<Int64>>() }
