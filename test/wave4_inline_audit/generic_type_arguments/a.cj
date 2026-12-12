package generic_type_arguments

private struct Hidden<T> {}

func constant<T>(): Int64 { 7 }

public func first(): Int64 { constant<Hidden<Int64>>() }
