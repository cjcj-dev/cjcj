package cjcj::mangle

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Byte-for-byte parity for the buffer-backed StringRef path in Compression.cj. Every expected
// value below was produced by the previous String-concatenating implementation (14c44ab4ea).
@Test
class CompressionBufferParityTest {
    @TestCase
    func compressedNamesMatchPreChangeOutput(): Unit {
        let goldens = [
            ("_CN7default3Box2pApgHv", "_CN7default3Box2pApgHv"),
            ("_CN7default14withLocalParamHlQlElQLE", "_CN7default14withLocalParamHlQlElQLE"),
            ("_CN9cjcj:chir7Builder5ResetHv", "_CN9cjcj:chir7Builder5ResetHv"),
            ("_CN9cjcj:chir7Builder10CreateCallHCN9cjcj:chir4TypeECN9cjcj:chir5ValueERN9cjcj:chir8LocationECN9cjcj:chir5BlockE", "_CN9cjcj:chir7Builder10CreateCallHCNY_4TypeECNY_5ValueERNY_8LocationECNY_5BlockE"),
            ("_CN9cjcj:chir7Builder9TransformHCN9cjcj:chir4ListICN9cjcj:chir5ValueEECN9cjcj:chir3MapICN9cjcj:chir4TypeECN9cjcj:chir4ListICN9cjcj:chir5ValueEEEl", "_CN9cjcj:chir7Builder9TransformHCNY_4ListICNY_5ValueEECNY_3MapICNY_4TypeEY3_El"),
            ("_CN9cjcj:chir7Builder5countE", "_CN9cjcj:chir7Builder5countE"),
            ("_CN9cjcj:chir4ListICN9cjcj:chir5ValueEE3addHCN9cjcj:chir5ValueECN9cjcj:chir5ValueE", "_CN9cjcj:chir4ListICNY_5ValueEE3addHY2_Y2_"),
            ("_CN9cjcj:chir7Builder4pairHT2_lCN9cjcj:chir5ValueEECN9cjcj:chir5ValueE", "_CN9cjcj:chir7Builder4pairHT2_lCNY_5ValueEEY4_"),
            ("_CN9cjcj:chir7Builder5applyHF0vCN9cjcj:chir5ValueEECN9cjcj:chir5ValueE", "_CN9cjcj:chir7Builder5applyHF0vCNY_5ValueEEY4_"),
            ("_CN9cjcj:chir7Builder3ptrHPCN9cjcj:chir5ValueECN9cjcj:chir5ValueE", "_CN9cjcj:chir7Builder3ptrHPCNY_5ValueEY4_"),
            ("_CN9cjcj:chir7Builder3arrHA1_CN9cjcj:chir5ValueECN9cjcj:chir5ValueE", "_CN9cjcj:chir7Builder3arrHA1_CNY_5ValueEY4_"),
            ("_CN6nested4rootHvEL_E", "_CN6nested4rootHvEL_E"),
            ("_CN9cjcj:chir7Builder6nestedHCN9cjcj:chir7BuilderECN9cjcj:chir7BuilderE5innerHCN9cjcj:chir7BuilderEl", "_CN9cjcj:chir7Builder6nestedHCNY_Y0_EY3_5innerHCN9cjcj:chir7BuilderEl"),
            ("_CN7default3fooHlE5valueE", "_CN7default3fooHlE5valueE"),
            ("_CN9cjcj:chir5Value5Value6<init>HCN9cjcj:chir5ValueE", "_CN9cjcj:chir5ValueY0_6<init>HCNY_Y0_E")
        ]
        var compressedCount = 0
        for ((mangled, expected) in goldens) {
            @Expect(CJMangledCompression(mangled), expected)
            // A second call must not observe state left behind by the first one.
            @Expect(CJMangledCompression(mangled), expected)
            if (mangled != expected) {
                compressedCount++
            }
        }
        @Expect(compressedCount, 9)
    }

    @TestCase
    func compressionPreservesNestedAndDefaultParameterPrefixes(): Unit {
        let name = "9cjcj:chir7Builder3ptrHPCN9cjcj:chir5ValueECN9cjcj:chir5ValueE"
        let compressed = "9cjcj:chir7Builder3ptrHPCNY_5ValueEY4_"
        for (prefix in ["@_CN", "_CPI", "@_CPI"]) {
            @Expect(CJMangledCompression(prefix + name), prefix + compressed)
        }
    }

    @TestCase
    func fileNameNumberEndsAtDelimiterOrFullHash(): Unit {
        @Expect(ForwardFileNameNumber("U-$tail", 1), 3)
        @Expect(ForwardFileNameNumber("U0123456789abc!", 1), 14)
        @Expect(ForwardFileNameNumber("U0123456789ab$", 1), 14)
        @Expect(ForwardFileNameNumber("U0123456789ab!", 1), 1)
        @Expect(ForwardFileNameNumber("U0123456789ab", 1), 1)
    }

    @TestCase
    func alreadyCompressedSubTreeRestoresCallerBuffer(): Unit {
        let sink = StringRef("seed")
        let failed = SpanningFuncDeclTree(ArrayList<Entity>(), "3fooHCNY_4TypeE", compressedRef: sink)
        @Expect(failed, true)
        @Expect(sink.value, "seed3foo")
        let paramSink = StringRef("seed")
        let paramFailed = SpanningDefaultParamFuncDeclTree(ArrayList<Entity>(), "3fooHCNY_4TypeE",
            compressedRef: paramSink)
        @Expect(paramFailed, true)
        @Expect(paramSink.value, "seed3foo")
    }

    @TestCase
    func varDeclTreeKeepsTrailingText(): Unit {
        let sink = StringRef("")
        let failed = SpanningVarDeclTree(ArrayList<Entity>(), "5countE", compressedRef: sink)
        @Expect(failed, false)
        @Expect(sink.value, "5countE")
    }

    @TestCase
    func stringRefAppendMatchesConcatenation(): Unit {
        let sink = StringRef("ab")
        @Expect(sink.value, "ab")
        sink.append("cd")
        sink.append("")
        @Expect(sink.value, "abcd")
        @Expect(sink.value, "abcd")
        sink.value += "ef"
        @Expect(sink.value, "abcdef")
        sink.append("g")
        @Expect(sink.value, "abcdefg")
        sink.value = "x"
        @Expect(sink.value, "x")
        sink.append("y")
        sink.append("z")
        @Expect(sink.value, "xyz")
        let empty = StringRef("")
        empty.append("")
        @Expect(empty.value, "")
    }
}
