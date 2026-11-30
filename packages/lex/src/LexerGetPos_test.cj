package cjcj::lex

import cjcj::basic.{DiagnosticEngine, SourceManager}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

// Reference oracle: the pre-optimization GetPos line scan (linear from index 0).
private func lineIndexOracle(lineOffsets: ArrayList<Int64>, offset: Int64): Int64 {
    var idx: Int64 = 0
    while (idx + 1 < lineOffsets.size && lineOffsets[idx + 1] <= offset) {
        idx++
    }
    return idx
}

// Deterministic xorshift PRNG so the test is reproducible without std.random.
private class GetPosLcg {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    func next(bound: Int64): Int64 {
        // xorshift64: shifts/xor only, so no checked-arithmetic overflow
        state = state ^ (state << 13)
        state = state ^ (state >> 7)
        state = state ^ (state << 17)
        return Int64(state % UInt64(bound))
    }
}

private func makeOffsets(rng: GetPosLcg, lines: Int64): ArrayList<Int64> {
    let offsets = ArrayList<Int64>()
    offsets.add(0)
    var cur: Int64 = 0
    var i: Int64 = 1
    while (i < lines) {
        cur += 1 + rng.next(40)
        offsets.add(cur)
        i++
    }
    return offsets
}

// Checks one query both with a hint carried over from the previous query (as GetPos
// does) and with adversarial hints, against the oracle. Returns the new cursor.
private func checkQuery(offsets: ArrayList<Int64>, offset: Int64, hint: Int64): Int64 {
    let expected = lineIndexOracle(offsets, offset)
    let got = lineIndexForOffset(offsets, offset, hint)
    @Expect(got, expected)
    @Expect(lineIndexForOffset(offsets, offset, 0), expected)
    @Expect(lineIndexForOffset(offsets, offset, -1), expected)
    @Expect(lineIndexForOffset(offsets, offset, offsets.size), expected)
    @Expect(lineIndexForOffset(offsets, offset, offsets.size - 1), expected)
    return got
}

@Test
public class LexerGetPosTest {
    @TestCase
    func monotonicForwardEveryOffset(): Unit {
        let rng = GetPosLcg(12345)
        for (lines in [1, 2, 3, 7, 64, 513]) {
            let offsets = makeOffsets(rng, lines)
            let last = offsets[offsets.size - 1]
            var hint: Int64 = 0
            var off: Int64 = 0
            while (off <= last + 3) {
                hint = checkQuery(offsets, off, hint)
                off++
            }
        }
    }

    @TestCase
    func randomBackwardAndJumps(): Unit {
        let rng = GetPosLcg(987654321)
        let offsets = makeOffsets(rng, 300)
        let last = offsets[offsets.size - 1]
        var hint: Int64 = 0
        var i: Int64 = 0
        while (i < 5000) {
            hint = checkQuery(offsets, rng.next(last + 5), hint)
            i++
        }
    }

    @TestCase
    func exactLineStartsAndNeighbours(): Unit {
        let rng = GetPosLcg(42)
        let offsets = makeOffsets(rng, 200)
        var hint: Int64 = 0
        // forward over every line start and its neighbours, then backward
        for (k in 0..offsets.size) {
            let start = offsets[k]
            hint = checkQuery(offsets, start - 1, hint)
            hint = checkQuery(offsets, start, hint)
            hint = checkQuery(offsets, start + 1, hint)
        }
        var k = offsets.size - 1
        while (k >= 0) {
            hint = checkQuery(offsets, offsets[k], hint)
            hint = checkQuery(offsets, offsets[k] - 1, hint)
            k--
        }
    }

    @TestCase
    func singleLineAndAdjacentLines(): Unit {
        let one = ArrayList<Int64>()
        one.add(0)
        @Expect(lineIndexForOffset(one, 0, 0), 0)
        @Expect(lineIndexForOffset(one, 10, 0), 0)
        // consecutive one-byte lines ("\n\n\n...")
        let dense = ArrayList<Int64>()
        for (v in 0..50) {
            dense.add(v)
        }
        var hint: Int64 = 0
        for (off in 0..55) {
            hint = checkQuery(dense, off, hint)
        }
        for (off in 0..55) {
            hint = checkQuery(dense, 54 - off, hint)
        }
    }

    // End-to-end: token positions from the lexer must match line/column computed
    // directly from the source text (LF, CRLF, blank lines, trailing newline / EOF).
    @TestCase
    func lexerTokenPositionsMatchSourceOracle(): Unit {
        let sources = [
            "a\nbb\n\nccc dd\n  e",
            "a\r\nbb\r\n\r\nccc dd\r\n  e\r\n",
            "x",
            "\n\n\nfoo bar\n",
            "let a = 1\nlet b = 2\n// c\nlet c = a + b\n"
        ]
        for (src in sources) {
            let lexer = Lexer(src, DiagnosticEngine(), SourceManager())
            let bytes = src.toArray()
            // line starts of the source text
            let starts = ArrayList<Int64>()
            starts.add(0)
            for (i in 0..bytes.size) {
                if (bytes[i] == b'\n') {
                    starts.add(i + 1)
                }
            }
            var count: Int64 = 0
            while (count < 200) {
                let tok = lexer.Next()
                if (tok.kind == TokenKind.END) {
                    break
                }
                if (tok.kind == TokenKind.NL || tok.kind == TokenKind.COMMENT) {
                    count++
                    continue
                }
                // find the first occurrence offset of the token text at its reported line
                let line = tok.Begin().line
                let col = tok.Begin().column
                @Expect(line >= 1 && line <= starts.size, true)
                let off = starts[line - 1] + col - 1
                @Expect(off >= 0 && off + tok.Value().size <= bytes.size, true)
                if (off >= 0 && off + tok.Value().size <= bytes.size) {
                    @Expect(String.fromUtf8(bytes[off..off + tok.Value().size]), tok.Value())
                }
                count++
            }
        }
    }
}
