interface I { func f(): Int64 }
interface J { func f(this @local?): Int64 }
class C <: I & J {
    public func f(): Int64 { 0 }
    public func f(this @local?): Int64 { 1 }
}
func g<T>(t: T): Int64 where T <: I & J { t.f() }
func h<T>(t: T @local?): Int64 where T <: I & J { t.f() }
main(): Int64 { g(C()) + h(C()) - 1 }
