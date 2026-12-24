// expect: mismatched types
class A { var x = 4 }
func two(a: A @local?, b!: () -> Int64 = { => a.x }): Int64 { b() }
main() {}
