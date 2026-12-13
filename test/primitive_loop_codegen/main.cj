public func transform(): Array<Int16> {
    let data = Array<Int16>(1027, { index => Int16(index) * 3 })
    for (index in 0..1027) {
        data[index] = !data[index]
    }
    return data
}

public func divide(): Array<Int8> {
    let data = Array<Int8>(1027, { index => Int8(index) })
    for (index in 0..1027) {
        data[index] /= 3
    }
    return data
}

public func disjointMask(count: Int64): Int64 {
    var result = 1i64 << 32
    if (count <= 600000) {
        for (index in 0..count) {
            result = result & index
        }
    }
    return result
}

public func unknownMask(seed: Int64, from: Int64, to: Int64): Int64 {
    var result = seed
    for (index in from..to) {
        result = result & index
    }
    return result
}

public func unboundedLoop(data: Array<Int64>): Unit {
    while (true) {
        data[0] = data[0] + 1
    }
}

public func allocatingLoop(count: Int64): Array<Array<Int64>> {
    return Array<Array<Int64>>(count, { index => Array<Int64>(1, repeat: index) })
}

public class LoopValue {
    public let value: Int64
    init(value: Int64) { this.value = value }
}

public func discardedValues(): Int64 {
    let values = Array<LoopValue>(64, { index => LoopValue(index) })
    return values.size
}

public func retainedValues(count: Int64): Array<LoopValue> {
    return Array<LoopValue>(count, { index => LoopValue(index) })
}

public func arrayArgument(values: Array<Int64>, index: Int64): Int64 {
    return values[index]
}

private var arrayArgumentControl: (Array<Int64>, Int64) -> Int64 = arrayArgument
private var allocatingLoopControl: (Int64) -> Array<Array<Int64>> = allocatingLoop

public func rowProduct(result: Array<Array<Int64>>, a: Array<Array<Int64>>, b: Array<Array<Int64>>,
    row: Int64, column: Int64, count: Int64): Int64 {
    result[row][column] = 0
    for (i in 0..count) {
        result[row][column] = result[row][column] + a[row][i] * b[i][column]
    }
    return result[row][column]
}

public func shortRowProduct(result: Array<Array<Int64>>, a: Array<Array<Int64>>, b: Array<Array<Int64>>,
    row: Int64, column: Int64): Int64 {
    result[row][column] = 0
    for (i in 0..3) {
        result[row][column] = result[row][column] + a[row][i] * b[i][column]
    }
    return result[row][column]
}

@OverflowThrowing
public func checkedSum(initial: Int64, first: Int64, second: Int64): Int64 {
    var total = initial
    for (_ in 0..64) {
        total += first
        total += second
    }
    return total
}

@OverflowThrowing
public func varyingSum(initial: Int64): Int64 {
    var total = initial
    for (i in 0..64) { total += i }
    return total
}

@OverflowThrowing
public func checkedSumWithSibling(initial: Int64, term: Int64, selector: UInt64): Int64 {
    var total = initial
    var state = selector
    while (state != 0) {
        total = total ^ Int64(state)
        state = match (state & 3) {
            case 0 => state >> 1
            case 1 => state >> 2
            case 2 => state >> 3
            case _ => state >> 4
        }
    }
    for (_ in 0..64) { total += term }
    return total
}

@OverflowThrowing
public func checkedDivRem(initial: Int64, term: Int64, cutoff: Int64, remainder: Bool): Int64 {
    var total = initial
    for (i in 0..64) {
        let divisor = cutoff - i
        total += term
        total += if (remainder) { 42 % divisor } else { 42 / divisor }
    }
    return total
}

public class ViewHolder {
    var values: Array<Int64>
    init(values: Array<Int64>) { this.values = values }
}

public func updateView(holder: ViewHolder): Int64 {
    let count = holder.values.size
    for (index in 0..count) {
        holder.values[index] += 10
    }
    return count
}

public func steppedSum(start: Int64, end: Int64): Int64 {
    var sum = 0
    for (i in start..end : 3) { sum += i }
    return sum
}

public func storedSum(range: Range<UInt8>): UInt64 {
    var sum = 0u64
    for (i in range) { sum += UInt64(i) }
    return sum
}

