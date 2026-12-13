func checkGeneric<K, V>(make: (Int64) -> (K, V), key: K, value: V)
    where K <: Equatable<K>, V <: Equatable<V> {
    let pair = make(7)
    if (pair[0] != key) { throw Exception("generic key") }
    if (pair[1] != value) { throw Exception("generic value") }
}

func checkConcrete(make: (Int64) -> (Int64, Int64)) {
    let pair = make(7)
    if (pair[0] != 7 || pair[1] != 107) { throw Exception("concrete tuple") }
}

main() {
    let make = {i: Int64 => (i, i + 100)}
    checkConcrete(make)
    println("concrete ok")
    checkGeneric<Int64, Int64>(make, 7, 107)
    checkGeneric<String, Int64>({i: Int64 => (i.toString(), i + 100)}, "7", 107)
    println("generic ok")
}
