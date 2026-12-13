package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::utils.OverflowStrategy
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.Expr as AstExpr
import cjcj::ast.ForInExpr as AstForInExpr
import cjcj::ast.ForInKind as AstForInKind
import cjcj::ast.JumpExpr as AstJumpExpr
import cjcj::ast.MatchExpr as AstMatchExpr
import cjcj::ast.Node as AstNode
import cjcj::ast.RangeExpr as AstRangeExpr
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.ReturnExpr as AstReturnExpr
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.WildcardPattern as AstWildcardPattern

extend Translator {
    public func Visit(expr: AstForInExpr): Option<IrVal> {
        return match (expr.forInKind) {
            case AstForInKind.FORIN_RANGE => TranslateForInRange(expr)
            case AstForInKind.FORIN_ITER => TranslateForInIter(expr)
            case AstForInKind.FORIN_STRING => TranslateForInString(expr)
            case AstForInKind.FORIN_INVALID => TranslateForInInvalid(expr)
        }
    }

    public func Visit(expr: AstJumpExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let refLoop = expr.refLoop.getOrThrow()
        let loop = loopTargets.Get(refLoop)
        let depth = loop.finallyDepth
        let source = CurrentBlock()
        let isForIn = refLoop.astKind == ASTKind.FOR_IN_EXPR && delayExitSignal.isSome()
        let terminator = if (isForIn) {
            // EXIT belongs to the target loop's body, even for a jump out of a nested loop.
            let group = emit.body.ReadBlock(loop.onContinue).group
            if (finallyContext.size > depth || emit.body.ReadBlock(source).group != group) {
                let resume = emit.CreateBlock(group)
                RouteControlExit(source, resume, depth)
                currentBlock = resume
            }
            UpdateDelayExitSignal(if (expr.isBreak) { 1 } else { 0 })
            emit.CreateExit(None, CurrentBlock())
        } else {
            let target = if (expr.isBreak) { loop.onBreak } else { loop.onContinue }
            if (finallyContext.size > depth) {
                let resume = CreateBlock()
                RouteControlExit(source, resume, depth)
                currentBlock = resume
            }
            emit.CreateGoTo(target, CurrentBlock())
        }
        SetExpressionLocation(terminator, loc)
        currentBlock = emit.CreateBlock(emit.body.ReadBlock(source).group)
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    private func TranslateForInRange(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in range inExpression")
        if (inExpression.body.size < 4) {
            throw IllegalStateException("faithful AST2CHIR range ForInExpr expects desugared block with 4 nodes")
        }
        let forInRetValLocation = GenerateForInRetValLocation()
        let inductiveVar = Translator.TranslateASTNode(inExpression.body[0], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range induction var produced no value")
        ForInMark(inductiveVar)
        let stopExprVar = Translator.TranslateASTNode(inExpression.body[1], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range stop var produced no value")
        if (let Some(stopLocalVar) <- AsLocal(stopExprVar)) {
            ForInMark(stopLocalVar)
        }
        let condLoc = TranslateLocation(inExpression.body[3])
        let condition = Translator.TranslateASTNode(inExpression.body[3], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range condition produced no value")
        ForInMark(condition)
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        SetBlockLocation(forInEntryBlock, TranslateLocation(expr.body.getOrThrow().begin, expr.body.getOrThrow().end))
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: false)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInRangeBody(expr, forIn)
        TranslateForInRangeLatch(inExpression.body[2], forIn)
        TranslateForInRangeCond(inExpression.body[3], inductiveVar, stopExprVar, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        let rangeEndBranch = emit.CreateBranch(condition, forInEntryBlock, CurrentBlock(), recordBlock)
        SetBranchSource(rangeEndBranch, SourceExpr.FOR_IN_EXPR)
        SetBlockSkip(CurrentBlock(), SkipKind.SKIP_DCE_WARNING)
        return None
    }

    private func TranslateForInString(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in string inExpression")
        if (inExpression.body.size < 3) {
            throw IllegalStateException("faithful AST2CHIR string ForInExpr expects desugared block with 3 nodes")
        }
        let forInExprBlock = CurrentBlock()
        let forInRetValLocation = GenerateForInRetValLocation()
        let _ = Translator.TranslateASTNode(inExpression, this)
        emit.CreateGoTo(GetBlockByAST(inExpression), forInExprBlock)
        let indexDecl = TranslatorAST.RequireBodyVarDecl(inExpression, 0, "for-in string induction var")
        let endDecl = TranslatorAST.RequireBodyVarDecl(inExpression, 2, "for-in string end var")
        let inductiveVar = GetSymbolTable(indexDecl)
        ForInMark(inductiveVar)
        let condLoc = TranslateLocation(inExpression.body[2])
        let stringSize = GetDerefedValue(GetSymbolTable(endDecl))
        let conditionExpr = emit.CreateBinaryExpression(ExprKind.LT, builder.context.GetBoolTy(),
            GetDerefedValue(inductiveVar), stringSize, CurrentBlock())
        SetSkipCheck(conditionExpr, SkipKind.SKIP_DCE_WARNING)
        ForInMark(conditionExpr)
        let condition = conditionExpr
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: false)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInStringBody(expr, forIn)
        TranslateForInStringLatch(inductiveVar, forIn)
        TranslateForInStringCond(inductiveVar, stringSize, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        let stringEndBranch = emit.CreateBranch(condition, forInEntryBlock, CurrentBlock(), recordBlock)
        SetSkipCheck(stringEndBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(stringEndBranch, SourceExpr.FOR_IN_EXPR)
        return None
    }

    private func TranslateForInInvalid(expr: AstForInExpr): Option<IrVal> {
        if (TranslatorAST.IsClosedRangeOne(expr)) {
            return TranslateForInClosedRangeOne(expr)
        }
        if (let Some(input) <- expr.inExpression && RequireAstTy(input).IsPrimitiveRange()) {
            return TranslateForInPrimitiveRange(expr, input)
        }
        throw IllegalArgumentException("faithful AST2CHIR unsupported ForInExpr kind FORIN_INVALID")
    }

    private func TranslateForInIter(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in iterator inExpression")
        if (inExpression.body.size < 2) {
            throw IllegalStateException("faithful AST2CHIR iterator ForInExpr expects desugared block with 2 nodes")
        }
        let forInRetValLocation = GenerateForInRetValLocation()
        let inductiveVar = Translator.TranslateASTNode(inExpression.body[0], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator induction var produced no value")
        let matchExpr = (inExpression.body[1] as AstMatchExpr) ??
            throw IllegalStateException("faithful AST2CHIR iterator ForInExpr expects MatchExpr as second node")
        let matchTy = TranslateType(matchExpr)
        let condLoc = TranslateLocation(inExpression.body[1])
        let iterNextLocation = emit.CreateAllocate(builder.context.GetRefTy(matchTy), matchTy,
            CurrentBlock())
        emit.CreateStore(MakeForInIterNoneValue(matchTy), iterNextLocation, CurrentBlock())
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: true)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInIterBody(expr, iterNextLocation, forIn)
        TranslateForInIterLatch(matchExpr, iterNextLocation, forIn)
        TranslateForInIterCondition(matchExpr, iterNextLocation, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        emit.CreateGoTo(forInEntryBlock, recordBlock)
        return None
    }

    private func TranslateForInClosedRangeOne(expr: AstForInExpr): Option<IrVal> {
        let beginValue = TranslateClosedRangeBound(expr, 0)
        let endValue = TranslateClosedRangeBound(expr, 1)
        let isIncrement = TranslatorAST.IsClosedRangeIncrement(expr)
        let preCondKind = if (isIncrement) { ExprKind.LE } else { ExprKind.GE }
        let preCond = emit.CreateBinaryExpression(preCondKind, builder.context.GetBoolTy(),
            beginValue, endValue, CurrentBlock())
        let one = emit.CreateConstant(beginValue.ty, IntLiteral(1), CurrentBlock())
        let op = if (isIncrement) { ExprKind.ADD } else { ExprKind.SUB }
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let preCondTrueBlock = emit.CreateBlock(parentGroup)
        let preCondFalseBlock = emit.CreateBlock(parentGroup)
        SetBlockSkip(preCondFalseBlock, SkipKind.SKIP_DCE_WARNING)
        let preCondBranch = emit.CreateBranch(preCond, preCondTrueBlock, preCondFalseBlock, CurrentBlock())
        SetBranchSource(preCondBranch, SourceExpr.FOR_IN_EXPR)

        currentBlock = preCondTrueBlock
        TranslateScalarForIn(expr, beginValue, endValue, op, one, preCondFalseBlock)
        return None
    }

    private func TranslateForInPrimitiveRange(expr: AstForInExpr, input: AstExpr): Option<IrVal> {
        let (beginValue, endValue, step, closed, direction) = PrimitiveRangeOperands(input)
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let run = emit.CreateBlock(parentGroup)
        let done = emit.CreateBlock(parentGroup)
        SetBlockSkip(done, SkipKind.SKIP_DCE_WARNING)
        let lastSlot = emit.CreateAllocate(builder.context.GetRefTy(beginValue.ty), beginValue.ty, CurrentBlock())
        if (let Some(increasing) <- direction) {
            PreparePrimitiveRange(beginValue, endValue, step, closed, increasing, lastSlot, run, done)
        } else {
            let forward = emit.CreateBlock(parentGroup)
            let backward = emit.CreateBlock(parentGroup)
            let zero = emit.CreateConstant(step.ty, IntLiteral(0), CurrentBlock())
            let increasing = emit.CreateBinaryExpression(ExprKind.GT, builder.context.GetBoolTy(),
                step, zero, CurrentBlock())
            emit.CreateBranch(increasing, forward, backward, CurrentBlock())
            currentBlock = forward
            PreparePrimitiveRange(beginValue, endValue, step, closed, true, lastSlot, run, done)
            currentBlock = backward
            PreparePrimitiveRange(beginValue, endValue, step, closed, false, lastSlot, run, done)
        }
        currentBlock = run
        let last = Load(beginValue.ty, lastSlot, CurrentBlock())
        let stride = EmitWrappingIntegerCast(beginValue.ty, step)
        TranslateScalarForIn(expr, beginValue, last, ExprKind.ADD, stride, done)
        return None
    }

    private func PrimitiveRangeOperands(input: AstExpr): (IrVal, IrVal, IrVal, IrVal, Option<Bool>) {
        let boolTy = builder.context.GetBoolTy()
        let stepTy = builder.context.GetInt64Ty()
        if (let Some(range) <- (input as AstRangeExpr) &&
            let Some(start) <- range.startExpr && let Some(stop) <- range.stopExpr &&
            RequireAstTy(start).IsInteger() && RequireAstTy(stop).IsInteger() &&
            let Some(stepExpr) <- range.stepExpr && stepExpr.isConst) {
            let step = stepExpr.constNumValue.asInt.`Int64`()
            if (step != 0) {
                let beginValue = GetDerefedValue(TranslateExprArg(start))
                let endValue = GetDerefedValue(TranslateExprArg(stop))
                let stepValue = emit.CreateConstant(stepTy, IntLiteral(step), CurrentBlock())
                let closed = emit.CreateConstant(boolTy, BoolLiteral(range.isClosed), CurrentBlock())
                return (beginValue, endValue, stepValue, closed, Some(step > 0))
            }
        }
        // Evaluate the complete operand once. Its constructor performs the zero-step check
        // after evaluating the bounds and step, and can unwind to the surrounding handler.
        let value = GetDerefedValue(TranslateExprArg(input))
        let elemTy = TranslateType(RequireAstTy(input).typeArgs[0])
        return (emit.CreateFieldByName(elemTy, value, ["start"], CurrentBlock()),
            emit.CreateFieldByName(elemTy, value, ["end"], CurrentBlock()),
            emit.CreateFieldByName(stepTy, value, ["step"], CurrentBlock()),
            emit.CreateFieldByName(boolTy, value, ["isClosed"], CurrentBlock()), None)
    }

    internal func EmitWrappingIntegerCast(ty: Type, value: IrVal): IrVal {
        if (refEq(ty, value.ty)) { return value }
        return emit.CreateNumericCast(ty, value, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
    }

    private func PreparePrimitiveRange(beginValue: IrVal, endValue: IrVal, step: IrVal, closed: IrVal,
        increasing: Bool, lastSlot: IrVal, run: BlockId, done: BlockId): Unit {
        let boolTy = builder.context.GetBoolTy()
        let uintTy = builder.context.GetUInt64Ty()
        let earlier = if (increasing) { beginValue } else { endValue }
        let later = if (increasing) { endValue } else { beginValue }
        let earlierBits = EmitWrappingIntegerCast(uintTy, earlier)
        let laterBits = EmitWrappingIntegerCast(uintTy, later)
        let stepBits = EmitWrappingIntegerCast(uintTy, step)
        let sub = { left: IrVal, right: IrVal =>
            emit.CreateBinaryExpression(ExprKind.SUB, uintTy, left, right, CurrentBlock(),
                overflowStrategy: OverflowStrategy.WRAPPING)
        }
        let stride = if (increasing) { stepBits } else {
            sub(emit.CreateConstant(uintTy, IntLiteral(0), CurrentBlock()), stepBits)
        }
        // The ordered distance fits in UInt64, even from Int64.Min to Int64.Max.
        // Subtract one for an exclusive bound before rounding down to a stride.
        let one = emit.CreateConstant(uintTy, IntLiteral(1), CurrentBlock())
        let skipEnd = sub(one, EmitWrappingIntegerCast(uintTy, closed))
        let distance = sub(sub(laterBits, earlierBits), skipEnd)
        let remainder = if (let Some(handler) <- CurrentTryCatchBlock()) {
            let success = CreateBlock()
            let value = emit.CreateTryBinaryExpression(uintTy, ExprKind.MOD, distance, stride,
                success, handler, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
            currentBlock = success
            value
        } else {
            emit.CreateBinaryExpression(ExprKind.MOD, uintTy, distance, stride, CurrentBlock(),
                overflowStrategy: OverflowStrategy.WRAPPING)
        }
        let offset = emit.CreateBinaryExpression(ExprKind.ADD, uintTy, skipEnd, remainder,
            CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
        let endBits = if (increasing) { laterBits } else { earlierBits }
        let lastBits = emit.CreateBinaryExpression(if (increasing) { ExprKind.SUB } else { ExprKind.ADD },
            uintTy, endBits, offset, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
        emit.CreateStore(EmitWrappingIntegerCast(beginValue.ty, lastBits), lastSlot, CurrentBlock())

        let ordered = emit.CreateBinaryExpression(ExprKind.LE, boolTy, earlier, later, CurrentBlock())
        let distinct = emit.CreateBinaryExpression(ExprKind.NOTEQUAL, boolTy, earlier, later, CurrentBlock())
        let included = emit.CreateBinaryExpression(ExprKind.BITOR, boolTy, closed, distinct, CurrentBlock())
        let nonempty = emit.CreateBinaryExpression(ExprKind.BITAND, boolTy, ordered, included, CurrentBlock())
        let branch = emit.CreateBranch(nonempty, run, done, CurrentBlock())
        SetBranchSource(branch, SourceExpr.FOR_IN_EXPR)
    }

    private func TranslateScalarForIn(expr: AstForInExpr, beginValue: IrVal, lastValue: IrVal, update: ExprKind,
        step: IrVal, continuation: BlockId): Unit {
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let iterVar = CreateClosedRangeIterVar(expr, beginValue)
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(forInEntryBlock, CurrentBlock())
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        let condLoc = TranslateLocation(TranslatorAST.RequireExpr(expr.inExpression, "closed-range for-in inExpression"))
        InitializeDelayExitSignal(condLoc)
        let forInRetValLocation = GenerateForInRetValLocation()
        let forIn = InitForInClosedRangeExprSkeleton(expr, iterVar, condVar)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        let iterValue = TranslateForInClosedRangeBody(expr, iterVar, forIn)
        TranslateForInClosedRangeCond(expr, iterValue, lastValue, condVar, forIn)
        TranslateForInClosedRangeLatch(iterVar, iterValue, update, step, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        emit.CreateGoTo(continuation, CurrentBlock())
        currentBlock = continuation
    }

    private func InitForInExprSkeleton(expr: AstForInExpr, inductiveVar: IrVal, condVar: IrVal,
        isIter!: Bool): IrVal {
        let forInLoc = TranslateLocation(expr)
        let bodyBlockGroup = emit.CreateBlockGroup()
        let latchBlockGroup = emit.CreateBlockGroup()
        let condBlockGroup = emit.CreateBlockGroup()
        let groups = [bodyBlockGroup, latchBlockGroup, condBlockGroup]
        let resultTy = TranslateType(expr)
        let forIn = if (isIter) {
            let createdForInIter4534 = emit.CreateForInIter(resultTy, inductiveVar, condVar, groups, CurrentBlock())
            createdForInIter4534
        } else {
            let createdForInRange4536 = emit.CreateForInRange(resultTy, inductiveVar, condVar, groups, CurrentBlock())
            createdForInRange4536
        }
        SetExpressionLocation(forIn, forInLoc)
        let bodyEntryBlock = emit.CreateBlock(bodyBlockGroup)
        loopTargets.Set(expr, ArenaLoopTarget(bodyEntryBlock, bodyEntryBlock, finallyContext.size))
        let bodyLoc = TranslateLocation(expr.body.getOrThrow())
        SetBlockLocation(bodyEntryBlock, bodyLoc)
        emit.body.SetGroupEntry(bodyBlockGroup, bodyEntryBlock)
        let latchEntryBlock = emit.CreateBlock(latchBlockGroup)
        SetBlockLocation(latchEntryBlock, ValueLocation(inductiveVar))
        emit.body.SetGroupEntry(latchBlockGroup, latchEntryBlock)
        let condEntryBlock = emit.CreateBlock(condBlockGroup)
        emit.body.SetGroupEntry(condBlockGroup, condEntryBlock)
        SetBlockLocation(condEntryBlock, bodyLoc)
        return forIn
    }

    private func InitForInClosedRangeExprSkeleton(expr: AstForInExpr, inductiveVar: IrVal,
        condVar: IrVal): IrVal {
        let bodyBlockGroup = emit.CreateBlockGroup()
        let latchBlockGroup = emit.CreateBlockGroup()
        let condBlockGroup = emit.CreateBlockGroup()
        let groups = [bodyBlockGroup, latchBlockGroup, condBlockGroup]
        let resultTy = TranslateType(expr)
        let forIn = emit.CreateForInClosedRange(resultTy, inductiveVar, condVar, groups, CurrentBlock())
        let bodyEntryBlock = emit.CreateBlock(bodyBlockGroup)
        loopTargets.Set(expr, ArenaLoopTarget(bodyEntryBlock, bodyEntryBlock, finallyContext.size))
        emit.body.SetGroupEntry(bodyBlockGroup, bodyEntryBlock)
        emit.body.SetGroupEntry(latchBlockGroup, emit.CreateBlock(latchBlockGroup))
        let condEntryBlock = emit.CreateBlock(condBlockGroup)
        SetBlockAnnotation(condEntryBlock, CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
        emit.body.SetGroupEntry(condBlockGroup, condEntryBlock)
        return forIn
    }

    private func TranslateForInRangePatternDecl(pattern: AstPattern): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            if (let Some(varDecl) <- varPattern.varDecl) {
                let _ = Translator.TranslateASTNode(varDecl, this)
            }
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                TranslateForInRangePatternDecl(realPattern)
                return
            }
            throw IllegalStateException("faithful AST2CHIR unresolved VarOrEnumPattern in range ForInExpr")
        }
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            HandleTupleOrEnumPatternDecl(enumPattern, enumPattern.patterns, None, isLocalPattern: true)
            return
        }
    }

    private func TranslateForInRangeBody(expr: AstForInExpr, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            TranslateForInRangePatternDecl(pattern)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterBody(expr: AstForInExpr, iterNextLocation: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            let iterNextValue = GetDerefedValue(iterNextLocation)
            BindPatternValues(pattern, iterNextValue)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringBody(expr: AstForInExpr, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            TranslateForInRangePatternDecl(pattern)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeBody(expr: AstForInExpr, iterVar: IrVal, forIn: IrVal): IrVal {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range body has no entry block")
        let iterValue = Load(RequireRefBaseType(iterVar), iterVar, CurrentBlock())
        if (let Some(pattern) <- expr.pattern) {
            if (let Some(varDecl) <- TranslatorAST.ForInPatternVarDecl(pattern)) {
                localValSymbolTable.Set(varDecl, iterValue)
            }
        }
        TranslateForInBodyBlockGroup(expr)
        if (let Some(pattern) <- expr.pattern) {
            if (let Some(varDecl) <- TranslatorAST.ForInPatternVarDecl(pattern)) {
                localValSymbolTable.Erase(varDecl)
            }
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return iterValue
    }

    private func TranslateForInBodyBlockGroup(expr: AstForInExpr): Unit {
        if (let Some(guardExpr) <- expr.patternGuard) {
            let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
            let bodyBlock = emit.CreateBlock(parentGroup)
            let continueBlock = emit.CreateBlock(parentGroup)
            let guardValue = Translator.TranslateASTNode(guardExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR for-in guard produced no value")
            emit.CreateBranch(guardValue, bodyBlock, continueBlock, CurrentBlock())
            currentBlock = continueBlock
            emit.CreateExit(None, CurrentBlock())
            currentBlock = bodyBlock
        }
        if (let Some(body) <- expr.body) {
            let prevBlock = CurrentBlock()
            let _ = Translator.TranslateASTNode(body, this)
            if (TerminatorOf(prevBlock).isNone()) {
                emit.CreateGoTo(GetBlockByAST(body), prevBlock)
            }
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
    }

    private func TranslateForInRangeLatch(updateNode: AstNode, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let _ = Translator.TranslateASTNode(updateNode, this)
        if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringLatch(inductiveVar: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let inductiveValue = GetDerefedValue(inductiveVar)
        let inductiveTy = inductiveValue.ty
        let oneExpr = emit.CreateConstant(inductiveTy, IntLiteral(1), CurrentBlock())
        ForInMark(oneExpr)
        let one = oneExpr
        let plusOneExpr = emit.CreateBinaryExpression(ExprKind.ADD, inductiveTy, inductiveValue, one,
            CurrentBlock())

        ForInMark(plusOneExpr)
        let plusOne = plusOneExpr
        emit.CreateStore(plusOne, inductiveVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeLatch(iterVar: IrVal, iterValue: IrVal, op: ExprKind, step: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())
        SetSkipCheck(delayExitBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        let delayExit = emit.CreateExit(None, CurrentBlock())
        SetSkipCheck(delayExit, SkipKind.SKIP_FORIN_EXIT)
        currentBlock = falseBlock
        let updateBlock = emit.CreateBlock(Part(forIn, 1))
        let exitBlock = emit.CreateBlock(Part(forIn, 1))
        let condValue = Load(builder.context.GetBoolTy(), condVar, CurrentBlock())
        let condBranch = emit.CreateBranch(condValue, updateBlock, exitBlock, CurrentBlock())
        SetBlockSkip(updateBlock, SkipKind.SKIP_DCE_WARNING)
        SetSkipCheck(condBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(condBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = updateBlock
        let iterTy = iterValue.ty
        let newValue = emit.CreateBinaryExpression(op, iterTy, iterValue, step, CurrentBlock(),
            overflowStrategy: OverflowStrategy.WRAPPING)
        emit.CreateStore(newValue, iterVar, CurrentBlock())
        emit.CreateGoTo(exitBlock, CurrentBlock())
        currentBlock = exitBlock
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterLatch(matchExpr: AstMatchExpr, iterNextLocation: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let selector = Translator.TranslateASTNode(TranslatorAST.RequireExpr(matchExpr.selector, "iterator next selector"), this) ??
            throw IllegalStateException("faithful AST2CHIR iterator next selector produced no value")
        emit.CreateStore(selector, iterNextLocation, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInRangeCond(conditionNode: AstNode, inductiveVar: IrVal, stopExprVar: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        let _ = inductiveVar
        let _ = stopExprVar
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = Translator.TranslateASTNode(conditionNode, this) ??
            throw IllegalStateException("faithful AST2CHIR range condition in cond group produced no value")
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterCondition(matchExpr: AstMatchExpr, iterNextLocation: IrVal, condVar: IrVal,
        forIn: IrVal): Unit {
        let _ = matchExpr
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let tag = GetEnumTagValueFromValue(GetDerefedValue(iterNextLocation))
        let hasValue = emit.CreateUnaryExpression(ExprKind.NOT, builder.context.GetBoolTy(), tag,
            CurrentBlock())
        emit.CreateStore(hasValue, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringCond(inductiveVar: IrVal, stringSize: IrVal, condVar: IrVal,
        forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = emit.CreateBinaryExpression(ExprKind.LT, builder.context.GetBoolTy(),
            GetDerefedValue(inductiveVar), stringSize, CurrentBlock())
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeCond(expr: AstForInExpr, iterValue: IrVal, iterEnd: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        let _ = expr
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = emit.CreateBinaryExpression(ExprKind.NOTEQUAL, builder.context.GetBoolTy(),
            iterValue, iterEnd, CurrentBlock())
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInCondControlFlow(condVar: IrVal): Unit {
        let trueBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
        let falseBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        DecreaseDelayExitSignal()
        let constantFalseExpr = emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(false), CurrentBlock())
        ForInMark(constantFalseExpr)
        let constantFalse = constantFalseExpr
        emit.CreateStore(constantFalse, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
    }

    private func UpdateDelayExitSignalInForInEnd(forIn: IrVal): Unit {
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let trueBlock = emit.CreateBlock(parentGroup)
        let falseBlock = emit.CreateBlock(parentGroup)
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        DecreaseDelayExitSignal()
        RestoreForInRetValIfNeeded(forIn)
        let forInExit = emit.CreateExit(None, CurrentBlock())
        SetSkipCheck(forInExit, SkipKind.SKIP_FORIN_EXIT)
        currentBlock = falseBlock
    }

    private func InitializeCondVar(): IrVal {
        let condVarExpr = emit.CreateAllocate(builder.context.GetRefTy(builder.context.GetBoolTy()),
            builder.context.GetBoolTy(), CurrentBlock())

        ForInMark(condVarExpr)
        let condVar = condVarExpr
        let constantTrueExpr = emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(true), CurrentBlock())
        ForInMark(constantTrueExpr)
        let constantTrue = constantTrueExpr
        emit.CreateStore(constantTrue, condVar, CurrentBlock())
        return condVar
    }

    private func InsideForIn(): Bool {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - 1 - n]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { return false }
            if (emit.IsForIn(owner)) { return true }
        }
        return false
    }

    private func InitializeDelayExitSignal(loc: DebugLocation): Unit {
        if (!InsideForIn()) {
            let signalExpr = emit.CreateAllocate(builder.context.GetRefTy(builder.context.GetInt64Ty()),
                builder.context.GetInt64Ty(), CurrentBlock())
            SetExpressionLocation(signalExpr, loc)
            ForInMark(signalExpr)
            let signal = signalExpr
            delayExitSignal = signal
            let zero = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0), CurrentBlock())
            emit.CreateStore(zero, signal, CurrentBlock())
        }
    }

    private func DelayExitSignalGreaterThanZero(): IrVal {
        let signalLoad = Load(builder.context.GetInt64Ty(), RequireDelayExitSignal(), CurrentBlock())
        ForInMark(signalLoad)
        let signalValue = signalLoad
        let zero = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0), CurrentBlock())
        let isNeedExit = emit.CreateBinaryExpression(ExprKind.GT, builder.context.GetBoolTy(), signalValue, zero,
            CurrentBlock())
        SetSkipCheck(isNeedExit, SkipKind.SKIP_DCE_WARNING)
        ForInMark(isNeedExit)
        return isNeedExit
    }

    private func DecreaseDelayExitSignal(): Unit {
        let signal = RequireDelayExitSignal()
        let signalLoad = Load(builder.context.GetInt64Ty(), signal, CurrentBlock())
        ForInMark(signalLoad)
        let signalValue = signalLoad
        let oneExpr = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(1), CurrentBlock())
        ForInMark(oneExpr)
        let one = oneExpr
        let decreasedExpr = emit.CreateBinaryExpression(ExprKind.SUB, builder.context.GetInt64Ty(), signalValue,
            one, CurrentBlock())

        ForInMark(decreasedExpr)
        let decreased = decreasedExpr
        emit.CreateStore(decreased, signal, CurrentBlock())
    }

    private func UpdateDelayExitSignal(level: Int64): Unit {
        let levelValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(level),
            CurrentBlock())
        emit.CreateStore(levelValue, RequireDelayExitSignal(), CurrentBlock())
    }

    internal func UpdateDelayExitSignalForReturnIfNeeded(): Unit {
        let level = CalculateDelayExitLevelForReturn()
        if (level > 0 && delayExitSignal.isSome()) {
            UpdateDelayExitSignal(level)
        }
    }

    internal func RouteControlExit(source: BlockId, target: BlockId, depth: Int64): Unit {
        if (finallyContext.size > depth) {
            finallyContext[finallyContext.size - 1].exits.add((source, target, depth))
        } else {
            emit.CreateGoTo(target, source)
        }
    }

    private func CalculateDelayExitLevelForReturn(): Int64 {
        var level = 0i64
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { break }
            if (emit.IsForIn(owner)) { level += 2 }
        }
        return level
    }

    private func RequireDelayExitSignal(): IrVal {
        return delayExitSignal ?? throw IllegalStateException("faithful AST2CHIR for-in delay-exit signal missing")
    }

    private func TranslateClosedRangeBound(expr: AstForInExpr, argIndex: Int64): IrVal {
        let inExpr = TranslatorAST.RequireExpr(expr.inExpression, "for-in closed range inExpression")
        let boundExpr = TranslatorAST.ClosedRangeBoundExpr(inExpr, argIndex)
        let value = Translator.TranslateASTNode(boundExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR closed range bound produced no value")
        return GetDerefedValue(value)
    }

    private func CreateClosedRangeIterVar(expr: AstForInExpr, beginValue: IrVal): IrVal {
        let _ = expr
        let iterTy = beginValue.ty
        let iterVarExpr = emit.CreateAllocate(builder.context.GetRefTy(iterTy), iterTy, CurrentBlock())
        ForInMark(iterVarExpr)
        let iterVar = iterVarExpr
        emit.CreateStore(beginValue, iterVar, CurrentBlock())
        return iterVar
    }

    private func GenerateForInRetValLocation(): Option<IrVal> {
        let funcRetValLocation = GetOuterBlockGroupReturnValLocation() ?? return None
        // A constructor's receiver lives in its single return slot even across
        // delayed exits. Do not introduce a null-initialized for-in return copy.
        if (ConstructorReturnsReceiver(CurrentFunction()) &&
            GroupReturn(emit.body.RootGroup()).getOrThrow().id == funcRetValLocation.id) {
            return None
        }
        let forInType = RequireRefBaseType(funcRetValLocation)
        if (forInType.IsNothing() || forInType.IsUnit()) {
            return None
        }
        let retValExpr = emit.CreateAllocate(builder.context.GetRefTy(forInType), forInType, CurrentBlock())
        ForInMark(retValExpr)
        let retValLocation = retValExpr
        let nullVal = emit.CreateConstant(forInType, NullLiteral(), CurrentBlock())
        emit.CreateStore(nullVal, retValLocation, CurrentBlock())
        return Some(retValLocation)
    }

    private func GetOuterBlockGroupReturnValLocation(): Option<IrVal> {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner != ARENA_INVALID_ID && emit.IsForIn(owner)) {
                if (let Some(result) <- forInExprReturnMap.get(emit.body.ReadExpr(owner).result)) { return result }
            }
        }
        return FunctionOrLambdaReturn()
    }

    internal func StoreReturnExprValueIfNeeded(expr: AstReturnExpr, value: IrVal): Unit {
        if (let Some(returnLocation) <- GetOuterBlockGroupReturnValLocation()) {
            if (ConstructorReturnsReceiver(CurrentFunction()) &&
                GroupReturn(emit.body.RootGroup()).getOrThrow().id == returnLocation.id) {
                return
            }
            if (expr.TestAttr(AstAttribute.COMPILER_ADD)) {
                CreateAndAppendWrappedStore(value, returnLocation)
            } else {
                CreateAndAppendWrappedStore(value, returnLocation, TranslateLocation(expr))
            }
        }
    }

    private func RestoreForInRetValIfNeeded(forIn: IrVal): Unit {
        let funcRetValLocation = GetOuterBlockGroupReturnValLocation() ?? return
        let forInResult = forIn
        if (!forInExprReturnMap.contains(forInResult.id)) {
            return
        }
        let forInRetValLocation = forInExprReturnMap[forInResult.id]
        let forInRetVal = Load(RequireRefBaseType(forInRetValLocation),
            forInRetValLocation, CurrentBlock())
        emit.CreateStore(CastValueIfNeeded(forInRetVal, RequireRefBaseType(funcRetValLocation)),
            funcRetValLocation, CurrentBlock())
    }

    private func MakeForInIterNoneValue(optionTy: Type): IrVal {
        let noneTag = CreateEnumSelectorConstantForName(optionTy, "None")
        let values = ArrayList<IrVal>()
        values.add(noneTag)
        return emit.CreateTuple(optionTy, values.toArray(), CurrentBlock())
    }
}
