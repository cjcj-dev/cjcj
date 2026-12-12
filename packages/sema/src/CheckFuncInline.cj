package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::option.MockMode

private let MAX_INLINE_NODE_NUMBER: Int64 = 32
private let MAX_AUTO_INLINE_NODE_NUMBER: Int64 = 48
private let MAIN_INVOKE_NAME: String = "$mainInvoke"
private let TEST_ENTRY_NAME: String = "$test.entry"
private let CPOINTER_NAME: String = "CPointer"

private class InlineDecision {
    public var result: Bool = true
    public var nodeNum: Int64 = 0
    public init() {}
}

private func CanExportForInline(fd: FuncDecl): Bool {
    var outerExported = true
    if (let Some(outer) <- fd.outerDecl) {
        if (!outer.IsExportedDecl()) {
            outerExported = false
        }
    }
    var checkFd = fd
    if (let Some(owner) <- fd.ownerFunc) {
        checkFd = owner
    }
    return checkFd.IsExportedDecl() && outerExported
}

private func CanCountedRefExprOrMemberExpr(expr: Expr, localPackage: Option<String>): Bool {
    if (let Some(target) <- expr.GetTarget()) {
        let local = !target.TestAttr(Attribute.IMPORTED) && localPackage == Some(target.fullPackageName)
        if (target.astKind == ASTKind.VAR_DECL) {
            if (target.TestAttr(Attribute.GLOBAL) && !target.IsExportedDecl() && !local) {
                return false
            }
            if (target.TestAttr(Attribute.STATIC)) {
                if (let Some(outer) <- target.outerDecl) {
                    if (outer.IsNominalDecl() && (!outer.IsExportedDecl() || (!target.IsExportedDecl() && !local))) {
                        return false
                    }
                }
            }
        } else if (target.astKind == ASTKind.FUNC_DECL) {
            if (let Some(funcDecl) <- (target as FuncDecl)) {
                if (funcDecl.TestAttr(Attribute.INTRINSIC)) {
                    return true
                }
                if (IsExternalForeign(funcDecl) || funcDecl.TestAttr(Attribute.C) ||
                    (!local && !CanExportForInline(funcDecl))) {
                    return false
                }
            }
        }
    }
    return true
}

private func DeclOfTy(ty: Ty): Option<Decl> {
    if (let Some(classTy) <- (ty as ClassTy)) {
        if (let Some(decl) <- classTy.declPtr) {
            return decl
        }
    }
    if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
        if (let Some(decl) <- interfaceTy.declPtr) {
            return decl
        }
    }
    if (let Some(structTy) <- (ty as StructTy)) {
        if (let Some(decl) <- structTy.declPtr) {
            return decl
        }
    }
    if (let Some(enumTy) <- (ty as EnumTy)) {
        if (let Some(decl) <- enumTy.declPtr) {
            return decl
        }
    }
    if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
        if (let Some(decl) <- aliasTy.declPtr) {
            return decl
        }
    }
    return None
}

private func ContainsInternalType(ty: Option<Ty>): Bool {
    if (let Some(value) <- ty) {
        if (!Ty.IsTyCorrect(value)) {
            return true
        }
        if (let Some(decl) <- DeclOfTy(value)) {
            if (!decl.IsExportedDecl() && !decl.TestAttr(Attribute.GENERIC)) {
                return true
            }
        }
        for (arg in value.typeArgs) {
            if (ContainsInternalType(arg)) {
                return true
            }
        }
        return false
    }
    return true
}

private func CountNodeNumber(expr: Expr, state: InlineDecision, localPackage: Option<String>): VisitAction {
    let budget = if (localPackage.isSome()) { MAX_AUTO_INLINE_NODE_NUMBER } else { MAX_INLINE_NODE_NUMBER }
    if (state.nodeNum >= budget) {
        state.result = false
        return VisitAction.STOP_NOW
    }
    if (let Some(_) <- expr.desugarExpr) {
        return VisitAction.WALK_CHILDREN
    }
    if (ContainsInternalType(expr.GetTy())) {
        state.result = false
        return VisitAction.STOP_NOW
    }
    if (expr.astKind == ASTKind.BLOCK) {
        return VisitAction.WALK_CHILDREN
    }
    if (expr.astKind == ASTKind.LAMBDA_EXPR && localPackage.isNone()) {
        state.result = false
        return VisitAction.STOP_NOW
    }
    if (expr.astKind == ASTKind.REF_EXPR || expr.astKind == ASTKind.MEMBER_ACCESS) {
        if (!CanCountedRefExprOrMemberExpr(expr, localPackage)) {
            state.result = false
            return VisitAction.STOP_NOW
        }
        state.nodeNum++
        return VisitAction.WALK_CHILDREN
    }
    state.nodeNum++
    return VisitAction.WALK_CHILDREN
}

