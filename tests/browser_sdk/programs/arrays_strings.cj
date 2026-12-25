import std.collection.*

main() {
    let arr = [5, 3, 9, 1, 7]
    var total = 0
    for (x in arr) { total += x }
    println("sum=${total}")
    let list = ArrayList<Int64>()
    for (i in 1..=5) { list.add(i * i) }
    println("squares=${list}")
    let m = HashMap<String, Int64>()
    m["a"] = 1
    m["b"] = 2
    println("map_size=${m.size} b=${m["b"]}")
    let s = "Cangjie"
    println("len=${s.size} upper=${s.toAsciiUpper()}")
    let sb = StringBuilder()
    for (i in 0..5) { sb.append(i.toString()) }
    println("sb=${sb.toString()}")
    println("replace=${"a-b-c".replace("-", "+")}")
}
