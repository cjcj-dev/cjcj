import std.process.*

func classify(value: String): Int64 {
    if (value == "") { return 1 }
    if ("å" == value) { return 2 }
    if (value == "a\u{0}b") { return 3 }
    if (value == "abcde") { return 4 }
    if ("12345678" == value) { return 5 }
    if (value == "123456789") { return 6 }
    return 0
}

func equal(left: String, right: String): Bool {
    left == right
}

main(): Int64 {
    let args = Process.current.arguments
    let view = args[0][2..args[0].size - 2]
    println(classify(view))
    println(classify("xxa\u{0}byy"[2..5]))
    println(equal(view, args[1]))
    return 0
}
