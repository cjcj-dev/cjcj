package cjcj::sema.GenericInstantiation

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.Desugar.AfterTypeCheck.IsNeedRuntimeCheck
import cjcj::sema.Test.TestManager as RealTestManager
import cjcj::utils.{BOX_DECL_PREFIX, CJC_ASSERT, GetRootPackageName, InternalError, ProfileRecorder, TaskQueue, TaskResult}

// C++ src/Sema/GenericInstantiation/GenericInstantiationManagerImpl.cpp:91-97.
internal func ValidateAndUnsetBoxStatus(pkg: Package, jobs: Int64, validate: () -> Unit,
    validatePartition!: Option<(Package) -> Bool> = None): Unit {
    try (recorder = ProfileRecorder("GenericInstantiatePackage", "ValidateUsedNodesAndUnsetBoxStatus")) {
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

private func ValidateBoxPartitions(pkg: Package, jobs: Int64, check: (Package) -> Bool,
    replayDiagnostics: () -> Unit): Bool {
    // Validation writes traversal IDs. Route all entries for a given file to
    // the same worker even if a declaration also appears as a package root.
    let byFile = HashMap<Int64, Int64>()
    let partitions = ArrayList<Package>()
    let partitionFor = { file: File =>
        if (let Some(idx) <- byFile.get(file.objectId)) { return partitions[idx] }
        let idx = byFile.size % jobs
        if (idx == partitions.size) {
            let part = Package()
            part.begin = pkg.begin
            part.end = pkg.end
            part.CloneAttrs(pkg)
            partitions.add(part)
        }
        byFile[file.objectId] = idx
        partitions[idx]
    }
    for (decl in pkg.genericInstantiatedDecls) {
        let file = decl.curFile ?? return false
        partitionFor(file).genericInstantiatedDecls.add(decl)
    }
    for (file in pkg.files) { partitionFor(file).files.add(file) }
    for (decl in pkg.srcImportedNonGenericDecls) {
        let file = decl.curFile ?? return false
        partitionFor(file).srcImportedNonGenericDecls.add(decl)
    }
    if (partitions.size <= 1) { return false }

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
private func PerformUpdateAttrDuringClone(genericNode: Node, clonedNode: Node, pkg: Package): Unit {
    if (let None <- (clonedNode as Decl)) {
        return
    }
    let clonedDecl = (clonedNode as Decl).getOrThrow()
    let genericDecl = (genericNode as Decl).getOrThrow()
    clonedDecl.moduleName = GetRootPackageName(pkg.fullPackageName)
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

private func updateInstantiatedDeclsLinkage(pkg: Package): Unit {
    for (decl in pkg.genericInstantiatedDecls) {
        let walker = Walker(decl, visitPre: { node: Node =>
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                funcDecl.linkage = Linkage.INTERNAL
            }
            VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }
}

private func needsPartialMemberReplacement(member: Decl): Bool {
    return member.TestAttr(Attribute.GENERIC) && member.TestAttr(Attribute.GENERIC_INSTANTIATED) &&
        member.TestAttr(Attribute.UNREACHABLE)
}

private func ignoredInstantiationKind(decl: Decl): Bool {
    return decl.astKind == ASTKind.TYPE_ALIAS_DECL || decl.astKind == ASTKind.BUILTIN_DECL ||
        decl.astKind == ASTKind.GENERIC_PARAM_DECL || decl.astKind == ASTKind.PACKAGE_DECL
}

private class InstantiationWalkState {
    let typeManager: TypeManager
    let promotion: Promotion
    let structContext = ArrayList<Decl>()
    let rearrangeVisited: Option<HashSet<Int64>>
    var skippedRearrangeVisit: Bool = false
    var curTriggerNode: Option<Node> = None

    init(typeManager: TypeManager, localVisits!: Bool = false) {
        this.typeManager = typeManager
        promotion = Promotion(typeManager)
        rearrangeVisited = if (localVisits) { Some(HashSet<Int64>()) } else { None }
    }
}

class GenericInstantiationManagerImpl {
    private var ci: CompilerInstance
    private let declInstantiationByTypeMap: HashMap<SubstitutionCacheKey, ArrayList<GenericInstantiationRecord>> =
        HashMap<SubstitutionCacheKey, ArrayList<GenericInstantiationRecord>>()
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
        instantiationState = InstantiationWalkState(ci.typeManager)
        promotion = instantiationState.promotion
        extendRecorder = InstantiatedExtendRecorder(ci.typeManager, promotion)
        SetOptLevel(ci.globalOptions)
    }

    func SetTestManager(tm: RealTestManager): Unit {
        testManager = Some(tm)
    }

    public func GenericInstantiatePackage(pkg: Package, resetGlobalState!: Bool = true): Unit {
        let _ = resetGlobalState
        SetOptLevel(ci.globalOptions)
        PartialInstantiation.ResetGlobalMap()
        BeginPackage(pkg)
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "RecordExtend")) {
            extendRecorder.Record(this, pkg)
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "instantiate")) {
            for (decl in pkg.genericInstantiatedDecls) {
                collectExistingInstantiation(decl)
            }
            InstantiateReferencedGenerics(pkg)
            MaterializeDeferredLocalMembers(pkg)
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
            RecoverDesugarForBuiltIn()
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "UpdateInstantiatedDeclsLinkage")) {
            updateInstantiatedDeclsLinkage(pkg)
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "ClearImportedUnusedInstantiatedDecls")) {
            ClearImportedUnusedInstantiatedDecls()
        }
        try (recorder = ProfileRecorder("GenericInstantiatePackage", "UpdateInstantiatedExtendMap")) {
            updateInstantiatedExtendMap(ci.typeManager, pkg)
        }
        if (ci.diag.getOrThrow().GetErrorCount() == 0u64) {
            ValidateAndUnsetBoxStatus(pkg, Int64(ci.globalOptions.GetJobs()),
                { => ValidateUsedNodes(ci.diag.getOrThrow(), pkg) },
                validatePartition: { part => ValidateUsedNodes(part) })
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
        OverrideFunctionResolver.ClearCache()
        BuildAbstractFuncMap()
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
        let cloned = PartialInstantiation.Instantiate(member, { from: Node, to: Node =>
            types.UpdateNode(from, to)
            PerformUpdateAttrDuringClone(from, to, pkg)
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
        let genericInfo = ConstructGenericInfo(targetOuterDecl, state.typeManager.GetTypeArgs(realStructTy))
        var structDecl = FindInCache(genericInfo)
        if (!inRearrange && (let None <- structDecl) && (let Some(triggerNode) <- state.curTriggerNode) &&
            triggerNode.visitedByWalkerID == instantiationWalkerID) {
            structDecl = GetInstantiatedDeclWithGenericInfo(genericInfo)
        }
        let realMemberDecl = GetRealMemberDecl(target)
        let targetToFind = realMemberDecl.decl
        let foundIndex = membersIndexMap.get(targetToFind.objectId)
        if ((let None <- structDecl) || (let None <- foundIndex)) {
            if (!inRearrange) {
                InternalError("generic instantiation failed")
            }
            return target
        }
        let structDeclValue = structDecl.getOrThrow()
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
                member = ReinstantiatedPartialMemberDecl(genericInfo, structDeclValue, targetToFind, index)
            }
            return GetUsedMemberDecl(member, realMemberDecl.isGetter)
        }
        if (!inRearrange && IsDeferredLocalFrozenMember(targetToFind) && RequireInstantiation(targetToFind)) {
            let member = QueueDeferredLocalMember(genericInfo, structDeclValue, targetToFind)
            return GetUsedMemberDecl(member, realMemberDecl.isGetter)
        }
        return target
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

    private func RecoverDesugarForBuiltIn(): Unit {
        if (let Some(pkg) <- curPkg) {
            for (decl in pkg.genericInstantiatedDecls) {
                let walker = Walker(decl, visitPost: { node: Node =>
                    if (let Some(callExpr) <- (node as CallExpr)) {
                        if (let Some(funcDecl) <- callExpr.resolvedFunction) {
                            if (let Some(outerDecl) <- funcDecl.outerDecl) {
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
                                if (let Some(funcTyValue) <- funcTy) {
                                    if (let Some(thisTyValue) <- thisTy) {
                                        if (funcTyValue.paramTys.size == 1 &&
                                            IsBuiltinBinaryExpr(funcDecl.op, thisTyValue, funcTyValue.paramTys[0])) {
                                            RecoverBuiltinBinaryCall(callExpr, funcDecl.op)
                                        } else if (funcTyValue.paramTys.isEmpty() &&
                                            IsBuiltinUnaryExpr(funcDecl.op, thisTyValue)) {
                                            RecoverBuiltinUnaryCall(callExpr, funcDecl.op)
                                        }
                                        return VisitAction.SKIP_CHILDREN
                                    }
                                }
                            }
                        }
                    }
                    return VisitAction.WALK_CHILDREN
                })
                let _ = walker.Walk()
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



    public func InstantiateGenericDecl(decl: Decl, typeMapping: TypeSubst, pkg: Package): Decl {
        if (typeMapping.IsEmpty()) {
            return decl
        }
        let types = CloneTypeInstantiator(ci.typeManager, typeMapping, buildCloneGenericToGenericMap(decl))
        let cloned = PartialInstantiation.Instantiate(decl, { source: Node, target: Node =>
            types.UpdateNode(source, target)
            PerformUpdateAttrDuringClone(source, target, pkg)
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

    private func addInstantiationRecord(genericDecl: Decl, instantiatedDecl: Decl, subst: TypeSubst): Unit {
        let key = SubstitutionCacheKey(genericDecl.objectId, subst)
        let existing = declInstantiationByTypeMap.get(key)
        if (let Some(entries) <- existing) {
            for (entry in entries) {
                if (SameDecl(entry.instantiatedDecl, instantiatedDecl)) { return }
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
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) {
            InstantiateGenericDeclWithInstTys(decl, copyTypeArgs(Some(ty)), pkg)
        }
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
            InstantiateGenericDeclWithInstTys(decl, copyTypeArgs(Some(ty)), pkg)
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
                InstantiateGenericDeclWithInstTys(target, copyTypeArgs(Some(ty)), pkg)
            }
        }
    }

    private func GenericArrayExprInstantiate(arrayExpr: ArrayExpr, pkg: Package): Unit {
        if (let Some(initFunc) <- arrayExpr.initFunc) {
            if (let Some(arrayTy) <- arrayExpr.GetTy()) {
                if (!arrayTy.IsArray()) {
                    return
                }
                InstantiateGenericDeclWithInstTys(initFunc, copyTypeArgs(Some(arrayTy)), pkg)
            }
        }
    }

    private func GenericArrayLitInstantiate(arrayLit: ArrayLit, pkg: Package): Unit {
        for (child in arrayLit.children) {
            InstantiateReferencedGenericsInNode(child, pkg)
        }
        if (let Some(initFunc) <- arrayLit.initFunc) {
            if (let Some(arrayTy) <- arrayLit.GetTy()) {
                InstantiateGenericDeclWithInstTys(initFunc, copyTypeArgs(Some(arrayTy)), pkg)
            }
        } else if (let Some(arrayTy) <- arrayLit.GetTy()) {
            if (let Some(target) <- Ty.GetDeclPtrOfTy(arrayTy)) {
                InstantiateGenericDeclWithInstTys(target, copyTypeArgs(Some(arrayTy)), pkg)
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
        let genericInfo = ConstructGenericInfo(generalDecl, instTys)
        if (!genericInfo.gTyToTyMap.IsEmpty()) {
            let _ = GetInstantiatedDeclWithGenericInfo(genericInfo)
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
        for (ordinal in 0..width) {
            let state = InstantiationWalkState(tm.ForkForBodyLight(UInt64(ordinal)), localVisits: true)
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
        let walker = if (let Some(visited) <- state.rearrangeVisited) {
            if (root.astKind != ASTKind.MODIFIER && visited.contains(root.objectId)) { return }
            Walker(root, localVisits: true, visitPre: { node: Node =>
                if (node.astKind != ASTKind.MODIFIER && !visited.add(node.objectId)) {
                    state.skippedRearrangeVisit = true
                    return VisitAction.SKIP_CHILDREN
                }
                CheckNodeRearrangement(node, state)
            }, visitPost: { node: Node =>
                if (state.skippedRearrangeVisit) {
                    state.skippedRearrangeVisit = false
                    return VisitAction.KEEP_DECISION
                }
                PopStructContext(node, state)
            })
        } else {
            Walker(root, rearrangeWalkerID, visitPre: { node: Node =>
                CheckNodeRearrangement(node, state)
            }, visitPost: { node: Node =>
                PopStructContext(node, state)
            })
        }
        let _ = walker.Walk()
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
            if (let Some(instantiatedDecl) <- FindInCache(ConstructGenericInfo(genericDecl, instTys))) {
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
            FindInCache(ConstructGenericInfo(instantiatedMember, instTys))
        } else {
            Some(instantiatedMember)
        }
        if (let Some(declValue) <- decl) {
            if (let Some(funcDecl) <- (declValue as FuncDecl)) {
                let implDecl = FindImplFuncForAbstractFunc(baseTy, funcDecl, targetBase, state.typeManager)
                if (implDecl.TestAttr(Attribute.GENERIC)) {
                    decl = FindInCache(ConstructGenericInfo(implDecl, instTys))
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
            if (ignoredInstantiationKind(target) || !RequireInstantiation(target)) {
                return
            }
            var baseTy = refExpr.GetTy()
            let instTys = ArrayList<Ty>()
            if (refExpr.isThis || refExpr.isSuper) {
                for (arg in copyTypeArgs(baseTy)) {
                    instTys.add(arg)
                }
            } else {
                if (let Some(instantiationTypes) <- refExpr.GetInstantiationTypesOrNone()) {
                    for (arg in instantiationTypes) {
                        instTys.add(arg)
                    }
                }
            }
            if (IsClassOrEnumConstructor(target)) {
                if (let Some(currentBaseTy) <- baseTy) {
                    baseTy = if (let Some(funcTy) <- (currentBaseTy as FuncTy)) { Some(funcTy.retTy) } else { baseTy }
                    instTys.clear()
                    for (arg in baseTy.getOrThrow().typeArgs) {
                        instTys.add(arg)
                    }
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
            let instTys = ArrayList<Ty>()
            if (let Some(instantiationTypes) <- memberAccess.GetInstantiationTypesOrNone()) {
                for (arg in instantiationTypes) {
                    instTys.add(arg)
                }
            }
            if (IsClassOrEnumConstructor(target)) {
                if (let Some(currentBaseTy) <- baseTy) {
                    baseTy = if (let Some(funcTy) <- (currentBaseTy as FuncTy)) { Some(funcTy.retTy) } else { baseTy }
                    instTys.clear()
                    for (arg in baseTy.getOrThrow().typeArgs) {
                        instTys.add(arg)
                    }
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
                let instantiatedDecl = GetInstantiatedTarget(typeTy, target, copyTypeArgs(Some(typeTy)), None, state)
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
                    if (let Some(target) <- FindInCache(ConstructGenericInfo(initFunc,
                        state.typeManager.GetTypeArgs(arrayTy)))) {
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
