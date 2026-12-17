package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Block as AstBlock
import cjcj::ast.ExceptTypePattern as AstExceptTypePattern
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.Ty as AstTy
import cjcj::ast.TryExpr as AstTryExpr
import cjcj::ast.ExclaveExpr as AstExclaveExpr
import cjcj::ast.ThrowExpr as AstThrowExpr
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.WildcardPattern as AstWildcardPattern

extend Translator {
    public func Visit(expr: AstTryExpr): Option<IrVal> {
        if (let Some(desugar) <- expr.desugarExpr) {
            return Translator.TranslateASTNode(desugar, this)
        }
        if (!expr.resourceSpec.isEmpty()) {
            throw IllegalArgumentException(
                "faithful AST2CHIR try-with-resources reached CHIR without after-type-check desugar")
        }
        if (!expr.handlers.isEmpty()) {
            throw IllegalArgumentException(
                "faithful AST2CHIR try-handle reached CHIR without after-type-check desugar")
        }
        if (expr.catchBlocks.isEmpty() && expr.finallyBlock.isNone()) {
            throw IllegalStateException("faithful AST2CHIR TryExpr has neither catch nor finally")
        }
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let tryTy = TranslateType(expr)
        let resultLoc: Option<IrVal> = if (IsUnit(pool, tryTy) || IsNothing(pool, tryTy)) {
            None
        } else {
            emit.CreateAllocate(pool.GetRefTy(tryTy), tryTy, CurrentBlock())
        }
        let hasFinally = expr.finallyBlock.isSome()
        var endBlock = emit.CreateBlock(group)
        SetBlockLocation(endBlock, TranslateLocation(expr))
        let continuation = if (hasFinally) {
            finallyContext.add(ArenaFinallyContext())
            CreateBlock()
        } else { endBlock }
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let exceptionBlock = emit.CreateBlock(group)
            tryBodyContext.add(expr)
            tryCatchContext.add(exceptionBlock)
            if (expr.TestAttr(AstAttribute.MACRO_INVOKE_BODY)) {
                let pkgInit = packageInitFunc.getOrThrow()
                let initFnTy = types.ReadFunction(pkgInit).signature
                let _ = CreateApplyMaybeWithException(ReturnTypeOf(pool, initFnTy), External(pkgInit), ArenaCallContext())
            }
            let baseBlock = CurrentBlock()
            let tryAstBlock = TranslatorAST.RequireBlock(expr.tryBlock, "try block")
            let tryValue = TranslateExprArg(tryAstBlock)
            // C++ TranslateTryExpr.cpp:54/70 creates both try GoTos at the try location; the exit GoTo is
            // skipped by DCE so a dead fall-through after `return`/`throw` in the try body is not reported.
            let tryLoc = TranslateLocation(expr)
            if (TerminatorOf(baseBlock).isNone()) {
                let enterTry = emit.CreateGoTo(GetBlockByAST(tryAstBlock), baseBlock)
                SetExpressionLocation(enterTry, tryLoc)
            }
            let tryValueLoc = if (AsLocal(tryValue).isSome()) { ValueLocation(tryValue) } else { TranslateLocation(tryAstBlock) }
            if (!HasTypeOfNothing(expr)) {
                StoreTryResult(resultLoc, Some(tryValue), tryValueLoc)
            }
            if (TerminatorOf(CurrentBlock()).isNone()) {
                let leaveTry = emit.CreateGoTo(endBlock, CurrentBlock())
                SetExpressionLocation(leaveTry, tryLoc)
                SetSkipCheck(leaveTry, SkipKind.SKIP_DCE_WARNING)
            }
            tryCatchContext.remove(at: tryCatchContext.size - 1)

            var pendingExceptionBlock: Option<BlockId> = exceptionBlock
            if (!expr.catchBlocks.isEmpty()) {
                currentBlock = exceptionBlock
                emit.body.SetCatchTypes(exceptionBlock, GetExceptionsForTry(expr).toArray())
                context.ScopePlus()
                pendingExceptionBlock = TranslateCatchBlocks(expr, resultLoc, endBlock)
            } else {
                emit.body.SetCatchTypes(exceptionBlock, [])
            }

            if (hasFinally) {
                context.ScopePlus()
                TranslateFinally(expr.finallyBlock.getOrThrow(), pendingExceptionBlock ?? exceptionBlock, endBlock, continuation)
                endBlock = continuation
            }

            tryBodyContext.remove(at: tryBodyContext.size - 1)
            currentBlock = endBlock
            if (HasTypeOfNothing(expr)) {
                return None
            }
            if (let Some(loc) <- resultLoc) {
                let result = Load(tryTy, loc, CurrentBlock())
                SetExpressionLocation(result, TranslateLocation(expr))
                var hasLocatedStore = false
                for (user in Users(loc)) {
                    if (ArenaKind(emit.body, user) == ExprKind.STORE && !emit.Decode(emit.body.ReadExpr(user).packedLoc).GetBeginPos().IsZero()) {
                        hasLocatedStore = true
                    }
                }
                if (!hasLocatedStore) { SetSkipCheck(result, SkipKind.SKIP_DCE_WARNING) }
                return result
            }
            return None
        }
        return None
    }

    public func Visit(expr: AstExclaveExpr): Option<IrVal> {
        // Generated copy returns can leave a try block. Route through pending
        // finally bodies before closing the region, including for imported bodies.
        if (!finallyContext.isEmpty()) {
            let resume = CreateBlock()
            RouteControlExit(CurrentBlock(), resume, 0)
            currentBlock = resume
        }
        UpdateDelayExitSignalForReturnIfNeeded()
        let outer = CurrentBlock()
        let dest = GetOuterBlockGroupReturnValLocation()
        let subgroup = emit.CreateBlockGroup()
        let ex = emit.CreateExclave(subgroup, outer)
        let loc = TranslateLocation(expr)
        SetExpressionLocation(ex, loc)
        blockGroupStack.add(subgroup)
        let entry = emit.CreateBlock(subgroup)
        emit.body.SetGroupEntry(subgroup, entry)
        let body = expr.body.getOrThrow()
        let ret = Visit(body)
        CreateGoto(GetBlockByAST(body), entry)
        if ((let Some(value) <- ret) && (let Some(slot) <- dest)) { CreateAndAppendWrappedStore(value, slot, loc) }
        let exit = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(exit, loc)
        SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        currentBlock = CreateBlock()
        emit.maybeUnreachable.add((CurrentBlock(), ex))
        return None
    }

    public func Visit(expr: AstThrowExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let thrownExpr = TranslatorAST.RequireExpr(expr.expr, "throw operand")
        let thrownValue = Translator.TranslateASTNode(thrownExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR throw operand produced no value")
        let terminator = if (let Some(exceptionBlock) <- CurrentTryCatchBlock()) {
            emit.CreateRaiseException(thrownValue, exceptionBlock, CurrentBlock())
        } else {
            emit.CreateRaiseException(thrownValue, CurrentBlock())
        }
        SetExpressionLocation(terminator, loc)
        let group = emit.body.ReadBlock(CurrentBlock()).group
        currentBlock = emit.CreateBlock(group)
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    private func StoreTryResult(location: Option<IrVal>, value: Option<IrVal>, debugLoc: DebugLocation): Unit {
        if (let Some(resultLoc) <- location) {
            if (let Some(result) <- value) {
                CreateAndAppendWrappedStore(GetDerefedValue(result, debugLoc), resultLoc, debugLoc)
            }
        }
    }

    internal func CurrentTryCatchBlock(): Option<BlockId> {
        if (tryCatchContext.isEmpty()) {
            return None
        }
        return tryCatchContext[tryCatchContext.size - 1]
    }

    private func ExceptionValueTypeForTry(expr: AstTryExpr): ChirTypeId {
        let _ = expr
        return BaseExceptionObjectType()
    }

    private func BaseExceptionObjectType(): ChirTypeId {
        if (let Some(ty) <- baseExceptionObjectTy) {
            return ty
        }
        let objectTy = types.GetObjectTy()
        if (objectTy != ARENA_INVALID_ID) {
            return pool.GetRefTy(objectTy)
        }
        let anyTy = types.GetAnyTy()
        if (anyTy != ARENA_INVALID_ID) {
            return pool.GetRefTy(anyTy)
        }
        throw IllegalStateException("faithful AST2CHIR cannot determine base exception object type")
    }

    private func GetExceptionsForTry(expr: AstTryExpr): ArrayList<ChirTypeId> {
        let allTryExprs = ArrayList<AstTryExpr>()
        for (tryExpr in tryBodyContext) {
            allTryExprs.add(tryExpr)
        }
        allTryExprs.add(expr)
        for (tryExpr in allTryExprs) {
            if (tryExpr.finallyBlock.isSome()) {
                return ArrayList<ChirTypeId>()
            }
        }
        let exceptions = ArrayList<ChirTypeId>()
        var tryIdx = allTryExprs.size - 1
        while (tryIdx >= 0) {
            let tryExpr2 = allTryExprs[tryIdx]
            for (pattern in tryExpr2.catchPatterns) {
                if (let Some(exceptPattern) <- (pattern as AstExceptTypePattern)) {
                    for (typeNode in exceptPattern.types) {
                        if (let Some(typeTy) <- typeNode.GetTy()) {
                            AddExceptionClassType(exceptions, typeTy)
                        }
                    }
                } else if (let Some(patternTy) <- pattern.GetTy()) {
                    AddExceptionClassType(exceptions, patternTy)
                }
            }
            tryIdx--
        }
        TranslatorAST.SortExceptionClassTypes(pool, exceptions)
        return exceptions
    }

    private func AddExceptionClassType(exceptions: ArrayList<ChirTypeId>, astTy: AstTy): Unit {
        if (let Some(genericTy) <- (astTy as AstGenericsTy)) {
            for (upperTy in genericTy.upperBounds) {
                if (upperTy.IsClass()) {
                    AddExceptionClassType(exceptions, upperTy)
                }
            }
            return
        }
        let translated = StripAllRefs(pool, TranslateType(astTy))
        if (IsClass(pool, translated)) {
            for (existing in exceptions) {
                if (ArenaOptSameType(pool, existing, translated)) {
                    return
                }
            }
            exceptions.add(translated)
        }
    }

    private func TranslateCatchBlocks(expr: AstTryExpr, resultLoc: Option<IrVal>, endBlock: BlockId): Option<BlockId> {
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let hasFinally = expr.finallyBlock.isSome()
        let rethrowBlock: Option<BlockId> = if (hasFinally) { emit.CreateBlock(group) } else { None }
        if (let Some(block) <- rethrowBlock) {
            tryCatchContext.add(block)
        }
        let exceptionValueTy = ExceptionValueTypeForTry(expr)
        let exception = emit.CreateGetException(exceptionValueTy, CurrentBlock())
        let beginCatchArgs = ArrayList<IrVal>()
        beginCatchArgs.add(exception)
        let beginCatch = emit.CreateIntrinsic(exceptionValueTy, IntrinsicKind.BEGIN_CATCH, beginCatchArgs.toArray(), [], CurrentBlock())
        if (expr.catchBlocks.size != expr.catchPatterns.size) {
            throw IllegalStateException("faithful AST2CHIR catch block/pattern count mismatch")
        }
        var idx: Int64 = 0
        while (idx < expr.catchPatterns.size) {
            let (falseBlock, trueBlock) = TranslateExceptionPattern(expr.catchPatterns[idx], beginCatch)
            currentBlock = trueBlock
            BindExceptionPatternValues(expr.catchPatterns[idx], beginCatch)
            let catchBlock = expr.catchBlocks[idx]
            // A Unit catch can complete an Any-valued try. Use the same
            // result conversion and reachable-exit handling as match bodies.
            let currentBody = TranslateMatchCaseBody(catchBlock, resultLoc, endBlock)
            if (TerminatorOf(trueBlock).isNone()) {
                emit.CreateGoTo(currentBody, trueBlock)
            }
            currentBlock = falseBlock
            idx++
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            if (let Some(block2) <- rethrowBlock) {
                emit.CreateRaiseException(beginCatch, block2, CurrentBlock())
            } else if (let Some(outerBlock) <- CurrentTryCatchBlock()) {
                emit.CreateRaiseException(beginCatch, outerBlock, CurrentBlock())
            } else {
                emit.CreateRaiseException(beginCatch, CurrentBlock())
            }
        }
        if (rethrowBlock.isSome()) {
            tryCatchContext.remove(at: tryCatchContext.size - 1)
        }
        return rethrowBlock
    }

    private func TranslateExceptionPattern(pattern: AstPattern, exceptionValue: IrVal): (BlockId, BlockId) {
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let trueBlock = emit.CreateBlock(group)
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            let falseBlock = emit.CreateBlock(group)
            let targetTy = if (let Some(patternTy) <- pattern.GetTy()) {
                TranslateType(patternTy)
            } else {
                exceptionValue.ty
            }
            let cond = emit.CreateInstanceOf(pool.GetBoolTy(), exceptionValue, targetTy,
                CurrentBlock())
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            return (falseBlock, trueBlock)
        }
        let exceptPattern = (pattern as AstExceptTypePattern).getOrThrow()
        CJC_ASSERT(exceptPattern.pattern.isSome())
        for (typeNode in exceptPattern.types) {
            let falseBlock = emit.CreateBlock(group)
            let targetTy = TranslateType(typeNode.GetTy() ??
                throw IllegalStateException("faithful AST2CHIR catch type has no Sema type"))
            let cond = emit.CreateInstanceOf(pool.GetBoolTy(), exceptionValue, targetTy,
                CurrentBlock())
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            currentBlock = falseBlock
        }
        return (CurrentBlock(), trueBlock)
    }

    private func BindExceptionPatternValues(pattern: AstPattern, exceptionValue: IrVal): Unit {
        if (let Some(exceptPattern) <- (pattern as AstExceptTypePattern)) {
            if (let Some(inner) <- exceptPattern.pattern) {
                BindExceptionInnerPatternValues(inner, exceptionValue)
            }
            return
        }
        BindExceptionInnerPatternValues(pattern, exceptionValue)
    }

    private func BindExceptionInnerPatternValues(pattern: AstPattern, exceptionValue: IrVal): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR catch VarPattern has no VarDecl")
            localValSymbolTable.Set(varDecl, CastValueIfNeeded(exceptionValue, TranslateType(RequireAstTy(
                varPattern))))
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                BindExceptionInnerPatternValues(realPattern, exceptionValue)
            }
            return
        }
        BindPatternValues(pattern, exceptionValue)
    }

    private func TranslateFinally(finallyBlock: AstBlock, exceptionBlock: BlockId, normalBlock: BlockId,
        continuation: BlockId): Unit {
        let exits = finallyContext.remove(at: finallyContext.size - 1).exits
        currentBlock = exceptionBlock
        emit.body.SetCatchTypes(exceptionBlock, [])
        let exceptionTy = BaseExceptionObjectType()
        let exception = emit.CreateGetException(exceptionTy, exceptionBlock)
        let caught = emit.CreateIntrinsic(exceptionTy, IntrinsicKind.BEGIN_CATCH, [exception], [], exceptionBlock)
        // Keep the original finally depth for loops and collect exits that would escape this copy.
        let rethrowContext = ArenaFinallyContext()
        finallyContext.add(rethrowContext)
        let exceptionalEnd = EmitFinallyBody(finallyBlock, exceptionBlock)
        finallyContext.remove(at: finallyContext.size - 1)
        let rethrow = CreateBlock()
        if (TerminatorOf(exceptionalEnd).isNone()) {
            emit.CreateGoTo(rethrow, exceptionalEnd)
        }
        for ((source, _, _) in rethrowContext.exits) {
            emit.CreateGoTo(rethrow, source)
        }
        if (let Some(handler) <- CurrentTryCatchBlock()) {
            emit.CreateRaiseException(caught, handler, rethrow)
        } else {
            emit.CreateRaiseException(caught, rethrow)
        }

        for ((source, target, depth) in exits) {
            let end = EmitFinallyBody(finallyBlock, source)
            SetBlockSkip(source, SkipKind.SKIP_DCE_WARNING)
            RouteControlExit(end, target, depth)
        }
        emit.CreateGoTo(continuation, EmitFinallyBody(finallyBlock, normalBlock))
        SetBlockSkip(normalBlock, SkipKind.SKIP_DCE_WARNING)
    }

    private func EmitFinallyBody(finallyBlock: AstBlock, source: BlockId): BlockId {
        // Fork the AST bindings for each copy and share the active finally frames for abrupt exits.
        let fork = CopyForFork()
        let group = blockGroupStack[blockGroupStack.size - 1]
        let before = emit.body.ReadGroup(group).blockLen
        let _ = Translator.TranslateASTNode(finallyBlock, fork)
        let blocks = emit.GroupBlockRange(group)
        for (i in before..blocks.len) {
            SetBlockSkip(emit.body.IdAt(blocks, i), SkipKind.SKIP_DCE_WARNING)
        }
        emit.CreateGoTo(fork.GetBlockByAST(finallyBlock), source)
        return fork.CurrentBlock()
    }
}
