package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

extend ArenaClosureConversionPass {
    func MakeType(kind: UInt8, args: Array<ChirTypeId>): ChirTypeId {
        var row = TypeSlot()
        row.kind = kind
        return types.InternType(row, args)
    }

    func Args(id: ChirTypeId): Array<ChirTypeId> {
        return Array<ChirTypeId>(Int64(types.ReadType(id).argLen), { i => types.TypeArgument(id, UInt32(i)) })
    }

    func Decls(span: ArenaSpan): Array<UInt32> {
        return Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
    }

    func Ids(body: ChirBodyReader, span: ArenaSpan): Array<UInt32> {
        return Array<UInt32>(Int64(span.len), { i => body.IdAt(span, UInt32(i)) })
    }

    func Ref(ty: ChirTypeId): ChirTypeId { MakeType(ccRefKind, [ty]) }

    func StripRefs(ty: ChirTypeId): ChirTypeId {
        var current = ty
        while (types.ReadType(current).kind == ccRefKind) { current = types.TypeArgument(current, 0) }
        return current
    }

    func FunctionType(args: Array<ChirTypeId>, ret: ChirTypeId): ChirTypeId {
        MakeType(ccFuncKind, AppendArrays(args, [ret]))
    }

    func WithMode(ty: ChirTypeId, modal: UInt8): ChirTypeId {
        var row = types.ReadType(ty)
        if (row.modal == modal) { return ty }
        if (row.kind == ccRefKind) { return Ref(WithMode(types.TypeArgument(ty, 0), modal)) }
        row.modal = modal
        let id = types.InternType(row, Args(ty))
        if (row.kind == ccGenericKind && row.auxLen != 0) {
            types.SetTypeAuxiliary(id, Array<ChirTypeId>(Int64(row.auxLen), { i => types.TypeAuxiliary(ty, UInt32(i)) }))
        }
        return id
    }

    func IsCJFunction(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        return row.kind == ccFuncKind && (row.flags & 2) == 0
    }

    func HasGenerics(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let idx = Int64(ty)
        if (idx < genericRelatedCache.size) {
            let cached = genericRelatedCache[idx]
            if (cached != 0u8) { return cached == 2u8 }
        }
        let row = types.ReadType(ty)
        var result = row.kind == ccGenericKind || row.kind == ccThisKind
        if (!result) {
            for (i in 0..row.argLen) {
                if (HasGenerics(types.TypeArgument(ty, i))) { result = true; break }
            }
        }
        while (genericRelatedCache.size <= idx) { genericRelatedCache.add(0u8) }
        genericRelatedCache[idx] = if (result) { 2u8 } else { 1u8 }
        return result
    }

    func Substitute(ty: ChirTypeId, mapping: HashMap<ChirTypeId, ChirTypeId>,
        callThisType!: Bool = false): ChirTypeId {
        if (ty == ARENA_INVALID_ID || mapping.isEmpty()) { return ty }
        if (let Some(replacement) <- mapping.get(ty)) { return replacement }
        let row = types.ReadType(ty)
        if (row.kind == ccThisKind || (callThisType && row.kind == ccRefKind)) {
            let base = StripRefs(ty)
            let baseRow = types.ReadType(base)
            if (baseRow.kind == ccThisKind && (let Some(replacement) <- mapping.get(WithMode(base, 0)))) {
                return WithMode(replacement, baseRow.modal)
            }
        }
        if (row.kind == ccGenericKind) {
            for ((from, to) in mapping) {
                let candidate = types.ReadType(from)
                if (candidate.kind == ccGenericKind && candidate.nameId == row.nameId && candidate.auxBits == row.auxBits) {
                    return WithMode(to, row.modal)
                }
            }
        }
        let args = Args(ty)
        if (args.isEmpty()) { return ty }
        let updated = args.map({ arg => Substitute(arg, mapping, callThisType: callThisType) })
        return if (updated == args) { ty } else { types.InternType(row, updated) }
    }

    func SubstituteCallThisType(body: ChirFuncArena, expr: ExprId,
        mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        // Rewrite the payload separately from types shared with values in the clone map.
        let old = ArenaCallPayload(body, body.Payload(expr)).receiver
        let updated = Substitute(old, mapping, callThisType: true)
        if (old == updated) { return }
        let words = Words(body, expr)
        words[1] = UInt64(updated)
        body.SetExprPayload(expr, words)
    }

    func GenericMap(params: Array<ChirTypeId>, args: Array<ChirTypeId>): HashMap<ChirTypeId, ChirTypeId> {
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..min(params.size, args.size)) { mapping[params[i]] = args[i] }
        return mapping
    }

    func ClassType(def: DefId, args: Array<ChirTypeId>, mode!: UInt8 = 0): ChirTypeId {
        var row = TypeSlot()
        row.kind = ccClassKind
        row.defId = def
        row.modal = mode
        return types.InternType(row, args)
    }

    func Parent(ty: ChirTypeId): ChirTypeId {
        let row = types.ReadDefinition(types.ReadType(ty).defId)
        return Substitute(row.superClass, GenericMap(Decls(row.genericParams), Args(ty)))
    }

    private func IsClosureClassDef(defId: DefId): Bool {
        Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & ccDefFlagClosure) != 0
    }

    private func IsSpecializedBaseDef(defId: DefId): Bool {
        Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & ccDefFlagSpecialized) != 0
    }

    private func IsGenericBaseDef(defId: DefId): Bool {
        let mask = ccDefFlagClosure | ccDefFlagGeneric
        return Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & mask) == mask
    }

    func IsClosureClass(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsClosureClassDef(row.defId)
    }

    func IsClosureValue(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        if (row.kind != ccRefKind) { return false }
        let inner = types.ReadType(types.TypeArgument(ty, 0))
        return inner.kind == ccClassKind && IsClosureClassDef(inner.defId)
    }

    func IsSpecializedBase(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsSpecializedBaseDef(row.defId)
    }

    func IsGenericBase(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsGenericBaseDef(row.defId)
    }

    func ConvertType(ty: ChirTypeId, concrete!: Bool = true): ChirTypeId {
        if (ty == ARENA_INVALID_ID) { return ty }
        let idx = Int64(ty)
        let cache = if (concrete) { specializedCache } else { convertedCache }
        if (idx < cache.size) {
            let cached = cache[idx]
            if (cached != ARENA_INVALID_ID) { return cached }
        }
        let row = types.ReadType(ty)
        var result = ty
        if (IsCJFunction(ty)) {
            let def = if (concrete) { Base(ty) } else { GenericBase(ty) }
            let args = if (types.ReadDefinition(def).genericParams.len == 0) { Array<ChirTypeId>() }
                else { Args(ty).map({ arg => WithMode(ConvertType(arg, concrete: false), 0) }) }
            result = Ref(ClassType(def, args, mode: row.modal))
        } else if (row.argLen != 0) {
            let childConcrete = concrete && row.kind == ccRefKind
            var changed = false
            for (i in 0..row.argLen) {
                let arg = types.TypeArgument(ty, i)
                if (ConvertType(arg, concrete: childConcrete) != arg) { changed = true; break }
            }
            if (changed) {
                let updated = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    ConvertType(types.TypeArgument(ty, UInt32(i)), concrete: childConcrete)
                })
                result = types.InternType(row, updated)
            }
        }
        while (cache.size <= idx) { cache.add(ARENA_INVALID_ID) }
        cache[idx] = result
        return result
    }

    func ConvertSignature(ty: ChirTypeId, genericMethod!: Bool = false): ChirTypeId {
        if (ty == ARENA_INVALID_ID) { return ty }
        let idx = Int64(ty)
        let cache = if (genericMethod) { sigGenericCache } else { sigNormalCache }
        if (idx < cache.size) {
            let cached = cache[idx]
            if (cached != ARENA_INVALID_ID) { return cached }
        }
        let row = types.ReadType(ty)
        var result = ty
        if (row.argLen != 0) {
            var changed = false
            for (i in 0..row.argLen) {
                let arg = types.TypeArgument(ty, i)
                let c = !(genericMethod && i + 1 < row.argLen && IsCJFunction(arg))
                if (ConvertType(arg, concrete: c) != arg) { changed = true; break }
            }
            if (changed) {
                let updated = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    let arg = types.TypeArgument(ty, UInt32(i))
                    ConvertType(arg, concrete: !(genericMethod && UInt32(i) + 1 < row.argLen && IsCJFunction(arg)))
                })
                result = types.InternType(row, updated)
            }
        }
        while (cache.size <= idx) { cache.add(ARENA_INVALID_ID) }
        cache[idx] = result
        return result
    }
}