public func IsInlineFunction(fd: FuncDecl, automatic!: Bool = false): Bool {
    if (fd.TestAnyAttr(Attribute.IMPORTED, Attribute.GENERIC_INSTANTIATED, Attribute.MACRO_FUNC) ||
        fd.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.ABSTRACT) || IsStaticInitializer(fd) || fd.IsFinalizer()) {
        return false
    }
    if (!automatic && !IsLegacyInlineCandidate(fd)) {
        return false
    }
    if (fd.TestAttr(Attribute.C) || IsExternalForeign(fd)) {
        return false
    }
    if (fd.TestAttr(Attribute.OPEN) || fd.TestAttr(Attribute.INTRINSIC)) {
        return false
    }
    if (fd.TestAttr(Attribute.MAIN_ENTRY) || fd.identifier == MAIN_INVOKE_NAME || fd.identifier == TEST_ENTRY_NAME) {
        return false
    }
    if (let Some(outer) <- fd.outerDecl) {
        if (outer.identifier == CPOINTER_NAME) {
            return false
        }
    }
    if ((let Some(body) <- fd.funcBody) && body.body.isSome()) {
        let state = InlineDecision()
        let localPackage: Option<String> = if (automatic) { Some(fd.fullPackageName) } else { None }
        let walker = Walker(body, visitPre: { curNode: Node =>
            if (let Some(arg) <- (curNode as FuncArg)) {
                if (arg.TestAttr(Attribute.HAS_INITIAL)) {
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(expr) <- (curNode as Expr)) {
                return CountNodeNumber(expr, state, localPackage)
            }
            if (!automatic && curNode.astKind == ASTKind.FUNC_DECL && !curNode.TestAttr(Attribute.HAS_INITIAL)) {
                state.result = false
                return VisitAction.STOP_NOW
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        return state.result
    }
    return false
}

private func IsLegacyInlineCandidate(fd: FuncDecl): Bool {
    if (!CanExportForInline(fd) || fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.GENERIC)) {
        return false
    }
    if (let Some(propDecl) <- fd.propDecl) {
        return propDecl.HasAnno(AstAnnotationKind.FROZEN) || propDecl.isConst
    }
    if (let Some(owner) <- fd.ownerFunc) {
        return !owner.TestAttr(Attribute.CONSTRUCTOR) && (owner.HasAnno(AstAnnotationKind.FROZEN) || owner.isConst)
    }
    return fd.isFrozen || fd.isConst
}

public func ProcessFuncDeclWithInline(fd: FuncDecl, automatic!: Bool = false): Unit {
    if (fd.isInline || !IsInlineFunction(fd, automatic: automatic)) { return }
    fd.isInline = true
    let body = fd.funcBody.getOrThrow()
    if (body.paramLists.isEmpty()) { return }
    for (param in body.paramLists[0].params) {
        if (let Some(desugarDecl) <- param.desugarDecl) {
            desugarDecl.isInline = true
        }
    }
}

public func CheckFuncDeclIsInline(pkg: Package, automatic!: Bool = false): Unit {
    let walker = Walker(pkg, visitPre: { curNode: Node =>
        if (let Some(funcDecl) <- (curNode as FuncDecl)) {
            if (IsGlobalOrMember(funcDecl) && CanExportForInline(funcDecl)) {
                ProcessFuncDeclWithInline(funcDecl, automatic: automatic)
            }
            return VisitAction.SKIP_CHILDREN
        }
        if (curNode.astKind == ASTKind.VAR_DECL || curNode.astKind == ASTKind.INTERFACE_DECL) {
            return VisitAction.SKIP_CHILDREN
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

private func RemoveImportedInlineFunctionDecls(pkgs: ArrayList<Package>): ArrayList<FuncDecl> {
    let out = ArrayList<FuncDecl>()
    for (pkg in pkgs) {
        var idx: Int64 = 0
        while (idx < pkg.srcImportedNonGenericDecls.size) {
            if (let Some(funcDecl) <- (pkg.srcImportedNonGenericDecls[idx] as FuncDecl)) {
                out.add(funcDecl)
                pkg.srcImportedNonGenericDecls.remove(at: idx)
                continue
            }
            idx++
        }
    }
    return out
}

private func CompNodeByPos(n1: Option<Node>, n2: Option<Node>): Bool {
    if (let Some(left) <- n1) {
        if (let Some(right) <- n2) {
            return left.begin.fileID < right.begin.fileID ||
                (left.begin.fileID == right.begin.fileID && left.begin < right.begin) ||
                (left.begin.fileID == right.begin.fileID && left.begin == right.begin &&
                    left.objectId < right.objectId)
        }
        return false
    }
    if (let Some(_) <- n2) {
        return true
    }
    return false
}

private func SortInlineFuncDecls(values: ArrayList<FuncDecl>): Unit {
    sort(values, by: { left: FuncDecl, right: FuncDecl =>
        if (CompNodeByPos(left, right)) { Ordering.LT }
        else if (CompNodeByPos(right, left)) { Ordering.GT }
        else { Ordering.EQ }
    }, stable: true)
}

public func CheckInlineFunctionsForPackages(pkgs: ArrayList<Package>, opts: OptionGlobalOptions): Unit {
    let importedInlineFunctions = RemoveImportedInlineFunctionDecls(pkgs)
    if (!opts.chirLLVM || opts.enableCompileTest || opts.enableHotReload || opts.mock == MockMode.ON) {
        return
    }
    for (pkg in pkgs) {
        if (!pkg.TestAttr(Attribute.IMPORTED) && !pkg.isMacroPackage) {
            CheckFuncDeclIsInline(pkg, automatic: opts.IsCHIROptimizationLevelOverO2())
        }
    }
    for (pkg in pkgs) {
        SortInlineFuncDecls(pkg.inlineFuncDecls)
        if (!pkg.TestAttr(Attribute.IMPORTED)) {
            for (funcDecl in importedInlineFunctions) {
                pkg.inlineFuncDecls.add(funcDecl)
            }
            for (funcDecl in pkg.inlineFuncDecls) {
                if (funcDecl.TestAttr(Attribute.IMPORTED)) {
                    pkg.srcImportedNonGenericDecls.add(funcDecl)
                }
            }
        }
    }
}
