package cjcj::sema.GenericInstantiation

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.Desugar.AfterTypeCheck.IsNeedRuntimeCheck
import cjcj::sema.Test.TestManager as RealTestManager
import cjcj::utils.{BOX_DECL_PREFIX, CJC_ASSERT, GetRootPackageName, InternalError, ProfileRecorder, TaskQueue, TaskResult}

// Mirrors ASTTypeValidator's exact node checks while collecting NEED_AUTO_BOX
// nodes in a single pass with zero per-desugarExpr Walker allocations.
private func isValidatorIgnoredTargetNode(node: Node): Bool {
    if (IsTypeNode(node)) { return true }
    return match (node.astKind) {
        case ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR | ASTKind.MACRO_EXPAND_PARAM => true
        case _ => false
    }
}

private func isValidatorIgnoreKind(kind: ASTKind): Bool {
    return match (kind) {
        case ASTKind.GENERIC_PARAM_DECL | ASTKind.GENERIC_CONSTRAINT |
            ASTKind.PRIMARY_CTOR_DECL | ASTKind.TYPE_ALIAS_DECL |
            ASTKind.BUILTIN_DECL | ASTKind.MODIFIER | ASTKind.ANNOTATION |
            ASTKind.PACKAGE_SPEC | ASTKind.IMPORT_SPEC | ASTKind.FEATURES_DIRECTIVE |
            ASTKind.WILDCARD_PATTERN | ASTKind.GENERIC |
            ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR |
            ASTKind.MACRO_EXPAND_PARAM => true
        case _ => false
    }
}

private func isValidatorNoneTyKind(kind: ASTKind): Bool {
    return match (kind) {
        case ASTKind.PACKAGE | ASTKind.FILE | ASTKind.PRIMARY_CTOR_DECL |
            ASTKind.MACRO_DECL | ASTKind.MAIN_DECL |
            ASTKind.CLASS_BODY | ASTKind.INTERFACE_BODY |
            ASTKind.STRUCT_BODY | ASTKind.DUMMY_BODY |
            ASTKind.RETURN_EXPR | ASTKind.LET_PATTERN_DESTRUCTOR |
            ASTKind.FUNC_PARAM_LIST => true
        case _ => false
    }
}

private func hasUnresolvedValidatorTypeVars(ty: Option<Ty>): Bool {
    if (let Some(value) <- ty) {
        return value.HasIdealTy() || value.HasQuestTy()
    }
    return true
}

private func isValidatorNodeValid(node: Node): Bool {
    if (let Some(target) <- node.GetTarget()) {
        if (!isValidatorIgnoredTargetNode(node) && !isValidatorIgnoreKind(target.astKind) &&
            !Ty.IsTyCorrect(target.GetTy())) {
            return false
        }
    }
    if (!Ty.IsTyCorrect(node.GetTy()) || hasUnresolvedValidatorTypeVars(node.GetTy())) {
        return false
    }
    if (let Some(body) <- (node as FuncBody)) {
        var parent: Option<Decl> = None
        if (let Some(classLike) <- body.parentClassLike) {
            parent = classLike
        } else if (let Some(structDecl) <- body.parentStruct) {
            parent = structDecl
        } else if (let Some(enumDecl) <- body.parentEnum) {
            parent = enumDecl
        }
        if (let Some(parentDecl) <- parent) {
            if (!Ty.IsTyCorrect(parentDecl.GetTy())) {
                return false
            }
        }
    }
    return true
}

internal func ValidateAndCollectBoxNodes(pkg: Package): (Bool, ArrayList<Node>) {
    let marked = ArrayList<Node>()
    let failed = [false]
    let pruneDepth = [0]
    // Bit 0: run isValidatorNodeValid in post; Bit 1: reset pruneDepth to 0 in post.
    let checkStack = ArrayList<UInt8>()
    let walkerID = GetNextWalkerID()
    let walkerBox = Box<Option<Walker>>(None)
    let walker = Walker(pkg, walkerID, visitPre: { node: Node =>
        if (node.TestAttr(Attribute.NEED_AUTO_BOX)) { marked.add(node) }
        if (failed[0]) { return VisitAction.WALK_CHILDREN }
        if (pruneDepth[0] > 0) {
            pruneDepth[0]++
            return VisitAction.WALK_CHILDREN
        }
        var skipChildren = false
        var needCheck = true
        if (node.TestAttr(Attribute.GENERIC) || isValidatorIgnoreKind(node.astKind) ||
            (node.astKind != ASTKind.PACKAGE && node.TestAttr(Attribute.INCRE_COMPILE)) ||
            node.TestAttr(Attribute.FROM_COMMON_PART) ||
            (node.TestAttr(Attribute.COMMON) && node.TestAttr(Attribute.IMPORTED)) ||
            (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
            skipChildren = true
        } else if (isValidatorNoneTyKind(node.astKind)) {
            needCheck = false
        } else if (IsTypeNode(node)) {
            if ((let Some(ty) <- node.GetTy()) && ty.IsGeneric()) {
                skipChildren = true
            }
        } else if ((let Some(target) <- node.GetTarget()) && target.astKind == ASTKind.PACKAGE_DECL) {
            skipChildren = true
        }
        if ((let Some(expr) <- (node as Expr)) && (let Some(desugar) <- expr.desugarExpr)) {
            let _ = walkerBox.value.getOrThrow().WalkNode(desugar)
            if (failed[0]) { return VisitAction.WALK_CHILDREN }
            skipChildren = true
        }
        if (skipChildren) {
            needCheck = false
        }
        let pruneThisSubtree = skipChildren || IsTypeNode(node)
        let state: UInt8 = (if (needCheck) { 1u8 } else { 0u8 }) | (if (pruneThisSubtree) { 2u8 } else { 0u8 })
        checkStack.add(state)
        if (pruneThisSubtree) { pruneDepth[0] = 1 }
        VisitAction.WALK_CHILDREN
    }, visitPost: { node: Node =>
        if (failed[0]) { return VisitAction.WALK_CHILDREN }
        if (pruneDepth[0] > 1) {
            pruneDepth[0]--
            return VisitAction.WALK_CHILDREN
        }
        let state = checkStack[checkStack.size - 1]
        checkStack.remove(at: checkStack.size - 1)
        if (state >= 2u8) { pruneDepth[0] = 0 }
        if ((state & 1u8) != 0u8 && !isValidatorNodeValid(node)) {
            failed[0] = true
        }
        VisitAction.WALK_CHILDREN
    })
    walkerBox.value = walker
    let _ = walker.Walk()
    return (!failed[0], marked)
}

internal func BuildValidateBoxPartitions(pkg: Package, jobs: Int64): Option<ArrayList<Package>> {
    if (jobs <= 1) { return None }
    let byFile = HashMap<Int64, Int64>()
    let partitions = ArrayList<Package>()
    let getOrCreatePartition = { idx: Int64 =>
        while (partitions.size <= idx) {
            let part = Package()
            part.begin = pkg.begin
            part.end = pkg.end
            part.CloneAttrs(pkg)
            partitions.add(part)
        }
        partitions[idx]
    }
    let partitionIndexForFile = { file: File =>
        if (let Some(idx) <- byFile.get(file.objectId)) { return idx }
        let idx = byFile.size % jobs
        let _ = getOrCreatePartition(idx)
        byFile[file.objectId] = idx
        idx
    }
    let sharedRootPartition = HashMap<Int64, Int64>()
    for (file in pkg.files) {
        let idx = partitionIndexForFile(file)
        partitions[idx].files.add(file)
        for (decl in file.decls) {
            sharedRootPartition[decl.objectId] = idx
        }
    }
    for (decl in pkg.srcImportedNonGenericDecls) {
        let file = decl.curFile ?? return None
        let idx = partitionIndexForFile(file)
        partitions[idx].srcImportedNonGenericDecls.add(decl)
        sharedRootPartition[decl.objectId] = idx
    }
    // Instantiated clones all carry curFile = pkg.files[0] (PerformUpdateAttrDuringClone),
    // yet each clone owns a disjoint AST. Spread them evenly across all jobs partitions
    // instead of routing 100% of them to Partition 0.
    let seenInst = HashSet<Int64>()
    var nextInstIdx = byFile.size
    for (decl in pkg.genericInstantiatedDecls) {
        if (!seenInst.add(decl.objectId)) { continue }
        if (let Some(sharedIdx) <- sharedRootPartition.get(decl.objectId)) {
            partitions[sharedIdx].genericInstantiatedDecls.add(decl)
        } else {
            let idx = nextInstIdx % jobs
            getOrCreatePartition(idx).genericInstantiatedDecls.add(decl)
            nextInstIdx++
        }
    }
    if (partitions.size <= 1) { return None }
    return Some(partitions)
}

// C++ src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp:91-97.
internal func ValidateAndUnsetBoxStatus(pkg: Package, jobs: Int64, validate: () -> Unit,
    validatePartition!: Option<(Package) -> Bool> = None,
    validatePartitionFused!: Option<(Package) -> (Bool, ArrayList<Node>)> = None): Unit {
    try (recorder = ProfileRecorder("GenericInstantiatePackage", "ValidateUsedNodesAndUnsetBoxStatus")) {
        if (let Some(fusedCheck) <- validatePartitionFused) {
            if (jobs > 1 && ValidateBoxPartitionsFused(pkg, jobs, fusedCheck, validate)) {
                return
            }
            let (valid, marked) = fusedCheck(pkg)
            if (!valid) { validate() }
            pkg.DisableAttr(Attribute.NEED_AUTO_BOX)
            for (node in marked) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
            return
        }
        if ((let Some(check) <- validatePartition) && jobs > 1 && ValidateBoxPartitions(pkg, jobs, check, validate)) {
            return
        }
        validate()
        Walker(pkg, visitPre: { node: Node =>
            if (node.TestAttr(Attribute.NEED_AUTO_BOX)) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func ValidateBoxPartitionsFused(pkg: Package, jobs: Int64, check: (Package) -> (Bool, ArrayList<Node>),
    replayDiagnostics: () -> Unit): Bool {
    let partitions = BuildValidateBoxPartitions(pkg, jobs) ?? return false
    let queue = TaskQueue(partitions.size)
    let results = ArrayList<TaskResult<(Bool, ArrayList<Node>)>>(partitions.size)
    for (part in partitions) {
        results.add(queue.AddTask<(Bool, ArrayList<Node>)>({ => check(part) }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    var valid = true
    let markedByPartition = ArrayList<ArrayList<Node>>(partitions.size)
    for (result in results) {
        let (ok, marked) = result.get()
        valid = valid && ok
        markedByPartition.add(marked)
    }
    // Replay with the original package root, visit order, and diagnostic
    // ranges. Successful partitions never publish speculative diagnostics.
    if (!valid) { replayDiagnostics() }
    pkg.DisableAttr(Attribute.NEED_AUTO_BOX)
    for (marked in markedByPartition) {
        for (node in marked) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
    }
    return true
}

private func ValidateBoxPartitions(pkg: Package, jobs: Int64, check: (Package) -> Bool,
    replayDiagnostics: () -> Unit): Bool {
    let partitions = BuildValidateBoxPartitions(pkg, jobs) ?? return false

    let queue = TaskQueue(partitions.size)
    let results = ArrayList<TaskResult<(Bool, ArrayList<Node>)>>(partitions.size)
    for (part in partitions) {
        results.add(queue.AddTask<(Bool, ArrayList<Node>)>({ =>
            let valid = check(part)
            // The validator prunes generics and stops on an invalid node. Box
            // cleanup still covers the whole syntax, even in those subtrees.
            let marked = ArrayList<Node>()
            Walker(part, visitPre: { node: Node =>
                if (node.TestAttr(Attribute.NEED_AUTO_BOX)) { marked.add(node) }
                VisitAction.WALK_CHILDREN
            }).Walk()
            (valid, marked)
        }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    var valid = true
    let markedByPartition = ArrayList<ArrayList<Node>>()
    for (result in results) {
        let (ok, marked) = result.get()
        valid = valid && ok
        markedByPartition.add(marked)
    }
    // Replay with the original package root, visit order, and diagnostic
    // ranges. Successful partitions never publish speculative diagnostics.
    if (!valid) { replayDiagnostics() }
    pkg.DisableAttr(Attribute.NEED_AUTO_BOX)
    for (marked in markedByPartition) {
        for (node in marked) { node.DisableAttr(Attribute.NEED_AUTO_BOX) }
    }
    return true
}

private class GenericInstantiationRecord {
    public var genericDecl: Decl
    public var instantiatedDecl: Decl
    public var subst: TypeSubst

    public init(genericDecl: Decl, instantiatedDecl: Decl, subst: TypeSubst) {
        this.genericDecl = genericDecl
        this.instantiatedDecl = instantiatedDecl
        this.subst = subst
    }
}

private func compactDecls<T>(values: ArrayList<T>, keep: (T) -> Bool): Unit where T <: Decl {
    var next = 0
    for (i in 0..values.size) {
        let decl = values[i]
        if (keep(decl)) {
            if (next != i) { values[next] = decl }
            next++
        }
    }
    if (next < values.size) { values.remove(next..values.size) }
}

private func addDeclUnique(values: ArrayList<Decl>, seen: HashSet<Int64>, candidate: Decl): Unit {
    if (seen.add(candidate.objectId)) {
        values.add(candidate)
    }
}

private func sameSubst(lhs: TypeSubst, rhs: TypeSubst): Bool {
    if (lhs.entries.size != rhs.entries.size) {
        return false
    }
    var mapIdx: Int64 = 0
    while (mapIdx < lhs.entries.size) {
        let tyVar = lhs.entries.KeyAt(mapIdx)
        let ty = lhs.entries.ValueAt(mapIdx)
        if (let Some(value) <- rhs.Get(tyVar.value)) {
            if (!SameTy(ty, value)) {
                return false
            }
        } else {
            return false
        }
        mapIdx++
    }
    return true
}

private func copyTypeArgs(ty: Option<Ty>): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    if (let Some(value) <- ty) {
        for (arg in value.typeArgs) {
            out.add(arg)
        }
    }
    return out
}

private func getGenericParamTys(decl: Decl): ArrayList<GenericsTy> {
    let out = ArrayList<GenericsTy>()
    if (let Some(generic) <- decl.GetGeneric()) {
        for (param in generic.typeParameters) {
            if (let Some(paramTy) <- param.GetTy()) {
                if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                    out.add(genericTy)
                }
            }
        }
    }
    return out
}

private func typeMappingFromArgs(genericParams: ArrayList<GenericsTy>, typeArgs: ArrayList<Ty>): TypeSubst {
    let out = TypeSubst()
    if (genericParams.size != typeArgs.size) {
        return out
    }
    for (idx in 0..genericParams.size) {
        out.Put(genericParams[idx], typeArgs[idx])
    }
    return out
}

private func buildTypeMappingFromDecl(genericDecl: Decl, instantiatedDecl: Decl): TypeSubst {
    let byTy = GenerateTypeMappingByTy(GetDeclTy(genericDecl), GetDeclTy(instantiatedDecl))
    if (!byTy.IsEmpty()) {
        return byTy
    }
    let genericParams = getGenericParamTys(genericDecl)
    let instantiatedArgs = GetDeclTypeParams(instantiatedDecl)
    if (!instantiatedArgs.isEmpty()) {
        return typeMappingFromArgs(genericParams, instantiatedArgs)
    }
    return typeMappingFromArgs(genericParams, copyTypeArgs(instantiatedDecl.GetTy()))
}

private func markNoReflectInfo(decl: Decl): Unit {
    decl.EnableAttr(Attribute.NO_REFLECT_INFO)
    for (member in decl.GetMemberDecls()) {
        member.EnableAttr(Attribute.NO_REFLECT_INFO)
        if (let Some(propDecl) <- (member as PropDecl)) {
            for (getter in propDecl.getters) {
                getter.EnableAttr(Attribute.NO_REFLECT_INFO)
            }
            for (setter in propDecl.setters) {
                setter.EnableAttr(Attribute.NO_REFLECT_INFO)
            }
        }
    }
}

// C++: Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp:496-535.
// `moduleName` is GetRootPackageName(pkg.fullPackageName), computed once per clone root by
// the caller: this visitor runs for every cloned node, and GetRootPackageName copies the
// whole package name (toArray) on each call.
private func PerformUpdateAttrDuringClone(genericNode: Node, clonedNode: Node, pkg: Package,
    moduleName: String): Unit {
    if (let None <- (clonedNode as Decl)) {
        return
    }
    let clonedDecl = (clonedNode as Decl).getOrThrow()
    let genericDecl = (genericNode as Decl).getOrThrow()
    clonedDecl.moduleName = moduleName
    clonedDecl.fullPackageName = pkg.fullPackageName
    clonedDecl.curFile = pkg.files[0]
    // The selfhost manager has no incremental-package walk, so C++ needCompile remains its default true.
    clonedDecl.toBeCompiled = true
    clonedDecl.DisableAttr(Attribute.IMPORTED)
    if (let None <- clonedDecl.GetGeneric()) {
        return
    }
    var result = false
    for (typeParameter in clonedDecl.GetGeneric().getOrThrow().typeParameters) {
        result = result || typeParameter.GetTy().getOrThrow().IsGeneric()
    }
    if (result && clonedNode.TestAttr(Attribute.GENERIC)) {
        if (let Some(outerDecl) <- clonedDecl.outerDecl) {
            if (outerDecl.IsFunc()) {
                return
            }
        }
        clonedNode.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        clonedDecl.genericDecl = genericDecl
    } else if (!result && clonedNode.TestAttr(Attribute.GENERIC)) {
        clonedNode.DisableAttr(Attribute.GENERIC)
        clonedNode.EnableAttr(Attribute.GENERIC_INSTANTIATED)
    }
}

private func buildDefaultParamGenericsTyMap(funcDecl: FuncDecl): TypeSubst {
    let out = TypeSubst()
    if ((let None <- funcDecl.GetGeneric()) || (let None <- funcDecl.funcBody)) {
        return out
    }
    let body = funcDecl.funcBody.getOrThrow()
    if (body.paramLists.isEmpty()) {
        return out
    }
    let ownerGeneric = funcDecl.GetGeneric().getOrThrow()
    let ownerTypeParams = ownerGeneric.typeParameters
    for (param in body.paramLists[0].params) {
        if (let Some(desugarDecl) <- param.desugarDecl) {
            if (let Some(desugarGeneric) <- desugarDecl.GetGeneric()) {
                if (desugarGeneric.typeParameters.size == ownerTypeParams.size) {
                    var idx: Int64 = 0
                    while (idx < ownerTypeParams.size) {
                        if (let Some(desugarParamTy) <- desugarGeneric.typeParameters[idx].GetTy()) {
                            if (let Some(desugarGenTy) <- (desugarParamTy as GenericsTy)) {
                                if (let Some(ownerParamTy) <- ownerTypeParams[idx].GetTy()) {
                                    out.Put(desugarGenTy, ownerParamTy)
                                }
                            }
                        }
                        idx++
                    }
                }
            }
        }
    }
    return out
}

private func buildCloneGenericToGenericMap(decl: Decl): TypeSubst {
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        return buildDefaultParamGenericsTyMap(funcDecl)
    }
    return TypeSubst()
}

private func GetOriginalTy(ty: Ty, g2gTyMap: TypeSubst, typeManager: TypeManager): Ty {
    if (!ty.IsGeneric() && !ty.HasGeneric()) {
        return ty
    }
    if (let Some(gTy) <- (ty as GenericsTy)) {
        if (let Some(found) <- g2gTyMap.Get(gTy)) {
            return found
        }
    }
    if (!ty.IsFunc()) {
        let tyArgs = ArrayList<Ty>()
        for (tyArg in ty.typeArgs) {
            tyArgs.add(GetOriginalTy(tyArg, g2gTyMap, typeManager))
        }
        if (ty.IsTuple()) {
            return typeManager.GetTupleTy(tyArgs.toArray())
        }
        let decl = Ty.GetDeclPtrOfTy(ty)
        if (let None <- decl) {
            return ty
        }
        if (ty.IsClass()) {
            if (let Some(classDecl) <- (decl.getOrThrow() as ClassDecl)) {
                if ((ty as ClassThisTy).isSome()) {
                    return typeManager.GetClassThisTy(classDecl, tyArgs.toArray())
                }
                return typeManager.GetClassTy(classDecl, tyArgs.toArray())
            }
        }
        if (ty.IsInterface()) {
            if (let Some(interfaceDecl) <- (decl.getOrThrow() as InterfaceDecl)) {
                return typeManager.GetInterfaceTy(interfaceDecl, tyArgs.toArray())
            }
        }
        if (ty.IsEnum()) {
            if (let Some(enumDecl) <- (decl.getOrThrow() as EnumDecl)) {
                return typeManager.GetEnumTy(enumDecl, typeArgs: tyArgs.toArray())
            }
        }
        if (ty.IsStruct()) {
            if (let Some(structDecl) <- (decl.getOrThrow() as StructDecl)) {
                return typeManager.GetStructTy(structDecl, tyArgs.toArray())
            }
        }
        return ty
    }
    let funcTy = (ty as FuncTy).getOrThrow()
    let paramTys = ArrayList<Ty>()
    for (paramTy in funcTy.paramTys) {
        paramTys.add(GetOriginalTy(paramTy, g2gTyMap, typeManager))
    }
    return typeManager.GetFunctionTy(paramTys.toArray(), GetOriginalTy(funcTy.retTy, g2gTyMap, typeManager))
}

// GetOriginalTy only recurses through generic types that it can rebuild.
private func NeedsOriginalTy(ty: Ty): Bool {
    if (!ty.HasGeneric() && !ty.IsGeneric()) { return false }
    match (ty.kind) {
        case TypeKind.TYPE_FUNC =>
            let fn = (ty as FuncTy).getOrThrow()
            if (fn.isC || fn.isClosureTy || fn.hasVariableLenArg || fn.noCast || fn.retMode != ASTMode.NOT) {
                return true
            }
            for (i in 0..fn.paramTys.size) {
                if (fn.ParamMode(i) != ASTMode.NOT || NeedsOriginalTy(fn.paramTys[i])) { return true }
            }
            return NeedsOriginalTy(fn.retTy)
        case TypeKind.TYPE_TUPLE =>
            if ((ty as TupleTy).getOrThrow().isClosureTy) { return true }
        case TypeKind.TYPE_ENUM =>
            if (ty is RefEnumTy) { return true }
        case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_INTERFACE => ()
        case _ => return false
    }
    for (i in 0..ty.TypeArgCount()) {
        if (NeedsOriginalTy(ty.TypeArgAt(i))) { return true }
    }
    return false
}

private class CloneTypeInstantiator {
    private let typeManager: TypeManager
    private let typeMapping: TypeSubst
    private let g2gTyMap: TypeSubst
    private let memo = HashMap<Int64, Ty>()

    init(typeManager: TypeManager, typeMapping: TypeSubst, g2gTyMap: TypeSubst) {
        this.typeManager = typeManager
        this.typeMapping = typeMapping
        this.g2gTyMap = g2gTyMap
    }

    private func Instantiate(ty: Ty): Ty {
        if (let Some(instantiated) <- memo.get(ty.objectId)) {
            return instantiated
        }
        // Generic function and tuple types are normalized even with no parameter remapping.
        let original = if (g2gTyMap.IsEmpty() && !NeedsOriginalTy(ty)) {
            ty
        } else {
            GetOriginalTy(ty, g2gTyMap, typeManager)
        }
        let instantiated = typeManager.GetInstantiatedTy(original, typeMapping)
        memo[ty.objectId] = instantiated
        return instantiated
    }

    func UpdateNode(genericNode: Node, clonedNode: Node): Unit {
        let genericTy = genericNode.GetTy()
        if (Ty.IsTyCorrect(genericTy)) {
            clonedNode.SetTy(Instantiate(genericTy.getOrThrow()))
        }
        if (let Some(refExpr) <- (clonedNode as NameReferenceExpr)) {
            if (let Some(parentTy) <- refExpr.matchedParentTy) {
                refExpr.matchedParentTy = Instantiate(parentTy)
            }
            if (let Some(types) <- refExpr.GetInstantiationTypesOrNone()) {
                for (idx in 0..types.size) { types[idx] = Instantiate(types[idx]) }
            }
        }
    }
}

private func disableDefaultParamDesugarGenericAttr(decl: Decl): Unit {
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        desugarDecl.DisableAttr(Attribute.GENERIC)
                    }
                }
            }
        }
    }
}

private func updateInstantiatedExtendMap(typeManager: TypeManager, pkg: Package): Unit {
    for (decl in pkg.genericInstantiatedDecls) {
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendTy) <- decl.GetTy()) {
                if (extendTy.IsBuiltin()) {
                    typeManager.UpdateBuiltInTyExtendDecl(extendTy, extendDecl)
                } else if (let Some(extendedDecl) <- Ty.GetInheritableDeclPtrOfTy(extendTy)) {
                    typeManager.UpdateDeclExtend(extendedDecl, extendDecl)
                }
            }
        }
    }
}

