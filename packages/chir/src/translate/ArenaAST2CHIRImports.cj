package cjcj::chir.translate

import cjcj::ast.{IsInstanceConstructor, MonoItem, NameReferenceExpr}
import cjcj::ast.{ClassTy, FuncTy, InheritableDecl, IntersectionTy, TypeAliasTy, UnionTy}
import cjcj::sema.OverrideFunctionResolver
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.Node as AstNode
import cjcj::ast.Ty as AstTy
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker

extend ArenaAST2CHIR {
    protected func IsSrcCodeImportedGlobalDecl(decl: AstDecl): Bool {
        return IsSrcImportedDecl(decl) && !IsLocalVarDecl(decl)
    }

    func IsSymbolImportedDecl(decl: AstDecl): Bool {
        return decl.TestAttr(AstAttribute.IMPORTED) && !IsSrcImportedDecl(decl)
    }

    private func IsIndirectImport(decl: AstDecl): Bool {
        return !decl.fullPackageName.isEmpty() && !inlinePackages.contains(decl.fullPackageName)
    }

    private func IsInlineTypeAvailable(ty: AstTy, visited: HashSet<Int64>): Bool {
        if (!visited.add(ty.objectId)) { return true }
        if (let Some(unionTy) <- (ty as UnionTy)) {
            for (part in unionTy.tys where !IsInlineTypeAvailable(part, visited)) { return false }
        }
        if (let Some(intersection) <- (ty as IntersectionTy)) {
            for (part in intersection.tys where !IsInlineTypeAvailable(part, visited)) { return false }
        }
        for (i in 0..ty.TypeArgCount()) {
            if (!IsInlineTypeAvailable(ty.TypeArgAt(i), visited)) { return false }
        }
        if (let Some(alias) <- (ty as TypeAliasTy) && (let Some(aliasDecl) <- alias.declPtr) &&
            (let Some(underlying) <- (aliasDecl.typeNode?.GetTy() ?? None)) &&
            !IsInlineTypeAvailable(underlying, visited)) { return false }
        let decl = AstTy.GetDeclPtrOfTy(ty) ?? return true
        // This package emits its own TypeInfo, whatever its fields and ancestors use.
        if (!currentPackageName.isEmpty() && decl.fullPackageName == currentPackageName) { return true }
        if (IsIndirectImport(decl)) { return false }
        if (ty.TypeArgCount() == 0) { return true }

        // Generic TypeInfo includes inherited fields even across non-generic bases.
        if (!AreInlineFieldsAvailable(decl, visited)) { return false }
        if (let Some(cls) <- (ty as ClassTy)) {
            let ancestors = HashSet<Int64>()
            var cur = cls.GetSuperClassTy()
            while (let Some(parent) <- cur) {
                if (!ancestors.add(parent.objectId)) { break }
                if (!IsInlineTypeAvailable(parent, visited)) { return false }
                if (let Some(base) <- AstTy.GetDeclPtrOfTy(parent) &&
                    !AreInlineFieldsAvailable(base, visited)) { return false }
                cur = parent.GetSuperClassTy()
            }
        }
        if (let Some(enumDecl) <- (decl as AstEnumDecl)) {
            for (ctor in enumDecl.constructors) {
                if (let Some(sig) <- ctor.GetTy().flatMap({ t => t as FuncTy })) {
                    for (payload in sig.paramTys where !IsInlineTypeAvailable(payload, visited)) { return false }
                }
            }
        }
        return true
    }

    private func AreInlineFieldsAvailable(decl: AstDecl, visited: HashSet<Int64>): Bool {
        for (member in decl.GetMemberDecls()) {
            if (let Some(field) <- (member as AstVarDecl) && !field.TestAttr(AstAttribute.STATIC) &&
                (let Some(fieldTy) <- field.GetTy()) && !IsInlineTypeAvailable(fieldTy, visited)) { return false }
        }
        return true
    }

    private func AreInlineSupertypesAvailable(owner: InheritableDecl, visited: HashSet<Int64>,
        seen: HashSet<Int64>): Bool {
        if (!seen.add(owner.objectId)) { return true }
        // Check each instantiated superclass and interface before following its declaration.
        for (node in owner.inheritedTypes) {
            let ty = node.GetTy() ?? continue
            if (!IsInlineTypeAvailable(ty, visited)) { return false }
            if (let Some(parent) <- AstTy.GetInheritableDeclPtrOfTy(ty) &&
                !AreInlineSupertypesAvailable(parent, visited, seen)) { return false }
        }
        return true
    }

    private func IsInlineOwnerAvailable(decl: AstDecl, visited: HashSet<Int64>): Bool {
        if (IsIndirectImport(decl)) { return false }
        let owner = decl.outerDecl ?? return true
        if (IsIndirectImport(owner)) { return false }
        if (let Some(ext) <- (owner as AstExtendDecl) && (let Some(base) <- ext.extendedType) &&
            (let Some(ty) <- base.GetTy()) && !IsInlineTypeAvailable(ty, visited)) { return false }
        return true
    }

    private func IsInlineTargetAvailable(target: AstDecl, visited: HashSet<Int64>): Bool {
        if (!IsInlineOwnerAvailable(target, visited)) { return false }
        let fn = (target as AstFuncDecl) ?? return true
        if (!TranslatorAST.FuncDeclIsOpen(fn) && !fn.TestAttr(AstAttribute.OVERRIDE)) { return true }
        // Dispatch uses the introducing type, which can live outside the override's package.
        if (let Some(owner) <- fn.outerDecl.flatMap({ d => d as InheritableDecl }) &&
            !AreInlineSupertypesAvailable(owner, visited, HashSet<Int64>())) { return false }
        if (let Some(manager) <- monoTypeManager && (let Some(owner) <- fn.outerDecl) &&
            (let Some(base) <- owner.GetTy())) {
            let seed = fn.genericDecl.flatMap({ d => d as AstFuncDecl }) ?? fn
            for (root in OverrideFunctionResolver(manager).GetTopOverriddenFuncs(base, seed)) {
                if (!IsInlineOwnerAvailable(root, visited)) { return false }
            }
        } else if (let Some(resolve) <- overrideSrcFuncResolver && (let Some(root) <- resolve(fn))) {
            return IsInlineOwnerAvailable(root, visited)
        }
        return true
    }

    // A template can satisfy the link boundary while its type arguments do not: lowering
    // Array<Item> here references Item's TypeInfo even if only the provider imports Item.
    func CanImportMonoItem(item: MonoItem, decl: AstFuncDecl): Bool {
        if (!CanImportInlineBody(decl)) { return false }
        let visited = HashSet<Int64>()
        var current = Some(item)
        while (let Some(instance) <- current) {
            if (!IsInlineTypeAvailable(instance.instTy, visited)) { return false }
            for (i in 0..instance.subst.entries.size) {
                if (!IsInlineTypeAvailable(instance.subst.entries.ValueAt(i), visited)) { return false }
            }
            current = instance.ownerMono
        }
        return true
    }

    private func CanImportInlineBody(fn: AstFuncDecl): Bool {
        if (let Some(allowed) <- inlineBodyCache.get(fn.objectId)) { return allowed }
        // Cache only the root result. A recursive callee can reach unchecked dependencies through its caller.
        let allowed = CheckInlineDependencies(fn, HashSet<Int64>())
        inlineBodyCache[fn.objectId] = allowed
        return allowed
    }

    private func CheckInlineDependencies(fn: AstFuncDecl, visitedDecls: HashSet<Int64>): Bool {
        if (!visitedDecls.add(fn.objectId)) { return true }
        if (!inlinePackages.contains(fn.fullPackageName)) { return false }
        let body = fn.funcBody ?? return false
        if (let None <- body.body) { return false }
        let visited = HashSet<Int64>()
        if (!IsInlineTargetAvailable(fn, visited)) { return false }
        let walker = AstWalker(body, localVisits: true, visitPre: { node: AstNode =>
            if (let Some(target) <- node.GetTarget() && !IsInlineTargetAvailable(target, visited)) {
                return AstVisitAction.STOP_NOW
            }
            if (let Some(call) <- (node as AstCallExpr) && (let Some(callee) <- call.resolvedFunction)) {
                if (!IsInlineTargetAvailable(callee, visited)) { return AstVisitAction.STOP_NOW }
                // Const wrappers must also be evaluation-only when a callee needs a temporary instance.
                if (fn.IsConst() && callee.IsConst() && callee.TestAttr(AstAttribute.IMPORTED) &&
                    !(inlineBodyCache.get(callee.objectId) ?? CheckInlineDependencies(callee, visitedDecls))) {
                    return AstVisitAction.STOP_NOW
                }
            }
            if (let Some(ty) <- node.GetTy() && !IsInlineTypeAvailable(ty, visited)) { return AstVisitAction.STOP_NOW }
            if (let Some(ref) <- (node as NameReferenceExpr) && let Some(args) <- ref.GetInstantiationTypesOrNone()) {
                for (arg in args) {
                    if (!IsInlineTypeAvailable(arg, visited)) { return AstVisitAction.STOP_NOW }
                }
            }
            AstVisitAction.WALK_CHILDREN
        })
        if (walker.Walk().isStopNow()) { return false }
        // Constructor lowering inserts field initializers and conversions to the declared types.
        if (IsInstanceConstructor(fn) && (let Some(owner) <- fn.outerDecl)) {
            for (member in owner.GetMemberDecls()) {
                if (let Some(field) <- (member as AstVarDecl) && !field.TestAttr(AstAttribute.STATIC) &&
                    (let Some(_) <- field.initializer) && walker.WalkNode(field).isStopNow()) { return false }
            }
        }
        return true
    }

    // Const evaluation needs the body even when runtime callers must use the provider's symbol.
    protected func NeedsImportedFunctionBody(decl: AstDecl): Bool {
        return (decl.TestAttr(AstAttribute.IMPORTED) && decl.IsConst()) || IsSrcCodeImportedGlobalDecl(decl)
    }

    private func IsSrcImportedDecl(decl: AstDecl): Bool {
        if (!decl.TestAttr(AstAttribute.IMPORTED)) {
            return false
        }
        if (let Some(fn) <- (decl as AstFuncDecl)) {
            // Properties, generic owners and default parameters can bring in signatures
            // whose bodies Sema never visited. Only marked imports have their body
            // dependencies collected and mangled. Const evaluation still needs source.
            return (decl.IsConst() || (chirOptOverO2 && fn.isUsedImports && (fn.isFrozen || fn.isInline))) &&
                !fn.TestAttr(AstAttribute.ABSTRACT) && CanImportInlineBody(fn)
        }
        if (decl.IsConst()) { return true }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                if (let Some(outer) <- varDecl.outerDecl) {
                    if (outer.IsNominalDecl()) {
                        for (member in outer.GetMemberDecls()) {
                            if (member.TestAttr(AstAttribute.CONSTRUCTOR) && member.TestAttr(AstAttribute.STATIC) &&
                                IsSrcCodeImportedGlobalDecl(member)) {
                                return true
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    private func IsLocalVarDecl(decl: AstDecl): Bool {
        return decl.astKind == ASTKind.VAR_DECL && !decl.TestAttr(AstAttribute.STATIC) &&
            !decl.TestAttr(AstAttribute.GLOBAL)
    }
}
