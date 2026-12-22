// Built with --int-overflow wrapping.
class T { let k = 2
 func p(b: Int64, n: Int64): Int64 { if (n == 0) { return 1 }
  b * p(b + k, n - 1) } }
func sum(n: Int64, k: Int64): Int64 { if (n == 0) { return k }
 n + sum(n - 1, k + n) }
main() { println(T().p(1, 4)); println(sum(1000, 3)) }
