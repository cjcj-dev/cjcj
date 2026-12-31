package cjcj::sema.LegalityOfUsage

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*

private func IsAllMembersInitialized(node: Node): Bool {
    if (let Some(decl) <- (node as Decl)) {
        if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL) {
            for (member in decl.GetMemberDeclPtrs()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.INITIALIZED)) {
                    return false
                }
            }
        }
    }
    return true
}

private func CanSkipInitCheck(node: Node): Bool {
    return node.TestAnyAttr(Attribute.IMPORTED, Attribute.ENUM_CONSTRUCTOR) ||
        ((node as Decl).map({ decl => IsExternalForeign(decl) }) ?? false)
}

func IsSameFile(left: Node, right: Node): Bool {
    if (let Some(leftFile) <- left.curFile) {
        if (let Some(rightFile) <- right.curFile) {
            return leftFile.fileHash == rightFile.fileHash
        }
    }
    return false
}

// INITIALIZED on an instance field describes the receiver under construction.
// A read through another instance only depends on the validity of its base.
private func ReadsCurrentField(member: MemberAccess, target: Decl): Bool {
    if (target.TestAttr(Attribute.STATIC) || target.astKind != ASTKind.VAR_DECL) { return true }
    if (let Some(_) <- GetThisOrSuper(member.baseExpr)) { return true }
    let base = member.baseExpr ?? return true
    return base.GetTarget().map({ decl => decl.IsNominalDecl() }) ?? false
}

