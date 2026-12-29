// Compile separately from main.cj. The same loop exercises the never-taken
// and rare publication paths with a runtime mask.
import builder.Builder
import std.time.MonoTime

class Packet {
    Packet(let x: Int64, let y: Int64) {}
}

var saved = Packet(0, 0)

public func produce(n: Int64, mask: Int64): Int64 {
    var result = 0i64
    for (i in 1..=n) {
        let p = Packet(i, result ^ i)
        if ((i & mask) == 0) {
            saved = p
        } else {
            result = (p.y >> 1) ^ p.x
        }
    }
    return result ^ saved.x ^ saved.y
}

public func build(n: Int64): Int64 {
    var result = 0i64
    for (i in 1..=n) {
        let p = Builder<Int64>(i, result ^ i)
        p.last = p.last >> 1
        result = p.last ^ p.first
    }
    return result
}

main() {
    let n = 3000000
    for (mask in [Int64.Max, 1023, 0]) {
        let start = MonoTime.now()
        let sum = if (mask == 0) { build(n) } else { produce(n, mask) }
        let ns = (MonoTime.now() - start).toNanoseconds()
        println("${mask} ${sum} ${ns}")
    }
}
