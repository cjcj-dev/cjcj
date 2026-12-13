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
                public func product(x: Int64, y: Int64): Int64 { x.saturatingMul(y) }
                public func checked(x: Int64, y: Int64): Int64 { x.checkedMul(y) ?? -1 }
                public func power(x: Int64, y: UInt64): Int64 { x.saturatingPow(y) }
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
                    println("ok")
                    return 0
                }
                """.toArray())
            let (status, dump, diag) = executeWithOutput(compiler,
                [source, "-O2", "--dump-ir", "--dump-to-screen", "-o", binary])
            if (status != 0) { throw Exception(String.fromUtf8(diag)) }
            let ir = String.fromUtf8(dump)
            @Expect(!ir.contains("call void @_CNaiXi8tryParseHRNat6StringE("))
            @Expect(!ir.contains("call void @_CNaiXh8tryParseHRNat6StringE("))
            @Expect(ir.contains("call void @_CNaiXl8tryParseHRNat6StringE("))
            let (rc, out, err) = executeWithOutput(binary, Array<String>())
            if (rc != 0) { throw Exception("integer fixture exit ${rc}: " + String.fromUtf8(err)) }
            @Expect(String.fromUtf8(out), "ok\n")
        } finally {
            let _ = removeIfExists(dir, recursive: true)
        }
    }
}
