package cjcj::sema

import std.collection.*
import std.sync.Mutex
import cjcj::ast.*
import cjcj::modules.GetPackageRelation as ModulesGetPackageRelation
import cjcj::modules.PackageRelation as ModulesPackageRelation
import cjcj::modules.SplitQualifiedName as ModulesSplitQualifiedName
import cjcj::utils.CJC_ASSERT

public let FUTURE_TYPE_NAME: String = "Future"
public let INT32_SIZE: Int64 = 4

public class TyVarScope {
    private var manager: Option<TypeManager> = None
    private var introducingNode: Option<Node> = None
    private var innerParams: Option<HashSet<Int64>> = None
    private let tyVars: ArrayList<GenericsTy> = ArrayList<GenericsTy>()
    private var closed: Bool = false

    public init() {}

    public init(typeManager: TypeManager, introducingNode!: Option<Node> = None) {
        this.introducingNode = introducingNode
        manager = typeManager
        typeManager.PushTyVarScope(this)
    }

    public func AddTyVar(tyVar: GenericsTy): Unit {
        tyVars.add(tyVar)
    }

    internal func IsEmpty(): Bool { return tyVars.isEmpty() }

    public func ContainsTyVar(tyVar: GenericsTy): Bool {
        for (value in tyVars) {
            if (Ptr<GenericsTy>(value) == Ptr<GenericsTy>(tyVar)) {
                return true
            }
        }
        return false
    }

    func ContainsGenericParam(decl: GenericParamDecl): Bool {
        let root = introducingNode ?? return false
        if (let Some(params) <- innerParams) { return params.contains(decl.objectId) }
        let params = HashSet<Int64>()
        let _ = Walker(root, visitPre: { node: Node =>
            if (node is GenericParamDecl) { params.add(node.objectId) }
            VisitAction.WALK_CHILDREN
        }).Walk()
        innerParams = Some(params)
        return params.contains(decl.objectId)
    }

    public func AddUnsolvedTyVars(out: ArrayList<GenericsTy>, unsolved: ArrayList<GenericsTy>): Unit {
        for (tyVar in tyVars) {
            for (candidate in unsolved) {
                if (Ptr<GenericsTy>(tyVar) == Ptr<GenericsTy>(candidate)) {
                    out.add(tyVar)
                    break
                }
            }
        }
    }

    public func Close(): Unit {
        if (closed) {
            return
        }
        if (let Some(typeManager) <- manager) {
            typeManager.ReleaseTyVars(tyVars)
            typeManager.PopTyVarScope(this)
        }
        closed = true
    }
}

public class InstCtxScope {
    public var curMaps: SubstPack = SubstPack()
    public var refMaps: SubstPack = SubstPack()
    public var maps: SubstPack = SubstPack()
    private var manager: Option<TypeManager> = None
    private var closed: Bool = false

    public init() {}

    public init(typeManager: TypeManager) {
        manager = typeManager
        typeManager.PushInstCtxScope(this)
    }

    public func SetRefDecl(decl: Decl, instTy: Ty): Unit {
        if (let Some(generic) <- decl.GetGeneric()) {
            if (generic.typeParameters.size != instTy.TypeArgCount()) {
                return
            }
            refMaps = SubstPack()
            for (idx in 0..instTy.TypeArgCount()) {
                let paramTy = generic.typeParameters[idx].GetTy() ?? continue
                let genericTy = (paramTy as GenericsTy) ?? continue
                let typeManager = manager ?? continue
                let instVar = typeManager.AllocTyVar()
                refMaps.u2i.Put(genericTy, instVar)
                refMaps.inst.Put(instVar, instTy.TypeArgAt(idx))
            }
            maps = curMaps.Clone()
            maps.Merge(refMaps)
        }
    }

    public func SetRefDeclSimple(typeManager: TypeManager, fd: FuncDecl, ce: CallExpr): Unit {
        for (genericTy in GetTyVars(fd, ce, true)) {
            typeManager.MakeInstTyVar(refMaps, genericTy)
        }
        maps = curMaps.Clone()
        maps.Merge(refMaps)
    }

    public func Close(): Unit {
        if (closed) {
            return
        }
        if (let Some(typeManager) <- manager) {
            typeManager.PopInstCtxScope(this)
        }
        closed = true
    }
}

// C++ TypeManager.h:510-537 OverrideOrShadowKey and its pointer-tuple equality.
private struct OverrideOrShadowKey <: Hashable & Equatable<OverrideOrShadowKey> {
    private let src: Int64
    private let target: Int64
    private let baseTy: Int64
    private let expectInstParent: Int64

    public init(s: FuncDecl, t: FuncDecl, b: Option<Ty>, e: Option<Ty>) {
        src = s.objectId
        target = t.objectId
        baseTy = match (b) {
            case Some(value) => value.objectId
            case None => 0
        }
        expectInstParent = match (e) {
            case Some(value) => value.objectId
            case None => 0
        }
    }

    public operator func ==(right: OverrideOrShadowKey): Bool {
        return src == right.src && target == right.target && baseTy == right.baseTy &&
            expectInstParent == right.expectInstParent
    }

    public operator func !=(right: OverrideOrShadowKey): Bool {
        return !(this == right)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return ((src * 131 + target) * 131 + baseTy) * 131 + expectInstParent
    }
}

private class MemberNameIndex {
    let members: ArrayList<Decl>
    let count: Int64
    let names = HashMap<String, ArrayList<Decl>>()

    init(members: ArrayList<Decl>) {
        this.members = members
        count = members.size
        for (member in members) {
            let name = member.identifier.Val()
            if (let Some(overloads) <- names.get(name)) {
                overloads.add(member)
            } else {
                names[name] = ArrayList<Decl>([member])
            }
        }
    }
}

private let emptyLookupMembers = ArrayList<Decl>(0)

public class DeclExtendsEntry {
    public var decl: InheritableDecl
    public let extends: ArrayList<ExtendDecl> = ArrayList<ExtendDecl>()

    var lookupOrder: Option<ArrayList<ExtendDecl>> = None

    public init(decl: InheritableDecl) {
        this.decl = decl
    }
}

public class TyExtendsEntry {
    public var ty: Ty
    public let extends: ArrayList<ExtendDecl> = ArrayList<ExtendDecl>()

    var lookupOrder: Option<ArrayList<ExtendDecl>> = None

    public init(ty: Ty) {
        this.ty = ty
    }
}

private class TyUsedExtendsEntry {
    public var ty: Ty
    public let extends: ArrayList<ExtendDecl> = ArrayList<ExtendDecl>()

    public init(ty: Ty) {
        this.ty = ty
    }
}

private class CheckedTyExtendRelation {
    public var child: Ty
    public var interfaceTy: Ty

    public init(child: Ty, interfaceTy: Ty) {
        this.child = child
        this.interfaceTy = interfaceTy
    }
}

// Exact-identity key of one checked (child, interface) relation: the objectIds of the
// two Ty objects. Ty.objectId comes from a process-wide counter, so equal keys mean the
// very same pair of objects.
private struct TyIdentityPairKey <: Hashable & Equatable<TyIdentityPairKey> {
    let childId: Int64
    let interfaceId: Int64
    let hash: Int64

    @OverflowWrapping
    init(childId: Int64, interfaceId: Int64) {
        this.childId = childId
        this.interfaceId = interfaceId
        this.hash = childId * 1315423911 + interfaceId
    }

