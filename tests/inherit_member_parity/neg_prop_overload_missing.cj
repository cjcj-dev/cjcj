// The plain property does not implement the abstract `@local?` one.
interface I {
    mut prop x: Int64
    prop x: Int64 @local?
}
class C <: I {
    var a: Int64 = 1
    public mut prop x: Int64 { get() { a } set(v) { a = v } }
}
main() { 0 }
