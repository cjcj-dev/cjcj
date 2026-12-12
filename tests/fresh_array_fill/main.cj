import std.convert.*

class FillValue {
    let number: Int64
    init(number: Int64) { this.number = number }
}

public struct FillEntry {
    let tag: Int64
    let value: ?FillValue
    init(tag: Int64, value: ?FillValue) {
        this.tag = tag
        this.value = value
    }
}

public func freshNullFill(count: Int64): Array<FillEntry> {
    Array<FillEntry>(count, repeat: FillEntry(-7, None))
}

func freshReferenceFill(count: Int64, value: FillValue): Array<FillEntry> {
    Array<FillEntry>(count, repeat: FillEntry(11, Some(value)))
}

public func copyEntries(entries: Array<FillEntry>, source: Int64, destination: Int64, count: Int64): Unit {
    entries.copyTo(entries, source, destination, count)
}

main(args: Array<String>): Int64 {
    let count = Int64.parse(args[0])
    if (freshNullFill(0).size != 0) { return 1 }
    let entries = freshNullFill(count)
    let shared = freshReferenceFill(count, FillValue(37))
    if (entries.size != count || shared.size != count) { return 2 }
    for (i in 0..count) {
        if (entries[i].tag != -7 || entries[i].value.isSome() ||
            shared[i].tag != 11 || shared[i].value.getOrThrow().number != 37) { return 3 }
    }
    let alias = shared
    shared[0] = entries[0]
    if (alias[0].value.isSome() || alias[0].tag != -7 || alias[1].value.getOrThrow().number != 37) {
        return 4
    }
    shared[1] = FillEntry(12, Some(FillValue(38)))
    shared[2] = FillEntry(13, Some(FillValue(39)))
    copyEntries(shared, 0, 1, 3)
    if (alias[1].value.isSome() || alias[2].value.getOrThrow().number != 38 ||
        alias[3].value.getOrThrow().number != 39) { return 5 }
    copyEntries(shared, 1, 0, 3)
    copyEntries(shared, 1, 0, 0)
    if (alias[0].tag != -7 || alias[1].tag != 12 || alias[2].tag != 13) { return 6 }
    try {
        let _ = freshNullFill(Int64.parse(args[1]))
        return 7
    } catch (_: NegativeArraySizeException) {
        try {
            copyEntries(shared, 0, count, 1)
            return 8
        } catch (_: IndexOutOfBoundsException) {}
    }
    if (alias[0].tag != -7 || alias[1].value.getOrThrow().number != 38) { return 9 }
    println("fresh array fill and copy semantics passed")
    return 0
}
