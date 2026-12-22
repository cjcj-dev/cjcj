open class A {
    func f(this @local?): Int64 { 1 }
    func f(): Int64 { 0 }
}
class B <: A {}
func is_(a: A @local?): Int64 { if (a is B) { 0 } else { 1 } }
func as_(a: A @local?): Int64 {
    let b: ?B @local? = a as B
    if (b.isSome()) { 0 } else { 1 }
}
func same(a: ?A @local?, b: A @local?): Int64 {
    let c: A @local? = a ?? b
    c.f() - 1
}
func joined(a: ?A @local!, b: A): Int64 { (a ?? b).f() - 1 }
func plain(a: ?A, b: A): Int64 { (a ?? b).f() }
main(): Int64 { is_(B()) + as_(B()) + same(None, A()) + joined(None, A()) + plain(None, A()) }
