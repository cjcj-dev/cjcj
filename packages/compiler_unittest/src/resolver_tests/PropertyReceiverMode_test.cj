package cjcj::compiler_unittest.resolver_tests

import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::sema.TypeManager
import cjcj::option.OutputMode
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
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

    @TestCase
    public func overloadedFunctorCallCanReadArrayProperty(): Unit {
        let result = CompileResolverSource("""
            public class Functor {
                public operator func ()(value: Int64): Array<Int64> { [value] }
            }
            public func check(f: Functor): Int64 { f(1).size }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    @TestCase
    public func spawnAndGlobalArrayPropertiesRemainOrdinary(): Unit {
        let result = CompileResolverSource("""
            extend Range<Int64> {
                public prop marker: Int64 { get() { 1 } }
            }
            let G = [-1.0, 1.0]
            public func check(): Int64 {
                let a = G.size
                let b = (0..10).marker
                let c = (spawn { 1 }).thread
                a + b + c
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    @TestCase
    public func lambdaFloatParameterAcceptsLocalQuestionTarget(): Unit {
        let result = CompileResolverSource("""
            public func check(): Float64 {
                let f: (Float64 @local?) -> Float64 = { x: Float64 => x + 1.0 }
                f(1.0)
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    @TestCase
    public func enumSomePreservesLocalPayloadMode(): Unit {
        let result = CompileResolverSource("""
            public class Box {
                public init() {}
                public prop size: Int64 { get() { 1 } }
            }
            public func check(box: Box @local!): ?Box @local? { Some(box) }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
    }

    @TestCase
    public func invalidTypeIsModalCopy(): Unit {
        let tm = TypeManager()
        @Expect(tm.IsModalCopyType(TypeManager.GetInvalidTy()), true)
    }

    @TestCase
    public func nonLocalClientChoosesOrdinaryImportedProperty(): Unit {
        let library = CompileResolverSource("""
            package modalproperty
            public class Box {
                public init() {}
                public prop value: Bool { get() { false } }
                public prop value: Bool @local? { get() { true } }
            }
            """, localMode: true, stage: CompileStage.MANGLING, outputMode: OutputMode.CJO)
        @Assert(library.ok)
        let root = Directory.createTemp(".").toString()
        try {
            FSFile.writeTo(root + "/modalproperty.cjo", library.instance.ExportAST(false, RequireFirstPackage(library)))
            let client = CompileResolverSource("""
                import modalproperty.Box
                public func check(box: Box): Bool { box.value }
                """, localMode: false, stage: CompileStage.SEMA, importPath: root)
            @Assert(client.ok)
            @Expect(client.diag.GetErrorCount(), 0u64)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
