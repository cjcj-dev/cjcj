package cjcj::sema.Desugar

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.ProfileRecorder

// Kind ordinals resolved once. `Node.astKindIndex` is a stored UInt8, so comparing it against
// these replaces the per-node `as` cast chains of the two whole-package walks below: every
// failed class cast walks the super-class chain, and most visited nodes fail all of them.
private let KIND_VAR_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.VAR_DECL))
private let KIND_PROP_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.PROP_DECL))
private let KIND_FUNC_PARAM: UInt8 = UInt8(ASTKindIndex(ASTKind.FUNC_PARAM))
private let KIND_MACRO_EXPAND_PARAM: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_PARAM))
private let KIND_FUNC_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.FUNC_DECL))
private let KIND_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.TYPE))
private let KIND_INVALID_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.INVALID_TYPE))
private let KIND_REF_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.REF_TYPE))
private let KIND_QUALIFIED_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.QUALIFIED_TYPE))
private let KIND_REF_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.REF_EXPR))
private let KIND_MEMBER_ACCESS: UInt8 = UInt8(ASTKindIndex(ASTKind.MEMBER_ACCESS))
private let KIND_CALL_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.CALL_EXPR))
private let KIND_ARRAY_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.ARRAY_EXPR))
private let KIND_MACRO_EXPAND_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_EXPR))

// True exactly for the kinds whose node is a `VarDecl`: VarDecl itself, PropDecl, FuncParam
// (ThisParam shares FUNC_PARAM) and MacroExpandParam. VarWithPatternDecl is a VarDeclAbstract only.
internal func IsVarDeclKindIndex(kind: UInt8): Bool {
    return kind == KIND_VAR_DECL || kind == KIND_FUNC_PARAM || kind == KIND_PROP_DECL ||
        kind == KIND_MACRO_EXPAND_PARAM
}

// True exactly for the kinds whose node is a `Type` (same TYPE..INVALID_TYPE range as IsTypeNode).
internal func IsTypeKindIndex(kind: UInt8): Bool {
    return kind >= KIND_TYPE && kind <= KIND_INVALID_TYPE
}

// The non-Decl kinds for which `Node.GetTarget` can answer anything but None. The Decl kinds it
// also knows (MacroExpandDecl, MacroExpandParam) never reach the target step of the used-import walk.
internal func IsReferenceTargetKindIndex(kind: UInt8): Bool {
    return kind == KIND_REF_EXPR || kind == KIND_MEMBER_ACCESS || kind == KIND_REF_TYPE ||
        kind == KIND_QUALIFIED_TYPE || kind == KIND_MACRO_EXPAND_EXPR
}

private func IsExtendMember(funcDecl: FuncDecl): Bool {
    if (let Some(outer) <- funcDecl.outerDecl) {
        if (let Some(_) <- (outer as ExtendDecl)) {
            return true
        }
    }
    return false
}

private func IsCompilerAddedExtendMember(funcDecl: FuncDecl): Bool {
    if (let Some(outer) <- funcDecl.outerDecl) {
        if (let Some(_) <- (outer as ExtendDecl)) {
            return outer.TestAttr(Attribute.COMPILER_ADD)
        }
    }
    return false
}

private func MarkForTest(funcDecl: FuncDecl): Unit {
    if (let Some(outer) <- funcDecl.outerDecl) {
        if (let Some(_) <- (outer as ExtendDecl)) {
            outer.EnableAttr(Attribute.FOR_TEST)
            return
        }
    }
    funcDecl.EnableAttr(Attribute.FOR_TEST)
}

private func MarkDefaultInitialized(node: Node): Unit {
    if (!IsVarDeclKindIndex(node.astKindIndex)) {
        return
    }
    if (let Some(varDecl) <- (node as VarDecl)) {
        if (let Some(_) <- varDecl.initializer) {
            varDecl.EnableAttr(Attribute.DEFAULT)
        }
    }
}

private func ExportFuncDeclForTest(funcDecl: FuncDecl): Unit {
    if (funcDecl.TestAttr(Attribute.PRIVATE)) {
        return
    }
    let isExtend = IsExtendMember(funcDecl)
    let isForeignFunc = funcDecl.TestAttr(Attribute.FOREIGN)
    if (!isExtend && !isForeignFunc) {
        return
    }
    if (isExtend && IsCompilerAddedExtendMember(funcDecl)) {
        return
    }
    funcDecl.linkage = Linkage.EXTERNAL
    if (let Some(propDecl) <- funcDecl.propDecl) {
        propDecl.linkage = Linkage.EXTERNAL
    }
    MarkForTest(funcDecl)
}

