// expect: no matching prop accessor for call 'v'
class C {
    prop v: Int64 @local! { get() { 1 } }
}
main(): Int64 { C().v }
