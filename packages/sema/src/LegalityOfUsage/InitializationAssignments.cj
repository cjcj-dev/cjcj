package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.DiagCJMPCannotAssignToImmutableCommonInCtor

private class InitBoolBox {
    public var value: Bool

    public init(value: Bool) {
        this.value = value
    }
}

func IsInitializedButUnreachable(vd: VarDecl): Bool {
    if (!vd.TestAttr(Attribute.INITIALIZED)) {
        return false
    }
    if (let Some(initExpr) <- vd.initializer) {
        return initExpr.TestAttr(Attribute.UNREACHABLE)
    }
    return false
}

private func NotAssignableVariable(vd: VarDecl, inInitFunction: Bool): Bool {
    if (vd.isVar) {
        return false
    }
    if (vd.TestAnyAttr(Attribute.GLOBAL, Attribute.INITIALIZED, Attribute.ENUM_CONSTRUCTOR)) {
        return true
    }
    if (vd.TestAnyAttr(Attribute.IN_STRUCT, Attribute.IN_CLASSLIKE, Attribute.IN_EXTEND) && !inInitFunction) {
        return true
    }
    return vd.TestAnyAttr(Attribute.IN_STRUCT, Attribute.IN_CLASSLIKE) && inInitFunction &&
        vd.TestAttr(Attribute.COMMON)
}

private func IsAssignLetDefinedOuterLoop(ctx: ASTContext, vd: VarDecl, curExpr: Expr): Bool {
    if (vd.isVar) {
        return false
    }
    if (let Some(assign) <- (curExpr as AssignExpr)) {
        if (!vd.TestAttr(Attribute.INITIALIZED)) {
            if (assign.isCompound) {
                return false
            }
            let occurredInRight = InitBoolBox(false)
            let right = assign.rightExpr ?? return false
            let walker = Walker(right, visitPre: { node: Node =>
                if (let Some(target) <- node.GetTarget()) {
                    if (target == vd) {
                        occurredInRight.value = true
                        return VisitAction.STOP_NOW
                    }
                }
                VisitAction.WALK_CHILDREN
            })
            walker.Walk()
            if (occurredInRight.value) {
                return false
            }
        }
    }
    let loop = GetRefLoopSymbol(ctx, curExpr).flatMap({ symbol => symbol.node }) ?? return false
    return loop.begin > vd.begin
}

private func MayBeStructTy(target: VarDecl): Bool {
    if (!Ty.IsTyCorrect(target.GetTy())) {
        return false
    }
    if (let Some(ty) <- target.GetTy()) {
        if (ty.IsStruct()) {
            return !IsCoreExternType(ty)
        }
        if (ty.IsGeneric()) {
            return MaybeStruct(ty)
        }
    }
    return false
}

