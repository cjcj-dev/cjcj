package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

extend InitializationChecker {
    private func MergeLoopExits(loop: Expr, start: Int64, normal: InitFlowState,
        continues: InitFlowState): (InitFlowState, InitFlowState) {
        var outgoing = normal
        var condition = continues
        for (exit in TakeFlowExits(start)) {
            if (let Some(jump) <- (exit.node as JumpExpr)) {
                if (let Some(target) <- jump.refLoop) {
                    if (refEq(target, loop)) {
                        if (jump.isBreak) {
                            outgoing = MergeFlow(outgoing, exit.state)
                        } else {
                            condition = MergeFlow(condition, exit.state)
                        }
                        continue
                    }
                }
            }
            flowExits.add(exit)
        }
        return (outgoing, condition)
    }

    func CheckInitInWhileExpr(whileExpr: WhileExpr): Bool {
        TrackFlowDecls(whileExpr)
        let start = flowExits.size
        // Like the official checker, a literal loop condition still has a
        // structural exit edge: writes reached only before a break do not
        // initialize the variable after the loop.
        let condition = CheckConditionFlow(whileExpr.condExpr, foldBoolLiterals: false)
        RestoreFlow(condition.onTrue)
        CheckBlockOption(whileExpr.body)
        let (outgoing, backedge) = MergeLoopExits(whileExpr, start, condition.onFalse, SaveFlow())
        // A later false condition can follow a completed iteration. Its writes
        // are possible, but the first false condition still permits zero trips.
        RestoreFlow(if (condition.onFalse.reachable) { MergeFlow(outgoing, backedge) } else { outgoing })
        return condition.valid
    }

    func CheckInitInDoWhileExpr(loop: DoWhileExpr): Bool {
        TrackFlowDecls(loop)
        let start = flowExits.size
        CheckBlockOption(loop.body)
        let (breaks, conditionEntry) = MergeLoopExits(loop, start, InitFlowState(false), SaveFlow())
        RestoreFlow(conditionEntry)
        let condition = CheckConditionFlow(loop.condExpr)
        RestoreFlow(MergeFlow(breaks, condition.onFalse))
        return condition.valid
    }

    private func ForInInvokesIterator(forIn: ForInExpr): Bool {
        let input = forIn.inExpression ?? return true
        let ty = input.GetTy() ?? return true
        if (ty.IsString()) { return false }
        if (ty.IsRange() && !ty.typeArgs.isEmpty() && ty.typeArgs[0].IsInteger()) {
            if (let Some(range) <- (input as RangeExpr)) {
                if (let Some(step) <- range.stepExpr) {
                    if (step.isConst) {
                        let value = step.constNumValue.asInt.`Int64`()
                        return value != 1 && value != -1
                    }
                } else { return false }
            }
        }
        return true
    }

    func CheckInitInForInExpr(forIn: ForInExpr): Bool {
        var result = CheckExprOption(forIn.inExpression)
        result = CheckPatternOption(forIn.pattern) && result
        TrackFlowDecls(forIn)
        let entry = SaveFlow()
        let start = flowExits.size
        // Iterator lowering creates iterator() and next() only after SEMA.
        // Both can throw before the first body, and next() also runs on backedges.
        let invokesIterator = ForInInvokesIterator(forIn)
        if (invokesIterator) { RecordFlowExit(forIn, exceptional: true, terminates: false) }
        let guard = CheckConditionFlow(forIn.patternGuard)
        RestoreFlow(guard.onTrue)
        CheckBlockOption(forIn.body)
        let (breaks, backedge) = MergeLoopExits(forIn, start, entry, SaveFlow())
        if (invokesIterator) {
            RestoreFlow(MergeFlow(backedge, guard.onFalse))
            RecordFlowExit(forIn, exceptional: true, terminates: false)
        }
        RestoreFlow(MergeFlow(MergeFlow(breaks, backedge), guard.onFalse))
        return guard.valid && result
    }

    private func CheckConditionFlow(expr: Option<Expr>, foldBoolLiterals!: Bool = true): InitConditionFlow {
        let value = expr ?? return InitConditionFlow(SaveFlow(), InitFlowState(false), true)
        TrackFlowDecls(value)
        if (let Some(paren) <- (value as ParenExpr)) {
            return CheckConditionFlow(paren.expr, foldBoolLiterals: foldBoolLiterals)
        }
        if (let Some(binary) <- (value as BinaryExpr)) {
            if (binary.op == TokenKind.AND || binary.op == TokenKind.OR) {
                let left = CheckConditionFlow(binary.leftExpr, foldBoolLiterals: foldBoolLiterals)
                RestoreFlow(if (binary.op == TokenKind.AND) { left.onTrue } else { left.onFalse })
                let right = CheckConditionFlow(binary.rightExpr, foldBoolLiterals: foldBoolLiterals)
                if (binary.op == TokenKind.AND) {
                    return InitConditionFlow(right.onTrue, MergeFlow(left.onFalse, right.onFalse),
                        left.valid && right.valid)
                }
                return InitConditionFlow(MergeFlow(left.onTrue, right.onTrue), right.onFalse,
                    left.valid && right.valid)
            }
        }
        if (let Some(letPattern) <- (value as LetPatternDestructor)) {
            let valid = CheckExprOption(letPattern.initializer)
            let onFalse = SaveFlow()
            for (pattern in letPattern.patterns) { CheckInitInPattern(pattern) }
            return InitConditionFlow(SaveFlow(), onFalse, valid)
        }
        let valid = CheckInitInExpr(value)
        if (foldBoolLiterals && (let Some(literal) <- (value as LitConstExpr))) {
            if (literal.kind == LitConstKind.BOOL) {
                let live = SaveFlow()
                let dead = InitFlowState(false, definite: live.definite, possible: live.possible, writes: live.writes)
                if (literal.stringValue == "true") {
                    return InitConditionFlow(live, dead, valid)
                }
                if (literal.stringValue == "false") {
                    return InitConditionFlow(dead, live, valid)
                }
            }
        }
        let state = SaveFlow()
        return InitConditionFlow(state, state, valid)
    }

    func CheckInitInBinaryExpr(binary: BinaryExpr): Bool {
        if (binary.op == TokenKind.AND || binary.op == TokenKind.OR) {
            let condition = CheckConditionFlow(Some(binary))
            RestoreFlow(MergeFlow(condition.onTrue, condition.onFalse))
            return condition.valid
        }
        TrackFlowDecls(binary)
        var result = CheckExprOption(binary.leftExpr)
        if (binary.op == TokenKind.COALESCING) {
            let left = SaveFlow()
            result = CheckExprOption(binary.rightExpr) && result
            RestoreFlow(MergeFlow(left, SaveFlow()))
        } else {
            result = CheckExprOption(binary.rightExpr) && result
        }
        return result
    }

    func CheckInitInMatchExpr(matchExpr: MatchExpr): Bool {
        var result = CheckExprOption(matchExpr.selector)
        TrackFlowDecls(matchExpr)
        var nextCase = SaveFlow()
        var outgoing = InitFlowState(false)
        for (matchCase in matchExpr.matchCases) {
            if (matchCase.TestAttr(Attribute.UNREACHABLE)) {
                CheckLetFlagsInUnreachable(matchCase)
                continue
            }
            RestoreFlow(nextCase)
            for (pattern in matchCase.patterns) {
                result = CheckInitInPattern(pattern) && result
            }
            let guard = CheckConditionFlow(matchCase.patternGuard)
            RestoreFlow(guard.onTrue)
            CheckBlockOption(matchCase.exprOrDecls)
            outgoing = MergeFlow(outgoing, SaveFlow())
            // A pattern mismatch skips the guard entirely; a failed guard does
            // not. Irrefutable patterns have no mismatch edge.
            var irrefutable = false
            for (pattern in matchCase.patterns) {
                if (IsIrrefutablePattern(pattern)) {
                    irrefutable = true
                    break
                }
            }
            nextCase = if (irrefutable) { guard.onFalse } else { MergeFlow(nextCase, guard.onFalse) }
            result = guard.valid && result
        }
        for (other in matchExpr.matchCaseOthers) {
            if (other.TestAttr(Attribute.UNREACHABLE)) {
                CheckLetFlagsInUnreachable(other)
                continue
            }
            RestoreFlow(nextCase)
            let condition = CheckConditionFlow(other.matchExpr)
            RestoreFlow(condition.onTrue)
            CheckBlockOption(other.exprOrDecls)
            outgoing = MergeFlow(outgoing, SaveFlow())
            nextCase = condition.onFalse
            result = condition.valid && result
        }
        RestoreFlow(outgoing)
        return result
    }

    func CheckInitInIfExpr(ifExpr: IfExpr): Bool {
        TrackFlowDecls(ifExpr)
        // C++ InitializationChecker::CheckInitInIfExpr merges branch
        // initialization structurally: a literal true/false condition still
        // leaves both edges, so `if (true) { x = v }` does not initialize x.
        let condition = CheckConditionFlow(ifExpr.condExpr, foldBoolLiterals: false)
        RestoreFlow(condition.onTrue)
        CheckBlockOption(ifExpr.thenBody)
        let thenExit = SaveFlow()
        RestoreFlow(condition.onFalse)
        if (ifExpr.hasElse) { CheckExprOption(ifExpr.elseBody) }
        RestoreFlow(MergeFlow(thenExit, SaveFlow()))
        return condition.valid
    }

    func CheckInitInLoop(block: Option<Block>): Unit {
        if (let Some(loopBlock) <- block) {
            let uninitedDecls = HashSet<Decl>()
            GetUnInitsInExpr(loopBlock, { decl => let _ = uninitedDecls.add(decl) })
            CheckInitialization(loopBlock)
            for (decl in uninitedDecls) { decl.DisableAttr(Attribute.INITIALIZED) }
        }
    }
}
