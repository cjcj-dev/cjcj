// expect: no matching prop accessor for call 'v'
struct S <: Copyable {
    prop v: Int64 { get() { 0 } }
}
func f(s: S @local!): Int64 { s.v }
main(): Int64 { f(S()) }
