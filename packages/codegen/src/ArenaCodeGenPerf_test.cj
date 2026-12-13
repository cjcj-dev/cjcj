package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_LITERAL, ARENA_LOCAL, Attribute, AttributeIndex, ExprKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaCodeGenPerfTest {
    private func Options(): GlobalOptions {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        return options
    }

    @TestCase
    func emissionMapsOnlyLiveValuesAndBlocks(): Unit {
        let c = CGFixture("arena_bridge_perf")
        let pkg = c.pkg
        let int = c.GetInt64Ty()
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([int]), int), "live", packageName: pkg.name)
        let param = fn.Param(int, INVALID_LOCATION)
        let entry = CGGroup(fn).Block()
        entry.group.body.SetBlockAttributes(entry.id, 1u64 << UInt64(AttributeIndex(Attribute.INITIALIZER)), 0)
        let slot = entry.Allocate(c.GetRefTy(int), int)
        slot.ReturnSlot()
        entry.Constant(int, 1u64)
        entry.Store(param, slot)
        entry.Exit()

        let arena = FrozenPackage(pkg)
        let id = fn.id
        let reader = arena.GetBody(id).getOrThrow()
        reader.Unfreeze()
        let root = reader.ReadGroup(reader.RootGroup())
        let block = reader.ReadBlock(root.entry)
        let literalExpr = reader.ReadLink(block.firstExpr).next
        let liveLiteral = reader.Operand(literalExpr, 0)
        let constant = reader.ReadValue(liveLiteral)
        let deadStart = reader.ValueCount()
        for (_ in 0..1024) {
            let input = reader.CreateValue(ARENA_LITERAL, constant.typeId, meta: constant.meta)
            let result = reader.CreateValue(ARENA_LOCAL, constant.typeId)
            let removed = reader.InsertBefore(block.lastExpr, ExprKind.CONSTANT, [input], result: result)
            reader.RemoveExpr(removed)
        }
        let deadGroup = reader.CreateGroup()
        let detached = reader.CreateBlock(deadGroup)
        reader.RemoveBlock(detached)
        reader.RemoveGroup(deadGroup)
        reader.Freeze(verify: true)

        let context = TestCodeGenContext(arena, Options(), false, DiagnosticEngine())
        let part = SubCHIRPackage(1)
        part.AddFunction(fn)
        let cgMod = CGModule(part, context)
        try {
            cgMod.WithArenaBody(fn, reader, { body =>
                @Expect(body.ParameterAt(0).state.function.id == reader.FunctionId())
                @Expect(body.ParameterAt(0).TestAttr(Attribute.READONLY))
                @Expect(body.ReturnValue().getOrThrow().IsRetValue())
                @Expect(body.ReturnValue().getOrThrow().DefExpr().getOrThrow() == body.ExpressionAt(block.firstExpr))
                @Expect(body.ValueAt(block.value).TestAttr(Attribute.INITIALIZER))
                @Expect(body.ValueAt(liveLiteral) == body.ExpressionAt(literalExpr).Operand(0))
                // The load tables stay unallocated until a Debug node writes a slot.
                let slotOwner = body.ParameterAt(0)
                @Expect(body.hasValuesToLoad, false)
                @Expect(body.hasBoxedValuesToLoad, false)
                @Expect(cgMod.GetValuesToLoad(slotOwner).isNone())
                @Expect(cgMod.GetBoxedValuesToLoad(slotOwner).isNone())
                @Expect(body.hasValuesToLoad, false)
                @Expect(body.hasBoxedValuesToLoad, false)
                EmitFunctionIR(cgMod, fn)
                @Expect(body.mappedBlocks[Int64(root.entry)].isSome())
                @Expect(body.mappedBlocks[Int64(detached)].isNone())
                for (i in deadStart..reader.ValueCount()) { @Expect(body.mappedValues[Int64(i)].isNone()) }
                cgMod.SetValuesToLoad(slotOwner, LLVMNullType(), LLVMNullValue())
                @Expect(body.hasValuesToLoad, true)
                @Expect(cgMod.GetValuesToLoad(slotOwner).isSome())
                cgMod.SetBoxedValuesToLoad(slotOwner, LLVMNullType(), LLVMNullValue())
                @Expect(body.hasBoxedValuesToLoad, true)
                @Expect(cgMod.GetBoxedValuesToLoad(slotOwner).isSome())
                ()
            })
            cgMod.FinalizeDebugInfo()
            let verified = VerifyModule(cgMod.GetLLVMModule().getOrThrow())
            if (!verified.ok) { @Fail(verified.message) }
            @Expect(!arena.HasBody(id))
        } finally { cgMod.Clear() }
    }

    @TestCase
    func constraintPresenceMatchesEmittedDiagnostics(): Unit {
        for (constrained in [false, true]) {
            let c = CGFixture("arena_bridge_constraints")
            let pkg = c.pkg
            let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetUnitTy()), "probe", packageName: pkg.name)
            if (constrained) {
                fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
                fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            }
            let block = CGGroup(fn).Block()
            let obj = c.CreateClassDef(pkg.name, "Container")
            pkg.definitions.add(obj.id)
            let ty = c.GetClassTy(obj, ArrayList<ArenaTypeRef>())
            obj.SetType(ty)
            let refTy = c.GetRefTy(ty)
            obj.AddField("child", refTy)
            let alloc = block.Allocate(refTy, ty)
            block.StoreElementRef(alloc, alloc, ArrayList<UInt64>([0]))
            block.Exit()
            let diag = DiagnosticEngine().ForkForBody()
            let context = TestCodeGenContext(FrozenPackage(pkg), Options(), false, diag)
            @Expect(context.arenaNoHeapAllocChecker.HasConstraints(), constrained)
            @Expect(context.arenaNoWriteBarrierRecChecker.HasConstraints(), constrained)
            let part = SubCHIRPackage(1)
            part.AddFunction(fn)
            let cgMod = CGModule(part, context)
            try {
                EmitFunctionIR(cgMod, fn)
                let reports = diag.TakeBodyEmissions()
                @Expect(reports.size, if (constrained) { 2i64 } else { 0i64 })
                @Expect(reports.any({ report => report.errorMessage.contains("NoHeapAlloc") }), constrained)
                @Expect(reports.any({ report => report.errorMessage.contains("NoWriteBarrierRec") }), constrained)
            } finally { cgMod.Clear() }
        }
    }

    @TestCase
    func declarationSyncPreservesCanonicalAndAliasedOperands(): Unit {
        for (aliased in [false, true]) {
            let c = CGFixture("arena_bridge_aliases")
            let pkg = c.pkg
            let signature = c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetUnitTy())
            let canonical = c.CreateFunction(signature, "canonical", rawMangledName: "symbol", packageName: "dep")
            let callee = if (aliased) {
                canonical.EnableAttr(Attribute.IMPORTED)
                canonical.Alias("alias")
            } else { canonical }
            let caller = c.CreateFunction(signature, "caller", packageName: pkg.name)
            let block = CGGroup(caller).Block()
            block.Apply(c.GetUnitTy(), callee)
            block.Exit()
            let types = pkg.typeArena
            let id = canonical.id
            let symbols = ArenaCGDeclarations(pkg)
            let body = pkg.GetBody(caller.id).getOrThrow()
            let operand = body.Operand(body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).firstExpr, 0)
            let name = body.ValueNames(operand)[0]
            @Expect(name != types.ReadFunction(id).name, aliased)
            @Expect(symbols.FunctionName(id, referenceName: name), callee.GetIdentifier())
        }
    }
}