extend InitializationChecker {
    private func RecordInstanceVariableUsage(target: Decl): Unit {
        if (let Some(deps) <- currentInitializingVarDependencies) {
            if (let Some(varDecl) <- (target as VarDecl)) {
                if (IsInstanceMember(varDecl)) {
                    AddUniqueDecl(deps, varDecl)
                }
            }
        }
    }

    private func IsVarUsedBeforeDefinition(checkNode: Node, targetNode: Node): Bool {
        if (checkNode.begin == INVALID_POSITION || targetNode.begin == INVALID_POSITION) {
            return false
        }
        if (!IsSameFile(checkNode, targetNode)) {
            return false
        }
        if (targetNode.astKind != ASTKind.VAR_DECL) {
            return false
        }
        if (checkNode.IsStaticOrGlobal() && targetNode.IsStaticOrGlobal() && checkNode.begin < targetNode.begin) {
            return true
        }
        if (checkNode.scopeLevel == targetNode.scopeLevel && checkNode.begin < targetNode.begin) {
            return true
        }
        if (checkNode.scopeLevel > targetNode.scopeLevel && checkNode.begin < targetNode.begin) {
            if (let Some(varDecl) <- (targetNode as VarDecl)) {
                if (!IsInRelatedNominalDecl(varDecl) && ScopeContains(targetNode.scopeName, checkNode.scopeName)) {
                    return true
                }
            }
        }
        return false
    }

    private func IsInRelatedNominalDecl(varDecl: VarDecl): Bool {
        varDecl.outerDecl.map({ outer => outer.IsNominalDecl() }) ?? false
    }

    private func IsOrderRelated(checkNode: Node, targetNode: Node, isClassLikeOrStruct: Bool): Bool {
        if (IsVarUsedBeforeDefinition(checkNode, targetNode)) {
            return true
        }
        return !(targetNode.scopeLevel == 0 || isClassLikeOrStruct)
    }

    private func AddIllegalMemberUse(expr: Expr, target: Decl): Unit {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_usage_of_member, expr, arguments: [target.identifier.Val()]).Emit()
    }

    private func CheckIllegalMemberAccess(expr: Expr, target: Decl, targetStruct: Node): Bool {
        let curFuncBody = GetCurFuncBody(ctx, expr.scopeName)
        if (let None <- curFuncBody) {
            if (target.IsFuncOrProp()) {
                AddIllegalMemberUse(expr, target)
                return false
            }
            return true
        }
        let outer = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, expr.scopeName)
            .flatMap({ s => s.node }).flatMap({ n => n as FuncDecl })
        let outerMostFuncDecl = match (outer) {
            case Some(fn) where fn.outerDecl.map({ d => d.IsNominalDecl() }) ?? false => fn
            case _ =>
                AddIllegalMemberUse(expr, target)
                return false
        }
        let leftVariable = expr.TestAttr(Attribute.LEFT_VALUE) && target.astKind == ASTKind.VAR_DECL
        if (IsAllMembersInitialized(targetStruct) || leftVariable) {
            return true
        }
        if (!IsInstanceConstructor(outerMostFuncDecl)) {
            return true
        }
        if (target.IsFuncOrProp()) {
            AddIllegalMemberUse(expr, target)
            return false
        }
        if (!(curFuncBody.flatMap({ b => b.funcDecl }).map({ fn => fn == outerMostFuncDecl }) ?? false)) {
            AddIllegalMemberUse(expr, target)
            return false
        }
        return true
    }

    private func CheckIllegalRefExprAccess(refExpr: RefExpr, topLevelRef: Symbol, topLevelTarget: Symbol): Bool {
        let target = refExpr.GetTarget() ?? return true
        if (SameSymbol(topLevelRef, topLevelTarget)) {
            let targetStruct = topLevelRef.node ?? return true
            return CheckIllegalMemberAccess(refExpr, target, targetStruct)
        }
        let exprFunc = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC_LIKE, refExpr.scopeName)
        if (target.astKind == ASTKind.VAR_DECL) {
            var hasInheritableOuter = false
            if ((let Some(funcSymbol) <- exprFunc) && funcSymbol.astKind == ASTKind.FUNC_DECL &&
                (let Some(funcNode) <- funcSymbol.node) && (let Some(funcDecl) <- (funcNode as FuncDecl)) &&
                (let Some(outerDecl) <- funcDecl.outerDecl) && (let Some(_) <- (outerDecl as InheritableDecl))) {
                hasInheritableOuter = true
            }
            if (!hasInheritableOuter) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_usage_of_super_member, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                return false
            }
            // Inherited fields captured in a non-inheritable class constructor follow the same
            // pre-initialization restriction as fields declared in the class.
            if (let Some(derived) <- topLevelRef.node.flatMap({ node => node as ClassDecl })) {
                if (!derived.TestAnyAttr(Attribute.ABSTRACT, Attribute.OPEN) &&
                    !CheckIllegalMemberAccess(refExpr, target, derived)) {
                    return false
                }
            }
        } else if (target.IsFuncOrProp()) {
            let targetStruct = topLevelRef.node ?? return true
            if (!CheckIllegalMemberAccess(refExpr, target, targetStruct)) {
                return false
            }
        }
        return true
    }

    func CheckInitInRefExpr(refExpr: RefExpr): Bool {
        if (let Some(target) <- GetRealTarget(refExpr.GetTarget())) {
            if (target.astKind == ASTKind.GENERIC_PARAM_DECL) {
                return true
            }
            let invalidThis = refExpr.isThis && refExpr.isAlone && target.IsStructOrClassDecl() &&
                !IsAllMembersInitialized(target)
            if (invalidThis) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_usage_of_member, refExpr, arguments: ["this"]).Emit()
                return false
            }
            RecordInstanceVariableUsage(target)
            if (CanSkipInitCheck(target) || !IsOrderRelated(refExpr, target, target.IsNominalDecl())) {
                return true
            }
            let topLevelTarget = ScopeManager.GetCurSymbolByKind(SymbolKind.TOPLEVEL, ctx, target.scopeName)
            if (let Some(targetSymbol) <- topLevelTarget) {
                if (let Some(targetNode) <- targetSymbol.node) {
                    if (CanSkipInitCheck(targetNode)) {
                        return true
                    }
                    let topLevelRef = ScopeManager.GetCurSymbolByKind(SymbolKind.TOPLEVEL, ctx, refExpr.scopeName)
                    if (let Some(refSymbol) <- topLevelRef) {
                        if (let Some(refNode) <- refSymbol.node) {
                            let referenceInside = refNode.IsStructOrClassDecl() &&
                                (target.outerDecl.map({ d => d.IsNominalDecl() }) ?? false) &&
                                !target.TestAttr(Attribute.CONSTRUCTOR) && !target.TestAttr(Attribute.STATIC)
                            if (referenceInside && !CheckIllegalRefExprAccess(refExpr, refSymbol, targetSymbol)) {
                                return false
                            }
                            let inDifferentScope = !SameSymbol(refSymbol, targetSymbol) &&
                                !target.TestAttr(Attribute.STATIC)
                            if (inDifferentScope) {
                                return true
                            }
                        }
                    }
                }
            }
            if (let Some(_) <- (target as FuncParam)) {
                return true
            }
            if (target.IsFuncOrProp() || IsMemberUseOutsideCtor(ctx, refExpr, target)) {
                return true
            }
            if (refExpr.ShouldDiagnose(allowCompilerAdd: true) && target.TestAttr(Attribute.GLOBAL) &&
                IsSameFile(refExpr, target) && refExpr.begin < target.begin) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undefined_variable,
                    refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                return false
            }
            if (!target.TestAttr(Attribute.INITIALIZED)) {
                if (refExpr.ShouldDiagnose(allowCompilerAdd: true)) {
                    if (IsInDifferentFunction(refExpr, target)) {
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_capture_before_initialization,
                            refExpr, arguments: [target.identifier.Val()]).Emit()
                        return false
                    }
                    if (!refExpr.TestAttr(Attribute.LEFT_VALUE)) {
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_used_before_initialization, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                        return false
                    }
                }
                return false
            }
            return target.TestAttr(Attribute.INITIALIZED)
        }
        return true
    }

    private func CheckMemberReceiver(member: MemberAccess, target: Decl): Bool {
        if (target.TestAttr(Attribute.STATIC)) { return true }
        let owner = target.outerDecl ?? return true
        if (!owner.IsNominalDecl()) { return true }
        let receiver = GetThisOrSuper(member.baseExpr) ?? return true
        if (receiver.isThis && let Some(base) <- receiver.GetTarget()) {
            if (target.astKind == ASTKind.VAR_DECL && !SameDecl(owner, base)) {
                let enclosing = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC_LIKE, member.scopeName)
                    .flatMap({ s => s.node }).flatMap({ n => n as FuncDecl }).flatMap({ fn => fn.outerDecl })
                if (let None <- enclosing.flatMap({ d => d as InheritableDecl })) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_usage_of_super_member,
                        member, arguments: [target.identifier.Val()]).Emit()
                    return false
                }
            }
            if (base.IsStructOrClassDecl() && !CheckIllegalMemberAccess(member, target, base)) { return false }
        }
        if (receiver.isSuper && target.IsFuncOrProp() && let Some(current) <- CurrentNominalDeclForUsage(target)) {
            return CheckIllegalMemberAccess(member, target, current)
        }
        return true
    }

    func CheckInitInMemberAccess(member: MemberAccess): Bool {
        let baseOk = CheckExprOption(member.baseExpr)
        let target = member.target ?? return baseOk
        RecordInstanceVariableUsage(target)
        if (!CheckMemberReceiver(member, target)) { return false }
        if (target.IsFuncOrProp() || IsMemberUseOutsideCtor(ctx, member, target)) { return baseOk }
        if (target.TestAttr(Attribute.GLOBAL) && IsSameFile(member, target) && member.begin < target.begin) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undefined_variable,
                member, arguments: [target.identifier.Val()]).Emit()
            return false
        }
        if (target.TestAttr(Attribute.INITIALIZED) || !ReadsCurrentField(member, target)) { return baseOk }
        let current = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, member.scopeName) ?? return baseOk
        let owner = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, target.scopeName) ?? return baseOk
        if (!SameSymbol(current, owner)) { return baseOk }
        if (IsInDifferentFunction(member, target)) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_capture_before_initialization,
                member, arguments: [target.identifier.Val()]).Emit()
        } else if (!member.TestAttr(Attribute.LEFT_VALUE)) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_used_before_initialization,
                member, arguments: [target.identifier.Val()]).Emit()
        }
        return false
    }
}
