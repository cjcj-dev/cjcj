func lastSum(a: Array<Int64>): Int64 {
    var s = 0
    var i = a.size - 1
    while (i >= 0) { s += a[i]; i-- }
    return s
}
func modIndex(a: Array<Int64>, k: Int64): Int64 {
    if (k > 1000000) { return 0 }
    return a[k % a.size]
}
@OverflowWrapping
public func leafMix(a0: Int64, b0: Int64): Int64 {
    var a = a0; var b = b0
    a ^= (a << 13); a ^= (a >> 7); a ^= (a << 17); b += a * 7
    b ^= (b << 13); b ^= (b >> 7); b ^= (b << 17); a += b * 11
    a ^= (a << 5); a ^= (a >> 9); a ^= (a << 21); b += a * 13
    b ^= (b << 3); b ^= (b >> 11); b ^= (b << 27); a += b * 17
    a ^= (a << 13); a ^= (a >> 7); a ^= (a << 17); b += a * 19
    b ^= (b << 13); b ^= (b >> 7); b ^= (b << 17); a += b * 23
    a ^= (a << 5); a ^= (a >> 9); a ^= (a << 21); b += a * 29
    b ^= (b << 3); b ^= (b >> 11); b ^= (b << 27); a += b * 31
    a ^= (a << 13); a ^= (a >> 7); a ^= (a << 17); b += a * 37
    b ^= (b << 13); b ^= (b >> 7); b ^= (b << 17); a += b * 41
    a ^= (a << 5); a ^= (a >> 9); a ^= (a << 21); b += a * 43
    b ^= (b << 3); b ^= (b >> 11); b ^= (b << 27); a += b * 47
    return a ^ b
}
public func recur(n: Int64): Int64 {
    if (n <= 0) { return 1 }
    return recur(n - 1) ^ recur(n - 2) ^ n
}
@OverflowWrapping
public func loopUnknown(n0: Int64): Int64 {
    var n = n0; var c = 0
    while (n != 1) { if (n % 2 == 0) { n = n / 2 } else { n = 3 * n + 1 }; c++ }
    return c
}
public interface Runner { func run(xs: Array<Int64>, limit: Int64): Int64 }
public open class Work0 <: Runner {
    let bias: Int64
    public init(bias: Int64) { this.bias = bias }
    public open func run(xs: Array<Int64>, limit: Int64): Int64 {
        var sum = limit * 7919
        for (x in xs) {
            if (x > limit) { throw IllegalArgumentException("over ${limit}: ${x}") }
            let held = Array<Int64>(3, repeat: x)
            sum = (sum ^ (held[x % 3] + bias)) % 1000003
        }
        return sum
    }
}
public open class Work1 <: Runner {
    let bias: Int64
    public init(bias: Int64) { this.bias = bias }
    public open func run(xs: Array<Int64>, limit: Int64): Int64 {
        var sum = limit * 7919
        for (x in xs) {
            if (x > limit) { throw IllegalArgumentException("over ${limit}: ${x}") }
            let held = Array<Int64>(3, repeat: x)
            sum = (sum ^ (held[x % 3] + bias)) % 1000003
        }
        return sum
    }
}
@OverflowWrapping
main(): Unit {
    let xs = Array<Int64>(100, {i => i * 3})
    println(lastSum(xs)); println(lastSum(Array<Int64>())); println(modIndex(xs, 12345))
    try { println(modIndex(Array<Int64>(), 3)) } catch (e: ArithmeticException) { println("div") }
    try { println(modIndex(xs, -5)) } catch (e: IndexOutOfBoundsException) { println("bounds") }
    try { let _ = Array<Int64>(-1, repeat: 0); println("negative") } catch (e: NegativeArraySizeException) { println("size") }
    var s = 1
    for (r in 0..1000) { s = leafMix(s, r); s += leafMix(r, s) ^ leafMix(s, s) }
    println(s); println(recur(12)); println(loopUnknown(27))
    // Virtual calls reach the forwarding body, so a merged function also unwinds through it.
    let runners = Array<Runner>(8, {i => if (loopUnknown(i + 1) % 2 == 0) { Work0(i) } else { Work1(i) }})
    for (runner in runners) {
        println(runner.run(xs, 1000))
        try { println(runner.run(xs, 30)) } catch (e: IllegalArgumentException) { println(e.message) }
    }
    let direct: Array<Runner> = [Work0(5), Work1(9)]
    for (runner in direct) { println(runner.run(xs, 1000)) }
}
