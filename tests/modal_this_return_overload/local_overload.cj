// Overloads that differ only in the parameter mode and return `This`, called through a receiver.
open class B {
    public func add(v: Int64): This { print("i"); this }
    public func add(v: String): This { print("p"); this }
    public func add(v: String @local?): This { print("h"); this }
    public func add(v: String @local!): This { print("l"); this }
}

func onClass(): Unit {
    let s: String @local! = "x"
    B().add(1).add(s)
}

func onGeneric<T>(b: T): Unit where T <: B {
    let s: String @local! = "x"
    b.add(1).add(s)
}

func half(s: String @local?): Unit { B().add(s) }

main(): Int64 {
    onClass()
    onGeneric(B())
    half("x")
    B().add("plain")
    println()
    0
}
