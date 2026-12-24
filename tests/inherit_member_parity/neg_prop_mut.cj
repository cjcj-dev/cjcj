// The overload with the same mode is still compared.
interface I {
    prop x: Int64
    prop x: Int64 @local? { get() { 7 } }
}
class C <: I {
    var a: Int64 = 1
    public mut prop x: Int64 { get() { a } set(v) { a = v } }
}
main() { 0 }
