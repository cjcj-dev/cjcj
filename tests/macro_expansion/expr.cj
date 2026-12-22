package sample
import check.*

public func example(): Int64 {
    let x = @CheckExpr(Array<Byte>(3, {_ => 1u8}) @ local!)
    return x.size
}
