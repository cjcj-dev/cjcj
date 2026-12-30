package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::option.{CompileTarget, MockMode, OutputMode}

private let MAX_INLINE_NODE_NUMBER: Int64 = 32
private let MAX_AUTO_INLINE_NODE_NUMBER: Int64 = 48
private let MAX_AUTO_GENERIC_MONO_NODE_NUMBER: Int64 = 256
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

private func CanInlineFunctionReference(fd: FuncDecl, local: Bool, checked: HashMap<FuncDecl, Bool>): Bool {
    if (fd.TestAttr(Attribute.INTRINSIC)) { return true }
    if (IsExternalForeign(fd) || fd.TestAttr(Attribute.C) || (!local && !CanExportForInline(fd))) {
        return false
    }
    if (local && IsGlobalOrMember(fd) && IsInDeclWithAttribute(fd, Attribute.GENERIC) && !CanBeSrcExported(fd)) {
        // The consumer needs the source body to instantiate a new specialization.
        return CheckInlineFunction(fd, true, checked)
    }
    return true
}

private func CanInlinePropertyReference(pd: PropDecl, local: Bool, checked: HashMap<FuncDecl, Bool>): Bool {
    for (getter in pd.getters) {
        if (!CanInlineFunctionReference(getter, local, checked)) { return false }
    }
    for (setter in pd.setters) {
        if (!CanInlineFunctionReference(setter, local, checked)) { return false }
    }
    return true
}

private func CanCountedRefExprOrMemberExpr(expr: Expr, localPackage: Option<String>,
    checked: HashMap<FuncDecl, Bool>): Bool {
    // A generic argument can require export even if it does not appear in the reference's type.
    if (localPackage.isSome() && (let Some(reference) <- (expr as NameReferenceExpr)) &&
        (let Some(args) <- reference.GetInstantiationTypesOrNone())) {
        for (arg in args) {
            if (ContainsInternalType(arg, true)) { return false }
        }
    }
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
        } else if (target.astKind == ASTKind.FUNC_DECL && (let Some(fd) <- (target as FuncDecl))) {
            // Property reads and writes can already be lowered to calls to their accessors.
            if (let Some(pd) <- fd.propDecl) { return CanInlinePropertyReference(pd, local, checked) }
            return CanInlineFunctionReference(fd, local, checked)
        } else if (let Some(pd) <- (target as PropDecl)) {
            return CanInlinePropertyReference(pd, local, checked)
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

private func ContainsInternalType(ty: Option<Ty>, automatic: Bool): Bool {
    if (let Some(value) <- ty) {
        if (!Ty.IsTyCorrect(value)) {
            return true
        }
        if (let Some(decl) <- DeclOfTy(value)) {
            if (!decl.IsExportedDecl() && (!decl.TestAttr(Attribute.GENERIC) ||
                (automatic && decl.IsNominalDecl() && decl.TestAttr(Attribute.PRIVATE)))) {
                return true
            }
        }
        for (arg in value.typeArgs) {
            if (ContainsInternalType(arg, automatic)) {
                return true
            }
        }
        return false
    }
    return true
}

private func CountNodeNumber(expr: Expr, state: InlineDecision, localPackage: Option<String>,
    budget: Int64, checked: HashMap<FuncDecl, Bool>): VisitAction {
    if (state.nodeNum >= budget) {
        state.result = false
        return VisitAction.STOP_NOW
    }
    if (let Some(_) <- expr.desugarExpr) {
        return VisitAction.WALK_CHILDREN
    }
    if (ContainsInternalType(expr.GetTy(), localPackage.isSome())) {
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
        if (!CanCountedRefExprOrMemberExpr(expr, localPackage, checked)) {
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
    return CheckInlineFunction(fd, automatic, HashMap<FuncDecl, Bool>())
}

private func CheckInlineFunction(fd: FuncDecl, automatic: Bool, checked: HashMap<FuncDecl, Bool>): Bool {
    if (let Some(result) <- checked.get(fd)) { return result }
    // A back edge cannot establish that the entire dependency chain is exportable.
    checked[fd] = false
    let result = CheckInlineBody(fd, automatic, checked)
    checked[fd] = result
    return result
}

private func CheckInlineBody(fd: FuncDecl, automatic: Bool, checked: HashMap<FuncDecl, Bool>): Bool {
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
    if (fd.TestAttr(Attribute.MAIN_ENTRY) || fd.isMainInvoke || fd.isTestEntry) {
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
        let isPrivate = fd.TestAttr(Attribute.PRIVATE) ||
            (fd.propDecl.map({ p => p.TestAttr(Attribute.PRIVATE) }) ?? false)
        let budget = if (!automatic) {
            MAX_INLINE_NODE_NUMBER
        } else if (IsInDeclWithAttribute(fd, Attribute.GENERIC) && !isPrivate) {
            MAX_AUTO_GENERIC_MONO_NODE_NUMBER
        } else {
            MAX_AUTO_INLINE_NODE_NUMBER
        }
        let walker = Walker(body, localVisits: automatic, visitPre: { curNode: Node =>
            if (let Some(arg) <- (curNode as FuncArg)) {
                if (arg.TestAttr(Attribute.HAS_INITIAL)) {
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(expr) <- (curNode as Expr)) {
                return CountNodeNumber(expr, state, localPackage, budget, checked)
            } else if ((let Some(typeNode) <- (curNode as Type)) && (let Some(ty) <- typeNode.GetTy())) {
                if (ContainsInternalType(ty, automatic)) {
                    state.result = false
                    return VisitAction.STOP_NOW
                }
            }
            if (!automatic && curNode.astKind == ASTKind.FUNC_DECL && !curNode.TestAttr(Attribute.HAS_INITIAL)) {
                state.result = false
                return VisitAction.STOP_NOW
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
        if (state.result && IsInstanceConstructor(fd) && (let Some(outer) <- fd.outerDecl) &&
            (let Some(owner) <- (outer as InheritableDecl))) {
            for (member in owner.GetMemberDecls()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.IsStaticOrGlobal() &&
                    (let Some(field) <- (member as VarDecl)) &&
                    (let Some(initializer) <- field.initializer)) {
                    if (walker.WalkNode(initializer).isStopNow()) { break }
                }
            }
        }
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

// A client can retain an optimized .cjo when the shared library is rebuilt.
// Export the same candidate bodies and their transitive dependencies at every
// optimization level. The consumer still decides whether to inline them.
func UseAutomaticInlineExports(opts: OptionGlobalOptions): Bool {
    return opts.IsCHIROptimizationLevelOverO2() || opts.outputMode == OutputMode.SHARED_LIB ||
        (opts.outputMode == OutputMode.OBJ && opts.compileTarget == CompileTarget.SHARED_LIB)
}

public func CheckInlineFunctionsForPackages(pkgs: ArrayList<Package>, opts: OptionGlobalOptions): Unit {
    let importedInlineFunctions = RemoveImportedInlineFunctionDecls(pkgs)
    if (!opts.chirLLVM || opts.enableCompileTest || opts.enableHotReload || opts.mock == MockMode.ON) {
        return
    }
    for (pkg in pkgs) {
        if (!pkg.TestAttr(Attribute.IMPORTED) && !pkg.isMacroPackage) {
            CheckFuncDeclIsInline(pkg, automatic: UseAutomaticInlineExports(opts))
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
