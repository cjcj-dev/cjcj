package cjcj::sema

import std.collection.*
import std.sync.{AtomicInt64, Mutex}
import cjcj::ast.*

internal let noDescriptorArgs: Array<Ty> = []
private let defaultFunctionConfig = FuncTyConfig()

// VArray sizes are signed even though the arena payload is a UInt64.
@OverflowWrapping
private func DecodeVArraySize(payload: UInt64): Int64 {
    return Int64(payload)
}

// Borrow the factory arguments for the duration of the probe. Unary types
// use element instead of building an array, and no callback is needed on hits.
internal struct TypeDescriptor {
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
        if (let Some(_) <- element) { 1 } else { args.size }
    }

    public func Argument(index: Int64): Ty {
        element ?? args[index]
    }

    private func ContainsPlaceholder(ty: Ty): Bool {
        if (ty.IsPlaceholder()) { return true }
        if (ty.IsFunc() && (let Some(fn) <- (ty as FuncTy)) && fn.constructedWithPlaceholder) { return true }
        ty.HasTypeChildren() && ty.HasPlaceholder()
    }

    public func HasPlaceholder(): Bool {
        if ((let Some(result) <- ret) && ContainsPlaceholder(result)) { return true }
        if (let Some(ty) <- element) { return ContainsPlaceholder(ty) }
        for (arg in args) {
            if (ContainsPlaceholder(arg)) { return true }
        }
        false
    }

    // A zero-length slice represents all NOT. Otherwise the return mode
    // follows the ordered parameter modes in the same slice.
    public func ModeCount(): Int64 {
        if (config.retMode != ASTMode.NOT) { return args.size + 1 }
        for (mode in config.paramModes) {
            if (mode != ASTMode.NOT) { return args.size + 1 }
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
        let result = ret ?? return false
        if (ty.isC != config.isC || ty.hasVariableLenArg != config.hasVariableLenArg ||
            ty.isClosureTy != config.isClosureTy || ty.noCast != config.noCast ||
            !refEq(ty.retTy, result) || ty.paramTys.size != args.size ||
            ty.retMode != config.retMode) {
            return false
        }
        for (i in 0..args.size) {
            if (!refEq(ty.paramTys[i], args[i]) || ty.ParamMode(i).WireValue() != Mode(i)) { return false }
        }
        return true
    }

    public func Construct(): Ty {
        match (kind) {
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
internal struct LocalTypeKey {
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
internal class CanonicalTypeStore {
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

extend TypeManager {
    private func InternType(desc: TypeDescriptor): Ty {
        if (desc.HasPlaceholder()) { return ephemeralTypes.Intern(desc) }
        if (!AllowsLocalCache) { return canonicalTypes.Intern(desc) }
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
        if (!Ty.IsTyCorrect(elemTy)) {
            realElemTy = GetInvalidTy()
        } else if ((let Some(arrayTy) <- (elemTy as ArrayTy)) && !arrayTy.typeArgs.isEmpty()) {
            if (dims > UInt64.Max - arrayTy.dims) { return GetArrayTy() }
            realElemTy = arrayTy.typeArgs[0]
            realDims += arrayTy.dims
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

    private func declName(decl: Decl): String {
        let name = decl.identifier.Val()
        return if (name.isEmpty() && decl.identifier.IsRaw()) { "``" } else { name }
    }
}
