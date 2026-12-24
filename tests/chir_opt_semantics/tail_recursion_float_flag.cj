// Built with --int-overflow wrapping.
func f(n: Int64): Float64 { if (n == 0) { return 1.0 }
 f(n - 1) * 2.0 }
func add(n: Int64, k: Float32): Float32 { if (n == 0) { return 1.0 }
 k + add(n - 1, k) }
main() { println(f(10)); println(add(3, 0.5)) }
