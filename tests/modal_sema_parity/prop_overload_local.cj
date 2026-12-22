class C {
    prop v: Int64 { get() { 0 } }
    prop v: Int64 @local? { get() { 1 } }
    func own(): Int64 { v }
    func borrowed(this @local?): Int64 { v }
}
func borrowed(c: C @local?): Int64 { c.v }
main(): Int64 {
    let c = C()
    c.v + c.own() + (c.borrowed() - 1) + (borrowed(c) - 1)
}
