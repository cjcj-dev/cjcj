package cjcj::compiler_unittest

import cjcj::chir.{ARENA_INVALID_ID, Attribute, AttributeIndex, FuncKind, FuncKindIndex, IsVoid, ReturnTypeOf}
import cjcj::frontend.CompileStage
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class ConstructorReceiverPipelineTest {
    @TestCase
    public func managedConstructorABIFlowsThroughRealFrontend(): Unit {
        let result = CompileSource("""
            package receiver_pipeline
            public open class Base {
                public var value: Int64 = 0
                public init(v: Int64) { value = v }
                public func read(): Int64 { value }
            }
            public class Derived <: Base {
                public init(v: Int64) { super(v); value = value + 1 }
                public init() { this(40) }
                ~init() {}
            }
            public struct Control {
                public let value: Int64
                public init(v: Int64) { value = v }
            }
            public func build(): Int64 { Derived().read() + Control(1).value }
            public func root(): Object { Object() }
            """, stage: CompileStage.CHIR)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
        let data = result.instance.chirData.getOrThrow()
        let packages = data.GetAllArenaPackages()
        @Assert(packages.size == 1)
        let arena = data.GetCurrentArenaPackage().getOrThrow()
        var baseConstructors = 0
        var derivedConstructors = 0
        var structConstructors = 0
        let types = arena.typeArena
        for (id in 0..arena.FunctionCount()) {
            let fn = types.ReadFunction(id)
            if (fn.owner == ARENA_INVALID_ID || (fn.attrBits & (1u64 << UInt64(AttributeIndex(Attribute.STATIC)))) != 0) {
                continue
            }
            let classCtor = fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))
            let structCtor = fn.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))
            if (!classCtor && !structCtor) { continue }
            let owner = types.ReadString(types.ReadDefinition(fn.owner).sourceName)
            let resultType = ReturnTypeOf(types, fn.signature)
            if (owner == "Base" || owner == "Derived") {
                @Expect(classCtor)
                @Expect(!IsVoid(types, resultType))
                @Expect(resultType, types.TypeArgument(fn.signature, 0))
                let body = arena.GetBody(id).getOrThrow()
                @Expect(body.ReadGroup(body.RootGroup()).returnValue != ARENA_INVALID_ID)
                if (owner == "Base") { baseConstructors++ } else { derivedConstructors++ }
            } else if (owner == "Control") {
                @Expect(structCtor)
                @Expect(IsVoid(types, resultType))
                structConstructors++
            }
        }
        @Expect(baseConstructors, 1)
        @Expect(derivedConstructors, 2)
        @Expect(structConstructors, 1)
    }
}
