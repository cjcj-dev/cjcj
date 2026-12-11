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
    let nested = allocatingLoop(7)
    if (nested.size != 7 || nested[6][0] != 6) {
        return 3
    }
    let storage = Array<Int64>(6, { index => index })
    let holder = ViewHolder(storage[1..4])
    if (updateView(holder) != 3 || storage[0] != 0 || storage[1] != 11 ||
        storage[3] != 13 || storage[4] != 4) {
        return 4
    }
    return 0
}
