// Copyable receivers admit either mode. The B parameter wins even for an @local! target.
open class A {}
class B <: A {}
struct S <: Copyable {
    demode let tag: Int64
    init(x: B) { tag = 0 }
    exclave init(this @local!, x: A) { tag = 1 }
}
main(): Int64 {
    let full: S @local! = S(B())
    let half: S @local? = S(B())
    let explicit = S(B()) @local!
    let borrowed = S(B()) @local?
    full.tag + half.tag + explicit.tag + borrowed.tag
}
