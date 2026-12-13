package cjcj::chir.bchir

import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BCHIRLinkerTest {
    // BCHIRLinker.cpp:22-36 starts an empty definition with Push(JUMP).
    // Run with cjpm test -g so BCHIR.cpp:55-59's strict Resize contract is active.
    @TestCase
    public func constEvalStartsWithJump(): Unit {
        let linker = BCHIRLinker()
        let values = linker.RunForConstEval(ArrayList<BCHIR>())
        let code = linker.GetLinkedBCHIR().GetLinkedByteCode()
        @Expect(values.isEmpty(), true)
        @Expect(code.Size() > 0, true)
        @Expect(code.Get(0), OpCodeIndex(OpCode.JUMP))
        @Expect(code.Get(code.Size() - 1), OpCodeIndex(OpCode.EXIT))
    }

    @TestCase
    public func definitionStillSupportsStrictGrowth(): Unit {
        let code = BCHIRLinker().GetLinkedBCHIR().GetLinkedByteCode()
        code.PushOp(OpCode.JUMP)
        code.Resize(3)
        @Expect(code.Size(), 3)
        @Expect(code.Get(0), OpCodeIndex(OpCode.JUMP))
        @Expect(code.Get(1), 0)
        @Expect(code.Get(2), 0)
    }

    @TestCase
    public func structuralKeysSurviveArenaChanges(): Unit {
        let pkg = BCHIR()
        let compiler = CHIR2BCHIR(pkg, BasicSourceManager())
        let first = ChirTypeArena()
        let intTy = ArenaPrimitive(first, TypeKind.TYPE_INT64)
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))
        array.auxBits = 2
        let raw = first.InternType(array, [intTy])
        @Expect(compiler.GetTypeIdx(first, raw), 0)
        @Expect(compiler.GetTypeIdx(first, intTy), 1)
        @Expect(compiler.GetTypeIdx(first, raw), 0)

        let second = ChirTypeArena()
        @Expect(compiler.GetTypeIdx(second, ArenaPrimitive(second, TypeKind.TYPE_UNIT)), 2)
        let otherInt = ArenaPrimitive(second, TypeKind.TYPE_INT64)
        @Expect(compiler.GetTypeIdx(second, second.InternType(array, [otherInt])), 0)
        array.auxBits = 1
        @Expect(compiler.GetTypeIdx(second, second.InternType(array, [otherInt])), 3)
        array.modal = 1
        @Expect(compiler.GetTypeIdx(second, second.InternType(array, [otherInt])), 4)
        @Expect(pkg.GetTypes().size, 5)
    }

    @TestCase
    public func cApplyRemapsReturnAndParameterAcrossPackages(): Unit {
        let types = ChirTypeArena()
        let arg = ArenaPrimitive(types, TypeKind.TYPE_INT64)
        let unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        var signature = TypeSlot()
        signature.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        signature.flags = 2
        let callback = types.InternType(signature, [arg, unit])
        signature.flags = 0
        var fn = FuncSlot()
        fn.name = types.strings.Intern("@call")
        fn.signature = types.InternType(signature, [callback, arg, unit])
        fn.defined = true
        let body = ChirFuncArena(types, functionId: types.AddFunction(fn))
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let params = [body.CreateValue(ARENA_PARAMETER, callback, meta: 0), body.CreateValue(ARENA_PARAMETER, arg, meta: 1)]
        body.SetGroupParameters(group, params)
        body.AppendExpr(entry, ExprKind.APPLY, params, result: body.CreateValue(ARENA_LOCAL, unit),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        body.AppendExpr(entry, ExprKind.EXIT, [])

        let pkg = BCHIR()
        let code = ChirArena2BCHIR(pkg, BasicSourceManager()).TranslateFunction(body)
        let prior = BCHIR()
        CHIR2BCHIR(prior, BasicSourceManager()).GetTypeIdx(types, arg)
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([prior, pkg.Clone()]))
        @Expect(linked.GetTypes().size, 2)
        @Expect(pkg.GetTypes()[1], prior.GetTypes()[0])
        CheckCApply(code, 0, 1)
        CheckCApply(linked.GetLinkedByteCode(), 1, 0)
    }

    private func CheckCApply(code: BCHIRDefinition, ret: Int64, arg: Int64): Unit {
        for (i in 0..code.Size()) {
            if (code.Get(i) == OpCodeIndex(OpCode.CAPPLY)) {
                @Expect(code.Get(i + 1), 1)
                @Expect(code.Get(i + 2), ret)
                @Expect(code.Get(i + 3), arg)
                return
            }
        }
        @Fail("missing CAPPLY")
    }

    @TestCase
    public func extensionVtableUsesDispatchSpelling(): Unit {
        let types = ChirTypeArena()
        let intTy = ArenaPrimitive(types, TypeKind.TYPE_INT64)
        let unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        var tuple = TypeSlot()
        tuple.kind = UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))
        tuple.modal = 2
        let target = types.InternType(tuple, [intTy, ArenaRefType(types, intTy)])
        var signature = TypeSlot()
        signature.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        signature.flags = 3
        let callback = types.InternType(signature, [intTy, unit])
        signature.flags = 0
        var fn = FuncSlot()
        fn.name = types.strings.Intern("@impl")
        fn.signature = types.InternType(signature, [target, callback, target, unit])
        var method = ArenaVirtualMethodSlot()
        method.name = types.strings.Intern("visit")
        method.signature = fn.signature
        method.implementation = types.AddFunction(fn)
        var table = ArenaVTableSlot()
        table.methods = types.StoreDeclarationIds([types.AddVirtualMethod(method)])
        var ext = DefSlot()
        ext.kind = 3
        ext.extendedType = target
        ext.vtables = types.StoreDeclarationIds([types.AddVTable(table)])
        let wire = ChirArenaWirePackage("test", types, [], definitions: [types.ReserveDefinition(ext)])
        let pkg = BCHIR()
        CHIR2BCHIR.CompilePackage(wire, pkg, BasicSourceManager(), forConstEval: true)
        let info = pkg.GetSClass("Tuple(Int64,Int64&) @local!").getOrThrow()
        @Expect(info.vtable["visit(CFunc<(Int64, ...) -> Unit> Tuple(Int64,Int64&) @local! )"], "impl")
    }
}
