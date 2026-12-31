package cjcj::sema

import std.collection.*
import std.sync.{AtomicInt64, Mutex}
import cjcj::ast.*
import cjcj::modules.GetPackageRelation as ModulesGetPackageRelation
import cjcj::modules.PackageRelation as ModulesPackageRelation
import cjcj::modules.SplitQualifiedName as ModulesSplitQualifiedName
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, PData}

private const MAX_TYPE_ALIAS_EXPANSION_DEPTH: Int64 = 256
private const MAX_TYPE_ALIAS_EXPANSION_STEPS: Int64 = 8192

private class AliasExpansionBudget {
    var steps: Int64 = 0
    var exceeded: Bool = false
}

public enum TypeCompatibility {
    | INCOMPATIBLE
    | SUBTYPE
    | IDENTICAL
}

private func TypeCompatibilityIndex(value: TypeCompatibility): Int64 {
    return match (value) {
        case TypeCompatibility.INCOMPATIBLE => 0
        case TypeCompatibility.SUBTYPE => 1
        case TypeCompatibility.IDENTICAL => 2
    }
}

extend TypeCompatibility <: Equatable<TypeCompatibility> {
    public operator func ==(right: TypeCompatibility): Bool {
        return TypeCompatibilityIndex(this) == TypeCompatibilityIndex(right)
    }

    public operator func !=(right: TypeCompatibility): Bool {
        return !(this == right)
    }
}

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
            var idx: Int64 = 0
            while (idx < instTy.TypeArgCount()) {
                if (let Some(paramTy) <- generic.typeParameters[idx].GetTy()) {
                    if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                        if (let Some(typeManager) <- manager) {
                            let instVar = typeManager.AllocTyVar()
                            refMaps.u2i.Put(genericTy, instVar)
                            refMaps.inst.Put(instVar, instTy.TypeArgAt(idx))
                        }
                    }
                }
                idx++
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

private class DeclInstantiationStatusEntry {
    public let typeArgs: ArrayList<Ty> = ArrayList<Ty>()
    public var value: Bool

    public init(typeArgs: ArrayList<Ty>, value: Bool) {
        for (ty in typeArgs) {
            this.typeArgs.add(ty)
        }
        this.value = value
    }
}

private class TyVarScopeDepthEntry {
    public var tyVar: GenericsTy
    public var depth: Int64

    public init(tyVar: GenericsTy, depth: Int64) {
        this.tyVar = tyVar
        this.depth = depth
    }
}

// C++ TypeManager.h:483-512 SubtypeCacheKey, SubtypeCacheKeyHash and SubtypeCacheKeyEqual.
private struct SubtypeCacheKey <: Hashable & Equatable<SubtypeCacheKey> {
    private let leaf: Ty
    private let root: Ty
    private let implicitBoxed: Bool
    private let allowOptionBox: Bool
    private let includeArkTSImplicitSupertype: Bool
    private let hash: Int64

    @OverflowWrapping
    public init(leaf: Ty, root: Ty, implicitBoxed!: Bool = true, allowOptionBox!: Bool = true,
        includeArkTSImplicitSupertype!: Bool = true) {
        this.leaf = leaf
        this.root = root
        this.implicitBoxed = implicitBoxed
        this.allowOptionBox = allowOptionBox
        this.includeArkTSImplicitSupertype = includeArkTSImplicitSupertype
        let types = leaf.hashCode() * 131 + root.hashCode()
        let boxing = types * 131 + (if (implicitBoxed) { 1 } else { 0 })
        let options = boxing * 131 + (if (allowOptionBox) { 1 } else { 0 })
        hash = options * 131 + (if (includeArkTSImplicitSupertype) { 1 } else { 0 })
    }

    public operator func ==(right: SubtypeCacheKey): Bool {
        return leaf == right.leaf && root == right.root && implicitBoxed == right.implicitBoxed &&
            allowOptionBox == right.allowOptionBox && includeArkTSImplicitSupertype == right.includeArkTSImplicitSupertype
    }

    public operator func !=(right: SubtypeCacheKey): Bool {
        return !(this == right)
    }

    public func hashCode(): Int64 { return hash }
}

internal struct SubtypeIdKey <: Hashable & Equatable<SubtypeIdKey> {
    private let pair: UInt64
    private let args: UInt64
    private let flags: UInt8

    public init(leaf: TyId, root: TyId, leafArg0Id: TyId, rootArg0Id: TyId, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool) {
        pair = (UInt64(leaf.raw) << 32) | UInt64(root.raw)
        args = (UInt64(leafArg0Id.raw) << 32) | UInt64(rootArg0Id.raw)
        flags = (if (implicitBoxed) { 1u8 } else { 0u8 }) | (if (allowOptionBox) { 2u8 } else { 0u8 }) |
            (if (includeArkTSImplicitSupertype) { 4u8 } else { 0u8 })
    }

    public operator func ==(other: SubtypeIdKey): Bool { return pair == other.pair && args == other.args && flags == other.flags }
    public operator func !=(other: SubtypeIdKey): Bool { return !(this == other) }

    @OverflowWrapping
    public func hashCode(): Int64 {
        let hash = (pair >> 32) * 131 + UInt64(UInt32(pair))
        return Int64(((hash * 131 + (args >> 32)) * 131 + UInt64(UInt32(args))) * 131 + UInt64(flags))
    }
}

private let noDescriptorArgs: Array<Ty> = []
private let defaultFunctionConfig = FuncTyConfig()
private const SUBTYPE_STRUCTURAL_CACHE_LIMIT: Int64 = 1024

// VArray sizes are signed even though the arena payload is a UInt64.
@OverflowWrapping
private func DecodeVArraySize(payload: UInt64): Int64 {
    return Int64(payload)
}

// Borrow the factory arguments for the duration of the probe. Unary types
// use element instead of building an array, and no callback is needed on hits.
private struct TypeDescriptor {
    public let kind: TypeKind
    public let kindIndex: UInt8
    public let flags: UInt16
    public let payload: UInt64
    public let args: Array<Ty>
    public let element: Option<Ty>
    public let ret: Option<Ty>
    public let config: FuncTyConfig
    public let decl: Option<Decl>
    public let name: String

    public init(kind: TypeKind, args!: Array<Ty> = noDescriptorArgs, element!: Option<Ty> = None,
        ret!: Option<Ty> = None, config!: FuncTyConfig = defaultFunctionConfig, decl!: Option<Decl> = None,
        name!: String = "", flags!: UInt16 = 0, payload!: UInt64 = 0) {
        this.kind = kind
        kindIndex = UInt8(TypeKindIndex(kind))
        this.flags = flags
        this.payload = if (let Some(owner) <- decl) { UInt64(owner.objectId) } else { payload }
        this.args = args
        this.element = element
        this.ret = ret
        this.config = config
        this.decl = decl
        this.name = name
    }

    public func ArgCount(): Int64 {
        return if (element.isSome()) { 1 } else { args.size }
    }

    public func Argument(index: Int64): Ty {
        if (let Some(ty) <- element) { return ty }
        return args[index]
    }

    public func HasPlaceholder(): Bool {
        let start = if (ret.isSome()) { -1 } else { 0 }
        for (i in start..ArgCount()) {
            let ty = if (i == -1) { ret.getOrThrow() } else { Argument(i) }
            if (ty.IsPlaceholder()) { return true }
            if (ty.IsFunc() && (let Some(fn) <- (ty as FuncTy)) && fn.constructedWithPlaceholder) { return true }
            if (!ty.HasTypeChildren()) { continue }
            if (ty.HasPlaceholder()) { return true }
        }
        return false
    }

    // A zero-length slice represents all NOT. Otherwise the return mode
    // follows the ordered parameter modes in the same slice.
    public func ModeCount(): Int64 {
        if (config.retMode != ASTMode.NOT) { return args.size + 1 }
        for (i in 0..config.paramModes.size) {
            if (config.paramModes[i] != ASTMode.NOT) { return args.size + 1 }
        }
        return 0
    }

    public func Mode(index: Int64): UInt8 {
        if (index == args.size) { return config.retMode.WireValue() }
        return if (config.paramModes.isEmpty()) { 0u8 } else { config.paramModes[index].WireValue() }
    }

    public func IsSet(): Bool {
        return kind == TypeKind.TYPE_UNION || kind == TypeKind.TYPE_INTERSECTION
    }

    public func MatchesFunction(ty: FuncTy): Bool {
        if (ty.isC != config.isC || ty.hasVariableLenArg != config.hasVariableLenArg ||
            ty.isClosureTy != config.isClosureTy || ty.noCast != config.noCast ||
            !refEq(ty.retTy, ret.getOrThrow()) || ty.paramTys.size != args.size ||
            ty.retMode != config.retMode) {
            return false
        }
        for (i in 0..args.size) {
            if (!refEq(ty.paramTys[i], args[i]) || ty.ParamMode(i).WireValue() != Mode(i)) { return false }
        }
        return true
    }

    public func Construct(): Ty {
        return match (kind) {
            case TypeKind.TYPE_GENERICS => GenericsTy(name, (decl.getOrThrow() as GenericParamDecl).getOrThrow())
            case TypeKind.TYPE_ENUM =>
                let owner = (decl.getOrThrow() as EnumDecl).getOrThrow()
                if (flags == TySlot.REF_ENUM) { RefEnumTy(name, owner, args) } else { EnumTy(name, owner, args) }
            case TypeKind.TYPE_STRUCT => StructTy(name, (decl.getOrThrow() as StructDecl).getOrThrow(), args)
            case TypeKind.TYPE_TUPLE => TupleTy(args, isClosureTy: flags == TySlot.CLOSURE)
            case TypeKind.TYPE_FUNC => FuncTy(args, ret.getOrThrow(), cfg: config)
            case TypeKind.TYPE_ARRAY => ArrayTy(element.getOrThrow(), payload)
            case TypeKind.TYPE_VARRAY => VArrayTy(element.getOrThrow(), DecodeVArraySize(payload))
            case TypeKind.TYPE_POINTER => PointerTy(element.getOrThrow())
            case TypeKind.TYPE_CLASS =>
                let owner = (decl.getOrThrow() as ClassDecl).getOrThrow()
                if (flags == TySlot.CLASS_THIS) { ClassThisTy(name, owner, args) } else { ClassTy(name, owner, args) }
            case TypeKind.TYPE_INTERFACE => InterfaceTy(name, (decl.getOrThrow() as InterfaceDecl).getOrThrow(), args)
            case TypeKind.TYPE => TypeAliasTy(name, (decl.getOrThrow() as TypeAliasDecl).getOrThrow(), args)
            case TypeKind.TYPE_INTERSECTION => IntersectionTy(args)
            case TypeKind.TYPE_UNION => UnionTy(args)
            case _ => throw IllegalArgumentException("unsupported type descriptor")
        }
    }
}

// Keep an exact copy of the mutable parts of short descriptors. A live type
// can be edited to match another descriptor in the same worker cache bucket.
// Kind and function modes are immutable on the type and are checked on lookup.
private struct LocalTypeKey {
    let arguments: UInt64
    let resultAndFlags: UInt64
    let payload: UInt64

    init(first: TyId, second: TyId, result: TyId, desc: TypeDescriptor) {
        arguments = (UInt64(first.raw) << 32) | UInt64(second.raw)
        resultAndFlags = (UInt64(result.raw) << 16) | UInt64(desc.flags)
        payload = desc.payload
    }

    func Matches(other: LocalTypeKey): Bool {
        return arguments == other.arguments && resultAndFlags == other.resultAndFlags && payload == other.payload
    }

    func Index(kind: UInt8): Int64 {
        let hash = MixDescriptorHash(MixDescriptorHash(arguments, resultAndFlags), payload ^ UInt64(kind))
        return Int64((hash ^ (hash >> 32) ^ (hash >> 16)) & 2047)
    }
}

private struct CanonicalTyEntry {
    public let ty: Option<Ty>
    public let next: UInt32

    public init(ty: Option<Ty>, next!: UInt32 = TyId.INVALID.raw) {
        this.ty = ty
        this.next = next
    }
}

@OverflowWrapping
private func MixDescriptorHash(seed: UInt64, value: UInt64): UInt64 {
    return (seed ^ value) * 1099511628211u64
}

private type PlaceholderSnapshot = ArrayList<(Int64, UInt64)>
private let noPlaceholderSnapshot = PlaceholderSnapshot(0)

private func SamePlaceholderSnapshot(left: PlaceholderSnapshot, right: PlaceholderSnapshot): Bool {
    if (left.size != right.size) { return false }
    for (i in 0..left.size) {
        if (left[i][0] != right[i][0] || left[i][1] != right[i][1]) { return false }
    }
    return true
}

private class CanonicalTypeShard {
    let mutex = Mutex()
    var arena = TyArena()
    let heads = HashMap<UInt64, UInt32>(0)
    let entries = ArrayList<CanonicalTyEntry>(0)

    func Clear(): Unit {
        heads.clear()
        entries.clear()
        arena = TyArena()
    }
}

// A shard owns both the lookup chains and the immutable descriptor slots.
// The store-wide lock is needed only to allocate IDs, intern foreign proxies,
// or locate slots for inspection. Hits on owned types take only the shard lock.
private class CanonicalTypeStore {
    private let shards: Array<CanonicalTypeShard>
    private let idMutex = Mutex()
    private var identityArena = TyArena()
    private let publishedOwner: AtomicInt64
    private let locations = ArrayList<(Int64, TyId)>(0)
    private let externalIds = HashMap<Int64, (UInt64, TyId, PlaceholderSnapshot)>(0)
    private let publishIds: Bool

    public init(publishIds!: Bool = true) {
        let shardCount = if (publishIds) { 64 } else { 1 }
        shards = Array<CanonicalTypeShard>(shardCount, { _ => CanonicalTypeShard() })
        publishedOwner = AtomicInt64(identityArena.owner)
        this.publishIds = publishIds
    }

    public func OwnsId(ty: Ty): Bool { return TyArena.OwnsId(generation, ty) }
    public prop generation: Int64 { get() { publishedOwner.load() } }

    // Called with the descriptor shard held. Foreign proxies share the ID
    // namespace so an argument has the same ID in every descriptor shard.
    private func IdOf(ty: Ty): TyId {
        let local = identityArena.IdOf(ty)
        let snapshotChildren = !publishIds && ty.HasTypeChildren()
        if (local != TyId.INVALID && !snapshotChildren) { return local }
        let (generation, snapshot) = if ((let Some(gen) <- (ty as GenericsTy)) &&
            gen.IsPlaceholder() && !gen.HasTypeArgs()) {
            (gen.placeholderGeneration, noPlaceholderSnapshot)
        } else if (snapshotChildren && ty.HasPlaceholder()) {
            ty.PlaceholderGenerationSnapshot()
        } else {
            (0u64, noPlaceholderSnapshot)
        }
        if (!publishIds) { return ProxyId(ty.objectId, generation, snapshot) }
        synchronized(idMutex) { return ProxyId(ty.objectId, generation, snapshot) }
    }

    private func ProxyId(objectId: Int64, generation: UInt64, snapshot: PlaceholderSnapshot): TyId {
        if ((let Some(proxy) <- externalIds.get(objectId)) && proxy[0] == generation &&
            SamePlaceholderSnapshot(proxy[2], snapshot)) {
            return proxy[1]
        }
        let id = AppendLocation(-1, TyId.INVALID)
        externalIds[objectId] = (generation, id, snapshot)
        return id
    }

    private func AppendLocation(shard: Int64, slot: TyId): TyId {
        let raw = TyArena.BuiltinCount() + locations.size
        if (raw >= Int64(TyId.INVALID.raw)) {
            throw IllegalStateException("type arena capacity exceeded")
        }
        locations.add((shard, slot))
        return TyId(UInt32(raw))
    }

    public func LocalKey(desc: TypeDescriptor): Option<LocalTypeKey> {
        let count = desc.ArgCount()
        if (count > 2 || desc.IsSet()) { return None }
        let owner = generation
        var first = TyId.INVALID
        var second = TyId.INVALID
        var result = TyId.INVALID
        if (count > 0) {
            let arg = desc.Argument(0)
            if (!TyArena.OwnsId(owner, arg)) { return None }
            first = arg.tyId
        }
        if (count > 1) {
            let arg = desc.Argument(1)
            if (!TyArena.OwnsId(owner, arg)) { return None }
            second = arg.tyId
        }
        if (let Some(ret) <- desc.ret) {
            if (!TyArena.OwnsId(owner, ret)) { return None }
            result = ret.tyId
        }
        return Some(LocalTypeKey(first, second, result, desc))
    }

    @OverflowWrapping
    private func Hash(desc: TypeDescriptor, argLen: Int64, modeLen: Int64): UInt64 {
        // Object identity also routes foreign and ephemeral children, before
        // any shard or proxy lock is acquired.
        let ret = if (let Some(ty) <- desc.ret) { UInt64(ty.objectId) } else { 0u64 }
        var hash = MixDescriptorHash((UInt64(desc.kindIndex) << 16) | UInt64(desc.flags), desc.payload)
        hash = MixDescriptorHash(hash, ret)
        hash = MixDescriptorHash(hash, UInt64(argLen))
        if (desc.IsSet()) {
            var sum = 0u64
            for (i in 0..argLen) {
                let raw = UInt64(desc.Argument(i).objectId)
                sum += raw * (raw + 0x9e3779b9u64)
            }
            hash = MixDescriptorHash(hash, sum)
        } else {
            for (i in 0..argLen) {
                hash = MixDescriptorHash(hash, UInt64(desc.Argument(i).objectId))
            }
        }
        for (i in 0..modeLen) { hash = MixDescriptorHash(hash, UInt64(desc.Mode(i))) }
        return hash
    }

