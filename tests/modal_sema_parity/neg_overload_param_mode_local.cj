// expect: ambiguous match for function call 'g'
class A {}
func g(a: A, b: A @local?): Int64 { 1 }
func g(a: A @local?, b: A): Int64 { 2 }
main(): Int64 { g(A(), A()) }
