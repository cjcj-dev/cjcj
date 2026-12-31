package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

class TerminatedScopeInfo {
    public let variablesBeforeTerminator: ArrayList<Decl> = ArrayList<Decl>()
    public let initVarsAfterTerminator: ArrayList<Decl> = ArrayList<Decl>()
    public var terminationKind: ASTKind

    public init(terminationKind: ASTKind) {
        this.terminationKind = terminationKind
    }
}

private func FuncBodyScopeName(body: FuncBody): String {
    if (!body.scopeName.isEmpty()) {
        return body.scopeName
    }
    if (let Some(funcDecl) <- body.funcDecl) {
        return funcDecl.scopeName
    }
    return ""
}

// Return the scope path of a scope-gate name, i.e. the portion before the gate marker
// (CHILD_SCOPE_SEPARATOR). For a func body scope-gate name like "a0a_a" this yields "a0a",
// the scope under which the body's locals (and any nested function declarations) live.
private func ScopePathBeforeGate(scopeName: String): String {
    var idx = scopeName.size - 1
    while (idx >= 0) {
        if (scopeName[idx..(idx + 1)] == CHILD_SCOPE_SEPARATOR) {
            return scopeName[0..idx]
        }
        idx--
    }
    return scopeName
}

func ScopeContains(parent: String, child: String): Bool {
    if (parent.isEmpty() || child.isEmpty()) {
        return false
    }
    return child == parent || child.startsWith(parent + SCOPE_NAME_SPLIT) ||
        child.startsWith(parent + CHILD_SCOPE_SEPARATOR)
}

private func IsRelatedTypeDecl(curComposite: Decl, outerDeclOfTarget: Decl): Bool {
    if (let Some(classDecl) <- (curComposite as ClassDecl)) {
        var current: Option<ClassDecl> = classDecl
        while (let Some(currentClass) <- current) {
            if (SameDecl(currentClass, outerDeclOfTarget)) {
                return true
            }
            current = currentClass.GetSuperClassDecl()
        }
        return false
    }
    return SameDecl(curComposite, outerDeclOfTarget)
}

private func IsControlTransferNode(node: Node): Bool {
    return node.astKind == ASTKind.RETURN_EXPR || node.astKind == ASTKind.JUMP_EXPR ||
        node.astKind == ASTKind.THROW_EXPR
}

private func CurrentScopeGate(scopeName: String): String {
    let scopeGate = GetScopeGateName(scopeName)
    if (!scopeGate.isEmpty()) {
        return scopeGate
    }
    if (scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
        return scopeName
    }
    return ""
}

private func AddVisibleContextDecls(contextVariables: HashMap<String, ArrayList<Decl>>, scopeGateName: String,
    out: ArrayList<Decl>): Unit {
    var currentGate = scopeGateName
    while (!currentGate.isEmpty()) {
        if (let Some(entry) <- contextVariables.get(currentGate)) {
            for (decl in entry) {
                AddUniqueDecl(out, decl)
            }
        }
        currentGate = GetScopeGateName(currentGate)
    }
}

func UpdateContextVariables(contextVariables: HashMap<String, ArrayList<Decl>>, decl: Decl): Unit {
    if (decl.TestAnyAttr(Attribute.GLOBAL, Attribute.STATIC)) {
        return
    }
    let scopeGateName = CurrentScopeGate(decl.scopeName)
    if (scopeGateName.isEmpty()) {
        return
    }
    let decls = if (let Some(existing) <- contextVariables.get(scopeGateName)) {
        existing
    } else {
        let created = ArrayList<Decl>()
        contextVariables[scopeGateName] = created
        created
    }
    if (let Some(varDecl) <- (decl as VarDecl)) {
        AddUniqueDecl(decls, varDecl)
    } else if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            let vars = ArrayList<VarDecl>()
            CollectPatternVars(pattern, vars)
            for (varDecl in vars) {
                AddUniqueDecl(decls, varDecl)
            }
        }
    }
}