    private func MatchSet(desc: TypeDescriptor, arena: TyArena, slot: TySlot, argLen: Int64): Bool {
        // Preserve multiplicity in the key and insertion order in the stored slice.
        for (i in 0..argLen) {
            let id = IdOf(desc.Argument(i))
            var balance: Int64 = 0
            for (j in 0..argLen) {
                if (IdOf(desc.Argument(j)) == id) { balance++ }
                if (arena.Argument(slot, j) == id) { balance-- }
            }
            if (balance != 0) { return false }
        }
        return true
    }

    private func MatchesSlot(desc: TypeDescriptor, argLen: Int64, modeLen: Int64, ret: UInt32,
        arena: TyArena, slot: TySlot): Bool {
        if (slot.kind != desc.kindIndex || slot.flags != desc.flags || slot.payload != desc.payload ||
            slot.returnTyId != ret || Int64(slot.argLen) != argLen || Int64(slot.modeLen) != modeLen) {
            return false
        }
        for (i in 0..modeLen) {
            if (arena.Mode(slot, i) != desc.Mode(i)) { return false }
        }
        for (i in 0..argLen) {
            if (arena.Argument(slot, i) != IdOf(desc.Argument(i))) {
                return desc.IsSet() && MatchSet(desc, arena, slot, argLen)
            }
        }
        return true
    }

    private func MatchesArguments(desc: TypeDescriptor, args: ArrayList<Ty>, argLen: Int64): Bool {
        if (args.size != argLen) { return false }
        for (i in 0..argLen) {
            if (!refEq(args[i], desc.Argument(i))) {
                if (!desc.IsSet()) { return false }
                for (argument in desc.args) {
                    var balance: Int64 = 0
                    for (j in 0..argLen) {
                        if (refEq(desc.args[j], argument)) { balance++ }
                        if (refEq(args[j], argument)) { balance-- }
                    }
                    if (balance != 0) { return false }
                }
                return true
            }
        }
        return true
    }

    private func MatchesLive(ty: Ty, desc: TypeDescriptor, argLen: Int64): Bool {
        if (let Some(fn) <- (ty as FuncTy)) { return desc.MatchesFunction(fn) }
        if (desc.IsSet()) {
            if (ty.HasTypeArgs()) { return false }
            if (let Some(union) <- (ty as UnionTy)) { return MatchesArguments(desc, union.tys, argLen) }
            return MatchesArguments(desc, (ty as IntersectionTy).getOrThrow().tys, argLen)
        }
        if (ty.TypeArgCount() != argLen) { return false }
        for (i in 0..argLen) {
            if (!refEq(ty.TypeArgAt(i), desc.Argument(i))) { return false }
        }
        if (let Some(tuple) <- (ty as TupleTy)) { return tuple.isClosureTy == (desc.flags == TySlot.CLOSURE) }
        if (let Some(array) <- (ty as ArrayTy)) { return array.dims == desc.payload }
        if (let Some(vector) <- (ty as VArrayTy)) { return vector.size == DecodeVArraySize(desc.payload) }
        if (let Some(owner) <- desc.decl) {
            if ((ty is ClassThisTy) != (desc.flags == TySlot.CLASS_THIS) ||
                (ty is RefEnumTy) != (desc.flags == TySlot.REF_ENUM)) { return false }
            if (let Some(gen) <- (ty as GenericsTy)) {
                let decl = gen.decl ?? return false
                return !gen.isPlaceholder && refEq(decl, owner)
            }
            let live: Decl = match (ty) {
                case t: ClassTy => t.declPtr ?? return false
                case t: InterfaceTy => t.declPtr ?? return false
                case t: StructTy => t.declPtr ?? return false
                case t: EnumTy => t.declPtr ?? return false
                case t: TypeAliasTy => t.declPtr ?? return false
                case _ => return false
            }
            return ty.name == desc.name && refEq(live, owner)
        }
        return true
    }

    public func MatchesLocal(ty: Ty, desc: TypeDescriptor): Bool {
        return ty.kindIndex == desc.kindIndex && OwnsId(ty) && MatchesLive(ty, desc, desc.ArgCount())
    }

    public func Intern(desc: TypeDescriptor): Ty {
        let argLen = desc.ArgCount()
        let modeLen = desc.ModeCount()
        let hash = Hash(desc, argLen, modeLen)
        let ordinal = Int64((hash ^ (hash >> 16) ^ (hash >> 32)) & UInt64(shards.size - 1))
        let shard = shards[ordinal]
        synchronized(shard.mutex) {
            let arena = shard.arena
            let ret = if (let Some(ty) <- desc.ret) { IdOf(ty).raw } else { TyId.INVALID.raw }
            let head = shard.heads.get(hash) ?? TyId.INVALID.raw
            var raw = head
            while (raw != TyId.INVALID.raw) {
                let entry = shard.entries[Int64(raw) - TyArena.BuiltinCount()]
                if ((let Some(ty) <- entry.ty) && MatchesSlot(desc, argLen, modeLen, ret, arena, arena.Get(TyId(raw))) &&
                    MatchesLive(ty, desc, argLen)) {
                    return ty
                }
                raw = entry.next
            }

            let ty = desc.Construct()
            shard.entries.reserve(1)
            let id = arena.Append(TySlot(desc.kindIndex, flags: desc.flags, returnTyId: ret, payload: desc.payload),
                argLen: argLen, modeLen: modeLen)
            let slot = arena.Get(id)
            try {
                for (i in 0..argLen) { arena.SetArgument(slot, i, IdOf(desc.Argument(i))) }
                for (i in 0..modeLen) { arena.SetMode(slot, i, desc.Mode(i)) }
                if (publishIds) {
                    synchronized(idMutex) { identityArena.Attach(ty, AppendLocation(ordinal, id)) }
                } else {
                    ty.isEphemeralInterned = true
                }
            } catch (e: Exception) {
                // Preserve the correspondence with the arena even if publication fails.
                shard.entries.add(CanonicalTyEntry(None))
                throw e
            }
            shard.entries.add(CanonicalTyEntry(Some(ty), next: head))
            shard.heads[hash] = id.raw
            return ty
        }
    }

    public func ForgetPlaceholders(placeholders: ArrayList<GenericsTy>): Unit {
        if (placeholders.isEmpty()) { return }
        let shard = shards[0]
        synchronized(shard.mutex) {
            if (shard.entries.isEmpty()) { return }
            var retained = false
            for (i in 0..shard.entries.size) {
                let entry = shard.entries[i]
                let ty = entry.ty ?? continue
                if (ty.ContainsAny(placeholders)) {
                    // Keep the links and slot indices of live types intact.
                    shard.entries[i] = CanonicalTyEntry(None, next: entry.next)
                } else {
                    retained = true
                }
            }
            if (!retained) {
                ClearLocked()
            } else {
                synchronized(idMutex) {
                    for (placeholder in placeholders) { externalIds.remove(placeholder.objectId) }
                }
            }
        }
    }

    private func WithSlot<T>(ty: Ty, read: (TyArena, TySlot) -> T): T {
        let (ordinal, id) = synchronized(idMutex) {
            let id = identityArena.IdOf(ty)
            if (id == TyId.INVALID) { throw IndexOutOfBoundsException("unknown type ID") }
            if (Int64(id.raw) < TyArena.BuiltinCount()) { return read(identityArena, identityArena.Get(id)) }
            locations[Int64(id.raw) - TyArena.BuiltinCount()]
        }
        let shard = shards[ordinal]
        synchronized(shard.mutex) {
            if (!OwnsId(ty)) { throw IndexOutOfBoundsException("unknown type ID") }
            return read(shard.arena, shard.arena.Get(id))
        }
    }

    public func Slot(ty: Ty): TySlot {
        return WithSlot<TySlot>(ty, { _, slot => slot })
    }

    public func Argument(ty: Ty, index: Int64): TyId {
        return WithSlot<TyId>(ty, { arena, slot => arena.Argument(slot, index) })
    }

    public func Mode(ty: Ty, index: Int64): UInt8 {
        return WithSlot<UInt8>(ty, { arena, slot => arena.Mode(slot, index) })
    }

    // Take every shard in order before clearing the store.
    // Interning takes at most one shard and always takes it before idMutex.
    private func WithShardsLocked<T>(index: Int64, action: () -> T): T {
        if (index == shards.size) { return action() }
        synchronized(shards[index].mutex) { return WithShardsLocked<T>(index + 1, action) }
    }

    public func Clear(): Unit {
        WithShardsLocked<Unit>(0, { => ClearLocked() })
    }

    private func ClearLocked(): Unit {
        synchronized(idMutex) {
            if (!publishIds && shards[0].entries.isEmpty() && externalIds.isEmpty()) { return }
            for (shard in shards) { shard.Clear() }
            locations.clear()
            externalIds.clear()
            identityArena = TyArena()
            publishedOwner.store(identityArena.owner)
        }
    }
}

public class TypeManager {
    private let overrideResolverImplMutex = Mutex()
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
    private var tyExtendInterfaceTyMap: HashMap<Int64, TySet> = HashMap<Int64, TySet>()
    private var tyToSuperTysMap = HashMap<SubstitutionCacheKey, TySet>()
    // Unsubstituted super types survive worker pair-cache trimming. Keep each set in
    // exactly one table, keyed by type identity and the withExtended variant.
    private var noSubstSuperTys = HashMap<Int64, TySet>()
    private var noSubstSuperTysWithExtended = HashMap<Int64, TySet>()
    private let allowLocalCache: Bool
    internal prop AllowsLocalCache: Bool { get() { allowLocalCache } }
    private var localTypes: Array<Option<(LocalTypeKey, Ty)>> = []
    private var subtypeIdCache = HashMap<SubtypeIdKey, Bool>()
    private var subtypeGeneration: Int64 = -1
    private var subtypeCache: HashMap<SubtypeCacheKey, Bool> = HashMap<SubtypeCacheKey, Bool>()
    private let activeStructuralSubtypes = HashSet<SubtypeCacheKey>(0)
    private var declInstantiationStatus: HashMap<Decl, ArrayList<DeclInstantiationStatusEntry>> =
        HashMap<Decl, ArrayList<DeclInstantiationStatusEntry>>()
    private let canonicalTypes: CanonicalTypeStore
    private let ephemeralTypes = CanonicalTypeStore(publishIds: false)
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
    private let instCtxScopes: ArrayList<InstCtxScope> = ArrayList<InstCtxScope>()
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
                    // C++ src/Modules/ImportManager.cpp:1171-1175: imported TypeAliasDecl names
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

    private func InternType(desc: TypeDescriptor): Ty {
        if (desc.HasPlaceholder()) { return ephemeralTypes.Intern(desc) }
        if (!allowLocalCache) { return canonicalTypes.Intern(desc) }
        let key = canonicalTypes.LocalKey(desc) ?? return canonicalTypes.Intern(desc)
        if (localTypes.isEmpty()) { localTypes = Array<Option<(LocalTypeKey, Ty)>>(2048, repeat: None) }
        let index = key.Index(desc.kindIndex)
        if ((let Some(entry) <- localTypes[index]) && entry[0].Matches(key) && canonicalTypes.MatchesLocal(entry[1], desc)) {
            return entry[1]
        }
        let ty = canonicalTypes.Intern(desc)
        localTypes[index] = Some((key, ty))
        return ty
    }

    public func GetGenericsTy(gpd: GenericParamDecl): GenericsTy {
        let raw = gpd.identifier.Val()
        let name = if (raw.isEmpty()) { "T" } else { raw }
        let desc = TypeDescriptor(TypeKind.TYPE_GENERICS, decl: Some(gpd), name: name)
        return (InternType(desc) as GenericsTy).getOrThrow()
    }

