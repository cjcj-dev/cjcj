// Compile with -O2 --fno-chir-function-inlining and run with the argument "sample".
// Cold recursive paths keep the measured calls in the optimized loop bodies.
import std.time.*

private struct Pair {
    let x: Int64
    let y: Int64
    init(x: Int64, y: Int64) { this.x = x; this.y = y }
    func step(i: Int64): Pair {
        if (i < 0) { let p = step(-i); return Pair(p.y, p.x) }
        Pair(x ^ i, y + 3)
    }
}

private struct Duo<T> {
    let x: T
    let y: T
    init(x: T, y: T) { this.x = x; this.y = y }
}

private class Pick {
    func chooseStr(a: String, b: String, i: Int64): String {
        if (i < 0) { return chooseStr(b, a, -i) + "!" }
        if ((i & 1) == 1) { a } else { b }
    }
    func chooseArr(a: Array<Int64>, b: Array<Int64>, i: Int64): Array<Int64> {
        if (i < 0) { return chooseArr(b, a, -i).clone() }
        if ((i & 1) == 1) { a } else { b }
    }
    func maybe(i: Int64): Option<Int64> {
        if (i < 0) { return Some(maybe(-i).getOrThrow() + 1) }
        if ((i & 1) == 1) { Some(i) } else { None }
    }
}

private func pass<T>(a: T, b: T, i: Int64): T {
    if (i < 0) { return pass<T>(b, pass<T>(a, b, -i), 0) }
    if ((i & 1) == 1) { a } else { b }
}

main(args: Array<String>) {
    let p = Pick()
    let a = args[0]
    let b = "a second string"
    let x = [1, 2, Int64(a.size)]
    let y = [2, 4]
    let n = 20000000
    var t = MonoTime.now()
    var sum = 0
    for (i in 0..n) { sum += p.chooseStr(a, b, i).size }
    println("String ${(MonoTime.now() - t).toNanoseconds()} ${sum}")

    t = MonoTime.now()
    for (i in 0..n) { sum += p.chooseArr(x, y, i).size }
    println("Array ${(MonoTime.now() - t).toNanoseconds()} ${sum}")

    t = MonoTime.now()
    for (i in 0..n) { sum += p.maybe(i) ?? 0 }
    println("Option ${(MonoTime.now() - t).toNanoseconds()} ${sum}")

    t = MonoTime.now()
    var pair = Pair(a.size, 5)
    for (i in 0..n) { pair = pair.step(i) }
    sum += pair.x + pair.y
    println("Pair ${(MonoTime.now() - t).toNanoseconds()} ${sum}")

    t = MonoTime.now()
    let d1 = Duo<Int64>(a.size, 15)
    let d2 = Duo<Int64>(b.size, 20)
    for (i in 0..n) { let v = pass<Duo<Int64>>(d1, d2, i); sum += v.x + v.y }
    println("Generic ${(MonoTime.now() - t).toNanoseconds()} ${sum}")

    t = MonoTime.now()
    var previous = d1
    for (i in 0..n) { previous = pass<Duo<Int64>>(previous, d2, i) }
    sum += previous.x + previous.y
    println("GenericChain ${(MonoTime.now() - t).toNanoseconds()} ${sum}")
}
