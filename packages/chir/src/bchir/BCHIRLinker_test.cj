package cjcj::chir.bchir

import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BCHIRLinkerTest {
    @TestCase
    public func cloneBeforeLinkingHasIndependentEmptyCode(): Unit {
        let original = BCHIR()
        let copy = original.Clone().GetLinkedByteCode()
        @Expect(copy.Size(), 0)
        copy.PushOp(OpCode.EXIT)
        @Expect(original.GetLinkedByteCode().Size(), 0)
    }

    @TestCase
    public func clonePreservesLinkedDefinitionAndAnnotations(): Unit {
        let original = BCHIR()
        let code = original.GetLinkedByteCode()
        code.PushOp(OpCode.EXIT)
        code.SetNumLVars(3)
        code.AddMangledNameAnnotation(0, "entry")
        code.AddCodePositionAnnotation(0, BCHIRCodePosition(1, 2, 3))
        let copy = original.Clone().GetLinkedByteCode()
        code.SetOp(0, OpCode.ABORT)
        code.AddMangledNameAnnotation(0, "changed")
        code.AddCodePositionAnnotation(0, BCHIRCodePosition(4, 5, 6))
        @Expect(copy.Get(0), OpCodeIndex(OpCode.EXIT))
        @Expect(copy.GetNumLVars(), 3)
        @Expect(copy.GetMangledNameAnnotation(0), "entry")
        let pos = copy.GetCodePositionAnnotation(0).getOrThrow()
        @Expect(pos.fileID, 1)
        @Expect(pos.line, 2)
        @Expect(pos.column, 3)
    }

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
    public func structuralKeysIncludeOrderedArguments(): Unit {
        let compiler = CHIR2BCHIR(BCHIR(), BasicSourceManager())
        let types = ChirTypeArena()
        let intTy = ArenaPrimitive(types, TypeKind.TYPE_INT64)
        let boolTy = ArenaPrimitive(types, TypeKind.TYPE_BOOLEAN)
        for ((kind, size) in [(TypeKind.TYPE_RAWARRAY, 1u64), (TypeKind.TYPE_VARRAY, 4u64),
            (TypeKind.TYPE_CPOINTER, 0u64), (TypeKind.TYPE_BOXTYPE, 0u64)]) {
            var row = TypeSlot()
            row.kind = UInt8(TypeKindIndex(kind))
            row.auxBits = size
            let index = compiler.GetTypeIdx(types, types.InternType(row, [intTy]))
            @Expect(compiler.GetTypeIdx(types, types.InternType(row, [boolTy])) != index)
            if (kind == TypeKind.TYPE_VARRAY) {
                row.auxBits = 8
                @Expect(compiler.GetTypeIdx(types, types.InternType(row, [intTy])) != index)
            }
        }
        for (kind in [TypeKind.TYPE_TUPLE, TypeKind.TYPE_FUNC]) {
            var row = TypeSlot()
            row.kind = UInt8(TypeKindIndex(kind))
            let index = compiler.GetTypeIdx(types, types.InternType(row, [intTy, boolTy]))
            @Expect(compiler.GetTypeIdx(types, types.InternType(row, [boolTy, boolTy])) != index)
            @Expect(compiler.GetTypeIdx(types, types.InternType(row, [intTy, intTy])) != index)
            @Expect(compiler.GetTypeIdx(types, types.InternType(row, [boolTy, intTy])) != index)
        }
    }

    @TestCase
    public func namedGenericsMatchByNameAndModalAcrossArenas(): Unit {
        let compiler = CHIR2BCHIR(BCHIR(), BasicSourceManager())
        let first = ChirTypeArena()
        first.strings.Intern("unrelated")
        var generic = TypeSlot()
        generic.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        generic.nameId = first.strings.Intern("T")
        generic.binderId = first.ReserveBinder()
        let index = compiler.GetTypeIdx(first, first.InternType(generic, []))

        let second = ChirTypeArena()
        generic.nameId = second.strings.Intern("U")
        generic.binderId = second.ReserveBinder()
        @Expect(compiler.GetTypeIdx(second, second.InternType(generic, [])) != index)
        let source = second.strings.Intern("source")
        generic.nameId = second.strings.Intern("T")
        generic.binderId = second.ReserveBinder()
        @Expect(compiler.GetTypeIdx(second, second.InternType(generic, [])), index)
        generic.auxBits = UInt64(source)
        @Expect(compiler.GetTypeIdx(second, second.InternType(generic, [])), index)
        generic.modal = 1
        @Expect(compiler.GetTypeIdx(second, second.InternType(generic, [])) != index)
    }

    @TestCase
    public func unnamedGenericsKeepBinderIdentity(): Unit {
        let compiler = CHIR2BCHIR(BCHIR(), BasicSourceManager())
        let types = ChirTypeArena()
        var generic = TypeSlot()
        generic.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        generic.binderId = types.ReserveBinder()
        let first = compiler.GetTypeIdx(types, types.InternType(generic, []))
        generic.binderId = types.ReserveBinder()
        let second = compiler.GetTypeIdx(types, types.InternType(generic, []))
        @Expect(first != second)
        generic.nameId = types.strings.Intern("")
        @Expect(compiler.GetTypeIdx(types, types.InternType(generic, [])), second)
        generic.binderId = types.ReserveBinder()
        @Expect(compiler.GetTypeIdx(types, types.InternType(generic, [])) != second)
    }

    @TestCase
    public func nominalDispatchStripsPrefixesAndKeysIncludePackage(): Unit {
        let compiler = CHIR2BCHIR(BCHIR(), BasicSourceManager())
        for ((kind, defKind, name, expected) in [
            (TypeKind.TYPE_STRUCT, CustomDefKind.TYPE_STRUCT, "_Point", "Point"),
            (TypeKind.TYPE_CLASS, CustomDefKind.TYPE_CLASS, "@Node", "Node"),
            (TypeKind.TYPE_ENUM, CustomDefKind.TYPE_ENUM, "_Color", "Color")
        ]) {
            let types = ChirTypeArena()
            var def = DefSlot()
            def.kind = UInt8(CustomDefKindIndex(defKind))
            def.name = types.strings.Intern(name)
            def.packageName = types.strings.Intern("left")
            var row = TypeSlot()
            row.kind = UInt8(TypeKindIndex(kind))
            row.defId = types.ReserveDefinition(def)
            let index = compiler.GetTypeIdx(types, types.InternType(row, []))
            let wire = ChirArenaWirePackage("left", types, [], definitions: [row.defId])
            let pkg = BCHIR()
            CHIR2BCHIR.CompilePackage(wire, pkg, BasicSourceManager())
            @Expect(pkg.GetSClass(expected).isSome())
            @Expect(pkg.GetSClass(name).isNone())

            let other = ChirTypeArena()
            def.name = other.strings.Intern(name)
            def.packageName = other.strings.Intern("right")
            row.defId = other.ReserveDefinition(def)
            @Expect(compiler.GetTypeIdx(other, other.InternType(row, [])) != index)
        }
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
        var pointer = TypeSlot()
        pointer.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CPOINTER))
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.auxBits = 4
        let pointers = types.InternType(array, [types.InternType(pointer, [intTy])])
        var box = TypeSlot()
        box.kind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
        let boxed = types.InternType(box, [pointers])
        var signature = TypeSlot()
        signature.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        signature.flags = 3
        let callback = types.InternType(signature, [intTy, unit])
        signature.flags = 0
        var fn = FuncSlot()
        fn.name = types.strings.Intern("@impl")
        fn.signature = types.InternType(signature, [target, callback, target, boxed, unit])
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
        let key = "visit(CFunc<(Int64, ...) -> Unit> Tuple(Int64,Int64&) @local! Box<VArray<CPointer<Int64>, $4>> )"
        @Expect(info.vtable[key], "impl")
    }
}
