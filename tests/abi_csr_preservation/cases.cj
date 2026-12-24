import std.collection.ArrayList
import std.runtime.gc

foreign {
    func csr_run(entry: CFunc<(Int64, Int64, Int64) -> Int64>): Int32
    func csr_self_check(): Int32
    func csr_live(index: Int64): Int64
    func csr_live_check(a: Int64, b: Int64, c: Int64, d: Int64, e: Int64, f: Int64): Unit
}

@OverflowWrapping
func mulLow(a: Int64, b: Int64): Int64 { a * b }

// High half of a 64x64 product, as in a UInt128 multiply.
@OverflowWrapping
func mulHigh(a: Int64, b: Int64): Int64 {
    let (x, y) = (UInt64(a), UInt64(b))
    let mask = 0xFFFFFFFFu64
    let (x0, x1, y0, y1) = (x & mask, x >> 32, y & mask, y >> 32)
    let mid = x1 * y0 + ((x0 * y0) >> 32)
    let cross = (mid & mask) + x0 * y1
    Int64(x1 * y1 + (mid >> 32) + (cross >> 32))
}

class Node {
    Node(let value: Int64, let next: ?Node) {}
}

func allocate(count: Int64, extra: Int64): Int64 {
    var head: ?Node = None
    let values = ArrayList<Int64>()
    for (i in 0..count) {
        head = Node(i, head)
        values.add(extra)
        if (i == count / 2) { gc(heavy: true) }
    }
    var sum = 0
    while (let Some(node) <- head) {
        sum += node.value
        head = node.next
    }
    for (value in values) { sum += value }
    return sum
}

@OverflowWrapping
func largeFrame(a: Int64, b: Int64): Int64 {
    var v = VArray<Int64, $512>(repeat: 0)
    for (i in 0..512) { v[i] = a * i + b }
    var acc = b
    for (round in 0..8) {
        for (i in 0..512) {
            v[i] = v[i] * 31 + v[(i * 7 + round) & 511]
            acc ^= v[i]
        }
    }
    return acc
}

class CaseError <: Exception {
    CaseError(let code: Int64) {}
}

class Counter {
    var value = 0
}

func unwind(depth: Int64, half: Int64, code: Int64, counter: Counter): Int64 {
    try {
        if (depth == 0) { throw CaseError(code) }
        if (depth == half) {
            try {
                return unwind(depth - 1, half, code, counter) + depth
            } catch (e: CaseError) {
                counter.value += 100
                throw e
            }
        }
        return unwind(depth - 1, half, code, counter) + depth
    } finally {
        counter.value += 1
    }
}

func exceptions(depth: Int64, code: Int64): Int64 {
    let counter = Counter()
    try {
        return unwind(depth, depth / 2, code, counter)
    } catch (e: CaseError) {
        return e.code * 1000 + counter.value
    }
}

// Far deeper than the default stack holds, so the runtime has to grow it.
@OverflowWrapping
func recurse(n: Int64, seed: Int64): Int64 {
    if (n == 0) { return seed }
    let pad = Array<Int64>(4, repeat: n)
    let r = recurse(n - 1, seed)
    return (r * 31) ^ pad[n & 3]
}

class Work {
    Work(let depth: Int64, let seed: Int64) {}
}

// A new thread starts on a small stack. The closure captures one object because, at -O0, the
// runtime reports StackOverflowError instead of growing when a spawned closure captures two values.
func recurseThread(n: Int64, seed: Int64): Int64 {
    let work = Work(n, seed)
    spawn { recurse(work.depth, work.seed) }.get()
}

func orElse(fallback: Int64, convert: () -> Int64): Int64 {
    try {
        return convert()
    } catch (_: Exception) {
        return fallback
    }
}

func f64ToI64(a: Int64, b: Int64): Int64 { orElse(b) { => Int64(Float64.fromBits(bits(a))) } }
func f64ToU64(a: Int64, b: Int64): Int64 { orElse(b) { => signed(UInt64(Float64.fromBits(bits(a)))) } }
func f64ToI32(a: Int64, b: Int64): Int64 { orElse(b) { => Int64(Int32(Float64.fromBits(bits(a)))) } }
func f32ToI64(a: Int64, b: Int64): Int64 { orElse(b) { => Int64(Float32.fromBits(UInt32(a))) } }

@OverflowWrapping
func bits(a: Int64): UInt64 { UInt64(a) }
@OverflowWrapping
func signed(a: UInt64): Int64 { Int64(a) }

func f64Loop(a: Int64, b: Int64): Int64 {
    var x = 1.0
    var sum = 0
    for (_ in 0..3000) {
        sum += Int64(x)
        x += 2.0
    }
    return sum + a * b
}

// Order shared with the case numbers in driver.c.
let cases: Array<(Int64, Int64) -> Int64> = [mulLow, mulHigh, allocate, largeFrame, exceptions, recurse, recurseThread,
    f64ToI64, f64ToU64, f64ToI32, f32ToI64, f64Loop]

// A case must not throw into C: the pending exception would fail every later call too.
func unexpected(message: String): Int64 {
    println("unexpected ${message}")
    return 0xBAD
}

// The runtime saves every callee-saved register when C enters Cangjie, which hides a
// case that breaks one. Six values from C stay live across the indirect call to catch that.
@C
func entry(id: Int64, a: Int64, b: Int64): Int64 {
    unsafe {
        let (l0, l1, l2) = (csr_live(0), csr_live(1), csr_live(2))
        let (l3, l4, l5) = (csr_live(3), csr_live(4), csr_live(5))
        let result = try {
            cases[id](a, b)
        } catch (e: Exception) {
            unexpected(e.toString())
        } catch (e: Error) {
            unexpected(e.toString())
        }
        csr_live_check(l0, l1, l2, l3, l4, l5)
        result
    }
}

main(args: Array<String>): Int64 {
    let status = unsafe {
        if (args.size == 1 && args[0] == "--self-check") { csr_self_check() } else { csr_run(entry) }
    }
    return Int64(status)
}
