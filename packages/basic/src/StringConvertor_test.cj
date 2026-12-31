package cjcj::basic

import std.unittest.*
import std.unittest.testmacro.*

@Test
class StringEncodingTest {
    @TestCase
    func acceptsTwoByteUtf8BeforeGbk(): Unit {
        for (text in ["é", "a\u{80}é\u{7ff}雪😀"]) {
            @Expect(StringConvertor.GetStringEncoding(text), StrEncoding.UTF8)
            @Expect(StringConvertor.NormalizeStringToUTF8(text).getOrThrow(), text)
        }
        for (scalar in 0x80..0x800) {
            let text = StringConvertor.CodepointToUTF8(UInt32(scalar))
            @Expect(StringConvertor.GetStringEncoding(text), StrEncoding.UTF8)
        }
    }

    @TestCase
    func rejectsMalformedUtf8(): Unit {
        let invalid: Array<Array<UInt8>> = [
            [0xc2], [0xc3, 0x41], [0xc0, 0x80], [0xe0, 0x80, 0x80],
            [0xed, 0xa0, 0x80], [0xf4, 0x90, 0x80, 0x80], [0xf8, 0x80, 0x80, 0x80, 0x80]
        ]
        for (bytes in invalid) {
            let text = unsafe { String.fromUtf8Unchecked(bytes) }
            @Expect(StringConvertor.GetStringEncoding(text) != StrEncoding.UTF8)
            @Expect(StringConvertor.NormalizeStringToUTF8(text).isNone())
        }
    }

    @TestCase
    func jsonEscapesAllControlBytes(): Unit {
        let controls = String.fromUtf8(Array<UInt8>(32, { i => UInt8(i) }))
        let expected = #"\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000B\f\r\u000E\u000F"# +
            #"\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001A\u001B\u001C\u001D\u001E\u001F"#
        @Expect(StringConvertor.EscapeToJsonString(controls), expected)
        @Expect(StringConvertor.EscapeToJsonString("é\"\\雪"), #"é\"\\雪"#)
    }
}

// C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:15 namespace test data
@When[os == "Windows"]
private let g_gbkCharArray: Array<UInt8> = [176u8, 162u8, 203u8, 174u8]
@When[os == "Windows"]
private let g_utf8CharArray: Array<UInt8> = [233u8, 152u8, 191u8, 230u8, 176u8, 180u8]
@When[os == "Windows"]
private let g_errorCharArray: Array<UInt8> = [129u8]
@When[os == "Windows"]
private let g_error2CharArray: Array<UInt8> = [240u8, 169u8, 184u8]
@When[os == "Windows"]
private let g_gbkValidWith0xF7: Array<UInt8> = [0x81u8, 0xf7u8]
@When[os == "Windows"]
private let g_gbkInvalidWith0x7F: Array<UInt8> = [0x81u8, 0x7fu8]
@When[os == "Windows"]
private let g_gbkMixedValid: Array<UInt8> = [b'H', b'e', b'l', b'l', b'o', 0x81u8, 0xf7u8, b' ', b'W',
    b'o', b'r', b'l', b'd']
@When[os == "Windows"]
private let g_gbkMixedInvalid: Array<UInt8> = [b'T', b'e', b's', b't', 0x81u8, 0x7fu8]

@When[os == "Windows"]
@Test
class StringConvertorTest {
    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:30 TEST(StringConvertorTest, GetStringEncoding)
    @TestCase
    func GetStringEncoding(): Unit {
        let gbkString = String.fromUtf8(g_gbkCharArray)
        @Expect(StringConvertor.GetStringEncoding(gbkString), StrEncoding.GBK)
        let utf8String = String.fromUtf8(g_utf8CharArray)
        @Expect(StringConvertor.GetStringEncoding(utf8String), StrEncoding.UTF8)
        let errorString = String.fromUtf8(g_errorCharArray)
        @Expect(StringConvertor.GetStringEncoding(errorString), StrEncoding.UNKNOWN)
        let error2String = String.fromUtf8(g_error2CharArray)
        @Expect(StringConvertor.GetStringEncoding(error2String), StrEncoding.UNKNOWN)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:42 TEST(StringConvertorTest, GBKToUTF8)
    @TestCase
    func GBKToUTF8(): Unit {
        let gbkString = String.fromUtf8(g_gbkCharArray)
        let utf8String = String.fromUtf8(g_utf8CharArray)
        let str = StringConvertor.GBKToUTF8(gbkString)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), utf8String)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:51 TEST(StringConvertorTest, UTF8ToGBK)
    @TestCase
    func UTF8ToGBK(): Unit {
        let gbkString = String.fromUtf8(g_gbkCharArray)
        let utf8String = String.fromUtf8(g_utf8CharArray)
        let str = StringConvertor.UTF8ToGBK(utf8String)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), gbkString)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:60 TEST(StringConvertorTest, NormalizeStringToUTF8)
    @TestCase
    func NormalizeStringToUTF8(): Unit {
        let gbkString = String.fromUtf8(g_gbkCharArray)
        let utf8String = String.fromUtf8(g_utf8CharArray)
        var str = StringConvertor.NormalizeStringToUTF8(gbkString)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), utf8String)

        str = StringConvertor.NormalizeStringToUTF8(utf8String)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), utf8String)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:73 TEST(StringConvertorTest, NormalizeStringToGBK)
    @TestCase
    func NormalizeStringToGBK(): Unit {
        let gbkString = String.fromUtf8(g_gbkCharArray)
        let utf8String = String.fromUtf8(g_utf8CharArray)
        var str = StringConvertor.NormalizeStringToGBK(gbkString)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), gbkString)

        str = StringConvertor.NormalizeStringToGBK(utf8String)
        @Expect(str.isSome(), true)
        @Expect(str.getOrThrow(), gbkString)
    }

    // C++ anchor: cangjie_compiler/unittests/Basic/StringConvertorTest.cpp:86 TEST(StringConvertorTest, IsGBK)
    @TestCase
    func IsGBK(): Unit {
        let validGBK = String.fromUtf8(g_gbkValidWith0xF7)
        let invalidGBK = String.fromUtf8(g_gbkInvalidWith0x7F)
        let mixedValid = String.fromUtf8(g_gbkMixedValid)
        let mixedInvalid = String.fromUtf8(g_gbkMixedInvalid)
        @Expect(StringConvertor.GetStringEncoding(validGBK), StrEncoding.GBK)
        @Expect(StringConvertor.GetStringEncoding(invalidGBK), StrEncoding.UNKNOWN)
        @Expect(StringConvertor.GetStringEncoding(mixedValid), StrEncoding.GBK)
        @Expect(StringConvertor.GetStringEncoding(mixedInvalid), StrEncoding.UNKNOWN)
    }
}
