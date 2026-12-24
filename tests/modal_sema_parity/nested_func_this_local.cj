class C {
    func f(): Int64 { 0 }
    func f(this @local?): Int64 { 1 }
    prop v: Int64 { get() { f() } }
    static func s(): Int64 {
        func n(c: C @local?): Int64 { c.f() }
        n(C()) - 1
    }
    func m(): Int64 {
        func n(): Int64 { f() + this.f() }
        n() + f()
    }
    func k(this @local?): Int64 {
        func n(): Int64 { 1 }
        f() - n()
    }
}
main(): Int64 { C().m() + C().k() + C().v + C.s() }