    public func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty> = noDescriptorArgs): EnumTy {
        let desc = TypeDescriptor(TypeKind.TYPE_ENUM, args: typeArgs, decl: Some(ed), name: declName(ed))
        return (InternType(desc) as EnumTy).getOrThrow()
    }

    public func GetRefEnumTy(ed: EnumDecl, typeArgs: Array<Ty>): RefEnumTy {
        let desc = TypeDescriptor(TypeKind.TYPE_ENUM, args: typeArgs, decl: Some(ed), name: declName(ed),
            flags: TySlot.REF_ENUM)
        return (InternType(desc) as RefEnumTy).getOrThrow()
    }

    public func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy {
        let desc = TypeDescriptor(TypeKind.TYPE_STRUCT, args: typeArgs, decl: Some(sd), name: declName(sd))
        return (InternType(desc) as StructTy).getOrThrow()
    }

    public func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool = false): TupleTy {
        let flags = if (isClosureTy) { TySlot.CLOSURE } else { 0u16 }
        let desc = TypeDescriptor(TypeKind.TYPE_TUPLE, args: typeArgs, flags: flags, payload: UInt64(typeArgs.size))
        return (InternType(desc) as TupleTy).getOrThrow()
    }

    public func GetFunctionTy(paramTys: Array<Ty>, retTy: Ty, cfg!: FuncTyConfig = defaultFunctionConfig): FuncTy {
        if (!cfg.paramModes.isEmpty() && cfg.paramModes.size != paramTys.size) {
            throw IllegalArgumentException("function parameter/mode arity mismatch")
        }
        var flags: UInt16 = 0
        if (cfg.isC) { flags |= TySlot.C_FUNCTION }
        if (cfg.isClosureTy) { flags |= TySlot.CLOSURE }
        if (cfg.hasVariableLenArg) { flags |= TySlot.VARIADIC }
        if (cfg.noCast) { flags |= TySlot.NO_CAST }
        let desc = TypeDescriptor(TypeKind.TYPE_FUNC, args: paramTys, ret: Some(retTy), config: cfg, flags: flags)
        return (InternType(desc) as FuncTy).getOrThrow()
    }

    public func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy {
        var realElemTy = elemTy
        var realDims = dims
        if (Ty.IsTyCorrect(elemTy)) {
            if (let Some(arrayTy) <- (elemTy as ArrayTy)) {
                if (!arrayTy.typeArgs.isEmpty()) {
                    realElemTy = arrayTy.typeArgs[0]
                    realDims += arrayTy.dims
                }
            }
        } else {
            realElemTy = GetInvalidTy()
        }
        let desc = TypeDescriptor(TypeKind.TYPE_ARRAY, element: Some(realElemTy), payload: realDims)
        return (InternType(desc) as ArrayTy).getOrThrow()
    }

    @OverflowWrapping
    public func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy {
        let desc = TypeDescriptor(TypeKind.TYPE_VARRAY, element: Some(elemTy), payload: UInt64(size))
        return (InternType(desc) as VArrayTy).getOrThrow()
    }

    public func GetPointerTy(elemTy: Ty): PointerTy {
        let realElemTy = if (Ty.IsTyCorrect(elemTy)) { elemTy } else { GetInvalidTy() }
        let desc = TypeDescriptor(TypeKind.TYPE_POINTER, element: Some(realElemTy))
        return (InternType(desc) as PointerTy).getOrThrow()
    }

    public func GetArrayTy(): ArrayTy {
        return GetArrayTy(GetInvalidTy(), 1u64)
    }

    public func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        let desc = TypeDescriptor(TypeKind.TYPE_CLASS, args: typeArgs, decl: Some(cd), name: declName(cd))
        return (InternType(desc) as ClassTy).getOrThrow()
    }

    public func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy {
        let desc = TypeDescriptor(TypeKind.TYPE_CLASS, args: typeArgs, decl: Some(cd), name: declName(cd),
            flags: TySlot.CLASS_THIS)
        return (InternType(desc) as ClassThisTy).getOrThrow()
    }

    public func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy {
        let desc = TypeDescriptor(TypeKind.TYPE_INTERFACE, args: typeArgs, decl: Some(id), name: declName(id))
        return (InternType(desc) as InterfaceTy).getOrThrow()
    }

    public func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy {
        let desc = TypeDescriptor(TypeKind.TYPE, args: typeArgs, decl: Some(tad), name: declName(tad))
        return (InternType(desc) as TypeAliasTy).getOrThrow()
    }

    public func GetIntersectionTy(tys: Array<Ty>): Ty {
        return InternType(TypeDescriptor(TypeKind.TYPE_INTERSECTION, args: tys))
    }

    public func GetUnionTy(tys: Array<Ty>): Ty {
        if (tys.size == 0) { return GetInvalidTy() }
        if (tys.size == 1) { return tys[0] }
        return InternType(TypeDescriptor(TypeKind.TYPE_UNION, args: tys))
    }

    internal func GetTySlot(ty: Ty): TySlot { return canonicalTypes.Slot(ty) }
    internal func GetTyArgument(ty: Ty, index: Int64): TyId { return canonicalTypes.Argument(ty, index) }
    internal func GetTyMode(ty: Ty, index: Int64): UInt8 { return canonicalTypes.Mode(ty, index) }

    public func GetAnyTy(): Ty {
        return anyTy
    }

    public func GetCTypeTy(): Ty {
        if (let Some(value) <- ctypeTy) {
            return value
        }
        return anyTy
    }

    public func SetSemaAnyTy(semAnyTy: Ty): Unit {
        anyTy = semAnyTy
    }

    public func SetSemaCTypeTy(semCTypeTy: Ty): Unit {
        ctypeTy = semCTypeTy
    }

    public func GetInstantiatedTys(ty: Ty, mts: MultiTypeSubst): TySet {
        if (mts.entries.isEmpty() || !NeedsInstantiation(ty)) { return TySet([ty]) }
        if (let Some(gen) <- (ty as GenericsTy)) {
            let targets = mts.Get(gen) ?? return TySet([ty])
            if (targets.size == 1 && Ty.IsTyCorrect(ty)) {
                let target = targets.ValueAt(0).value
                if (!target.IsGeneric() && !target.HasTypeChildren()) { return TySet([target]) }
                // Reduction removes the requested key. With no other keys
                // there is nothing left to substitute inside its target.
                if (mts.entries.size == 1 || (!target.IsGeneric() && !NeedsInstantiation(target))) {
                    if (refEq(target, ty)) { return TySet([ty]) }
                    let result = TySet()
                    result.Add(target)
                    return result
                }
            }
        }
        let usefulTys = TySet([ty])
        let generics = GetAllGenericTys(ty)
        if (generics.isEmpty()) { return usefulTys }
        let reduced = ReduceMultiTypeSubst(this, generics, mts)
        if (reduced.entries.isEmpty()) { return usefulTys }
        let mappings = ExpandMultiTypeSubst(reduced, usefulTys)
        let res = TySet()
        for (mapping in mappings) {
            res.Add(GetInstantiatedTy(ty, mapping))
        }
        if (res.values.size > 1) {
            let _ = res.Remove(ty)
        }
        return res
    }

    public func GetBestInstantiatedTy(ty: Ty, mts: MultiTypeSubst): Ty {
        if (mts.entries.isEmpty()) {
            return ty
        }
        if (!Ty.IsTyCorrect(ty)) {
            return TypeManager.GetInvalidTy()
        }
        let instTys = GetInstantiatedTys(ty, mts)
        if (instTys.IsEmpty()) {
            return ty
        }
        return instTys.values[0]
    }

    private static func needsInstantiation(ty: Ty, depth: Int64, visited: Option<HashSet<Int64>>): Option<Bool> {
        // Set members live outside typeArgs. A raw nested array also needs dimension folding.
        if (ty.HasGeneric() || ty.IsUnion() || ty.IsIntersection()) { return Some(true) }
        let count = ty.TypeArgCount()
        if (count == 0) { return Some(false) }
        if (ty.IsArray() && count == 1 && ty.TypeArgAt(0) is ArrayTy) { return Some(true) }
        if (let Some(seen) <- visited) {
            if (!seen.add(ty.objectId)) { return Some(false) }
        } else if (depth >= 8) {
            return None
        }
        for (i in 0..count) {
            let found = needsInstantiation(ty.TypeArgAt(i), depth + 1, visited) ?? return None
            if (found) { return Some(true) }
        }
        return Some(false)
    }

    private static func NeedsInstantiation(ty: Ty): Bool {
        return needsInstantiation(ty, 0, None) ?? needsInstantiation(ty, 0, Some(HashSet<Int64>())).getOrThrow()
    }

    public func GetInstantiatedTy(ty: Ty, typeMapping: TypeSubst): Ty {
        if (typeMapping.IsEmpty() || !Ty.IsTyCorrect(ty) || !NeedsInstantiation(ty)) {
            return ty
        }
        // C++ TypeManager.cpp:309-358 TyInstantiator::Instantiate dispatches by kind.
        // Types.cj constructors fix kind for every family below. Dispatch before
        // the checked cast: recursive substitution otherwise probes every earlier
        // family, including on primitive leaves. ClassThisTy and RefEnumTy share
        // their base kind, so keep their more-specific casts first within it.
        match (ty.kind) {
            case TypeKind.TYPE_GENERICS =>
                if (let Some(gen) <- (ty as GenericsTy)) {
                    return getInstantiatedGenericTy(gen, typeMapping)
                }
            case TypeKind.TYPE_ARRAY =>
                if (let Some(arrayTy) <- (ty as ArrayTy)) {
                    if (arrayTy.typeArgs.size == 1) {
                        return GetArrayTy(GetInstantiatedTy(arrayTy.typeArgs[0], typeMapping), arrayTy.dims)
                    }
                }
            case TypeKind.TYPE_VARRAY =>
                if (let Some(varrayTy) <- (ty as VArrayTy)) {
                    if (varrayTy.typeArgs.size == 1) {
                        return GetVArrayTy(GetInstantiatedTy(varrayTy.typeArgs[0], typeMapping), varrayTy.size)
                    }
                }
            case TypeKind.TYPE_POINTER =>
                if (let Some(pointerTy) <- (ty as PointerTy)) {
                    if (pointerTy.typeArgs.size == 1) {
                        return GetPointerTy(GetInstantiatedTy(pointerTy.typeArgs[0], typeMapping))
                    }
                }
            case TypeKind.TYPE_TUPLE =>
                if (let Some(tupleTy) <- (ty as TupleTy)) {
                    let args = instantiateArgs(tupleTy.typeArgs, typeMapping)
                    return GetTupleTy(args, isClosureTy: tupleTy.isClosureTy)
                }
            case TypeKind.TYPE_FUNC =>
                if (let Some(funcTy) <- (ty as FuncTy)) {
                    let params = instantiateArgs(funcTy.paramTys, typeMapping)
                    let ret = GetInstantiatedTy(funcTy.retTy, typeMapping)
                    let cfg = funcTy.CopyConfig()
                    return GetFunctionTy(params, ret, cfg: cfg)
                }
            case TypeKind.TYPE_CLASS =>
                if (let Some(classTy) <- (ty as ClassThisTy)) {
                    if (let Some(decl) <- classTy.declPtr) {
                        return GetClassThisTy(decl, instantiateArgs(classTy.typeArgs, typeMapping))
                    }
                }
                if (let Some(classTy) <- (ty as ClassTy)) {
                    if (let Some(decl) <- classTy.declPtr) {
                        return GetClassTy(decl, instantiateArgs(classTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_INTERFACE =>
                if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
                    if (let Some(decl) <- interfaceTy.declPtr) {
                        return GetInterfaceTy(decl, instantiateArgs(interfaceTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_STRUCT =>
                if (let Some(structTy) <- (ty as StructTy)) {
                    if (let Some(decl) <- structTy.declPtr) {
                        return GetStructTy(decl, instantiateArgs(structTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_ENUM =>
                if (let Some(refEnumTy) <- (ty as RefEnumTy)) {
                    if (let Some(decl) <- refEnumTy.declPtr) {
                        return GetRefEnumTy(decl, instantiateArgs(refEnumTy.typeArgs, typeMapping))
                    }
                }
                if (let Some(enumTy) <- (ty as EnumTy)) {
                    if (let Some(decl) <- enumTy.declPtr) {
                        return GetEnumTy(decl, typeArgs: instantiateArgs(enumTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE =>
                if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
                    if (let Some(decl) <- aliasTy.declPtr) {
                        return GetTypeAliasTy(decl, instantiateArgs(aliasTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_UNION =>
                if (let Some(unionTy) <- (ty as UnionTy)) {
                    return GetUnionTy(instantiateArgs(unionTy.tys, typeMapping))
                }
            case TypeKind.TYPE_INTERSECTION =>
                if (let Some(intersectionTy) <- (ty as IntersectionTy)) {
                    return GetIntersectionTy(instantiateArgs(intersectionTy.tys, typeMapping))
                }
            case _ => ()
        }
        return ty
    }

    // C++ src/Sema/TypeManager.cpp:399-409 TypeManager::ApplyTypeSubstForTy.
    public func ApplyTypeSubstForTy(typeMapping: TypeSubst, ty: Ty): Ty {
        if (typeMapping.IsEmpty()) {
            return ty
        }
        let tyVarScope = BeginTyVarScope(this)
        let substPack = SubstPack()
        PackMapping(substPack, typeMapping)
        let result = ApplySubstPack(ty, substPack)
        EndTyVarScope(tyVarScope)
        return result
    }

    public func ApplyTypeSubstForTys(subst: TypeSubst, tys: TySet): TySet {
        let out = TySet()
        for (ty in tys.values) {
            out.Add(ApplyTypeSubstForTy(subst, ty))
        }
        return out
    }

    private func getSolvedU2I(maps: SubstPack): TypeSubst {
        let out = TypeSubst()
        var mapIdx: Int64 = 0
        while (mapIdx < maps.u2i.entries.size) {
            let tyVar = maps.u2i.entries.KeyAt(mapIdx)
            let ty = maps.u2i.entries.ValueAt(mapIdx)
            if (let Some(instTv) <- (ty as GenericsTy)) {
                if (let Some(_) <- maps.inst.Get(instTv)) {
                    out.Put(tyVar.value, ty)
                }
            }
            mapIdx++
        }
        return out
    }

    public func ApplySubstPack(declaredTy: Ty, maps: SubstPack, ignoreUnsolved!: Bool = false): Ty {
        let u2i = if (ignoreUnsolved) { getSolvedU2I(maps) } else { maps.u2i }
        let afterU2I = GetInstantiatedTy(declaredTy, u2i)
        return GetBestInstantiatedTy(afterU2I, maps.inst)
    }

    public func ApplySubstPackNonUniq(declaredTy: Ty, maps: SubstPack, ignoreUnsolved!: Bool = false): TySet {
        let u2i = if (ignoreUnsolved) { getSolvedU2I(maps) } else { maps.u2i }
        return GetInstantiatedTys(GetInstantiatedTy(declaredTy, u2i), maps.inst)
    }

    public func InstOf(ty: Ty): Ty {
        if (instCtxScopes.isEmpty()) {
            return ty
        }
        let topIndex = instCtxScopes.size - 1
        return ApplySubstPack(ty, instCtxScopes[topIndex].maps)
    }

    public func RecoverUnivTyVar(ty: Ty): Ty {
        if (instCtxScopes.isEmpty()) {
            return ty
        }
        let mapping = instCtxScopes[instCtxScopes.size - 1].maps
        if (mapping.u2i.IsEmpty() || !NeedsInstantiation(ty)) { return ty }
        let i2uMap = TypeSubst()
        var mapIdx: Int64 = 0
        while (mapIdx < mapping.u2i.entries.size) {
            let tyVar = mapping.u2i.entries.KeyAt(mapIdx)
            let ty = mapping.u2i.entries.ValueAt(mapIdx)
            if (let Some(instTv) <- (ty as GenericsTy)) {
                i2uMap.Put(instTv, tyVar.value)
            }
            mapIdx++
        }
        return GetInstantiatedTy(ty, i2uMap)
    }

    public func GetInstMapping(): SubstPack {
        if (instCtxScopes.isEmpty()) {
            return SubstPack()
        }
        let topIndex = instCtxScopes.size - 1
        return instCtxScopes[topIndex].maps.Clone()
    }

    private func ensureInstTyVar(maps: SubstPack, tv: GenericsTy): Option<GenericsTy> {
        if (let Some(existing) <- maps.u2i.Get(tv)) {
            if (let Some(existingGen) <- (existing as GenericsTy)) {
                return existingGen
            }
        }
        if (tv.isPlaceholder) {
            return None
        }
        let instTv = AllocTyVar(srcId: tv.name)
        maps.u2i.Put(tv, instTv)
        return instTv
    }

    public func PackMapping(maps: SubstPack, m: MultiTypeSubst): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < m.entries.size) {
            let tyVar = m.entries.KeyAt(mapIdx)
            let tys = m.entries.ValueAt(mapIdx)
            if (tyVar.value.isPlaceholder) {
                var tyIdx: Int64 = 0
                while (tyIdx < tys.size) {
                    let ty = tys.ValueAt(tyIdx)
                    if (ty != Ptr<Ty>(tyVar.value)) {
                        maps.inst.Put(tyVar.value, ty.value)
                    }
                    tyIdx++
                }
            } else {
                if (let Some(instTv) <- ensureInstTyVar(maps, tyVar.value)) {
                    var tyIdx: Int64 = 0
                    while (tyIdx < tys.size) {
                        maps.inst.Put(instTv, tys.ValueAt(tyIdx).value)
                        tyIdx++
                    }
                }
            }
            mapIdx++
        }
    }

    public func PackMapping(maps: SubstPack, m: TypeSubst): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < m.entries.size) {
            let tyVar = m.entries.KeyAt(mapIdx)
            let ty = m.entries.ValueAt(mapIdx)
            if (tyVar.value.isPlaceholder) {
                if (!SameTy(tyVar.value, ty)) {
                    maps.inst.Put(tyVar.value, ty)
                }
            } else {
                if (let Some(instTv) <- ensureInstTyVar(maps, tyVar.value)) {
                    maps.inst.Put(instTv, ty)
                }
            }
            mapIdx++
        }
    }

    public func PackMapping(maps: SubstPack, tv: GenericsTy, instTy: Ty): Unit {
        if (tv.isPlaceholder) {
            if (!SameTy(tv, instTy)) {
                maps.inst.Put(tv, instTy)
            }
        } else {
            if (let Some(instTv) <- ensureInstTyVar(maps, tv)) {
                maps.inst.Put(instTv, instTy)
            }
        }
    }

    public func ZipSubstPack(mapping: SubstPack): MultiTypeSubst {
        let out = MultiTypeSubst()
        var mapIdx: Int64 = 0
        while (mapIdx < mapping.u2i.entries.size) {
            let tyVar = mapping.u2i.entries.KeyAt(mapIdx)
            let ty = mapping.u2i.entries.ValueAt(mapIdx)
            if (let Some(instVar) <- (ty as GenericsTy)) {
                if (let Some(instSet) <- mapping.inst.Get(instVar)) {
                    var tyIdx: Int64 = 0
                    while (tyIdx < instSet.size) {
                        out.Put(tyVar.value, instSet.ValueAt(tyIdx).value)
                        tyIdx++
                    }
                } else {
                    out.Put(tyVar.value, ty)
                }
            } else {
                out.Put(tyVar.value, ty)
            }
            mapIdx++
        }
        return out
    }

    public func MakeInstTyVar(maps: SubstPack, uTv: GenericsTy): Unit {
        let _ = ensureInstTyVar(maps, uTv)
    }

    public func MakeInstTyVar(maps: SubstPack, d: Decl): Unit {
        if (let Some(generic) <- d.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramTy) <- param.GetTy()) {
                    if (let Some(genTy) <- (paramTy as GenericsTy)) {
                        MakeInstTyVar(maps, genTy)
                    }
                }
            }
        }
    }

    public func GetTypeArgs(ty: Ty): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        if (let Some(arrayTy) <- (ty as ArrayTy)) {
            if (arrayTy.dims == 1u64) {
                for (arg in arrayTy.typeArgs) {
                    out.add(arg)
                }
                return out
            }
            if (!arrayTy.typeArgs.isEmpty() && arrayTy.dims > 1u64) {
                out.add(GetArrayTy(arrayTy.typeArgs[0], arrayTy.dims - 1u64))
                return out
            }
        }
        for (i in 0..ty.TypeArgCount()) { out.add(ty.TypeArgAt(i)) }
        return out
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

    public func GetRealExtendedTy(child: Ty, interfaceTy: Ty): Ty {
        if (interfaceTy.IsInterface() && child.IsClass() && !isTyExtendInterface(child, interfaceTy)) {
            if (let Some(superTy) <- getExtendInterfaceSuperTy(child, interfaceTy)) {
                return superTy
            }
        }
        return child
    }

    public func GetAllSuperTys(ty: Ty, typeMapping!: TypeSubst = TypeSubst(), withExtended!: Bool = true): TySet {
        return ReadAllSuperTys(ty, typeMapping: typeMapping, withExtended: withExtended).Clone()
    }

    // Read-only queries over the (possibly cached) super type set. They avoid the Clone() done by
    // GetAllSuperTys and never hand the cached TySet itself to the caller.
    internal func AnySuperTy(ty: Ty, pred: (Ty) -> Bool, withExtended!: Bool = true): Bool {
        for (superTy in readAllSuperTysNoSubst(ty, withExtended).values) {
            if (pred(superTy)) {
                return true
            }
        }
        return false
    }

    internal func ForEachSuperTy(ty: Ty, visit: (Ty) -> Unit, withExtended!: Bool = true): Unit {
        for (superTy in readAllSuperTysNoSubst(ty, withExtended).values) {
            visit(superTy)
        }
    }

    internal func CopyAllSuperTysTo(ty: Ty, dst: TySet, withExtended!: Bool = true): Unit {
        dst.AddAll(readAllSuperTysNoSubst(ty, withExtended))
    }

    // Internal callers borrow the cached set and must not change it.
    private func noSubstSuperTysFor(withExtended: Bool): HashMap<Int64, TySet> {
        return if (withExtended) { noSubstSuperTysWithExtended } else { noSubstSuperTys }
    }

    // Empty-mapping super-type read for callers that have no substitution at hand. A hit costs
    // one Int64 probe; only a miss allocates the empty TypeSubst the general path expects.
    private func readAllSuperTysNoSubst(ty: Ty, withExtended: Bool): TySet {
        if (let Some(cached) <- noSubstSuperTysFor(withExtended).get(ty.objectId)) {
            return cached
        }
        return ReadAllSuperTys(ty, typeMapping: TypeSubst(), withExtended: withExtended)
    }

    private func ReadAllSuperTys(ty: Ty, typeMapping!: TypeSubst = TypeSubst(), withExtended!: Bool = true): TySet {
        if (!Ty.IsTyCorrect(ty)) {
            return TySet()
        }
        let unsubstituted = typeMapping.IsEmpty()
        if (unsubstituted) {
            if (let Some(cached) <- noSubstSuperTysFor(withExtended).get(ty.objectId)) { return cached }
        } else {
            let key = SubstitutionCacheKey(ty.objectId, typeMapping, variant: withExtended)
            if (let Some(cached) <- tyToSuperTysMap.get(key)) { return cached }
        }
        let out = TySet()
        let maybeInstTy = ApplyTypeSubstForTy(typeMapping, ty)
        if (maybeInstTy.IsClassLike() || maybeInstTy.IsStruct()) {
            out.Add(maybeInstTy)
        } else if (let Some(genTy) <- (maybeInstTy as GenericsTy)) {
            out.AddAll(GetAllUpperBounds(genTy))
            out.Add(genTy)
        } else if (let Some(intersectionTy) <- (maybeInstTy as IntersectionTy)) {
            for (item in intersectionTy.tys) {
                out.AddAll(ReadAllSuperTys(item, typeMapping: typeMapping, withExtended: withExtended))
            }
            out.Add(intersectionTy)
        }
        if (ty.IsNominal()) {
            collectNominalSuperTys(ty, typeMapping, withExtended, out)
        }
        if (withExtended) {
            for (extendInterfaceTy in ReadAllExtendInterfaceTy(ty).values) {
                out.Add(GetInstantiatedTy(extendInterfaceTy, typeMapping))
            }
        }
        if (!ty.HasPlaceholder()) {
            if (unsubstituted) {
                noSubstSuperTysFor(withExtended)[ty.objectId] = out
            } else {
                tyToSuperTysMap[SubstitutionCacheKey(ty.objectId, typeMapping, variant: withExtended, snapshot: true)] = out
            }
        }
        return out
    }

    public func HasSuperTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst, withExtended!: Bool = true): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(superTy)) {
            return false
        }
        let maybeInstTy = if (typeMapping.IsEmpty()) { ty } else { GetInstantiatedTy(ty, typeMapping) }
        if (SameTy(maybeInstTy, superTy)) {
            return true
        }
        if (let Some(genTy) <- (maybeInstTy as GenericsTy)) {
            if (GetAllUpperBounds(genTy).Contains(superTy)) {
                return true
            }
        } else if (let Some(intersectionTy) <- (maybeInstTy as IntersectionTy)) {
            for (item in intersectionTy.tys) {
                if (HasSuperTy(item, superTy, typeMapping, withExtended: withExtended)) {
                    return true
                }
            }
        }
        if (ty.IsNominal() && hasNominalSuperTy(ty, superTy, typeMapping, withExtended)) {
            return true
        }
        return withExtended && HasExtendedInterfaceTy(ty, superTy, typeMapping)
    }

    public func GetAllCommonSuperTys(tys: TySet): TySet {
        if (tys.values.isEmpty()) {
            return TySet()
        }
        var supers = GetAllSuperTys(tys.values[0])
        let firstWithSelf = tys.values[0]
        if (Ty.IsTyCorrect(firstWithSelf)) {
            supers.Add(firstWithSelf)
        }
        let supersNext = TySet()
        for (ty in tys.values) {
            let supersCur = TySet()
            if (Ty.IsTyCorrect(ty)) {
                supersCur.AddAll(readAllSuperTysNoSubst(ty, true))
                supersCur.Add(ty)
            }
            for (candidate in supersCur.values) {
                if (supers.Contains(candidate)) {
                    supersNext.Add(candidate)
                }
            }
            supers.Clear()
            supers.AddAll(supersNext)
            supersNext.Clear()
        }
        return supers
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
        var idx = packageNames.size - 1
        while (idx >= 0) {
            if (!getResolvedImportedDeclsByName(file, packageNames[idx]).isEmpty() &&
                isVisibleInRelation(decl, relation)) {
                ret = true
            }
            idx--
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

    public func GetSubstituteMapping(nominalTy: Ty, typeMapping: TypeSubst): TypeSubst {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(nominalTy))) {
            let substituteMapping = GenerateTypeMapping(decl, nominalTy.typeArgs)
            var mapIdx: Int64 = 0
            while (mapIdx < substituteMapping.entries.size) {
                substituteMapping.entries.SetValueAt(mapIdx,
                    GetInstantiatedTy(substituteMapping.entries.ValueAt(mapIdx), typeMapping))
                mapIdx++
            }
            return substituteMapping
        }
        return TypeSubst()
    }

    public func GetAllSuperInterfaceTysBFS(decl: InheritableDecl): ArrayList<InterfaceTy> {
        let out = ArrayList<InterfaceTy>()
        let queue = ArrayList<InterfaceTy>()
        let mappings = ArrayList<TypeSubst>()
        for (ty in decl.GetSuperInterfaceTys()) {
            queue.add(ty)
            mappings.add(GetSubstituteMapping(ty, TypeSubst()))
        }
        var index: Int64 = 0
        while (index < queue.size) {
            let item = queue[index]
            let itemMapping = mappings[index]
            index++
            if (!containsInterface(out, item)) {
                out.add(item)
                if (let Some(interfaceDecl) <- item.declPtr) {
                    for (parentType in interfaceDecl.inheritedTypes) {
                        if (let Some(parentTy) <- parentType.GetTy()) {
                            if (let Some(parentInterfaceTy) <- (parentTy as InterfaceTy)) {
                                let parentMapping = GetSubstituteMapping(parentInterfaceTy, itemMapping)
                                if (let Some(instParent) <- (GetInstantiatedTy(parentInterfaceTy, itemMapping) as InterfaceTy)) {
                                    queue.add(instParent)
                                    mappings.add(parentMapping)
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    public func IsSubtype(leaf: Ty, root: Ty, implicitBoxed!: Bool = true, allowOptionBox!: Bool = true,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (refEq(leaf, root)) {
            return Ty.IsTyCorrect(leaf)
        }
        if (!Ty.IsTyCorrect(leaf) || !Ty.IsTyCorrect(root)) {
            return false
        }
        if (leaf.IsQuest() || root.IsQuest()) {
            return true
        }
        let ffiFastCheck = root.IsCType() && Ty.IsMetCType(leaf)
        let fastCheck = ffiFastCheck || SameTy(leaf, root) || (leaf.IsNothing() && !root.IsPlaceholder()) ||
            ((implicitBoxed || leaf.IsClassLike()) && root.IsAny() && !leaf.IsPlaceholder())
        if (fastCheck) {
            return true
        }
        if (IsCopyInterface(root) && IsModalCopyType(leaf)) { return true }
        if (root.IsNothing()) {
            return false
        }
        if (includeArkTSImplicitSupertype && IsArkTSRootInterface(root) && IsArkTSCompatibleLeaf(leaf, implicitBoxed)) {
            return true
        }
        let idKey = subtypeKey(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
        let generation = subtypeGeneration
        if (let Some(key) <- idKey) {
            if (let Some(cached) <- subtypeIdCache.get(key)) { return cached }
            subtypeIdCache[key] = false
            let result = ComputeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
            // Publish into the same row even when inference changes the live types.
            if (generation == canonicalTypes.generation) {
                if (leaf.HasPlaceholder() || root.HasPlaceholder()) {
                    subtypeIdCache.remove(key)
                } else if (result) {
                    subtypeIdCache[key] = true
                }
            }
            return result
        }
        let key = SubtypeCacheKey(leaf, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
            includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
        if (let Some(cached) <- subtypeCache.get(key)) { return cached }
        if (!activeStructuralSubtypes.add(key)) { return false }
        let result: Bool
        try {
            result = ComputeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
        } finally {
            activeStructuralSubtypes.remove(key)
        }
        // Structural keys retain both types. Limit completed entries independently of recursion.
        if (generation == canonicalTypes.generation && !leaf.HasPlaceholder() && !root.HasPlaceholder()) {
            if (subtypeCache.size >= SUBTYPE_STRUCTURAL_CACHE_LIMIT) { subtypeCache.clear() }
            subtypeCache[key] = result
        }
        return result
    }

    private func ComputeSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        var result = false
        if (isCommonAndSpecificRelation(leaf, root)) {
            result = true
        } else if (isPlaceholderSubtype(leaf, root)) {
            result = true
        } else if (isGenericSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)) {
            result = true
        } else if (isClassLikeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)) {
            result = true
        } else if (isPointerSubtype(leaf, root)) {
            result = true
        } else if (isStructOrEnumSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)) {
            result = true
        } else if (IsFuncSubtype(leaf, root, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
            result = true
        } else if (IsTupleSubtype(leaf, root, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
            result = true
        } else if (isArraySubtype(leaf, root)) {
            result = true
        } else if (isVArraySubtype(leaf, root)) {
            result = true
        } else if (isPrimitiveSubtype(leaf, root)) {
            result = true
        } else if (implicitBoxed && !leaf.IsGeneric() && root.IsInterface()) {
            if (ReadAllExtendInterfaceTy(leaf).Contains(root)) {
                result = true
            } else if ((leaf.HasPlaceholder() || root.HasPlaceholder()) &&
                LocalTypeArgumentSynthesis.Unify(this, constraints, leaf, root)) {
                result = true
            }
        }
        return result
    }

    public func IsFuncSubtype(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (let Some(leftFunc) <- (leaf as FuncTy)) {
            if (let Some(rightFunc) <- (root as FuncTy)) {
                if (leftFunc.retMode.IsSubMode(rightFunc.retMode) &&
                    IsFuncParametersSubtype(leftFunc, rightFunc, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    let noCast = leftFunc.noCast || rightFunc.noCast
                    return IsSubtype(leftFunc.retTy, rightFunc.retTy, implicitBoxed: noCast,
                        includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
                }
            }
        }
        return false
    }

    public func IsFuncParametersSubtype(leaf: FuncTy, root: FuncTy,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (leaf.paramTys.size != root.paramTys.size) {
            return false
        }
        let noCast = leaf.noCast || root.noCast
        for (idx in 0..leaf.paramTys.size) {
            if (!root.ParamMode(idx).IsSubMode(leaf.ParamMode(idx)) ||
                !IsSubtype(root.paramTys[idx], leaf.paramTys[idx], implicitBoxed: noCast,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                return false
            }
        }
        return leaf.isC == root.isC && leaf.hasVariableLenArg == root.hasVariableLenArg
    }

    public func IsTupleSubtype(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (let Some(leftTuple) <- (leaf as TupleTy)) {
            if (let Some(rightTuple) <- (root as TupleTy)) {
                if (leftTuple.typeArgs.size != rightTuple.typeArgs.size) {
                    return false
                }
                for (idx in 0..leftTuple.typeArgs.size) {
                    if (!IsSubtype(leftTuple.typeArgs[idx], rightTuple.typeArgs[idx], implicitBoxed: false,
                        includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                        return false
                    }
                }
                return true
            }
        }
        return false
    }

    public func IsTyEqual(subTy: Ty, baseTy: Ty): Bool {
        try (cs = constraints.CommitScope()) {
            if (IsSubtype(subTy, baseTy, implicitBoxed: false, allowOptionBox: false) &&
                IsSubtype(baseTy, subTy, implicitBoxed: false, allowOptionBox: false)) {
                return true
            }
            constraints.Reset()
            return false
        }
        return false
    }

    public func IsPlaceholderEqual(leaf: Ty, root: Ty): Bool {
        return leaf.IsPlaceholder() && root.IsPlaceholder() && SameTy(leaf, root)
    }

    public func IsLitBoxableType(leaf: Ty, root: Ty): Bool {
        if (!Ty.IsTyCorrect(leaf) || !Ty.IsTyCorrect(root)) {
            return false
        }
        if (SameTy(leaf, root) || (root.IsInteger() && leaf.IsInteger()) ||
            (root.IsFloating() && leaf.IsFloating())) {
            return true
        }
        if (IsSubtype(leaf, root)) {
            return true
        }
        if (root.IsCoreOptionType() && root.TypeArgCount() == 1) {
            return IsLitBoxableType(leaf, root.TypeArgAt(0))
        }
        return false
    }

    public func HasExtensionRelation(childTy: Ty, interfaceTy: Ty): Bool {
        if (!Ty.IsTyCorrect(childTy) || !Ty.IsTyCorrect(interfaceTy)) {
            return false
        }
        let validRelation = childTy.kind != TypeKind.TYPE_INTERFACE && childTy.kind != TypeKind.TYPE_NOTHING &&
            interfaceTy.kind == TypeKind.TYPE_INTERFACE
        if (!validRelation) {
            return false
        }
        if (interfaceTy.IsAny()) {
            return true
        }
        if (!childTy.IsClass()) {
            return readAllSuperTysNoSubst(childTy, true).Contains(interfaceTy)
        }
        return ReadAllExtendInterfaceTy(childTy).Contains(interfaceTy)
    }

    public func IsFuncParameterTypesIdentical(t1: FuncTy, t2: FuncTy): Bool {
        if (!Ty.IsTyCorrect(t1) || !Ty.IsTyCorrect(t2) || t1.paramTys.size != t2.paramTys.size) {
            return false
        }
        for (idx in 0..t2.paramTys.size) {
            if (t1.ParamMode(idx) != t2.ParamMode(idx) ||
                CheckTypeCompatibility(t1.paramTys[idx], t2.paramTys[idx], implicitBoxed: false) !=
                TypeCompatibility.IDENTICAL) {
                return false
            }
        }
        return true
    }

    public func IsFuncParameterTypesIdentical(paramTys1: ArrayList<Ty>, paramTys2: ArrayList<Ty>,
        typeMapping!: TypeSubst = TypeSubst()): Bool {
        if (paramTys1.size != paramTys2.size) {
            return false
        }
        for (idx in 0..paramTys2.size) {
            let paramTy1 = GetInstantiatedTy(paramTys1[idx], typeMapping)
            if (CheckTypeCompatibility(paramTy1, paramTys2[idx], implicitBoxed: false) !=
                TypeCompatibility.IDENTICAL) {
                return false
            }
        }
        return true
    }

    public func CheckTypeCompatibility(lvalue: Ty, rvalue: Ty, implicitBoxed!: Bool = true,
        isGeneric!: Bool = false): TypeCompatibility {
        if (!Ty.IsTyCorrect(lvalue) || !Ty.IsTyCorrect(rvalue)) {
            return TypeCompatibility.INCOMPATIBLE
        }
        if (SameTy(lvalue, rvalue) || isCommonAndSpecificRelation(lvalue, rvalue)) {
            return TypeCompatibility.IDENTICAL
        }
        if (IsSubtype(lvalue, rvalue, implicitBoxed: implicitBoxed)) {
            return TypeCompatibility.SUBTYPE
        }
        if (isGeneric && checkGenericType(lvalue, rvalue, implicitBoxed)) {
            return TypeCompatibility.IDENTICAL
        }
        if (lvalue.IsEnum() && rvalue.IsEnum()) {
            if (let Some(leftEnum) <- (lvalue as EnumTy)) {
                if (let Some(rightEnum) <- (rvalue as EnumTy)) {
                    if (isEnumCompatibleForSubtype(leftEnum, rightEnum, implicitBoxed)) {
                        return TypeCompatibility.IDENTICAL
                    }
                }
            }
        }
        return TypeCompatibility.INCOMPATIBLE
    }

    public func CheckGenericDeclInstantiation(d: Option<Decl>, typeArgs: ArrayList<Ty>): Bool {
        if (let Some(decl) <- d) {
            if (typeArgs.isEmpty()) {
                return true
            }
            let genericParamTys = GetDeclTypeParams(decl)
            if (let Some(genericDecl) <- decl.GetGeneric()) {
                for (constraint in genericDecl.genericConstraints) {
                    if (let None <- constraint.refType) {
                        return false
                    }
                }
            }
            if (genericParamTys.size != typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!genericParamTys[idx].HasGeneric() && !SameTy(genericParamTys[idx], typeArgs[idx])) {
                    return false
                }
                idx++
            }
            let generic = decl.GetGeneric()
            if (generic.isNone()) { return decl.astKind == ASTKind.EXTEND_DECL }
            // Without constraints only the instantiated receiver of an extension needs checking.
            let constrained = !generic.getOrThrow().genericConstraints.isEmpty()
            if (constrained) {
                if (let Some(value) <- getDeclInstantiationStatus(decl, typeArgs)) { return value }
            } else if (decl.astKind != ASTKind.EXTEND_DECL) {
                return true
            }
            let instantiateMap = GenerateTypeMapping(decl, typeArgs)
            if (decl.astKind == ASTKind.EXTEND_DECL) {
                idx = 0
                while (idx < typeArgs.size) {
                    let instantiatedParam = GetInstantiatedTy(genericParamTys[idx], instantiateMap)
                    if (!SameTy(instantiatedParam, typeArgs[idx])) {
                        if (constrained) { addDeclInstantiationStatus(decl, typeArgs, false) }
                        return false
                    }
                    idx++
                }
            }
            if (!constrained) { return true }
            let result = CheckGenericConstraints(decl, instantiateMap)
            addDeclInstantiationStatus(decl, typeArgs, result)
            return result
        }
        return false
    }

    public func CheckExtendWithConstraint(ty: Ty, extendDecl: Option<ExtendDecl>): Bool {
        if (let Some(value) <- extendDecl) {
            let declOpt: Option<Decl> = value as Decl
            return CheckGenericDeclInstantiation(declOpt, GetTypeArgs(ty))
        }
        return false
    }

    private func hasVisitedGenericMappingTy(visited: HashSet<Int64>, ty: Ty): Bool {
        return visited.contains(ty.objectId)
    }

    private func IsInheritableType(ty: Ty): Bool {
        if (!Ty.IsTyCorrect(ty) || !ty.IsClassLike()) {
            return false
        }
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            return !decl.TestAttr(Attribute.IN_REFERENCE_CYCLE)
        }
        return false
    }

    private func generateGenericMappingVisit(m: MultiTypeSubst, baseType: Ty, visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(baseType) || hasVisitedGenericMappingTy(visited, baseType)) {
            return
        }
        visited.add(baseType.objectId)
        generateExtendGenericMappingVisit(m, baseType, visited)
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(baseType))) {
            generateStructDeclGenericMappingVisit(m, decl, baseType, visited)
        }
    }

    private func generateExtendGenericMappingVisit(m: MultiTypeSubst, baseType: Ty, visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(baseType)) {
            return
        }
        for (extendDecl in GetAllExtendsByTy(baseType)) {
            generateStructDeclGenericMappingVisit(m, extendDecl, baseType, visited)
        }
    }

    private func generateStructDeclGenericMappingVisit(m: MultiTypeSubst, decl: InheritableDecl, targetTy: Ty,
        visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(targetTy)) {
            return
        }
        MergeTypeSubstToMultiTypeSubst(m, GenerateTypeMapping(decl, targetTy.typeArgs))
        for (inheritedType in decl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                if (IsInheritableType(inheritedTy)) {
                    generateGenericMappingVisit(m, inheritedTy, visited)
                }
            }
        }
    }

    private func generateGenericMappingVisit(m: SubstPack, baseType: Ty, visited: HashSet<Int64>, contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(baseType) || hasVisitedGenericMappingTy(visited, baseType)) {
            return
        }
        visited.add(baseType.objectId)
        generateExtendGenericMappingVisit(m, baseType, visited, contextual)
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(baseType))) {
            generateStructDeclGenericMappingVisit(m, decl, baseType, visited, contextual)
        }
    }

    private func generateExtendGenericMappingVisit(m: SubstPack, baseType: Ty, visited: HashSet<Int64>,
        contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(baseType)) {
            return
        }
        for (extendDecl in GetAllExtendsByTy(baseType)) {
            generateStructDeclGenericMappingVisit(m, extendDecl, baseType, visited, contextual)
        }
    }

    private func generateStructDeclGenericMappingVisit(m: SubstPack, decl: InheritableDecl, targetTy: Ty,
        visited: HashSet<Int64>, contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(targetTy)) {
            return
        }
        if (contextual) {
            GenerateTypeMapping(this, m, decl, targetTy.typeArgs)
        } else {
            let typeArgs = ArrayList<Ty>()
            for (i in 0..targetTy.TypeArgCount()) {
                let argTy = targetTy.TypeArgAt(i)
                typeArgs.add(GetInstantiatedTy(argTy, m.u2i))
            }
            GenerateTypeMapping(this, m, decl, typeArgs)
        }
        for (inheritedType in decl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                if (IsInheritableType(inheritedTy)) {
                    generateGenericMappingVisit(m, inheritedTy, visited, false)
                }
            }
        }
    }

    public func GenerateStructDeclGenericMapping(m: MultiTypeSubst, decl: InheritableDecl, targetTy: Ty): Unit {
        let visited = HashSet<Int64>()
        generateStructDeclGenericMappingVisit(m, decl, targetTy, visited)
    }

    public func GenerateGenericMapping(m: MultiTypeSubst, baseType: Ty): Unit {
        let visited = HashSet<Int64>()
        generateGenericMappingVisit(m, baseType, visited)
    }

    public func GenerateGenericMapping(m: SubstPack, baseType: Ty): Unit {
        let visited = HashSet<Int64>()
        generateGenericMappingVisit(m, baseType, visited, true)
    }

    public func GenerateTypeMappingForUpperBounds(m: SubstPack, ma: MemberAccess, target: Decl): Unit {
        let entries = ma.GetFoundUpperBoundMapOrNone() ?? return ()
        for ((foundTarget, upperBounds) in entries) {
            if (foundTarget == target) {
                for (upperBound in upperBounds) {
                    GenerateGenericMapping(m, upperBound)
                }
                return
            }
        }
    }

    public func GenerateTypeMappingForUpperBounds(m: MultiTypeSubst, ma: MemberAccess, target: Decl): Unit {
        let entries = ma.GetFoundUpperBoundMapOrNone() ?? return ()
        for ((foundTarget, upperBounds) in entries) {
            if (foundTarget == target) {
                for (upperBound in upperBounds) {
                    GenerateGenericMapping(m, upperBound)
                }
                return
            }
        }
    }

    public func GenerateGenericMappingFromGeneric(parentDecl: Decl, childDecl: Decl): TypeSubst {
        let out = TypeSubst()
        if (let Some(parentGeneric) <- parentDecl.GetGeneric()) {
            if (let Some(childGeneric) <- childDecl.GetGeneric()) {
                if (parentGeneric.typeParameters.size == childGeneric.typeParameters.size) {
                    var idx: Int64 = 0
                    while (idx < parentGeneric.typeParameters.size) {
                        if (let Some(parentParamTy) <- parentGeneric.typeParameters[idx].GetTy()) {
                            if (let Some(parentGenTy) <- (parentParamTy as GenericsTy)) {
                                if (let Some(childParamTy) <- childGeneric.typeParameters[idx].GetTy()) {
                                    out.Put(parentGenTy, childParamTy)
                                }
                            }
                        }
                        idx++
                    }
                }
            }
        }
        return out
    }

    public func GenerateStructDeclTypeMapping(decl: Decl): MultiTypeSubst {
        let out = MultiTypeSubst()
        if (!decl.IsNominalDecl()) {
            return out
        }
        var parentTy = decl.GetTy()
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                parentTy = extendedType.GetTy()
            } else {
                return out
            }
        }
        if (let Some(value) <- parentTy) {
            GenerateGenericMapping(out, value)
        }
        return out
    }

    public func ReplaceIdealTy(ty: Ty): Ty {
        return ReplaceIdealTy(ty, IsBodySemaWorker(), None)
    }

    private func ReplaceIdealTy(ty: Ty, functional: Bool, memo: Option<HashMap<Int64, Ty>>): Ty {
        if (!Ty.IsTyCorrect(ty)) {
            return ty
        }
        if (ty.kind == TypeKind.TYPE_IDEAL_INT) {
            return GetPrimitiveTy(TypeKind.TYPE_INT64)
        }
        if (ty.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            return GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
        }
        match (ty.kind) {
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE | TypeKind.TYPE_ENUM |
                TypeKind.TYPE_ARRAY | TypeKind.TYPE_POINTER | TypeKind.TYPE_TUPLE => ()
            case _ => return ty
        }
        let nonInterned = ty.tyId == TyId.INVALID && !ty.isEphemeralInterned
        if (!functional && nonInterned) {
            for (i in 0..ty.typeArgs.size) { ty.typeArgs[i] = ReplaceIdealTy(ty.typeArgs[i], false, None) }
            ty.RefreshAggregateFlags()
            return ty
        }
        if (!functional) { return ReplaceIdealComposite(ty, false, None, nonInterned) }
        let replacements = memo ?? HashMap<Int64, Ty>()
        if (let Some(replacement) <- replacements.get(ty.objectId)) { return replacement }
        let replacement = ReplaceIdealComposite(ty, true, Some(replacements), nonInterned)
        replacements[ty.objectId] = replacement
        return replacement
    }

    private func ReplaceIdealComposite(ty: Ty, functional: Bool, memo: Option<HashMap<Int64, Ty>>,
        nonInterned: Bool): Ty {
        // Rebuild only if an argument changes, keeping the published descriptor
        // and the object it indexes consistent.
        var args: Array<Ty> = []
        for (i in 0..ty.typeArgs.size) {
            let arg = ReplaceIdealTy(ty.typeArgs[i], functional, memo)
            if (args.isEmpty() && !refEq(arg, ty.typeArgs[i])) {
                args = ty.typeArgs.toArray()
            }
            if (!args.isEmpty()) { args[i] = arg }
        }
        if (args.isEmpty()) { return ty }
        if (nonInterned) { return CopyIdealComposite(ty, args) }

        match (ty) {
            case t: ClassThisTy => return GetClassThisTy(t.declPtr ?? return ty, args)
            case t: ClassTy => return GetClassTy(t.declPtr ?? return ty, args)
            case t: InterfaceTy => return GetInterfaceTy(t.declPtr ?? return ty, args)
            case t: RefEnumTy => return GetRefEnumTy(t.declPtr ?? return ty, args)
            case t: EnumTy => return GetEnumTy(t.declPtr ?? return ty, typeArgs: args)
            case t: ArrayTy => return GetArrayTy(args[0], t.dims)
            case _: PointerTy => return GetPointerTy(args[0])
            case t: TupleTy => return GetTupleTy(args, isClosureTy: t.isClosureTy)
            case _ => return ty
        }
    }

    // Preserve the shape and metadata of a non-interned type when replacing
    // its arguments. Canonical constructors can normalize raw shapes.
    private func CopyIdealComposite(ty: Ty, args: Array<Ty>): Ty {
        let copy: Ty = match (ty) {
            case t: ClassThisTy =>
                ClassThisTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: ClassTy => ClassTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: InterfaceTy => InterfaceTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: RefEnumTy => RefEnumTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: EnumTy => EnumTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: ClassLikeTy => ClassLikeTy(t.kind, t.commonDecl ?? throw ForeignBodyWriteException(), args)
            case t: ArrayTy => ArrayTy(args[0], t.dims)
            case _: PointerTy => PointerTy(args[0])
            case t: TupleTy => TupleTy(args, isClosureTy: t.isClosureTy)
            case _ => Ty(ty.kind, args: args)
        }
        copy.name = ty.name
        if ((let Some(original) <- (ty as ClassLikeTy)) && (let Some(result) <- (copy as ClassLikeTy))) {
            result.commonDecl = original.commonDecl
            for (subtype in original.directSubtypes) { result.directSubtypes.add(subtype) }
        }
        if ((let Some(original) <- (ty as ClassTy)) && (let Some(result) <- (copy as ClassTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
        }
        if ((let Some(original) <- (ty as InterfaceTy)) && (let Some(result) <- (copy as InterfaceTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
        }
        if ((let Some(original) <- (ty as EnumTy)) && (let Some(result) <- (copy as EnumTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
            result.hasCorrespondRefEnumTy = original.hasCorrespondRefEnumTy
            for ((field, index) in original.fieldMap) { result.fieldMap[field] = index }
        }
        return copy
    }

    public func GetAllExtendInterfaceTy(ty: Ty): TySet {
        return ReadAllExtendInterfaceTy(ty).Clone()
    }

    // Internal callers borrow the cached set and must not change it.
    private func ReadAllExtendInterfaceTy(ty: Ty): TySet {
        if (!Ty.IsTyCorrect(ty)) {
            return TySet()
        }
        if (let Some(cached) <- tyExtendInterfaceTyMap.get(ty.objectId)) {
            return cached
        }
        let out = getAllExtendInterfaceTyHelper(GetAllExtendsByTy(ty), GetTypeArgs(ty))
        if (ty.IsClass()) {
            let directSupers = readAllSuperTysNoSubst(ty, false)
            for (superTy in directSupers.values) {
                if (SameTy(superTy, ty)) {
                    continue
                }
                if (let Some(classTy) <- (superTy as ClassTy)) {
                    if (let Some(classDecl) <- classTy.declPtr) {
                        out.AddAll(getAllExtendInterfaceTyHelper(GetDeclExtends(classDecl), GetTypeArgs(superTy)))
                    }
                }
            }
        }
        if (!ty.HasPlaceholder()) {
            tyExtendInterfaceTyMap[ty.objectId] = out
        }
        return out
    }

    public func HasExtendedInterfaceTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(superTy)) {
            return false
        }
        if (HasExtendInterfaceTyHelper(superTy, GetAllExtendsByTy(ty), GetTypeArgs(ty))) {
            return true
        }
        if (ty.IsClass()) {
            if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
                let substituteMapping = GetSubstituteMapping(ty, typeMapping)
                for (inheritedType in decl.inheritedTypes) {
                    if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                        if (inheritedTy.IsClass() && IsInheritableType(inheritedTy)) {
                            return HasExtendedInterfaceTy(inheritedTy, superTy, substituteMapping)
                        }
                    }
                }
            }
        }
        return false
    }

    public func GetTyForExtendMap(ty: Ty): Ty {
        if (ty.IsArray()) {
            return GetArrayTy()
        }
        if (ty.IsPointer()) {
            return GetPointerTy(TypeManager.GetInvalidTy())
        }
        if (let Some(genericTy) <- Ty.GetGenericTyOfInsTy(ty)) {
            return genericTy
        }
        return ty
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
        let extendedTy = GetRealExtendedTy(child, interfaceTy)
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

    public func GetOverrideDeclInClassLike(baseDecl: Decl, funcDecl: FuncDecl,
        withAbstractOverrides!: Bool = false): Option<Decl> {
        for (member in baseDecl.GetMemberDecls()) {
            if (member.astKind != ASTKind.FUNC_DECL && member.astKind != ASTKind.PROP_DECL) {
                continue
            }
            if ((!withAbstractOverrides && member.TestAttr(Attribute.ABSTRACT)) ||
                member.TestAttr(Attribute.GENERIC)) {
                continue
            }
            if (let Some(memberFunc) <- (member as FuncDecl)) {
                if (IsFuncDeclSubType(memberFunc, funcDecl)) {
                    return memberFunc
                }
            } else if (let Some(propDecl) <- (member as PropDecl)) {
                for (getter in propDecl.getters) {
                    if (IsFuncDeclSubType(getter, funcDecl)) {
                        return getter
                    }
                }
                for (setter in propDecl.setters) {
                    if (IsFuncDeclSubType(setter, funcDecl)) {
                        return setter
                    }
                }
            }
        }
        return None
    }

    public func GetTopOverriddenFuncDecl(funcDecl: Option<FuncDecl>): Option<FuncDecl> {
        let fd = funcDecl.getOrThrow()
        let generic = fd.genericDecl.flatMap({ decl => decl as FuncDecl })
        let seed = generic ?? fd
        // Instantiation writes TypeManager caches; serialize the entire resolver walk.
        let tops = synchronized(overrideResolverImplMutex) {
            OverrideFunctionResolver(this).GetTopOverriddenFuncs(fd.outerDecl.getOrThrow().GetTy().getOrThrow(), seed)
        }
        if (!tops.isEmpty()) {
            return tops.iterator().next().getOrThrow()
        }
        return fd
    }

    public func IsFuncDeclSubType(decl: FuncDecl, funcDecl: FuncDecl): Bool {
        if (!SameModalInputs(decl, funcDecl)) { return false }
        if (decl.identifier != funcDecl.identifier) {
            return false
        }
        if (let Some(leftTy) <- decl.GetTy()) {
            if (let Some(leftFuncTy) <- (leftTy as FuncTy)) {
                if (let Some(rightTy) <- funcDecl.GetTy()) {
                    if (let Some(rightFuncTy) <- (rightTy as FuncTy)) {
                        return IsFuncTySubType(leftFuncTy, rightFuncTy)
                    }
                }
            }
        }
        return false
    }

    public func IsFuncTySubType(type1: FuncTy, type2: FuncTy): Bool {
        return type1.retMode.IsSubMode(type2.retMode) && IsFuncParameterTypesIdentical(type1, type2) &&
            IsSubtype(type1.retTy, type2.retTy)
    }

    public func IsFuncDeclEqualType(decl: FuncDecl, funcDecl: FuncDecl): Bool {
        return IsFuncDeclSubType(decl, funcDecl) && IsFuncDeclSubType(funcDecl, decl)
    }

    public func IsExtendInheritRelation(r: ExtendDecl, l: ExtendDecl): (Bool, Bool) {
        var hasInheritRelat = false
        var isRSuper = false
        let mapping = GenerateTypeMappingByTy(r.GetTy(), l.GetTy())
        for (lSuper in l.inheritedTypes) {
            for (rSuper in r.inheritedTypes) {
                let lTy = GetInstantiatedTy(lSuper.GetTy().getOrThrow(), mapping)
                let rTy = GetInstantiatedTy(rSuper.GetTy().getOrThrow(), mapping)
                if (IsSubtype(lTy, rTy)) {
                    isRSuper = true
                }
                if (isRSuper || IsSubtype(rTy, lTy)) {
                    hasInheritRelat = true
                    break
                }
            }
        }
        return (hasInheritRelat, isRSuper)
    }

    public func PairIsOverrideOrImpl(child: Decl, parent: Decl, baseTy!: Option<Ty> = None,
        parentTy!: Option<Ty> = None): Bool {
        if (child.astKind != parent.astKind || child.identifier != parent.identifier) {
            return false
        }
        if (let Some(childFunc) <- (child as FuncDecl)) {
            if (let Some(parentFunc) <- (parent as FuncDecl)) {
                return IsOverrideOrShadow(childFunc, parentFunc, baseTy, parentTy)
            }
        } else if (let Some(childProp) <- (child as PropDecl)) {
            if (let Some(parentProp) <- (parent as PropDecl)) {
                return IsOverrideOrShadow(childProp, parentProp, baseTy)
            }
        }
        return false
    }

    private func IsOverrideOrShadow(src: FuncDecl, target: FuncDecl, baseTy: Option<Ty>,
        expectInstParent: Option<Ty>): Bool {
        if (src.TestAttr(Attribute.IS_BROKEN) || target.TestAttr(Attribute.IS_BROKEN)) {
            return false
        }
        if (!SameModalInputs(src, target)) { return false }
        if (let Some(cached) <- GetOverrideCache(Some(src), Some(target), baseTy, expectInstParent)) {
            return cached
        }
        if (src.TestAttr(Attribute.STATIC) != target.TestAttr(Attribute.STATIC)) {
            return false
        }
        let srcFuncTy = GetFuncTyForOverride(src)
        let targetFuncTy = GetFuncTyForOverride(target)
        let mts = GenerateOverrideTypeMapping(src, target, expectInstParent)
        let usefulTys = CollectOverrideUsefulTys(srcFuncTy, targetFuncTy, src, target)
        for (typeMapping in ExpandMultiTypeSubst(mts, usefulTys)) {
            let srcParamTys = GetOverrideParamTys(src, srcFuncTy)
            let targetParamTys = GetOverrideParamTys(target, targetFuncTy)
            if (srcParamTys.size != targetParamTys.size) {
                AddOverrideCache(src, target, baseTy, expectInstParent, false)
                return false
            }
            AddInterfaceBaseMappingIfNeeded(typeMapping, src.outerDecl, target.outerDecl, baseTy)
            let instantiatedSrcParams = InstantiateTyList(srcParamTys, typeMapping)
            let instantiatedTargetParams = InstantiateTyList(targetParamTys, typeMapping)
            if (IsFuncParameterTypesIdentical(instantiatedSrcParams, instantiatedTargetParams)) {
                if (IsCrossPlatformPair(src, target)) {
                    continue
                }
                AddOverrideCache(src, target, baseTy, expectInstParent, true)
                return true
            }
        }
        AddOverrideCache(src, target, baseTy, expectInstParent, false)
        return false
    }

    private func IsOverrideOrShadow(src: PropDecl, target: PropDecl, baseTy: Option<Ty>): Bool {
        if (PropertyMode(src) != PropertyMode(target)) { return false }
        if (let None <- src.outerDecl) {
            return false
        }
        let outerDecl = src.outerDecl.getOrThrow()
        let mts = GenerateStructDeclTypeMapping(outerDecl)
        let typeMapping = MultiTypeSubstToTypeSubst(mts)
        AddInterfaceBaseMappingIfNeeded(typeMapping, src.outerDecl, target.outerDecl, baseTy)
        if (let Some(srcTy) <- GetPropOverrideTy(src)) {
            if (let Some(targetTy) <- GetPropOverrideTy(target)) {
                return SameTy(srcTy, GetInstantiatedTy(targetTy, typeMapping))
            }
        }
        return false
    }

    private func GenerateOverrideTypeMapping(src: FuncDecl, target: FuncDecl,
        expectInstParent: Option<Ty>): MultiTypeSubst {
        let mts = MultiTypeSubst()
        if (let Some(parentTy) <- expectInstParent) {
            if (let Some(targetOuter) <- target.outerDecl) {
                MergeTypeSubstToMultiTypeSubst(mts, GenerateTypeMappingByTy(targetOuter.GetTy(), Some(parentTy)))
            }
            if (let Some(srcOuter) <- src.outerDecl) {
                if (let Some(targetOuter) <- target.outerDecl) {
                    if (let Some(srcOuterTy) <- srcOuter.GetTy()) {
                        if (let Some(targetOuterTy) <- targetOuter.GetTy()) {
                            for (promotedTy in Promotion(this).Promote(srcOuterTy, targetOuterTy).values) {
                                MergeTypeSubstToMultiTypeSubst(mts,
                                    GenerateTypeMappingByTy(Some(promotedTy), Some(parentTy)))
                            }
                        }
                    }
                }
            }
            if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
                MergeTypeSubstToMultiTypeSubst(mts, GenerateGenericMappingFromGeneric(target, src))
            }
            return mts
        }
        if (let Some(srcOuter) <- src.outerDecl) {
            if (Ty.IsTyCorrect(srcOuter.GetTy())) {
                MergeMultiTypeSubsts(mts, GenerateStructDeclTypeMapping(srcOuter))
            }
        }
        if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
            MergeTypeSubstToMultiTypeSubst(mts, GenerateGenericMappingFromGeneric(target, src))
        }
        return mts
    }

    private func AddInterfaceBaseMappingIfNeeded(typeMapping: TypeSubst, srcOuter: Option<Decl>,
        targetOuter: Option<Decl>, baseTy: Option<Ty>): Unit {
        if (let Some(base) <- baseTy) {
            if (!Ty.IsTyCorrect(base)) {
                return
            }
            if (let Some(srcOuterDecl) <- srcOuter) {
                if (let Some(targetOuterDecl) <- targetOuter) {
                    if ((let Some(_) <- (srcOuterDecl as InterfaceDecl)) &&
                        (let Some(_) <- (targetOuterDecl as InterfaceDecl))) {
                        if (let Some(targetOuterTy) <- targetOuterDecl.GetTy()) {
                            if (let Some(srcOuterTy) <- srcOuterDecl.GetTy()) {
                                let parentStructTy = GetInstantiatedTy(targetOuterTy, typeMapping)
                                let childStructTy = GetInstantiatedTy(srcOuterTy, typeMapping)
                                if (!IsSubtype(childStructTy, parentStructTy)) {
                                    let baseMapping = MultiTypeSubst()
                                    GenerateGenericMapping(baseMapping, base)
                                    mergeTypeSubst(typeMapping, MultiTypeSubstToTypeSubst(baseMapping))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func CollectOverrideUsefulTys(srcFuncTy: Option<FuncTy>, targetFuncTy: Option<FuncTy>,
        src: FuncDecl, target: FuncDecl): TySet {
        let usefulTys = TySet()
        if (let Some(srcTy) <- srcFuncTy) {
            usefulTys.Add(srcTy)
        } else {
            for (ty in GetParamTys(src, typeManager: Some(this))) {
                usefulTys.Add(ty)
            }
        }
        if (let Some(targetTy) <- targetFuncTy) {
            usefulTys.Add(targetTy)
        } else {
            for (ty in GetParamTys(target, typeManager: Some(this))) {
                usefulTys.Add(ty)
            }
        }
        return usefulTys
    }

    private func GetOverrideParamTys(fd: FuncDecl, funcTy: Option<FuncTy>): ArrayList<Ty> {
        if (let Some(value) <- funcTy) {
            return CopyTyList(value.paramTys)
        }
        return GetParamTys(fd, typeManager: Some(this))
    }

    private func GetFuncTyForOverride(fd: FuncDecl): Option<FuncTy> {
        if (let Some(ty) <- fd.GetTy()) {
            return ty as FuncTy
        }
        return None
    }

    private func GetPropOverrideTy(propDecl: PropDecl): Option<Ty> {
        if (let Some(typeNode) <- propDecl.typeNode) {
            if (let Some(ty) <- typeNode.GetTy()) {
                return ty
            }
        }
        return propDecl.GetTy()
    }

    private func InstantiateTyList(values: ArrayList<Ty>, typeMapping: TypeSubst): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (ty in values) {
            out.add(GetInstantiatedTy(ty, typeMapping))
        }
        return out
    }

    private func CopyTyList(values: ArrayList<Ty>): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (ty in values) {
            out.add(ty)
        }
        return out
    }

    private func IsCrossPlatformPair(src: Decl, target: Decl): Bool {
        return (src.TestAttr(Attribute.COMMON) && target.TestAttr(Attribute.SPECIFIC)) ||
            (src.TestAttr(Attribute.SPECIFIC) && target.TestAttr(Attribute.COMMON))
    }

    public func ConstrainByCtor(tv: GenericsTy, tyCtor: Ty): Option<Ty> {
        let bounds = constraints.GetOrCreate(tv)
        for (upper in bounds.ubs.values) {
            if (OfSameCtor(upper, tyCtor)) {
                return upper
            }
        }
        let mapping = TypeSubst()
        for (i in 0..tyCtor.TypeArgCount()) {
            let tyArg = tyCtor.TypeArgAt(i)
            if (let Some(ctorArg) <- (tyArg as GenericsTy)) {
                mapping.Put(ctorArg, AllocTyVar(srcId: "T-Fly", needSolving: true, derivedFrom: tv))
            } else {
                return None
            }
        }
        let placeholderTy = GetInstantiatedTy(tyCtor, mapping)
        if (IsSubtype(tv, placeholderTy, implicitBoxed: true, allowOptionBox: false)) {
            return placeholderTy
        }
        return None
    }

    public func AddSumByCtor(tv: GenericsTy, tyCtor: Ty, tyArgs: ArrayList<GenericsTy>): Option<Ty> {
        var idx: Int64 = tyArgs.size
        while (idx < tyCtor.TypeArgCount()) {
            tyArgs.add(AllocTyVar(srcId: "T-Fly", needSolving: true, derivedFrom: tv))
            idx++
        }
        let mapping = TypeSubst()
        idx = 0
        while (idx < tyCtor.TypeArgCount()) {
            if (let Some(ctorArg) <- (tyCtor.TypeArgAt(idx) as GenericsTy)) {
                mapping.Put(ctorArg, tyArgs[idx])
            } else {
                return None
            }
            idx++
        }
        let placeholderTy = GetInstantiatedTy(tyCtor, mapping)
        let bounds = constraints.GetOrCreate(tv)
        bounds.sum.Add(placeholderTy)
        return placeholderTy
    }

    public func OfSameCtor(ty: Ty, tyCtor: Ty): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(tyCtor)) {
            return false
        }
        if (ty.TypeArgCount() != tyCtor.TypeArgCount()) {
            return false
        }
        let mapping = TypeSubst()
        var idx: Int64 = 0
        while (idx < tyCtor.TypeArgCount()) {
            if (let Some(ctorArg) <- (tyCtor.TypeArgAt(idx) as GenericsTy)) {
                mapping.Put(ctorArg, ty.TypeArgAt(idx))
            } else {
                return false
            }
            idx++
        }
        return SameTy(GetInstantiatedTy(tyCtor, mapping), ty)
    }

    public func GetDummyBuiltInDecl(ty: Ty): Decl {
        let decl = BuiltInDecl(BuiltInType.ARRAY)
        decl.identifier = SrcIdentifier(ty.name)
        decl.SetTy(ty)
        return decl
    }

    public func GetExtendDeclByInterface(baseTy: Ty, interfaceTy: Ty): Option<ExtendDecl> {
        if (!interfaceTy.IsInterface()) {
            return None
        }
        let extendedTy = GetRealExtendedTy(baseTy, interfaceTy)
        for (extendDecl in GetAllExtendsByTy(extendedTy)) {
            for (inherited in extendDecl.inheritedTypes) {
                if (let Some(ty) <- inherited.GetTy()) {
                    if (IsSubtype(ty, interfaceTy)) {
                        return extendDecl
                    }
                }
            }
        }
        return None
    }

    public func GetExtendDeclByMember(member: Decl, baseTy: Ty): Option<ExtendDecl> {
        if (let Some(outer) <- member.outerDecl) {
            if (outer.astKind == ASTKind.INTERFACE_DECL) {
                if (let Some(outerTy) <- outer.GetTy()) {
                    return GetExtendDeclByInterface(baseTy, outerTy)
                }
            } else if (let Some(extendDecl) <- (outer as ExtendDecl)) {
                return extendDecl
            }
        }
        return None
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
        var idx: Int64 = 0
        while (idx < tyVarScopes.size) {
            if (tyVarScopes[idx].ContainsTyVar(tyVar)) {
                putTyVarScopeDepth(tyVar, idx)
                return idx
            }
            idx++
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
        let tv = if (tyVarPool.isEmpty()) {
            let decl = GenericParamDecl()
            dummyGenDecls.add(decl)
            nextUniqId++
            let name = "${bodyNamespace}${srcId}-${nextUniqId}"
            decl.identifier = SrcIdentifier(name)
            let newVar = GenericsTy(name, decl)
            newVar.isPlaceholder = true
            newVar
        } else {
            let pooled = tyVarPool.iterator().next().getOrThrow()
            let _ = tyVarPool.remove(pooled)
            pooled.value
        }
        tv.placeholderGeneration++
        if (let Some(parent) <- derivedFrom) {
            if (let Some(parentDepth) <- findTyVarScopeDepth(parent)) {
                addTyVarToScope(tv, parentDepth)
            } else {
                addTyVarToScope(tv, 0)
            }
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

    public func TryGreedySubst(ty: Ty): Ty {
        if (Ty.IsTyCorrect(ty) && ty.HasPlaceholder()) {
            let subst = TypeSubst()
            for (entry in constraints.entries) {
                if (!entry.bounds.eq.IsEmpty()) {
                    subst.Put(entry.tyVar, entry.bounds.eq.values[0])
                }
            }
            return GetInstantiatedTy(ty, subst)
        }
        return ty
    }

    public func ReplaceThisTy(now: Ty): Ty {
        let count = now.TypeArgCount()
        if (let Some(thisTy) <- (now as ClassThisTy)) {
            if (let Some(decl) <- thisTy.declPtr) {
                return GetClassTy(decl, Array<Ty>(count, { i => ReplaceThisTy(now.TypeArgAt(i)) }))
            }
        }
        var replacedArgs: Array<Ty> = []
        var changed = false
        for (i in 0..count) {
            let original = now.TypeArgAt(i)
            let arg = ReplaceThisTy(original)
            if (!refEq(arg, original)) {
                if (replacedArgs.isEmpty()) { replacedArgs = Array<Ty>(count, { j => now.TypeArgAt(j) }) }
                replacedArgs[i] = arg
                changed = changed || !SameTy(original, arg)
            }
        }
        if (!changed) { return now }
        if (let Some(funcTy) <- (now as FuncTy)) {
            let n = funcTy.paramTys.size
            return GetFunctionTy(replacedArgs[0..n], replacedArgs[n], cfg: funcTy.CopyConfig())
        }
        if (let Some(tupleTy) <- (now as TupleTy)) {
            return GetTupleTy(replacedArgs, isClosureTy: tupleTy.isClosureTy)
        }
        if (let Some(arrayTy) <- (now as ArrayTy)) {
            if (!replacedArgs.isEmpty()) {
                return GetArrayTy(replacedArgs[0], arrayTy.dims)
            }
        }
        if (let Some(varrayTy) <- (now as VArrayTy)) {
            if (!replacedArgs.isEmpty()) {
                return GetVArrayTy(replacedArgs[0], varrayTy.size)
            }
        }
        if (let Some(pointerTy) <- (now as PointerTy)) {
            let _ = pointerTy
            if (!replacedArgs.isEmpty()) {
                return GetPointerTy(replacedArgs[0])
            }
        }
        if (let Some(classTy) <- (now as ClassTy)) {
            if (let Some(decl) <- classTy.declPtr) {
                return GetClassTy(decl, replacedArgs)
            }
        }
        if (let Some(interfaceTy) <- (now as InterfaceTy)) {
            if (let Some(decl) <- interfaceTy.declPtr) {
                return GetInterfaceTy(decl, replacedArgs)
            }
        }
        if (let Some(structTy) <- (now as StructTy)) {
            if (let Some(decl) <- structTy.declPtr) {
                return GetStructTy(decl, replacedArgs)
            }
        }
        if (let Some(refEnumTy) <- (now as RefEnumTy)) {
            if (let Some(decl) <- refEnumTy.declPtr) {
                return GetRefEnumTy(decl, replacedArgs)
            }
        }
        if (let Some(enumTy) <- (now as EnumTy)) {
            if (let Some(decl) <- enumTy.declPtr) {
                return GetEnumTy(decl, typeArgs: replacedArgs)
            }
        }
        if (let Some(aliasTy) <- (now as TypeAliasTy)) {
            if (let Some(decl) <- aliasTy.declPtr) {
                return GetTypeAliasTy(decl, replacedArgs)
            }
        }
        return now
    }

    public func GetThisRealTy(now: Ty): Ty {
        return ReplaceThisTy(now)
    }

    private func ObtainsAliasTypeOfRefType(rt: RefType): Option<Ty> {
        let rtTy = rt.GetTy()
        CJC_NULLPTR_CHECK(rtTy)
        if (rtTy.getOrThrow().IsCFunc()) {
            if (rt.typeArguments.size == 1) {
                if (let Some(fn) <- ObtainsAliasType(Some(rt.typeArguments[0])).flatMap({ t => t as FuncTy })) {
                    let cfg = fn.CopyConfig()
                    cfg.isC = true
                    return GetFunctionTy(fn.paramTys.toArray(), fn.retTy, cfg: cfg)
                }
            }
            return rtTy
        }
        if ((rtTy.getOrThrow() as ClassThisTy).isSome()) {
            return rtTy
        }
        let typeArgs = ArrayList<Ty>()
        for (typeArg in rt.typeArguments) {
            typeArgs.add(ObtainsAliasType(Some(typeArg)).getOrThrow())
        }
        return substituteTypeArgs(rtTy.getOrThrow(), typeArgs.toArray())
    }

    private func ObtainsAliasTypeOfFuncDecl(fd: FuncDecl): Option<Ty> {
        if (!(fd.GetTy().getOrThrow() is FuncTy)) { return fd.GetTy() }
        CJC_NULLPTR_CHECK(fd.funcBody)
        let fb = fd.funcBody.getOrThrow()
        let typeArgs = ArrayList<Ty>()
        for (param in fb.paramLists[0].params) {
            typeArgs.add(ObtainsAliasType(Some(param)).getOrThrow())
        }
        if (let Some(retType) <- fb.retType) {
            typeArgs.add(ObtainsAliasType(Some(retType)).getOrThrow())
        } else {
            let funcTy = fd.GetTy().flatMap({ ty => ty as FuncTy })
            CJC_NULLPTR_CHECK(funcTy)
            typeArgs.add(funcTy.getOrThrow().retTy)
        }
        CJC_NULLPTR_CHECK(fd.GetTy())
        return substituteTypeArgs(fd.GetTy().getOrThrow(), typeArgs.toArray())
    }

    public func ObtainsAliasType(node: Option<Node>): Option<Ty> {
        if (node.isNone() || !Ty.IsTyCorrect(node.getOrThrow().GetTy())) {
            return GetInvalidTy()
        }
        let value = node.getOrThrow()
        let valueTy = value.GetTy().getOrThrow()
        if (value.TestAttr(Attribute.COMPILER_ADD)) {
            return valueTy
        }
        if (let Some(typeNode) <- (value as Type)) {
            if (!Ty.IsInitialTy(typeNode.aliasTy)) {
                let typeAliasDecl = Ty.GetDeclPtrOfTy(typeNode.aliasTy)
                CJC_NULLPTR_CHECK(typeAliasDecl)
                let aliasDecl = typeAliasDecl.getOrThrow()
                if (!aliasDecl.IsExportedDecl() && !aliasDecl.TestAttr(Attribute.IMPLICIT_USED)) {
                    return valueTy
                }
                return typeNode.aliasTy
            }
        }
        if (value.astKind == ASTKind.REF_TYPE) {
            return ObtainsAliasTypeOfRefType((value as RefType).getOrThrow())
        }
        if (value.astKind == ASTKind.PAREN_TYPE) {
            let innerType = (value as ParenType).getOrThrow().innerType
            return ObtainsAliasType(if (let Some(inner) <- innerType) { Some(inner) } else { None })
        }
        if (value.astKind == ASTKind.VARRAY_TYPE) {
            let varrayType = (value as VArrayType).getOrThrow()
            let typeArgument: Option<Node> = if (let Some(arg) <- varrayType.typeArgument) { Some(arg) } else { None }
            let typeArgs = [ObtainsAliasType(typeArgument).getOrThrow()]
            return substituteTypeArgs(valueTy, typeArgs)
        }
        if (value.astKind == ASTKind.FUNC_TYPE) {
            let funcType = (value as FuncType).getOrThrow()
            let funcTy = (valueTy as FuncTy).getOrThrow()
            let params = ArrayList<Ty>()
            for (param in funcType.paramTypes) {
                params.add(ObtainsAliasType(Some(param)).getOrThrow())
            }
            let retType: Option<Node> = if (let Some(ret) <- funcType.retType) { Some(ret) } else { None }
            let retTy = ObtainsAliasType(retType).getOrThrow()
            let cfg = funcTy.CopyConfig()
            cfg.isC = funcType.isC
            cfg.hasVariableLenArg = funcTy.hasVariableLenArg
            return GetFunctionTy(params.toArray(), retTy, cfg: cfg)
        }
        if (value.astKind == ASTKind.TUPLE_TYPE) {
            let tupleType = (value as TupleType).getOrThrow()
            let typeArgs = ArrayList<Ty>()
            for (field in tupleType.fieldTypes) {
                typeArgs.add(ObtainsAliasType(Some(field)).getOrThrow())
            }
            return substituteTypeArgs(valueTy, typeArgs.toArray())
        }
        if (value.astKind == ASTKind.VAR_DECL || value.astKind == ASTKind.FUNC_PARAM ||
            value.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
            let varDecl = (value as VarDeclAbstract).getOrThrow()
            if (let Some(typeNode) <- varDecl.typeNode) {
                return ObtainsAliasType(Some(typeNode))
            }
            return valueTy
        }
        if (value.astKind == ASTKind.FUNC_DECL) {
            return ObtainsAliasTypeOfFuncDecl((value as FuncDecl).getOrThrow())
        }
        if (value.astKind == ASTKind.EXTEND_DECL) {
            let extendedType = (value as ExtendDecl).getOrThrow().extendedType
            return ObtainsAliasType(if (let Some(typeNode) <- extendedType) { Some(typeNode) } else { None })
        }
        return valueTy
    }

    public func SubstituteTypeAliasInTy(ty: Ty, needSubstituteGeneric!: Bool = false,
        typeMapping!: TypeSubst = TypeSubst()): Ty {
        return SubstituteTypeAliasInTyChecked(ty, needSubstituteGeneric: needSubstituteGeneric,
            typeMapping: typeMapping)[0]
    }

    internal func SubstituteTypeAliasInTyChecked(ty: Ty, needSubstituteGeneric!: Bool = false,
        typeMapping!: TypeSubst = TypeSubst()): (Ty, Bool) {
        if (!needSubstituteGeneric && !ty.HasAliasTy()) {
            return (if (Ty.IsTyCorrect(ty)) { ty } else { GetInvalidTy() }, false)
        }
        // A substitution has one fixed generic mapping. Share completed subtrees only
        // within this call, including forward references to as-yet unresolved aliases.
        // Bound both recursion depth and distinct expansion steps to stop exponential
        // acyclic generic alias blowup before allocation or stack exhaustion.
        let budget = AliasExpansionBudget()
        let result = substituteAlias(ty, needSubstituteGeneric, typeMapping, HashMap<Int64, Ty>(), 0, budget)
        if (budget.exceeded) {
            return (GetInvalidTy(), true)
        }
        return (result, false)
    }

    private func substituteAlias(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Ty {
        if (budget.exceeded) { return GetInvalidTy() }
        if (let Some(result) <- resolved.get(ty.objectId)) { return result }
        if (depth > MAX_TYPE_ALIAS_EXPANSION_DEPTH || budget.steps >= MAX_TYPE_ALIAS_EXPANSION_STEPS) {
            budget.exceeded = true
            return GetInvalidTy()
        }
        budget.steps++
        let result = expandAlias(ty, needSubstituteGeneric, typeMapping, resolved, depth, budget)
        if (budget.exceeded) { return GetInvalidTy() }
        resolved[ty.objectId] = result
        return result
    }

    private func expandAlias(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Ty {
        if (!Ty.IsTyCorrect(ty)) {
            return GetInvalidTy()
        }
        let typeArgs = substituteAliasArgs(ty, needSubstituteGeneric, typeMapping, resolved, depth, budget)
        if (budget.exceeded) { return GetInvalidTy() }
        if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
            if (let Some(decl) <- aliasTy.declPtr) {
                if (decl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                    return GetTypeAliasTy(decl, typeArgs)
                }
                if (let Some(typeNode) <- decl.typeNode) {
                    if (let Some(targetTy) <- typeNode.GetTy()) {
                        let aliasMapping = GenerateTypeMapping(decl, arrayToTypeList(typeArgs))
                        let instAliasedTy = instantiateAliasTarget(targetTy, aliasMapping, HashMap<Int64, Ty>(),
                            depth + 1, budget)
                        if (budget.exceeded) { return GetInvalidTy() }
                        if (instAliasedTy.HasAliasTy()) {
                            return substituteAlias(instAliasedTy, needSubstituteGeneric, typeMapping, resolved,
                                depth + 1, budget)
                        }
                        return instAliasedTy
                    }
                }
            }
        }
        if (let Some(genTy) <- (ty as GenericsTy)) {
            if (!needSubstituteGeneric) {
                return genTy
            }
            if (let Some(mapped) <- typeMapping.Get(genTy)) {
                return mapped
            }
            let intersectionArgs = ArrayList<Ty>()
            intersectionArgs.add(genTy)
            return GetIntersectionTy(intersectionArgs.toArray())
        }
        return substituteTypeArgs(ty, typeArgs)
    }

    // Memoized, depth- and step-bounded instantiation for type-alias bodies so
    // shared DAG alias RHSs (e.g. type A<T> = (B<T>, B<T>); type C<T> = A<A<T>>)
    // cannot trigger exponential unmemoized traversal inside GetInstantiatedTy.
    private func instantiateAliasTarget(ty: Ty, mapping: TypeSubst, memo: HashMap<Int64, Ty>,
        depth: Int64, budget: AliasExpansionBudget): Ty {
        if (budget.exceeded) { return GetInvalidTy() }
        if (mapping.IsEmpty() || !Ty.IsTyCorrect(ty) || !NeedsInstantiation(ty)) {
            return ty
        }
        if (let Some(cached) <- memo.get(ty.objectId)) { return cached }
        if (depth > MAX_TYPE_ALIAS_EXPANSION_DEPTH || budget.steps >= MAX_TYPE_ALIAS_EXPANSION_STEPS) {
            budget.exceeded = true
            return GetInvalidTy()
        }
        budget.steps++
        let out: Ty = match (ty.kind) {
            case TypeKind.TYPE_GENERICS =>
                if (let Some(gen) <- (ty as GenericsTy)) {
                    getInstantiatedGenericTy(gen, mapping)
                } else {
                    ty
                }
            case _ =>
                if (!ty.HasTypeArgs()) {
                    ty
                } else {
                    let args = Array<Ty>(ty.TypeArgCount(), { i =>
                        if (budget.exceeded) { return GetInvalidTy() }
                        instantiateAliasTarget(ty.TypeArgAt(i), mapping, memo, depth + 1, budget)
                    })
                    if (budget.exceeded) { return GetInvalidTy() }
                    substituteTypeArgs(ty, args)
                }
        }
        if (budget.exceeded) { return GetInvalidTy() }
        memo[ty.objectId] = out
        return out
    }

    private func sameDeclInstantiationTypeArgs(left: ArrayList<Ty>, right: ArrayList<Ty>): Bool {
        if (left.size != right.size) {
            return false
        }
        for (idx in 0..left.size) {
            if (!SameTy(left[idx], right[idx])) {
                return false
            }
        }
        return true
    }

    private func getDeclInstantiationStatus(decl: Decl, typeArgs: ArrayList<Ty>): Option<Bool> {
        if (let Some(entries) <- declInstantiationStatus.get(decl)) {
            for (entry in entries) {
                if (sameDeclInstantiationTypeArgs(entry.typeArgs, typeArgs)) {
                    return entry.value
                }
            }
        }
        return None
    }

    private func addDeclInstantiationStatus(decl: Decl, typeArgs: ArrayList<Ty>, value: Bool): Unit {
        if (let None <- getDeclInstantiationStatus(decl, typeArgs)) {
            if (let Some(entries) <- declInstantiationStatus.get(decl)) {
                entries.add(DeclInstantiationStatusEntry(typeArgs, value))
            } else {
                let entries = ArrayList<DeclInstantiationStatusEntry>()
                entries.add(DeclInstantiationStatusEntry(typeArgs, value))
                declInstantiationStatus.add(decl, entries)
            }
        }
    }

    public func ClearSubtypeCache(): Unit {
        subtypeCache.clear()
        activeStructuralSubtypes.clear()
        subtypeIdCache.clear()
        subtypeGeneration = canonicalTypes.generation
    }

    private func subtypeArg0(ty: Ty, owner: Int64): Option<TyId> {
        match (ty.TypeArgCount()) {
            case 0 => return Some(TyId.INVALID)
            case 1 =>
                let arg = ty.TypeArgAt(0)
                return if (TyArena.OwnsId(owner, arg)) { Some(arg.tyId) } else { None }
            case _ => return None
        }
    }

    private func subtypeKey(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Option<SubtypeIdKey> {
        // A fork can outlive a parent Clear(), which restarts the ID sequence.
        let owner = canonicalTypes.generation
        if (subtypeGeneration != owner) {
            subtypeCache.clear()
            activeStructuralSubtypes.clear()
            subtypeIdCache.clear()
            subtypeGeneration = owner
        }
        if (!TyArena.OwnsId(owner, leaf) || !TyArena.OwnsId(owner, root)) { return None }
        let leafArg0Id = subtypeArg0(leaf, owner) ?? return None
        let rootArg0Id = subtypeArg0(root, owner) ?? return None
        return Some(SubtypeIdKey(leaf.tyId, root.tyId, leafArg0Id, rootArg0Id, implicitBoxed, allowOptionBox,
            includeArkTSImplicitSupertype))
    }

    private func isPlaceholderSubtype(leaf: Ty, root: Ty): Bool {
        if (leaf.IsPlaceholder() || root.IsPlaceholder()) {
            return LocalTypeArgumentSynthesis.Unify(this, constraints, leaf, root)
        }
        return false
    }

    private func isGenericSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (let Some(genTy) <- (leaf as GenericsTy)) {
            if (root.IsAny() && !implicitBoxed) {
                if (!genTy.HasUpperBounds()) { return false }
                for (upper in genTy.upperBounds) {
                    if (upper.IsClass()) {
                        return true
                    }
                }
                return false
            }
            if (genTy.HasUpperBounds()) {
                for (upper in genTy.upperBounds) {
                    if (SameTy(upper, root)) { return true }
                }
            }
            if (!genTy.isUpperBoundLegal) { return false }
            if (genTy.isAliasParam) { return true }
            if (genTy.HasUpperBounds()) {
                for (upper in genTy.upperBounds) {
                    if (IsSubtype(upper, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                        includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                        return true
                    }
                }
            }
        }
        if (let Some(intersectionTy) <- (leaf as IntersectionTy)) {
            for (ty in intersectionTy.tys) {
                if (IsSubtype(ty, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return true
                }
            }
        }
        if (let Some(intersectionTy) <- (root as IntersectionTy)) {
            for (ty in intersectionTy.tys) {
                if (!IsSubtype(leaf, ty, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            }
            return true
        }
        if (let Some(unionTy) <- (leaf as UnionTy)) {
            for (ty in unionTy.tys) {
                if (!IsSubtype(ty, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            }
            return true
        }
        return false
    }

    private func isCommonAndSpecificRelation(leafTy: Ty, rootTy: Ty): Bool {
        if (!leafTy.IsNominal() || !rootTy.IsNominal()) {
            return false
        }
        if (let Some(leafDeclRaw) <- Ty.GetDeclOfTy(Some(leafTy))) {
            if (let Some(rootDeclRaw) <- Ty.GetDeclOfTy(Some(rootTy))) {
                let leafDecl = if (let Some(specific) <- leafDeclRaw.specificImplementation) {
                    specific
                } else {
                    leafDeclRaw
                }
                let rootDecl = if (let Some(specific) <- rootDeclRaw.specificImplementation) {
                    specific
                } else {
                    rootDeclRaw
                }
                if (!leafDecl.TestAttr(Attribute.SPECIFIC) || !rootDecl.TestAttr(Attribute.SPECIFIC)) {
                    return false
                }
                return SameDecl(leafDecl, rootDecl)
            }
        }
        return false
    }

    private func isClassLikeSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (let Some(thisTyOfLeaf) <- (leaf as ClassThisTy)) {
            if (let Some(leafDecl) <- thisTyOfLeaf.declPtr) {
                let leafClassTy = GetClassTy(leafDecl, thisTyOfLeaf.typeArgs.toArray())
                if (let Some(thisTyOfRoot) <- (root as ClassThisTy)) {
                    if (let Some(rootDecl) <- thisTyOfRoot.declPtr) {
                        return IsSubtype(leafClassTy, GetClassTy(rootDecl, thisTyOfRoot.typeArgs.toArray()),
                            implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                            includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
                    }
                }
                return IsSubtype(leafClassTy, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
            }
        }
        if (leaf.IsClassLike() && root.IsClassLike()) {
            let superTys = readAllSuperTysNoSubst(leaf, true)
            for (superTy in superTys.values) {
                if (isClassTyEqual(superTy, root, includeArkTSImplicitSupertype)) {
                    return true
                }
            }
        }
        return false
    }

    private func isClassTyEqual(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (SameTy(leaf, root) || isCommonAndSpecificRelation(leaf, root)) {
            return true
        }
        if (isClassThisType(leaf) || isClassThisType(root)) {
            return false
        }
        if (!leaf.IsClassLike() || !root.IsClassLike() || leaf.IsClass()) {
            return false
        }
        if (leaf.TypeArgCount() != root.TypeArgCount()) {
            return false
        }
        if (let Some(leftClassLike) <- (leaf as ClassLikeTy)) {
            if (let Some(rightClassLike) <- (root as ClassLikeTy)) {
                if (let Some(leftDecl) <- leftClassLike.commonDecl) {
                    if (let Some(rightDecl) <- rightClassLike.commonDecl) {
                        if (!SameDecl(leftDecl, rightDecl)) {
                            return false
                        }
                    } else {
                        return false
                    }
                } else {
                    return false
                }
            }
        }
        var idx: Int64 = 0
        while (idx < leaf.TypeArgCount()) {
            let leafArg = leaf.TypeArgAt(idx)
            let rootArg = root.TypeArgAt(idx)
            if (rootArg.IsIntersection()) {
                if (!IsSubtype(leafArg, rootArg,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            } else if (!SameTy(rootArg, leafArg) && !IsPlaceholderEqual(rootArg, leafArg)) {
                return false
            }
            idx++
        }
        return true
    }

    private func isEnumCompatibleForSubtype(left: EnumTy, right: EnumTy, implicitBoxed: Bool): Bool {
        if (left.typeArgs.size != right.typeArgs.size || left.name != right.name ||
            !sameEnumDeclOption(left.declPtr, right.declPtr)) {
            return false
        }
        var idx: Int64 = 0
        while (idx < left.typeArgs.size) {
            if (CheckTypeCompatibility(left.typeArgs[idx], right.typeArgs[idx], implicitBoxed: implicitBoxed,
                isGeneric: left.typeArgs[idx].IsGeneric()) == TypeCompatibility.INCOMPATIBLE) {
                return false
            }
            idx++
        }
        return true
    }

    private func isStructOrEnumSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        let enumRefCompatible = (isRefEnumType(leaf) && leaf.IsEnum() && root.IsEnum()) ||
            (isRefEnumType(root) && root.IsEnum() && leaf.IsEnum())
        if (enumRefCompatible) {
            if (let Some(leftEnum) <- (leaf as EnumTy)) {
                if (let Some(rightEnum) <- (root as EnumTy)) {
                    if (isEnumCompatibleForSubtype(leftEnum, rightEnum, implicitBoxed)) {
                        return true
                    }
                }
            }
        }
        if (implicitBoxed) {
            if (leaf.IsStruct() && root.kind == TypeKind.TYPE_INTERFACE &&
                HasSuperTy(leaf, root, TypeSubst(), withExtended: implicitBoxed)) {
                return true
            }
            if (root.IsCoreOptionType() && root.TypeArgCount() == 1 && allowOptionBox &&
                CountOptionNestedLevel(leaf) < CountOptionNestedLevel(root)) {
                return IsSubtype(leaf, root.TypeArgAt(0), implicitBoxed: implicitBoxed,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
            }
            if (leaf.IsEnum() && root.kind == TypeKind.TYPE_INTERFACE &&
                HasSuperTy(leaf, root, TypeSubst(), withExtended: implicitBoxed)) {
                return true
            }
        }
        return false
    }

    private func isArraySubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftArray) <- (leaf as ArrayTy)) {
            if (let Some(rightArray) <- (root as ArrayTy)) {
                return leftArray.dims == rightArray.dims && !leftArray.typeArgs.isEmpty() &&
                    !rightArray.typeArgs.isEmpty() && IsTyEqual(leftArray.typeArgs[0], rightArray.typeArgs[0])
            }
        }
        return false
    }

    private func isVArraySubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftArray) <- (leaf as VArrayTy)) {
            if (let Some(rightArray) <- (root as VArrayTy)) {
                return leftArray.size == rightArray.size && !leftArray.typeArgs.isEmpty() &&
                    !rightArray.typeArgs.isEmpty() && IsTyEqual(leftArray.typeArgs[0], rightArray.typeArgs[0])
            }
        }
        return false
    }

    private func isPointerSubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftPointer) <- (leaf as PointerTy)) {
            if (let Some(rightPointer) <- (root as PointerTy)) {
                return !leftPointer.typeArgs.isEmpty() && !rightPointer.typeArgs.isEmpty() &&
                    IsTyEqual(leftPointer.typeArgs[0], rightPointer.typeArgs[0])
            }
        }
        return false
    }

    private func isPrimitiveSubtype(leaf: Ty, root: Ty): Bool {
        if (leaf.kind == TypeKind.TYPE_IDEAL_INT && root.IsInteger()) {
            return true
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_FLOAT && root.IsFloating()) {
            return true
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_INT) {
            return IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT16), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT16), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT8), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT8), root)
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            return IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT16), root)
        }
        return leaf.IsPrimitive() && root.IsPrimitive() && leaf.kind == root.kind
    }

    private func checkGenericType(lvalue: Ty, rvalue: Ty, implicitBoxed: Bool): Bool {
        if (Ty.IsTyCorrect(lvalue) && Ty.IsTyCorrect(rvalue) &&
            lvalue.kind == TypeKind.TYPE_GENERICS && rvalue.kind == TypeKind.TYPE_GENERICS) {
            if (let Some(leftGen) <- (lvalue as GenericsTy)) {
                if (let Some(rightGen) <- (rvalue as GenericsTy)) {
                    if (leftGen.isPlaceholder || rightGen.isPlaceholder) {
                        return false
                    }
                    if (!leftGen.HasUpperBounds() || !rightGen.HasUpperBounds()) {
                        return leftGen.HasUpperBounds() == rightGen.HasUpperBounds()
                    }
                    if (leftGen.upperBounds.size != rightGen.upperBounds.size) {
                        return false
                    }
                    var idx: Int64 = 0
                    while (idx < leftGen.upperBounds.size) {
                        if (CheckTypeCompatibility(leftGen.upperBounds[idx], rightGen.upperBounds[idx],
                            implicitBoxed: implicitBoxed) != TypeCompatibility.IDENTICAL) {
                            return false
                        }
                        idx++
                    }
                    return true
                }
            }
        }
        return IsSubtype(rvalue, lvalue, implicitBoxed: implicitBoxed, allowOptionBox: false)
    }

    private func isClassThisType(ty: Ty): Bool {
        if (let Some(_) <- (ty as ClassThisTy)) {
            return true
        }
        return false
    }

    private func isRefEnumType(ty: Ty): Bool {
        if (let Some(_) <- (ty as RefEnumTy)) {
            return true
        }
        return false
    }

    private func sameEnumDeclOption(left: Option<EnumDecl>, right: Option<EnumDecl>): Bool {
        if (let Some(leftDecl) <- left) {
            if (let Some(rightDecl) <- right) {
                return SameDecl(leftDecl, rightDecl)
            }
            return false
        }
        if (let Some(_) <- right) {
            return false
        }
        return true
    }

    private func arrayToTypeList(args: Array<Ty>): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (arg in args) {
            out.add(arg)
        }
        return out
    }

    private func substituteAliasArgs(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Array<Ty> {
        return Array<Ty>(ty.TypeArgCount(), { i =>
            if (budget.exceeded) { return GetInvalidTy() }
            let arg = ty.TypeArgAt(i)
            if (Ty.IsTyCorrect(arg) || needSubstituteGeneric) {
                substituteAlias(arg, needSubstituteGeneric, typeMapping, resolved, depth + 1, budget)
            } else {
                arg
            }
        })
    }

    private func substituteTypeArgs(ty: Ty, typeArgs: Array<Ty>): Ty {
        if (let Some(thisTy) <- (ty as ClassThisTy)) {
            if (let Some(decl) <- thisTy.declPtr) {
                return GetClassThisTy(decl, typeArgs)
            }
        }
        if (let Some(classTy) <- (ty as ClassTy)) {
            if (let Some(decl) <- classTy.declPtr) {
                return GetClassTy(decl, typeArgs)
            }
        }
        if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
            if (let Some(decl) <- interfaceTy.declPtr) {
                return GetInterfaceTy(decl, typeArgs)
            }
        }
        if (let Some(structTy) <- (ty as StructTy)) {
            if (let Some(decl) <- structTy.declPtr) {
                return GetStructTy(decl, typeArgs)
            }
        }
        if (let Some(refEnumTy) <- (ty as RefEnumTy)) {
            if (let Some(decl) <- refEnumTy.declPtr) {
                return GetRefEnumTy(decl, typeArgs)
            }
        }
        if (let Some(enumTy) <- (ty as EnumTy)) {
            if (let Some(decl) <- enumTy.declPtr) {
                return GetEnumTy(decl, typeArgs: typeArgs)
            }
        }
        if (let Some(funcTy) <- (ty as FuncTy)) {
            if (typeArgs.isEmpty()) {
                return GetInvalidTy()
            }
            let n = typeArgs.size - 1
            return GetFunctionTy(typeArgs[0..n], typeArgs[n], cfg: funcTy.CopyConfig())
        }
        if (ty is TupleTy) {
            return GetTupleTy(typeArgs)
        }
        if (let Some(arrayTy) <- (ty as ArrayTy)) {
            if (!typeArgs.isEmpty()) {
                return GetArrayTy(typeArgs[0], arrayTy.dims)
            }
        }
        if (let Some(varrayTy) <- (ty as VArrayTy)) {
            if (!typeArgs.isEmpty()) {
                return GetVArrayTy(typeArgs[0], varrayTy.size)
            }
        }
        if (let Some(pointerTy) <- (ty as PointerTy)) {
            let _ = pointerTy
            if (!typeArgs.isEmpty()) {
                return GetPointerTy(typeArgs[0])
            }
        }
        if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
            if (let Some(decl) <- aliasTy.declPtr) {
                return GetTypeAliasTy(decl, typeArgs)
            }
        }
        if (let Some(unionTy) <- (ty as UnionTy)) {
            let _ = unionTy
            return GetUnionTy(typeArgs)
        }
        if (let Some(intersectionTy) <- (ty as IntersectionTy)) {
            let _ = intersectionTy
            return GetIntersectionTy(typeArgs)
        }
        return ty
    }

    public func IsCopyInterface(ty: Ty): Bool {
        if (ty.IsInterface() && (let Some(it) <- (ty as InterfaceTy))) {
            if (let Some(d) <- it.declPtr) {
                return d.fullPackageName == "std.core" && d.identifier.Val() == "Copyable"
            }
        }
        return false
    }

    public func IsModalCopyType(ty: Ty): Bool {
        if (Ty.IsMetCType(ty)) { return true }
        if (ty.kind == TypeKind.TYPE_INVALID) { return true }
        if (ty is PrimitiveTy) {
            // Primitive copyability is a language property. Keep this fallback independent
            // of Copyable declarations in std.core, which may be absent from an older CJO.
            return match (ty.kind) {
                case TypeKind.TYPE_UNIT | TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 |
                    TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE |
                    TypeKind.TYPE_IDEAL_INT | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 |
                    TypeKind.TYPE_UINT32 | TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE |
                    TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 |
                    TypeKind.TYPE_IDEAL_FLOAT | TypeKind.TYPE_RUNE | TypeKind.TYPE_NOTHING |
                    TypeKind.TYPE_BOOLEAN => true
                case _ => false
            }
        }
        if (ty.IsTuple() || ty.kind == TypeKind.TYPE_VARRAY) {
            for (i in 0..ty.TypeArgCount()) { if (!IsModalCopyType(ty.TypeArgAt(i))) { return false } }
            return true
        }
        if (let Some(g) <- (ty as GenericsTy)) {
            if (!g.isUpperBoundLegal || !g.HasUpperBounds()) { return false }
            for (upper in GetAllUpperBounds(g).values) { if (IsCopyInterface(upper)) { return true } }
        } else if (ty.IsStruct()) {
            for (upper in readAllSuperTysNoSubst(ty, true).values) { if (IsCopyInterface(upper)) { return true } }
        }
        return false
    }

    private func GetAllUpperBounds(genTy: GenericsTy): TySet {
        let out = TySet()
        if (!genTy.HasUpperBounds()) { return out }
        let worklist = ArrayList<Ty>()
        for (upper in genTy.upperBounds) {
            if (out.Add(upper) && upper.IsGeneric()) {
                worklist.add(upper)
            }
        }
        while (!worklist.isEmpty()) {
            let last = worklist[worklist.size - 1]
            worklist.remove(at: worklist.size - 1)
            if (let Some(currentGen) <- (last as GenericsTy)) {
                if (!currentGen.HasUpperBounds()) { continue }
                for (upper in currentGen.upperBounds) {
                    if (out.Add(upper) && upper.IsGeneric()) {
                        worklist.add(upper)
                    }
                }
            }
        }
        return out
    }

    private func collectNominalSuperTys(ty: Ty, typeMapping: TypeSubst, withExtended: Bool, out: TySet): Unit {
        let _ = withExtended
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            let substituteMapping = GetSubstituteMapping(ty, typeMapping)
            for (inheritedType in decl.inheritedTypes) {
                if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                    if (IsInheritableType(inheritedTy)) {
                        out.AddAll(ReadAllSuperTys(inheritedTy, typeMapping: substituteMapping))
                    }
                }
            }
        }
    }

    private func hasNominalSuperTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst, withExtended: Bool): Bool {
        let _ = withExtended
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            let substituteMapping = GetSubstituteMapping(ty, typeMapping)
            for (inheritedType in decl.inheritedTypes) {
                if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                    if (IsInheritableType(inheritedTy) &&
                        HasSuperTy(inheritedTy, superTy, substituteMapping)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func mergeTypeSubst(target: TypeSubst, source: TypeSubst): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < source.entries.size) {
            target.Put(source.entries.KeyAt(mapIdx).value, source.entries.ValueAt(mapIdx))
            mapIdx++
        }
    }

    private func getAllExtendInterfaceTyHelper(extends: ArrayList<ExtendDecl>, typeArgs: ArrayList<Ty>): TySet {
        let out = TySet()
        for (extendDecl in extends) {
            if (!CheckGenericDeclInstantiation(Some(extendDecl), typeArgs)) {
                continue
            }
            let typeMapping = TypeSubst()
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    if (extendedTy.TypeArgCount() != typeArgs.size) {
                        continue
                    }
                    var idx: Int64 = 0
                    while (idx < typeArgs.size) {
                        mergeTypeSubst(typeMapping,
                            GenerateTypeMappingByTy(Some(extendedTy.TypeArgAt(idx)), Some(typeArgs[idx])))
                        idx++
                    }
                }
            }
            for (superInterfaceTy in extendDecl.inheritedTypes) {
                if (let Some(inheritedTy) <- superInterfaceTy.GetTy()) {
                    if (IsInheritableType(inheritedTy)) {
                        let instTy = GetInstantiatedTy(inheritedTy, typeMapping)
                        out.AddAll(readAllSuperTysNoSubst(instTy, true))
                    }
                }
            }
        }
        return out
    }

    private func HasExtendInterfaceTyHelper(
        superTy: Ty, extends: ArrayList<ExtendDecl>, typeArgs: ArrayList<Ty>): Bool {
        try (cs = PData.CommitScope(constraints)) {
            for (extendDecl in extends) {
                if (!CheckGenericDeclInstantiation(Some(extendDecl), typeArgs)) {
                    PData.Reset(constraints)
                    continue
                }
                let extendedTy: Option<Ty> = if (let Some(extendedType) <- extendDecl.extendedType) {
                    extendedType.GetTy()
                } else {
                    None
                }
                if ((let None <- extendedTy) || extendedTy.getOrThrow().TypeArgCount() != typeArgs.size) {
                    PData.Reset(constraints)
                    continue
                }
                let typeMapping = TypeSubst()
                var idx: Int64 = 0
                while (idx < typeArgs.size) {
                    if (let Some(genericSuper) <- (extendedTy.getOrThrow().TypeArgAt(idx) as GenericsTy)) {
                        typeMapping.Put(genericSuper, typeArgs[idx])
                    }
                    idx++
                }
                for (superInterfaceTy in extendDecl.inheritedTypes) {
                    if (let Some(inheritedTy) <- superInterfaceTy.GetTy()) {
                        if (!IsInheritableType(inheritedTy)) {
                            continue
                        }
                        let instTy = GetInstantiatedTy(inheritedTy, typeMapping)
                        if (HasSuperTy(instTy, superTy, typeMapping, withExtended: true)) {
                            return true
                        }
                    }
                }
                PData.Reset(constraints)
            }
        }
        return false
    }

    private func isTyExtendInterface(classTy: Ty, interfaceTy: Ty): Bool {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(classTy))) {
            return getAllExtendInterfaceTyHelper(GetDeclExtends(decl), GetTypeArgs(classTy)).Contains(interfaceTy)
        }
        return false
    }

    private func getExtendInterfaceSuperTy(classTy: Ty, interfaceTy: Ty): Option<Ty> {
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(classTy))) {
            if (let Some(classDecl) <- (decl as ClassDecl)) {
                let mapping = MultiTypeSubst()
                GenerateGenericMapping(mapping, classTy)
                let typeMapping = MultiTypeSubstToTypeSubst(mapping)
                var current = classDecl.GetSuperClassDecl()
                while (let Some(superDecl) <- current) {
                    if (let Some(superTy) <- superDecl.GetTy()) {
                        let instTy = GetInstantiatedTy(superTy, typeMapping)
                        if (isTyExtendInterface(instTy, interfaceTy)) {
                            return instTy
                        }
                    }
                    current = superDecl.GetSuperClassDecl()
                }
            }
        }
        return None
    }

    private func declName(decl: Decl): String {
        let name = decl.identifier.Val()
        return if (name.isEmpty() && decl.identifier.IsRaw()) { "``" } else { name }
    }

    private func getInstantiatedGenericTy(ty: GenericsTy, typeMapping: TypeSubst): Ty {
        let first = typeMapping.Get(ty) ?? return ty
        if (!first.IsGeneric() && !first.HasGeneric()) { return first }
        // Single-hop rename (T -> U with U unmapped): the chain walk below would stop at U
        // and return it unchanged, so answer without allocating the visited list.
        if (let Some(firstGen) <- (first as GenericsTy)) {
            if (typeMapping.Get(firstGen).isNone()) { return first }
        }
        var current = first
        let visited = ArrayList<GenericsTy>([ty])
        var searching = true
        while (searching) {
            searching = false
            if (let Some(currentGen) <- (current as GenericsTy)) {
                if (containsGeneric(visited, currentGen)) {
                    return current
                }
                visited.add(currentGen)
                if (let Some(mapped) <- typeMapping.Get(currentGen)) {
                    current = mapped
                    searching = true
                }
            }
        }
        // The visited guard already terminates generic chains and cycles. Only
        // recursive substitution into a composite consumes the reduced mapping;
        // direct, unmapped and cyclic results need no copy of the whole table.
        // Keep every followed key excluded from that recursive substitution.
        if (!current.IsGeneric() && current.HasGeneric()) {
            let mapping = typeMapping.Clone()
            for (genericTy in visited) {
                removeTypeSubst(mapping, genericTy)
            }
            if (!mapping.IsEmpty()) {
                return GetInstantiatedTy(current, mapping)
            }
        }
        return current
    }

    private func instantiateArgs(args: ArrayList<Ty>, typeMapping: TypeSubst): Array<Ty> {
        if (args.isEmpty()) { return noDescriptorArgs }
        return Array<Ty>(args.size, { i => GetInstantiatedTy(args[i], typeMapping) })
    }

    private func collectDeclaredSupers(ty: Ty, out: TySet): Unit {
        if (let Some(classTy) <- (ty as ClassTy)) {
            if (let Some(superClass) <- classTy.GetSuperClassTy()) {
                if (out.Add(superClass)) {
                    collectDeclaredSupers(superClass, out)
                }
            }
            for (interfaceTy in classTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        } else if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
            for (parent in interfaceTy.GetSuperInterfaceTys()) {
                if (out.Add(parent)) {
                    collectDeclaredSupers(parent, out)
                }
            }
        } else if (let Some(structTy) <- (ty as StructTy)) {
            for (interfaceTy in structTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        } else if (let Some(enumTy) <- (ty as EnumTy)) {
            for (interfaceTy in enumTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        }
    }

    private func containsInterface(values: ArrayList<InterfaceTy>, ty: InterfaceTy): Bool {
        for (value in values) {
            if (SameTy(value, ty)) {
                return true
            }
        }
        return false
    }

    private func containsTy(values: ArrayList<Ty>, ty: Ty): Bool {
        for (value in values) {
            if (SameTy(value, ty)) {
                return true
            }
        }
        return false
    }

    private func containsGeneric(values: ArrayList<GenericsTy>, ty: GenericsTy): Bool {
        for (value in values) {
            if (Ptr<GenericsTy>(value) == Ptr<GenericsTy>(ty)) {
                return true
            }
        }
        return false
    }

    private func removeTypeSubst(mapping: TypeSubst, tyVar: GenericsTy): Unit {
        mapping.entries.remove(Ptr<GenericsTy>(tyVar))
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
        return ty.kind == TypeKind.TYPE_ANY || ty.kind == TypeKind.TYPE_INTERFACE || (ty as InterfaceTy).isSome()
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
        for (value in values) {
            if (SameDecl(value, ed)) {
                return true
            }
        }
        return false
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

    private func CheckGenericConstraints(decl: Decl, instantiateMap: TypeSubst): Bool {
        if (let Some(generic) <- decl.GetGeneric()) {
            for (constraint in generic.genericConstraints) {
                if (let None <- constraint.refType) {
                    return false
                }
                let refType = constraint.refType.getOrThrow()
                if (let None <- refType.GetTy()) {
                    return false
                }
                let typeTy = GetInstantiatedTy(refType.GetTy().getOrThrow(), instantiateMap)
                let isNotGeneric = typeTy.kind != TypeKind.TYPE_GENERICS
                for (upperBound in constraint.upperBounds) {
                    if (let None <- upperBound.GetTy()) {
                        return false
                    }
                    let upperBoundTy = GetInstantiatedTy(upperBound.GetTy().getOrThrow(), instantiateMap)
                    let typeNotMatch = !IsSubtype(typeTy, upperBoundTy)
                    if (isNotGeneric && typeNotMatch) {
                        return false
                    }
                    if (isNotGeneric) {
                        continue
                    }
                    if (let Some(genericTy) <- (typeTy as GenericsTy)) {
                        if (!genericTy.HasUpperBounds()) {
                            if (typeNotMatch) { return false }
                            continue
                        }
                        var satisfyConstraint = false
                        for (assumptionUpper in genericTy.upperBounds) {
                            if (IsSubtype(assumptionUpper, upperBoundTy)) {
                                satisfyConstraint = true
                                break
                            }
                        }
                        if (!satisfyConstraint && typeNotMatch) {
                            return false
                        }
                    } else if (typeNotMatch) {
                        return false
                    }
                }
            }
        }
        return true
    }
}
