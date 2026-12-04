package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaCodeGenPerfTest {
    private func Entry(builder: CHIRBuilder, fn: Function): Block {
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        return builder.CreateBlock(group)
    }

    private func Options(): GlobalOptions {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        return options
    }

    @TestCase
    func emissionProjectsOnlyLiveValuesAndBlocks(): Unit {
        let c = CHIRContext()
        let builder = CHIRBuilder(c)
        let pkg = builder.CreatePackage("arena_bridge_perf")
        let int = c.GetInt64Ty()
        let fn = builder.CreateFunction(c.GetFuncTy(ArrayList<Type>([int]), int), "live", packageName: pkg.GetName())
        let param = builder.CreateParameter(int, INVALID_LOCATION, fn)
        param.EnableAttr(Attribute.READONLY)
        let entry = Entry(builder, fn)
        entry.EnableAttr(Attribute.INITIALIZER)
        let slot = builder.CreateAllocate(c.GetRefTy(int), int, entry)
        entry.AppendNonTerminatorExpression(slot)
        let ret = slot.GetResult().getOrThrow()
        fn.SetReturnValue(ret)
        let literal = builder.CreateConstant(int, IntLiteral(int, 1u64), entry)
        entry.AppendNonTerminatorExpression(literal)
        let copy = builder.CreateStore(param, ret, entry)
        entry.AppendNonTerminatorExpression(copy)
        entry.AppendTerminator(builder.CreateExit(None, entry))

        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let id = arena.FindFunctionId(fn).getOrThrow()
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

        let context = TestCodeGenContext(CHIRData(c, pkg), Options(), false, DiagnosticEngine(), arenaPackage: Some(arena))
        let part = SubCHIRPackage(1)
        part.AddFunction(fn)
        let cgMod = CGModule(part, context)
        try {
            cgMod.WithArenaBody(fn, reader, { body =>
                @Expect(refEq(body.ParameterAt(0).GetOwnerFunc().getOrThrow(), fn))
                @Expect(body.ParameterAt(0).TestAttr(Attribute.READONLY))
                @Expect(body.ReturnValue().getOrThrow().IsRetValue())
                @Expect(refEq(body.ReturnValue().getOrThrow().GetExpr().getOrThrow(), body.ExpressionAt(block.firstExpr)))
                @Expect(body.BlockAt(root.entry).TestAttr(Attribute.INITIALIZER))
                @Expect(body.IsValueDecoded(liveLiteral))
                @Expect(refEq(body.ValueAt(liveLiteral), body.ExpressionAt(literalExpr).GetOperand(0)))
                var decodedDead = 0
                for (i in deadStart..reader.ValueCount() where body.IsValueDecoded(reader.ValueIdAt(i))) {
                    decodedDead++
                }
                @Expect(decodedDead, 0)
                // The load tables stay unallocated until a Debug node writes a slot.
                let slotOwner = body.ParameterAt(0)
                @Expect(body.hasValuesToLoad, false)
                @Expect(body.hasBoxedValuesToLoad, false)
                @Expect(cgMod.GetValuesToLoad(slotOwner).isNone())
                @Expect(cgMod.GetBoxedValuesToLoad(slotOwner).isNone())
                @Expect(body.hasValuesToLoad, false)
                @Expect(body.hasBoxedValuesToLoad, false)
                EmitFunctionIR(cgMod, fn)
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
            let c = CHIRContext()
            let b = CHIRBuilder(c)
            let pkg = b.CreatePackage("arena_bridge_constraints")
            let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy()), "probe", packageName: pkg.GetName())
            if (constrained) {
                fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
                fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            }
            let block = Entry(b, fn)
            let obj = b.CreateClassDef(pkg.GetName(), "Container")
            pkg.AddClass(obj)
            let ty = c.GetClassTy(obj, ArrayList<Type>())
            obj.SetType(ty)
            let refTy = c.GetRefTy(ty)
            obj.AddInstanceVar(MemberVarInfo("child", refTy))
            let alloc = b.CreateAllocate(refTy, ty, block)
            let value = alloc.GetResult().getOrThrow()
            block.AppendNonTerminatorExpression(alloc)
            block.AppendNonTerminatorExpression(b.CreateStoreElementRef(value, value, ArrayList<UInt64>([0]), block))
            block.AppendTerminator(b.CreateExit(None, block))
            let diag = DiagnosticEngine().ForkForBody()
            let context = TestCodeGenContext(CHIRData(c, pkg), Options(), false, diag)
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
            let c = CHIRContext()
            let b = CHIRBuilder(c)
            let pkg = b.CreatePackage("arena_bridge_aliases")
            let signature = c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy())
            let canonical = b.CreateFunction(signature, "canonical", rawMangledName: "symbol", packageName: "dep")
            let callee = if (aliased) {
                canonical.EnableAttr(Attribute.IMPORTED)
                let alias = b.CreateFunction(signature, "alias", rawMangledName: "symbol", packageName: "dep")
                alias.EnableAttr(Attribute.IMPORTED)
                alias
            } else { canonical }
            let caller = b.CreateFunction(signature, "caller", packageName: pkg.GetName())
            let block = Entry(b, caller)
            block.AppendNonTerminatorExpression(b.CreateApply(c.GetUnitTy(), callee, FuncCallContext(), block))
            block.AppendTerminator(b.CreateExit(None, block))
            let arena = BuildArenaPhase5BPackage(pkg)
            let cold = CHIRBuilder(CHIRContext())
            let projected = cold.CreatePackage(pkg.GetName())
            SyncArenaDeclarationsToColdPackage(arena, projected, cold)
            let types = arena.typeArena
            let id = types.ImportFunctionDecl(canonical)
            let symbols = ArenaCodeGenSymbols(arena, projected, cold.context)
            let body = arena.GetBody(types.ImportFunctionDecl(caller)).getOrThrow()
            let operand = body.Operand(body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).firstExpr, 0)
            let name = body.ValueNames(operand)[0]
            @Expect(name != types.ReadFunction(id).name, aliased)
            @Expect(projected.TryGetGlobalFunc("@alias").isSome(), aliased)
            @Expect(refEq(symbols.FunctionReference(id, name),
                projected.TryGetGlobalFunc(callee.GetIdentifier()).getOrThrow()))
        }
    }
}
