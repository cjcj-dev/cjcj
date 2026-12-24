// Cold-path regression: deep recursion must trigger StackOverflowError and catch
// cleanly without RSP misalignment (prevents `0u - 8u -> add $-8, %rsp` GPF on
// aligned SSE stores inside mimalloc / runtime unwinder).
func deep(n: Int64, a: Int64, b: Int64): Int64 {
    if (n <= 0) {
        return a + b
    }
    return deep(n - 1, a + 1, b ^ n) + 1
}

main(): Int64 {
    try {
        let r = deep(200000000, 1, 2)
        println("UNEXPECTED=${r}")
        return 1
    } catch (_: StackOverflowError) {
        println("SOFE_CAUGHT_OK")
        return 0
    }
}
