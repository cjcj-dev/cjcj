package cjcj::chir

import std.collection.*
import cjcj::utils.CJC_ASSERT
import cjcj::ast.ASTKind
import cjcj::ast.IsCondition as AstIsCondition
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.DoWhileExpr as AstDoWhileExpr
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.Expr as AstExpr
import cjcj::ast.IfExpr as AstIfExpr
import cjcj::ast.LetPatternDestructor as AstLetPatternDestructor
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.SugarKind as AstSugarKind
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.Ty as AstTy
import cjcj::ast.WhileExpr as AstWhileExpr

extend Translator {
    private func TranslateIfCondition(expr: AstExpr, trueBlock: BlockId, falseBlock: BlockId): Unit {
        if (let Some(parenExpr) <- (expr as AstParenExpr)) {
            TranslateIfCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized if condition"), trueBlock, falseBlock)
            return
        }
        if (let Some(letPattern) <- (expr as AstLetPatternDestructor)) {
            TranslateLetPatternCondition(letPattern, trueBlock, falseBlock)
            return
        }
        if (let Some(binaryExpr) <- (expr as AstBinaryExpr)) {
            if ((binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) &&
                TranslatorAST.IfConditionHasLetPattern(binaryExpr)) {
                let group = emit.body.ReadBlock(CurrentBlock()).group
                let rightEntry = emit.CreateBlock(group)
                if (binaryExpr.op == AstTokenKind.AND) {
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if && lhs"), rightEntry, falseBlock)
                    currentBlock = rightEntry
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if && rhs"), trueBlock, falseBlock)
                } else {
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if || lhs"), trueBlock, rightEntry)
                    currentBlock = rightEntry
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if || rhs"), trueBlock, falseBlock)
                }
                return
            }
        }
        let cond = Translator.TranslateASTNode(expr, this) ??
            throw IllegalStateException("faithful AST2CHIR if condition produced no value")
        emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
    }

    private func TranslateLetPatternCondition(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        if (CanOptimizeLetPatternToSwitch(letPattern)) {
            TranslateLetPatternConditionAsTable(letPattern, trueBlock, falseBlock)
            return
        }
        TranslateLetPatternConditionAsMatch(letPattern, trueBlock, falseBlock)
    }

    private func TranslateLetPatternConditionAsMatch(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let selector = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let originLoc = TranslateLocation(letPattern)
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        let (patternFalseBlock, patternTrueBlock) = if (letPattern.patterns.size == 1) {
            TranslateNestingCasePattern(letPattern.patterns[0], selector, originLoc, sourceExpr: SourceExpr.IF_EXPR)
        } else {
            TranslateOrPattern(letPattern.patterns, selector, originLoc)
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        emit.CreateGoTo(trueBlock, patternTrueBlock)
        emit.CreateGoTo(falseBlock, patternFalseBlock)
    }

    private func TranslateLetPatternConditionAsTable(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let selectorVal = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        let (patternTrueBlock, patternFalseBlock) = if (let None <- enumDecl) {
            TranslateTrivialLetPatternAsTable(letPattern, selectorVal, 0)
        } else if (!enumDecl.getOrThrow().hasArguments || TranslatorAST.DoesNotHaveEnumSubpattern(letPattern)) {
            TranslateTrivialLetPatternAsTable(letPattern, GetEnumIDValue(selectorTy, selectorVal),
                enumDecl.getOrThrow().constructors.size)
        } else {
            TranslateEnumLetPatternMatchAsTable(letPattern, selectorVal)
        }
        emit.CreateGoTo(trueBlock, patternTrueBlock)
        if (let Some(block) <- patternFalseBlock) {
            emit.CreateGoTo(falseBlock, block)
        }
    }

    private func TranslateEnumLetPatternMatchAsTable(letPattern: AstLetPatternDestructor,
        enumVal: IrVal): (BlockId, Option<BlockId>) {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        var firstDefaultBlock = falseBlock
        let firstSelectorVal = GetEnumIDValue(RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer")),
            enumVal)
        let matchInfo = ArenaEnumMatchInfo()
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            isStillReachable = false
            firstDefaultBlock = trueBlock
            SetBlockLocation(firstDefaultBlock, TranslateLocation(letPattern.patterns[0]))
        }
        for (pattern in letPattern.patterns) {
            CollectEnumPatternInfo(pattern, matchInfo, 0)
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        emit.CreateMultiBranch(firstSelectorVal, firstDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumVal, firstDefaultBlock)
        if (let Some(branchBlocks) <- branchInfos.get(0)) {
            for (block in branchBlocks) {
                emit.CreateGoTo(trueBlock, block)
            }
        }
        currentBlock = falseBlock
        return (trueBlock, if (isStillReachable) { Some(falseBlock) } else { None })
    }

    private func TranslateTrivialLetPatternAsTable(letPattern: AstLetPatternDestructor, selectorVal: IrVal,
        countOfPatterns: Int64): (BlockId, Option<BlockId>) {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        var defaultBlock: Option<BlockId> = None
        var isStillReachable = true
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        CJC_ASSERT(!letPattern.patterns.isEmpty())
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            let patternBlock = CreateBlock()
            isStillReachable = false
            defaultBlock = Some(patternBlock)
        } else {
            for (pattern in letPattern.patterns) {
                let patternVal = GetJumpablePatternVal(pattern)
                let patternBlock = CreateBlock()
                SetBlockLocation(patternBlock, TranslateLocation(pattern))
                emit.CreateGoTo(trueBlock, patternBlock)
                if (indexToBodies.contains(patternVal)) {
                    continue
                }
                indexToBodies[patternVal] = patternBlock
                if (Int64(indexToBodies.size) == countOfPatterns) {
                    isStillReachable = false
                    defaultBlock = Some(patternBlock)
                }
            }
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        if (let None <- defaultBlock) {
            defaultBlock = Some(CreateBlock())
        }
        let realDefaultBlock = defaultBlock.getOrThrow()
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer,
            "if-let initializer")) as AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedVal = TypeCastOrBoxIfNeeded(selectorVal, targetType, INVALID_LOCATION)
        let term = emit.CreateMultiBranch(castedVal, realDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetExpressionLocation(term, TranslateLocation(letPattern))
        currentBlock = realDefaultBlock
        return (trueBlock, if (isStillReachable) { Some(realDefaultBlock) } else { None })
    }

    private func TranslateCondition(cond: AstExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        if (let Some(parenExpr) <- (cond as AstParenExpr)) {
            return TranslateCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized if condition"), isRightmost, impl)
        }
        if (let Some(letPattern) <- (cond as AstLetPatternDestructor)) {
            return TranslateLetPattern(letPattern, isRightmost, impl)
        }
        if (let Some(binaryExpr) <- (cond as AstBinaryExpr)) {
            if ((binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) &&
                (AstIsCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if condition left operand")) ||
                AstIsCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if condition right operand")))) {
                return TranslateBinary(binaryExpr, isRightmost, impl)
            }
        }
        return TranslateNormalCondition(cond, isRightmost, impl)
    }

    private func TranslateNormalCondition(cond: AstExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let value = TranslateExprArg(cond)
        let loc = TranslateLocation(cond.begin, cond.end)
        let current = CurrentBlock()
        if (isRightmost) {
            let trueBlock = TranslateTrueBlock(impl)
            let falseBlock = TranslateFalseBlock(impl)
            currentBlock = current
            let branch = CreateBranch(value, current, trueBlock, falseBlock, impl)
            SetExpressionLocation(branch, TranslateLocation(GetExpr(impl)))
            return ArenaDanglingBlock()
        }
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        currentBlock = current
        let branch = CreateBranch(GetDerefedValue(value, loc), current, trueBlock, falseBlock, impl)
        SetExpressionLocation(branch, loc)
        return ArenaDanglingBlock(tb: Some(trueBlock), fb: Some(falseBlock))
    }

    private func MergeBlocks(left: Option<BlockId>, right: Option<BlockId>): Option<BlockId> {
        if (let Some(leftBlock) <- left) {
            if (let Some(rightBlock) <- right) {
                let _ = CreateGoto(rightBlock, leftBlock)
                return Some(rightBlock)
            }
            return Some(leftBlock)
        }
        return right
    }

    private func TranslateBinary(binaryExpr: AstBinaryExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let left = TranslateCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if condition left operand"), false, impl)
        let branchBlock = CreateBlock()
        currentBlock = branchBlock
        let right = TranslateCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if condition right operand"),
            isRightmost, impl)
        let _ = TranslateLocation(binaryExpr)
        if (binaryExpr.op == AstTokenKind.AND) {
            let _ = CreateGoto(branchBlock, left.tb.getOrThrow())
            if (left.fb.isSome()) {
                right.fb = MergeBlocks(left.fb, right.fb)
            }
        } else {
            if (let Some(leftFalseBlock) <- left.fb) {
                let _ = CreateGoto(branchBlock, leftFalseBlock)
            } else {
                AppendAttrs(emit.body.ReadBlock(branchBlock).value, ArenaAttr(Attribute.UNREACHABLE), 0)
            }
            right.tb = MergeBlocks(left.tb, right.tb)
        }
        return right
    }

    private func TranslateLetPattern(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        if (CanOptimizeLetPatternToSwitch(letPattern)) {
            return TranslateLetPatternAsTable(letPattern, isRightmost, impl)
        }
        return TranslateLetPatternAsMatch(letPattern, isRightmost, impl)
    }

    private func TranslateLetPatternAsMatch(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let selectorValue = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let originLoc = TranslateLocation(letPattern)
        var result = ArenaDanglingBlock()
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let (patternFalseBlock, patternTrueBlock) = if (letPattern.patterns.size == 1) {
                TranslateNestingCasePattern(letPattern.patterns[0], selectorValue, originLoc,
                    sourceExpr: GetSourceExpr(impl))
            } else {
                TranslateOrPattern(letPattern.patterns, selectorValue, originLoc, sourceExpr: GetSourceExpr(impl))
            }
            if (isRightmost) {
                let trueBlock = TranslateTrueBlock(impl)
                let falseBlock = TranslateFalseBlock(impl)
                SetBlockLocation(patternTrueBlock, BlockLocation(trueBlock))
                SetBlockLocation(patternFalseBlock, BlockLocation(falseBlock))
                let _ = CreateGoto(trueBlock, patternTrueBlock)
                let _ = CreateGoto(falseBlock, patternFalseBlock)
            } else {
                result = ArenaDanglingBlock(tb: Some(patternTrueBlock), fb: Some(patternFalseBlock))
            }
        }
        return result
    }

    private func TranslateLetPatternAsTable(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let selectorValue = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        // TranslateIfExpr.cpp:209-222: dispatch on the selector's enum decl. The decl must be unwrapped
        // before the downcast; casting the Option itself always yields None and lowered every enum
        // selector as a raw value (ClassStaticCast enum -> UInt32) instead of reading its constructor id.
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        let result = if (let Some(decl) <- enumDecl) {
            if (!decl.hasArguments || TranslatorAST.DoesNotHaveEnumSubpattern(letPattern)) {
                TranslateTrivialPatternAsTable(letPattern, GetEnumIDValue(selectorTy, selectorValue),
                    decl.constructors.size, impl)
            } else {
                TranslateEnumPatternMatchAsTable(letPattern, selectorValue, impl)
            }
        } else {
            TranslateTrivialPatternAsTable(letPattern, selectorValue, 0, impl)
        }
        if (isRightmost) {
            let trueBlock = TranslateTrueBlock(impl)
            let falseBlock = TranslateFalseBlock(impl)
            SetBlockLocation(result.tb.getOrThrow(), BlockLocation(trueBlock))
            if (let Some(resultFalseBlock) <- result.fb) {
                SetBlockLocation(resultFalseBlock, BlockLocation(falseBlock))
            }
            let _ = CreateGoto(trueBlock, result.tb.getOrThrow())
            if (let Some(resultFalseBlock) <- result.fb) {
                let _ = CreateGoto(falseBlock, resultFalseBlock)
            }
            return ArenaDanglingBlock()
        }
        return result
    }

    // TranslateIfExpr.cpp:241-288: first-level switch on the constructor id, second-level switch on the
    // first payload field for `let C(1, _) <- e`.
    internal func TranslateEnumPatternMatchAsTable(letPattern: AstLetPatternDestructor, enumValue: IrVal,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        var firstDefaultBlock = falseBlock
        let firstSelectorValue = GetEnumIDValue(
            RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer")), enumValue)
        let matchInfo = ArenaEnumMatchInfo()
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                isStillReachable = false
                firstDefaultBlock = trueBlock
                SetBlockLocation(firstDefaultBlock, TranslateLocation(letPattern.patterns[0]))
            }
            for (pattern in letPattern.patterns) {
                CollectEnumPatternInfo(pattern, matchInfo, 0)
            }
        }
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let term = emit.CreateMultiBranch(firstSelectorValue, firstDefaultBlock, indexes.toArray(), blocks.toArray(),
            baseBlock)
        SetBranchSource(term, GetSourceExpr(impl))
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumValue, firstDefaultBlock,
            sourceExpr: GetSourceExpr(impl))
        if (let Some(branchBlocks) <- branchInfos.get(0)) {
            for (block in branchBlocks) {
                let _ = CreateGoto(trueBlock, block)
            }
        }
        currentBlock = falseBlock
        return ArenaDanglingBlock(tb: Some(trueBlock),
            fb: if (isStillReachable) { Some(falseBlock) } else { None })
    }

    private func TranslateTrivialPatternAsTable(letPattern: AstLetPatternDestructor, value: IrVal,
        countOfPatterns: Int64, impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = currentBlock
        let trueBlock = CreateBlock()
        var defaultBlock: Option<BlockId> = None
        var isStillReachable = true
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            CJC_ASSERT(!letPattern.patterns.isEmpty())
            if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                let _ = TranslateLocation(letPattern.patterns[0])
                let patternBlock = CreateBlock()
                isStillReachable = false
                defaultBlock = Some(patternBlock)
            } else {
                for (pattern in letPattern.patterns) {
                    let patternValue = GetJumpablePatternVal(pattern)
                    let loc = TranslateLocation(pattern)
                    let patternBlock = CreateBlock()
                    SetBlockLocation(patternBlock, loc)
                    let _ = CreateGoto(trueBlock, patternBlock)
                    if (indexToBodies.contains(patternValue)) {
                        continue
                    }
                    indexToBodies[patternValue] = patternBlock
                    if (Int64(indexToBodies.size) == countOfPatterns) {
                        isStillReachable = false
                        defaultBlock = Some(patternBlock)
                    }
                }
            }
        }
        if (let None <- defaultBlock) {
            defaultBlock = Some(CreateBlock())
        }
        let realDefaultBlock = defaultBlock.getOrThrow()
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer,
            "if-let initializer")) as AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedValue = TypeCastOrBoxIfNeeded(value, targetType, DebugLocation())
        let term = emit.CreateMultiBranch(castedValue, realDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock.getOrThrow())
        SetBranchSource(term, GetSourceExpr(impl))
        SetExpressionLocation(term, TranslateLocation(letPattern))
        currentBlock = impl.endBlock
        return ArenaDanglingBlock(tb: Some(trueBlock),
            fb: if (isStillReachable) { Some(realDefaultBlock) } else { None })
    }

    internal func CreateBranch(value: IrVal, current: BlockId, trueBlock: BlockId, falseBlock: BlockId,
        impl: ArenaTranslateCondCtrlExpr): ExprId {
        let result = emit.CreateBranch(value, trueBlock, falseBlock, current)
        SetBranchSource(result, GetSourceExpr(impl))
        return result
    }

    internal func CreateGoto(destination: BlockId, source: BlockId): ExprId {
        return emit.CreateGoTo(destination, source)
    }

    private func GetExpr(impl: ArenaTranslateCondCtrlExpr): AstExpr {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return ifImpl.e
        }
        return (impl as ArenaTranslateWhileExpr).getOrThrow().e
    }

    private func GetSourceExpr(impl: ArenaTranslateCondCtrlExpr): SourceExpr {
        if (let Some(whileImpl) <- (impl as ArenaTranslateWhileExpr)) {
            return match (whileImpl.e.sugarKind) {
                case AstSugarKind.FOR_IN_EXPR => SourceExpr.FOR_IN_EXPR
                case _ => SourceExpr.WHILE_EXPR
            }
        }
        let ifImpl = (impl as ArenaTranslateIfExpr).getOrThrow()
        return match (ifImpl.e.sugarKind) {
            case AstSugarKind.FOR_IN_EXPR => SourceExpr.FOR_IN_EXPR
            case _ => SourceExpr.IF_EXPR
        }
    }

    private func TranslateTrueBlock(impl: ArenaTranslateCondCtrlExpr): BlockId {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return TranslateTrueBlock(ifImpl)
        }
        return TranslateTrueBlock((impl as ArenaTranslateWhileExpr).getOrThrow())
    }

    private func TranslateFalseBlock(impl: ArenaTranslateCondCtrlExpr): BlockId {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return TranslateFalseBlock(ifImpl)
        }
        return TranslateFalseBlock((impl as ArenaTranslateWhileExpr).getOrThrow())
    }

    private func TranslateTrueBlock(impl: ArenaTranslateIfExpr): BlockId {
        CJC_ASSERT(impl.trueBlock.isNone())
        CJC_ASSERT(impl.endBlock.isNone())
        impl.endBlock = Some(CreateBlock())
        TranslateSubExprToLoc(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body"), impl.retVal)
        impl.trueBlock = Some(GetBlockByAST(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body")))
        let trueBlock = impl.trueBlock.getOrThrow()
        SetBlockLocation(trueBlock, TranslateLocation(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body")))
        if (impl.e.TestAttr(AstAttribute.IMPLICIT_ADD) &&
            TranslatorAST.RequireExpr(impl.e.condExpr, "if condition").TestAttr(AstAttribute.COMPILER_ADD)) {
            if (let Some(condition) <- (TranslatorAST.RequireExpr(impl.e.condExpr, "if condition") as AstLitConstExpr)) {
                if (RequireAstTy(condition).IsBoolean() && condition.constNumValue.asBoolean) {
                    SetBlockSkip(trueBlock, SkipKind.SKIP_DCE_WARNING)
                }
            }
        }
        SetSkipCheck(CreateGoto(impl.endBlock.getOrThrow(), CurrentBlock()), SkipKind.SKIP_DCE_WARNING)
        return trueBlock
    }

    private func TranslateFalseBlock(impl: ArenaTranslateIfExpr): BlockId {
        CJC_ASSERT(impl.falseBlock.isNone())
        CJC_ASSERT(impl.endBlock.isSome())
        if (let Some(elseBody) <- impl.e.elseBody) {
            let _ = TranslateLocation(impl.e)
            if (let Some(block) <- (elseBody as AstBlock)) {
                TranslateSubExprToLoc(block, impl.retVal)
                impl.falseBlock = Some(GetBlockByAST(block))
            } else {
                impl.falseBlock = Some(CreateBlock())
                currentBlock = impl.falseBlock
                TranslateSubExprToLoc(elseBody, impl.retVal)
            }
            let falseBlock = impl.falseBlock.getOrThrow()
            SetBlockLocation(falseBlock, TranslateLocation(elseBody))
            SetSkipCheck(CreateGoto(impl.endBlock.getOrThrow(), CurrentBlock()), SkipKind.SKIP_DCE_WARNING)
        } else {
            impl.falseBlock = impl.endBlock
        }
        return impl.falseBlock.getOrThrow()
    }

    internal func Translate(expr: AstIfExpr, impl: ArenaTranslateIfExpr): Option<IrVal> {
        let ifType = TranslateType(expr)
        let forceGenerateUnit = opts.enableCompileDebug && IsEmptyIf(expr)
        if ((!HasTypeOfNothing(expr) && !ifType.IsUnit()) || forceGenerateUnit) {
            let allocate = emit.CreateAllocate(builder.context.GetRefTy(ifType), ifType, CurrentBlock())
            SetExpressionLocation(allocate, TranslateLocation(expr))
            impl.retVal = Some(allocate)
        }
        let topResult = TranslateCondition(TranslatorAST.RequireExpr(impl.e.condExpr, "if condition"), true, impl)
        if (let Some(topTrueBlock) <- topResult.tb) {
            let _ = CreateGoto(impl.trueBlock.getOrThrow(), topTrueBlock)
        }
        if (let Some(topFalseBlock) <- topResult.fb) {
            let _ = CreateGoto(impl.falseBlock.getOrThrow(), topFalseBlock)
        }
        currentBlock = impl.endBlock
        if (let Some(returnLocation) <- impl.retVal) {
            var onlyBridges = true
            for (predecessor in Predecessors(CurrentBlock())) {
                if (emit.body.ReadBlock(predecessor).exprCount != 1) { onlyBridges = false }
            }
            if (onlyBridges) { return None }
            let result = GetDerefedValue(returnLocation, TranslateLocation(expr))
            if (forceGenerateUnit) {
                let localVar = result
                SetSkipCheck(localVar, SkipKind.SKIP_DCE_WARNING)
            }
            return Some(result)
        }
        return None
    }

    public func Visit(expr: AstIfExpr): Option<IrVal> {
        CJC_ASSERT(expr.thenBody.isSome())
        let impl = ArenaTranslateIfExpr(expr)
        return Translate(expr, impl)
    }

    internal func HasTypeOfNothing(expr: AstIfExpr): Bool {
        let elseBody = expr.elseBody ?? return false
        return RequireAstTy(TranslatorAST.RequireBlock(expr.thenBody, "if then body")).IsNothing() &&
            RequireAstTy(elseBody).IsNothing()
    }

    private func IsEmptyIf(expr: AstIfExpr): Bool {
        if (!IsEmptyBlock(TranslatorAST.RequireBlock(expr.thenBody, "if then body"))) {
            return false
        }
        if (let Some(elseBody) <- expr.elseBody) {
            if (let Some(block) <- (elseBody as AstBlock)) {
                return IsEmptyBlock(block)
            }
            if (let Some(elseIf) <- (elseBody as AstIfExpr)) {
                return IsEmptyIf(elseIf)
            }
            return false
        }
        return true
    }

    private func IsEmptyBlock(block: AstBlock): Bool {
        if (block.body.size == 1) {
            if (let Some(literal) <- (block.body[0] as AstLitConstExpr)) {
                return RequireAstTy(literal).IsUnit()
            }
            return false
        }
        return block.body.isEmpty()
    }

    private func TranslateConditionBlock(impl: ArenaTranslateWhileExpr): Unit {
        impl.conditionBlock = Some(CreateBlock())
        match (impl.e.sugarKind) {
            case AstSugarKind.FOR_IN_EXPR =>
                SetBlockSkip(impl.conditionBlock.getOrThrow(), SkipKind.SKIP_DCE_WARNING)
            case _ => ()
        }
        let _ = CreateGoto(impl.conditionBlock.getOrThrow(), CurrentBlock())
        currentBlock = impl.conditionBlock
    }

    private func TranslateTrueBlock(impl: ArenaTranslateWhileExpr): BlockId {
        CJC_ASSERT(impl.bodyBlock.isNone())
        loopTargets.Set(impl.e, ArenaLoopTarget(impl.conditionBlock.getOrThrow(), impl.endBlock.getOrThrow(),
            finallyContext.size))
        try (context = ScopeContext(scopeInfo)) {
            if (impl.e.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                context.close()
            } else {
                context.ScopePlus()
            }
            let body = TranslatorAST.RequireBlock(impl.e.body, "while body")
            TranslateSubExprToDiscarded(body)
            impl.bodyBlock = Some(GetBlockByAST(body))
            SetBlockLocation(impl.bodyBlock.getOrThrow(), TranslateLocation(body.begin, body.end))
        }
        let bodyBlockEnd = CurrentBlock()
        let branch = CreateGoto(impl.conditionBlock.getOrThrow(), bodyBlockEnd)
        SetExpressionLocation(branch, TranslateLocation(TranslatorAST.RequireExpr(impl.e.condExpr, "while condition")))
        SetSkipCheck(branch, SkipKind.SKIP_DCE_WARNING)
        loopTargets.Erase(impl.e)
        return impl.bodyBlock.getOrThrow()
    }

    private func TranslateFalseBlock(impl: ArenaTranslateWhileExpr): BlockId {
        return impl.endBlock.getOrThrow()
    }

    internal func Translate(expr: AstWhileExpr, impl: ArenaTranslateWhileExpr): Option<IrVal> {
        TranslateConditionBlock(impl)
        try (context = ScopeContext(scopeInfo)) {
            if (expr.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                context.close()
            } else {
                context.ScopePlus()
            }
            impl.endBlock = Some(CreateBlock())
            SetBlockLocation(impl.endBlock.getOrThrow(), TranslateLocation(expr))
            SetBlockSkip(impl.endBlock.getOrThrow(), SkipKind.SKIP_DCE_WARNING)
            let topResult = TranslateCondition(TranslatorAST.RequireExpr(impl.e.condExpr, "while condition"), true, impl)
            if (let Some(topTrueBlock) <- topResult.tb) {
                let _ = CreateGoto(impl.bodyBlock.getOrThrow(), topTrueBlock)
            }
            if (let Some(topFalseBlock) <- topResult.fb) {
                let _ = CreateGoto(impl.endBlock.getOrThrow(), topFalseBlock)
            }
            currentBlock = impl.endBlock
        }
        return None
    }

    public func Visit(expr: AstWhileExpr): Option<IrVal> {
        let impl = ArenaTranslateWhileExpr(expr)
        return Translate(expr, impl)
    }

    public func Visit(expr: AstDoWhileExpr): Option<IrVal> {
        let backupBlock = CurrentBlock()
        let conditionBlock = CreateBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(expr))
        loopTargets.Set(expr, ArenaLoopTarget(conditionBlock, endBlock, finallyContext.size))
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let whileLoc = TranslateLocation(TranslatorAST.RequireExpr(expr.condExpr, "do-while condition"))
            let body = TranslatorAST.RequireBlock(expr.body, "do-while body")
            TranslateSubExprToDiscarded(body)
            let trueBlock = GetBlockByAST(body)
            let gotoCondition = emit.CreateGoTo(conditionBlock, CurrentBlock())
            SetExpressionLocation(gotoCondition, whileLoc)
            SetSkipCheck(gotoCondition, SkipKind.SKIP_DCE_WARNING)
            currentBlock = conditionBlock
            let condition = TranslateExprArg(TranslatorAST.RequireExpr(expr.condExpr, "do-while condition"))
            let conditionType = condition.ty
            CJC_ASSERT(conditionType.IsBoolean() || conditionType.IsNothing() || conditionType.IsGeneric())
            let newConditionBlock = CurrentBlock()
            emit.CreateGoTo(trueBlock, backupBlock)
            let branch = emit.CreateBranch(condition, trueBlock, endBlock, newConditionBlock)
            SetExpressionLocation(branch, whileLoc)
            SetSkipCheck(branch, SkipKind.SKIP_DCE_WARNING)
            currentBlock = endBlock
        }
        return None
    }

    internal func TransShortCircuitAnd(leftValue: IrVal, rightExpr: AstExpr, loc: DebugLocation,
        isImplicitAdd: Bool): Option<IrVal> {
        let boolTy = builder.context.GetBoolTy()
        let allocate = emit.CreateAllocate(builder.context.GetRefTy(boolTy), boolTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        let resultLoc = allocate
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let thenBlock = emit.CreateBlock(parentGroup)
        let elseBlock = emit.CreateBlock(parentGroup)
        let endBlock = emit.CreateBlock(parentGroup)
        let leftType = leftValue.ty
        CJC_ASSERT(leftType.IsBoolean() || leftType.IsNothing() || leftType.IsGeneric())
        let rightLoc = TranslateLocation(rightExpr)
        CreateWrappedBranch(SourceExpr.BINARY, loc, leftValue, thenBlock, elseBlock, CurrentBlock())

        currentBlock = thenBlock
        if (!isImplicitAdd) {
            SetBlockLocation(CurrentBlock(), rightLoc)
        }
        TranslateSubExprToLoc(rightExpr, Some(resultLoc), rightLoc)
        let createdGoTo4292 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4292, loc)

        currentBlock = elseBlock
        let constantFalse = emit.CreateConstant(boolTy, BoolLiteral(false), CurrentBlock())
        SetExpressionLocation(constantFalse, loc)
        CreateAndAppendWrappedStore(constantFalse, resultLoc, CurrentBlock(), loc)
        let createdGoTo4298 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4298, loc)

        currentBlock = endBlock
        let load = Load(boolTy, resultLoc, CurrentBlock())
        SetExpressionLocation(load, loc)
        return load
    }

    internal func TransShortCircuitOr(leftValue: IrVal, rightExpr: AstExpr, loc: DebugLocation,
        isImplicitAdd: Bool): Option<IrVal> {
        let boolTy = builder.context.GetBoolTy()
        let allocate = emit.CreateAllocate(builder.context.GetRefTy(boolTy), boolTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        let resultLoc = allocate
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let thenBlock = emit.CreateBlock(parentGroup)
        let elseBlock = emit.CreateBlock(parentGroup)
        let endBlock = emit.CreateBlock(parentGroup)
        let leftType = leftValue.ty
        CJC_ASSERT(leftType.IsBoolean() || leftType.IsNothing() || leftType.IsGeneric())
        let rightLoc = TranslateLocation(rightExpr)
        CreateWrappedBranch(SourceExpr.BINARY, loc, leftValue, thenBlock, elseBlock, CurrentBlock())

        currentBlock = thenBlock
        let createdConstant4323 = emit.CreateConstant(boolTy, BoolLiteral(true), CurrentBlock())
        SetExpressionLocation(createdConstant4323, loc)
        let constantTrue = createdConstant4323
        CreateAndAppendWrappedStore(constantTrue, resultLoc, CurrentBlock(), loc)
        let createdGoTo4325 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4325, loc)

        currentBlock = elseBlock
        if (!isImplicitAdd) {
            SetBlockLocation(CurrentBlock(), rightLoc)
        }
        TranslateSubExprToLoc(rightExpr, Some(resultLoc), rightLoc)
        let createdGoTo4332 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4332, rightLoc)

        currentBlock = endBlock
        let load = Load(boolTy, resultLoc, CurrentBlock())
        SetExpressionLocation(load, loc)
        return load
    }
}
