// A caller of sleep that keeps its sret pointer in a callee-saved register,
// parked while other threads force garbage collections.
import std.runtime.*

struct Result {
    let a: Int64
    let b: Int64
    let c: Int64
    let text: String
    init(a: Int64, b: Int64, c: Int64, text: String) {
        this.a = a
        this.b = b
        this.c = c
        this.text = text
    }
}

// Recursion keeps this frame out of its caller at -O2.
func parked(seed: Int64, depth: Int64): Result {
    if (depth > 0) { return parked(seed, depth - 1) }
    let text = "seed ${seed}"
    sleep(Duration.millisecond * 200)
    return Result(seed, seed + 1, seed + 2, text)
}

main(): Int64 {
    let workers = Array<Future<Result>>(8, {i => spawn { parked(i, 2) }})
    for (_ in 0..10) {
        sleep(Duration.millisecond * 10)
        gc(heavy: true)
    }
    for (i in 0..8) {
        let r = workers[i].get()
        if (r.a != i || r.b != i + 1 || r.c != i + 2 || r.text != "seed ${i}") { return 1 }
    }
    println("park_stub_frame ok")
    return 0
}