// The visitor runs once per node of the package, so it gates on the stored kind ordinal instead
// of casting every node, and the export-for-test branch is hoisted out of the per-node path.
private func UpdateDeclAttributes(pkg: Package, exportForTest: Bool): Unit {
    if (!exportForTest) {
        let plainWalker = Walker(pkg, visitPre: { node: Node =>
            MarkDefaultInitialized(node)
            VisitAction.WALK_CHILDREN
        })
        let _ = plainWalker.Walk()
        return
    }
    let walker = Walker(pkg, visitPre: { node: Node =>
        MarkDefaultInitialized(node)
        if (node.astKindIndex == KIND_FUNC_DECL) {
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                ExportFuncDeclForTest(funcDecl)
            }
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

private func ClearLineInfo(root: Node): Unit {
    let walker = Walker(root, visitPre: { node: Node =>
        node.begin.line = 0
        node.begin.column = 0
        node.begin.Mark(PositionStatus.IGNORE)
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

private func ClearLineInfoAfterSema(pkg: Package): Unit {
    for (decl in pkg.genericInstantiatedDecls) {
        ClearLineInfo(decl)
    }
}

// Slots of the direct-mapped "already marked" type memo in UsedImportMarker.
private let USED_TY_MEMO_SIZE: Int64 = 1024

private class UsedImportMarker {
    private let typeManager: TypeManager
    private let walkerId: UInt32
    private let visitedTys = HashSet<Int64>()
    // Front memo for visitedTys: a slot only ever holds an id that is already in the set, so a hit
    // answers "seen" without hashing. Nearly every node repeats one of a few recent types.
    private let recentTys = Array<Int64>(USED_TY_MEMO_SIZE, repeat: Int64.Min)
    // One walker serves every MarkUsedNode call. The shared walkerId already is the visited set,
    // so a fresh Walker and closure per reached declaration only allocated.
    private var sharedWalker: Option<Walker> = None

    public init(typeManager: TypeManager) {
        this.typeManager = typeManager
        walkerId = GetNextWalkerID()
    }

    private func MarkTy(ty: Option<Ty>): Unit {
        let value = ty ?? return ()
        let tyId = value.objectId
        let slot = tyId & (USED_TY_MEMO_SIZE - 1)
        if (recentTys[slot] == tyId && tyId != Int64.Min) {
            return
        }
        if (!Ty.IsTyCorrect(value) || !visitedTys.add(tyId)) {
            return
        }
        recentTys[slot] = tyId
        if (let Some(decl) <- Ty.GetDeclOfTy(Some(value))) {
            MarkUsedNode(decl)
        }
        for (i in 0..value.TypeArgCount()) {
            MarkTy(Some(value.TypeArgAt(i)))
        }
    }

    private func MarkUsedDecl(decl: Decl): VisitAction {
        if (decl.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            if (let Some(genericDecl) <- decl.genericDecl) {
                if (genericDecl.TestAttr(Attribute.IMPORTED)) {
                    MarkUsedNode(genericDecl)
                }
            }
        }
        if (!decl.TestAttr(Attribute.IMPORTED)) {
            return VisitAction.WALK_CHILDREN
        }
        if (decl.isUsedImports) {
            return VisitAction.SKIP_CHILDREN
        }
        decl.isUsedImports = true
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(propDecl) <- funcDecl.propDecl) {
                propDecl.isUsedImports = true
            }
        }
        if (let Some(outerDecl) <- decl.outerDecl) {
            MarkUsedNode(outerDecl)
        }
        if (!decl.IsNominalDecl()) {
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(declTy) <- decl.GetTy()) {
            for (extendDecl in typeManager.GetAllExtendsByTy(declTy)) {
                if (!SameDecl(extendDecl, decl) && extendDecl.TestAttr(Attribute.IMPORTED)) {
                    MarkUsedNode(extendDecl)
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    // Same steps in the same order as the cast-chain form it replaces (type, then alias type or
    // declaration or array init function, then reference target with the resolved callee winning),
    // dispatched on the kind ordinal so a node pays only for the casts its kind can satisfy.
    private func CollectUsed(node: Node): VisitAction {
        MarkTy(node.GetTy())
        let kind = node.astKindIndex
        if (node.IsDecl()) {
            if (let Some(decl) <- (node as Decl)) {
                return MarkUsedDecl(decl)
            }
        } else if (IsTypeKindIndex(kind)) {
            if (let Some(typeNode) <- (node as Type)) {
                if (!Ty.IsInitialTy(typeNode.aliasTy)) {
                    MarkTy(typeNode.aliasTy)
                }
            }
        } else if (kind == KIND_ARRAY_EXPR) {
            if (let Some(arrayExpr) <- (node as ArrayExpr)) {
                if (let Some(initFunc) <- arrayExpr.initFunc) {
                    MarkUsedNode(initFunc)
                }
            }
        }

        var target: Option<Decl> = None
        if (IsReferenceTargetKindIndex(kind)) {
            target = node.GetTarget()
        } else if (kind == KIND_CALL_EXPR) {
            if (let Some(callExpr) <- (node as CallExpr)) {
                if (let Some(resolved) <- callExpr.resolvedFunction) {
                    target = resolved
                }
            }
        }
        if (let Some(targetDecl) <- target) {
            MarkUsedNode(targetDecl)
        }
        return VisitAction.WALK_CHILDREN
    }

    public func MarkUsedNode(node: Node): Unit {
        if (node.visitedByWalkerID == walkerId) {
            return
        }
        if (let Some(existing) <- sharedWalker) {
            let _ = existing.WalkNode(node)
            return
        }
        let created = Walker(node, walkerId, visitPre: { current: Node =>
            CollectUsed(current)
        })
        sharedWalker = Some(created)
        let _ = created.WalkNode(node)
    }
}

// Order-preserving single-pass compaction: kept elements slide down once and the
// tail is truncated in one call, instead of one O(n) `remove(at:)` shift per
// dropped element (quadratic when most source-imported decls are unused).
internal func CompactInPlace<T>(values: ArrayList<T>, keep: (T) -> Bool): Unit {
    var next = 0
    for (i in 0..values.size) {
        let value = values[i]
        if (keep(value)) {
            if (next != i) { values[next] = value }
            next++
        }
    }
    if (next < values.size) { values.remove(next..values.size) }
}

private func MarkUsedPackageInFile(typeManager: TypeManager, pkg: Package, implicitUsedDecls: ArrayList<Decl>): Unit {
    let marker = UsedImportMarker(typeManager)
    for (decl in implicitUsedDecls) {
        marker.MarkUsedNode(decl)
    }
    for (entry in typeManager.builtinTyToExtendMap) {
        for (extendDecl in entry.extends) {
            marker.MarkUsedNode(extendDecl)
        }
    }
    for (file in pkg.files) {
        marker.MarkUsedNode(file)
    }
    for (decl in pkg.genericInstantiatedDecls) {
        marker.MarkUsedNode(decl)
    }
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "EraseUnusedImports")) {
        CompactInPlace<Decl>(pkg.srcImportedNonGenericDecls, { decl: Decl => decl.isUsedImports })
        CompactInPlace<FuncDecl>(pkg.inlineFuncDecls, { funcDecl: FuncDecl => funcDecl.isUsedImports })
    }
}

private func DesugarAfterInstantiationCore(pkg: Package, exportForTest: Bool, enableCoverage: Bool): Unit {
    UpdateDeclAttributes(pkg, exportForTest)
    if (enableCoverage) {
        ClearLineInfoAfterSema(pkg)
    }
}

public func DesugarAfterInstantiation(typeManager: TypeManager, importedPkgs: ArrayList<PackageDecl>, pkg: Package,
    exportForTest!: Bool = false, enableCoverage!: Bool = false,
    implicitUsedDecls!: Option<ArrayList<Decl>> = None): Unit {
    if (pkg.files.isEmpty()) {
        return
    }
    // These three passes run inside the "Generic Instantiation" stage timer but
    // outside GenericInstantiatePackage, so they need their own sub-timers.
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "PerformRecursiveTypesElimination")) {
        PerformRecursiveTypesElimination(importedPkgs, typeManager)
    }
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "UpdateDeclAttributes")) {
        DesugarAfterInstantiationCore(pkg, exportForTest, enableCoverage)
    }
    if (let Some(decls) <- implicitUsedDecls) {
        try (recorder = ProfileRecorder("DesugarAfterInstantiation", "MarkUsedPackageInFile")) {
            MarkUsedPackageInFile(typeManager, pkg, decls)
        }
    }
}
