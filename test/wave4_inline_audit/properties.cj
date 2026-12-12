import private_properties.Box as ProviderBox

main(): Int64 {
    let box = ProviderBox<Bool>(true, 9)
    box.writeBig(10)
    if (box.readBig() != 146 || box.readTiny() != 11) { return 1 }
    return 0
}
