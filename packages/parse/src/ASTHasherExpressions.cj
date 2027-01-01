package cjcj::parse

import cjcj::ast.{LitConstKindIndex, OverloadableExpr, PointerExpr, TypeKindIndex}
import cjcj::utils.OverflowStrategyIndex

extend ASTHasherImpl {
    func HashIfExpr(ifExpr: IfExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ifExpr, mode: mode)
        SuperHash(ifExpr.ifPos, mode: mode)
        SuperHash(ifExpr.leftParenPos, mode: mode)
        SuperHash(ifExpr.rightParenPos, mode: mode)
        SuperHash(ifExpr.condExpr, mode: mode)
        SuperHash(ifExpr.thenBody, mode: mode)
        SuperHash(ifExpr.elsePos, mode: mode)
        SuperHash(ifExpr.elseBody, mode: mode)
        SuperHash(ifExpr.isElseIf, mode: mode)
        SuperHash(ifExpr.hasElse, mode: mode)
    }

    func HashArrayExpr(ae: ArrayExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ae, mode: mode)
        SuperHash(ae.typeNode, mode: mode)
        SuperHash(ae.args, mode: mode)
    }

    func HashArrayLit(al: ArrayLit, mode!: Int64 = ALL): Unit {
        HashExpr(al, mode: mode)
        SuperHash(al.children, mode: mode)
    }

    func HashAsExpr(ae: AsExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ae, mode: mode)
        SuperHash(ae.leftExpr, mode: mode)
        SuperHash(ae.asType, mode: mode)
    }

    func HashBlock(ae: Block, mode!: Int64 = ALL): Unit {
        HashExpr(ae, mode: mode)
        if (ae.unsafePos.line != 0) {
            SuperHash(ae.leftCurlPos, mode: mode)
            SuperHash(ae.body, mode: mode)
            SuperHash(ae.rightCurlPos, mode: mode)
        } else {
            SuperHash(ae.body, mode: mode)
        }
        SuperHash(ae.unsafePos, mode: mode)
    }

    func HashCallExpr(ce: CallExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ce, mode: mode)
        SuperHash(ce.baseFunc, mode: mode)
        SuperHash(ce.args, mode: mode)
    }

    func HashDoWhileExpr(dwe: DoWhileExpr, mode!: Int64 = ALL): Unit {
        HashExpr(dwe, mode: mode)
        SuperHash(dwe.body, mode: mode)
        SuperHash(dwe.condExpr, mode: mode)
    }

    func HashForInExpr(fie: ForInExpr, mode!: Int64 = ALL): Unit {
        HashExpr(fie, mode: mode)
        SuperHash(fie.pattern, mode: mode)
        SuperHash(fie.inPos, mode: mode)
        SuperHash(fie.inExpression, mode: mode)
        SuperHash(fie.patternGuard, mode: mode)
        SuperHash(fie.body, mode: mode)
    }

    func HashIsExpr(ie: IsExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ie, mode: mode)
        SuperHash(ie.leftExpr, mode: mode)
        SuperHash(ie.isType, mode: mode)
    }

    func HashLambdaExpr(le: LambdaExpr, mode!: Int64 = ALL): Unit {
        HashExpr(le, mode: mode)
        if (le.TestAttr(Attribute.NUMERIC_OVERFLOW)) {
            SuperHash(Int64(OverflowStrategyIndex(le.overflowStrategy)), mode: mode)
        }
        SuperHash(le.funcBody, mode: mode)
    }

    func HashLetPatternDestructor(lpd: LetPatternDestructor, mode!: Int64 = ALL): Unit {
        SuperHash(lpd.patterns, mode: mode)
        SuperHash(lpd.orPos, mode: mode)
        SuperHash(lpd.initializer, mode: mode)
        SuperHash(lpd.backarrowPos, mode: mode)
    }

    func HashLitConstExpr(lce: LitConstExpr, mode!: Int64 = ALL): Unit {
        HashExpr(lce, mode: mode)
        SuperHash(lce.rawString, mode: mode)
        SuperHash(lce.siExpr, mode: mode)
        SuperHash(lce.stringValue, mode: mode)
        for (cp in lce.codepoint) {
            SuperHash(UInt64(cp), mode: mode)
        }
        SuperHash(Int64(LitConstKindIndex(lce.kind)), mode: mode)
        SuperHash(lce.stringKind, mode: mode)
        SuperHash(lce.delimiterNum, mode: mode)
    }

    func HashMatchExpr(me: MatchExpr, mode!: Int64 = ALL): Unit {
        HashExpr(me, mode: mode)
        SuperHash(me.matchMode, mode: mode)
        SuperHash(me.selector, mode: mode)
        SuperHash(me.leftCurlPos, mode: mode)
        SuperHash(me.matchCases, mode: mode)
        SuperHash(me.matchCaseOthers, mode: mode)
        SuperHash(me.rightCurlPos, mode: mode)
    }

    func HashMemberAccess(ma: MemberAccess, mode!: Int64 = ALL): Unit {
        SuperHash(ma.baseExpr, mode: mode)
        SuperHash(ma.field, mode: mode)
        SuperHash(ma.typeArguments, mode: mode)
        SuperHash(ma.isPattern, mode: mode)
        HashTarget(ma.target, mode)
    }

    func HashTypeConvExpr(ntc: TypeConvExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ntc, mode: mode)
        SuperHash(ntc.typeNode, mode: mode)
        SuperHash(ntc.leftParenPos, mode: mode)
        SuperHash(ntc.expr, mode: mode)
        SuperHash(ntc.rightParenPos, mode: mode)
    }

    func HashParenExpr(pe: ParenExpr, mode!: Int64 = ALL): Unit {
        HashExpr(pe, mode: mode)
        SuperHash(pe.expr, mode: mode)
    }

    func HashPointerExpr(pe: PointerExpr, mode!: Int64 = ALL): Unit {
        HashExpr(pe, mode: mode)
        SuperHash(pe.typeNode, mode: mode)
        SuperHash(pe.arg, mode: mode)
    }

    func HashQuoteExpr(qe: QuoteExpr, mode!: Int64 = ALL): Unit {
        HashExpr(qe, mode: mode)
        SuperHash(qe.quotePos, mode: mode)
        SuperHash(qe.exprs, mode: mode)
    }

    func HashRangeExpr(re: RangeExpr, mode!: Int64 = ALL): Unit {
        HashExpr(re, mode: mode)
        SuperHash(re.startExpr, mode: mode)
        SuperHash(re.rangePos, mode: mode)
        SuperHash(re.stopExpr, mode: mode)
        SuperHash(re.colonPos, mode: mode)
        SuperHash(re.stepExpr, mode: mode)
        SuperHash(re.isClosed, mode: mode)
    }

    func HashRefExpr(re: RefExpr, mode!: Int64 = ALL): Unit {
        HashExpr(re, mode: mode)
        SuperHash(re.ref.identifier.Val(), mode: mode)
        SuperHash(re.typeArguments, mode: mode)
        SuperHash(re.isThis, mode: mode)
        SuperHash(re.isSuper, mode: mode)
        SuperHash(re.isQuoteDollar, mode: mode)
        HashTarget(re.ref.target, mode)
    }

    func HashReturnExpr(re: ReturnExpr, mode!: Int64 = ALL): Unit {
        HashExpr(re, mode: mode)
        SuperHash(re.expr, mode: mode)
    }

    func HashSpawnExpr(se: SpawnExpr, mode!: Int64 = ALL): Unit {
        HashExpr(se, mode: mode)
        SuperHash(se.spawnPos, mode: mode)
        SuperHash(se.futureObj, mode: mode)
        SuperHash(se.task, mode: mode)
        SuperHash(se.arg, mode: mode)
    }

    func HashSynchronizedExpr(se: SynchronizedExpr, mode!: Int64 = ALL): Unit {
        HashExpr(se, mode: mode)
        SuperHash(se.syncPos, mode: mode)
        SuperHash(se.leftParenPos, mode: mode)
        SuperHash(se.mutex, mode: mode)
        SuperHash(se.rightParenPos, mode: mode)
        SuperHash(se.body, mode: mode)
    }

    func HashThrowExpr(te: ThrowExpr, mode!: Int64 = ALL): Unit {
        HashExpr(te, mode: mode)
        SuperHash(te.throwPos, mode: mode)
        SuperHash(te.expr, mode: mode)
    }

    func HashPerformExpr(pe: PerformExpr, mode!: Int64 = ALL): Unit {
        HashExpr(pe, mode: mode)
        SuperHash(pe.performPos, mode: mode)
        SuperHash(pe.expr, mode: mode)
    }

    func HashResumeExpr(re: ResumeExpr, mode!: Int64 = ALL): Unit {
        HashExpr(re, mode: mode)
        SuperHash(re.resumePos, mode: mode)
    }

    func HashTrailingClosureExpr(tce: TrailingClosureExpr, mode!: Int64 = ALL): Unit {
        HashExpr(tce, mode: mode)
        SuperHash(tce.leftLambda, mode: mode)
        SuperHash(tce.expr, mode: mode)
        SuperHash(tce.lambda, mode: mode)
        SuperHash(tce.rightLambda, mode: mode)
    }

    func HashTryExpr(te: TryExpr, mode!: Int64 = ALL): Unit {
        HashExpr(te, mode: mode)
        SuperHash(te.lParen, mode: mode)
        SuperHash(te.resourceSpec, mode: mode)
        SuperHash(te.tryBlock, mode: mode)
        SuperHash(te.catchPosVector, mode: mode)
        SuperHash(te.catchBlocks, mode: mode)
        SuperHash(te.catchPatterns, mode: mode)
        for (handler in te.handlers) {
            SuperHash(handler.pos, mode: mode)
            SuperHash(handler.commandPattern, mode: mode)
            SuperHash(handler.block, mode: mode)
        }
        SuperHash(te.finallyPos, mode: mode)
        SuperHash(te.finallyBlock, mode: mode)
        SuperHash(te.isDesugaredFromTryWithResources, mode: mode)
    }

    func HashTupleLit(te: TupleLit, mode!: Int64 = ALL): Unit {
        HashExpr(te, mode: mode)
        SuperHash(te.children.size, mode: mode)
        SuperHash(te.children, mode: mode)
    }

    func HashWhileExpr(we: WhileExpr, mode!: Int64 = ALL): Unit {
        HashExpr(we, mode: mode)
        SuperHash(we.whilePos, mode: mode)
        SuperHash(we.condExpr, mode: mode)
        SuperHash(we.body, mode: mode)
    }

    func HashOverloadableExpr(oe: OverloadableExpr, mode!: Int64 = ALL): Unit {
        HashExpr(oe, mode: mode)
        SuperHash(UInt8(TokenKindIndex(oe.op)), mode: mode)
    }

    func HashAssignExpr(ae: AssignExpr, mode!: Int64 = ALL): Unit {
        HashOverloadableExpr(ae, mode: mode)
        SuperHash(ae.leftValue, mode: mode)
        SuperHash(ae.assignPos, mode: mode)
        SuperHash(ae.rightExpr, mode: mode)
        SuperHash(ae.isCompound, mode: mode)
    }

    func HashBinaryExpr(be: BinaryExpr, mode!: Int64 = ALL): Unit {
        HashOverloadableExpr(be, mode: mode)
        SuperHash(be.leftExpr, mode: mode)
        SuperHash(be.rightExpr, mode: mode)
        SuperHash(be.operatorPos, mode: mode)
    }

    func HashIncOrDecExpr(iod: IncOrDecExpr, mode!: Int64 = ALL): Unit {
        HashOverloadableExpr(iod, mode: mode)
        SuperHash(iod.operatorPos, mode: mode)
        SuperHash(iod.expr, mode: mode)
    }

    func HashSubscriptExpr(se: SubscriptExpr, mode!: Int64 = ALL): Unit {
        HashExpr(se, mode: mode)
        SuperHash(se.baseExpr, mode: mode)
        SuperHash(se.leftParenPos, mode: mode)
        SuperHash(se.indexExprs, mode: mode)
    }

    func HashUnaryExpr(ue: UnaryExpr, mode!: Int64 = ALL): Unit {
        HashOverloadableExpr(ue, mode: mode)
        SuperHash(ue.expr, mode: mode)
        SuperHash(ue.operatorPos, mode: mode)
    }

    func HashOptionalExpr(oe: OptionalExpr, mode!: Int64 = ALL): Unit {
        HashExpr(oe, mode: mode)
        SuperHash(oe.baseExpr, mode: mode)
    }

    func HashOptionalChainExpr(oce: OptionalChainExpr, mode!: Int64 = ALL): Unit {
        HashExpr(oce, mode: mode)
        SuperHash(oce.expr, mode: mode)
    }

    func HashPrimitiveTypeExpr(pte: PrimitiveTypeExpr, mode!: Int64 = ALL): Unit {
        HashExpr(pte, mode: mode)
        SuperHash(Int64(TypeKindIndex(pte.typeKind)), mode: mode)
    }

    func HashInterpolationExpr(ie: InterpolationExpr, mode!: Int64 = ALL): Unit {
        HashExpr(ie, mode: mode)
        SuperHash(ie.rawString, mode: mode)
        SuperHash(ie.dollarPos, mode: mode)
        SuperHash(ie.block, mode: mode)
    }

    func HashStrInterpolationExpr(sie: StrInterpolationExpr, mode!: Int64 = ALL): Unit {
        HashExpr(sie, mode: mode)
        SuperHash(sie.rawString, mode: mode)
        SuperHash(sie.strParts, mode: mode)
        SuperHash(sie.strPartExprs, mode: mode)
    }

    func HashJumpExpr(je: JumpExpr, mode!: Int64 = ALL): Unit {
        HashExpr(je, mode: mode)
        SuperHash(je.isBreak, mode: mode)
    }

    func HashWildcardExpr(we: WildcardExpr, mode!: Int64 = ALL): Unit {
        HashExpr(we, mode: mode)
    }

    func HashInvalidExpr(_: InvalidExpr, mode!: Int64 = ALL): Unit {
        let _ = mode
    }

    func HashIfAvailableExpr(expr: IfAvailableExpr, mode!: Int64 = ALL): Unit {
        HashExpr(expr, mode: mode)
        SuperHash(expr.GetArg(), mode: mode)
        SuperHash(expr.GetLambda1(), mode: mode)
        SuperHash(expr.GetLambda2(), mode: mode)
    }
}
