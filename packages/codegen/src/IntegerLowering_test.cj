package cjcj::codegen

import cjcj::option.GlobalOptions
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux"]
@Test
class IntegerLoweringTest {
    @TestCase
    func optimizedIntegerOperationsPreserveValuesAndExceptions(): Unit {
        if (!GlobalOptions().GetCangjieLibHostPathName().contains("x86_64")) { return }
        let compiler = getVariable("CJCJ_CUTOVER_TEST_CJC") ?? return
        let dir = Directory.createTemp(".").toString()
        try {
            let source = dir + "/integer.cj"
            let binary = dir + "/integer"
            File.writeTo(source, """
                import std.convert.*
                import std.overflow.*

                public func parse(c: Rune): Int32 { Int32.tryParse(c.toString()) ?? -1 }
                public func parseScalar(x: UInt32): Int64 { Int64.tryParse(Rune(x).toString()) ?? -1 }
                public func asByte(c: Rune): UInt8 { UInt8.tryParse(c.toString()) ?? 255 }
                public func escaped(c: Rune): String {
                    let s = c.toString()
                    if (Int64.tryParse(s).isSome()) { return s }
                    return "?"
                }
                public func rem(x: Int64, y: Int64): Int64 { x % y }
                public func neg(x: Int64): Int64 { x.saturatingNeg() }
                public func product(x: Int64, y: Int64): Int64 { x.saturatingMul(y) }
                public func checked(x: Int64, y: Int64): Int64 { x.checkedMul(y) ?? -1 }
                public func power(x: Int64, y: UInt64): Int64 { x.saturatingPow(y) }
                public func cube(x: Int64): Int64 { x ** 3u64 }
                public func fourth(x: Int64): Int64 { x.checkedPow(4) ?? -1 }
                public func satCube(x: Int64): Int64 { x.saturatingPow(3) }
                public func satSquare(x: Int64): Int64 { x.saturatingPow(2) }
                @OverflowWrapping
                public func wrapCube(x: Int64): Int64 { x ** 3u64 }
                @OverflowWrapping
                public func wrap8(x: Float64): Int8 { Int8(x) }
                @OverflowWrapping
                public func wrapU8(x: Float32): UInt8 { UInt8(x) }
                @OverflowWrapping
                public func wrap64(x: Float64): Int64 { Int64(x) }
                public func div64(x: Int64, y: Int64): Int64 { x.checkedDiv(y) ?? -1 }
                public func mod64(x: Int64, y: Int64): Int64 { x.checkedMod(y) ?? -1 }
                public func udiv64(x: UInt64, y: UInt64): UInt64 { x.checkedDiv(y) ?? UInt64.Max }
                public func umod64(x: UInt64, y: UInt64): UInt64 { x.checkedMod(y) ?? UInt64.Max }
                public func div8(x: Int8, y: Int8): Int8 {
                    match (x.checkedDiv(y)) { case Some(v) => v case None => -1 }
                }
                public func mod8(x: Int8, y: Int8): Int8 {
                    match (x.checkedMod(y)) { case Some(v) => v case None => -1 }
                }
                public func udiv8(x: UInt8, y: UInt8): UInt8 {
                    match (x.checkedDiv(y)) { case Some(v) => v case None => UInt8.Max }
                }
                public func umod8(x: UInt8, y: UInt8): UInt8 {
                    match (x.checkedMod(y)) { case Some(v) => v case None => UInt8.Max }
                }
                func throwsOnZero<T>(op: () -> T): Bool {
                    try {
                        let _ = op()
                        return false
                    } catch (e: ArithmeticException) {
                        return e.message == "Divided by zero!"
                    }
                }
                main(): Int64 {
                    for (i in 0..128) {
                        let c = Rune(UInt32(i))
                        let expected = if (i >= 48 && i < 58) { Int32(i - 48) } else { -1i32 }
                        if (parse(c) != expected) { return 1 }
                        if (asByte(c) != (if (expected < 0) { 255u8 } else { UInt8(expected) })) { return 2 }
                    }
                    if (parse(r'９') != -1 || parse(r'𝟜') != -1 || escaped(r'3') != "3" || escaped(r'文') != "?") { return 3 }
                    for (invalid in [0xd800u32, 0x110000u32]) {
                        try {
                            let _ = parseScalar(invalid)
                            return 9
                        } catch (_: OverflowException) {}
                    }
                    for (d in [1, 2, 3, 4, 5, 8, 9, 16]) {
                        for (x in -20..21) {
                            let expected = x - (x / d) * d
                            if (rem(x, d) != expected || rem(x, -d) != expected) { return 4 }
                        }
                    }
                    try {
                        let _ = rem(11, 0)
                        return 5
                    } catch (_: ArithmeticException) {}
                    if (product(Int64.Min, -1) != Int64.Max || product(Int64.Min, 2) != Int64.Min) { return 6 }
                    if (checked(Int64.Max, 2) != -1 || checked(7, -3) != -21) { return 7 }
                    if (power(-3, 45) != Int64.Min || power(-3, 44) != Int64.Max || power(3, 3) != 27) { return 8 }
                    if (rem(11, Int64.Min) != 11 || rem(-11, Int64.Min) != -11 || rem(Int64.Min, -1) != 0) { return 10 }
                    if (neg(Int64.Min) != Int64.Max) { return 11 }
                    if (div64(-23, 5) != -4 || mod64(-23, 5) != -3) { return 12 }
                    if (!throwsOnZero({ => div64(23, 0) }) || !throwsOnZero({ => mod64(23, 0) })) { return 13 }
                    if (div64(Int64.Min, -1) != -1 || mod64(Int64.Min, -1) != -1) { return 14 }
                    if (udiv64(UInt64.Max, 2) != UInt64.Max / 2 || umod64(UInt64.Max, 2) != 1) { return 15 }
                    if (!throwsOnZero({ => udiv64(23, 0) }) || !throwsOnZero({ => umod64(23, 0) })) { return 16 }
                    if (div8(-23, 5) != -4 || mod8(-23, 5) != -3) { return 17 }
                    if (!throwsOnZero({ => div8(23, 0) }) || !throwsOnZero({ => mod8(23, 0) })) { return 18 }
                    if (div8(Int8.Min, -1) != -1 || mod8(Int8.Min, -1) != -1) { return 19 }
                    if (udiv8(255, 2) != 127 || umod8(255, 2) != 1) { return 20 }
                    if (!throwsOnZero({ => udiv8(23, 0) }) || !throwsOnZero({ => umod8(23, 0) })) { return 21 }
                    if (cube(-2097152) != Int64.Min || cube(-1) != -1 || cube(0) != 0) { return 22 }
                    if (fourth(-3) != 81 || fourth(Int64.Min) != -1 || wrapCube(Int64.Min) != 0) { return 23 }
                    if (satCube(Int64.Min) != Int64.Min || satSquare(Int64.Min) != Int64.Max) { return 24 }
                    try {
                        let _ = cube(Int64.Min)
                        return 25
                    } catch (_: OverflowException) {}
                    if (wrap8(128.0) != -128 || wrap8(-129.75) != 127 || wrapU8(-1.75) != 255) { return 26 }
                    if (wrap64(9223372036854775808.0) != Int64.Min ||
                        wrap64(18446744073709555712.0) != 4096 || wrap64(-18446744073709555712.0) != -4096) { return 27 }
                    for (x in [Float64.NaN, Float64.Inf, -Float64.Inf, Float64.Max]) {
                        if (wrap64(x) != 0) { return 28 }
                    }
                    println("ok")
                    return 0
                }
                """.toArray())
            for (level in ["-O0", "-O2"]) {
                let (status, dump, diag) = executeWithOutput(compiler,
                    [source, level, "--dump-ir", "--dump-to-screen", "-o", binary])
                if (status != 0) { throw Exception(String.fromUtf8(diag)) }
                let (rc, out, err) = executeWithOutput(binary, Array<String>())
                if (rc != 0) { throw Exception("integer fixture ${level} exit ${rc}: " + String.fromUtf8(err)) }
                @Expect(String.fromUtf8(out), "ok\n")
                if (level == "-O2") { checkOptimizedIR(String.fromUtf8(dump)) }
            }
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }

    private func checkOptimizedIR(ir: String): Unit {
        @Expect(!ir.contains("call void @_CNaiXi8tryParseHRNat6StringE("))
        @Expect(!ir.contains("call void @_CNaiXh8tryParseHRNat6StringE("))
        @Expect(ir.contains("call void @_CNaiXl8tryParseHRNat6StringE("))
        let definitions = ir.replace("define noundef i", "define i")
        for (name in ["div64", "mod64", "udiv64", "umod64", "div8", "mod8", "udiv8", "umod8"]) {
            let width = if (name.endsWith("8")) { "8" } else { "64" }
            let parts = definitions.split("define i${width} @_CN7default${name.size}${name}H")
            @Assert(parts.size, 2)
            let body = parts[1].split("\n}")[0]
            @Expect(body.contains("alloca %\"enum.std.core:Option<"))
            @Expect(!body.contains("load %\"enum.std.core:Option<"))
            @Expect(!body.contains("call void @llvm.memcpy"))
        }
    }
}