private func collectUniqueInstantiatedDecls(pkg: Package): ArrayList<Decl> {
    let unique = ArrayList<Decl>(pkg.genericInstantiatedDecls.size)
    let seen = HashSet<Int64>()
    for (decl in pkg.genericInstantiatedDecls) {
        if (seen.add(decl.objectId)) { unique.add(decl) }
    }
    return unique
}

private func updateInstantiatedDeclsLinkage(pkg: Package, jobs: Int64): Unit {
    let decls = collectUniqueInstantiatedDecls(pkg)
    if (decls.isEmpty()) { return }
    let width = if (jobs > 1 && decls.size > 1) {
        if (decls.size < jobs) { decls.size } else { jobs }
    } else {
        1
    }
    if (width <= 1) {
        let walker = Walker(decls[0], visitPre: { node: Node =>
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                funcDecl.linkage = Linkage.INTERNAL
            }
            VisitAction.WALK_CHILDREN
        })
        for (decl in decls) {
            let _ = walker.WalkNode(decl)
        }
        return
    }
    let queue = TaskQueue(width)
    let tasks = ArrayList<TaskResult<Unit>>(width)
    for (ordinal in 0..width) {
        tasks.add(queue.AddTask<Unit>({ =>
            let walker = Walker(decls[ordinal], visitPre: { node: Node =>
                if (let Some(funcDecl) <- (node as FuncDecl)) {
                    funcDecl.linkage = Linkage.INTERNAL
                }
                VisitAction.WALK_CHILDREN
            })
            for (i in ordinal..decls.size : width) {
                let _ = walker.WalkNode(decls[i])
            }
        }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (task in tasks) { task.get() }
}

private func needsPartialMemberReplacement(member: Decl): Bool {
    return member.TestAttr(Attribute.GENERIC) && member.TestAttr(Attribute.GENERIC_INSTANTIATED) &&
        member.TestAttr(Attribute.UNREACHABLE)
}

private func ignoredInstantiationKind(decl: Decl): Bool {
    return decl.astKind == ASTKind.TYPE_ALIAS_DECL || decl.astKind == ASTKind.BUILTIN_DECL ||
        decl.astKind == ASTKind.GENERIC_PARAM_DECL || decl.astKind == ASTKind.PACKAGE_DECL
}

private let emptyTyList = ArrayList<Ty>()

private struct ArgsCacheKey <: Hashable & Equatable<ArgsCacheKey> {
    let declId: Int64
    let count: Int64
    let arg0: Int64
    let arg1: Int64
    let arg2: Int64
    let extra: Option<Array<Int64>>
    let hash: Int64

    @OverflowWrapping
    init(declId: Int64, args: ArrayList<Ty>) {
        this.declId = declId
        let n = args.size
        this.count = n
        var a0: Int64 = 0
        var a1: Int64 = 0
        var a2: Int64 = 0
        var h = declId * 31 + n
        if (n > 0) {
            a0 = args[0].objectId
            h = h * 1315423911 + a0
        }
        if (n > 1) {
            a1 = args[1].objectId
            h = h * 1315423911 + a1
        }
        if (n > 2) {
            a2 = args[2].objectId
            h = h * 1315423911 + a2
        }
        if (n > 3) {
            let rest = Array<Int64>(n - 3, { idx => args[idx + 3].objectId })
            for (v in rest) {
                h = h * 1315423911 + v
            }
            extra = Some(rest)
        } else {
            extra = None
        }
        arg0 = a0
        arg1 = a1
        arg2 = a2
        hash = h
    }

    public func hashCode(): Int64 { return hash }

    public operator func ==(right: ArgsCacheKey): Bool {
        if (hash != right.hash || declId != right.declId || count != right.count ||
            arg0 != right.arg0 || arg1 != right.arg1 || arg2 != right.arg2) {
            return false
        }
        if (let Some(lhsExtra) <- extra) {
            let rhsExtra = right.extra ?? return false
            if (lhsExtra.size != rhsExtra.size) { return false }
            for (i in 0..lhsExtra.size) {
                if (lhsExtra[i] != rhsExtra[i]) { return false }
            }
            return true
        }
        return right.extra.isNone()
    }
}

private func buildArgsCacheKeyFromSubst(genericDecl: Decl, subst: TypeSubst): Option<ArgsCacheKey> {
    if (genericDecl is ExtendDecl) { return None }
    let generic = genericDecl.GetGeneric() ?? return None
    let params = generic.typeParameters
    if (params.isEmpty()) { return None }
    let args = ArrayList<Ty>(params.size)
    for (param in params) {
        let paramTy = param.GetTy() ?? return None
        let genTy = (paramTy as GenericsTy) ?? return None
        let value = subst.Get(genTy) ?? return None
        args.add(value)
    }
    return Some(ArgsCacheKey(genericDecl.objectId, args))
}

private enum WaveScanItem {
    | TypeCheck(Ty)
    | DirectDecl(Decl, ArrayList<Ty>)
    | MemberRef(Ty, Decl, ArrayList<Ty>, Option<Decl>, Option<ArrayList<Ty>>, Option<Ty>, Bool)
}

private enum DiscoveryRef {
    | Ready(Node)
    | Pending(Int64)
}

// Flat (parent, target) dedup key for wave discovery edges. One process-wide set of
// value keys replaces a HashSet<Int64> allocated per discovering parent.
internal struct DiscoveryEdgeKey <: Hashable & Equatable<DiscoveryEdgeKey> {
    let parentId: Int64
    let targetId: Int64
    let hash: Int64

    @OverflowWrapping
    init(parentId: Int64, targetId: Int64) {
        this.parentId = parentId
        this.targetId = targetId
        this.hash = parentId * 1315423911 + targetId
    }

    public func hashCode(): Int64 { return hash }

    public operator func ==(right: DiscoveryEdgeKey): Bool {
        return hash == right.hash && parentId == right.parentId && targetId == right.targetId
    }
}

private class WaveCloneTask {
    let genericDecl: Decl
    let subst: TypeSubst
    let argsKey: Option<ArgsCacheKey>

    init(genericDecl: Decl, subst: TypeSubst, argsKey: Option<ArgsCacheKey>) {
        this.genericDecl = genericDecl
        this.subst = subst
        this.argsKey = argsKey
    }
}

private class WavePendingMember {
    let parentId: Int64
    let baseTy: Ty
    let targetDecl: Decl
    let instTys: ArrayList<Ty>
    let findImplBaseTy: Option<Ty>
    let isExposedAccess: Bool

    init(parentId: Int64, baseTy: Ty, targetDecl: Decl, instTys: ArrayList<Ty>,
        findImplBaseTy: Option<Ty>, isExposedAccess: Bool) {
        this.parentId = parentId
        this.baseTy = baseTy
        this.targetDecl = targetDecl
        this.instTys = instTys
        this.findImplBaseTy = findImplBaseTy
        this.isExposedAccess = isExposedAccess
    }
}

private class WavePendingImpl {
    let parentId: Int64
    let baseTy: Ty
    let funcDecl: FuncDecl
    let instTys: ArrayList<Ty>

    init(parentId: Int64, baseTy: Ty, funcDecl: FuncDecl, instTys: ArrayList<Ty>) {
        this.parentId = parentId
        this.baseTy = baseTy
        this.funcDecl = funcDecl
        this.instTys = instTys
    }
}

internal class InstantiationWalkState {
    let typeManager: TypeManager
    let promotion: Promotion
    let policy: InstantiationPolicy
    let structContext = ArrayList<Decl>()
    // Worker states must not publish visit marks into the shared AST. Such a state keeps one
    // walker for all of its rearrange roots and nested desugar walks, so that walker's local
    // visited set is the only per-worker record of the nodes already rearranged.
    let localVisits: Bool
    var rearrangeWalker: Option<Walker> = None
    var curTriggerNode: Option<Node> = None

    init(typeManager: TypeManager, localVisits!: Bool = false,
        policy!: InstantiationPolicy = CurrentInstantiationPolicy()) {
        this.typeManager = typeManager
        this.policy = policy
        promotion = Promotion(typeManager)
        this.localVisits = localVisits
    }
}

class GenericInstantiationManagerImpl {
    private var ci: CompilerInstance
    private let declInstantiationByTypeMap: HashMap<SubstitutionCacheKey, ArrayList<GenericInstantiationRecord>> =
        HashMap<SubstitutionCacheKey, ArrayList<GenericInstantiationRecord>>()
    private let declInstantiationByArgsMap: HashMap<ArgsCacheKey, Decl> = HashMap<ArgsCacheKey, Decl>()
    private let instantiatedDeclsMap = HashMap<Int64, InstantiatedDecls>()
    private let genericDeclOrder = ArrayList<Decl>()
    private let packageInstantiationIds = HashSet<Int64>()
    private let instantiatedTypeDependencies = HashMap<Int64, Int64>()
    private let membersIndexMap: HashMap<Int64, Int64> = HashMap<Int64, Int64>()
    private let deferredLocalMembers = ArrayList<(Decl, Decl)>()
    private let deferredLocalMembersByParent = HashMap<Int64, HashMap<Int64, Decl>>()
    // C++: GenericInstantiationManagerImpl.h:162-163.
    private let usedSrcImportedDecls: HashSet<Int64> = HashSet<Int64>()
    private let instantiationWalkerID: UInt32 = GetNextWalkerID()
    private let rearrangeWalkerID: UInt32 = GetNextWalkerID()
    private let promotion: Promotion
    private let extendRecorder: InstantiatedExtendRecorder
    private var curPkg: Option<Package> = None
    private let instantiationState: InstantiationWalkState
    // Injected by the frontend so the two mock hooks (PrepareToMock/HandleCreateMock)
    // can run at the same points as C++ GenericInstantiatePackage; None when unset.
    private var testManager: Option<RealTestManager> = None

    public init(ci: CompilerInstance) {
        this.ci = ci
        SetOptLevel(ci.globalOptions)
        instantiationState = InstantiationWalkState(ci.typeManager)
        promotion = instantiationState.promotion
        extendRecorder = InstantiatedExtendRecorder(ci.typeManager, promotion)
    }

    func SetTestManager(tm: RealTestManager): Unit {
        testManager = Some(tm)
    }

    public func GenericInstantiatePackage(pkg: Package, resetGlobalState!: Bool = true): Unit {
        let _ = resetGlobalState
        SetOptLevel(ci.globalOptions)
        PartialInstantiation.ResetGlobalMap()
        BeginPackage(pkg)
        let jobs = Int64(ci.globalOptions.GetJobs())
        let useParallel = jobs > 1 && ci.typeManager.CanForkForBody()
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "RecordExtend")) {
            if (useParallel) {
                let roots = ArrayList<Node>(pkg.files.size + pkg.srcImportedNonGenericDecls.size)
                for (file in pkg.files) { roots.add(file) }
                for (decl in pkg.srcImportedNonGenericDecls) { roots.add(decl) }
                let _ = extendRecorder.RecordParallel(this, roots, jobs)
            } else {
                extendRecorder.Record(this, pkg)
            }
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "instantiate")) {
            for (decl in pkg.genericInstantiatedDecls) {
                collectExistingInstantiation(decl)
            }
            if (useParallel) {
                InstantiateReferencedGenericsParallel(pkg, jobs)
            } else {
                InstantiateReferencedGenerics(pkg)
                MaterializeDeferredLocalMembers(pkg)
            }
        }
        // C++: Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp:296-298.
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "testManager::HandleCreateMock")) {
            if (let Some(tm) <- testManager) {
                tm.HandleCreateMock(pkg)
            }
        }
        // C++: GenericInstantiationManagerImpl.cpp:304-310.
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "rearrange")) {
            ClearUnusedSrcImportedDecls(pkg)
            RearrangeReferences(pkg)
            RecoverDesugarForBuiltIn(jobs)
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "UpdateInstantiatedDeclsLinkage")) {
            updateInstantiatedDeclsLinkage(pkg, jobs)
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "ClearImportedUnusedInstantiatedDecls")) {
            ClearImportedUnusedInstantiatedDecls()
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "UpdateInstantiatedExtendMap")) {
            updateInstantiatedExtendMap(ci.typeManager, pkg)
        }
        if (ci.diag.getOrThrow().GetErrorCount() == 0u64) {
            ValidateAndUnsetBoxStatus(pkg, jobs,
                { => ValidateUsedNodes(ci.diag.getOrThrow(), pkg) },
                validatePartitionFused: ValidateAndCollectBoxNodes)
        }
    }

    public func GetInstantiatedDeclWithGenericInfo(genericInfo: GenericInfo, pkg: Package): Option<Decl> {
        if (curPkg.isNone() || !refEq(curPkg.getOrThrow(), pkg)) { BeginPackage(pkg) }
        let instantiatedDecl = GetInstantiatedDeclWithGenericInfo(genericInfo)
        MaterializeDeferredLocalMembers(pkg)
        if ((let Some(decl) <- instantiatedDecl) && ci.diag.getOrThrow().GetErrorCount() == 0u64) {
            RearrangeReferencesInNode(decl, InstantiationWalkState(ci.typeManager))
        }
        return instantiatedDecl
    }

    private func BeginPackage(pkg: Package): Unit {
        curPkg = Some(pkg)
        instantiatedTypeDependencies.clear()
        packageInstantiationIds.clear()
        for (decl in pkg.genericInstantiatedDecls) { packageInstantiationIds.add(decl.objectId) }
    }

    private func GetInstantiatedDeclWithGenericInfo(genericInfo: GenericInfo): Option<Decl> {
        let pkg = curPkg.getOrThrow()
        if (let Some(cached) <- FindInCache(genericInfo, pkg)) {
            return cached
        }
        if (let Some(genericDecl) <- genericInfo.decl) {
            if (genericInfo.gTyToTyMap.IsEmpty()) {
                return genericDecl
            }
            let instantiatedDecl = InstantiateGenericDecl(genericDecl, genericInfo.gTyToTyMap, pkg)
            addInstantiationRecord(genericDecl, instantiatedDecl, genericInfo.gTyToTyMap)
            if (!SameDecl(genericDecl, instantiatedDecl)) {
                addDeclUnique(pkg.genericInstantiatedDecls, packageInstantiationIds, instantiatedDecl)
                extendRecorder.Record(this, instantiatedDecl)
                InstantiateReferencedGenericsInNode(instantiatedDecl, pkg)
            }
            return instantiatedDecl
        }
        return None
    }

    public func GetInstantiatedDecls(genericDecl: Decl): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        if (let Some(group) <- instantiatedDeclsMap.get(genericDecl.objectId)) {
            for (value in group.values) {
                out.add(value)
            }
        }
        return out
    }

    public func ResetGenericInstantiationStage(): Unit {
        declInstantiationByTypeMap.clear()
        declInstantiationByArgsMap.clear()
        instantiatedDeclsMap.clear()
        genericDeclOrder.clear()
        packageInstantiationIds.clear()
        instantiatedTypeDependencies.clear()
        instantiationState.structContext.clear()
        deferredLocalMembers.clear()
        deferredLocalMembersByParent.clear()
        usedSrcImportedDecls.clear()
        curPkg = None
        PartialInstantiation.ResetGlobalMap()
        ResetInstantiationPolicyCache()
        OverrideFunctionResolver.ClearCache()
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "BuildAbstractFuncMap")) {
            BuildAbstractFuncMap()
        }
    }

    private func SameDeclOptions(left: Option<Decl>, right: Option<Decl>): Bool {
        if (let Some(leftDecl) <- left) {
            if (let Some(rightDecl) <- right) {
                return SameDecl(leftDecl, rightDecl)
            }
            return false
        }
        return right.isNone()
    }

    func GetGeneralDecl(decl: Decl, getOriginal!: Bool = false): Decl {
        let target = GetRealTarget(decl)
        if (let Some(outerDecl) <- target.outerDecl) {
            if ((let Some(_) <- outerDecl.genericDecl) && !outerDecl.IsFunc()) {
                if (target.TestAttr(Attribute.GENERIC) && !getOriginal) {
                    return target
                }
                return PartialInstantiation.GetGeneralDecl(decl)
            }
        }
        if (let Some(genericDecl) <- target.genericDecl) {
            return genericDecl
        }
        return target
    }

    private func ShouldSkipAbstractFuncResolution(ty: Ty, fd: FuncDecl): Bool {
        if (fd.outerDecl.isNone() || !IsVirtualMember(fd)) {
            return true
        }
        if (ty.IsInterface() && !fd.TestAttr(Attribute.STATIC)) {
            return true
        }
        return ty.IsClass() && SameDeclOptions(Ty.GetDeclPtrOfTy(fd.outerDecl.getOrThrow().GetTy()),
            Ty.GetDeclPtrOfTy(Some(ty)))
    }

    private func FindFuncInGenericInstantiatedDecl(ty: Ty, fd: FuncDecl, implFunc: FuncDecl,
        matchedInstTy: Ty, tm: TypeManager): FuncDecl {
        let matchedFunc = [implFunc]
        for (instOuter in GetInstantiatedDecls(implFunc.outerDecl.getOrThrow())) {
            if (!tm.IsSubtype(ty, instOuter.GetTy().getOrThrow())) {
                continue
            }
            WorkForMembersOfDecl(instOuter, { d: Decl =>
                if (fd.identifier == d.identifier && refEq(d.GetTy().getOrThrow(), matchedInstTy)) {
                    matchedFunc[0] = (d as FuncDecl).getOrThrow()
                }
            })
        }
        return matchedFunc[0]
    }

    private func FindImplFuncForAbstractFunc(ty: Ty, fd: FuncDecl, targetBaseTy: Ty, tm: TypeManager): FuncDecl {
        if (ShouldSkipAbstractFuncResolution(ty, fd)) {
            return fd
        }
        let resolver = OverrideFunctionResolver(tm)
        let funcs = resolver.GetInstMemberFuncWithInstTyReadOnly(ty, fd.identifier.Val())
        for (candidate in funcs) {
            let implFunc = candidate[0]
            let isInDiffDecl = !SameDeclOptions(implFunc.outerDecl,
                Some(GetGeneralDecl(fd.outerDecl.getOrThrow(), getOriginal: true)))
            let matchedInstTy = resolver.GetMatchedFuncInstTyByGivenTarget(candidate, fd, targetBaseTy)
            if (!isInDiffDecl || !Ty.IsTyCorrect(matchedInstTy) || IsOverriddenByTarget(implFunc, fd)) {
                continue
            }
            return FindFuncInGenericInstantiatedDecl(ty, fd, implFunc, matchedInstTy, tm)
        }
        return fd
    }

    // A member of a strict ancestor of fd's declaring type is what fd overrides, never its implementation. The type
    // may reach that ancestor along another path (`S <: I2 & I1` with I1 <: I0 overriding I0's modal default, I2 <: I0),
    // so the candidates list it; taking it first would call I0's default instead of the selected I1 override.
    private func IsOverriddenByTarget(implFunc: FuncDecl, fd: FuncDecl): Bool {
        let implOuter = implFunc.outerDecl ?? return false
        let targetOuter = GetGeneralDecl(fd.outerDecl.getOrThrow(), getOriginal: true)
        let ancestor = GetGeneralDecl(implOuter, getOriginal: true)
        let inheritable = (targetOuter as InheritableDecl) ?? return false
        for (superDecl in inheritable.GetAllSuperDecls()) {
            if (SameDecl(superDecl, ancestor) && !SameDecl(superDecl, targetOuter)) {
                return true
            }
        }
        return false
    }

    private func ReinstantiatedPartialMemberDecl(genericInfo: GenericInfo, structDecl: Decl, genericMember: Decl,
        memberIndex: Int64): Decl {
        let types = CloneTypeInstantiator(ci.typeManager, genericInfo.gTyToTyMap, TypeSubst())
        let cloned = PartialInstantiation.Instantiate(genericMember, { genericNode: Node, clonedNode: Node =>
            types.UpdateNode(genericNode, clonedNode)
            if (let Some(clonedDecl) <- (clonedNode as Decl)) {
                if (let Some(genericDecl) <- genericInfo.decl) {
                    if (let Some(outerDecl) <- clonedDecl.outerDecl) {
                        if (SameDecl(outerDecl, genericDecl)) {
                            clonedDecl.outerDecl = structDecl
                        }
                    }
                }
            }
        })
        if (let Some(clonedDecl) <- (cloned as Decl)) {
            clonedDecl.EnableAttr(Attribute.GENERIC_INSTANTIATED)
            let partialDecl = clonedDecl
            let members = structDecl.GetMemberDecls()
            members[memberIndex] = clonedDecl
            return partialDecl
        }
        InternalError("generic instantiation failed")
        return genericMember
    }

    private func QueueDeferredLocalMember(info: GenericInfo, parent: Decl, member: Decl): Decl {
        let pending = if (let Some(group) <- deferredLocalMembersByParent.get(parent.objectId)) {
            group
        } else {
            let group = HashMap<Int64, Decl>()
            deferredLocalMembersByParent[parent.objectId] = group
            group
        }
        if (let Some(existing) <- pending.get(member.objectId)) { return existing }
        let pkg = curPkg.getOrThrow()
        let originalParent = info.decl.getOrThrow()
        let types = CloneTypeInstantiator(ci.typeManager, info.gTyToTyMap, TypeSubst())
        let moduleName = GetRootPackageName(pkg.fullPackageName)
        let cloned = PartialInstantiation.Instantiate(member, { from: Node, to: Node =>
            types.UpdateNode(from, to)
            PerformUpdateAttrDuringClone(from, to, pkg, moduleName)
            if (let Some(decl) <- (to as Decl)) {
                if (SameDeclOptions(decl.outerDecl, Some(originalParent))) {
                    decl.outerDecl = parent
                }
            }
        }) as Decl
        let result = cloned.getOrThrow()
        markNoReflectInfo(result)
        pending[member.objectId] = result
        deferredLocalMembers.add((parent, result))
        return result
    }

    // A reachable imported body can still call a local-mode overload. Attach its clone outside
    // the current AST walk, which may be iterating the very member list that will receive it.
    private func MaterializeDeferredLocalMembers(pkg: Package): Unit {
        var i = 0
        while (i < deferredLocalMembers.size) {
            let (parent, member) = deferredLocalMembers[i]
            parent.GetMemberDecls().add(member)
            instantiationState.structContext.add(parent)
            InstantiateReferencedGenericsInNode(member, pkg)
            instantiationState.structContext.remove(at: instantiationState.structContext.size - 1)
            i++
        }
        deferredLocalMembers.clear()
        deferredLocalMembersByParent.clear()
    }

    private func ResolveMemberInInstantiatedStruct(targetOuterDecl: Decl, outerArgs: ArrayList<Ty>,
        structDeclValue: Decl, target: Decl, allowMutate: Bool): Decl {
        let realMemberDecl = GetRealMemberDecl(target)
        let targetToFind = realMemberDecl.decl
        let foundIndex = membersIndexMap.get(targetToFind.objectId)
        if (let None <- foundIndex) {
            if (allowMutate) {
                InternalError("generic instantiation failed")
            }
            return target
        }
        let members = if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            (structDeclValue as EnumDecl).getOrThrow().constructors
        } else {
            structDeclValue.GetMemberDecls()
        }
        var index = foundIndex.getOrThrow()
        if (index < 0 || index >= members.size ||
            !SameDecl(PartialInstantiation.GetGeneralDecl(members[index]), targetToFind)) {
            // Local-mode members may be omitted or appended later, so an index
            // from the generic owner does not describe every cloned member list.
            index = -1
            for (i in 0..members.size) {
                if (SameDecl(PartialInstantiation.GetGeneralDecl(members[i]), targetToFind)) {
                    index = i
                    break
                }
            }
        }
        if (index >= 0) {
            var member = members[index]
            if (needsPartialMemberReplacement(member)) {
                let genericInfo = ConstructGenericInfo(targetOuterDecl, outerArgs)
                member = ReinstantiatedPartialMemberDecl(genericInfo, structDeclValue, targetToFind, index)
            }
            return GetUsedMemberDecl(member, realMemberDecl.isGetter)
        }
        if (allowMutate && IsDeferredLocalFrozenMember(targetToFind) && RequireInstantiation(targetToFind)) {
            let genericInfo = ConstructGenericInfo(targetOuterDecl, outerArgs)
            let member = QueueDeferredLocalMember(genericInfo, structDeclValue, targetToFind)
            return GetUsedMemberDecl(member, realMemberDecl.isGetter)
        }
        return target
    }

    private func GetInstantiatedMemberTarget(baseTy: Ty, target: Decl,
        rearrangeState!: Option<InstantiationWalkState> = None): Decl {
        let state = rearrangeState ?? instantiationState
        let inRearrange = rearrangeState.isSome()
        let targetOuterDecl = target.outerDecl.getOrThrow()
        let declTy = GetDeclTy(targetOuterDecl)
        let noGeneric = if (let None <- targetOuterDecl.generic) { true } else { false }
        let ignore = noGeneric || !targetOuterDecl.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(declTy)
        if (ignore) {
            return target
        }
        let promotedTys = state.promotion.Promote(baseTy, declTy.getOrThrow())
        let realStructTy = if (promotedTys.IsEmpty()) { TypeManager.GetInvalidTy() } else { promotedTys.values[0] }
        if (realStructTy.HasInvalidTy() || realStructTy.HasGeneric()) {
            return target
        }
        let outerArgs = state.typeManager.GetTypeArgs(realStructTy)
        var structDecl = FindInCacheByArgs(targetOuterDecl, outerArgs, None)
        if (let None <- structDecl) {
            let genericInfo = ConstructGenericInfo(targetOuterDecl, outerArgs)
            structDecl = FindInCache(genericInfo)
            if (!inRearrange && (let None <- structDecl) && (let Some(triggerNode) <- state.curTriggerNode) &&
                triggerNode.visitedByWalkerID == instantiationWalkerID) {
                structDecl = GetInstantiatedDeclWithGenericInfo(genericInfo)
            }
        }
        if (let None <- structDecl) {
            if (!inRearrange) {
                InternalError("generic instantiation failed")
            }
            return target
        }
        return ResolveMemberInInstantiatedStruct(targetOuterDecl, outerArgs, structDecl.getOrThrow(),
            target, !inRearrange)
    }

    private func MembersIndexAdd(member: Decl, idx: Int64): Unit {
        let key = member.objectId
        if (!membersIndexMap.contains(key)) {
            membersIndexMap[key] = idx
        }
    }

    private func BuildAbstractFuncMap(): Unit {
        membersIndexMap.clear()
        let genericDecls = ArrayList<Decl>()
        let genericDeclSet = HashSet<Int64>()
        let collectDecls = { decl: Decl =>
            if ((let None <- GetDeclTy(decl)) || !decl.IsNominalDecl()) {
                return
            }
            if (let Some(_) <- decl.generic) {
                addDeclUnique(genericDecls, genericDeclSet, decl)
            }
        }
        if (let Some(importManager) <- ci.importManager) {
            for (packageDecl in importManager.GetAllImportedPackages(false)) {
                IterateToplevelDecls(packageDecl.srcPackage, collectDecls)
            }
        } else {
            for (packageDecl in ci.importedPackageDecls) {
                IterateToplevelDecls(packageDecl.srcPackage, collectDecls)
            }
        }
        for (decl in genericDecls) {
            var idx: Int64 = 0
            for (member in decl.GetMemberDecls()) {
                if (member.astKind == ASTKind.PRIMARY_CTOR_DECL) {
                    continue
                }
                MembersIndexAdd(member, idx)
                idx++
            }
            if (let Some(enumDecl) <- (decl as EnumDecl)) {
                for (ctorIdx in 0..enumDecl.constructors.size) {
                    MembersIndexAdd(enumDecl.constructors[ctorIdx], ctorIdx)
                }
            }
        }
    }

    private func RecoverBuiltinBinaryCall(call: CallExpr, op: TokenKind): Unit {
        if (let Some(source) <- call.sourceExpr) {
            let binary = (source as BinaryExpr) ?? return ()
            RecoverToBinaryExpr(binary)
            if (binary.desugarExpr.isNone()) { return }
            // An enclosing rewrite (such as Some) still owns this call.
        }
        if (let Some(member) <- call.baseFunc.flatMap({ base => base as MemberAccess })) {
            let binary = BinaryExpr()
            binary.leftExpr = member.baseExpr
            binary.rightExpr = call.args[0].expr
            member.baseExpr = None
            call.args[0].expr = None
            binary.op = op
            if (let Some(ty) <- call.GetTy()) {
                binary.SetTy(ty)
            }
            CopyBasicInfo(call, binary)
            AddCurFile(binary, file: call.curFile)
            call.desugarExpr = binary
        }
    }

    private func RecoverBuiltinUnaryCall(call: CallExpr, op: TokenKind): Unit {
        if (let Some(source) <- call.sourceExpr) {
            let unary = (source as UnaryExpr) ?? return ()
            RecoverToUnaryExpr(unary)
            if (unary.desugarExpr.isNone()) { return }
        }
        if (let Some(member) <- call.baseFunc.flatMap({ base => base as MemberAccess })) {
            let unary = UnaryExpr()
            unary.expr = member.baseExpr
            member.baseExpr = None
            unary.op = op
            if (let Some(ty) <- call.GetTy()) {
                unary.SetTy(ty)
            }
            CopyBasicInfo(call, unary)
            AddCurFile(unary, file: call.curFile)
            call.desugarExpr = unary
        }
    }

    private func matchBuiltinRecoverCall(callExpr: CallExpr): Option<(TokenKind, Bool)> {
        let funcDecl = callExpr.resolvedFunction ?? return None
        let outerDecl = funcDecl.outerDecl ?? return None
        var thisTy = outerDecl.GetTy()
        var funcTy = funcDecl.GetTy() as FuncTy
        if (let Some(baseFunc) <- callExpr.baseFunc) {
            if (baseFunc.astKind == ASTKind.MEMBER_ACCESS) {
                CJC_ASSERT((baseFunc as MemberAccess).isSome())
                if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                    if (let Some(baseExpr) <- memberAccess.baseExpr) {
                        thisTy = baseExpr.GetTy()
                    }
                    if (let Some(baseFuncTy) <- baseFunc.GetTy()) {
                        CJC_ASSERT(baseFuncTy.IsFunc())
                        funcTy = baseFuncTy as FuncTy
                    }
                }
            }
        }
        if ((let Some(funcTyValue) <- funcTy) && (let Some(thisTyValue) <- thisTy)) {
            if (funcTyValue.paramTys.size == 1 &&
                IsBuiltinBinaryExpr(funcDecl.op, thisTyValue, funcTyValue.paramTys[0])) {
                return Some((funcDecl.op, true))
            } else if (funcTyValue.paramTys.isEmpty() &&
                IsBuiltinUnaryExpr(funcDecl.op, thisTyValue)) {
                return Some((funcDecl.op, false))
            }
        }
        return None
    }

    private func RecoverDesugarForBuiltIn(jobs: Int64): Unit {
        let pkg = curPkg ?? return ()
        let decls = collectUniqueInstantiatedDecls(pkg)
        if (decls.isEmpty()) { return }
        let width = if (jobs > 1 && decls.size > 1) {
            if (decls.size < jobs) { decls.size } else { jobs }
        } else {
            1
        }
        if (width <= 1) {
            let walker = Walker(decls[0], visitPost: { node: Node =>
                if ((let Some(callExpr) <- (node as CallExpr)) &&
                    (let Some((op, isBinary)) <- matchBuiltinRecoverCall(callExpr))) {
                    if (isBinary) {
                        RecoverBuiltinBinaryCall(callExpr, op)
                    } else {
                        RecoverBuiltinUnaryCall(callExpr, op)
                    }
                }
                VisitAction.WALK_CHILDREN
            })
            for (decl in decls) {
                let _ = walker.WalkNode(decl)
            }
            return
        }
        // Scan disjoint clones in parallel; apply recoveries in exact decl/post-order
        // on the main thread because RecoverToBinaryExpr appends to pkg.files[0] trash.
        let hitsByDecl = Array<Option<ArrayList<(CallExpr, TokenKind, Bool)>>>(decls.size, repeat: None)
        let queue = TaskQueue(width)
        let tasks = ArrayList<TaskResult<Unit>>(width)
        for (ordinal in 0..width) {
            tasks.add(queue.AddTask<Unit>({ =>
                let currentIdx = [ordinal]
                let walker = Walker(decls[ordinal], visitPost: { node: Node =>
                    if ((let Some(callExpr) <- (node as CallExpr)) &&
                        (let Some((op, isBinary)) <- matchBuiltinRecoverCall(callExpr))) {
                        let idx = currentIdx[0]
                        let bucket = if (let Some(existing) <- hitsByDecl[idx]) {
                            existing
                        } else {
                            let created = ArrayList<(CallExpr, TokenKind, Bool)>()
                            hitsByDecl[idx] = Some(created)
                            created
                        }
                        bucket.add((callExpr, op, isBinary))
                    }
                    VisitAction.WALK_CHILDREN
                })
                for (i in ordinal..decls.size : width) {
                    currentIdx[0] = i
                    let _ = walker.WalkNode(decls[i])
                }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (task in tasks) { task.get() }
        for (bucketOpt in hitsByDecl) {
            if (let Some(bucket) <- bucketOpt) {
                for ((callExpr, op, isBinary) in bucket) {
                    if (isBinary) {
                        RecoverBuiltinBinaryCall(callExpr, op)
                    } else {
                        RecoverBuiltinUnaryCall(callExpr, op)
                    }
                }
            }
        }
    }

    private func RestoreInstantiatedDeclTy(decl: Decl): Unit {
        if (Ty.IsInitialTy(decl.GetTy()) || !decl.IsNominalDecl() || decl.astKind == ASTKind.EXTEND_DECL) {
            return
        }
        if (!IsDeclCanRestoredForTy(decl)) {
            return
        }
        match (decl.TyKind()) {
            case TypeKind.TYPE_CLASS =>
                if (let Some(classTy) <- (decl.GetTy().getOrThrow() as ClassTy)) {
                    if (let Some(classDecl) <- (decl as ClassDecl)) {
                        classTy.decl = classDecl
                        classTy.commonDecl = classDecl
                        if (let Some(declPtr) <- classTy.declPtr) {
                            let thisTy = ci.typeManager.GetClassThisTy(declPtr, classTy.typeArgs.toArray())
                            thisTy.decl = classDecl
                            thisTy.commonDecl = classDecl
                        }
                    }
                }
            case TypeKind.TYPE_INTERFACE =>
                if (let Some(interfaceTy) <- (decl.GetTy().getOrThrow() as InterfaceTy)) {
                    if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
                        interfaceTy.decl = interfaceDecl
                        interfaceTy.commonDecl = interfaceDecl
                    }
                }
            case TypeKind.TYPE_STRUCT =>
                if (let Some(structTy) <- (decl.GetTy().getOrThrow() as StructTy)) {
                    if (let Some(structDecl) <- (decl as StructDecl)) {
                        structTy.decl = structDecl
                    }
                }
            case TypeKind.TYPE_ENUM =>
                if (let Some(enumTy) <- (decl.GetTy().getOrThrow() as EnumTy)) {
                    if (let Some(enumDecl) <- (decl as EnumDecl)) {
                        enumTy.decl = enumDecl
                    }
                }
            case _ =>
                return
        }
    }

    private func IsDeclCanRestoredForTy(decl: Decl): Bool {
        if (let None <- curPkg) {
            return true
        }
        let currentPkg = curPkg.getOrThrow()
        if (decl.fullPackageName == currentPkg.fullPackageName) {
            return true
        }
        let typeMapping = BuildTypeMapping(decl)
        if (let Some(genericDecl) <- decl.genericDecl) {
            let info = GenericInfo(Some(genericDecl), typeMapping)
            if (let Some(_) <- FindInCache(info, currentPkg)) {
                return false
            }
        }
        return true
    }

    private func BuildTypeMapping(instantiatedDecl: Decl): TypeSubst {
        if (let Some(genericDecl) <- instantiatedDecl.genericDecl) {
            return ci.typeManager.GenerateGenericMappingFromGeneric(genericDecl, instantiatedDecl)
        }
        return TypeSubst()
    }

    private func ClearImportedUnusedInstantiatedDecls(): Unit {
        let currentPkg = curPkg.getOrThrow()
        let instantiatedTys = HashSet<Int64>()
        let removedDeclIds = HashSet<Int64>()
        let removedExtendIds = HashSet<Int64>()
        for (decl in currentPkg.genericInstantiatedDecls) {
            if (decl.IsNominalDecl()) {
                RestoreInstantiatedDeclTy(decl)
                if (let Some(declTy) <- decl.GetTy()) {
                    instantiatedTys.add(declTy.objectId)
                }
            }
        }
        for (packageDecl in ci.importedPackageDecls) {
            let importPkg = packageDecl.srcPackage
            let ignore = importPkg == currentPkg || !importPkg.TestAttr(Attribute.IMPORTED)
            if (ignore) {
                continue
            }
            for (decl in importPkg.genericInstantiatedDecls) {
                if (let Some(declTy) <- decl.GetTy()) {
                    if (instantiatedTys.contains(declTy.objectId)) {
                        removedDeclIds.add(decl.objectId)
                        if (decl is ExtendDecl) { removedExtendIds.add(decl.objectId) }
                    }
                }
            }
            if (removedDeclIds.isEmpty()) { continue }
            let removedOtherDeclIds = HashSet<Int64>()
            for (decl in importPkg.genericInstantiatedDecls) {
                var outermostDecl = decl.outerDecl
                while (let Some(outerDecl) <- outermostDecl) {
                    if (let Some(nextOuterDecl) <- outerDecl.outerDecl) {
                        outermostDecl = nextOuterDecl
                    } else {
                        break
                    }
                }
                if (let Some(rootDecl) <- outermostDecl) {
                    if (removedDeclIds.contains(rootDecl.objectId)) {
                        removedOtherDeclIds.add(decl.objectId)
                    }
                }
            }
            compactDecls(importPkg.srcImportedNonGenericDecls, { srcImportedDecl =>
                if (let Some(outerDecl) <- srcImportedDecl.outerDecl) {
                    !removedDeclIds.contains(outerDecl.objectId)
                } else {
                    true
                }
            })
            compactDecls(importPkg.genericInstantiatedDecls, { decl =>
                !removedDeclIds.contains(decl.objectId) && !removedOtherDeclIds.contains(decl.objectId)
            })
            removedDeclIds.clear()
        }
        ci.typeManager.RemoveExtendsFromMap(removedExtendIds)
    }

    public func GetAllGenericToInsDecls(): ArrayList<(Decl, ArrayList<Decl>)> {
        let out = ArrayList<(Decl, ArrayList<Decl>)>(genericDeclOrder.size)
        for (decl in genericDeclOrder) {
            out.add((decl, GetInstantiatedDecls(decl)))
        }
        return out
    }

    public func ConstructGenericInfo(decl: Decl, instTys: ArrayList<Ty>): GenericInfo {
        CJC_ASSERT(decl.TestAttr(Attribute.GENERIC))
        let gTyToTyMap = GenerateTypeMapping(decl, instTys)
        CJC_ASSERT(!gTyToTyMap.IsEmpty())
        let genericInfo = GenericInfo(Some(decl), gTyToTyMap)
        return genericInfo
    }

    public func FindInCache(info: GenericInfo): Option<Decl> {
        return FindInCache(info, None)
    }

    private func FindInCache(info: GenericInfo, pkg: Package): Option<Decl> {
        return FindInCache(info, Some(pkg))
    }

    private func FindInCache(info: GenericInfo, pkg: Option<Package>): Option<Decl> {
        if (let Some(genericDecl) <- info.decl) {
            let key = SubstitutionCacheKey(genericDecl.objectId, info.gTyToTyMap)
            if (let Some(entries) <- declInstantiationByTypeMap.get(key)) {
                for (entry in entries) {
                    if (!SameDecl(entry.genericDecl, genericDecl) || !sameSubst(entry.subst, info.gTyToTyMap)) {
                        continue
                    }
                    if (let Some(currentPkg) <- pkg) {
                        if (entry.instantiatedDecl.fullPackageName == currentPkg.fullPackageName) {
                            return entry.instantiatedDecl
                        }
                    } else {
                        return entry.instantiatedDecl
                    }
                }
            }
        }
        return None
    }



    private func FindInCacheByArgs(genericDecl: Decl, instTys: ArrayList<Ty>, pkg: Option<Package>): Option<Decl> {
        if (instTys.isEmpty()) { return None }
        return FindInCacheByArgsKey(ArgsCacheKey(genericDecl.objectId, instTys), pkg)
    }

    private func FindInCacheByArgsKey(key: ArgsCacheKey, pkg: Option<Package>): Option<Decl> {
        if (let Some(cached) <- declInstantiationByArgsMap.get(key)) {
            if (let Some(currentPkg) <- pkg) {
                if (cached.fullPackageName == currentPkg.fullPackageName) {
                    return Some(cached)
                }
                return None
            }
            return Some(cached)
        }
        return None
    }

    private func FindInCacheOrByArgs(genericDecl: Decl, instTys: ArrayList<Ty>, pkg: Option<Package>): Option<Decl> {
        if (let Some(hit) <- FindInCacheByArgs(genericDecl, instTys, pkg)) {
            return Some(hit)
        }
        return FindInCache(ConstructGenericInfo(genericDecl, instTys), pkg)
    }

    private func InstantiateGenericDeclInWorker(decl: Decl, typeMapping: TypeSubst, pkg: Package,
        workerTm: TypeManager, workerPolicy: InstantiationPolicy,
        localRegs: ArrayList<(Decl, Decl)>): Decl {
        if (typeMapping.IsEmpty()) {
            return decl
        }
        let types = CloneTypeInstantiator(workerTm, typeMapping, buildCloneGenericToGenericMap(decl))
        let moduleName = GetRootPackageName(pkg.fullPackageName)
        let cloned = PartialInstantiation.InstantiateParallel(decl, { source: Node, target: Node =>
            types.UpdateNode(source, target)
            PerformUpdateAttrDuringClone(source, target, pkg, moduleName)
        }, workerPolicy, localRegs)
        if (let Some(clonedDecl) <- (cloned as Decl)) {
            clonedDecl.EnableAttr(Attribute.GENERIC_INSTANTIATED)
            clonedDecl.EnableAttr(Attribute.NO_REFLECT_INFO)
            clonedDecl.DisableAttr(Attribute.GENERIC)
            clonedDecl.DisableAttr(Attribute.IMPORTED)
            clonedDecl.genericDecl = decl
            markNoReflectInfo(clonedDecl)
            disableDefaultParamDesugarGenericAttr(clonedDecl)
            localRegs.add((decl, clonedDecl))
            return clonedDecl
        }
        return decl
    }

    public func InstantiateGenericDecl(decl: Decl, typeMapping: TypeSubst, pkg: Package): Decl {
        if (typeMapping.IsEmpty()) {
            return decl
        }
        let types = CloneTypeInstantiator(ci.typeManager, typeMapping, buildCloneGenericToGenericMap(decl))
        let moduleName = GetRootPackageName(pkg.fullPackageName)
        let cloned = PartialInstantiation.Instantiate(decl, { source: Node, target: Node =>
            types.UpdateNode(source, target)
            PerformUpdateAttrDuringClone(source, target, pkg, moduleName)
        })
        if (let Some(clonedDecl) <- (cloned as Decl)) {
            clonedDecl.EnableAttr(Attribute.GENERIC_INSTANTIATED)
            clonedDecl.EnableAttr(Attribute.NO_REFLECT_INFO)
            clonedDecl.DisableAttr(Attribute.GENERIC)
            clonedDecl.DisableAttr(Attribute.IMPORTED)
            clonedDecl.genericDecl = decl
            markNoReflectInfo(clonedDecl)
            disableDefaultParamDesugarGenericAttr(clonedDecl)
            PartialInstantiation.RegisterInstantiation(decl, clonedDecl)
            return clonedDecl
        }
        return decl
    }

    private func addInstantiationRecord(genericDecl: Decl, instantiatedDecl: Decl, subst: TypeSubst,
        argsKey!: Option<ArgsCacheKey> = None): Unit {
        let key = SubstitutionCacheKey(genericDecl.objectId, subst)
        let existing = declInstantiationByTypeMap.get(key)
        if (let Some(entries) <- existing) {
            for (entry in entries) {
                if (SameDecl(entry.instantiatedDecl, instantiatedDecl)) {
                    if (let Some(ak) <- argsKey) {
                        if (!declInstantiationByArgsMap.contains(ak)) {
                            declInstantiationByArgsMap[ak] = instantiatedDecl
                        }
                    }
                    return
                }
            }
        }
        let record = GenericInstantiationRecord(genericDecl, instantiatedDecl, subst.Clone())
        if (let Some(entries) <- existing) {
            entries.add(record)
        } else {
            let entries = ArrayList<GenericInstantiationRecord>()
            entries.add(record)
            declInstantiationByTypeMap[SubstitutionCacheKey(genericDecl.objectId, record.subst)] = entries
        }
        if (let Some(ak) <- argsKey) {
            if (!declInstantiationByArgsMap.contains(ak)) {
                declInstantiationByArgsMap[ak] = instantiatedDecl
            }
        } else if (let Some(derivedKey) <- buildArgsCacheKeyFromSubst(genericDecl, subst)) {
            if (!declInstantiationByArgsMap.contains(derivedKey)) {
                declInstantiationByArgsMap[derivedKey] = instantiatedDecl
            }
        }
        let declKey = genericDecl.objectId
        let group = if (let Some(existingGroup) <- instantiatedDeclsMap.get(declKey)) {
            existingGroup
        } else {
            let created = InstantiatedDecls()
            instantiatedDeclsMap[declKey] = created
            genericDeclOrder.add(genericDecl)
            created
        }
        group.Add(instantiatedDecl)
    }

    private func collectExistingInstantiation(decl: Decl): Unit {
        if (let Some(genericDecl) <- decl.genericDecl) {
            addInstantiationRecord(genericDecl, decl, buildTypeMappingFromDecl(genericDecl, decl))
            PartialInstantiation.RegisterInstantiation(genericDecl, decl)
        }
        for (member in decl.GetMemberDecls()) {
            collectExistingInstantiation(member)
        }
    }

    private func InstantiateReferencedGenerics(pkg: Package): Unit {
        for (file in pkg.files) {
            InstantiateReferencedGenericsInNode(file, pkg)
        }
    }

    private func scanRootForWave(root: Node, initialStructContext: Option<Decl>,
        state: InstantiationWalkState): ArrayList<WaveScanItem> {
        let items = ArrayList<WaveScanItem>()
        let seenTys = HashSet<Int64>()
        if (let Some(parent) <- initialStructContext) {
            state.structContext.add(parent)
        }
        let walkerBox = Box<Option<Walker>>(None)
        let walkTypeArgs = { expr: NameReferenceExpr =>
            if (let Some(typeArguments) <- expr.GetTypeArgumentsOrNone()) {
                let w = walkerBox.value.getOrThrow()
                for (typeArg in typeArguments) {
                    let _ = w.WalkNode(typeArg)
                }
            }
        }
        let promoteOuterForMember = { baseTy: Ty, targetDecl: Decl =>
            let targetOuterDecl = targetDecl.outerDecl.getOrThrow()
            let declTy = GetDeclTy(targetOuterDecl)
            let noGeneric = if (let None <- targetOuterDecl.generic) { true } else { false }
            if (noGeneric || !targetOuterDecl.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(declTy)) {
                return (Option<Decl>.None, Option<ArrayList<Ty>>.None)
            }
            let promotedTys = state.promotion.Promote(baseTy, declTy.getOrThrow())
            let realStructTy = if (promotedTys.IsEmpty()) { TypeManager.GetInvalidTy() } else { promotedTys.values[0] }
            if (realStructTy.HasInvalidTy() || realStructTy.HasGeneric()) {
                return (Option<Decl>.None, Option<ArrayList<Ty>>.None)
            }
            return (Some(targetOuterDecl), Some(state.typeManager.GetTypeArgs(realStructTy)))
        }
        let walker = Walker(root, localVisits: true, visitPre: { node: Node =>
            let action = CheckVisitedNode(node, state, false)
            if (!action.isWalkChildren()) {
                return action
            }
            if ((let Some(expr) <- (node as Expr)) && (let Some(desugar) <- expr.desugarExpr)) {
                let _ = walkerBox.value.getOrThrow().WalkNode(desugar)
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(ty) <- node.GetTy()) {
                if (Ty.IsTyCorrect(ty) && !ty.HasIntersectionTy() && !ty.HasGeneric() &&
                    seenTys.add(ty.objectId)) {
                    items.add(WaveScanItem.TypeCheck(ty))
                }
            }
            match (node.astKind) {
                case ASTKind.REF_EXPR =>
                    if (let Some(refExpr) <- (node as RefExpr)) {
                        walkTypeArgs(refExpr)
                        if (let Some(target) <- refExpr.GetTarget()) {
                            if (target.astKind != ASTKind.GENERIC_PARAM_DECL &&
                                target.astKind != ASTKind.PACKAGE_DECL && Ty.IsTyCorrect(refExpr.GetTy())) {
                                var targetDecl = GetRealTarget(target)
                                if (!targetDecl.IsBuiltIn() && state.policy.RequireInstantiation(targetDecl)) {
                                    var instTys = refExpr.GetInstantiationTypesOrNone() ?? emptyTyList
                                    if (IsClassOrEnumConstructor(targetDecl)) {
                                        targetDecl = target.outerDecl.getOrThrow()
                                        instTys = if (let Some(refTy) <- refExpr.GetTy()) {
                                            let ctorBaseTy = if (let Some(funcTy) <- (refTy as FuncTy)) {
                                                funcTy.retTy
                                            } else {
                                                refTy
                                            }
                                            ctorBaseTy.typeArgs
                                        } else {
                                            emptyTyList
                                        }
                                    }
                                    let needInstantiateParent = if (let Some(outerDecl) <- targetDecl.outerDecl) {
                                        outerDecl.IsNominalDecl() &&
                                            (IsGenericInGenericStruct(targetDecl) || outerDecl.TestAttr(Attribute.GENERIC))
                                    } else {
                                        false
                                    }
                                    let structDecl = if (state.structContext.isEmpty()) {
                                        targetDecl.outerDecl
                                    } else {
                                        GetStructDeclByContext(state)
                                    }
                                    var baseTy: Option<Ty> = None
                                    if (!SameDeclOptions(structDecl, targetDecl.outerDecl)) {
                                        baseTy = GetDeclTy(structDecl.getOrThrow())
                                    }
                                    if (let Some(baseTyValue) <- baseTy) {
                                        let (outerOpt, outerArgsOpt) = if (needInstantiateParent) {
                                            promoteOuterForMember(baseTyValue, targetDecl)
                                        } else {
                                            (Option<Decl>.None, Option<ArrayList<Ty>>.None)
                                        }
                                        if (outerOpt.isSome() || targetDecl is FuncDecl || targetDecl is PropDecl) {
                                            items.add(WaveScanItem.MemberRef(baseTyValue, targetDecl, instTys,
                                                outerOpt, outerArgsOpt, Some(baseTyValue), false))
                                        } else {
                                            items.add(WaveScanItem.DirectDecl(targetDecl, instTys))
                                        }
                                    } else {
                                        items.add(WaveScanItem.DirectDecl(targetDecl, instTys))
                                    }
                                }
                            }
                        }
                        return VisitAction.SKIP_CHILDREN
                    }
                case ASTKind.MEMBER_ACCESS =>
                    if (let Some(memberAccess) <- (node as MemberAccess)) {
                        walkTypeArgs(memberAccess)
                        if (let Some(baseExpr) <- memberAccess.baseExpr) {
                            let _ = walkerBox.value.getOrThrow().WalkNode(baseExpr)
                        }
                        if ((let Some(target) <- memberAccess.GetTarget()) &&
                            (let Some(baseExpr) <- memberAccess.baseExpr)) {
                            if (target.astKind != ASTKind.PACKAGE_DECL && Ty.IsTyCorrect(memberAccess.GetTy()) &&
                                !RealTestManager.IsMockAccessor(target)) {
                                var targetDecl = GetRealTarget(target)
                                if (!targetDecl.IsBuiltIn() && state.policy.RequireInstantiation(targetDecl)) {
                                    var instTys = memberAccess.GetInstantiationTypesOrNone() ?? emptyTyList
                                    if (IsClassOrEnumConstructor(targetDecl)) {
                                        targetDecl = target.outerDecl.getOrThrow()
                                        instTys = if (let Some(memberTy) <- memberAccess.GetTy()) {
                                            let ctorBaseTy = if (let Some(funcTy) <- (memberTy as FuncTy)) {
                                                funcTy.retTy
                                            } else {
                                                memberTy
                                            }
                                            ctorBaseTy.typeArgs
                                        } else {
                                            emptyTyList
                                        }
                                    }
                                    let needInstantiateParent = if (let Some(outerDecl) <- targetDecl.outerDecl) {
                                        outerDecl.IsNominalDecl() && baseExpr.GetTy().isSome() &&
                                            (IsGenericInGenericStruct(targetDecl) || outerDecl.TestAttr(Attribute.GENERIC))
                                    } else {
                                        false
                                    }
                                    let baseExprTy = baseExpr.GetTy()
                                    let findImplTy: Option<Ty> = if (Ty.IsTyCorrect(baseExprTy)) { baseExprTy } else { None }
                                    if (needInstantiateParent) {
                                        let memberBaseTy = if (Ty.IsTyCorrect(memberAccess.matchedParentTy)) {
                                            memberAccess.matchedParentTy.getOrThrow()
                                        } else {
                                            baseExprTy.getOrThrow()
                                        }
                                        let (outerOpt, outerArgsOpt) = promoteOuterForMember(memberBaseTy, targetDecl)
                                        if (outerOpt.isSome() || findImplTy.isSome()) {
                                            items.add(WaveScanItem.MemberRef(memberBaseTy, targetDecl, instTys,
                                                outerOpt, outerArgsOpt, findImplTy, memberAccess.isExposedAccess))
                                        } else {
                                            items.add(WaveScanItem.DirectDecl(targetDecl, instTys))
                                        }
                                    } else if ((let Some(implBase) <- findImplTy) &&
                                        (targetDecl is FuncDecl || targetDecl is PropDecl)) {
                                        items.add(WaveScanItem.MemberRef(implBase, targetDecl, instTys,
                                            None, None, Some(implBase), memberAccess.isExposedAccess))
                                    } else {
                                        items.add(WaveScanItem.DirectDecl(targetDecl, instTys))
                                    }
                                }
                            }
                        }
                        return VisitAction.SKIP_CHILDREN
                    }
                case ASTKind.ARRAY_EXPR =>
                    if (let Some(arrayExpr) <- (node as ArrayExpr)) {
                        if ((let Some(initFunc) <- arrayExpr.initFunc) && (let Some(arrayTy) <- arrayExpr.GetTy()) &&
                            arrayTy.IsArray()) {
                            items.add(WaveScanItem.DirectDecl(initFunc, arrayTy.typeArgs))
                        }
                    }
                case ASTKind.ARRAY_LIT =>
                    if (let Some(arrayLit) <- (node as ArrayLit)) {
                        let w = walkerBox.value.getOrThrow()
                        for (child in arrayLit.children) {
                            let _ = w.WalkNode(child)
                        }
                        if ((let Some(initFunc) <- arrayLit.initFunc) && (let Some(arrayTy) <- arrayLit.GetTy())) {
                            items.add(WaveScanItem.DirectDecl(initFunc, arrayTy.typeArgs))
                        } else if (let Some(arrayTy) <- arrayLit.GetTy()) {
                            if (let Some(target) <- Ty.GetDeclPtrOfTy(arrayTy)) {
                                items.add(WaveScanItem.DirectDecl(target, arrayTy.typeArgs))
                            }
                        }
                        return VisitAction.SKIP_CHILDREN
                    }
                case ASTKind.REF_TYPE | ASTKind.QUALIFIED_TYPE =>
                    if (let Some(typeNode) <- (node as Type)) {
                        if ((let Some(ty) <- typeNode.GetTy()) && Ty.IsTyCorrect(ty) &&
                            !ty.HasGeneric() && !ty.HasIntersectionTy()) {
                            if (let Some(target) <- Ty.GetDeclPtrOfTy(ty)) {
                                items.add(WaveScanItem.DirectDecl(target, ty.typeArgs))
                            }
                        }
                        return VisitAction.SKIP_CHILDREN
                    }
                case _ =>
                    if (let Some(typeNode) <- (node as Type)) {
                        if ((let Some(ty) <- typeNode.GetTy()) && Ty.IsTyCorrect(ty) &&
                            !ty.HasGeneric() && !ty.HasIntersectionTy()) {
                            if (let Some(target) <- Ty.GetDeclPtrOfTy(ty)) {
                                items.add(WaveScanItem.DirectDecl(target, ty.typeArgs))
                            }
                        }
                    }
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            PopStructContext(node, state)
        })
        walkerBox.value = walker
        let _ = walker.Walk()
        if (initialStructContext.isSome() && !state.structContext.isEmpty()) {
            state.structContext.remove(at: state.structContext.size - 1)
        }
        return items
    }

    private func reorderInstantiatedDeclsDFS(pkg: Package, initialCount: Int64,
        discoveryEdges: HashMap<Int64, ArrayList<Node>>,
        cloneRecordsByInstId: HashMap<Int64, (Decl, ArrayList<(Decl, Decl)>)>): Unit {
        if (pkg.genericInstantiatedDecls.size <= initialCount + 1) { return }
        let newSet = HashSet<Int64>()
        for (i in initialCount..pkg.genericInstantiatedDecls.size) {
            newSet.add(pkg.genericInstantiatedDecls[i].objectId)
        }
        let ordered = ArrayList<Decl>(pkg.genericInstantiatedDecls.size)
        let emitted = HashSet<Int64>()
        for (i in 0..initialCount) {
            let decl = pkg.genericInstantiatedDecls[i]
            ordered.add(decl)
            emitted.add(decl.objectId)
        }
        let visitedGraph = HashSet<Int64>()
        let stack = ArrayList<Node>()
        var f = pkg.files.size - 1
        while (f >= 0) {
            stack.add(pkg.files[f])
            f--
        }
        while (!stack.isEmpty()) {
            let cur = stack[stack.size - 1]
            stack.remove(at: stack.size - 1)
            let id = cur.objectId
            if (!visitedGraph.add(id)) { continue }
            if (newSet.contains(id) && emitted.add(id)) {
                if (let Some(decl) <- (cur as Decl)) {
                    ordered.add(decl)
                }
            }
            if (let Some(children) <- discoveryEdges.get(id)) {
                var c = children.size - 1
                while (c >= 0) {
                    let child = children[c]
                    if (!visitedGraph.contains(child.objectId)) {
                        stack.add(child)
                    }
                    c--
                }
            }
        }
        for (i in initialCount..pkg.genericInstantiatedDecls.size) {
            let decl = pkg.genericInstantiatedDecls[i]
            if (emitted.add(decl.objectId)) {
                ordered.add(decl)
            }
        }
        pkg.genericInstantiatedDecls.clear()
        for (decl in ordered) { pkg.genericInstantiatedDecls.add(decl) }

        // Rebuild instantiatedDeclsMap, genericDeclOrder, and PartialInstantiation's
        // generic2ins groups (including cloned nominal member decls) in exact DFS order
        // so GetInstantiatedDecls / GetAllGenericToInsDecls / CHIR emission match serial DFS.
        let oldGenericOrder = genericDeclOrder.clone()
        let oldGroups = HashMap<Int64, ArrayList<Decl>>()
        for (genDecl in oldGenericOrder) {
            if (let Some(group) <- instantiatedDeclsMap.get(genDecl.objectId)) {
                oldGroups[genDecl.objectId] = group.values.clone()
            }
        }
        instantiatedDeclsMap.clear()
        genericDeclOrder.clear()
        let addOrderedRecord = { genDecl: Decl, instDecl: Decl =>
            let key = genDecl.objectId
            let group = if (let Some(existing) <- instantiatedDeclsMap.get(key)) {
                existing
            } else {
                let created = InstantiatedDecls()
                instantiatedDeclsMap[key] = created
                genericDeclOrder.add(genDecl)
                created
            }
            let _ = group.Add(instDecl)
        }
        for (genDecl in oldGenericOrder) {
            if (let Some(values) <- oldGroups.get(genDecl.objectId)) {
                for (instDecl in values) {
                    if (!newSet.contains(instDecl.objectId)) {
                        addOrderedRecord(genDecl, instDecl)
                    }
                }
            }
        }
        let dfsRegPairs = ArrayList<(Decl, Decl)>()
        for (i in initialCount..ordered.size) {
            let instDecl = ordered[i]
            if (let Some((genDecl, regs)) <- cloneRecordsByInstId.get(instDecl.objectId)) {
                addOrderedRecord(genDecl, instDecl)
                for (pair in regs) { dfsRegPairs.add(pair) }
            } else if (let Some(genDecl) <- instDecl.genericDecl) {
                addOrderedRecord(genDecl, instDecl)
                dfsRegPairs.add((genDecl, instDecl))
            }
        }
        for (genDecl in oldGenericOrder) {
            if (let Some(values) <- oldGroups.get(genDecl.objectId)) {
                for (instDecl in values) {
                    addOrderedRecord(genDecl, instDecl)
                }
            }
        }
        PartialInstantiation.ReorderInstantiations(dfsRegPairs)
    }

    private func InstantiateReferencedGenericsParallel(pkg: Package, jobs: Int64): Unit {
        if (ci.diag.getOrThrow().GetErrorCount() != 0u64) { return }
        let tm = ci.typeManager
        let initialInstCount = pkg.genericInstantiatedDecls.size
        let discoveryEdges = HashMap<Int64, ArrayList<Node>>()
        let discoverySeen = HashSet<DiscoveryEdgeKey>()
        let cloneRecordsByInstId = HashMap<Int64, (Decl, ArrayList<(Decl, Decl)>)>()
        let addDiscoveryEdge = { parentId: Int64, target: Node =>
            if (discoverySeen.add(DiscoveryEdgeKey(parentId, target.objectId))) {
                let edges = if (let Some(existing) <- discoveryEdges.get(parentId)) {
                    existing
                } else {
                    let created = ArrayList<Node>()
                    discoveryEdges[parentId] = created
                    created
                }
                edges.add(target)
            }
        }

        let scanFrontier = ArrayList<(Node, Option<Decl>)>(pkg.files.size)
        for (file in pkg.files) { scanFrontier.add((file, None)) }
        let waveCloneBatch = ArrayList<WaveCloneTask>()
        let waveQueuedMap = HashMap<SubstitutionCacheKey, Int64>()
        let wavePendingEdges = ArrayList<(Int64, DiscoveryRef)>()
        let pendingMembers = ArrayList<WavePendingMember>()
        let pendingImpls = ArrayList<WavePendingImpl>()
        var deferredMaterializedIdx: Int64 = 0

        let queueSrcImported = { parentId: Int64, keyDecl: Decl, rootDecl: Decl, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            wavePendingEdges.add((parentId, DiscoveryRef.Ready(rootDecl)))
            if (usedSrcImportedDecls.add(keyDecl.objectId)) {
                nextFrontier.add((rootDecl, None))
            }
        }

        let enqueueDirect = { parentId: Int64, decl: Decl, instTys: ArrayList<Ty>, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            let generalDecl = GetGeneralDecl(decl)
            if (ignoredInstantiationKind(generalDecl)) { return }
            if ((let None <- generalDecl.GetGeneric()) || !RequireInstantiation(generalDecl)) {
                if (!decl.TestAnyAttr(Attribute.IMPORTED, Attribute.GENERATED_TO_MOCK)) { return }
                if (let Some(funcDecl) <- (generalDecl as FuncDecl)) {
                    if (let Some(body) <- funcDecl.funcBody) {
                        if (!body.paramLists.isEmpty()) {
                            for (param in body.paramLists[0].params) {
                                if ((let Some(desugarDecl) <- param.desugarDecl) &&
                                    desugarDecl.TestAttr(Attribute.SRC_IMPORTED)) {
                                    queueSrcImported(parentId, desugarDecl, desugarDecl, nextFrontier)
                                }
                            }
                        }
                    }
                }
                if (generalDecl.TestAttr(Attribute.SRC_IMPORTED)) {
                    queueSrcImported(parentId, generalDecl, decl, nextFrontier)
                }
                return
            }
            if (instTys.isEmpty() || Ty.ExistGeneric(instTys)) { return }
            let argsKey = ArgsCacheKey(generalDecl.objectId, instTys)
            if (let Some(cached) <- FindInCacheByArgsKey(argsKey, Some(pkg))) {
                wavePendingEdges.add((parentId, DiscoveryRef.Ready(cached)))
                return
            }
            let genericInfo = ConstructGenericInfo(generalDecl, instTys)
            if (genericInfo.gTyToTyMap.IsEmpty()) { return }
            if (let Some(cached) <- FindInCache(genericInfo, pkg)) {
                if (!declInstantiationByArgsMap.contains(argsKey)) {
                    declInstantiationByArgsMap[argsKey] = cached
                }
                wavePendingEdges.add((parentId, DiscoveryRef.Ready(cached)))
                return
            }
            let substKey = SubstitutionCacheKey(generalDecl.objectId, genericInfo.gTyToTyMap)
            if (let Some(taskIdx) <- waveQueuedMap.get(substKey)) {
                wavePendingEdges.add((parentId, DiscoveryRef.Pending(taskIdx)))
                return
            }
            let taskIdx = waveCloneBatch.size
            waveCloneBatch.add(WaveCloneTask(generalDecl, genericInfo.gTyToTyMap, Some(argsKey)))
            waveQueuedMap[SubstitutionCacheKey(generalDecl.objectId, genericInfo.gTyToTyMap, snapshot: true)] = taskIdx
            wavePendingEdges.add((parentId, DiscoveryRef.Pending(taskIdx)))
        }

        let enqueueLayoutRec = Box<Option<(Int64, Ty, ArrayList<(Node, Option<Decl>)>) -> Unit>>(None)
        enqueueLayoutRec.value = Some({ parentId: Int64, ty: Ty, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            if (ty.HasGeneric()) { return }
            for (arg in ty.typeArgs) {
                if (!arg.typeArgs.isEmpty()) {
                    enqueueLayoutRec.value.getOrThrow()(parentId, arg, nextFrontier)
                }
            }
            if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) {
                enqueueDirect(parentId, decl, ty.typeArgs, nextFrontier)
            }
        })

        let enqueueUsedExtends = { parentId: Int64, ty: Ty, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            let extends = tm.FindTyUsedExtends(ty) ?? return ()
            let count = extends.size
            let _ = RecordTypeDependencies(ty, count)
            for (i in 0..count) {
                let extendDecl = extends[i]
                if (!RequireInstantiation(extendDecl, eager: true)) { continue }
                let extendTy = GetDeclTy(extendDecl).getOrThrow()
                let promotedTys = promotion.Promote(ty, extendTy)
                CJC_ASSERT(!promotedTys.IsEmpty())
                if (!tm.CheckExtendWithConstraint(ty, Some(extendDecl))) { continue }
                enqueueDirect(parentId, extendDecl, tm.GetTypeArgs(promotedTys.values[0]), nextFrontier)
            }
        }

        let processTypeCheck = { parentId: Int64, ty: Ty, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            if (RecordTypeDependencies(ty, tm.FindTyUsedExtends(ty)?.size ?? 0)) {
                let beforeBoxed = tm.GetAllBoxedTys().size
                enqueueLayoutRec.value.getOrThrow()(parentId, ty, nextFrontier)
                enqueueUsedExtends(parentId, ty, nextFrontier)
                let allBoxed = tm.GetAllBoxedTys()
                if (allBoxed.size > beforeBoxed) {
                    var idx = beforeBoxed
                    while (idx < allBoxed.size) {
                        let newlyExtended = allBoxed[idx]
                        if (instantiatedTypeDependencies.contains(newlyExtended.objectId) &&
                            RecordTypeDependencies(newlyExtended, tm.FindTyUsedExtends(newlyExtended)?.size ?? 0)) {
                            enqueueLayoutRec.value.getOrThrow()(parentId, newlyExtended, nextFrontier)
                            enqueueUsedExtends(parentId, newlyExtended, nextFrontier)
                        }
                        idx++
                    }
                }
            }
        }

        let resolveMemberAndImpl = { parentId: Int64, baseTy: Ty, targetDecl: Decl, instTys: ArrayList<Ty>,
            outerOpt: Option<Decl>, outerArgsOpt: Option<ArrayList<Ty>>, findImplBaseTy: Option<Ty>,
            isExposedAccess: Bool, nextFrontier: ArrayList<(Node, Option<Decl>)> =>
            if ((let Some(outerDecl) <- outerOpt) && (let Some(outerArgs) <- outerArgsOpt)) {
                var structDecl = FindInCacheByArgs(outerDecl, outerArgs, None)
                if (let None <- structDecl) {
                    structDecl = FindInCache(ConstructGenericInfo(outerDecl, outerArgs))
                }
                if (let Some(structDeclValue) <- structDecl) {
                    wavePendingEdges.add((parentId, DiscoveryRef.Ready(structDeclValue)))
                    let memberDecl = ResolveMemberInInstantiatedStruct(outerDecl, outerArgs,
                        structDeclValue, targetDecl, true)
                    enqueueDirect(parentId, memberDecl, instTys, nextFrontier)
                    if ((let Some(implBaseTy) <- findImplBaseTy) && (let Some(funcDecl) <- (memberDecl as FuncDecl))) {
                        if (memberDecl.TestAttr(Attribute.GENERIC) ||
                            (!IsInDeclWithAttribute(memberDecl, Attribute.GENERIC) && isExposedAccess)) {
                            pendingImpls.add(WavePendingImpl(parentId, implBaseTy, funcDecl, instTys))
                        }
                    }
                } else {
                    enqueueDirect(parentId, outerDecl, outerArgs, nextFrontier)
                    pendingMembers.add(WavePendingMember(parentId, baseTy, targetDecl, instTys,
                        findImplBaseTy, isExposedAccess))
                }
            } else {
                enqueueDirect(parentId, targetDecl, instTys, nextFrontier)
                if ((let Some(implBaseTy) <- findImplBaseTy) && (let Some(funcDecl) <- (targetDecl as FuncDecl))) {
                    if (targetDecl.TestAttr(Attribute.GENERIC) ||
                        (!IsInDeclWithAttribute(targetDecl, Attribute.GENERIC) && isExposedAccess)) {
                        pendingImpls.add(WavePendingImpl(parentId, implBaseTy, funcDecl, instTys))
                    }
                }
            }
        }

        while (!scanFrontier.isEmpty() || !waveCloneBatch.isEmpty() || !pendingMembers.isEmpty() ||
            !pendingImpls.isEmpty() || deferredMaterializedIdx < deferredLocalMembers.size) {
            let nextFrontier = ArrayList<(Node, Option<Decl>)>()

            // Step 1: Parallel read-only scan of the current wave frontier.
            if (!scanFrontier.isEmpty()) {
                let count = scanFrontier.size
                let scanOutputs = Array<ArrayList<WaveScanItem>>(count, repeat: ArrayList<WaveScanItem>())
                let scanWidth = if (jobs > 1 && count > 1) {
                    if (count < jobs) { count } else { jobs }
                } else {
                    1
                }
                if (scanWidth <= 1) {
                    let state = InstantiationWalkState(tm, localVisits: true, policy: CurrentInstantiationPolicy())
                    for (i in 0..count) {
                        let (root, ctxOpt) = scanFrontier[i]
                        scanOutputs[i] = scanRootForWave(root, ctxOpt, state)
                    }
                } else {
                    let queue = TaskQueue(scanWidth)
                    let workers = ArrayList<TaskResult<TypeManager>>(scanWidth)
                    let basePolicy = CurrentInstantiationPolicy()
                    for (ordinal in 0..scanWidth) {
                        let state = InstantiationWalkState(tm.ForkForBodyLight(UInt64(ordinal)),
                            localVisits: true, policy: basePolicy.Fork())
                        workers.add(queue.AddTask<TypeManager>({ =>
                            for (i in ordinal..count : scanWidth) {
                                let (root, ctxOpt) = scanFrontier[i]
                                scanOutputs[i] = scanRootForWave(root, ctxOpt, state)
                            }
                            state.typeManager
                        }))
                    }
                    queue.RunAndWaitForAllTasksCompleted()
                    for (worker in workers) { tm.MergeBodyUsage(worker.get()) }
                }

                // Step 2: Deterministic wave-boundary demand deduplication.
                for (i in 0..count) {
                    let parentId = scanFrontier[i][0].objectId
                    for (item in scanOutputs[i]) {
                        match (item) {
                            case WaveScanItem.TypeCheck(ty) =>
                                processTypeCheck(parentId, ty, nextFrontier)
                            case WaveScanItem.DirectDecl(decl, instTys) =>
                                enqueueDirect(parentId, decl, instTys, nextFrontier)
                            case WaveScanItem.MemberRef(baseTy, targetDecl, instTys, outerOpt,
                                outerArgsOpt, findImplBaseTy, isExposedAccess) =>
                                resolveMemberAndImpl(parentId, baseTy, targetDecl, instTys, outerOpt,
                                    outerArgsOpt, findImplBaseTy, isExposedAccess, nextFrontier)
                        }
                    }
                }
                scanFrontier.clear()
            }

            // Step 3: Parallel clone & type instantiation for all unique decls in this wave.
            if (!waveCloneBatch.isEmpty()) {
                let batchSize = waveCloneBatch.size
                let clonedDecls = Array<Option<Decl>>(batchSize, repeat: None)
                let clonedRegs = Array<ArrayList<(Decl, Decl)>>(batchSize, repeat: ArrayList<(Decl, Decl)>())
                let cloneWidth = if (jobs > 1 && batchSize > 1) {
                    if (batchSize < jobs) { batchSize } else { jobs }
                } else {
                    1
                }
                if (cloneWidth <= 1) {
                    let policy = CurrentInstantiationPolicy()
                    for (k in 0..batchSize) {
                        let task = waveCloneBatch[k]
                        let regs = ArrayList<(Decl, Decl)>()
                        clonedDecls[k] = Some(InstantiateGenericDeclInWorker(
                            task.genericDecl, task.subst, pkg, tm, policy, regs))
                        clonedRegs[k] = regs
                    }
                } else {
                    let queue = TaskQueue(cloneWidth)
                    let workers = ArrayList<TaskResult<TypeManager>>(cloneWidth)
                    let basePolicy = CurrentInstantiationPolicy()
                    for (ordinal in 0..cloneWidth) {
                        let workerTm = tm.ForkForBodyLight(UInt64(ordinal))
                        let workerPolicy = basePolicy.Fork()
                        workers.add(queue.AddTask<TypeManager>({ =>
                            for (k in ordinal..batchSize : cloneWidth) {
                                let task = waveCloneBatch[k]
                                let regs = ArrayList<(Decl, Decl)>()
                                clonedDecls[k] = Some(InstantiateGenericDeclInWorker(
                                    task.genericDecl, task.subst, pkg, workerTm, workerPolicy, regs))
                                clonedRegs[k] = regs
                            }
                            workerTm
                        }))
                    }
                    queue.RunAndWaitForAllTasksCompleted()
                    for (worker in workers) { tm.MergeBodyUsage(worker.get()) }
                }

                // Step 4: Deterministic registration in exact wave order.
                let newlyClonedRoots = ArrayList<Node>()
                for (k in 0..batchSize) {
                    let task = waveCloneBatch[k]
                    let instantiatedDecl = clonedDecls[k].getOrThrow()
                    PartialInstantiation.RegisterInstantiations(clonedRegs[k])
                    cloneRecordsByInstId[instantiatedDecl.objectId] = (task.genericDecl, clonedRegs[k])
                    addInstantiationRecord(task.genericDecl, instantiatedDecl, task.subst, argsKey: task.argsKey)
                    if (!SameDecl(task.genericDecl, instantiatedDecl)) {
                        addDeclUnique(pkg.genericInstantiatedDecls, packageInstantiationIds, instantiatedDecl)
                        newlyClonedRoots.add(instantiatedDecl)
                        nextFrontier.add((instantiatedDecl, None))
                    }
                }
                for ((parentId, edgeRef) in wavePendingEdges) {
                    match (edgeRef) {
                        case DiscoveryRef.Ready(node) => addDiscoveryEdge(parentId, node)
                        case DiscoveryRef.Pending(taskIdx) =>
                            addDiscoveryEdge(parentId, clonedDecls[taskIdx].getOrThrow())
                    }
                }
                wavePendingEdges.clear()
                waveCloneBatch.clear()
                waveQueuedMap.clear()

                // Step 5: Parallel extendRecorder on newly cloned decls before next wave scan.
                if (!newlyClonedRoots.isEmpty()) {
                    let newlyExtendedTys = extendRecorder.RecordParallel(this, newlyClonedRoots, jobs)
                    // Re-check any previously seen concrete types whose used-extend set grew.
                    let rechecked = HashSet<Int64>()
                    for (extTy in newlyExtendedTys) {
                        if (rechecked.add(extTy.objectId) &&
                            instantiatedTypeDependencies.contains(extTy.objectId)) {
                            let usedCount = tm.FindTyUsedExtends(extTy)?.size ?? 0
                            if ((instantiatedTypeDependencies.get(extTy.objectId) ?? -1) < usedCount) {
                                enqueueUsedExtends(extTy.objectId, extTy, nextFrontier)
                            }
                        }
                    }
                }
            } else if (!wavePendingEdges.isEmpty()) {
                for ((parentId, edgeRef) in wavePendingEdges) {
                    if (let DiscoveryRef.Ready(node) <- edgeRef) {
                        addDiscoveryEdge(parentId, node)
                    }
                }
                wavePendingEdges.clear()
            }

            // Step 6: Resolve pending member & abstract-override demands against newly registered clones.
            if (!pendingMembers.isEmpty()) {
                let batch = pendingMembers.clone()
                pendingMembers.clear()
                for (req in batch) {
                    let targetOuterDecl = req.targetDecl.outerDecl.getOrThrow()
                    let declTy = GetDeclTy(targetOuterDecl).getOrThrow()
                    let promotedTys = promotion.Promote(req.baseTy, declTy)
                    let realStructTy = if (promotedTys.IsEmpty()) { TypeManager.GetInvalidTy() } else { promotedTys.values[0] }
                    if (realStructTy.HasInvalidTy() || realStructTy.HasGeneric()) {
                        enqueueDirect(req.parentId, req.targetDecl, req.instTys, nextFrontier)
                        continue
                    }
                    let outerArgs = tm.GetTypeArgs(realStructTy)
                    var structDecl = FindInCacheByArgs(targetOuterDecl, outerArgs, None)
                    if (let None <- structDecl) {
                        structDecl = FindInCache(ConstructGenericInfo(targetOuterDecl, outerArgs))
                    }
                    if (let None <- structDecl) {
                        InternalError("generic instantiation failed")
                        continue
                    }
                    let memberDecl = ResolveMemberInInstantiatedStruct(targetOuterDecl, outerArgs,
                        structDecl.getOrThrow(), req.targetDecl, true)
                    enqueueDirect(req.parentId, memberDecl, req.instTys, nextFrontier)
                    if ((let Some(implBaseTy) <- req.findImplBaseTy) &&
                        (let Some(funcDecl) <- (memberDecl as FuncDecl))) {
                        if (memberDecl.TestAttr(Attribute.GENERIC) ||
                            (!IsInDeclWithAttribute(memberDecl, Attribute.GENERIC) && req.isExposedAccess)) {
                            pendingImpls.add(WavePendingImpl(req.parentId, implBaseTy, funcDecl, req.instTys))
                        }
                    }
                }
            }
            if (!pendingImpls.isEmpty()) {
                let batch = pendingImpls.clone()
                pendingImpls.clear()
                for (req in batch) {
                    let implDecl = FindImplFuncForAbstractFunc(req.baseTy, req.funcDecl, req.baseTy, tm)
                    enqueueDirect(req.parentId, implDecl, req.instTys, nextFrontier)
                }
            }

            for (entry in nextFrontier) { scanFrontier.add(entry) }

            // Materialize deferred local-mode members once current wave drains.
            if (scanFrontier.isEmpty() && waveCloneBatch.isEmpty() && pendingMembers.isEmpty() &&
                pendingImpls.isEmpty() && deferredMaterializedIdx < deferredLocalMembers.size) {
                while (deferredMaterializedIdx < deferredLocalMembers.size) {
                    let (parent, member) = deferredLocalMembers[deferredMaterializedIdx]
                    parent.GetMemberDecls().add(member)
                    scanFrontier.add((member, Some(parent)))
                    deferredMaterializedIdx++
                }
            }
        }

        deferredLocalMembers.clear()
        deferredLocalMembersByParent.clear()
        reorderInstantiatedDeclsDFS(pkg, initialInstCount, discoveryEdges, cloneRecordsByInstId)
    }

    private func InstantiateReferencedGenericsInNode(root: Node, pkg: Package): Unit {
        let walker = Walker(root, instantiationWalkerID, visitPre: { node: Node =>
            CheckNodeInstantiation(node, pkg)
        }, visitPost: { node: Node =>
            PopStructContext(node)
        })
        let _ = walker.Walk()
    }

    private func CheckNodeInstantiation(node: Node, pkg: Package): VisitAction {
        // C++: GenericInstantiationManagerImpl.cpp:1131-1137.
        match (node.astKind) {
            case ASTKind.PACKAGE =>
                if (let Some(packageNode) <- (node as Package)) {
                    for (file in packageNode.files) { InstantiateReferencedGenericsInNode(file, pkg) }
                    return VisitAction.SKIP_CHILDREN
                }
            case _ => ()
        }
        let action = CheckVisitedNode(node)
        if (!action.isWalkChildren()) {
            return action
        }
        if (let Some(expr) <- (node as Expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                InstantiateReferencedGenericsInNode(desugar, pkg)
                return VisitAction.SKIP_CHILDREN
            }
        }
        instantiationState.curTriggerNode = node
        if (let Some(ty) <- node.GetTy()) {
            if (Ty.IsTyCorrect(ty) && !ty.HasIntersectionTy() && !ty.HasGeneric() &&
                RecordTypeDependencies(ty, ci.typeManager.FindTyUsedExtends(ty)?.size ?? 0)) {
                InstantiateGenericTysForMemoryLayout(ty, pkg)
                GenericTyExtendInstantiate(ty, pkg)
            }
        }
        match (node.astKind) {
            case ASTKind.REF_EXPR =>
                if (let Some(refExpr) <- (node as RefExpr)) {
                    GenericRefExprInstantiate(refExpr, pkg)
                    return VisitAction.SKIP_CHILDREN
                }
            case ASTKind.MEMBER_ACCESS =>
                if (let Some(memberAccess) <- (node as MemberAccess)) {
                    GenericMemberAccessInstantiate(memberAccess, pkg)
                    return VisitAction.SKIP_CHILDREN
                }
            case ASTKind.ARRAY_EXPR =>
                if (let Some(arrayExpr) <- (node as ArrayExpr)) { GenericArrayExprInstantiate(arrayExpr, pkg) }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (node as ArrayLit)) {
                    GenericArrayLitInstantiate(arrayLit, pkg)
                    return VisitAction.SKIP_CHILDREN
                }
            case ASTKind.REF_TYPE | ASTKind.QUALIFIED_TYPE =>
                if (let Some(typeNode) <- (node as Type)) {
                    GenericTypeInstantiate(typeNode, pkg)
                    return VisitAction.SKIP_CHILDREN
                }
            case _ =>
                if (let Some(typeNode) <- (node as Type)) { GenericTypeInstantiate(typeNode, pkg) }
        }
        return VisitAction.WALK_CHILDREN
    }

    func CheckVisitedNode(node: Node): VisitAction {
        return CheckVisitedNode(node, instantiationState, false)
    }

    internal func CheckVisitedNodeInState(node: Node, state: InstantiationWalkState): VisitAction {
        return CheckVisitedNode(node, state, false)
    }

    private func CheckVisitedNode(node: Node, state: InstantiationWalkState, checkGeneric: Bool): VisitAction {
        if (!checkGeneric && ci.diag.getOrThrow().GetErrorCount() != 0u64) {
            return VisitAction.STOP_NOW
        }
        if (!checkGeneric && node.TestAttr(Attribute.GENERIC)) {
            return VisitAction.SKIP_CHILDREN
        }
        match (node.astKind) {
            case ASTKind.GENERIC_PARAM_DECL | ASTKind.GENERIC_CONSTRAINT |
                ASTKind.PRIMARY_CTOR_DECL | ASTKind.MODIFIER => return VisitAction.SKIP_CHILDREN
            case ASTKind.FUNC_ARG =>
                if (node.TestAttr(Attribute.HAS_INITIAL)) { return VisitAction.SKIP_CHILDREN }
            case _ => ()
        }
        if (let Some(decl) <- (node as Decl)) {
            if (decl.astKind == ASTKind.CLASS_DECL && decl.identifier.Val().startsWith(BOX_DECL_PREFIX)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (NeedSwitchContext(decl)) {
                state.structContext.add(decl)
            }
        }
        return VisitAction.WALK_CHILDREN
    }

    func PopStructContext(node: Node): VisitAction {
        return PopStructContext(node, instantiationState)
    }

    internal func PopStructContextInState(node: Node, state: InstantiationWalkState): VisitAction {
        return PopStructContext(node, state)
    }

    private func PopStructContext(node: Node, state: InstantiationWalkState): VisitAction {
        let structContext = state.structContext
        if (let Some(decl) <- (node as Decl)) {
            if (!structContext.isEmpty() && NeedSwitchContext(decl) &&
                SameDecl(structContext[structContext.size - 1], decl)) {
                structContext.remove(at: structContext.size - 1)
            }
        }
        return VisitAction.KEEP_DECISION
    }

    func GetStructDeclByContext(): Option<Decl> {
        return GetStructDeclByContext(instantiationState)
    }

    internal func GetStructDeclByContextInState(state: InstantiationWalkState): Option<Decl> {
        return GetStructDeclByContext(state)
    }

    private func GetStructDeclByContext(state: InstantiationWalkState): Option<Decl> {
        let structContext = state.structContext
        if (structContext.isEmpty()) {
            return None
        }
        var decl: Option<Decl> = Some(structContext[structContext.size - 1])
        while (let Some(value) <- decl) {
            if (value.IsNominalDecl()) {
                return value
            }
            decl = value.outerDecl
        }
        return None
    }

    private func WalkNameReferenceTypeArguments(expr: NameReferenceExpr, pkg: Package): Unit {
        if (let Some(typeArguments) <- expr.GetTypeArgumentsOrNone()) {
            for (typeArg in typeArguments) {
                InstantiateReferencedGenericsInNode(typeArg, pkg)
            }
        }
    }

    private func RecordTypeDependencies(ty: Ty, usedExtCount: Int64): Bool {
        let key = ty.objectId
        if ((instantiatedTypeDependencies.get(key) ?? -1) >= usedExtCount) {
            return false
        }
        instantiatedTypeDependencies[key] = usedExtCount
        return true
    }

    private func GenericTyExtendInstantiate(ty: Ty, pkg: Package): Unit {
        let extends = ci.typeManager.FindTyUsedExtends(ty) ?? return ()
        // Recording a newly cloned body may append to this list during the
        // walk. Visit the original prefix and let later nodes detect growth.
        let count = extends.size
        RecordTypeDependencies(ty, count)
        for (i in 0..count) {
            let extendDecl = extends[i]
            if (!RequireInstantiation(extendDecl, eager: true)) {
                continue
            }
            let extendTy = GetDeclTy(extendDecl).getOrThrow()
            let promotedTys = promotion.Promote(ty, extendTy)
            CJC_ASSERT(!promotedTys.IsEmpty())
            if (!ci.typeManager.CheckExtendWithConstraint(ty, Some(extendDecl))) {
                continue
            }
            InstantiateGenericDeclWithInstTys(extendDecl,
                ci.typeManager.GetTypeArgs(promotedTys.values[0]), pkg)
        }
    }

    private func InstantiateGenericTysForMemoryLayout(ty: Ty, pkg: Package): Unit {
        if (ty.HasGeneric()) {
            return
        }
        for (arg in ty.typeArgs) {
            if (!arg.typeArgs.isEmpty()) {
                InstantiateGenericTysForMemoryLayout(arg, pkg)
            }
        }
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) {
            InstantiateGenericDeclWithInstTys(decl, ty.typeArgs, pkg)
        }
    }

    private func GenericRefExprInstantiate(refExpr: RefExpr, pkg: Package): Unit {
        WalkNameReferenceTypeArguments(refExpr, pkg)
        if (let Some(target) <- refExpr.GetTarget()) {
            if (target.astKind == ASTKind.GENERIC_PARAM_DECL || target.astKind == ASTKind.PACKAGE_DECL ||
                !Ty.IsTyCorrect(refExpr.GetTy())) {
                return
            }
            var targetDecl = GetRealTarget(target)
            if (targetDecl.IsBuiltIn() || !RequireInstantiation(targetDecl)) {
                return
            }
            let instTys = ArrayList<Ty>()
            if (let Some(instantiationTypes) <- refExpr.GetInstantiationTypesOrNone()) {
                for (ty in instantiationTypes) {
                    instTys.add(ty)
                }
            }
            if (IsClassOrEnumConstructor(targetDecl)) {
                targetDecl = target.outerDecl.getOrThrow()
                instTys.clear()
                if (let Some(refTy) <- refExpr.GetTy()) {
                    let constructorBaseTy =
                        if (let Some(funcTy) <- (refTy as FuncTy)) { funcTy.retTy } else { refTy }
                    for (arg in constructorBaseTy.typeArgs) {
                        instTys.add(arg)
                    }
                }
            }
            let needInstantiateParent = if (let Some(outerDecl) <- targetDecl.outerDecl) {
                outerDecl.IsNominalDecl() &&
                    (IsGenericInGenericStruct(targetDecl) || outerDecl.TestAttr(Attribute.GENERIC))
            } else {
                false
            }
            let structDecl = if (instantiationState.structContext.isEmpty()) { targetDecl.outerDecl } else { GetStructDeclByContext() }
            var baseTy: Option<Ty> = None
            if (!SameDeclOptions(structDecl, targetDecl.outerDecl)) {
                baseTy = GetDeclTy(structDecl.getOrThrow())
            }
            if (needInstantiateParent) {
                if (let Some(baseTyValue) <- baseTy) {
                    targetDecl = GetInstantiatedMemberTarget(baseTyValue, targetDecl)
                }
            }
            InstantiateGenericDeclWithInstTys(targetDecl, instTys, pkg)
            if (let Some(baseTyValue) <- baseTy) {
                if (let Some(funcDecl) <- (targetDecl as FuncDecl)) {
                    if (targetDecl.TestAttr(Attribute.GENERIC)) {
                        targetDecl = FindImplFuncForAbstractFunc(baseTyValue, funcDecl, baseTyValue, ci.typeManager)
                        InstantiateGenericDeclWithInstTys(targetDecl, instTys, pkg)
                    }
                }
            }
        }
    }

    private func GenericMemberAccessInstantiate(memberAccess: MemberAccess, pkg: Package): Unit {
        WalkNameReferenceTypeArguments(memberAccess, pkg)
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            InstantiateReferencedGenericsInNode(baseExpr, pkg)
        }
        if (let Some(target) <- memberAccess.GetTarget()) {
            if (target.astKind == ASTKind.PACKAGE_DECL || !Ty.IsTyCorrect(memberAccess.GetTy()) ||
                RealTestManager.IsMockAccessor(target)) {
                return
            }
            if (let None <- memberAccess.baseExpr) {
                return
            }
            var targetDecl = GetRealTarget(target)
            if (targetDecl.IsBuiltIn() || !RequireInstantiation(targetDecl)) {
                return
            }
            let instTys = ArrayList<Ty>()
            if (let Some(instantiationTypes) <- memberAccess.GetInstantiationTypesOrNone()) {
                for (ty in instantiationTypes) {
                    instTys.add(ty)
                }
            }
            if (IsClassOrEnumConstructor(targetDecl)) {
                targetDecl = targetDecl.outerDecl.getOrThrow()
                instTys.clear()
                if (let Some(memberTy) <- memberAccess.GetTy()) {
                    let constructorBaseTy =
                        if (let Some(funcTy) <- (memberTy as FuncTy)) { funcTy.retTy } else { memberTy }
                    for (arg in constructorBaseTy.typeArgs) {
                        instTys.add(arg)
                    }
                }
            }
            let needInstantiateParent = if (let Some(outerDecl) <- targetDecl.outerDecl) {
                outerDecl.IsNominalDecl() && memberAccess.baseExpr.getOrThrow().GetTy().isSome() &&
                    (IsGenericInGenericStruct(targetDecl) || outerDecl.TestAttr(Attribute.GENERIC))
            } else {
                false
            }
            if (needInstantiateParent) {
                let memberBaseTy = if (Ty.IsTyCorrect(memberAccess.matchedParentTy)) {
                    memberAccess.matchedParentTy.getOrThrow()
                } else {
                    memberAccess.baseExpr.getOrThrow().GetTy().getOrThrow()
                }
                targetDecl = GetInstantiatedMemberTarget(memberBaseTy, targetDecl)
            }
            InstantiateGenericDeclWithInstTys(targetDecl, instTys, pkg)
            let baseExprTy = memberAccess.baseExpr.getOrThrow().GetTy()
            if (!Ty.IsTyCorrect(baseExprTy)) {
                return
            }
            if (let Some(funcDecl) <- (targetDecl as FuncDecl)) {
                if (targetDecl.TestAttr(Attribute.GENERIC)) {
                    targetDecl = FindImplFuncForAbstractFunc(baseExprTy.getOrThrow(), funcDecl,
                        baseExprTy.getOrThrow(), ci.typeManager)
                    InstantiateGenericDeclWithInstTys(targetDecl, instTys, pkg)
                } else if (!IsInDeclWithAttribute(targetDecl, Attribute.GENERIC) && memberAccess.isExposedAccess) {
                    targetDecl = FindImplFuncForAbstractFunc(baseExprTy.getOrThrow(), funcDecl,
                        baseExprTy.getOrThrow(), ci.typeManager)
                    InstantiateGenericDeclWithInstTys(targetDecl, instTys, pkg)
                }
            }
        }
    }

    private func GenericTypeInstantiate(typeNode: Type, pkg: Package): Unit {
        if (!Ty.IsTyCorrect(typeNode.GetTy())) {
            return
        }
        if (let Some(ty) <- typeNode.GetTy()) {
            if (ty.HasGeneric() || ty.HasIntersectionTy()) {
                return
            }
            if (let Some(target) <- Ty.GetDeclPtrOfTy(ty)) {
                InstantiateGenericDeclWithInstTys(target, ty.typeArgs, pkg)
            }
        }
    }

    private func GenericArrayExprInstantiate(arrayExpr: ArrayExpr, pkg: Package): Unit {
        if (let Some(initFunc) <- arrayExpr.initFunc) {
            if (let Some(arrayTy) <- arrayExpr.GetTy()) {
                if (!arrayTy.IsArray()) {
                    return
                }
                InstantiateGenericDeclWithInstTys(initFunc, arrayTy.typeArgs, pkg)
            }
        }
    }

    private func GenericArrayLitInstantiate(arrayLit: ArrayLit, pkg: Package): Unit {
        for (child in arrayLit.children) {
            InstantiateReferencedGenericsInNode(child, pkg)
        }
        if (let Some(initFunc) <- arrayLit.initFunc) {
            if (let Some(arrayTy) <- arrayLit.GetTy()) {
                InstantiateGenericDeclWithInstTys(initFunc, arrayTy.typeArgs, pkg)
            }
        } else if (let Some(arrayTy) <- arrayLit.GetTy()) {
            if (let Some(target) <- Ty.GetDeclPtrOfTy(arrayTy)) {
                InstantiateGenericDeclWithInstTys(target, arrayTy.typeArgs, pkg)
            }
        }
    }

    private func MarkAndInstantiateSrcImportedDecl(keyDecl: Decl, rootDecl: Decl, pkg: Package): Unit {
        if (usedSrcImportedDecls.contains(keyDecl.objectId)) {
            return
        }
        usedSrcImportedDecls.add(keyDecl.objectId)
        InstantiateReferencedGenericsInNode(rootDecl, pkg)
    }

    // C++: GenericInstantiationManagerImpl.cpp:99-111.
    private func ClearUnusedSrcImportedDecls(pkg: Package): Unit {
        compactDecls(pkg.srcImportedNonGenericDecls, { decl =>
            let keep = decl.IsConst() || usedSrcImportedDecls.contains(decl.objectId)
            if (!keep) { decl.DisableAttr(Attribute.SRC_IMPORTED) }
            keep
        })
        compactDecls(pkg.inlineFuncDecls, { decl => decl.IsConst() || usedSrcImportedDecls.contains(decl.objectId) })
    }

    private func InstantiateSrcImportedDefaultParamDecls(decl: Decl, pkg: Package): Unit {
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (let Some(body) <- funcDecl.funcBody) {
                if (!body.paramLists.isEmpty()) {
                    for (param in body.paramLists[0].params) {
                        if (let Some(desugarDecl) <- param.desugarDecl) {
                            if (desugarDecl.TestAttr(Attribute.SRC_IMPORTED)) {
                                MarkAndInstantiateSrcImportedDecl(desugarDecl, desugarDecl, pkg)
                            }
                        }
                    }
                }
            }
        }
    }

    private func InstantiateGenericDeclWithInstTys(decl: Decl, instTys: ArrayList<Ty>, pkg: Package): Unit {
        let generalDecl = GetGeneralDecl(decl)
        if (ignoredInstantiationKind(generalDecl)) {
            return
        }
        if ((let None <- generalDecl.GetGeneric()) || !RequireInstantiation(generalDecl)) {
            if (!decl.TestAnyAttr(Attribute.IMPORTED, Attribute.GENERATED_TO_MOCK)) {
                return
            }
            InstantiateSrcImportedDefaultParamDecls(generalDecl, pkg)
            if (generalDecl.TestAttr(Attribute.SRC_IMPORTED)) {
                MarkAndInstantiateSrcImportedDecl(generalDecl, decl, pkg)
            }
            return
        }
        if ((let None <- generalDecl.GetGeneric()) || instTys.isEmpty() || Ty.ExistGeneric(instTys)) {
            return
        }
        if (FindInCacheByArgs(generalDecl, instTys, Some(pkg)).isSome()) {
            return
        }
        let genericInfo = ConstructGenericInfo(generalDecl, instTys)
        if (!genericInfo.gTyToTyMap.IsEmpty()) {
            let instantiated = GetInstantiatedDeclWithGenericInfo(genericInfo)
            if (let Some(declValue) <- instantiated) {
                let argsKey = ArgsCacheKey(generalDecl.objectId, instTys)
                if (!declInstantiationByArgsMap.contains(argsKey)) {
                    declInstantiationByArgsMap[argsKey] = declValue
                }
            }
        }
    }

    private func RearrangeReferences(pkg: Package): Unit {
        if (ci.diag.getOrThrow().GetErrorCount() != 0u64) { return }
        let tm = ci.typeManager
        let jobs = Int64(ci.globalOptions.GetJobs())
        let parallel = jobs > 1 && tm.CanForkForBody() && !HasPartialMemberReplacements()
        let serial = InstantiationWalkState(tm)
        if (!parallel) {
            for (decl in pkg.genericInstantiatedDecls) { RearrangeReferencesInNode(decl, serial) }
            for (file in pkg.files) { RearrangeReferencesInNode(file, serial) }
            for (decl in pkg.srcImportedNonGenericDecls) { RearrangeReferencesInNode(decl, serial) }
            return
        }

        // Clones own their syntax. Walk the source files afterward, and keep
        // imported roots from the same file together (inline members may nest).
        RearrangeGroups(IndependentRoots(pkg.genericInstantiatedDecls), jobs)
        if (pkg.semaTable.isSome()) {
            for (file in pkg.files) { RearrangeReferencesInNode(file, serial) }
        } else {
            RearrangeGroups(IndependentRoots(pkg.files), jobs)
        }
        let imported = ArrayList<ArrayList<Node>>()
        let byFile = HashMap<Int64, ArrayList<Node>>()
        for (decl in pkg.srcImportedNonGenericDecls) {
            let fileId = decl.curFile?.objectId ?? -1
            if (let Some(group) <- byFile.get(fileId)) {
                group.add(decl)
            } else {
                let group = ArrayList<Node>([decl])
                byFile[fileId] = group
                imported.add(group)
            }
        }
        RearrangeGroups(imported, jobs)
    }

    private func HasPartialMemberReplacements(): Bool {
        // This exceptional path updates a nominal declaration's member list
        // and the global clone registry, both shared by reference resolution.
        for ((_, group) in instantiatedDeclsMap) {
            for (decl in group.values) {
                if (!decl.IsNominalDecl()) { continue }
                for (member in decl.GetMemberDecls()) {
                    if (needsPartialMemberReplacement(member)) { return true }
                }
                if (let Some(enumDecl) <- (decl as EnumDecl)) {
                    for (ctor in enumDecl.constructors) {
                        if (needsPartialMemberReplacement(ctor)) { return true }
                    }
                }
            }
        }
        return false
    }

    private func IndependentRoots<T>(roots: ArrayList<T>): ArrayList<ArrayList<Node>> where T <: Node {
        let groups = ArrayList<ArrayList<Node>>(roots.size)
        let seen = HashSet<Int64>()
        for (root in roots) {
            if (seen.add(root.objectId)) { groups.add(ArrayList<Node>([root])) }
        }
        return groups
    }

    private func RearrangeGroups(groups: ArrayList<ArrayList<Node>>, jobs: Int64): Unit {
        let width = if (groups.size < jobs) { groups.size } else { jobs }
        let tm = ci.typeManager
        if (width <= 1) {
            let state = InstantiationWalkState(tm)
            for (group in groups) {
                for (root in group) { RearrangeReferencesInNode(root, state) }
            }
            return
        }
        let queue = TaskQueue(width)
        let workers = ArrayList<TaskResult<TypeManager>>(width)
        let basePolicy = CurrentInstantiationPolicy()
        for (ordinal in 0..width) {
            let state = InstantiationWalkState(tm.ForkForBodyLight(UInt64(ordinal)), localVisits: true,
                policy: basePolicy.Fork())
            workers.add(queue.AddTask<TypeManager>({ =>
                for (i in ordinal..groups.size : width) {
                    for (root in groups[i]) { RearrangeReferencesInNode(root, state) }
                }
                state.typeManager
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (worker in workers) { tm.MergeBodyUsage(worker.get()) }
    }

    private func RearrangeReferencesInNode(root: Node, state: InstantiationWalkState): Unit {
        if (!state.localVisits) {
            let walker = Walker(root, rearrangeWalkerID, visitPre: { node: Node =>
                CheckNodeRearrangement(node, state)
            }, visitPost: { node: Node =>
                PopStructContext(node, state)
            })
            let _ = walker.Walk()
            return
        }
        // A fresh local-visits walker per root needed a second, state-wide set to skip nodes an
        // earlier root had reached, so every node was hashed and stored twice. Reusing the state's
        // walker makes its own set that state-wide record: a node reached again is dropped by
        // WalkNode before either callback runs, which is what the second set arranged.
        if (let Some(shared) <- state.rearrangeWalker) {
            let _ = shared.WalkNode(root)
            return
        }
        let created = Walker(root, localVisits: true, visitPre: { node: Node =>
            CheckNodeRearrangement(node, state)
        }, visitPost: { node: Node =>
            PopStructContext(node, state)
        })
        state.rearrangeWalker = Some(created)
        let _ = created.WalkNode(root)
    }

    private func CheckNodeRearrangement(node: Node, state: InstantiationWalkState): VisitAction {
        let action = CheckVisitedNode(node, state, true)
        if (!action.isWalkChildren()) { return action }
        if ((let Some(expr) <- (node as Expr)) && (let Some(desugar) <- expr.desugarExpr)) {
            RearrangeReferencesInNode(desugar, state)
            ClearInstTysIsNeeded(node)
            return VisitAction.SKIP_CHILDREN
        }
        match (node.astKind) {
            case ASTKind.CALL_EXPR =>
                if (let Some(value) <- (node as CallExpr)) { RearrangeCallExprReference(value, state) }
            case ASTKind.REF_EXPR =>
                if (let Some(value) <- (node as RefExpr)) { RearrangeRefExprReference(value, state) }
            case ASTKind.MEMBER_ACCESS =>
                if (let Some(value) <- (node as MemberAccess)) { RearrangeMemberAccessReference(value, state) }
            case ASTKind.ARRAY_EXPR =>
                if (let Some(value) <- (node as ArrayExpr)) { RearrangeArrayExprReference(value, state) }
            case ASTKind.ARRAY_LIT =>
                if (let Some(value) <- (node as ArrayLit)) { RearrangeArrayLitReference(value, state) }
            case ASTKind.FUNC_BODY =>
                if (let Some(value) <- (node as FuncBody)) { RearrangeFuncBodyReference(value, state) }
            case ASTKind.REF_TYPE | ASTKind.QUALIFIED_TYPE =>
                if (let Some(typeNode) <- (node as Type)) {
                    RearrangeTypeReference(typeNode, state)
                    return VisitAction.SKIP_CHILDREN
                }
            case _ =>
                if (let Some(typeNode) <- (node as Type)) {
                    RearrangeTypeReference(typeNode, state)
                } else if (let Some(pattern) <- (node as Pattern)) {
                    UpdateTypePatternMatchResult(pattern, state.typeManager)
                }
        }
        return VisitAction.WALK_CHILDREN
    }

    private func ClearInstTysIsNeeded(node: Node): Unit {
        if (let Some(refExpr) <- (node as RefExpr)) {
            if (let Some(target) <- refExpr.GetTarget()) {
                if (TargetNoLongerGeneric(target)) {
                    refExpr.ClearInstantiationTypes()
                    if (target.astKind != ASTKind.TYPE_ALIAS_DECL) {
                        if (let Some(targetTy) <- target.GetTy()) {
                            refExpr.SetTy(targetTy)
                        }
                    }
                }
            }
        } else if (let Some(memberAccess) <- (node as MemberAccess)) {
            if (let Some(target) <- memberAccess.GetTarget()) {
                if (TargetNoLongerGeneric(target)) {
                    memberAccess.ClearInstantiationTypes()
                    if (target.astKind != ASTKind.TYPE_ALIAS_DECL) {
                        if (let Some(targetTy) <- target.GetTy()) {
                            memberAccess.SetTy(targetTy)
                        }
                    }
                }
            }
        } else if (let Some(callExpr) <- (node as CallExpr)) {
            if (let Some(desugarExpr) <- callExpr.desugarExpr) {
                if (let Some(desugarTy) <- desugarExpr.GetTy()) {
                    if (!desugarTy.HasGeneric()) {
                        if (let Some(callBaseFunc) <- callExpr.baseFunc) {
                            if (let Some(nameRefExpr) <- (callBaseFunc as NameReferenceExpr)) {
                                nameRefExpr.ClearInstantiationTypes()
                                return
                            }
                        }
                    }
                }
            }
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                ClearInstTysIsNeeded(baseFunc)
            }
        }
    }

    private func TargetNoLongerGeneric(target: Decl): Bool {
        if (target.TestAnyAttr(Attribute.INTRINSIC, Attribute.GENERIC)) {
            return false
        }
        if (let Some(targetTy) <- target.GetTy()) {
            return Ty.IsTyCorrect(targetTy) && !targetTy.HasGeneric()
        }
        return false
    }

    private func RearrangeCallExprReference(callExpr: CallExpr, state: InstantiationWalkState): Unit {
        if (let Some(baseFunc) <- callExpr.baseFunc) {
            if (baseFunc.IsReferenceExpr()) {
                RearrangeReferencesInNode(baseFunc, state)
                if (let Some(target) <- baseFunc.GetTarget()) {
                    if (let Some(funcDecl) <- (target as FuncDecl)) {
                        callExpr.resolvedFunction = funcDecl
                        if (let Some(targetTy) <- target.GetTy()) {
                            if (!targetTy.HasGeneric() && !targetTy.IsGeneric()) {
                                let funcTy = (targetTy as FuncTy).getOrThrow()
                                callExpr.SetTy(funcTy.retTy)
                                UpdateDynamicThisCallTy(callExpr)
                            }
                        }
                    }
                }
            }
        }
    }

    private func UpdateDynamicThisCallTy(callExpr: CallExpr): Unit {
        if (let Some(callTy) <- callExpr.GetTy()) {
            if (let Some(_) <- (callTy as ClassThisTy)) {
                if (let Some(baseFunc) <- callExpr.baseFunc) {
                    if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                        if (let Some(baseExpr) <- memberAccess.baseExpr) {
                            if (let Some(baseTy) <- baseExpr.GetTy()) {
                                callExpr.SetTy(baseTy)
                            }
                        }
                    }
                }
            }
        }
    }

    private func GetInstantiatedTarget(baseTy: Ty, target: Decl, instTys: ArrayList<Ty>,
        upperTy: Option<Ty>, state: InstantiationWalkState): Decl {
        let genericDecl = GetGeneralDecl(target)
        if (genericDecl.IsBuiltIn()) {
            return target
        }
        if (genericDecl.IsNominalDecl() || (let None <- genericDecl.outerDecl) ||
            !genericDecl.outerDecl.getOrThrow().IsNominalDecl()) {
            if ((let None <- genericDecl.GetGeneric()) || !genericDecl.TestAttr(Attribute.GENERIC)) {
                return genericDecl
            }
            if (let Some(instantiatedDecl) <- FindInCacheOrByArgs(genericDecl, instTys, None)) {
                return instantiatedDecl
            }
            return target
        }
        let targetBase = if (Ty.IsTyCorrect(upperTy) && !upperTy.getOrThrow().HasGeneric()) {
            upperTy.getOrThrow()
        } else {
            baseTy
        }
        let instantiatedMember = GetInstantiatedMemberTarget(targetBase, genericDecl, rearrangeState: state)
        var decl: Option<Decl> = if (instantiatedMember.TestAttr(Attribute.GENERIC)) {
            FindInCacheOrByArgs(instantiatedMember, instTys, None)
        } else {
            Some(instantiatedMember)
        }
        if (let Some(declValue) <- decl) {
            if (let Some(funcDecl) <- (declValue as FuncDecl)) {
                let implDecl = FindImplFuncForAbstractFunc(baseTy, funcDecl, targetBase, state.typeManager)
                if (implDecl.TestAttr(Attribute.GENERIC)) {
                    decl = FindInCacheOrByArgs(implDecl, instTys, None)
                } else {
                    decl = implDecl
                }
            }
        }
        if (let Some(declValue) <- decl) {
            return declValue
        }
        return target
    }

    private func RearrangeRefExprReference(refExpr: RefExpr, state: InstantiationWalkState): Unit {
        if (!Ty.IsTyCorrect(refExpr.GetTy())) {
            return
        }
        if (let Some(target) <- refExpr.GetTarget()) {
            if (ignoredInstantiationKind(target) || !state.policy.RequireInstantiation(target)) {
                return
            }
            var baseTy = refExpr.GetTy()
            var instTys = if (refExpr.isThis || refExpr.isSuper) {
                if (let Some(ty) <- baseTy) { ty.typeArgs } else { emptyTyList }
            } else {
                refExpr.GetInstantiationTypesOrNone() ?? emptyTyList
            }
            if (IsClassOrEnumConstructor(target)) {
                if (let Some(currentBaseTy) <- baseTy) {
                    baseTy = if (let Some(funcTy) <- (currentBaseTy as FuncTy)) { Some(funcTy.retTy) } else { baseTy }
                    instTys = baseTy.getOrThrow().typeArgs
                }
            } else if (!state.structContext.isEmpty()) {
                if (let Some(structDecl) <- GetStructDeclByContext(state)) {
                    baseTy = GetDeclTy(structDecl)
                }
            }
            refExpr.ref.target = GetInstantiatedTarget(baseTy.getOrThrow(), target, instTys,
                refExpr.matchedParentTy, state)
            ClearInstTysIsNeeded(refExpr)
        }
    }

    private func RearrangeMemberAccessReference(memberAccess: MemberAccess, state: InstantiationWalkState): Unit {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            RearrangeReferencesInNode(baseExpr, state)
        }
        if (!Ty.IsTyCorrect(memberAccess.GetTy())) {
            return
        }
        if (let Some(target) <- memberAccess.GetTarget()) {
            if (ignoredInstantiationKind(target)) {
                return
            }
            var baseTy = GetMemberBaseTy(memberAccess)
            var instTys = memberAccess.GetInstantiationTypesOrNone() ?? emptyTyList
            if (IsClassOrEnumConstructor(target)) {
                if (let Some(currentBaseTy) <- baseTy) {
                    baseTy = if (let Some(funcTy) <- (currentBaseTy as FuncTy)) { Some(funcTy.retTy) } else { baseTy }
                    instTys = baseTy.getOrThrow().typeArgs
                }
            }
            memberAccess.target = GetInstantiatedTarget(baseTy.getOrThrow(), target, instTys,
                memberAccess.matchedParentTy, state)
            ClearInstTysIsNeeded(memberAccess)
        }
    }

    private func RearrangeTypeReference(typeNode: Type, state: InstantiationWalkState): Unit {
        if (!Ty.IsTyCorrect(typeNode.GetTy())) {
            return
        }
        if (let Some(typeTy) <- typeNode.GetTy()) {
            if (typeTy.HasGeneric() || typeTy.HasIntersectionTy()) {
                return
            }
            if (let Some(target) <- Ty.GetDeclPtrOfTy(typeTy)) {
                let instantiatedDecl = GetInstantiatedTarget(typeTy, target, typeTy.typeArgs, None, state)
                if (let Some(refType) <- (typeNode as RefType)) {
                    refType.ref.target = instantiatedDecl
                } else if (let Some(qualifiedType) <- (typeNode as QualifiedType)) {
                    qualifiedType.target = instantiatedDecl
                }
            }
        }
    }

    private func RearrangeArrayExprReference(arrayExpr: ArrayExpr, state: InstantiationWalkState): Unit {
        if (let Some(initFunc) <- arrayExpr.initFunc) {
            if (let Some(arrayTy) <- arrayExpr.GetTy()) {
                if (Ty.IsTyCorrect(arrayTy)) {
                    if (let Some(target) <- FindInCacheOrByArgs(initFunc,
                        state.typeManager.GetTypeArgs(arrayTy), None)) {
                        arrayExpr.initFunc = (target as FuncDecl).getOrThrow()
                    }
                }
            }
        }
    }

    private func RearrangeArrayLitReference(arrayLit: ArrayLit, state: InstantiationWalkState): Unit {
        if (let Some(initFunc) <- arrayLit.initFunc) {
            if (let Some(arrayTy) <- arrayLit.GetTy()) {
                if (let Some(target) <- (GetInstantiatedTarget(arrayTy, initFunc, arrayTy.typeArgs, None, state) as FuncDecl)) {
                    arrayLit.initFunc = target
                }
            }
        }
    }

    private func RearrangeFuncBodyReference(funcBody: FuncBody, state: InstantiationWalkState): Unit {
        if (state.structContext.isEmpty()) {
            return
        }
        let contextDecl = GetStructDeclByContext(state).getOrThrow()
        let baseTy = GetDeclTy(contextDecl).getOrThrow()
        if (let Some(parentClassLike) <- funcBody.parentClassLike) {
            funcBody.parentClassLike =
                (GetInstantiatedTarget(baseTy, parentClassLike, baseTy.typeArgs, None, state) as ClassLikeDecl).getOrThrow()
        } else if (let Some(parentStruct) <- funcBody.parentStruct) {
            funcBody.parentStruct =
                (GetInstantiatedTarget(baseTy, parentStruct, baseTy.typeArgs, None, state) as StructDecl).getOrThrow()
        } else if (let Some(parentEnum) <- funcBody.parentEnum) {
            funcBody.parentEnum =
                (GetInstantiatedTarget(baseTy, parentEnum, baseTy.typeArgs, None, state) as EnumDecl).getOrThrow()
        }
    }

    private func UpdateTypePatternMatchResult(pattern: Pattern, tm: TypeManager): Unit {
        if (!Ty.IsTyCorrect(pattern.GetTy())) {
            return
        }
        if (let Some(tuplePattern) <- (pattern as TuplePattern)) {
            if (let Some(patternTy) <- tuplePattern.GetTy()) {
                if (let Some(tupleTy) <- (patternTy as TupleTy)) {
                    UpdateChildTypePatterns(tupleTy.typeArgs, tuplePattern.patterns, tm)
                }
            }
        } else if (let Some(enumPattern) <- (pattern as EnumPattern)) {
            if (let Some(constructor) <- enumPattern.constructor) {
                if (let Some(constructorTy) <- constructor.GetTy()) {
                    if (let Some(funcTy) <- (constructorTy as FuncTy)) {
                        UpdateChildTypePatterns(funcTy.paramTys, enumPattern.patterns, tm)
                    }
                }
            }
        } else if (let Some(ctxExpr) <- pattern.ctxExpr) {
            if (let Some(ctxTy) <- ctxExpr.GetTy()) {
                UpdateTypePattern(ctxTy, pattern, tm)
            }
        }
    }

    private func UpdateChildTypePatterns(targetTys: ArrayList<Ty>, patterns: ArrayList<Pattern>, tm: TypeManager): Unit {
        let limit = if (targetTys.size < patterns.size) { targetTys.size } else { patterns.size }
        for (idx in 0..limit) {
            UpdateTypePattern(targetTys[idx], patterns[idx], tm)
        }
    }

    private func UpdateTypePattern(targetTy: Ty, pattern: Pattern, tm: TypeManager): Unit {
        if (let Some(typePattern) <- (pattern as TypePattern)) {
            if (typePattern.matchBeforeRuntime) {
                return
            }
            if (let Some(typeNode) <- typePattern.typeNode) {
                if (let Some(patternTy) <- typeNode.GetTy()) {
                    typePattern.matchBeforeRuntime =
                        tm.IsSubtype(targetTy, patternTy, implicitBoxed: true, allowOptionBox: false)
                    typePattern.needRuntimeTypeCheck =
                        !typePattern.matchBeforeRuntime && IsNeedRuntimeCheck(tm, targetTy, patternTy)
                }
            }
        }
    }

    private func GetMemberBaseTy(memberAccess: MemberAccess): Option<Ty> {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(baseTy) <- baseExpr.GetTy()) {
                if (Ty.IsTyCorrect(baseTy)) {
                    return baseTy
                }
            }
        }
        return memberAccess.GetTy()
    }

}
