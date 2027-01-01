package cjcj::lex

import cjcj::basic.{DiagnosticEngine, GetHash, Position, SourceManager, repeatString}
import cjcj::utils.{FileUtil, HashString64, IsCangjieIdentifier}
import std.env.getVariable
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

private func measureHotPath(name: String, count: Int64, run: (Int64) -> Int64): Unit {
    var checksum: Int64 = 0
    let start = MonoTime.now()
    for (i in 0..count) {
        checksum += run(i)
    }
    let elapsed = (MonoTime.now() - start).toMicroseconds()
    println("${name} iterations=${count} us=${elapsed} checksum=${checksum}")
}

private func measureTokenization(name: String, line: String): Unit {
    let input = repeatString(line, 256)
    let diag = DiagnosticEngine()
    let sm = SourceManager()
    measureHotPath(name, 64) { _ =>
        let lexer = Lexer(input, diag, sm)
        var total: Int64 = 0
        var token = lexer.NextView()
        while (token.kind != TokenKind.END) {
            total += TokenKindIndex(token.kind) + token.End().column
            token = lexer.NextView()
        }
        total
    }
}

// Opt in with CJCJ_BENCH_HOTPATH=1 and cjpm test --show-all-output.
// Report checksums alongside timings; wall-clock time is not a unit test assertion.
@Test
func compilerHotPaths(): Unit {
    if ((getVariable("CJCJ_BENCH_HOTPATH") ?? "") != "1") { return }
    let sm = SourceManager()
    let line = "public func combineValues(left: Int64, right: Int64) { return left + right }\r\n"
    let id = sm.AddSource("example.cj", repeatString(line, 256))
    let source = sm.GetSource(id)
    let paths = ["/project/compiler/src/example.cj", "lib/unicode/测试.cj", "./a///b//c.cj"]
    let names = ["value", "_input42", "public", "if", "测试_2", "not-valid"]
    measureHotPath("positions", 10000) { i => source.PosToOffset(Position(id, i % 256 + 1, i % 80 + 1)) }
    measureHotPath("lineEnds", 1000) { i => sm.GetLineEnd(Position(id, i % 256 + 1, 1)) + source.GetEndPos().line }
    measureHotPath("paths", 150000) { i => FileUtil.Normalize(paths[i % paths.size]).size }
    measureHotPath("hash", 300000) { i => Int64(GetHash(paths[i % paths.size]) & 0xffffu64) }
    measureHotPath("hashString64", 100000) { i => HashString64(paths[i % paths.size]).size }
    measureHotPath("identifiers", 150000) { i => if (IsCangjieIdentifier(names[i % names.size], true)) { 1 } else { 0 } }
    measureTokenization("mixedLex", line)
    measureTokenization("unicodeLex", "let 变量名 = café + 计算值\n")
    measureTokenization("stringLex", "let message = \"" + repeatString("plain text ", 32) + "\"\n")
}
