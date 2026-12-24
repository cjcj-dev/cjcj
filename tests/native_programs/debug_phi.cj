// Locals declared right after a merge or a field access leave debug records on
// the instruction where the compiler later inserts a PHI. Compile with -g.
class Leaf {
    let value: Int64
    init(value: Int64) { this.value = value }
}

class Holder {
    var left: Leaf
    var right: Leaf
    init(left: Leaf, right: Leaf) {
        this.left = left
        this.right = right
    }
}

class Slot {
    static var current: Leaf = Leaf(0)
}

@Frozen
func swap(holder: Holder, out: Array<Int64>): Int64 {
    let left = holder.left
    let first = 7
    out[0] = first
    let right = holder.right
    let second = 9
    out[1] = second
    holder.left = right
    let third = 11
    out[2] = third
    holder.right = left
    return left.value + right.value
}

@Frozen
func merged(flag: Bool, x: Leaf, y: Leaf): Int64 {
    if (flag) {
        Slot.current = x
    } else {
        Slot.current = y
    }
    let marker = 5
    let current = Slot.current
    return current.value + marker
}

main(): Int64 {
    let holder = Holder(Leaf(1), Leaf(2))
    let out = Array<Int64>(3, repeat: 0)
    var sum = 0
    for (i in 0..4) {
        sum += swap(holder, out)
        sum += merged(i % 2 == 0, holder.left, holder.right)
    }
    if (sum != 40 || out[0] != 7 || out[1] != 9 || out[2] != 11) {
        println("wrong result: ${sum} ${out[0]} ${out[1]} ${out[2]}")
        return 1
    }
    return 0
}
