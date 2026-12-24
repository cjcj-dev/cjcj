class C {
    func f(): Int64 { 0 }
    func f(this @local?): Int64 { 1 }
}
func ap<T>(c: C, g: (C) -> T): T { g(c) }
func apBorrowed<T>(c: C, g: (C @local?) -> T): T { g(c) }
main(): Int64 {
    let g = { c: C => c.f() }
    ap(C(), { c => c.f() }) + g(C()) + (apBorrowed(C(), { c => c.f() }) - 1)
}
