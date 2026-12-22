// The option made by a local cast needs a region of its own: nothing else here opens one.
open class A {}
class B <: A {}
func cast(a: A @local?): Bool {
    let b: ?B @local? = a as B
    b.isSome()
}
main(): Int64 { if (cast(B()) && !cast(A())) { 0 } else { 1 } }
