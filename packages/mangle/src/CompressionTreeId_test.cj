package cjcj::mangle

import std.collection.*
import cjcj::utils.Stoi
import std.unittest.*
import std.unittest.testmacro.*

// Verbatim copy of the pre-change decimal round-trip encoder; the fast path must match it exactly.
private func ReferenceTreeIdSuffix(decimal: String): String {
    let base62Chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    for (ch in decimal.toArray()) {
        if (!IsDigit(ch)) {
            return ""
        }
    }
    if (let Some(parsed) <- Stoi(decimal)) {
        var num = parsed - 1
        if (num < 0) {
            return MANGLE_WILDCARD_PREFIX
        }
        var base62 = if (num > 0) { "" } else { "0" }
        while (num > 0) {
            let idx = num % base62Chars.size
            base62 = base62Chars[idx..idx + 1] + base62
            num /= base62Chars.size
        }
        return base62 + MANGLE_WILDCARD_PREFIX
    }
    return ""
}

@Test
public class CompressionTreeIdTest {
    @TestCase
    public func SuffixMatchesDecimalRoundTrip(): Unit {
        for (id in 0..20000) {
            @Expect(CompressedTreeIdSuffix(id), ReferenceTreeIdSuffix("${id}"))
        }
        for (id in [238327, 238328, 238329, 14776336, 916132832, 2147483646, 2147483647, 2147483648,
            56800235584, Int64.Max]) {
            @Expect(CompressedTreeIdSuffix(id), ReferenceTreeIdSuffix("${id}"))
        }
        @Expect(CompressedTreeIdSuffix(-1), "")
        @Expect(CompressedTreeIdSuffix(Int64(Int32.Max) + 1), "")
    }

    @TestCase
    public func SuffixKnownValues(): Unit {
        @Expect(CompressedTreeIdSuffix(0), MANGLE_WILDCARD_PREFIX)
        @Expect(CompressedTreeIdSuffix(1), "0" + MANGLE_WILDCARD_PREFIX)
        @Expect(CompressedTreeIdSuffix(11), "A" + MANGLE_WILDCARD_PREFIX)
        @Expect(CompressedTreeIdSuffix(62), "z" + MANGLE_WILDCARD_PREFIX)
        @Expect(CompressedTreeIdSuffix(63), "10" + MANGLE_WILDCARD_PREFIX)
        @Expect(CompressedTreeIdSuffix(3845), "100" + MANGLE_WILDCARD_PREFIX)
    }

    @TestCase
    public func RecursionHelperSingleProbeSemantics(): Unit {
        let map = HashMap<String, Int64>()
        let mid = IntRef(0)
        let out = StringRef("")
        let longName = "15VeryLongEntityName"
        @Expect(RecursionHelper(longName, map, midRef: mid, compressedRef: out, isReplaced: false), false)
        @Expect(out.value, longName)
        @Expect(mid.value, 1)
        @Expect(RecursionHelper("", map, midRef: mid, compressedRef: out, isReplaced: false), false)
        @Expect(RecursionHelper("3abc", map, midRef: mid, compressedRef: out, isReplaced: true), false)
        @Expect(out.value, longName)
        @Expect(mid.value, 2)
        @Expect(RecursionHelper(longName, map, midRef: mid, compressedRef: out, isReplaced: true), false)
        @Expect(out.value, longName)
        @Expect(RecursionHelper(longName, map, midRef: mid, compressedRef: out, isReplaced: false), true)
        @Expect(out.value, longName + MANGLE_COMPRESSED_PREFIX + MANGLE_WILDCARD_PREFIX)
        @Expect(RecursionHelper("3abc", map, midRef: mid, compressedRef: out, isReplaced: false), true)
        @Expect(mid.value, 2)
    }
}
