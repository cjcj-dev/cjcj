import guarded_library.*

class ExternalOverride <: LocalOperation {
    public override func eval(x: Int64): Int64 { return x - 1 }
}

class ExternalSibling <: Operation {
    public func eval(x: Int64): Int64 { return x * 2 }
}

main(): Int64 {
    if (dispatch(LocalOperation(), 21) != 22) { return 1 }
    if (dispatch(ExternalOverride(), 21) != 20) { return 2 }
    if (dispatch(ExternalSibling(), 21) != 42) { return 3 }
    return 0
}
