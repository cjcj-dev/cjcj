class C {
    func f(a: Int64): Int64 { 1 }
    func f(a: Int64, b: Int64): Int64 { 0 }
    func f(a: Int64, b: Int64, c: C @local?): Int64 { 2 }
}
main(): Int64 { C().f(1, 2) + (C().f(1) - 1) + (C().f(1, 2, C()) - 2) }
