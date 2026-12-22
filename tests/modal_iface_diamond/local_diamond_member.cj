// Local mode: a class, struct, enum and extend listing two unrelated modal defaults settle them with their own member,
// in both non-plain modes and for a parameter mode; an inherited superclass member settles them as plain members do.
interface K {
    func foo(this @local?): Int64 { 1 }
    func foo(this @local!): Int64 { 2 }
    func bar(x: Int64 @local?): Int64 { 3 }
}
interface P {
    func foo(this @local?): Int64 { 4 }
    func foo(this @local!): Int64 { 5 }
    func bar(x: Int64 @local?): Int64 { 6 }
}
class C <: K & P {
    public init() {}
    public exclave init(this @local!) {}
    public func foo(this @local?): Int64 { 10 }
    public func foo(this @local!): Int64 { 11 }
    public func bar(x: Int64 @local?): Int64 { 12 }
}
struct S <: P & K {
    public init() {}
    public exclave init(this @local!) {}
    public func foo(this @local?): Int64 { 20 }
    public func foo(this @local!): Int64 { 21 }
    public func bar(x: Int64 @local?): Int64 { 22 }
}
enum E <: K & P {
    | V
    public func foo(this @local?): Int64 { 30 }
    public func foo(this @local!): Int64 { 31 }
    public func bar(x: Int64 @local?): Int64 { 32 }
}
struct X {
    public init() {}
    public exclave init(this @local!) {}
}
extend X <: P & K {
    public func foo(this @local?): Int64 { 40 }
    public func foo(this @local!): Int64 { 41 }
    public func bar(x: Int64 @local?): Int64 { 42 }
}
open class Base {
    public init() {}
    public exclave init(this @local!) {}
    public open func foo(this @local?): Int64 { 50 }
    public open func foo(this @local!): Int64 { 51 }
    public open func bar(x: Int64 @local?): Int64 { 52 }
}
class Sub <: Base & K & P {
    public init() { super() }
    public exclave init(this @local!) { super() }
}

func unk<T>(x: T @local?): Int64 where T <: K { x.foo() }
func unkS(x: S @local?): Int64 { x.foo() }
func unkE(x: E @local?): Int64 { x.foo() }
func unkX(x: X @local?): Int64 { x.foo() }
func locC(): Int64 {
    let x: C @local! = C() @local!
    x.foo()
}
func locS(): Int64 {
    let x: S @local! = S() @local!
    x.foo()
}
func locX(): Int64 {
    let x: X @local! = X() @local!
    x.foo()
}
func locSub(): Int64 {
    let x: Sub @local! = Sub() @local!
    x.foo()
}
func par<T>(x: T): Int64 where T <: P { x.bar(0) }

main(): Int64 {
    let r = "${unk(C())} ${locC()} ${par(C())} ${unkS(S())} ${locS()} ${par(S())} ${unkE(V)} ${par(V)} " +
        "${unkX(X())} ${locX()} ${par(X())} ${unk(Sub())} ${locSub()} ${par(Sub())}"
    println(r)
    if (r == "10 11 12 20 21 22 30 32 40 41 42 50 51 52") { 0 } else { 4 }
}
