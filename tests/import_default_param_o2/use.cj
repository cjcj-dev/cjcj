import lib.*

main(): Int64 {
    let g = RF<Int32>()
    g.add()
    println(g.addFrozen())
    0
}
