package cjcj::basic

import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DiagnosticTablesTest {
    @TestCase
    func concurrentReadersInitializeATableOnce(): Unit {
        let calls = AtomicInt64(0)
        let table = DiagnosticTable({ =>
            calls.fetchAdd(1)
            [ErrorData(message: "ready")]
        })
        @Expect(calls.load(), 0)
        let first = spawn { => table[0] }
        let second = spawn { => table[0] }
        let firstValue = first.get()
        @Expect(firstValue.message, "ready")
        @Expect(refEq(firstValue, second.get()))
        @Expect(refEq(firstValue, table.Get()[0]))
        @Expect(calls.load(), 1)
    }
}