extend InitializationChecker {
    func CheckLetFlagsInUnreachable(node: Node): Unit {
        let walker = Walker(node, visitPre: { cur: Node =>
            if (cur.TestAttr(Attribute.HAS_BROKEN) || cur.TestAttr(Attribute.IMPORTED)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(expr) <- (cur as Expr)) {
                if (let Some(desugar) <- expr.desugarExpr) {
                    CheckLetFlagsInUnreachable(desugar)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(vd) <- (cur as VarDecl)) {
                if (let Some(_) <- vd.initializer) {
                    vd.EnableAttr(Attribute.INITIALIZED)
                }
            } else if (let Some(vp) <- (cur as VarPattern)) {
                if (let Some(vd) <- vp.varDecl) {
                    vd.EnableAttr(Attribute.INITIALIZED)
                }
            } else if (let Some(param) <- (cur as FuncParam)) {
                param.EnableAttr(Attribute.INITIALIZED)
            } else if (let Some(assign) <- (cur as AssignExpr)) {
                if (let Some(left) <- assign.leftValue) {
                    CheckLetFlag(assign, left)
                }
            } else if (let Some(incOrDec) <- (cur as IncOrDecExpr)) {
                if (let Some(inner) <- incOrDec.expr) {
                    CheckLetFlag(incOrDec, inner)
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    func CheckLetFlag(assignOrInc: Expr, expr: Expr): Unit {
        let inInitFunction = IsUsedInInitFunction(expr)
        if (let Some(refExpr) <- (expr as RefExpr)) {
            if (let Some(target) <- refExpr.GetTarget()) {
                if (let Some(varDecl) <- (target as VarDecl)) {
                    if (NotAssignableVariable(varDecl, inInitFunction) ||
                        (!varDecl.isVar && possibleReassignments.contains(varDecl)) ||
                        IsAssignLetDefinedOuterLoop(ctx, varDecl, assignOrInc)) {
                        if (varDecl.TestAttr(Attribute.COMMON) && inInitFunction) {
                            DiagCJMPCannotAssignToImmutableCommonInCtor(diag, assignOrInc, refExpr)
                        } else {
                            DiagCannotAssignToImmutable(diag, assignOrInc, refExpr)
                        }
                    }
                }
            }
        } else if (let Some(member) <- (expr as MemberAccess)) {
            CheckLetFlagInMemberAccess(assignOrInc, member, inInitFunction)
        } else if (let Some(subscript) <- (expr as SubscriptExpr)) {
            if (let Some(base) <- subscript.baseExpr) {
                if (let Some(baseTy) <- base.GetTy()) {
                    if (let Some(_) <- (baseTy as VArrayTy)) {
                        if (base.astKind == ASTKind.SUBSCRIPT_EXPR || base.astKind == ASTKind.CALL_EXPR) {
                            DiagCannotAssignToImmutable(diag, assignOrInc, base)
                        } else {
                            CheckLetFlag(assignOrInc, base)
                        }
                    }
                }
            }
        }
    }

    private func GetRealExpr(expr: Expr): Expr {
        if (let Some(desugar) <- expr.desugarExpr) {
            return desugar
        }
        return expr
    }

    private func IsStructBaseExpr(expr: Expr): Bool {
        if (let Some(baseTy) <- expr.GetTy()) {
            return baseTy.IsStruct()
        }
        return false
    }

    private func CheckLetFlagInMemberAccess(assignExpr: Expr, member: MemberAccess, inInitFunction: Bool): Unit {
        let memberBase = member.baseExpr ?? return;
        if (let Some(target) <- member.target) {
            if (let Some(varDecl) <- (target as VarDecl)) {
                if (NotAssignableVariable(varDecl, inInitFunction) ||
                    (!varDecl.isVar && possibleReassignments.contains(varDecl))) {
                    DiagCannotAssignToImmutable(diag, assignExpr, member)
                }
                let realBase = GetRealExpr(memberBase)
                let isStructBase = IsStructBaseExpr(realBase)
                if ((realBase.astKind == ASTKind.CALL_EXPR || realBase.astKind == ASTKind.SUBSCRIPT_EXPR) &&
                    isStructBase) {
                    DiagCannotAssignToImmutable(diag, assignExpr, realBase)
                }
                if (let Some(nameRef) <- (memberBase as NameReferenceExpr)) {
                    if (let Some(baseTarget) <- nameRef.GetTarget()) {
                        if (baseTarget.astKind == ASTKind.PROP_DECL && isStructBase) {
                            DiagCannotAssignToImmutable(diag, assignExpr, nameRef)
                        }
                    }
                }
            }
        }
        if (let Some(refExpr) <- (memberBase as RefExpr)) {
            if (let Some(target) <- refExpr.GetTarget()) {
                if (let Some(varDecl) <- (target as VarDecl)) {
                    if (!varDecl.isVar && MayBeStructTy(varDecl)) {
                        DiagCannotAssignToImmutable(diag, assignExpr, refExpr)
                    }
                }
            }
        } else if (let Some(baseMember) <- (memberBase as MemberAccess)) {
            if (let Some(target) <- baseMember.target) {
                if (let Some(varDecl) <- (target as VarDecl)) {
                    if (MayBeStructTy(varDecl)) {
                        if (!varDecl.isVar) {
                            DiagCannotAssignToImmutable(diag, assignExpr, member)
                        } else {
                            CheckLetFlag(assignExpr, memberBase)
                        }
                    }
                }
            }
        }
    }

    private func CheckAssignmentAddress(left: Expr): Unit {
        if (let Some(member) <- (left as MemberAccess)) {
            CheckExprOption(member.baseExpr)
        } else if (let Some(subscript) <- (left as SubscriptExpr)) {
            CheckExprOption(subscript.baseExpr)
            for (index in subscript.indexExprs) { CheckInitInExpr(index) }
        }
    }

    func CheckInitInAssignExpr(assign: AssignExpr): Bool {
        let left = assign.leftValue ?? return false
        if (let None <- assign.rightExpr) { return false }
        CheckLetFlag(assign, left)
        if (assign.isCompound) {
            left.DisableAttr(Attribute.LEFT_VALUE)
            CheckInitInExpr(left)
            left.EnableAttr(Attribute.LEFT_VALUE)
        }
        // A mapped address belongs to a rewritten compound assignment.
        let addressFirst = left.mapExpr.isSome()
        if (!assign.isCompound && addressFirst) { CheckAssignmentAddress(left) }
        if (assign.isCompound && (assign.op == TokenKind.AND_ASSIGN || assign.op == TokenKind.OR_ASSIGN)) {
            let skipped = SaveFlow()
            CheckExprOption(assign.rightExpr)
            RestoreFlow(MergeFlow(skipped, SaveFlow()))
        } else {
            CheckExprOption(assign.rightExpr)
        }
        if (!assign.isCompound && !addressFirst) { CheckAssignmentAddress(left) }
        if (let Some(subscript) <- (left as SubscriptExpr)) {
            if (!subscript.isTupleAccess) { RecordFlowExit(assign, exceptional: true, terminates: false) }
        }
        if (assign.isCompound && OverloadableMayThrow(assign)) {
            RecordFlowExit(assign, exceptional: true, terminates: false)
        }
        if (let Some(target) <- left.GetTarget()) {
            if (target.astKind == ASTKind.PROP_DECL) {
                RecordFlowExit(assign, exceptional: true, terminates: false)
            }
            let hasNominalOuter = if (let Some(outer) <- target.outerDecl) { outer.IsNominalDecl() } else { false }
            let needCheck = target.scopeLevel == 0u32 || (target.astKind != ASTKind.VAR_DECL && hasNominalOuter) ||
                ((left.astKind == ASTKind.REF_EXPR || left.astKind == ASTKind.MEMBER_ACCESS) &&
                    !target.TestAttr(Attribute.INITIALIZED))
            if (!assign.isCompound && needCheck) {
                CheckInitInExpr(left)
            }
            if (target.TestAttr(Attribute.INITIALIZATION_CHECKED) && !IsInDifferentFunction(assign, target)) {
                UpdateInitializationStatus(target)
            }
        }
        return true
    }
}
