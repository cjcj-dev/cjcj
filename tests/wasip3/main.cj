@When[wasm32_wasip3 && wasm32_wasi && wasm && arch == "wasm32" && os == "WASI"]
foreign func probe_link(): Int32

func fail(): Int32 { throw Exception("p3 caught") }

main(): Int64 {
    println("wasip3 main")
    try {
        println(fail())
    } catch (e: Exception) {
        println(e.message)
    }
    return Int64(unsafe { probe_link() })
}
