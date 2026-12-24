// expect: no matching prop accessor for call 'v'
class C {
    prop v: Int64 @local! { get() { 1 } }
    func m(): Int64 { v }
}
main(): Int64 { C().m() }
