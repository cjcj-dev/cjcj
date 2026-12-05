package cjcj::chir

import cjcj::ast.{Attribute as AstAttr, Block as AstBlock, CreateBlock, CreateFuncBody, CreateFuncDecl, CreateFuncParamList,
    CreateLitConstExpr, File as AstFile, FuncParam, FuncParamList, FuncTy, LitConstKind, Node, Package as AstPackage,
    Position as AstPosition, PrimitiveTy, TypeKind as AstTypeKind}
import cjcj::basic.SourceManager
import cjcj::option.{ArchType, CreateOptionTable, GlobalOptions, OptimizationFlag, ParseAction}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func CleanupType(types: ChirTypeArena, kind: TypeKind, args!: Array<ChirTypeId> = []): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    return types.InternType(row, args)
}

class CleanupFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage
    let nothing: ChirTypeId
    let unit: ChirTypeId
    let boolean: ChirTypeId
    let never: FuncId

    init() {
        pkg = ChirArenaPackage(types)
        nothing = CleanupType(types, TypeKind.TYPE_NOTHING)
        unit = CleanupType(types, TypeKind.TYPE_UNIT)
        boolean = CleanupType(types, TypeKind.TYPE_BOOLEAN)
        var fn = FuncSlot()
        fn.signature = CleanupType(types, TypeKind.TYPE_FUNC, args: [nothing])
        never = types.AddFunction(fn)
    }

    func Body(): ChirFuncArena {
        var fn = FuncSlot()
        fn.defined = true
        fn.signature = CleanupType(types, TypeKind.TYPE_FUNC, args: [unit])
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        body.SetGroupEntry(group, body.CreateBlock(group))
        pkg.AddFunctionBody(id, body)
        return body
    }

    func Call(body: ChirFuncArena, block: BlockId, successors!: Array<ValId> = []): ExprId {
        let fn = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(never).signature, meta: never)
        return body.AppendExpr(block, if (successors.isEmpty()) { ExprKind.APPLY } else { ExprKind.TRY_APPLY },
            [fn].concat(successors), result: body.CreateValue(ARENA_LOCAL, nothing),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
    }

    func BranchOnNot(body: ChirFuncArena, source!: SourceExpr = SourceExpr.OTHER): Unit {
        let yes = body.CreateBlock(body.RootGroup())
        let no = body.CreateBlock(body.RootGroup())
        let cond = body.CreateValue(ARENA_LOCAL, boolean)
        body.AppendExpr(0, ExprKind.NOT, [ArenaOptLiteral(body, boolean, LiteralKind.BOOL)], result: cond, payload: [0u64])
        body.AppendExpr(0, ExprKind.BRANCH, [cond, body.ReadBlock(yes).value, body.ReadBlock(no).value],
            payload: [UInt64(SourceExprIndex(source))])
        body.AppendExpr(yes, ExprKind.EXIT, [])
        Call(body, no)
        body.AppendExpr(no, ExprKind.EXIT, [])
    }

    func Verify(): Unit {
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { ChirArenaVerifier.Verify(body) }
        }
    }
}

private func CleanupMask(attr: Attribute): UInt64 { 1u64 << UInt64(AttributeIndex(attr)) }

@Test
class ArenaRulesCleanupTest {
    @TestCase
    func clearUnreachableMarkPreservesBlocksEdgesAndOtherAttributes(): Unit {
        let f = CleanupFixture()
        for (_ in 0..2) {
            let body = f.Body()
            let next = body.CreateBlock(body.RootGroup())
            let term = body.AppendExpr(0, ExprKind.GOTO, [body.ReadBlock(next).value])
            body.AppendExpr(next, ExprKind.EXIT, [])
            body.SetBlockAttributes(next, CleanupMask(Attribute.UNREACHABLE) | CleanupMask(Attribute.MATCH_PATTERN), 3)
            body.SetExprAttributes(term, CleanupMask(Attribute.UNREACHABLE), 2)
            body.Freeze(verify: true)
        }
        ArenaClearUnreachableMarkBlock(f.pkg, 4)
        for (id in 1..f.types.FunctionCount()) {
            let body = f.pkg.GetBody(id).getOrThrow()
            let (blockLow, blockHigh) = body.ValueAttributes(body.ReadBlock(1).value)
            let (exprLow, exprHigh) = body.ExprAttributes(body.ReadBlock(0).lastExpr)
            @Expect(blockLow, CleanupMask(Attribute.MATCH_PATTERN))
            @Expect(blockHigh, 3u64)
            @Expect(exprLow, CleanupMask(Attribute.UNREACHABLE))
            @Expect(exprHigh, 2u64)
            @Expect(body.ReadBlock(1).predLen, 1u32)
        }
        f.Verify()
    }