    public func hashCode(): Int64 { return hash }

    public operator func ==(right: TyIdentityPairKey): Bool {
        return childId == right.childId && interfaceId == right.interfaceId
    }
}

public class TypeManager {
    internal let overrideResolverImplMutex = Mutex()
    private static let theInvalidTy = (TyArena.Builtin(TypeKind.TYPE_INVALID) as InvalidTy).getOrThrow()
    private static let theAnyTy = TyArena.Builtin(TypeKind.TYPE_ANY)
    private static let theQuestTy = (TyArena.Builtin(TypeKind.TYPE_QUEST) as QuestTy).getOrThrow()
    private static let theCStringTy = (TyArena.Builtin(TypeKind.TYPE_CSTRING) as CStringTy).getOrThrow()
    private static let primitiveTys = Array<PrimitiveTy>(
        TypeKindIndex(TypeKind.TYPE_BOOLEAN) - TypeKindIndex(TypeKind.TYPE_UNIT) + 1,
        { i => (TyArena.Primitive(i) as PrimitiveTy).getOrThrow() })

    public let constraints: Constraint = Constraint()
    public let builtinTyToExtendMap: ArrayList<TyExtendsEntry>
    public let declToExtendMap: ArrayList<DeclExtendsEntry>

    private var anyTy: Ty = theAnyTy
    private var ctypeTy: Option<Ty> = None
    private var overrideCache: HashMap<OverrideOrShadowKey, Bool> = HashMap<OverrideOrShadowKey, Bool>()
    private var boxUsedExtends: ArrayList<ExtendDecl> = ArrayList<ExtendDecl>()
    private var boxedNonGenericDecls: ArrayList<InheritableDecl> = ArrayList<InheritableDecl>()
    private var boxedTys: ArrayList<Ty> = ArrayList<Ty>()
    // Identity indexes over the three publication lists above: the objectId of every
    // element, kept in step with the list. Decl equality is objectId equality (Decl.==),
    // so the two decl indexes answer membership exactly. For boxedTys a hit means the very
    // same Ty object is listed (SameTy by refEq); a miss still needs the structural scan.
    private let boxUsedExtendIds = HashSet<Int64>()
    private let boxedNonGenericDeclIds = HashSet<Int64>()
    private let boxedTyIds = HashSet<Int64>()
    private var tyUsedExtends: ArrayList<TyUsedExtendsEntry> = ArrayList<TyUsedExtendsEntry>()
    // objectId also identifies transient types, which may have no arena ID.
    // Nonnegative values are list positions. A negative value remembers a
    // canonical lookup miss at the corresponding list size.
    private let tyUsedExtendsIndex = HashMap<Int64, Int64>()
    // Lookup index over tyUsedExtends (positions in insertion order). SameTy(a, b)
    // implies a.kind == b.kind, or both IsAny(); so an entry matching ty is either in
    // the bucket of ty.kind or, when ty.IsAny(), in tyUsedExtendsAnyLike (every entry
    // whose kind or type could make it IsAny()). Lookup returns the earliest matching
    // position across both, which is the entry the linear scan would return.
    private let tyUsedExtendsByKind: HashMap<Int64, ArrayList<Int64>> = HashMap<Int64, ArrayList<Int64>>()
    private let tyUsedExtendsAnyLike: ArrayList<Int64> = ArrayList<Int64>()
    private var checkedTyExtendRelation: ArrayList<CheckedTyExtendRelation> = ArrayList<CheckedTyExtendRelation>()
    // Identity index over checkedTyExtendRelation: exactly one key per list entry. A hit
    // means the list holds an entry made of the same two Ty objects, which SameTy accepts
    // by refEq, so the linear scan would match as well. A miss proves nothing (SameTy is
    // structural) and still falls back to the scan.
    private let checkedTyExtendRelationIds = HashSet<TyIdentityPairKey>()
    internal var tyExtendInterfaceTyMap: HashMap<Int64, TySet> = HashMap<Int64, TySet>()
    internal var tyToSuperTysMap = HashMap<SubstitutionCacheKey, TySet>()
    // Unsubstituted super types survive worker pair-cache trimming. Keep each set in
    // exactly one table, keyed by type identity and the withExtended variant.
    internal var noSubstSuperTys = HashMap<Int64, TySet>()
    internal var noSubstSuperTysWithExtended = HashMap<Int64, TySet>()
    private let allowLocalCache: Bool
    internal prop AllowsLocalCache: Bool { get() { allowLocalCache } }
    internal var localTypes: Array<Option<(LocalTypeKey, Ty)>> = []
    internal var subtypeIdCache = HashMap<SubtypeIdKey, Bool>()
    internal var subtypeGeneration: Int64 = -1
    internal var subtypeCache: HashMap<SubtypeCacheKey, Bool> = HashMap<SubtypeCacheKey, Bool>()
    internal let activeStructuralSubtypes = HashSet<SubtypeCacheKey>(0)
    internal var declInstantiationStatus: HashMap<Decl, ArrayList<DeclInstantiationStatusEntry>> =
        HashMap<Decl, ArrayList<DeclInstantiationStatusEntry>>()
    internal let canonicalTypes: CanonicalTypeStore
    internal let ephemeralTypes = CanonicalTypeStore(publishIds: false)
    private let ownsCanonicalTypes: Bool
    private let borrowsBodyTables: Bool
    private var bodyNamespace: String
    public var enumConstructorsFrozen = false
    private let unsolvedTyVars: ArrayList<GenericsTy> = ArrayList<GenericsTy>()
    private let tyVarScopes: ArrayList<TyVarScope> = ArrayList<TyVarScope>()
    private let memberNames: HashMap<Decl, MemberNameIndex>
    private let constructorNames: HashMap<Decl, MemberNameIndex>
    private let declToExtendIndex: HashMap<Int64, DeclExtendsEntry>
    private let tyVarScopeDepth: HashMap<Int64, Int64> = HashMap<Int64, Int64>()
    internal let instCtxScopes: ArrayList<InstCtxScope> = ArrayList<InstCtxScope>()
    private var nextUniqId: UInt64 = 0u64
    private let tyVarPool: HashSet<Ptr<GenericsTy>> = HashSet<Ptr<GenericsTy>>()
    private let dummyGenDecls: ArrayList<GenericParamDecl> = ArrayList<GenericParamDecl>()
    private let resolvedImportedDeclsMap: HashMap<UInt64, HashMap<String, ArrayList<Decl>>>
    internal let boundImportMerges = NamedDeclMerges<UInt64>()
    private let localImportMerges = NamedDeclMerges<UInt64>()
    private let sharedResolvedFileHashes: HashSet<UInt64>
    private let declToTypeAlias: HashMap<Int64, HashSet<String>>
    public var compileTestsOnly: Bool = false
    // The checker shares this manager with reference and call filtering.
    public var localModeEnabled: Bool = false
    internal let candidateSigCache: CandidateSignatureCache

