// @OverflowWrapping also marks float arithmetic, which must stay recursive: it is not associative.
@OverflowWrapping
func f(n: Int64): Float64 { if (n == 0) { return 1.0 }
 f(n - 1) * 2.0 }
@OverflowWrapping
func add(n: Int64, k: Float64): Float64 { if (n == 0) { return 1.0 }
 add(n - 1, k * 1.0e16) + k }
@OverflowWrapping
func mul32(n: Int64): Float32 { if (n == 0) { return 1.5 }
 3.0 * mul32(n - 1) }
@OverflowWrapping
func add16(n: Int64): Float16 { if (n == 0) { return 0.5 }
 add16(n - 1) + 0.25 }
main() { println(f(10)); println(add(2, -1.0)); println(mul32(4)); println(add16(5)) }
