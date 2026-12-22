// `mut prop x` and `prop x @local?` are overloads: implementing or overriding one is not checked against the other.
interface I {
    mut prop x: Int64
    prop x: Int64 @local? { get() { 7 } }
}
class C <: I {
    var a: Int64 = 1
    public mut prop x: Int64 { get() { a } set(v) { a = v } }
}
open class B {
    var a: Int64 = 1
    public open mut prop x: Int64 { get() { a } set(v) { a = v } }
    public open prop x: Int64 @local? { get() { 7 } }
}
class D <: B {
    public override mut prop x: Int64 { get() { a + 1 } set(v) { a = v } }
}
func local(i: I @local?): Int64 { i.x }
main() {
    let c = C()
    let d = D()
    c.x = 4
    d.x = 5
    println("${c.x} ${d.x} ${local(c)}")
    0
}