    public init() {
        builtinTyToExtendMap = ArrayList<TyExtendsEntry>()
        declToExtendMap = ArrayList<DeclExtendsEntry>()
        declToExtendIndex = HashMap<Int64, DeclExtendsEntry>()
        resolvedImportedDeclsMap = HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
        sharedResolvedFileHashes = HashSet<UInt64>(0)
        declToTypeAlias = HashMap<Int64, HashSet<String>>()
        memberNames = HashMap<Decl, MemberNameIndex>()
        constructorNames = HashMap<Decl, MemberNameIndex>()
        candidateSigCache = CandidateSignatureCache()
        tyVarScopes.add(TyVarScope())
        canonicalTypes = CanonicalTypeStore()
        allowLocalCache = false
        ownsCanonicalTypes = true
        borrowsBodyTables = false
        bodyNamespace = ""
    }

    // Construct before launching any body workers. Declaration/type shells are
    // shared; all writable inference containers and query caches belong to this
    // manager. The caller must still establish disjoint AST/dependency ownership.
    private init(parent: TypeManager, ordinal: UInt64, light!: Bool = false) {
        builtinTyToExtendMap = if (light) { parent.builtinTyToExtendMap } else { ArrayList<TyExtendsEntry>() }
        declToExtendMap = if (light) { parent.declToExtendMap } else { ArrayList<DeclExtendsEntry>() }
        declToExtendIndex = if (light) { parent.declToExtendIndex } else { HashMap<Int64, DeclExtendsEntry>() }
        resolvedImportedDeclsMap = if (light) {
            parent.resolvedImportedDeclsMap
        } else {
            HashMap<UInt64, HashMap<String, ArrayList<Decl>>>()
        }
        sharedResolvedFileHashes = if (light) { parent.sharedResolvedFileHashes } else { HashSet<UInt64>(0) }
        declToTypeAlias = if (light) { parent.declToTypeAlias } else { HashMap<Int64, HashSet<String>>() }
        canonicalTypes = parent.canonicalTypes
        allowLocalCache = light
        ownsCanonicalTypes = false
        borrowsBodyTables = light
        bodyNamespace = "${parent.bodyNamespace}body${ordinal}:"
        anyTy = parent.anyTy
        ctypeTy = parent.ctypeTy
        compileTestsOnly = parent.compileTestsOnly
        localModeEnabled = parent.localModeEnabled
        tyVarScopes.add(TyVarScope())
        memberNames = if (light) { parent.memberNames } else { HashMap<Decl, MemberNameIndex>() }
        constructorNames = if (light) { parent.constructorNames } else { HashMap<Decl, MemberNameIndex>() }
        candidateSigCache = if (light) { parent.candidateSigCache.ForkReadOnly() } else { CandidateSignatureCache() }
        CopyBodyConstraints(parent)
        enumConstructorsFrozen = parent.enumConstructorsFrozen
        if (light) {
            return
        }
        for (entry in parent.builtinTyToExtendMap) {
            let copy = TyExtendsEntry(entry.ty)
            copy.extends.add(all: entry.extends)
            builtinTyToExtendMap.add(copy)
        }
        for (entry in parent.declToExtendMap) {
            let copy = DeclExtendsEntry(entry.decl)
            copy.extends.add(all: entry.extends)
            AddDeclExtendsEntry(copy)
        }
        for ((fileHash, names) in parent.resolvedImportedDeclsMap) {
            let copies = HashMap<String, ArrayList<Decl>>()
            for ((name, decls) in names) {
                let copy = ArrayList<Decl>()
                copy.add(all: decls)
                copies[name] = copy
            }
            resolvedImportedDeclsMap[fileHash] = copies
        }
        for ((id, aliases) in parent.declToTypeAlias) {
            let copy = HashSet<String>()
            for (alias in aliases) { copy.add(alias) }
            declToTypeAlias[id] = copy
        }
    }

    public func IsBodyWorker(): Bool { return borrowsBodyTables }

    public func BeginBodySlot(slot: Int64): Unit {
        bodyNamespace = "body${slot}:"
        nextUniqId = 0u64
        TrimWorkerCachesIfLarge()
    }

    public func CanForkForBody(): Bool {
        if (!instCtxScopes.isEmpty() || !unsolvedTyVars.isEmpty()) { return false }
        // A nominal declaration has a top-level frame during member checking.
        // It is an independent root only if no enclosing frame owns a variable.
        for (i in 1..tyVarScopes.size) {
            if (!tyVarScopes[i].IsEmpty()) { return false }
        }
        return true
    }

    public func ForkForBody(ordinal: UInt64): TypeManager {
        CJC_ASSERT(CanForkForBody())
        FinishImportMerges()
        return TypeManager(this, ordinal)
    }

    public func ForkForBodyLight(ordinal: UInt64): TypeManager {
        // A live inference transaction cannot be split into independent roots.
        CJC_ASSERT(CanForkForBody())
        FinishImportMerges()
        return TypeManager(this, ordinal, light: true)
    }

    private func CopyBodyConstraints(parent: TypeManager): Unit {
        for (entry in parent.constraints.entries) {
            constraints.entries.add(ConstraintEntry(entry.tyVar, bounds: entry.bounds.Clone()))
        }
    }

    public func MergeBodyUsage(body: TypeManager): Unit {
        MergeBodyUsageLists(Some(body.boxUsedExtends), Some(body.boxedNonGenericDecls), Some(body.boxedTys),
            Some(body.tyUsedExtends), Some(body.checkedTyExtendRelation))
    }

    private func MergeBodyUsageLists(used: Option<ArrayList<ExtendDecl>>, decls: Option<ArrayList<InheritableDecl>>,
        tys: Option<ArrayList<Ty>>, extends: Option<ArrayList<TyUsedExtendsEntry>>,
        relations: Option<ArrayList<CheckedTyExtendRelation>>): Unit {
        if (let Some(values) <- used) { addBoxUsedExtends(values) }
        if (let Some(values) <- decls) {
            for (decl in values) { addBoxedNonGenericDecl(decl) }
        }
        if (let Some(values) <- tys) {
            for (ty in values) { addBoxedTy(ty) }
        }
        if (let Some(values) <- extends) {
            for (entry in values) { addTyUsedExtends(entry.ty, entry.extends) }
        }
        if (let Some(values) <- relations) {
            for (entry in values) {
                if (!hasCheckedTyExtendRelation(entry.child, entry.interfaceTy)) { addCheckedTyExtendRelation(entry) }
            }
        }
    }

    private static let noBodyUsage: (TypeManager) -> Unit = { _ => () }

    // Only detach lists with entries. An empty list remains owned by the worker.
    public func TakeBodyUsage(): (TypeManager) -> Unit {
        if (boxUsedExtends.isEmpty() && boxedNonGenericDecls.isEmpty() && boxedTys.isEmpty() &&
            tyUsedExtends.isEmpty() && checkedTyExtendRelation.isEmpty()) {
            return noBodyUsage
        }
        let used: Option<ArrayList<ExtendDecl>> = if (boxUsedExtends.isEmpty()) { None } else {
            let values = boxUsedExtends
            boxUsedExtends = ArrayList<ExtendDecl>(0)
            boxUsedExtendIds.clear()
            Some(values)
        }
        let decls: Option<ArrayList<InheritableDecl>> = if (boxedNonGenericDecls.isEmpty()) { None } else {
            let values = boxedNonGenericDecls
            boxedNonGenericDecls = ArrayList<InheritableDecl>(0)
            boxedNonGenericDeclIds.clear()
            Some(values)
        }
        let tys: Option<ArrayList<Ty>> = if (boxedTys.isEmpty()) { None } else {
            let values = boxedTys
            boxedTys = ArrayList<Ty>(0)
            boxedTyIds.clear()
            Some(values)
        }
        let extends: Option<ArrayList<TyUsedExtendsEntry>> = if (tyUsedExtends.isEmpty()) { None } else {
            let values = tyUsedExtends
            tyUsedExtends = ArrayList<TyUsedExtendsEntry>(0)
            tyUsedExtendsIndex.clear()
            tyUsedExtendsByKind.clear()
            tyUsedExtendsAnyLike.clear()
            Some(values)
        }
        let relations: Option<ArrayList<CheckedTyExtendRelation>> = if (checkedTyExtendRelation.isEmpty()) { None } else {
            let values = checkedTyExtendRelation
            checkedTyExtendRelation = ArrayList<CheckedTyExtendRelation>(0)
            checkedTyExtendRelationIds.clear()
            Some(values)
        }
        return { parent: TypeManager => parent.MergeBodyUsageLists(used, decls, tys, extends, relations) }
    }

