// expect: captured this @local?
class C {
    func f(): Int64 { 0 }
    func f(this @local?): Int64 { 1 }
    func m(this @local?): Int64 {
        func n(): Int64 { f() }
        n()
    }
}
main(): Int64 { C().m() }