extend InitializationChecker {
    func ClearScopeStatus(scopeName: String): Unit {
        let scopeGateName = CurrentScopeGate(scopeName)
        if (scopeGateName.isEmpty()) {
            return
        }
        contextVariables.remove(scopeGateName)
        if (let Some(terminated) <- terminatedScopes.get(scopeGateName)) {
            terminated.variablesBeforeTerminator.clear()
            terminated.initVarsAfterTerminator.clear()
        }
    }

    private func CurrentFuncBody(): Option<FuncBody> {
        if (currentFuncBodies.isEmpty()) {
            return None
        }
        return currentFuncBodies[currentFuncBodies.size - 1]
    }

    private func CurrentOutermostNamedFuncDecl(): Option<FuncDecl> {
        for (body in currentFuncBodies) {
            if (let Some(fn) <- body.funcDecl) { return fn }
        }
        return None
    }

    func CurrentNominalDeclForUsage(target: Decl): Option<Decl> {
        if (let Some(outerFunc) <- CurrentOutermostNamedFuncDecl()) {
            if (let Some(owner) <- outerFunc.outerDecl) {
                if (owner.IsNominalDecl()) {
                    return owner
                }
            }
        }
        if (let Some(currentBody) <- CurrentFuncBody()) {
            if (let Some(parentClassLike) <- currentBody.parentClassLike) {
                return parentClassLike
            }
            if (let Some(parentStruct) <- currentBody.parentStruct) {
                return parentStruct
            }
            if (let Some(parentEnum) <- currentBody.parentEnum) {
                return parentEnum
            }
        }
        if (let Some(targetOuter) <- target.outerDecl) {
            if (targetOuter.IsNominalDecl()) {
                return targetOuter
            }
        }
        return None
    }

    // Structural reimplementation of `GetCurSymbolByKindCached(FUNC_LIKE, funcDecl.scopeName) != null`
    // (InitializationChecker.cpp:678): true iff `funcDecl` is declared inside the body scope of an
    // enclosing function. The InitializationChecker only reaches a nested/local function while walking
    // its enclosing function's body, so an ancestor body is present on `currentFuncBodies` exactly when
    // such an enclosing FUNC_LIKE symbol exists. The current body is the last stack element, so only the
    // ancestors are examined; each ancestor body's scope path (the portion before its scope-gate marker)
    // is matched against `funcDecl.scopeName`.
    func IsDeclaredInsideEnclosingFuncBody(funcDecl: FuncDecl): Bool {
        var idx = currentFuncBodies.size - 2
        while (idx >= 0) {
            let ancestorScopePath = ScopePathBeforeGate(FuncBodyScopeName(currentFuncBodies[idx]))
            if (!ancestorScopePath.isEmpty() && ScopeContains(ancestorScopePath, funcDecl.scopeName)) {
                return true
            }
            idx--
        }
        return false
    }

    func IsUsedInInitFunction(expr: Expr): Bool {
        if (let Some(decl) <- expr.GetTarget()) {
            if (IsInDifferentFunction(expr, decl)) {
                return false
            }
            if (decl.TestAnyAttr(Attribute.IN_STRUCT, Attribute.IN_CLASSLIKE)) {
                let symOfVdStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, decl.scopeName)
                let symOfExprStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, expr.scopeName)
                let symOfExprFunc = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, expr.scopeName)
                if ((let Some(vdStruct) <- symOfVdStruct) && (let Some(exprStruct) <- symOfExprStruct) &&
                    (let Some(exprFunc) <- symOfExprFunc)) {
                    let structOfExpr = exprStruct.node.flatMap({ n => n as Decl }) ?? return false
                    let structOfVd = vdStruct.node.flatMap({ n => n as Decl }) ?? return false
                    let currentFunc = exprFunc.node ?? return false
                    let sameStaticStatus = currentFunc.TestAttr(Attribute.STATIC) ==
                        decl.TestAttr(Attribute.STATIC)
                    if (currentFunc.TestAttr(Attribute.CONSTRUCTOR) && sameStaticStatus &&
                        IsRelatedTypeDecl(structOfExpr, structOfVd)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    func IsMemberUseOutsideCtor(ctx: ASTContext, expr: Expr, decl: Decl): Bool {
        let owner = decl.outerDecl ?? return false
        if (!owner.IsNominalDecl() || decl.astKind != ASTKind.VAR_DECL) { return false }
        let symbol = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, expr.scopeName) ?? return false
        let fn = symbol.node.flatMap({ n => n as FuncDecl }) ?? return false
        return !fn.TestAttr(Attribute.CONSTRUCTOR)
    }

    func IsInDifferentFunction(usage: Expr, target: Decl): Bool {
        if (IsGlobalOrStaticVar(target)) { return false }
        let usageSym = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, usage.scopeName) ?? return false
        if (let Some(declSym) <- ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, target.scopeName)) {
            return !SameSymbol(usageSym, declSym)
        }
        if (let None <- target.outerDecl) {
            return true
        }
        let usageNode = usageSym.node ?? return false
        if (let Some(usageDecl) <- (usageNode as FuncDecl)) {
            if (!usageDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                return target.outerDecl != usageDecl.outerDecl
            }
        }
        return usageNode.astKind == ASTKind.LAMBDA_EXPR
    }

    func UpdateScopeStatus(node: Node): Unit {
        if (!IsControlTransferNode(node)) {
            return
        }
        let scopeGateName = CurrentScopeGate(node.scopeName)
        if (scopeGateName.isEmpty() || !flowReachable) {
            return
        }
        if (let None <- terminatedScopes.get(scopeGateName)) {
            let terminated = TerminatedScopeInfo(node.astKind)
            AddVisibleContextDecls(contextVariables, scopeGateName, terminated.variablesBeforeTerminator)
            terminatedScopes[scopeGateName] = terminated
        }
        if (node.astKind != ASTKind.RETURN_EXPR) {
            return
        }
        let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, node.scopeName) ?? return;
        let ctor = symbol.node.flatMap({ n => n as FuncDecl }) ?? return;
        if (!IsInstanceConstructor(ctor)) { return }
        if (let Some(_) <- FindCtorUninitVars(ctorUninitVars, ctor)) {
            return
        }
        let ctorVars = CtorUninitVars(ctor)
        if (let Some(typeDecl) <- ctor.outerDecl) {
            for (member in typeDecl.GetMemberDecls()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC) &&
                    !member.TestAttr(Attribute.INITIALIZED)) {
                    AddUniqueDecl(ctorVars.decls, member)
                }
            }
        }
        ctorUninitVars.add(ctorVars)
    }
}