    internal func FinishImportMerges(): Unit {
        boundImportMerges.Finish()
        localImportMerges.Finish()
    }

    internal func BindResolvedImportedFileMap(fileHash: UInt64, fileMap: HashMap<String, ArrayList<Decl>>,
        delta!: Option<(String, ArrayList<Decl>)> = None): Unit {
        // A private map can contain TypeManager-only imports. Merge subsequent writes into it.
        if (!sharedResolvedFileHashes.contains(fileHash) && resolvedImportedDeclsMap.contains(fileHash)) {
            let owned = resolvedImportedDeclsMap[fileHash]
            if (let Some((name, decls)) <- delta) {
                localImportMerges.Add(fileHash, owned, name, decls)
            } else {
                for ((name, decls) in fileMap) {
                    localImportMerges.Add(fileHash, owned, name, decls)
                }
            }
            return
        }
        resolvedImportedDeclsMap[fileHash] = fileMap
        sharedResolvedFileHashes.add(fileHash)
    }

    internal func RecordResolvedImportedTypeAliases(name: String, decls: ArrayList<Decl>): Unit {
        for (decl in decls) {
            RecordTypeAlias(decl, name)
        }
    }

    public func AddResolvedImportedDecls(fileHash: UInt64, name: String, decls: ArrayList<Decl>): Unit {
        if (sharedResolvedFileHashes.remove(fileHash)) {
            boundImportMerges.Finish()
            let detached = HashMap<String, ArrayList<Decl>>()
            for ((key, values) in resolvedImportedDeclsMap[fileHash]) { detached[key] = values }
            resolvedImportedDeclsMap[fileHash] = detached
        } else if (!resolvedImportedDeclsMap.contains(fileHash)) {
            resolvedImportedDeclsMap[fileHash] = HashMap<String, ArrayList<Decl>>()
        }
        localImportMerges.Add(fileHash, resolvedImportedDeclsMap[fileHash], name, decls)
        RecordResolvedImportedTypeAliases(name, decls)
    }

    private func RecordTypeAlias(decl: Decl, alias: String): Unit {
        var keyDecl = decl
        var redirectedTypeAlias = false
        if (let Some(typeAliasDecl) <- (decl as TypeAliasDecl)) {
            if (let Some(typeNode) <- typeAliasDecl.typeNode) {
                if (let Some(originDecl) <- typeNode.GetTarget()) {
                    // are indexed by the aliased declaration so extend visibility can find them.
                    keyDecl = originDecl
                    redirectedTypeAlias = true
                }
            }
        }
        let key = DeclAliasKey(keyDecl)
        if (!declToTypeAlias.contains(key)) {
            declToTypeAlias[key] = HashSet<String>()
        }
        if (let Some(values) <- declToTypeAlias.get(key)) {
            values.add(alias)
            // Mirror C++ ImportManager.cpp:1176-1179: when a non-typealias imported name differs from the
            // decl's own identifier, record BOTH so cross-package extend-member visibility
            // (IsDeclAccessible's type-alias fallback) can resolve via the decl's real name.
            let ident = decl.identifier.Val()
            if (!redirectedTypeAlias && ident != alias) {
                values.add(ident)
            }
        }
    }

    private func DeclAliasKey(decl: Decl): Int64 {
        return decl.objectId
    }

    public static func GetPrimitiveTy(kind: TypeKind): PrimitiveTy {
        let validParam = TypeKindIndex(kind) >= TypeKindIndex(TypeKind.TYPE_UNIT) &&
            TypeKindIndex(kind) <= TypeKindIndex(TypeKind.TYPE_BOOLEAN)
        CJC_ASSERT(validParam)
        let index = if (validParam) { TypeKindIndex(kind) - TypeKindIndex(TypeKind.TYPE_UNIT) } else { 0 }
        CJC_ASSERT(index < primitiveTys.size)
        return primitiveTys[index]
    }

    public static func GetInvalidTy(): InvalidTy {
        return theInvalidTy
    }

    public static func GetNothingTy(): PrimitiveTy {
        return GetPrimitiveTy(TypeKind.TYPE_NOTHING)
    }

    public static func GetQuestTy(): QuestTy {
        return theQuestTy
    }

    public static func GetCStringTy(): CStringTy {
        return theCStringTy
    }

    public static func GetBoolTy(): PrimitiveTy {
        return GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    }

    public static func GetNonNullTy(ty: Ty): Ty {
        if (Ty.IsInitialTy(Some(ty))) {
            return GetInvalidTy()
        }
        return ty
    }

    public static func IsCoreFutureType(ty: Ty): Bool {
        if (!ty.IsClass()) {
            return false
        }
        if (let Some(declPtr) <- Ty.GetDeclPtrOfTy(Some(ty))) {
            return declPtr.identifier == FUTURE_TYPE_NAME && declPtr.fullPackageName == "std.core" &&
                ty.typeArgs.size == 1
        }
        return false
    }

    public func GetAnyTy(): Ty {
        return anyTy
    }

    public func GetCTypeTy(): Ty {
        ctypeTy ?? anyTy
    }

    public func SetSemaAnyTy(semAnyTy: Ty): Unit {
        anyTy = semAnyTy
    }

    public func SetSemaCTypeTy(semCTypeTy: Ty): Unit {
        ctypeTy = semCTypeTy
    }

    public func GetBlockRealTy(block: Block): Ty {
        if (let Some(desugar) <- block.desugarExpr) {
            if (let Some(desugarTy) <- desugar.GetTy()) {
                return desugarTy
            }
            return GetInvalidTy()
        }
        if (block.body.isEmpty()) {
            return GetPrimitiveTy(TypeKind.TYPE_UNIT)
        }
        let lastNode = block.body[block.body.size - 1]
        if (lastNode.IsDecl()) {
            return GetPrimitiveTy(TypeKind.TYPE_UNIT)
        }
        if (let Some(expr) <- (lastNode as Expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                if (let Some(desugarTy) <- desugar.GetTy()) {
                    return desugarTy
                }
                return GetInvalidTy()
            }
            if (let Some(exprTy) <- expr.GetTy()) {
                return exprTy
            }
            return GetInvalidTy()
        }
        if (let Some(ty) <- block.GetTy()) {
            return ty
        }
        return GetInvalidTy()
    }

