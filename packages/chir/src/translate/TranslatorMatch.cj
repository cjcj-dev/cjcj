package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT
import cjcj::option.OptimizationFlag
import cjcj::sema.Desugar.AfterTypeCheck.IsNeedRuntimeCheck
import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.ConstPattern as AstConstPattern
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.LetPatternDestructor as AstLetPatternDestructor
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.MatchCase as AstMatchCase
import cjcj::ast.MatchExpr as AstMatchExpr
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.SugarKind as AstSugarKind
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.TypePattern as AstTypePattern
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern

extend Translator {
    public func Visit(expr: AstMatchExpr): Option<IrVal> {
        let matchTy = TranslateType(expr)
        let resultLoc: Option<IrVal> = if (HasTypeOfNothing(expr) || matchTy.IsUnit() || matchTy.IsNothing()) {
            None
        } else {
            let createdAllocate3569 = emit.CreateAllocate(builder.context.GetRefTy(matchTy), matchTy, CurrentBlock())
            createdAllocate3569
        }
        if (expr.matchMode) {
            if (CanOptimizeMatchToSwitch(expr)) {
                TranslatorAST.PrintDebugMessage(opts.chirDebugOptimizer, expr)
                TranslateMatchAsTable(expr, resultLoc)
            } else {
                TranslateMatchWithSelector(expr, resultLoc)
            }
        } else {
            TranslateConditionMatches(expr, resultLoc)
        }
        if (let Some(loc) <- resultLoc) {
            return Load(matchTy, loc, CurrentBlock())
        }
        return None
    }

    internal func CanOptimizeLetPatternToSwitch(letPattern: AstLetPatternDestructor): Bool {
        if (!opts.IsOptimizationExisted(OptimizationFlag.SWITCH_OPT)) {
            return false
        }
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            return false
        }
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let validSelectorTy = TranslatorAST.IsOptimizableTy(selectorTy) || (selectorTy.IsEnum() && IsOptimizableEnumTy(selectorTy))
        if (!validSelectorTy) {
            return false
        }
        for (curPattern in letPattern.patterns) {
            CJC_ASSERT(curPattern.astKind != ASTKind.WILDCARD_PATTERN)
            if (curPattern.astKind == ASTKind.CONST_PATTERN) {
                continue
            }
            let varOrEnumPattern = curPattern as AstVarOrEnumPattern
            let realPatternKind = if (let Some(vep) <- varOrEnumPattern) {
                TranslatorAST.RequirePattern(vep.pattern, "var-or-enum pattern").astKind
            } else {
                curPattern.astKind
            }
            if (realPatternKind != ASTKind.ENUM_PATTERN) {
                return false
            } else if (varOrEnumPattern.isSome()) {
                continue
            }
            let enumPattern = (curPattern as AstEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR optimizable if-let expected enum pattern")
            if (enumPattern.patterns.isEmpty()) {
                continue
            }
            let firstParamKind = enumPattern.patterns[0].astKind
            if (firstParamKind == ASTKind.WILDCARD_PATTERN || firstParamKind == ASTKind.CONST_PATTERN) {
                continue
            }
            return false
        }
        return true
    }

    private func CanOptimizeMatchToSwitch(matchExpr: AstMatchExpr): Bool {
        if (!opts.IsOptimizationExisted(OptimizationFlag.SWITCH_OPT)) {
            return false
        }
        if (matchExpr.matchCases.size <= 1 ||
            matchExpr.matchCases[0].patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            return false
        }
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        let validSelectorTy = TranslatorAST.IsOptimizableTy(selectorTy) || (selectorTy.IsEnum() && IsOptimizableEnumTy(selectorTy))
        if (!validSelectorTy) {
            return false
        }
        for (curCase in matchExpr.matchCases) {
            if (curCase.patternGuard.isSome()) {
                return false
            }
            for (curPattern in curCase.patterns) {
                if (curPattern.astKind == ASTKind.WILDCARD_PATTERN) {
                    return true
                }
                if (curPattern.astKind == ASTKind.CONST_PATTERN) {
                    continue
                }
                let varOrEnumPattern = curPattern as AstVarOrEnumPattern
                let realPatternKind = if (let Some(vep) <- varOrEnumPattern) {
                    TranslatorAST.RequirePattern(vep.pattern, "var-or-enum pattern").astKind
                } else {
                    curPattern.astKind
                }
                if (realPatternKind != ASTKind.ENUM_PATTERN) {
                    return false
                }
                if (varOrEnumPattern.isSome()) {
                    continue
                }
                let enumPattern = (curPattern as AstEnumPattern) ??
                    throw IllegalStateException("faithful AST2CHIR optimizable match expected enum pattern")
                if (enumPattern.patterns.isEmpty()) {
                    continue
                }
                let firstParamKind = enumPattern.patterns[0].astKind
                if (firstParamKind == ASTKind.WILDCARD_PATTERN || firstParamKind == ASTKind.CONST_PATTERN) {
                    continue
                }
                return false
            }
        }
        return true
    }

    internal func HasTypeOfNothing(matchExpr: AstMatchExpr): Bool {
        if (matchExpr.matchMode) {
            for (matchCase in matchExpr.matchCases) {
                if (!RequireAstTy(matchCase).IsNothing()) {
                    return false
                }
            }
            return true
        }
        for (matchCase in matchExpr.matchCaseOthers) {
            if (!RequireAstTy(matchCase).IsNothing()) {
                return false
            }
        }
        return true
    }

    private func SetSkipDceWarning(matchCase: AstMatchCase, body: BlockId): Unit {
        if (matchCase.TestAttr(AstAttribute.UNREACHABLE)) {
            SetBlockSkip(body, SkipKind.SKIP_DCE_WARNING)
        }
    }

    private func TranslateMatchWithSelector(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let selectorVal = TranslateExprArg(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        SetSkipPrintWarning(selectorVal)
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        let caseNum = matchExpr.matchCases.size
        let needScope = match (matchExpr.sugarKind) {
            case AstSugarKind.IS | AstSugarKind.AS => false
            case _ => true
        }
        if (needScope) {
            scopeInfo.add(-1)
        }
        let originLoc = TranslateLocation(matchExpr)
        let sourceExpr = TranslatorAST.GetSourceExprByMatchExpr(matchExpr)
        var caseIdx: Int64 = 0
        while (caseIdx < caseNum) {
            if (needScope) {
                scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            }
            let current = matchExpr.matchCases[caseIdx]
            let caseSourceExpr = if (needScope && sourceExpr == SourceExpr.MATCH_EXPR && caseIdx + 1 < caseNum) {
                SourceExpr.MATCH_CASE
            } else {
                sourceExpr
            }
            let matchedBlockLoc = if (let Some(guardExpr) <- current.patternGuard) {
                Some(TranslateLocation(current.patterns[0].begin, guardExpr.end))
            } else {
                None<DebugLocation>
            }
            let patternEntry = CurrentBlock()
            let (falseBlock, matchedBlock) = if (current.patterns.size == 1) {
                TranslateNestingCasePattern(current.patterns[0], selectorVal, originLoc, sourceExpr: caseSourceExpr,
                    matchedBlockLoc: matchedBlockLoc)
            } else {
                TranslateOrPattern(current.patterns, selectorVal, originLoc, sourceExpr: caseSourceExpr)
            }
            if (sourceExpr != SourceExpr.QUEST && matchedBlockLoc.isSome() && current.patterns.size > 1) {
                SetBlockLocation(patternEntry, matchedBlockLoc.getOrThrow())
                SetBlockLocation(matchedBlock, matchedBlockLoc.getOrThrow())
            }
            let trueBlock = TranslatePatternGuard(current, falseBlock, matchedBlock, caseSourceExpr, originLoc)
            if (sourceExpr == SourceExpr.QUEST && caseIdx == 0) {
                CJC_ASSERT(caseNum == 2)
                let secondBody = TranslatorAST.RequireBlock(matchExpr.matchCases[1].exprOrDecls, "question match second body")
                if (!secondBody.body.isEmpty()) {
                    let loc1 = TranslateLocation(secondBody.body[0].begin, secondBody.body[secondBody.body.size - 1].end)
                    SetBlockLocation(falseBlock, loc1)
                }
                CJC_ASSERT(Predecessors(trueBlock).size == 1)
                let loc2 = TranslateLocation(matchExpr.matchCases[0])
                SetBlockLocation(Predecessors(trueBlock)[0], loc2)
            }
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(current.exprOrDecls, "match case body"), retVal,
                endBlock)
            SetSkipDceWarning(current, currentBody)
            emit.CreateGoTo(currentBody, trueBlock)
            if (caseIdx == caseNum - 1) {
                if (retVal.isNone() && Predecessors(endBlock).isEmpty()) {
                    let exit = emit.CreateExit(None, falseBlock)
                    SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
                } else {
                    emit.CreateGoTo(endBlock, falseBlock)
                }
                AppendAttrs(emit.body.ReadBlock(falseBlock).value, ArenaAttr(Attribute.UNREACHABLE), 0)
            } else {
                currentBlock = falseBlock
            }
            caseIdx++
        }
        if (needScope) {
            scopeInfo.remove(at: scopeInfo.size - 1)
        }
        currentBlock = endBlock
    }

    private func TranslateMatchGuardCondition(condition: AstExpr, trueBlock: BlockId, falseBlock: BlockId,
        sourceExpr: SourceExpr): Unit {
        if (condition.desugarExpr.isNone()) {
            if (let Some(parenExpr) <- (condition as AstParenExpr)) {
                TranslateMatchGuardCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized match guard"), trueBlock,
                    falseBlock, sourceExpr)
                return
            }
            if (let Some(binaryExpr) <- (condition as AstBinaryExpr)) {
                if (binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) {
                    let rightBlock = CreateBlock()
                    if (binaryExpr.op == AstTokenKind.AND) {
                        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "match guard && lhs"),
                            rightBlock, falseBlock, sourceExpr)
                    } else {
                        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "match guard || lhs"),
                            trueBlock, rightBlock, SourceExpr.MATCH_EXPR)
                    }
                    currentBlock = rightBlock
                    TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "match guard rhs"), trueBlock,
                        falseBlock, sourceExpr)
                    return
                }
            }
        }
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        let cond = TranslateExprArg(condition)
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        CreateWrappedBranch(sourceExpr, cond, trueBlock, falseBlock, CurrentBlock())
    }

    private func TranslatePatternGuard(matchCase: AstMatchCase, falseBlock: BlockId, trueBlock: BlockId,
        sourceExpr: SourceExpr, originLoc: DebugLocation): BlockId {
        if (matchCase.patternGuard.isNone()) {
            return trueBlock
        }
        currentBlock = trueBlock
        let guardBlock = CurrentBlock()
        let newTrueBlock = CreateBlock()
        let guardLoc = TranslateLocation(TranslatorAST.RequireExpr(matchCase.patternGuard, "match pattern guard"))
        if (sourceExpr != SourceExpr.QUEST && !originLoc.IsInvalidPos()) {
            SetBlockLocation(newTrueBlock, guardLoc)
        }
        AppendAttrs(emit.body.ReadBlock(guardBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        for (predecessor in Predecessors(guardBlock)) {
            let goTo = TerminatorOf(predecessor).getOrThrow()
            if (ArenaKind(emit.body, goTo) == ExprKind.GOTO) {
                EnableExprAttr(goTo, Attribute.MATCH_PATTERN)
            }
        }
        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(matchCase.patternGuard, "match pattern guard"), newTrueBlock,
            falseBlock, sourceExpr)
        return newTrueBlock
    }

    internal func TranslateMatchCaseBody(caseBody: AstBlock, retVal: Option<IrVal>, endBlock: BlockId): BlockId {
        let loc = if (caseBody.rightCurlPos.IsZero()) {
            if (caseBody.body.isEmpty()) {
                TranslateLocation(caseBody.end, caseBody.end)
            } else {
                TranslateLocation(caseBody.body[caseBody.body.size - 1])
            }
        } else {
            TranslateLocation(caseBody)
        }
        TranslateSubExprToLoc(caseBody, retVal, loc)
        let currentBody = GetBlockByAST(caseBody)
        if (TerminatorOf(CurrentBlock()).isSome()) { return currentBody }
        // A handler may be reachable only through an edge that is still waiting for ForIn
        // flattening. Preserve its fall-through until the complete CFG is available to DCE.
        if (emit.HasPendingForInSuccessors() || emit.IsBlockReachable(currentBody, CurrentBlock())) {
            emit.CreateGoTo(endBlock, CurrentBlock())
        } else {
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
        }
        return currentBody
    }

    private func GetConstPatternVal(constPattern: AstConstPattern): UInt64 {
        let litExpr = (TranslatorAST.RequireExpr(constPattern.literal, "const pattern literal") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR const pattern literal is not LitConstExpr")
        let ty = RequireAstTy(litExpr)
        if (ty.IsSignedInteger()) {
            return IntLiteral(litExpr.constNumValue.asInt.`Int64`()).GetUnsignedVal()
        }
        if (ty.IsUnsignedInteger()) {
            return litExpr.constNumValue.asInt.Uint64()
        }
        if (ty.IsRune()) {
            return UInt64(litExpr.codepoint[0])
        }
        if (ty.IsBoolean()) {
            return if (litExpr.constNumValue.asBoolean) { 1u64 } else { 0u64 }
        }
        throw IllegalArgumentException("unsupported const pattern type: ${ty.String()}")
    }

    internal func TranslateOrPattern(patterns: ArrayList<AstPattern>, selectorVal: IrVal,
        originLoc: DebugLocation, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        CJC_ASSERT(patterns.size > 1)
        let patternKind = patterns[0].astKind
        if (patternKind == ASTKind.WILDCARD_PATTERN) {
            let trueBlock = CreateBlock()
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return (CreateBlock(), trueBlock)
        }
        if (patternKind == ASTKind.CONST_PATTERN) {
            let patternTy = RequireAstTy(patterns[0])
            if (patternTy.IsString() || patternTy.IsFloating()) {
                return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
            }
            if (patternTy.IsUnit()) {
                let trueBlock = CreateBlock()
                emit.CreateGoTo(trueBlock, CurrentBlock())
                return (CreateBlock(), trueBlock)
            }
            let values = TreeSet<UInt64>()
            for (pattern in patterns) {
                values.add(GetConstPatternVal((pattern as AstConstPattern) ??
                    throw IllegalStateException("faithful AST2CHIR or-pattern expected const pattern")))
            }
            let out = ArrayList<UInt64>()
            for (value in values) {
                out.add(value)
            }
            return TranslateConstantMultiOr(out, selectorVal, sourceExpr: sourceExpr)
        }
        if (patternKind == ASTKind.TUPLE_PATTERN || patternKind == ASTKind.TYPE_PATTERN) {
            return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
        }
        CJC_ASSERT(patternKind == ASTKind.VAR_OR_ENUM_PATTERN || patternKind == ASTKind.ENUM_PATTERN)
        if (TranslatorAST.IsOptimizableEnumPatterns(patterns)) {
            let values = TreeSet<UInt64>()
            for (pattern in patterns) {
                values.add(TranslatorAST.GetEnumPatternID(TranslatorAST.GetRealEnumPattern(pattern)))
            }
            let out = ArrayList<UInt64>()
            for (value in values) {
                out.add(value)
            }
            return TranslateConstantMultiOr(out, GetEnumIDValue(RequireAstTy(patterns[0]), selectorVal),
                sourceExpr: sourceExpr)
        }
        return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
    }

    internal func GetEnumIDValue(ty: AstTy, selectorVal: IrVal): IrVal {
        CJC_ASSERT(ty.kind == AstTypeKind.TYPE_ENUM)
        let enumDecl = ((AstTy.GetDeclOfTy(Some(ty)) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")
        let enumTy = (ty as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum selector ty is not EnumTy")
        let selectorType = GetSelectorType(enumTy)
        if (!enumDecl.hasArguments) {
            return CreateWrappedTypeCast(selectorType, GetDerefedValue(selectorVal), CurrentBlock())
        }
        let path = ArrayList<UInt64>()
        path.add(0u64)
        return emit.CreateField(selectorType, selectorVal, path.toArray(), CurrentBlock())
    }

    private func TranslateConstantMultiOr(values: ArrayList<UInt64>, value: IrVal,
        sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        let falseBlock = CreateBlock()
        let trueBlock = CreateBlock()
        let succs = ArrayList<BlockId>()
        for (_ in values) {
            succs.add(trueBlock)
        }
        if (TranslatorAST.IsMatchSource(sourceExpr)) {
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        }
        let createdMultiBranch6037 = emit.CreateMultiBranch(TypeCastOrBoxIfNeeded(value, builder.context.GetUInt64Ty(), ValueLocation(value),
            needCheck: false), falseBlock, values.toArray(), succs.toArray(), CurrentBlock())

        SetBranchSource(createdMultiBranch6037, sourceExpr)
        return (falseBlock, trueBlock)
    }

    private func TranslateComplicatedOrPattern(patterns: ArrayList<AstPattern>, selectorVal: IrVal,
        originLoc: DebugLocation, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        CJC_ASSERT(patterns.size > 1)
        let trueBlock = CreateBlock()
        var index: Int64 = 0
        for (pattern in patterns) {
            let patternSourceExpr = if (index + 1 == patterns.size) { sourceExpr } else { SourceExpr.MATCH_EXPR }
            let (innerFalse, innerTrue) = TranslateNestingCasePattern(pattern, selectorVal, originLoc,
                sourceExpr: patternSourceExpr)
            let createdGoTo6048 = emit.CreateGoTo(trueBlock, innerTrue)
            if (TranslatorAST.IsMatchSource(patternSourceExpr)) {
                EnableExprAttr(createdGoTo6048, Attribute.MATCH_PATTERN)
            }
            currentBlock = innerFalse
            index++
        }
        return (CurrentBlock(), trueBlock)
    }

    private func DispatchingPattern(queue: ArrayList<(AstPattern, IrVal)>, finalMatchedBlock: BlockId,
        nextConditionBlock: BlockId, originLoc: DebugLocation): Option<IrVal> {
        let (pattern, value) = queue[0]
        queue.remove(at: 0)
        if (pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN) {
            let varOrEnumPattern = (pattern as AstVarOrEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected var-or-enum pattern")
            queue.add((TranslatorAST.RequirePattern(varOrEnumPattern.pattern, "var-or-enum pattern"), value))
            return None
        }
        if (pattern.astKind == ASTKind.VAR_PATTERN) {
            HandleVarPattern((pattern as AstVarPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected var pattern"), value, finalMatchedBlock)
            return None
        }
        if (pattern.astKind == ASTKind.WILDCARD_PATTERN) {
            return None
        }
        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
            CollectingSubPatterns(RequireAstTy(pattern),
                ((pattern as AstTuplePattern) ??
                    throw IllegalStateException("faithful AST2CHIR expected tuple pattern")).patterns, value, queue)
            return None
        }
        if (pattern.astKind == ASTKind.ENUM_PATTERN) {
            return HandleEnumPattern((pattern as AstEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected enum pattern"), value, queue,
                nextConditionBlock, originLoc)
        }
        if (pattern.astKind == ASTKind.TYPE_PATTERN) {
            return HandleTypePattern((pattern as AstTypePattern) ??
                throw IllegalStateException("faithful AST2CHIR expected type pattern"), value, queue)
        }
        if (pattern.astKind == ASTKind.CONST_PATTERN) {
            return HandleConstPattern((pattern as AstConstPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected const pattern"), value, originLoc)
        }
        throw IllegalArgumentException("translating unsupported pattern: ${ASTKindName(pattern.astKind)}")
    }

    internal func TranslateNestingCasePattern(pattern: AstPattern, selectorVal: IrVal, originLoc: DebugLocation,
        sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR,
        matchedBlockLoc!: Option<DebugLocation> = None): (BlockId, BlockId) {
        let falseBlock = CreateBlock()
        let trueBlock = CreateBlock()
        let queue = ArrayList<(AstPattern, IrVal)>()
        queue.add((pattern, selectorVal))
        var newBlock = CreateBlock()
        let patternLoc = if (let Some(matched) <- matchedBlockLoc) { matched } else { TranslateLocation(pattern) }
        if (sourceExpr != SourceExpr.QUEST) {
            SetBlockLocation(CurrentBlock(), patternLoc)
        }
        if (TranslatorAST.IsMatchSource(sourceExpr)) {
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        }
        while (!queue.isEmpty()) {
            let cond = DispatchingPattern(queue, trueBlock, newBlock, originLoc)
            if (let Some(condValue) <- cond) {
                let nextBlock = if (queue.isEmpty()) { trueBlock } else { newBlock }
                if (sourceExpr != SourceExpr.QUEST) {
                    SetBlockLocation(nextBlock, patternLoc)
                }
                if (TranslatorAST.IsMatchSource(sourceExpr)) {
                    AppendAttrs(emit.body.ReadBlock(nextBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
                }
                CreateWrappedBranch(sourceExpr, GetDerefedValue(condValue), nextBlock, falseBlock, CurrentBlock())
                currentBlock = nextBlock
                if (!queue.isEmpty()) {
                    newBlock = CreateBlock()
                }
            } else if (queue.isEmpty()) {
                if (sourceExpr != SourceExpr.QUEST) {
                    SetBlockLocation(CurrentBlock(), patternLoc)
                }
                let createdGoTo6121 = emit.CreateGoTo(trueBlock, CurrentBlock())
                if (TranslatorAST.IsMatchSource(sourceExpr)) {
                    EnableExprAttr(createdGoTo6121, Attribute.MATCH_PATTERN)
                    AppendAttrs(emit.body.ReadBlock(trueBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
                }
            }
        }
        emit.body.RemoveBlock(newBlock)
        return (falseBlock, trueBlock)
    }

    private func CollectingSubPatterns(patternTy: AstTy, patterns: ArrayList<AstPattern>, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>, offset!: Int64 = 0): Unit {
        if (patterns.isEmpty()) {
            return
        }
        let indexes = ArrayList<UInt64>()
        let funcTy = patternTy as AstFuncTy
        let isEnumField = funcTy.isSome()
        let typeArgs = if (let Some(realFuncTy) <- funcTy) {
            realFuncTy.paramTys
        } else {
            patternTy.typeArgs
        }
        CJC_ASSERT(typeArgs.size == patterns.size)
        var index: Int64 = 0
        while (index < patterns.size) {
            indexes.add(UInt64(index + offset))
            collectRecursively(patterns[index], typeArgs[index], value, queue, indexes, isEnumField)
            indexes.remove(at: indexes.size - 1)
            index++
        }
    }

    private func collectRecursively(pattern: AstPattern, ty: AstTy, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>, indexes: ArrayList<UInt64>, isEnumField: Bool): Unit {
        if (pattern.astKind == ASTKind.WILDCARD_PATTERN) {
            queue.add((pattern, value))
            return
        }
        let tuplePattern = pattern as AstTuplePattern
        if (tuplePattern.isNone() || isEnumField) {
            let elementTy = TranslateType(ty)
            let elementVal = emit.CreateField(elementTy, value, indexes.toArray(), CurrentBlock())
            queue.add((pattern, elementVal))
            return
        }
        let realTuplePattern = tuplePattern.getOrThrow()
        var idx: Int64 = 0
        while (idx < realTuplePattern.patterns.size) {
            indexes.add(UInt64(idx))
            collectRecursively(realTuplePattern.patterns[idx], RequireAstTy(realTuplePattern).typeArgs[idx], value,
                queue, indexes, isEnumField)
            indexes.remove(at: indexes.size - 1)
            idx++
        }
    }

    private func HandleVarPattern(varPattern: AstVarPattern, value: IrVal, trueBlock: BlockId): Unit {
        let backupBlock = CurrentBlock()
        currentBlock = trueBlock
        var val = if (varPattern.desugarExpr.isSome()) { GetDerefedValue(value) } else { value }
        let varType = TranslateType(varPattern)
        let loc = TranslateLocation(varPattern)
        let varDecl = varPattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR VarPattern has no VarDecl")
        if (opts.enableCompileDebug || opts.enableCoverage) {
            let alloca = emit.CreateAllocate(builder.context.GetRefTy(varType), varType, trueBlock)
            if (!varDecl.TestAttr(AstAttribute.COMPILER_ADD)) {
                SetSourceName(alloca, varDecl.identifier.Val())
                let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), alloca, varDecl.identifier.Val(),
                    trueBlock)
                SetExpressionLocation(debugInfo, loc)
            }
            CreateAndAppendWrappedStore(val, alloca, trueBlock, loc)
            let createdLoad6192 = Load(varType, alloca, trueBlock)
            val = createdLoad6192
        } else {
            val = TypeCastOrBoxIfNeeded(val, varType, loc)
        }
        AppendAttrs(val.id, ArenaAttr(Attribute.READONLY), 0)
        currentBlock = backupBlock
        if (let Some(desugarExpr) <- varPattern.desugarExpr) {
            SetExprValue(desugarExpr, val)
        } else {
            SetSymbolTable(varDecl, val)
        }
    }

    private func HandleEnumPattern(enumPattern: AstEnumPattern, value: IrVal, queue: ArrayList<(AstPattern, IrVal)>,
        trueBlock: BlockId, originLoc: DebugLocation): IrVal {
        let enumIdx = GetEnumIDValue(RequireAstTy(enumPattern), value)
        let selectorTy = GetSelectorType((RequireAstTy(enumPattern) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum pattern type is not EnumTy"))
        let enumId = TranslatorAST.GetEnumPatternID(enumPattern)
        let idValue = if (selectorTy.IsBoolean()) {
            let createdConstant6212 = emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0u64), CurrentBlock())
            createdConstant6212
        } else {
            let createdConstant6214 = emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
            createdConstant6214
        }
        let cond = emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), enumIdx,
            idValue, CurrentBlock())
        SetExpressionLocation(cond, originLoc)
        let backBlock = CurrentBlock()
        currentBlock = trueBlock
        var enumValue = value
        if (!enumPattern.patterns.isEmpty()) {
            enumValue = CastEnumValueToConstructorTupleType(enumValue, enumPattern)
        }
        CollectingSubPatterns(RequireAstTy(TranslatorAST.RequireExpr(enumPattern.constructor, "enum pattern constructor")),
            enumPattern.patterns, enumValue, queue, offset: 1)
        currentBlock = backBlock
        return cond
    }

    internal func GetSelectorType(ty: AstEnumTy): Type {
        let enumDecl = ty.decl ??
            throw IllegalStateException("faithful AST2CHIR enum ty has no decl")
        return if (TranslatorAST.IsOptionLikeEnumDecl(enumDecl)) {
            builder.context.GetBoolTy()
        } else {
            builder.context.GetUInt32Ty()
        }
    }

    private func HandleConstPattern(constPattern: AstConstPattern, value: IrVal, originLoc: DebugLocation): IrVal {
        if (constPattern.operatorCallExpr.isNone()) {
            let litVal = TranslateExprArg(TranslatorAST.RequireExpr(constPattern.literal, "const pattern literal"))
            SetSkipPrintWarning(litVal)
            let cond = emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), value,
                litVal, CurrentBlock())
            SetExpressionLocation(cond, originLoc)
            return cond
        }
        let operatorCallExpr = constPattern.operatorCallExpr.getOrThrow()
        let base = TranslatorAST.ConstPatternOperatorBase(operatorCallExpr)
        SetExprValue(base, value)
        return TranslateExprArg(operatorCallExpr)
    }

    internal func TypePatternFlags(pattern: AstTypePattern): (Bool, Bool) {
        let original = (pattern.matchBeforeRuntime, pattern.needRuntimeTypeCheck)
        if (subst.isNone() || pattern.matchBeforeRuntime) { return original }
        let registry = mono.getOrThrow()
        let input = registry.catalog.patternInputTypes.get(pattern.objectId) ?? pattern.ctxExpr.flatMap({ e => e.GetTy() }) ?? return original
        let patternTy = pattern.typeNode.flatMap({ t => t.GetTy() }) ?? return original
        let target = ResolveType(input)
        let expected = ResolveType(patternTy)
        let matches = registry.manager.IsSubtype(target, expected, implicitBoxed: true, allowOptionBox: false)
        return (matches, !matches && IsNeedRuntimeCheck(registry.manager, target, expected))
    }

    private func HandleTypePattern(typePattern: AstTypePattern, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>): Option<IrVal> {
        let innerPattern = TranslatorAST.RequirePattern(typePattern.pattern, "type pattern inner")
        let (matches, check) = TypePatternFlags(typePattern)
        if (matches) {
            if (let Some(desugarExpr) <- typePattern.desugarExpr) {
                let desugarVarPattern = typePattern.desugarVarPattern ??
                    throw IllegalStateException("faithful AST2CHIR type pattern missing desugar var pattern")
                let desugarVarDecl = desugarVarPattern.varDecl ??
                    throw IllegalStateException("faithful AST2CHIR type pattern missing desugar var decl")
                SetSymbolTable(desugarVarDecl, value)
                let newVal = Translator.TranslateASTNode(desugarExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR type pattern desugar produced no value")
                queue.add((innerPattern, newVal))
            } else if (innerPattern.astKind == ASTKind.VAR_PATTERN) {
                queue.add((innerPattern, value))
            }
            return None
        }
        let typeNode = typePattern.typeNode ??
            throw IllegalStateException("faithful AST2CHIR type pattern has no type node")
        let targetTy = TranslateType(typeNode)
        queue.add((innerPattern, value))
        if (check) {
            return emit.CreateInstanceOf(builder.context.GetBoolTy(), value, targetTy, CurrentBlock())
        }
        return emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(false), CurrentBlock())
    }

    private func TranslateConditionMatches(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let endBlock = CreateBlock()
        var isStillReachable = true
        let caseSize = matchExpr.matchCaseOthers.size
        scopeInfo.add(-1)
        var idx: Int64 = 0
        while (idx < caseSize) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let current = matchExpr.matchCaseOthers[idx]
            let baseBlock = CurrentBlock()
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(current.exprOrDecls, "condition match body"),
                retVal, endBlock)
            if (!isStillReachable) {
                idx++
                continue
            }
            let matchCaseExpr = TranslatorAST.RequireExpr(current.matchExpr, "condition match expr")
            if (matchCaseExpr.astKind == ASTKind.WILDCARD_EXPR) {
                emit.CreateGoTo(currentBody, baseBlock)
                isStillReachable = false
            } else {
                currentBlock = baseBlock
                let nextBlock = CreateBlock()
                let cond = Translator.TranslateASTNode(matchCaseExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR condition match case produced no value")
                emit.CreateBranch(cond, currentBody, nextBlock, CurrentBlock())
                currentBlock = nextBlock
                if (idx == caseSize - 1) {
                    AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.UNREACHABLE), 0)
                }
            }
            idx++
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        currentBlock = endBlock
    }

    internal func GetJumpablePatternVal(pattern: AstPattern): UInt64 {
        CJC_ASSERT(pattern.astKind == ASTKind.CONST_PATTERN || pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN ||
            pattern.astKind == ASTKind.ENUM_PATTERN)
        if (let Some(constPattern) <- (pattern as AstConstPattern)) {
            return GetConstPatternVal(constPattern)
        }
        return TranslatorAST.GetEnumPatternID(TranslatorAST.GetRealEnumPattern(pattern))
    }

    private func IsOptimizableEnumTy(ty: AstTy): Bool {
        CJC_ASSERT(ty.IsEnum())
        let enumTy = (ty as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum ty is not EnumTy")
        if (GetSelectorType(enumTy).IsBoolean()) {
            return false
        }
        let enumDecl = ((AstTy.GetDeclOfTy(Some(ty)) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")
        if (enumDecl.hasEllipsis) {
            return false
        }
        for (ctor in enumDecl.constructors) {
            if (let Some(ctorTy) <- ctor.GetTy()) {
                if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                    CJC_ASSERT(!funcTy.paramTys.isEmpty())
                    if (!TranslatorAST.IsOptimizableTy(funcTy.paramTys[0])) {
                        return false
                    }
                }
            }
        }
        return true
    }

    private func TranslateMatchAsTable(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        let selectorVal = Translator.TranslateASTNode(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"), this) ??
            throw IllegalStateException("faithful AST2CHIR match selector produced no value")
        SetSkipPrintWarning(selectorVal)
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        if (let None <- enumDecl) {
            TranslateTrivialMatchAsTable(matchExpr, selectorVal, retVal, 0)
        } else if (!enumDecl.getOrThrow().hasArguments || TranslatorAST.WithoutEnumSubPattern(matchExpr)) {
            TranslateTrivialMatchAsTable(matchExpr, GetEnumIDValue(selectorTy, selectorVal), retVal,
                enumDecl.getOrThrow().constructors.size)
        } else {
            TranslateEnumPatternMatchAsTable(matchExpr, selectorVal, retVal)
        }
    }

    private func TranslateTrivialMatchAsTable(matchExpr: AstMatchExpr, selectorVal: IrVal, retVal: Option<IrVal>,
        countOfPatterns: Int64): Unit {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = CurrentBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        var defaultBlock = endBlock
        var isStillReachable = true
        scopeInfo.add(-1)
        for (curCase in matchExpr.matchCases) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(curCase.exprOrDecls, "match case body"), retVal,
                endBlock)
            SetSkipDceWarning(curCase, currentBody)
            CJC_ASSERT(!curCase.patterns.isEmpty())
            if (!isStillReachable) {
                continue
            }
            if (curCase.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                defaultBlock = currentBody
                SetBlockLocation(defaultBlock, TranslateLocation(curCase.patterns[0]))
                isStillReachable = false
                continue
            }
            for (pattern in curCase.patterns) {
                let patternVal = GetJumpablePatternVal(pattern)
                SetBlockLocation(currentBody, TranslateLocation(pattern))
                if (indexToBodies.contains(patternVal)) {
                    continue
                }
                indexToBodies[patternVal] = currentBody
                CJC_ASSERT(!indexToBodies.isEmpty())
                if (Int64(indexToBodies.size) == countOfPatterns) {
                    isStillReachable = false
                }
            }
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        if ((defaultBlock == endBlock)) {
            defaultBlock = CreateUnreachableMatchDefaultBlock()
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector")) as
            AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedVal = TypeCastOrBoxIfNeeded(selectorVal, targetType, ValueLocation(selectorVal),
            needCheck: false)
        let term = emit.CreateMultiBranch(castedVal, defaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetExpressionLocation(term, TranslateLocation(matchExpr))
        SetBranchSource(term, SourceExpr.MATCH_EXPR)
        currentBlock = endBlock
    }

    private func CreateUnreachableMatchDefaultBlock(): BlockId {
        let block = CreateBlock()
        emit.CreateExit(None, block)
        AppendAttrs(emit.body.ReadBlock(block).value, ArenaAttr(Attribute.UNREACHABLE), 0)
        return block
    }

    internal func TranslateEnumPatternMatchAsTable(matchExpr: AstMatchExpr, enumVal: IrVal,
        retVal: Option<IrVal>): Unit {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        var firstDefaultBlock = endBlock
        let firstSelectorVal = GetEnumIDValue(RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector")), enumVal)
        let matchInfo = ArenaEnumMatchInfo()
        var wildcardIdx = matchExpr.matchCases.size
        scopeInfo.add(-1)
        var idx: Int64 = 0
        while (idx < matchExpr.matchCases.size) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let matchCase = matchExpr.matchCases[idx]
            CJC_ASSERT(!matchCase.patterns.isEmpty())
            if (!isStillReachable) {
                idx++
                continue
            }
            if (matchCase.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                isStillReachable = false
                firstDefaultBlock = TranslateMatchCaseBody(TranslatorAST.RequireBlock(matchCase.exprOrDecls, "match case body"),
                    retVal, endBlock)
                SetBlockLocation(firstDefaultBlock, TranslateLocation(matchCase.patterns[0].begin,
                    matchCase.patterns[0].end))
                SetSkipDceWarning(matchCase, firstDefaultBlock)
                wildcardIdx = idx
                idx++
                continue
            }
            for (pattern in matchCase.patterns) {
                CollectEnumPatternInfo(pattern, matchInfo, idx)
            }
            idx++
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        if ((firstDefaultBlock == endBlock)) {
            firstDefaultBlock = CreateUnreachableMatchDefaultBlock()
        }
        currentBlock = baseBlock
        let createdMultiBranch6510 = emit.CreateMultiBranch(firstSelectorVal, firstDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetBranchSource(createdMultiBranch6510, SourceExpr.MATCH_EXPR)
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumVal, firstDefaultBlock,
            sourceExpr: SourceExpr.MATCH_CASE)
        var caseIdx: Int64 = 0
        while (caseIdx < matchExpr.matchCases.size) {
            if (caseIdx == wildcardIdx) {
                caseIdx++
                continue
            }
            let bodyBlock = TranslateMatchCaseBody(TranslatorAST.RequireBlock(matchExpr.matchCases[caseIdx].exprOrDecls,
                "match case body"), retVal, endBlock)
            SetSkipDceWarning(matchExpr.matchCases[caseIdx], bodyBlock)
            if (let Some(branchBlocks) <- branchInfos.get(caseIdx)) {
                for (block in branchBlocks) {
                    emit.CreateGoTo(bodyBlock, block)
                }
            }
            caseIdx++
        }
        currentBlock = endBlock
    }

    internal func CollectEnumPatternInfo(pattern: AstPattern, info: ArenaEnumMatchInfo, caseId: Int64): Unit {
        let enumPattern = TranslatorAST.GetRealEnumPattern(pattern)
        let patternVal = TranslatorAST.GetEnumPatternID(enumPattern)
        if (!info.firstSwitchBlocks.contains(patternVal)) {
            let block = CreateBlock()
            SetBlockLocation(block, TranslateLocation(pattern))
            AppendAttrs(emit.body.ReadBlock(block).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            SetBlockAnnotation(block, CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64(caseId))
            info.firstSwitchBlocks[patternVal] = block
        }
        let switchInfo = SecondSwitchInfo(enumPattern, caseId, TranslateLocation(pattern))
        if (!info.indexToBodies.contains(patternVal)) {
            info.indexToBodies[patternVal] = TreeMap<UInt64, ArrayList<SecondSwitchInfo>>()
        }
        let secondSwitchMap = info.indexToBodies.get(patternVal).getOrThrow()
        if (enumPattern.patterns.isEmpty()) {
            if (!info.innerDefaultInfos.contains(patternVal)) {
                info.innerDefaultInfos[patternVal] = ArrayList<SecondSwitchInfo>()
            }
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
            return
        }
        let secondValPattern = enumPattern.patterns[0]
        if (secondValPattern.astKind == ASTKind.WILDCARD_PATTERN) {
            if (!info.innerDefaultInfos.contains(patternVal)) {
                info.innerDefaultInfos[patternVal] = ArrayList<SecondSwitchInfo>()
            }
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
        } else if (info.innerDefaultInfos.contains(patternVal)) {
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
        } else {
            CJC_ASSERT(secondValPattern.astKind == ASTKind.CONST_PATTERN)
            let secondVal = GetConstPatternVal((secondValPattern as AstConstPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected const second pattern"))
            if (!secondSwitchMap.contains(secondVal)) {
                secondSwitchMap[secondVal] = ArrayList<SecondSwitchInfo>()
            }
            secondSwitchMap.get(secondVal).getOrThrow().add(switchInfo)
        }
    }

    internal func TranslateSecondLevelAsTable(info: ArenaEnumMatchInfo, enumVal: IrVal,
        firstDefaultBlock: BlockId, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): HashMap<Int64, ArrayList<BlockId>> {
        let blockBranchInfos = HashMap<Int64, ArrayList<BlockId>>()
        for (firstIdx in info.indexToBodies.keys()) {
            let secondMap = info.indexToBodies.get(firstIdx).getOrThrow()
            let firstLevelBlock = info.firstSwitchBlocks.get(firstIdx).getOrThrow()
            AppendAttrs(emit.body.ReadBlock(firstLevelBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            let found = info.innerDefaultInfos.get(firstIdx)
            let fallbackCaseId = if (let Some(defaults) <- found) {
                if (!defaults.isEmpty()) { Some(defaults[0].caseId) } else { None<Int64> }
            } else {
                None<Int64>
            }
            var secondDefaultBlock = firstDefaultBlock
            if (let None <- found) {
                secondDefaultBlock = firstDefaultBlock
            } else if (!found.getOrThrow().isEmpty() && found.getOrThrow()[0].ep.patterns.isEmpty()) {
                let caseId = found.getOrThrow()[0].caseId
                if (!blockBranchInfos.contains(caseId)) {
                    blockBranchInfos[caseId] = ArrayList<BlockId>()
                }
                blockBranchInfos.get(caseId).getOrThrow().add(firstLevelBlock)
            } else {
                secondDefaultBlock = if (secondMap.isEmpty()) { firstLevelBlock } else { CreateBlock() }
                TranslateSecondLevelTable(firstDefaultBlock, secondDefaultBlock, enumVal, found.getOrThrow(),
                    blockBranchInfos, sourceExpr, fallbackCaseId)
            }
            if (secondMap.isEmpty()) {
                continue
            }
            currentBlock = firstLevelBlock
            var firstSecondKey = 0u64
            var hasFirstSecondKey = false
            for (secondKey in secondMap.keys()) {
                firstSecondKey = secondKey
                hasFirstSecondKey = true
                break
            }
            CJC_ASSERT(hasFirstSecondKey)
            CJC_ASSERT(!secondMap.get(firstSecondKey).getOrThrow().isEmpty())
            let enumPattern = secondMap.get(firstSecondKey).getOrThrow()[0].ep
            CJC_ASSERT(!enumPattern.patterns.isEmpty())
            let firstPattern = enumPattern.patterns[0]
            TranslatorAST.PrintDebugMessage(opts.chirDebugOptimizer, enumPattern)
            CJC_ASSERT(RequireAstTy(firstPattern).IsInteger() || RequireAstTy(firstPattern).IsRune())
            let selectorTy = TranslateType(firstPattern)
            let enumValueTuple = CastEnumValueToConstructorTupleType(enumVal, enumPattern)
            let secondPath = ArrayList<UInt64>()
            secondPath.add(1u64)
            let secondSelectVar = emit.CreateField(selectorTy, enumValueTuple, secondPath.toArray(),
                CurrentBlock())
            let indexes = ArrayList<UInt64>()
            let blocks = ArrayList<BlockId>()
            for (index in secondMap.keys()) {
                indexes.add(index)
                let block = CreateBlock()
                blocks.add(block)
                TranslateSecondLevelTable(secondDefaultBlock, block, enumVal, secondMap.get(index).getOrThrow(),
                    blockBranchInfos, sourceExpr, fallbackCaseId)
            }
            currentBlock = firstLevelBlock
            let firstCaseId = BlockCaseId(firstLevelBlock)
            let tableSourceExpr = if (let Some(fallback) <- fallbackCaseId) {
                if (let Some(first) <- firstCaseId) {
                    if (fallback == first) { SourceExpr.MATCH_EXPR } else { sourceExpr }
                } else {
                    sourceExpr
                }
            } else {
                sourceExpr
            }
            let createdMultiBranch6624 = emit.CreateMultiBranch(TypeCastOrBoxIfNeeded(secondSelectVar, builder.context.GetUInt64Ty(),
                ValueLocation(secondSelectVar), needCheck: false), secondDefaultBlock, indexes.toArray(), blocks.toArray(),
                firstLevelBlock)

            SetBranchSource(createdMultiBranch6624, tableSourceExpr)
            EnableExprAttr(createdMultiBranch6624, Attribute.MATCH_PATTERN)
        }
        return blockBranchInfos
    }

    private func TranslateSecondLevelTable(endBlock: BlockId, tableBlock: BlockId, enumVal: IrVal,
        infos: ArrayList<SecondSwitchInfo>, blockBranchInfos: HashMap<Int64, ArrayList<BlockId>>,
        sourceExpr: SourceExpr, fallbackCaseId: Option<Int64>): Unit {
        currentBlock = tableBlock
        var hasGotoBase = false
        CJC_ASSERT(!infos.isEmpty())
        CJC_ASSERT(!infos[0].ep.patterns.isEmpty())
        let isWildcardPattern = infos[0].ep.patterns[0].astKind == ASTKind.WILDCARD_PATTERN
        var idx: Int64 = 0
        while (idx < infos.size) {
            let current = infos[idx]
            SetBlockLocation(CurrentBlock(), current.loc)
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            SetBlockAnnotation(CurrentBlock(), CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64(current.caseId))
            let nextCaseId = if (idx + 1 < infos.size) { Some(infos[idx + 1].caseId) } else { fallbackCaseId }
            let patternSourceExpr = if (let Some(next) <- nextCaseId) {
                if (next == current.caseId) { SourceExpr.MATCH_EXPR } else { sourceExpr }
            } else {
                sourceExpr
            }
            let trueBlock = if (!hasGotoBase && current.ep.patterns.size == 1) { tableBlock } else { CreateBlock() }
            hasGotoBase = hasGotoBase || current.ep.patterns.size == 1
            let falseBlock = if (idx + 1 == infos.size) { endBlock } else { CreateBlock() }
            let queue = ArrayList<(AstPattern, IrVal)>()
            let elementTys = ((TranslatorAST.RequireEnumPatternConstructor(current.ep).GetTy() ??
                throw IllegalStateException("faithful AST2CHIR enum constructor has no type")) as AstFuncTy) ??
                throw IllegalStateException("faithful AST2CHIR enum constructor type is not FuncTy")
            let start: Int64 = if (isWildcardPattern &&
                current.ep.patterns[0].astKind != ASTKind.WILDCARD_PATTERN) { 0 } else { 1 }
            var patternIdx = start
            while (patternIdx < current.ep.patterns.size) {
                let elementTy = TranslateType(elementTys.paramTys[patternIdx])
                let enumValueTuple = CastEnumValueToConstructorTupleType(enumVal, current.ep)
                let path = ArrayList<UInt64>()
                path.add(UInt64(1 + patternIdx))
                let elementVal = emit.CreateField(elementTy, enumValueTuple, path.toArray(), CurrentBlock())
                queue.add((current.ep.patterns[patternIdx], elementVal))
                patternIdx++
            }
            var newBlock = CreateBlock()
            while (!queue.isEmpty()) {
                let originLoc = if (let Some(ctxExpr) <- current.ep.ctxExpr) {
                    TranslateLocation(ctxExpr.begin, ctxExpr.end)
                } else {
                    TranslateLocation(current.ep)
                }
                let cond = DispatchingPattern(queue, trueBlock, newBlock, originLoc)
                if (let Some(condValue) <- cond) {
                    let nextBlock = if (queue.isEmpty()) { trueBlock } else { newBlock }
                    CreateWrappedBranch(patternSourceExpr, condValue, nextBlock, falseBlock, CurrentBlock())
                    currentBlock = nextBlock
                } else if (queue.isEmpty()) {
                    emit.CreateGoTo(trueBlock, CurrentBlock())
                }
                if (cond.isSome() && !queue.isEmpty()) {
                    newBlock = CreateBlock()
                }
            }
            emit.body.RemoveBlock(newBlock)
            let lastExpr = emit.body.ReadBlock(CurrentBlock()).lastExpr
            if (CurrentBlock() != trueBlock && (lastExpr == ARENA_INVALID_ID || !emit.body.IsTerminator(lastExpr))) {
                emit.CreateGoTo(trueBlock, CurrentBlock())
            }
            if (!blockBranchInfos.contains(current.caseId)) {
                blockBranchInfos[current.caseId] = ArrayList<BlockId>()
            }
            blockBranchInfos.get(current.caseId).getOrThrow().add(trueBlock)
            if (idx + 1 < infos.size) {
                currentBlock = falseBlock
            }
            idx++
        }
    }
}
