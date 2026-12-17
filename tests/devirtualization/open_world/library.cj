package guarded_library

public interface Operation {
    func eval(x: Int64): Int64
}

public open class LocalOperation <: Operation {
    public open func eval(x: Int64): Int64 { return x + 1 }
}

public func dispatch(op: Operation, x: Int64): Int64 { return op.eval(x) }