    internal func getResolvedImportedDeclsByName(file: File, name: String): ArrayList<Decl> {
        let out = ArrayList<Decl>()
        FinishImportMerges()
        if (let Some(fileMap) <- resolvedImportedDeclsMap.get(file.fileHash)) {
            if (let Some(decls) <- fileMap.get(name)) {
                for (decl in decls) {
                    out.add(decl)
                }
            }
        }
        return out
    }

    private func containsDecl(values: ArrayList<Decl>, decl: Decl): Bool {
        for (value in values) {
            if (SameDecl(value, decl)) {
                return true
            }
        }
        return false
    }

    private func isVisibleInRelation(node: Decl, relation: ModulesPackageRelation): Bool {
        return node.TestAttr(Attribute.PUBLIC) || relation == ModulesPackageRelation.SAME_PACKAGE ||
            (node.TestAttr(Attribute.PROTECTED) && relation != ModulesPackageRelation.NONE) ||
            (node.TestAttr(Attribute.INTERNAL) &&
                (relation == ModulesPackageRelation.CHILD || relation == ModulesPackageRelation.SAME_PACKAGE))
    }

    public func IsDeclAccessible(file: File, decl: Decl): Bool {
        var ret = false
        var relation = ModulesPackageRelation.NONE
        if (let Some(filePackage) <- file.curPackage) {
            ret = decl.fullPackageName == filePackage.fullPackageName
            relation = ModulesGetPackageRelation(filePackage.fullPackageName, decl.fullPackageName)
        }
        if (containsDecl(getResolvedImportedDeclsByName(file, decl.identifier.Val()), decl)) {
            return true
        }
        let packageNames = ModulesSplitQualifiedName(decl.fullPackageName)
        for (name in packageNames) {
            if (!getResolvedImportedDeclsByName(file, name).isEmpty() && isVisibleInRelation(decl, relation)) {
                ret = true
            }
        }
        if (let Some(aliases) <- declToTypeAlias.get(DeclAliasKey(decl))) {
            for (aliasName in aliases) {
                if (!getResolvedImportedDeclsByName(file, aliasName).isEmpty()) {
                    ret = true
                }
            }
        }
        return ret
    }

    public func GetTyForExtendMap(ty: Ty): Ty {
        // Use an explicit receiver to call the factory extension from the class body.
        let manager = this
        if (ty.IsArray()) { return manager.GetArrayTy() }
        if (ty.IsPointer()) { return manager.GetPointerTy(GetInvalidTy()) }
        Ty.GetGenericTyOfInsTy(ty) ?? ty
    }

    private func addBuiltinExtendsForTy(out: ArrayList<ExtendDecl>, ty: Ty): Unit {
        for (entry in builtinTyToExtendMap) {
            if (SameTy(entry.ty, ty)) {
                addUniqueExtends(out, entry.extends)
            }
        }
    }

