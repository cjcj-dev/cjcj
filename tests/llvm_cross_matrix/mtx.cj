foreign func abs(x: Int32): Int32

class Node {
    var v: Int64
    var next: ?Node
    init(v: Int64, next: ?Node) { this.v = v; this.next = next }
}

class MyErr <: Exception {
    init(m: String) { super(m) }
}

func deep(n: Int64): Int64 {
    if (n <= 0) { return 0 }
    return 1 + deep(n - 1)
}

func thrower(x: Int64): Int64 {
    if (x > 3) { throw MyErr("boom") }
    return x
}

main(): Int64 {
    var head: ?Node = None
    var sum: Int64 = 0
    for (i in 0..1000) {
        head = Node(i, head)
        let arr = Array<Int64>(16, repeat: i)
        sum += arr[3]
    }
    var caught = 0
    try { sum += thrower(5) } catch (_: MyErr) { caught = 1 }
    let a = unsafe { abs(-7) }
    let d = deep(500)
    println("MTX sum=${sum} caught=${caught} abs=${a} deep=${d}")
    return 0
}
