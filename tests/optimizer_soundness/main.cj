import std.collection.ArrayList

func stale(xs: ArrayList<Int64>, i: Int64): Int64 {
    let n = xs.size
    xs.clear()
    if (i >= 0 && i < n) { return xs[i] }
    return -1
}

func shrinking(xs: ArrayList<Int64>): Int64 {
    let n = xs.size
    var sum = 0
    for (i in 0..n) {
        xs.remove(at: 0)
        sum += xs[i]
    }
    return sum
}

func aliased(xs: ArrayList<Int64>, ys: ArrayList<Int64>, n: Int64): Int64 {
    var sum = 0
    for (i in 0..n) {
        sum += xs[i]
        ys.clear()
    }
    return sum
}

class Box {
    var value: Int64 = 0
}

func write(pair: (Box, Int64)): Unit { pair[0].value = pair[1] }

func reset(): Int64 {
    let box = Box()
    write((box, 42))
    box.value = 0
    return box.value
}

func ordered(xs: ArrayList<Int64>, flag: Box, divisor: Int64, n: Int64): Unit {
    for (i in 0..n) {
        flag.value = 1
        let v = 10 / divisor
        flag.value = xs[i] + v
    }
}

main() {
    let xs = ArrayList<Int64>([1, 2])
    try { println(stale(xs, 0)) } catch (_: IndexOutOfBoundsException) { println("stale") }
    xs.add(all: [1, 2])
    try { println(shrinking(xs)) } catch (_: IndexOutOfBoundsException) { println("shrinking") }
    let ys = ArrayList<Int64>([1, 2])
    try { println(aliased(ys, ys, 2)) } catch (_: IndexOutOfBoundsException) { println("alias") }
    println(reset())
    let flag = Box()
    try { ordered(ys, flag, 0, 2) } catch (_: ArithmeticException) { println(flag.value) }
}