    private func collectIdealBuiltinExtends(ty: Ty): ArrayList<ExtendDecl> {
        let out = ArrayList<ExtendDecl>()
        if (ty.kind == TypeKind.TYPE_IDEAL_INT) {
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_INT64))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_UINT64))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_INT32))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_UINT32))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_INT16))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_UINT16))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_INT8))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_UINT8))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_INT_NATIVE))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_UINT_NATIVE))
        } else if (ty.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_FLOAT64))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_FLOAT32))
            addBuiltinExtendsForTy(out, GetPrimitiveTy(TypeKind.TYPE_FLOAT16))
        }
        return out
    }

    public func GetBuiltinTyExtends(ty: Ty): ArrayList<ExtendDecl> {
        if (ty.IsIdeal()) {
            return collectIdealBuiltinExtends(ty)
        }
        for (entry in builtinTyToExtendMap) {
            if (SameTy(entry.ty, ty)) {
                return entry.extends
            }
        }
        return ArrayList<ExtendDecl>()
    }

    public func GetOverrideCache(src: Option<FuncDecl>, target: Option<FuncDecl>, baseTy: Option<Ty>,
        expectInstParent: Option<Ty>): Option<Bool> {
        if (let Some(srcDecl) <- src) {
            if (let Some(targetDecl) <- target) {
                return overrideCache.get(OverrideOrShadowKey(srcDecl, targetDecl, baseTy, expectInstParent))
            }
        }
        return None
    }

    public func AddOverrideCache(src: FuncDecl, target: FuncDecl, baseTy: Option<Ty>, expectInstParent: Option<Ty>,
        value: Bool): Unit {
        let key = OverrideOrShadowKey(src, target, baseTy, expectInstParent)
        let _ = overrideCache.addIfAbsent(key, value)
    }

    public func AddDeclExtendsEntry(entry: DeclExtendsEntry): Unit {
        declToExtendMap.add(entry)
        declToExtendIndex[entry.decl.objectId] = entry
    }

    public func GetDeclExtends(decl: InheritableDecl): ArrayList<ExtendDecl> {
        if (let Some(entry) <- declToExtendIndex.get(decl.objectId)) {
            return entry.extends
        }
        return ArrayList<ExtendDecl>()
    }

    public func UpdateDeclExtend(decl: InheritableDecl, ed: ExtendDecl): Unit {
        if (let Some(entry) <- declToExtendIndex.get(decl.objectId)) {
            if (!containsExtend(entry.extends, ed)) {
                entry.extends.add(ed)
                entry.lookupOrder = None
            }
            return
        }
        let entry = DeclExtendsEntry(decl)
        entry.extends.add(ed)
        AddDeclExtendsEntry(entry)
    }

    // Built after PreCheck and shared read-only with body workers. Preserve declaration order
    // within each overload set. Short member lists cost less to scan directly.
    public func IndexLookupMembers(owner: InheritableDecl): Unit {
        let members = owner.GetMemberDecls()
        if (members.size >= 8) { memberNames[owner] = MemberNameIndex(members) }
        if (let Some(ed) <- (owner as EnumDecl) && ed.constructors.size >= 8) {
            constructorNames[owner] = MemberNameIndex(ed.constructors)
        }
    }

    public func EndBodyLookupIndexes(): Unit {
        memberNames.clear()
        constructorNames.clear()
        for (entry in declToExtendMap) { entry.lookupOrder = None }
        for (entry in builtinTyToExtendMap) { entry.lookupOrder = None }
    }

    func MembersForLookup(owner: InheritableDecl, source: ArrayList<Decl>, name: String,
        constructors!: Bool = false): ArrayList<Decl> {
        if (source.size >= 8) {
            let indices = if (constructors) { constructorNames } else { memberNames }
            if (let Some(index) <- indices.get(owner) && refEq(source, index.members) && source.size == index.count) {
                return index.names.get(name) ?? emptyLookupMembers
            }
        }
        return source
    }

    public func PrepareExtendLookupOrder(): Unit {
        for (entry in declToExtendMap) { entry.lookupOrder = SortLookupExtends(entry.extends) }
        for (entry in builtinTyToExtendMap) { entry.lookupOrder = SortLookupExtends(entry.extends) }
    }

    func GetOrderedLookupExtends(ty: Ty): ArrayList<ExtendDecl> {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) {
            if (let Some(entry) <- declToExtendIndex.get(decl.objectId)) {
                return entry.lookupOrder ?? SortLookupExtends(entry.extends)
            }
            return ArrayList<ExtendDecl>(0)
        }
        let builtin = GetTyForExtendMap(ty)
        if (!builtin.IsIdeal()) {
            for (entry in builtinTyToExtendMap) {
                if (SameTy(entry.ty, builtin)) { return entry.lookupOrder ?? SortLookupExtends(entry.extends) }
            }
            return ArrayList<ExtendDecl>(0)
        }
        return SortLookupExtends(GetBuiltinTyExtends(builtin))
    }

    public func GetAllExtendsByTy(ty: Ty): ArrayList<ExtendDecl> {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            return GetDeclExtends(decl)
        }
        return GetBuiltinTyExtends(GetTyForExtendMap(ty))
    }

    public func GetAllExtendedDecls(): ArrayList<InheritableDecl> {
        let out = ArrayList<InheritableDecl>()
        for (entry in declToExtendMap) {
            out.add(entry.decl)
        }
        return out
    }

    public func GetAllExtendedBuiltIn(): TySet {
        let out = TySet()
        for (entry in builtinTyToExtendMap) {
            out.Add(entry.ty)
        }
        return out
    }

    public func UpdateBuiltInTyExtendDecl(builtinTy: Ty, ed: ExtendDecl): Unit {
        for (entry in builtinTyToExtendMap) {
            if (SameTy(entry.ty, builtinTy)) {
                if (!containsExtend(entry.extends, ed)) {
                    entry.extends.add(ed)
                    entry.lookupOrder = None
                }
                return
            }
        }
        let entry = TyExtendsEntry(builtinTy)
        entry.extends.add(ed)
        builtinTyToExtendMap.add(entry)
    }

    public func RecordUsedExtend(child: Ty, interfaceTy: Ty): Unit {
        if (hasCheckedTyExtendRelation(child, interfaceTy)) {
            return
        }
        addCheckedTyExtendRelation(CheckedTyExtendRelation(child, interfaceTy))
        let manager = this
        let extendedTy = manager.GetRealExtendedTy(child, interfaceTy)
        addBoxedTy(extendedTy)
        RecordUsedGenericExtend(extendedTy)
        if (let Some(decl) <- declOfInheritableTy(extendedTy)) {
            if (let None <- decl.GetGeneric()) {
                addBoxedNonGenericDecl(decl)
            }
            addBoxUsedExtends(collectAllRelatedExtends(decl))
        } else {
            addBoxUsedExtends(GetAllExtendsByTy(extendedTy))
        }
    }

    public func RecordUsedGenericExtend(boxedTy: Ty, extendDecl!: Option<ExtendDecl> = None): Unit {
        addBoxedTy(boxedTy)
        if (let Some(ed) <- extendDecl) {
            if ((let None <- ed.GetGeneric()) || ed.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                return
            }
            addTyUsedExtend(boxedTy, ed)
            return
        }
        if (let Some(decl) <- declOfInheritableTy(boxedTy)) {
            addTyUsedExtends(boxedTy, collectAllRelatedExtends(decl))
        } else {
            addTyUsedExtends(boxedTy, GetAllExtendsByTy(boxedTy))
        }
    }

    public func RemoveExtendFromMap(ed: ExtendDecl): Unit {
        let removed = HashSet<Int64>()
        removed.add(ed.objectId)
        RemoveExtendsFromMap(removed)
    }

    // Extensions can occur in more than one bucket (the maps include entries
    // from imported packages). Compact each bucket once for the whole removal.
    public func RemoveExtendsFromMap(removed: HashSet<Int64>): Unit {
        if (removed.isEmpty()) { return }
        for (entry in builtinTyToExtendMap) {
            removeExtends(entry.extends, removed)
            entry.lookupOrder = None
        }
        for (entry in declToExtendMap) {
            removeExtends(entry.extends, removed)
            entry.lookupOrder = None
        }
    }

    public func GetAllBoxedTys(): ArrayList<Ty> {
        return boxedTys
    }

    public func Clear(): Unit {
        constraints.Clear()
        ClearMapCache()
        ephemeralTypes.Clear()
        if (ownsCanonicalTypes) { canonicalTypes.Clear() }
        unsolvedTyVars.clear()
        if (allowLocalCache) { localTypes = [] }
        declInstantiationStatus.clear()
    }

    public func ClearMapCache(): Unit {
        builtinTyToExtendMap.clear()
        declToExtendMap.clear()
        declToExtendIndex.clear()
        tyExtendInterfaceTyMap.clear()
        tyToSuperTysMap.clear()
        noSubstSuperTys.clear()
        noSubstSuperTysWithExtended.clear()
        overrideCache.clear()
        declInstantiationStatus.clear()
        candidateSigCache.Clear()
        ClearSubtypeCache()
        ClearRecordUsedExtends()
    }

    public func GetBoxUsedExtends(): ArrayList<ExtendDecl> {
        return boxUsedExtends
    }

    public func GetBoxedNonGenericDecls(): ArrayList<InheritableDecl> {
        return boxedNonGenericDecls
    }

    public func GetTyUsedExtends(ty: Ty): ArrayList<ExtendDecl> {
        return FindTyUsedExtends(ty) ?? ArrayList<ExtendDecl>()
    }

    public func FindTyUsedExtends(ty: Ty): Option<ArrayList<ExtendDecl>> {
        if (let Some(entry) <- findTyUsedExtendsEntry(ty)) {
            return entry.extends
        }
        return None
    }

    public func ClearRecordUsedExtends(): Unit {
        boxUsedExtends.clear()
        boxUsedExtendIds.clear()
        boxedTys.clear()
        boxedTyIds.clear()
        tyUsedExtends.clear()
        tyUsedExtendsIndex.clear()
        tyUsedExtendsByKind.clear()
        tyUsedExtendsAnyLike.clear()
        checkedTyExtendRelation.clear()
        checkedTyExtendRelationIds.clear()
    }

    public func SemaQueryCacheSize(): Int64 {
        return overrideCache.size + tyExtendInterfaceTyMap.size + tyToSuperTysMap.size +
            noSubstSuperTys.size + noSubstSuperTysWithExtended.size +
            subtypeIdCache.size + subtypeCache.size + declInstantiationStatus.size +
            candidateSigCache.Size()
    }

    public func GetCandidateSigCacheStats(): CandidateSigCacheStats {
        return candidateSigCache.Stats()
    }

    public func TrimWorkerCachesIfLarge(limit!: Int64 = 16384): Unit {
        if (subtypeIdCache.size + subtypeCache.size + tyToSuperTysMap.size > limit) {
            ReleasePairQueryCaches()
        }
        candidateSigCache.TrimIfLarge(limit)
        if (unsolvedTyVars.isEmpty() && instCtxScopes.isEmpty() && tyVarScopeDepth.isEmpty()) {
            ephemeralTypes.Clear()
            if (tyVarPool.size > 64) {
                tyVarPool.clear()
            }
        }
    }

    public func ReleaseWorkerCaches(): Unit {
        ReleaseSemaQueryCaches()
        if (unsolvedTyVars.isEmpty() && instCtxScopes.isEmpty() && tyVarScopeDepth.isEmpty()) {
            ephemeralTypes.Clear()
            tyVarPool.clear()
        }
        if (allowLocalCache) {
            localTypes = []
        }
    }

    public func ReleasePairQueryCaches(): Unit {
        subtypeIdCache = HashMap<SubtypeIdKey, Bool>()
        subtypeCache = HashMap<SubtypeCacheKey, Bool>()
        tyToSuperTysMap = HashMap<SubstitutionCacheKey, TySet>()
    }

    public func ReleaseSemaQueryCaches(): Unit {
        ReleasePairQueryCaches()
        overrideCache = HashMap<OverrideOrShadowKey, Bool>()
        tyExtendInterfaceTyMap = HashMap<Int64, TySet>()
        noSubstSuperTys = HashMap<Int64, TySet>()
        noSubstSuperTysWithExtended = HashMap<Int64, TySet>()
        declInstantiationStatus = HashMap<Decl, ArrayList<DeclInstantiationStatusEntry>>()
        candidateSigCache.Clear()
        if (unsolvedTyVars.isEmpty() && instCtxScopes.isEmpty() && tyVarScopeDepth.isEmpty()) {
            ephemeralTypes.Clear()
        }
    }

    public func ReleasePostSemaCaches(): Unit {
        ReleaseSemaQueryCaches()
        ClearRecordUsedExtends()
        boxedNonGenericDecls.clear()
        boxedNonGenericDeclIds.clear()
    }

    public func GetDummyBuiltInDecl(ty: Ty): Decl {
        let decl = BuiltInDecl(BuiltInType.ARRAY)
        decl.identifier = SrcIdentifier(ty.name)
        decl.SetTy(ty)
        return decl
    }

    private func putTyVarScopeDepth(tyVar: GenericsTy, depth: Int64): Unit {
        tyVarScopeDepth[tyVar.objectId] = depth
    }

    private func removeTyVarScopeDepth(tyVar: GenericsTy): Unit {
        let key = tyVar.objectId
        if (tyVarScopeDepth.contains(key)) {
            tyVarScopeDepth.remove(key)
        }
    }

    private func findTyVarScopeDepth(tyVar: GenericsTy): Option<Int64> {
        let key = tyVar.objectId
        if (let Some(depth) <- tyVarScopeDepth.get(key)) {
            return depth
        }
        for (idx in 0..tyVarScopes.size) {
            if (tyVarScopes[idx].ContainsTyVar(tyVar)) {
                putTyVarScopeDepth(tyVar, idx)
                return idx
            }
        }
        return None
    }

    func IsUsableInferenceBound(tyVar: GenericsTy, bound: Ty): Bool {
        if (!bound.HasGeneric() || bound.IsPlaceholder()) { return true }
        let depth = findTyVarScopeDepth(tyVar) ?? return true
        for (ty in bound.GetGenericTyArgs()) {
            if ((let Some(param) <- (ty as GenericsTy)) && !param.isPlaceholder &&
                (let Some(decl) <- param.decl) && tyVarScopes[depth].ContainsGenericParam(decl)) {
                return false
            }
        }
        return true
    }

    private func currentTyVarScopeDepth(): Int64 {
        if (tyVarScopes.isEmpty()) {
            tyVarScopes.add(TyVarScope())
        }
        return tyVarScopes.size - 1
    }

    private func addTyVarToScope(tyVar: GenericsTy, depth: Int64): Unit {
        if (depth >= 0 && depth < tyVarScopes.size) {
            tyVarScopes[depth].AddTyVar(tyVar)
            putTyVarScopeDepth(tyVar, depth)
            return
        }
        let fallbackDepth = currentTyVarScopeDepth()
        tyVarScopes[fallbackDepth].AddTyVar(tyVar)
        putTyVarScopeDepth(tyVar, fallbackDepth)
    }

    public func AllocTyVar(srcId!: String = "Ti", needSolving!: Bool = false,
        derivedFrom!: Option<GenericsTy> = None): GenericsTy {
        let tv = if (!tyVarPool.isEmpty() && (let Some(pooled) <- tyVarPool.iterator().next())) {
            tyVarPool.remove(pooled)
            pooled.value
        } else {
            let decl = GenericParamDecl()
            dummyGenDecls.add(decl)
            nextUniqId++
            let name = "${bodyNamespace}${srcId}-${nextUniqId}"
            decl.identifier = SrcIdentifier(name)
            let newVar = GenericsTy(name, decl)
            newVar.isPlaceholder = true
            newVar
        }
        tv.placeholderGeneration++
        if (let Some(parent) <- derivedFrom) {
            addTyVarToScope(tv, findTyVarScopeDepth(parent) ?? 0)
        } else {
            addTyVarToScope(tv, currentTyVarScopeDepth())
        }
        if (needSolving) {
            MarkAsUnsolvedTyVar(tv)
        }
        return tv
    }

    public func PushTyVarScope(scope: TyVarScope): Unit {
        tyVarScopes.add(scope)
    }

    public func PopTyVarScope(scope: TyVarScope): Unit {
        let _ = scope
        if (tyVarScopes.isEmpty()) {
            return
        }
        tyVarScopes.remove(at: tyVarScopes.size - 1)
    }

    public func PushInstCtxScope(scope: InstCtxScope): Unit {
        instCtxScopes.add(scope)
    }

    public func PopInstCtxScope(scope: InstCtxScope): Unit {
        let _ = scope
        if (instCtxScopes.isEmpty()) {
            return
        }
        instCtxScopes.remove(at: instCtxScopes.size - 1)
    }

    protected func RequireOwnedBodyPlaceholder(tv: GenericsTy): Unit {
        if (IsBodySemaWorker() && !tyVarScopeDepth.contains(tv.objectId)) {
            throw ForeignBodyWriteException()
        }
    }

    public func ReleaseTyVar(tv: GenericsTy): Unit { ReleaseTyVars(ArrayList<GenericsTy>([tv])) }

    // Scans the ephemeral types once for the whole group.
    func ReleaseTyVars(tyVars: ArrayList<GenericsTy>): Unit {
        for (tv in tyVars) {
            RequireOwnedBodyPlaceholder(tv)
            CJC_ASSERT(!tyVarPool.contains(Ptr<GenericsTy>(tv)))
        }
        ephemeralTypes.ForgetPlaceholders(tyVars)
        for (tv in tyVars) { ReleaseForgottenTyVar(tv) }
    }

    private func ReleaseForgottenTyVar(tv: GenericsTy): Unit {
        let pooled = Ptr<GenericsTy>(tv)
        if (tv.HasUpperBounds()) { tv.upperBounds.clear() }
        tyVarPool.add(pooled)
        removeTyVarScopeDepth(tv)
        var idx: Int64 = 0
        while (idx < unsolvedTyVars.size) {
            if (Ptr<GenericsTy>(unsolvedTyVars[idx]) == Ptr<GenericsTy>(tv)) {
                unsolvedTyVars.remove(at: idx)
                break
            } else {
                idx++
            }
        }
        idx = 0
        while (idx < constraints.entries.size) {
            if (Ptr<GenericsTy>(constraints.entries[idx].tyVar) == pooled) {
                constraints.entries.remove(at: idx)
                break
            }
            idx++
        }
    }

    public func ScopeDepthOfTyVar(tyVar: GenericsTy): Int64 {
        if (let Some(depth) <- findTyVarScopeDepth(tyVar)) {
            return depth
        }
        return 0
    }

    public func TyVarHasNoSum(tv: GenericsTy): Bool {
        let sum = constraints.GetOrCreate(tv).sum
        return sum.Size() == 1 && sum.values[0].IsAny()
    }

    public func GetUnsolvedTyVars(): ArrayList<GenericsTy> {
        return unsolvedTyVars
    }

    public func MarkAsUnsolvedTyVar(tv: GenericsTy): Unit {
        if (!containsGeneric(unsolvedTyVars, tv)) {
            unsolvedTyVars.add(tv)
        }
        constraints.GetOrCreate(tv).sum.Add(GetAnyTy())
    }

    public func GetInnermostUnsolvedTyVars(): ArrayList<GenericsTy> {
        let out = ArrayList<GenericsTy>()
        if (tyVarScopes.isEmpty()) {
            return out
        }
        tyVarScopes[tyVarScopes.size - 1].AddUnsolvedTyVars(out, unsolvedTyVars)
        return out
    }

    public func ClearSubtypeCache(): Unit {
        subtypeCache.clear()
        activeStructuralSubtypes.clear()
        subtypeIdCache.clear()
        subtypeGeneration = canonicalTypes.generation
    }

    private func containsTy(values: ArrayList<Ty>, ty: Ty): Bool {
        values.any({ value => SameTy(value, ty) })
    }

    internal func containsGeneric(values: ArrayList<GenericsTy>, ty: GenericsTy): Bool {
        values.any({ value => Ptr<GenericsTy>(value) == Ptr<GenericsTy>(ty) })
    }

    private func addBoxedTy(ty: Ty): Unit {
        if (boxedTyIds.contains(ty.objectId)) {
            return
        }
        if (!containsTy(boxedTys, ty)) {
            boxedTys.add(ty)
            boxedTyIds.add(ty.objectId)
        }
    }

    private func addBoxedNonGenericDecl(decl: InheritableDecl): Unit {
        if (boxedNonGenericDeclIds.add(decl.objectId)) {
            boxedNonGenericDecls.add(decl)
        }
    }

    private func addBoxUsedExtend(extendDecl: ExtendDecl): Unit {
        if (boxUsedExtendIds.add(extendDecl.objectId)) {
            boxUsedExtends.add(extendDecl)
        }
    }

    private func addBoxUsedExtends(extends: ArrayList<ExtendDecl>): Unit {
        for (extendDecl in extends) {
            addBoxUsedExtend(extendDecl)
        }
    }

    private func addCheckedTyExtendRelation(entry: CheckedTyExtendRelation): Unit {
        checkedTyExtendRelation.add(entry)
        checkedTyExtendRelationIds.add(TyIdentityPairKey(entry.child.objectId, entry.interfaceTy.objectId))
    }

    private func hasCheckedTyExtendRelation(child: Ty, interfaceTy: Ty): Bool {
        // Repeated records of one relation (the common case, and every duplicate a body
        // worker publishes) are answered without scanning the whole list.
        if (checkedTyExtendRelationIds.contains(TyIdentityPairKey(child.objectId, interfaceTy.objectId))) {
            return true
        }
        for (entry in checkedTyExtendRelation) {
            if (SameTy(entry.child, child) && SameTy(entry.interfaceTy, interfaceTy)) {
                return true
            }
        }
        return false
    }

    private static func isAnyLikeTyUsedExtendsKey(ty: Ty): Bool {
        return ty.kind == TypeKind.TYPE_ANY || ty.kind == TypeKind.TYPE_INTERFACE || ty is InterfaceTy
    }

    private func findTyUsedExtendsEntry(ty: Ty): Option<TyUsedExtendsEntry> {
        if (tyUsedExtends.isEmpty()) { return None }
        let key = ty.objectId
        let currentMiss = -tyUsedExtends.size - 1
        if (let Some(pos) <- tyUsedExtendsIndex.get(key)) {
            if (pos >= 0) { return tyUsedExtends[pos] }
            if (pos == currentMiss) { return None }
        }
        // A type can compare equal to a different object (including Any across
        // kinds). Preserve the first SameTy match on an identity miss.
        var best: Int64 = -1
        if (let Some(bucket) <- tyUsedExtendsByKind.get(TypeKindIndex(ty.kind))) {
            for (pos in bucket) {
                if (SameTy(tyUsedExtends[pos].ty, ty)) {
                    best = pos
                    break
                }
            }
        }
        if (ty.IsAny()) {
            for (pos in tyUsedExtendsAnyLike) {
                if (best >= 0 && pos >= best) {
                    break
                }
                if (SameTy(tyUsedExtends[pos].ty, ty)) {
                    best = pos
                    break
                }
            }
        }
        if (best >= 0) {
            if (ty.tyId != TyId.INVALID && tyUsedExtends[best].ty.tyId != TyId.INVALID) {
                tyUsedExtendsIndex[key] = best
            }
            return tyUsedExtends[best]
        }
        if (ty.tyId != TyId.INVALID) { tyUsedExtendsIndex[key] = currentMiss }
        return None
    }

    private func getOrCreateTyUsedExtendsEntry(ty: Ty): TyUsedExtendsEntry {
        if (let Some(entry) <- findTyUsedExtendsEntry(ty)) {
            return entry
        }
        let entry = TyUsedExtendsEntry(ty)
        let pos = tyUsedExtends.size
        tyUsedExtends.add(entry)
        tyUsedExtendsIndex[ty.objectId] = pos
        let kindKey = TypeKindIndex(ty.kind)
        if (let Some(bucket) <- tyUsedExtendsByKind.get(kindKey)) {
            bucket.add(pos)
        } else {
            let bucket = ArrayList<Int64>()
            bucket.add(pos)
            tyUsedExtendsByKind[kindKey] = bucket
        }
        if (isAnyLikeTyUsedExtendsKey(ty)) {
            tyUsedExtendsAnyLike.add(pos)
        }
        return entry
    }

    private func addTyUsedExtend(ty: Ty, extendDecl: ExtendDecl): Unit {
        let entry = getOrCreateTyUsedExtendsEntry(ty)
        if (!containsExtend(entry.extends, extendDecl)) {
            entry.extends.add(extendDecl)
        }
    }

    private func addTyUsedExtends(ty: Ty, extends: ArrayList<ExtendDecl>): Unit {
        for (extendDecl in extends) {
            addTyUsedExtend(ty, extendDecl)
        }
    }

    private func declOfInheritableTy(ty: Ty): Option<InheritableDecl> {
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
        return None
    }

    private func collectAllRelatedExtends(decl: InheritableDecl): ArrayList<ExtendDecl> {
        let out = ArrayList<ExtendDecl>()
        addUniqueExtends(out, GetDeclExtends(decl))
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            var current = classDecl.GetSuperClassDecl()
            while (let Some(superClass) <- current) {
                addUniqueExtends(out, GetDeclExtends(superClass))
                current = superClass.GetSuperClassDecl()
            }
        }
        return out
    }

    private func addUniqueExtends(target: ArrayList<ExtendDecl>, source: ArrayList<ExtendDecl>): Unit {
        for (extendDecl in source) {
            if (!containsExtend(target, extendDecl)) {
                target.add(extendDecl)
            }
        }
    }

    private func containsExtend(values: ArrayList<ExtendDecl>, ed: ExtendDecl): Bool {
        values.any({ value => SameDecl(value, ed) })
    }

    private func removeExtends(values: ArrayList<ExtendDecl>, removed: HashSet<Int64>): Unit {
        var next = 0
        for (i in 0..values.size) {
            let extension = values[i]
            if (!removed.contains(extension.objectId)) {
                if (next != i) { values[next] = extension }
                next++
            }
        }
        if (next < values.size) { values.remove(next..values.size) }
    }

}
