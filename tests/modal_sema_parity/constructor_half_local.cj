// Neither receiver matches @local? exactly. The B parameter decides.
open class A {}
class B <: A {}
class C {
    demode let tag: Int64
    init(x: A) { tag = 1 }
    exclave init(this @local!, x: B) { tag = 0 }
}
main(): Int64 {
    let c: C @local? = C(B())
    c.tag
}
