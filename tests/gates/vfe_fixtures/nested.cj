package vfetree

interface Pair<A, B> {}
interface Triple<A, B, C> {
    func value(): Int64
}

class First <: Triple<Pair<Int64, Bool>, Int64, Bool> {
    public func value(): Int64 { 17 }
}
class Second <: Triple<Pair<Int64, Bool>, Int64, Bool> {
    public func value(): Int64 { 25 }
}

func read<T>(receiver: Triple<Pair<T, Bool>, Int64, Bool>): Int64 {
    receiver.value()
}

main(): Int64 {
    let receivers: Array<Triple<Pair<Int64, Bool>, Int64, Bool>> = [First(), Second()]
    var sum = 0
    for (receiver in receivers) { sum += read<Int64>(receiver) }
    println(sum)
    return 0
}
