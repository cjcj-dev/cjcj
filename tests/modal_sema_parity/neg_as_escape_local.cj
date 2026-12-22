// expect: mismatched types
open class A {}
class B <: A {}
var g: ?B = None
func u(a: A @local?): Unit { g = a as B }
main(): Int64 { u(B()); 0 }
