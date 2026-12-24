@OverflowWrapping
func addAfter(n: Int64): Int64 { if (n == 0) { return 1 }
 addAfter(n - 1) + 2 }
@OverflowWrapping
func mulAfter(n: Int64): Int64 { if (n == 0) { return 1 }
 mulAfter(n - 1) * 3 }
@OverflowWrapping
func addR(n: Int64, k: Int64): Int64 { if (n == 0) { return 1 }
 addR(n - 1, k * 2) + k }
@OverflowWrapping
func addL(n: Int64, k: Int64): Int64 { if (n == 0) { return 1 }
 k + addL(n - 1, k * 2) }
@OverflowWrapping
func mulL(n: Int64, k: Int64): Int64 { if (n == 0) { return 1 }
 k * mulL(n - 1, k + 2) }
@OverflowWrapping
func mulR(n: Int64, k: Int64): Int64 { if (n == 0) { return 1 }
 mulR(n - 1, k + 2) * k }
@OverflowWrapping
func same(n: Int64, k: Int64): Int64 { if (n == 0) { return 1 }
 k + same(n - 1, k) }
@OverflowWrapping
func swap(n: Int64, a: Int64, b: Int64): Int64 { if (n == 0) { return a }
 a + swap(n - 1, b, a + 1) }
@OverflowWrapping
func two(n: Int64, k: Int64): Int64 { if (n <= 0) { return k }
 if (n % 2 == 0) { return k + two(n - 1, k + n) }
 two(n - 2, k * 3) + n }
func andL(n: UInt8, k: UInt8): UInt8 { if (n == 0) { return 0xFF }
 k & andL(n - 1, k ^ n) }
func orR(n: UInt32, k: UInt32): UInt32 { if (n == 0) { return 0 }
 orR(n - 1, k << 1) | k }
func xorL(n: Int64, k: Int64): Int64 { if (n == 0) { return 5 }
 k ^ xorL(n - 1, k + n) }
func xorSame(n: Int64, k: Int64): Int64 { if (n == 0) { return 5 }
 xorSame(n - 1, k) ^ k }
main() { println(addAfter(10)); println(mulAfter(5)); println(addR(3, 1)); println(addL(3, 1)); println(mulL(3, 1)); println(mulR(3, 1))
 println(same(4, 7)); println(swap(5, 1, 10)); println(two(9, 2)); println(andL(5, 0xFB)); println(orR(4, 3)); println(xorL(5, 9)); println(xorSame(3, 9)) }
