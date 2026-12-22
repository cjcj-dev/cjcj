struct S <: Copyable {
    prop v: Int64 @local? { get() { 0 } }
    prop w: Int64 { get() { 0 } }
}
func f(s: S @local!): Int64 { s.v }
main(): Int64 {
    let s = S()
    f(s) + s.v + s.w
}
