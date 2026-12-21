package cjcj::compiler_unittest.resolver_tests

import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class PropertyReceiverModeTest {
    @TestCase
    public func arrayLiteralExpressionsCanReadOrdinaryProperty(): Unit {
        let result = CompileResolverSource("""
            extend<T> Array<T> {
                public prop mySize: Int64 { get() { 1 } }
            }
            public func check(): Int64 {
                let w = 1.0
                let posData = [-w, w / 2.0]
                posData.mySize + posData.size
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    @TestCase
    public func arrayLiteralExpressionsCanReadArraySize(): Unit {
        let result = CompileResolverSource("""
            public func check(): Int64 {
                let w = 1.0
                let posData = [-w, w / 2.0]
                let positions = Array<Float64>(posData.size, { i => Float64(i) })
                positions.size
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }
}
