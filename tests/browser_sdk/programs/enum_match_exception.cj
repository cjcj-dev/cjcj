enum Expr {
    | Num(Int64)
    | Add(Expr, Expr)
    | Mul(Expr, Expr)
}

func eval(e: Expr): Int64 {
    match (e) {
        case Num(n) => n
        case Add(a, b) => eval(a) + eval(b)
        case Mul(a, b) => eval(a) * eval(b)
    }
}

func divide(a: Int64, b: Int64): Int64 {
    if (b == 0) { throw IllegalArgumentException("div by zero") }
    return a / b
}

main() {
    println("eval=${eval(Add(Num(2), Mul(Num(3), Num(4))))}")
    try {
        divide(1, 0)
    } catch (e: IllegalArgumentException) {
        println("caught: ${e.message}")
    } finally {
        println("finally")
    }
    let o: ?Int64 = Some(5)
    let n: ?Int64 = None
    println("opt=${o ?? 0} none=${n ?? -1}")
}