func checkSteppedRanges(): Bool {
    if (steppedSum(-2, 7) != 3 || steppedSum(7, -2) != 0 ||
        storedSum(UInt8.Max..=1u8 : -254) != 256 ||
        storedSum(1u8..=UInt8.Max : -254) != 0 ||
        storedSum(3u8..3u8 : 2) != 0 || storedSum(3u8..=3u8 : 2) != 3) {
        return false
    }

    var count = 0
    for (i in -100i8..=106i8 : 206) { count += Int64(i) }
    for (i in 1i16..=9i16 : 4) { count += Int64(i) }
    for (i in 9i32..1i32 : -4) { count += Int64(i) }
    for (i in IntNative(1)..IntNative(9) : 4) { count += Int64(i) }
    for (i in 9u16..=1u16 : -4) { count += Int64(i) }
    for (i in 1u32..9u32 : 4) { count += Int64(i) }
    for (i in UIntNative(9)..=UIntNative(1) : -4) { count += Int64(i) }
    for (i in 3u8..0u8 : -1) { count += Int64(i) }
    if (count != 83) { return false }

    var wide = 0
    for (i in Int64.Max..=Int64.Min : Int64.Min) {
        if (wide >= 2 || (wide == 0 && i != Int64.Max) || (wide == 1 && i != -1)) {
            return false
        }
        wide++
    }
    if (wide != 2) { return false }
    wide = 0
    for (i in 0u64..=UInt64.Max : Int64.Max) {
        if (wide >= 3 || (wide == 0 && i != 0) ||
            (wide == 1 && i != UInt64(Int64.Max)) || (wide == 2 && i != UInt64.Max - 1)) {
            return false
        }
        wide++
    }
    if (wide != 3) { return false }

    var trace = 0
    func take(tag: Int64, value: Int64): Int64 {
        trace = trace * 10 + tag
        return value
    }
    var total = 0
    for (i in take(1, 10)..=take(2, 0) : take(3, -3) where i != 7) {
        try {
            if (i == 10) { continue }
            total += i
            break
        } finally {
            total += 100
        }
    }
    if (trace != 123 || total != 204) { return false }
    try {
        for (_ in take(4, 10)..take(5, 0) : take(6, 0)) { return false }
        return false
    } catch (_: IllegalArgumentException) {
        return trace == 123456
    }
}

func constructorEffects(): Bool {
    var trace = 0
    func take(tag: Int64): Bool {
        trace = trace * 10 + tag
        return true
    }
    var total = 0
    for (i in Range<Int64>(2, 3, 1, take(1), take(2), true)) { total += i }
    return trace == 12 && total == 5
}

main(args: Array<String>): Int64 {
    if (args.size != 0) {
        unboundedLoop(Array<Int64>(1, repeat: 0))
    }
    let ints = transform()
    let bytes = divide()
    for (index in 0..1027) {
        if (ints[index] != !(Int16(index) * 3) || bytes[index] != Int8(index) / 3) {
            return 1
        }
    }
    if (disjointMask(600000) != 0 || disjointMask(0) != (1i64 << 32) ||
        disjointMask(600001) != (1i64 << 32) || unknownMask(-1, -2, 0) != -2 ||
        unknownMask(7, 4, 7) != 4) {
        return 2
    }
    let nested = allocatingLoopControl(7)
    if (nested.size != 7 || nested[6][0] != 6) {
        return 3
    }
    let storage = Array<Int64>(6, { index => index })
    let holder = ViewHolder(storage[1..4])
    if (updateView(holder) != 3 || storage[0] != 0 || storage[1] != 11 ||
        storage[3] != 13 || storage[4] != 4) {
        return 4
    }
    if (!checkSteppedRanges()) { return 5 }
    if (!constructorEffects()) { return 6 }
    if (discardedValues() != 64 || retainedValues(3)[2].value != 2) { return 7 }
    if (arrayArgumentControl(storage[1..4], 2) != 13) { return 8 }
    try {
        arrayArgument(Array<Int64>(), 0)
        return 9
    } catch (_: IndexOutOfBoundsException) {}
    let left = [Array<Int64>(3, { i => i + 1 })]
    let right = [Array<Int64>(1, repeat: 4), Array<Int64>(1, repeat: 5), Array<Int64>(1, repeat: 6)]
    let result = [Array<Int64>(1, repeat: -1)]
    if (rowProduct(result, left, right, 0, 0, 3) != 32 || shortRowProduct(result, left, right, 0, 0) != 32 ||
        rowProduct(result, Array<Array<Int64>>(), Array<Array<Int64>>(), 0, 0, 0) != 0) {
        return 10
    }
    try {
        rowProduct(result, left, right, 0, 0, 4)
        return 11
    } catch (_: IndexOutOfBoundsException) {
        if (result[0][0] != 32) { return 12 }
    }
    let aliased = [Array<Int64>(3, { i => i + 2 })]
    if (rowProduct(aliased, aliased, right, 0, 0, 3) != 39) { return 13 }
    if (checkedSum(5, 4, -2) != 133 || checkedSum(Int64.Max - 1, 1, -1) != Int64.Max - 1 ||
        checkedSum(Int64.Min + 1, -1, 1) != Int64.Min + 1 || varyingSum(1) != 2017) {
        return 14
    }
    try {
        checkedSum(Int64.Max - 66, 4, -3)
        return 15
    } catch (_: ArithmeticException) {}
    try {
        checkedSum(Int64.Min + 66, -4, 3)
        return 16
    } catch (_: ArithmeticException) {}
    if (checkedSumWithSibling(5, 2, 9) != 142 || checkedSumWithSibling(5, 2, 0) != 133) {
        return 17
    }
    if (checkedDivRem(5, 2, 128, false) != 133 || checkedDivRem(5, 2, 128, true) != 2821) {
        return 18
    }
    for (remainder in [false, true]) {
        try {
            checkedDivRem(5, 2, 17, remainder)
            return 19
        } catch (_: ArithmeticException) {}
    }
    return 0
}
