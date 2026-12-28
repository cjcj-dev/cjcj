package cjcj::sema.Desugar

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.{ProfileRecorder, TaskQueue, TaskResult}

// Kind ordinals resolved once. `Node.astKindIndex` is a stored UInt8, so comparing it against
// these replaces the per-node `as` cast chains of the two whole-package walks below: every
// failed class cast walks the super-class chain, and most visited nodes fail all of them.
private let KIND_VAR_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.VAR_DECL))
private let KIND_PROP_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.PROP_DECL))
private let KIND_FUNC_PARAM: UInt8 = UInt8(ASTKindIndex(ASTKind.FUNC_PARAM))
private let KIND_MACRO_EXPAND_PARAM: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_PARAM))
private let KIND_FUNC_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.FUNC_DECL))
private let KIND_REF_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.REF_EXPR))
private let KIND_MEMBER_ACCESS: UInt8 = UInt8(ASTKindIndex(ASTKind.MEMBER_ACCESS))
private let KIND_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.TYPE))
private let KIND_INVALID_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.INVALID_TYPE))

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

// These are the reference edges outside the structural walk. Call nodes use the
// resolved callee, while their base expression is visited through the normal children.
private func UsedImportTarget(node: Node): Option<Decl> {
    return match (node.astKind) {
        case ASTKind.REF_EXPR => ((node as RefExpr) ?? return None).ref.target
        case ASTKind.MEMBER_ACCESS => ((node as MemberAccess) ?? return None).target
        case ASTKind.REF_TYPE => ((node as RefType) ?? return None).ref.target
        case ASTKind.QUALIFIED_TYPE => ((node as QualifiedType) ?? return None).target
        case ASTKind.MACRO_EXPAND_EXPR => ((node as MacroExpandExpr) ?? return None).invocation.target
        case ASTKind.CALL_EXPR =>
            let decl: Decl = ((node as CallExpr) ?? return None).resolvedFunction ?? return None
            Some(decl)
        case ASTKind.ARRAY_EXPR =>
            let decl: Decl = ((node as ArrayExpr) ?? return None).initFunc ?? return None
            Some(decl)
        case _ => None
    }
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
    let extendDecl = funcDecl.outerDecl.flatMap({ decl => decl as ExtendDecl })
    let exportedDecl: Decl = if (let Some(outer) <- extendDecl) {
        if (outer.TestAttr(Attribute.COMPILER_ADD)) { return }
        outer
    } else {
        if (!IsExternalForeign(funcDecl)) { return }
        funcDecl
    }
    funcDecl.linkage = Linkage.EXTERNAL
    if (let Some(propDecl) <- funcDecl.propDecl) {
        propDecl.linkage = Linkage.EXTERNAL
    }
    exportedDecl.EnableAttr(Attribute.FOR_TEST)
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
    // A recent slot holds either an edge-free type or an id already in visitedTys.
    // Only types that can reach another type or declaration enter the set.
    private let recentTys = Array<Int64>(USED_TY_MEMO_SIZE, repeat: Int64.Min)
    // One walker serves every MarkUsedNode call. The shared walkerId already is the visited set,
    // so a fresh Walker and closure per reached declaration only allocated.
    private var sharedWalker: Option<Walker> = None

    private let pending: Option<ArrayList<Node>>

    public init(typeManager: TypeManager, id!: UInt32 = GetNextWalkerID(),
        pending!: Option<ArrayList<Node>> = None) {
        this.typeManager = typeManager
        this.pending = pending
        walkerId = id
    }

    public func MarkTy(ty: Ty): Unit {
        let tyId = ty.objectId
        let slot = tyId & (USED_TY_MEMO_SIZE - 1)
        if (recentTys[slot] == tyId && tyId != Int64.Min) {
            return
        }
        if (!Ty.IsTyCorrect(ty)) { return }
        let count = ty.TypeArgCount()
        let hasDecl = match (ty.kind) {
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE | TypeKind.TYPE_STRUCT |
                TypeKind.TYPE_ENUM | TypeKind.TYPE => true
            case _ => false
        }
        if (count == 0 && !hasDecl) {
            recentTys[slot] = tyId
            return
        }
        if (!visitedTys.add(tyId)) { return }
        recentTys[slot] = tyId
        if (hasDecl && (let Some(decl) <- Ty.GetDeclOfTy(Some(ty)))) {
            MarkUsedNode(decl)
        }
        for (i in 0..count) {
            MarkTy(ty.TypeArgAt(i))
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

    private func CollectUsed(node: Node): VisitAction {
        if (let Some(ty) <- node.GetTy()) { MarkTy(ty) }
        if (node.IsDecl() && (let Some(decl) <- (node as Decl))) {
            return MarkUsedDecl(decl)
        }
        if ((node.astKindIndex == KIND_REF_EXPR || node.astKindIndex == KIND_MEMBER_ACCESS) &&
            (let Some(reference) <- (node as NameReferenceExpr))) {
            if (let Some(args) <- reference.GetInstantiationTypesOrNone()) {
                for (arg in args) { MarkTy(arg) }
            }
        }
        if (IsTypeKindIndex(node.astKindIndex) && (let Some(typeNode) <- (node as Type))) {
            let aliasTy = typeNode.aliasTy
            if (!Ty.IsInitialTy(aliasTy)) { MarkTy(aliasTy.getOrThrow()) }
        }
        if (let Some(target) <- UsedImportTarget(node)) {
            MarkUsedNode(target)
        }
        return VisitAction.WALK_CHILDREN
    }

    public func MarkFiles(files: ArrayList<File>, jobs: Int64): Unit {
        if (jobs <= 1 || files.size <= 1) {
            for (file in files) { MarkUsedNode(file) }
            return
        }
        let queue = TaskQueue(min(jobs, files.size))
        let results = ArrayList<TaskResult<ArrayList<Node>>>(files.size)
        for (file in files) {
            results.add(queue.AddTask<ArrayList<Node>>({ =>
                let edges = ArrayList<Node>()
                let scan = UsedImportMarker(typeManager, id: walkerId, pending: Some(edges))
                // Share the serial walker's stamp so a back edge into a
                // file already scanned does not traverse the file again.
                Walker(file, walkerId, visitPre: { node =>
                    if (node.IsDecl() && node.TestAttr(Attribute.IMPORTED)) {
                        // Defer the entire subtree, including the import guard.
                        node.visitedByWalkerID = 0u32
                        edges.add(node)
                        return VisitAction.SKIP_CHILDREN
                    }
                    scan.CollectUsed(node)
                }).Walk()
                edges
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) {
            for (edge in result.get()) { MarkUsedNode(edge) }
        }
    }

    public func MarkUsedNode(node: Node): Unit {
        // Cross-file edges may reach the same imported declaration. Only the
        // coordinator follows them, updates isUsedImports and queries extends.
        if (let Some(edges) <- pending) {
            edges.add(node)
            return
        }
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

private func MarkUsedPackageInFile(typeManager: TypeManager, pkg: Package, implicitUsedDecls: ArrayList<Decl>,
    jobs: Int64): Unit {
    let marker = UsedImportMarker(typeManager)
    for (decl in implicitUsedDecls) {
        marker.MarkUsedNode(decl)
    }
    for (entry in typeManager.builtinTyToExtendMap) {
        for (extendDecl in entry.extends) {
            marker.MarkUsedNode(extendDecl)
        }
    }
    marker.MarkFiles(pkg.files, jobs)
    for (decl in pkg.genericInstantiatedDecls) {
        marker.MarkUsedNode(decl)
    }
    if (let Some(catalog) <- pkg.monoCatalog) {
        for (targets in catalog.methodTargets.values()) {
            for (target in targets) { marker.MarkUsedNode(target) }
        }
        for (expr in catalog.mockReplacements.values()) { marker.MarkUsedNode(expr) }
        for (decl in catalog.usedSrcImportedDecls) { marker.MarkUsedNode(decl) }
        for (decl in pkg.srcImportedNonGenericDecls where decl.IsConst()) { marker.MarkUsedNode(decl) }
        for (item in catalog.items) {
            marker.MarkUsedNode(item.genericDecl)
            marker.MarkTy(item.instTy)
            for (i in 0..item.subst.entries.size) { marker.MarkTy(item.subst.entries.ValueAt(i)) }
        }
    }
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "EraseUnusedImports")) {
        let keep = { decl: Decl =>
            pkg.monoCatalog.map({ catalog =>
                decl.IsConst() || catalog.usedSrcImportedDecls.contains(decl)
            }) ?? decl.isUsedImports
        }
        CompactInPlace<Decl>(pkg.srcImportedNonGenericDecls, { decl =>
            if (keep(decl)) { return true }
            if (pkg.monoCatalog.isSome()) { decl.DisableAttr(Attribute.SRC_IMPORTED) }
            false
        })
        CompactInPlace<FuncDecl>(pkg.inlineFuncDecls, { decl => keep(decl) })
    }
}

private func DesugarAfterInstantiationCore(pkg: Package, exportForTest: Bool, enableCoverage: Bool,
    jobs: Int64): Unit {
    // Test exports also update enclosing declarations. Keep that path serial.
    if (!exportForTest && (let Some(parts) <- BuildDisjointPackagePartitions(pkg, jobs))) {
        let queue = TaskQueue(parts.size)
        let results = ArrayList<TaskResult<Unit>>(parts.size)
        for (part in parts) {
            results.add(queue.AddTask<Unit>({ => UpdateDeclAttributes(part, false) }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { result.get() }
    } else {
        UpdateDeclAttributes(pkg, exportForTest)
    }
    if (enableCoverage) {
        ClearLineInfoAfterSema(pkg)
    }
}

public func DesugarAfterInstantiation(typeManager: TypeManager, importedPkgs: ArrayList<PackageDecl>, pkg: Package,
    exportForTest!: Bool = false, enableCoverage!: Bool = false,
    implicitUsedDecls!: Option<ArrayList<Decl>> = None, jobs!: Int64 = 1): Unit {
    if (pkg.files.isEmpty()) {
        return
    }
    // These three passes run inside the "Generic Instantiation" stage timer but
    // outside GenericInstantiatePackage, so they need their own sub-timers.
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "PerformRecursiveTypesElimination")) {
        PerformRecursiveTypesElimination(importedPkgs, typeManager)
    }
    try (recorder = ProfileRecorder("DesugarAfterInstantiation", "UpdateDeclAttributes")) {
        DesugarAfterInstantiationCore(pkg, exportForTest, enableCoverage, jobs)
    }
    if (let Some(decls) <- implicitUsedDecls) {
        try (recorder = ProfileRecorder("DesugarAfterInstantiation", "MarkUsedPackageInFile")) {
            MarkUsedPackageInFile(typeManager, pkg, decls, jobs)
        }
    }
}
