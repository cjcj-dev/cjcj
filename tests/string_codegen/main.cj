import std.convert.*

public func edges(s: String): Bool {
    s.startsWith("åx") && s.endsWith("語!?")
}

public func appendScalar(builder: StringBuilder, scalar: UInt32): Unit {
    builder.append(Rune(scalar).toString())
}

public func keepString(builder: StringBuilder, c: Rune): String {
    let s = c.toString()
    builder.append(s)
    return s
}

main(): Int64 {
    for (s in ["", "å", "åx", "語!?", "åx語!?", "åx\u{0}語!?", "åx語!!", "åy語!?"]) {
        let padded = "!" + s + "?"
        let view = padded[1..padded.size - 1]
        if (!view.startsWith("") || !view.endsWith("")) { return 1 }
        if (edges(view) != (s == "åx語!?" || s == "åx\u{0}語!?")) { return 2 }
        println("åx".startsWith(view))
        println("語!?".endsWith(view))
        println(view.endsWith("x\u{0}語!?"))
        println(view.startsWith("åx語!?"))
        println(view == "åx\u{0}語!?")
    }
    let builder = StringBuilder()
    for (c in [r'\u{0}', r'7', r'å', r'語', r'🙂', r'\u{10ffff}']) {
        appendScalar(builder, UInt32(c))
        println(Int64.tryParse(c.toString()) ?? -1)
    }
    for (invalid in [0xd800u32, 0x110000u32]) {
        try {
            appendScalar(builder, invalid)
            return 3
        } catch (_: OverflowException) {}
    }
    if (keepString(builder, r'文') != "文") { return 4 }
    if (builder.toString() != "\u{0}7å語🙂\u{10ffff}文") { return 5 }
    println("ok")
    return 0
}