    @TestCase
    func clearMatchMetadataPreservesUnrelatedAnnotationsAndFlags(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        let expr = body.AppendExpr(0, ExprKind.EXIT, [])
        let value = body.ReadBlock(0).value
        let bits = CleanupMask(Attribute.MATCH_PATTERN) | CleanupMask(Attribute.UNREACHABLE)
        let entries = [ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 7),
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, 1), ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 8)]
        body.SetBlockAttributes(0, bits, 4)
        body.SetExprAttributes(expr, bits, 2)
        let groupValue = body.ReadGroup(body.RootGroup()).value
        body.SetValueAnnotations(value, entries)
        body.SetValueAnnotations(groupValue, entries)
        body.SetExprAnnotations(expr, entries)
        ArenaClearMatchMetadata(f.pkg, 2)
        let (blockLow, blockHigh) = body.ValueAttributes(value)
        let (exprLow, exprHigh) = body.ExprAttributes(expr)
        @Expect(blockLow, CleanupMask(Attribute.UNREACHABLE))
        @Expect(blockHigh, 4u64)
        @Expect(exprLow, CleanupMask(Attribute.UNREACHABLE))
        @Expect(exprHigh, 2u64)
        for (span in [body.ValueAnnotations(value), body.ValueAnnotations(groupValue), body.ExprAnnotations(expr)]) {
            @Assert(span.len, 1u32)
            @Expect(body.ReadAnnotation(span, 0).kind, CHIRFB_ANNOTATION_SKIP_CHECK)
            @Expect(body.ReadAnnotation(span, 0).bits, 1u64)
        }
        f.Verify()
    }

    @TestCase
    func nothingTypeExprEliminationTruncatesTailAndRepairsExits(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        let group = body.RootGroup()
        let block = body.CreateBlock(group)
        let oldDest = body.CreateBlock(group)
        let ret = body.CreateValue(ARENA_LOCAL, ArenaOptRef(f.types, f.unit))
        body.AppendExpr(0, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(f.unit)])
        body.SetGroupParameters(group, [], returnValue: ret)
        body.AppendExpr(0, ExprKind.START_REGION, [])
        let nullResult = body.AppendExpr(0, ExprKind.CONSTANT, [ArenaOptLiteral(body, f.nothing, LiteralKind.NULL)],
            result: body.CreateValue(ARENA_LOCAL, f.nothing))
        body.AppendExpr(0, ExprKind.GOTO, [body.ReadBlock(block).value])
        let call = f.Call(body, block)
        let dead = f.Call(body, block)
        let nested = body.CreateGroup()
        let nestedEntry = body.CreateBlock(nested)
        body.SetGroupEntry(nested, nestedEntry)
        body.AppendExpr(nestedEntry, ExprKind.EXIT, [])
        let absent = UInt64(ARENA_INVALID_ID)
        let sig = CleanupType(f.types, TypeKind.TYPE_FUNC, args: [f.unit])
        let lambda = body.AppendExpr(block, ExprKind.LAMBDA, [], result: body.CreateValue(ARENA_LOCAL, sig),
            payload: [UInt64(sig), absent, absent, 0u64, 0u64, absent, absent])
        body.SetOwnedGroups(lambda, [nested])
        let tail = body.AppendExpr(block, ExprKind.GOTO, [body.ReadBlock(oldDest).value])
        body.AppendExpr(oldDest, ExprKind.EXIT, [])

        let throwing = f.Body()
        let success = throwing.CreateBlock(throwing.RootGroup())
        let error = throwing.CreateBlock(throwing.RootGroup())
        let term = f.Call(throwing, 0, successors: [throwing.ReadBlock(success).value, throwing.ReadBlock(error).value])
        throwing.AppendExpr(success, ExprKind.EXIT, [])
        throwing.AppendExpr(error, ExprKind.EXIT, [])

        let impossible = f.Body()
        let param = impossible.CreateValue(ARENA_PARAMETER, f.nothing, meta: 0)
        impossible.SetGroupParameters(impossible.RootGroup(), [param])
        let debug = impossible.AppendExpr(0, ExprKind.DEBUGEXPR, [param], payload: [UInt64(ARENA_INVALID_ID)])
        let dest = impossible.CreateBlock(impossible.RootGroup())
        impossible.AppendExpr(0, ExprKind.GOTO, [impossible.ReadBlock(dest).value])
        impossible.AppendExpr(dest, ExprKind.EXIT, [])

        f.Verify()
        ArenaNothingTypeExprElimination(f.pkg, 4)
        @Assert(body.IsDeleted(dead))
        @Expect(body.IsDeleted(tail) && body.IsDeleted(lambda))
        @Expect(body.ReadBlock(nestedEntry).group, ARENA_INVALID_ID)
        @Expect(!body.IsDeleted(nullResult) && !body.IsDeleted(call))
        @Expect(body.ReadBlock(oldDest).predLen, 0u32)
        let constant = body.ReadLink(call).next
        @Assert(ArenaKind(body, constant) == ExprKind.CONSTANT)
        @Expect(f.types.ReadConstant(body.ReadValue(body.Operand(constant, 0)).meta).kind, UInt8(LiteralKindIndex(LiteralKind.NULL)))
        let store = body.ReadLink(constant).next
        @Expect(body.Operand(store, 1), ret)
        let end = body.ReadLink(store).next
        @Expect(ArenaKind(body, end) == ExprKind.END_REGION)
        @Expect(ArenaKind(body, body.ReadLink(end).next) == ExprKind.EXIT)
        @Expect(throwing.ReadBlock(success).predLen, 0u32)
        @Expect(throwing.Operand(term, 2), throwing.ReadBlock(error).value)
        let newSuccess = throwing.ReadValue(throwing.Operand(term, 1)).meta
        @Expect(ArenaKind(throwing, throwing.ReadBlock(newSuccess).lastExpr) == ExprKind.EXIT)
        @Expect(impossible.ReadGroup(impossible.RootGroup()).blockLen, 1u32)
        @Expect(impossible.ReadBlock(0).firstExpr, debug)
        @Expect(ArenaKind(impossible, impossible.ReadLink(debug).next) == ExprKind.EXIT)
        @Expect(ArenaRuleHeaders(f.pkg).skips[Int64(impossible.FunctionId())], UInt8(SkipKindIndex(SkipKind.SKIP_VIC)))
        f.Verify()
    }

    @TestCase
    func nothingCleanupRecognizesDistinctTypeIdsOfSameKind(): Unit {
        let f = CleanupFixture()
        var row = f.types.ReadType(f.nothing)
        row.modal = 1
        let qualified = f.types.InternType(row, [])
        @Assert(qualified != f.nothing)
        let body = f.Body()
        let call = f.Call(body, 0)
        body.SetValueMetadata(body.ReadExpr(call).result, qualified, 0, 0)
        let dead = body.AppendExpr(0, ExprKind.EXIT, [])
        ArenaNothingTypeExprElimination(f.pkg, 2)
        @Expect(body.IsDeleted(dead))
        @Expect(ArenaKind(body, body.ReadLink(call).next), ExprKind.EXIT)
        f.Verify()
    }

    @TestCase
    func nothingTailReleasesLambdaOperandBeforeRemovingOwnedGroup(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        let call = f.Call(body, 0)
        let child = body.CreateGroup()
        let entry = body.CreateBlock(child)
        body.SetGroupEntry(child, entry)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        let value = body.ReadGroup(child).value
        let sig = CleanupType(f.types, TypeKind.TYPE_FUNC, args: [f.unit])
        let absent = UInt64(ARENA_INVALID_ID)
        let lambda = body.AppendExpr(0, ExprKind.LAMBDA, [value], result: body.CreateValue(ARENA_LOCAL, sig),
            payload: [UInt64(sig), absent, absent, 0u64, 0u64, absent, absent])
        body.SetOwnedGroups(lambda, [child])
        body.AppendExpr(0, ExprKind.EXIT, [])
        f.Verify()
        @Assert(body.ReadValue(value).userLen, 1u32)
        ArenaNothingTypeExprElimination(f.pkg, 1)
        @Expect(body.IsDeleted(lambda))
        @Expect(body.ReadValue(value).userLen, 0u32)
        @Expect(body.ReadGroup(child).flags, ARENA_GROUP_FLAG_DELETED)
        @Expect(ArenaKind(body, body.ReadLink(call).next) == ExprKind.EXIT)
        f.Verify()
    }

    @TestCase
    func nothingTryCallRedirectsBothSlotsWithSharedTarget(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        let old = body.CreateBlock(body.RootGroup())
        let value = body.ReadBlock(old).value
        let call = f.Call(body, 0, successors: [value, value])
        body.AppendExpr(old, ExprKind.EXIT, [])
        f.Verify()
        ArenaNothingTypeExprElimination(f.pkg, 1)
        let dest = ArenaTarget(body, call, 1)
        @Assert(dest != old)
        @Expect(ArenaTarget(body, call, 2), dest)
        @Expect(body.ReadBlock(old).predLen, 0u32)
        @Expect(body.ReadBlock(dest).predLen, 1u32)
        @Expect(ArenaKind(body, body.ReadBlock(dest).lastExpr) == ExprKind.EXIT)
        f.Verify()
    }

    @TestCase
    func constantPropagationCleansOnlyChangedFunctionsAndHonorsMergeFlags(): Unit {
        for (mode in 0..3) {
            let f = CleanupFixture()
            let unchanged = f.Body()
            let next = unchanged.CreateBlock(unchanged.RootGroup())
            unchanged.AppendExpr(0, ExprKind.GOTO, [unchanged.ReadBlock(next).value])
            unchanged.AppendExpr(next, ExprKind.EXIT, [])
            let spare = unchanged.CreateBlock(unchanged.RootGroup())
            unchanged.AppendExpr(spare, ExprKind.EXIT, [])
            for (_ in 0..2) {
                let body = f.Body()
                f.BranchOnNot(body)
            }
            let opts = GlobalOptions()
            opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
            opts.enableCompileDebug = mode == 1
            opts.enableCoverage = mode == 2
            f.pkg.RebuildGlobalUses()
            @Assert(f.pkg.funcUses.contains(f.never))
            ArenaRunConstantPropagation(f.pkg, 4, opts: opts)
            @Expect(!f.pkg.funcUses.contains(f.never))
            @Expect(unchanged.ReadGroup(unchanged.RootGroup()).blockLen, 3u32)
            for (id in (unchanged.FunctionId() + 1)..f.types.FunctionCount()) {
                let body = f.pkg.GetBody(id).getOrThrow()
                @Expect(body.ReadGroup(body.RootGroup()).blockLen, if (mode == 0) { 1u32 } else { 2u32 })
                @Expect(ArenaKind(body, body.ReadBlock(0).firstExpr) == ExprKind.CONSTANT)
                @Expect(body.ReadBlock(2).group, ARENA_INVALID_ID)
            }
            f.Verify()
        }
    }

    @TestCase
    func constantPropagationSkipsMarkedFunction(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        f.BranchOnNot(body)
        var fn = f.types.ReadFunction(body.FunctionId())
        fn.attrBits |= CleanupMask(Attribute.SKIP_ANALYSIS)
        f.types.SetFunction(body.FunctionId(), fn)
        body.Freeze(verify: true)
        let opts = GlobalOptions()
        opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        ArenaRunConstantPropagation(f.pkg, 2, opts: opts)
        @Expect(ArenaKind(body, body.ReadBlock(0).firstExpr) == ExprKind.NOT)
        @Expect(ArenaKind(body, body.ReadBlock(0).lastExpr) == ExprKind.BRANCH)
        @Expect(body.ReadGroup(body.RootGroup()).blockLen, 3u32)
        let frozen = try { body.CreateBlock(body.RootGroup()); false } catch (_: IllegalStateException) { true }
        @Expect(frozen)
        f.Verify()
    }

    @TestCase
    func disabledConstantPropagationPreservesOrdinaryNotAndBranch(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        f.BranchOnNot(body)
        let loop = f.Body()
        f.BranchOnNot(loop, source: SourceExpr.FOR_IN_EXPR)
        let generated = [ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)]
        loop.SetExprAnnotations(loop.ReadBlock(0).firstExpr, generated)
        let term = loop.ReadBlock(0).lastExpr
        let slot = loop.CreateValue(ARENA_LOCAL, ArenaOptRef(f.types, f.boolean))
        let alloc = loop.InsertBefore(term, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(f.boolean)])
        loop.SetExprAnnotations(alloc, generated)
        loop.InsertBefore(term, ExprKind.STORE, [loop.Operand(term, 0), slot], result: loop.CreateValue(ARENA_LOCAL, f.unit))
        let loaded = loop.CreateValue(ARENA_LOCAL, f.boolean)
        loop.InsertBefore(term, ExprKind.LOAD, [slot], result: loaded)
        loop.ReplaceOperand(term, 0, loaded)
        let opts = GlobalOptions()
        opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        let flag = CreateOptionTable().ParseOptionArg("--fno-chir-constant-propagation").getOrThrow()
        @Assert(ParseAction(opts, flag).success)
        opts.enableCompileDebug = true
        f.Verify()
        ArenaRunConstantPropagation(f.pkg, 2, opts: opts)
        @Expect(ArenaKind(body, body.ReadBlock(0).firstExpr) == ExprKind.NOT)
        @Expect(ArenaKind(body, body.ReadBlock(0).lastExpr) == ExprKind.BRANCH)
        @Expect(body.ReadGroup(body.RootGroup()).blockLen, 3u32)
        @Expect(ArenaKind(loop, loop.ReadBlock(0).firstExpr) == ExprKind.CONSTANT)
        @Expect(ArenaKind(loop, loop.ReadValue(loaded).defExpr) == ExprKind.CONSTANT)
        @Expect(ArenaKind(loop, loop.ReadBlock(0).lastExpr) == ExprKind.GOTO)
        @Expect(loop.ReadGroup(loop.RootGroup()).blockLen, 2u32)
        f.Verify()
    }

    @TestCase
    func disabledPropagationFoldsForInTryAddAndKeepsLiteralBranch(): Unit {
        let f = CleanupFixture()
        let body = f.Body()
        let group = body.RootGroup()
        let success = body.CreateBlock(group)
        let failure = body.CreateBlock(group)
        let yes = body.CreateBlock(group)
        let no = body.CreateBlock(group)
        let intTy = CleanupType(f.types, TypeKind.TYPE_INT64)
        let one = ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 1)
        let two = ArenaOptLiteral(body, intTy, LiteralKind.INT, bits: 2)
        let cond = ArenaOptLiteral(body, f.boolean, LiteralKind.BOOL, bits: 1)
        let generated = [ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)]
        // Trigger cleanup even when the checked operation is left intact.
        let negated = body.CreateValue(ARENA_LOCAL, f.boolean)
        let negate = body.AppendExpr(0, ExprKind.NOT, [cond], result: negated, payload: [0u64])
        body.SetExprAnnotations(negate, generated)
        let sum = body.CreateValue(ARENA_LOCAL, intTy)
        let add = body.AppendExpr(0, ExprKind.TRY_ADD, [one, two, body.ReadBlock(success).value,
            body.ReadBlock(failure).value], result: sum, payload: [3u64])
        body.SetExprAnnotations(add, generated)
        let use = body.AppendExpr(success, ExprKind.DEBUGEXPR, [sum], payload: [UInt64(ARENA_INVALID_ID)])
        let branch = body.AppendExpr(success, ExprKind.BRANCH, [cond, body.ReadBlock(yes).value,
            body.ReadBlock(no).value], payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))])
        for (block in [failure, yes, no]) { body.AppendExpr(block, ExprKind.EXIT, []) }
        let opts = GlobalOptions()
        opts.target.arch = ArchType.X86_64
        opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
        let flag = CreateOptionTable().ParseOptionArg("--fno-chir-constant-propagation").getOrThrow()
        @Assert(ParseAction(opts, flag).success)
        f.Verify()
        ArenaRunConstantPropagation(f.pkg, 1, opts: opts)
        f.Verify()
        @Expect(body.ReadBlock(success).lastExpr, branch)
        @Expect(body.ReadBlock(no).group, group)
        @Expect(body.ReadBlock(failure).group, ARENA_INVALID_ID)
        let constant = body.ReadValue(sum).defExpr
        @Assert(ArenaKind(body, constant) == ExprKind.CONSTANT)
        @Expect(f.types.ReadConstant(body.ReadValue(body.Operand(constant, 0)).meta).bits, 3u64)
        @Expect(body.Operand(use, 0), sum)
        let jump = body.ReadBlock(0).lastExpr
        @Assert(ArenaKind(body, jump) == ExprKind.GOTO)
        @Expect(ArenaTarget(body, jump, 0), success)
        @Assert(ArenaKind(body, branch) == ExprKind.BRANCH)
        @Expect(body.Operand(branch, 0), cond)
        @Expect(ArenaTarget(body, branch, 1), yes)
        @Expect(ArenaTarget(body, branch, 2), no)
    }

    @TestCase
    func nativeWidthCheckedShiftPreservesExceptionEdgeOn32BitTarget(): Unit {
        for (arch in [ArchType.WASM32, ArchType.X86_64]) {
            for (propagate in [false, true]) {
                let f = CleanupFixture()
                let body = f.Body()
                let group = body.RootGroup()
                let success = body.CreateBlock(group)
                let failure = body.CreateBlock(group)
                let native = CleanupType(f.types, TypeKind.TYPE_UINT_NATIVE)
                let int64 = CleanupType(f.types, TypeKind.TYPE_INT64)
                let one = ArenaOptLiteral(body, native, LiteralKind.INT, bits: 1)
                let forty = ArenaOptLiteral(body, int64, LiteralKind.INT, bits: 40)
                let result = body.CreateValue(ARENA_LOCAL, native)
                let shift = body.AppendExpr(0, ExprKind.TRY_RSHIFT, [one, forty, body.ReadBlock(success).value,
                    body.ReadBlock(failure).value], result: result, payload: [3u64])
                body.SetExprAnnotations(shift, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)])
                let widened = body.CreateValue(ARENA_LOCAL, int64)
                let cast = body.AppendExpr(success, ExprKind.NUMERIC_CAST, [result], result: widened, payload: [0u64])
                body.AppendExpr(success, ExprKind.EXIT, [])
                let handler = body.AppendExpr(failure, ExprKind.EXIT, [])
                let opts = GlobalOptions()
                opts.target.arch = arch
                opts.enableCompileDebug = true
                opts.SelectCHIROpt(OptimizationFlag.CONST_PROPAGATION)
                if (!propagate) {
                    let flag = CreateOptionTable().ParseOptionArg("--fno-chir-constant-propagation").getOrThrow()
                    @Assert(ParseAction(opts, flag).success)
                }
                f.Verify()
                ArenaRunConstantPropagation(f.pkg, 1, opts: opts)
                f.Verify()
                if (arch == ArchType.WASM32) {
                    @Assert(body.ReadBlock(0).lastExpr, shift)
                    @Expect(ArenaKind(body, shift) == ExprKind.TRY_RSHIFT)
                    @Expect(body.ReadExpr(shift).result, result)
                    @Expect(body.Operand(shift, 0), one)
                    @Expect(body.Operand(shift, 1), forty)
                    @Expect(ArenaTarget(body, shift, 2), success)
                    @Expect(ArenaTarget(body, shift, 3), failure)
                    @Expect(body.ReadBlock(failure).group, group)
                    @Expect(body.ReadBlock(failure).predLen, 1u32)
                    @Expect(body.ReadBlock(failure).lastExpr, handler)
                    @Expect(body.ReadValue(widened).defExpr, cast)
                } else {
                    let folded = body.ReadValue(if (propagate) { widened } else { result }).defExpr
                    @Assert(ArenaKind(body, folded) == ExprKind.CONSTANT)
                    @Expect(f.types.ReadConstant(body.ReadValue(body.Operand(folded, 0)).meta).bits, 0u64)
                    if (!propagate) {
                        let jump = body.ReadBlock(0).lastExpr
                        @Assert(ArenaKind(body, jump) == ExprKind.GOTO)
                        @Expect(ArenaTarget(body, jump, 0), success)
                        @Expect(body.ReadBlock(failure).group, ARENA_INVALID_ID)
                    }
                }
            }
        }
    }

    @TestCase
    func findFunctionIdRegistersDefinedAndColdAstShells(): Unit {
        let ast = AstPackage("cleanup")
        let sources = SourceManager()
        let file = AstFile()
        file.fileName = "cleanup.cj"
        file.filePath = file.fileName
        file.begin = AstPosition(sources.AddSource(file.filePath, "", packageName: Some(ast.fullPackageName)), 1, 1)
        file.end = file.begin
        file.curPackage = ast
        ast.files.add(file)
        let ty = PrimitiveTy(AstTypeKind.TYPE_INT64)
        let sig = FuncTy([], ty)
        for (name in ["defined", "external"]) {
            let params = CreateFuncParamList(ArrayList<FuncParam>(), None)
            let code: Option<AstBlock> = if (name == "defined") {
                Some(CreateBlock(ArrayList<Node>([CreateLitConstExpr(LitConstKind.INTEGER, "3", ty)]), Some(ty)))
            } else { None }
            let funcBody = CreateFuncBody(ArrayList<FuncParamList>([params]), None, code, Some(sig))
            let decl = CreateFuncDecl(name, Some(funcBody), None)
            decl.curFile = file
            decl.fullPackageName = ast.fullPackageName
            decl.mangledName = name
            decl.rawMangleName = name
            decl.EnableAttr(AstAttr.GLOBAL)
            if (name == "external") { decl.EnableAttr(AstAttr.FOREIGN) }
            file.decls.add(decl)
        }
        let builder = CHIRBuilder(CHIRContext())
        let lowerer = ArenaAST2CHIR(builder, CHIRType(builder, CHIRTypeCache()), sources, chirWFC: true)
        let arena = lowerer.BuildArenaPackageWithStats(ast, workers: 2).arena
        let alternate = arena.typeArena.AddFunction(FuncSlot())
        var defined = false
        var imported = false
        for (fn in lowerer.GetPackage().getOrThrow().GetGlobalFunctionsRef()) {
            let id = arena.typeArena.PreparedFunction(fn)
            @Assert(arena.FindFunctionId(fn) == Some(id))
            if (let Some(body) <- arena.GetBody(id)) { ChirArenaVerifier.Verify(body) }
            if (fn.GetSrcCodeIdentifier() == "defined") { defined = arena.HasBody(id) }
            if (fn.GetSrcCodeIdentifier() == "external") { imported = fn.TestAttr(Attribute.IMPORTED) && !arena.HasBody(id) }
            arena.RegisterFunctionId(fn, id)
            let conflict = try { arena.RegisterFunctionId(fn, alternate); false } catch (_: IllegalStateException) { true }
            @Expect(conflict)
            @Expect(arena.FindFunctionId(fn) == Some(id))
            arena.ClearFunctionId(fn)
            @Expect(arena.FindFunctionId(fn).isNone())
            arena.RegisterFunctionId(fn, alternate)
            @Expect(arena.FindFunctionId(fn) == Some(alternate))
        }
        @Expect(defined && imported)
    }
}
