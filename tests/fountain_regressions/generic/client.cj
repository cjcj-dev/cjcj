import forms.*
main(): Int64 {
    let values: Array<Byte> = [1u8, 2u8]
    let x = Select().take<Byte, Array<Byte>>(values)
    println(x)
    let y = Select().take<Byte, Array<Byte>>(Array<Byte>(2, repeat: 0) @local!)
    println(y)
    if (x == 1 && y == 2) { 0 } else { 1 }
}
