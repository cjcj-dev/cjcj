import mixedreceiver.*

main(): Int64 {
    let bag = Bag()
    let first = full(bag.size, bag.stamp())
    let second = full(bag.stamp(), bag.size)
    println(first + second)
    return 0
}
