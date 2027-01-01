import mixedreceiver.Bag

main(): Int64 {
    let bag = Bag()
    let pair = (bag, bag)
    let target = pair[0].stamp
    println("${pair[0].size}:${pair[1].stamp()}:${target()}")
    return 0
}
