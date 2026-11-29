import mixedreceiver.Bag

main(): Int64 {
    let bag = Bag() @local!
    println("${bag.size}:${bag.stamp()}")
    return 0
}
