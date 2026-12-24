// expect: mismatched types
class B {}
class A { var b = B() }
func t(a: ?A @local?): ?B { a?.b }
main() {}
