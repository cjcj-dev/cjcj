// Effects between the recursive call and the return must happen after the call.
var log: Int64 = 0
@OverflowWrapping
func printBeforeAdd(n: Int64): Int64 { if (n == 0) { return 1 }
 printBeforeAdd(n - 1) + (match (n) { case _ => println("a${n}"); 1 }) }
@OverflowWrapping
func storeBeforeMul(n: Int64): Int64 { if (n == 0) { return 1 }
 storeBeforeMul(n - 1) * (if (true) { log = log * 10 + n; 3 } else { 2 }) }
@OverflowWrapping
func storeBeforeXor(n: Int64): Int64 { if (n == 0) { return 1 }
 storeBeforeXor(n - 1) ^ (match (n) { case _ => log = log * 10 + n; 6 }) }
@OverflowWrapping
func throwBeforeAdd(n: Int64, a: Array<Int64>): Int64 { if (n == 0) { log = 9; return 1 }
 throwBeforeAdd(n - 1, a) + (match (n) { case _ => a[n] = n; 1 }) }
@OverflowWrapping
func printAfterAdd(n: Int64): Int64 { if (n == 0) { return 1 }
 let r = printAfterAdd(n - 1) + 1
 println("b${n}")
 r }
func printBeforeReturn(n: Int64, k: Int64): Int64 { if (n == 0) { return k }
 let r = printBeforeReturn(n - 1, k + n)
 println("c${n}")
 r }
main() {
 println(printBeforeAdd(3))
 println(storeBeforeMul(4)); println(log)
 log = 0; println(storeBeforeXor(4)); println(log)
 log = 0
 try { println(throwBeforeAdd(3, Array<Int64>(2, repeat: 0))) } catch (_: IndexOutOfBoundsException) { println("out of bounds") }
 println(log); println(printAfterAdd(3)); println(printBeforeReturn(3, 4))
}
