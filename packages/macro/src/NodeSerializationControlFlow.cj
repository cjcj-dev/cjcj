package cjcj::macro_pkg

import cjcj::flatbuffers.FlatBufferOffset
import std.collection.*

extend NodeWriter {
    public func SerializeReturnExpr(expr: Expr): FlatBufferOffset {
        let returnExpr = (expr as ReturnExpr) ?? throw NoneValueException("Expected ReturnExpr")
        let fbNodeBase = SerializeNodeBase(returnExpr)
        let returnPos = FlatPosCreateHelper(returnExpr.returnPos)
        var fbExpr = SerializeExpr(returnExpr.expr)
        if (let Some(retExpr) <- returnExpr.expr && retExpr.TestAttr(Attribute.COMPILER_ADD)) {
            fbExpr = 0u32
        }
        let fbReturnExpr = CreateReturnExpr(builder, fbNodeBase, returnPos, fbExpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_RETURN_EXPR, fbReturnExpr)
    }

    public func SerializeDoWhileExpr(expr: Expr): FlatBufferOffset {
        let doWhileExpr = (expr as DoWhileExpr) ?? throw NoneValueException("Expected DoWhileExpr")
        let base = SerializeNodeBase(doWhileExpr)
        let doPos = FlatPosCreateHelper(doWhileExpr.doPos)
        let body = SerializeBlock(doWhileExpr.body)
        let whilePos = FlatPosCreateHelper(doWhileExpr.whilePos)
        let leftParenPos = FlatPosCreateHelper(doWhileExpr.leftParenPos)
        let condExpr = SerializeExpr(doWhileExpr.condExpr)
        let rightParenPos = FlatPosCreateHelper(doWhileExpr.rightParenPos)
        let fbDoWhileExpr = CreateDoWhileExpr(builder, base, doPos, body, whilePos, leftParenPos, condExpr,
            rightParenPos)
        return CreateExpr(builder, base, AnyExpr_DO_WHILE_EXPR, fbDoWhileExpr)
    }

    public func SerializeLetPatternDestructor(expr: Expr): FlatBufferOffset {
        let letExpr = (expr as LetPatternDestructor) ?? throw NoneValueException("Expected LetPatternDestructor")
        let fbNodeBase = SerializeNodeBase(letExpr)
        let fbPatterns = FlatVectorCreateHelper(letExpr.patterns, { patternItem: Pattern =>
            SerializePattern(patternItem)
        })
        let backarrowPos = FlatPosCreateHelper(letExpr.backarrowPos)
        let initializer = SerializeExpr(letExpr.initializer)
        let bitOrPosVector = CreatePositionVector(letExpr.orPos)
        let fbLetExpr = CreateLetPatternDestructor(builder, fbNodeBase, fbPatterns, bitOrPosVector, backarrowPos,
            initializer)
        return CreateExpr(builder, fbNodeBase, AnyExpr_LET_PATTERN_DESTRUCTOR, fbLetExpr)
    }

    public func SerializeIfExpr(expr: Expr): FlatBufferOffset {
        let ifExpr = (expr as IfExpr) ?? throw NoneValueException("Expected IfExpr")
        let fbNodeBase = SerializeNodeBase(ifExpr)
        let ifPos = FlatPosCreateHelper(ifExpr.ifPos)
        let leftParenPos = FlatPosCreateHelper(ifExpr.leftParenPos)
        let fbCondExpr = SerializeExpr(ifExpr.condExpr)
        let rightParenPos = FlatPosCreateHelper(ifExpr.rightParenPos)
        let fbBody = SerializeBlock(ifExpr.thenBody)
        let elsePos = FlatPosCreateHelper(ifExpr.elsePos)
        let fbElseBody = if (ifExpr.hasElse) { SerializeExpr(ifExpr.elseBody) } else { 0u32 }
        let fbIfExpr = CreateIfExpr(builder, fbNodeBase, ifPos, fbCondExpr, fbBody, ifExpr.hasElse, elsePos,
            fbElseBody, ifExpr.isElseIf, leftParenPos, rightParenPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_IF_EXPR, fbIfExpr)
    }

    public func SerializeMatchExpr(expr: Expr): FlatBufferOffset {
        let matchExpr = (expr as MatchExpr) ?? throw NoneValueException("Expected MatchExpr")
        let fbNodeBase = SerializeNodeBase(matchExpr)
        let leftParenPos = FlatPosCreateHelper(matchExpr.leftParenPos)
        let fbSelector = SerializeExpr(matchExpr.selector)
        let rightParenPos = FlatPosCreateHelper(matchExpr.rightParenPos)
        let leftCurlPos = FlatPosCreateHelper(matchExpr.leftCurlPos)
        let fbMatchcases = FlatVectorCreateHelper(matchExpr.matchCases, { matchCase: MatchCase =>
            SerializeMatchCase(matchCase)
        })
        let fbMatchcaseother = FlatVectorCreateHelper(matchExpr.matchCaseOthers, { matchCaseOther: MatchCaseOther =>
            SerializeMatchCaseOther(matchCaseOther)
        })
        let rightCurlPos = FlatPosCreateHelper(matchExpr.rightCurlPos)
        let fbMatchExpr = CreateMatchExpr(builder, fbNodeBase, matchExpr.matchMode, leftParenPos, fbSelector,
            rightParenPos, leftCurlPos, fbMatchcases, fbMatchcaseother, rightCurlPos)
        return CreateExpr(builder, fbNodeBase, AnyExpr_MATCH_EXPR, fbMatchExpr)
    }

    public func SerializeWhileExpr(expr: Expr): FlatBufferOffset {
        let whileExpr = (expr as WhileExpr) ?? throw NoneValueException("Expected WhileExpr")
        let fbNodeBase = SerializeNodeBase(whileExpr)
        let whilePos = FlatPosCreateHelper(whileExpr.whilePos)
        let leftParenPos = FlatPosCreateHelper(whileExpr.leftParenPos)
        let fbCondExpr = SerializeExpr(whileExpr.condExpr)
        let rightParenPos = FlatPosCreateHelper(whileExpr.rightParenPos)
        let fbBody = SerializeBlock(whileExpr.body)
        let fbWhileExpr = CreateWhileExpr(builder, fbNodeBase, whilePos, leftParenPos, fbCondExpr, rightParenPos,
            fbBody)
        return CreateExpr(builder, fbNodeBase, AnyExpr_WHILE_EXPR, fbWhileExpr)
    }

    public func SerializeTryExpr(expr: Expr): FlatBufferOffset {
        let tryExpr = (expr as TryExpr) ?? throw NoneValueException("Expected TryExpr")
        let fbNodeBase = SerializeNodeBase(tryExpr)
        let fbLParenPos = FlatPosCreateHelper(tryExpr.lParen)
        let fbResource = FlatVectorCreateHelper(tryExpr.resourceSpec, { resource: VarDecl => SerializeVarDecl(resource) })
        let fbRParenPos = FlatPosCreateHelper(tryExpr.rParen)
        let fbCommaPos = CreatePositionVector(tryExpr.resourceSpecCommaPos)
        let fbTryBlock = SerializeBlock(tryExpr.tryBlock)
        let fbCatchPos = CreatePositionVector(tryExpr.catchPosVector)
        let fbCatchLParenPos = CreatePositionVector(tryExpr.catchLParenPosVector)
        let fbCatchRParenPos = CreatePositionVector(tryExpr.catchRParenPosVector)
        let fbCatchBlocks = FlatVectorCreateHelper(tryExpr.catchBlocks, { block: Block => SerializeBlock(block) })
        let fbCatchPatterns = FlatVectorCreateHelper(tryExpr.catchPatterns, { pattern: Pattern =>
            SerializePattern(pattern)
        })
        let vecHandlers = ArrayList<FlatBufferOffset>()
        for (handler in tryExpr.handlers) {
            let fbPos = FlatPosCreateHelper(handler.pos)
            let fbCommandPattern = SerializePattern(handler.commandPattern)
            let fbHandleBlock = SerializeBlock(handler.block)
            let fbHandler = CreateHandler(builder, fbPos, fbCommandPattern, fbHandleBlock)
            vecHandlers.add(fbHandler)
        }
        let fbHandlers = builder.CreateVectorOffsets(vecHandlers)
        let finallyPos = FlatPosCreateHelper(tryExpr.finallyPos)
        let fbFinallyBlock = SerializeBlock(tryExpr.finallyBlock)
        let fbTryExpr = CreateTryExpr(builder, fbNodeBase, fbResource, tryExpr.isDesugaredFromTryWithResources,
            fbTryBlock, fbCatchBlocks, fbCatchPatterns, finallyPos, fbFinallyBlock, fbLParenPos, fbRParenPos,
            fbCommaPos, fbCatchPos, fbCatchLParenPos, fbCatchRParenPos, fbHandlers)
        return CreateExpr(builder, fbNodeBase, AnyExpr_TRY_EXPR, fbTryExpr)
    }

    public func SerializeThrowExpr(expr: Expr): FlatBufferOffset {
        let throwExpr = (expr as ThrowExpr) ?? throw NoneValueException("Expected ThrowExpr")
        let fbNodeBase = SerializeNodeBase(throwExpr)
        let fbExpr = SerializeExpr(throwExpr.expr)
        let fbThrowExpr = CreateThrowExpr(builder, fbNodeBase, fbExpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_THROW_EXPR, fbThrowExpr)
    }

    public func SerializePerformExpr(expr: Expr): FlatBufferOffset {
        let performExpr = (expr as PerformExpr) ?? throw NoneValueException("Expected PerformExpr")
        let fbNodeBase = SerializeNodeBase(performExpr)
        let fbExpr = SerializeExpr(performExpr.expr)
        let fbPerformExpr = CreatePerformExpr(builder, fbNodeBase, fbExpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_PERFORM_EXPR, fbPerformExpr)
    }

    public func SerializeResumeExpr(expr: Expr): FlatBufferOffset {
        let resumeExpr = (expr as ResumeExpr) ?? throw NoneValueException("Expected ResumeExpr")
        let fbNodeBase = SerializeNodeBase(resumeExpr)
        let withPos = FlatPosCreateHelper(resumeExpr.withPos)
        let withExpr = SerializeExpr(resumeExpr.withExpr)
        let throwingPos = FlatPosCreateHelper(resumeExpr.throwingPos)
        let throwingExpr = SerializeExpr(resumeExpr.throwingExpr)
        let fbResumeExpr = CreateResumeExpr(builder, fbNodeBase, withPos, withExpr, throwingPos, throwingExpr)
        return CreateExpr(builder, fbNodeBase, AnyExpr_RESUME_EXPR, fbResumeExpr)
    }

    public func SerializeForInExpr(expr: Expr): FlatBufferOffset {
        let forinExpr = (expr as ForInExpr) ?? throw NoneValueException("Expected ForInExpr")
        let fbNodeBase = SerializeNodeBase(forinExpr)
        let leftParenPos = FlatPosCreateHelper(forinExpr.leftParenPos)
        let fbPattern = SerializePattern(forinExpr.pattern)
        let inPos = FlatPosCreateHelper(forinExpr.inPos)
        let fbInExpr = SerializeExpr(forinExpr.inExpression)
        let rightParenPos = FlatPosCreateHelper(forinExpr.rightParenPos)
        let ifPos = FlatPosCreateHelper(forinExpr.wherePos)
        let fbPatternGuard = SerializeExpr(forinExpr.patternGuard)
        let fbBody = SerializeBlock(forinExpr.body)
        let fbForInExpr = CreateForInExpr(builder, fbNodeBase, leftParenPos, fbPattern, inPos, fbInExpr,
            rightParenPos, ifPos, fbPatternGuard, fbBody)
        return CreateExpr(builder, fbNodeBase, AnyExpr_FOR_IN_EXPR, fbForInExpr)
    }

    public func SerializeJumpExpr(expr: Expr): FlatBufferOffset {
        let jumpExpr = (expr as JumpExpr) ?? throw NoneValueException("Expected JumpExpr")
        let fbNodeBase = SerializeNodeBase(jumpExpr)
        let fbJumpExpr = CreateJumpExpr(builder, fbNodeBase, jumpExpr.isBreak)
        return CreateExpr(builder, fbNodeBase, AnyExpr_JUMP_EXPR, fbJumpExpr)
    }
}
