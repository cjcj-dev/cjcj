// expect: mismatched types
class A {}
var g = A()
func u(a: ?A @local?, b: A): Unit { g = a ?? b }
main(): Int64 { u(None, A()); 0 }
