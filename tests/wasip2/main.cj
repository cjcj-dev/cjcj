@When[wasm32_wasip2 && wasm32_wasi && wasm && arch == "wasm32" && os == "WASI"]
foreign func check_network(): Int32

main(): Int64 {
    let result = unsafe { check_network() }
    println("wasip2 network result = ${result}")
    return Int64(result)
}
