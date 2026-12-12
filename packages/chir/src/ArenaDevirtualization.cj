package cjcj::chir

import std.collection.*
import std.sort.sort
import std.sync.Mutex
import cjcj::utils.OverflowStrategy
import cjcj::option.GetHardwareConcurrency

// Match generic type patterns by binder ID (the arena type ID identifies the
// binder). Substitution rebuilds compound types through the shared interner.
func ArenaOptBind(types: ChirTypeReader, pattern: ChirTypeId, actual: ChirTypeId,
    bindings: HashMap<ChirTypeId, ChirTypeId>): Bool {
    if (pattern == ARENA_INVALID_ID || actual == ARENA_INVALID_ID) { return pattern == actual }
    if (ArenaOptKind(types, pattern, TypeKind.TYPE_GENERIC) || ArenaOptKind(types, pattern, TypeKind.TYPE_THIS)) {
        if (let Some(bound) <- bindings.get(pattern)) { return bound == actual }
        if (pattern != actual) { bindings[pattern] = actual }
        return true
    }
    if (pattern == actual) { return true }
    let left = types.ReadType(pattern)
    let right = types.ReadType(actual)
    if (left.kind != right.kind || left.defId != right.defId || left.argLen != right.argLen ||
        left.modal != right.modal || left.flags != right.flags || left.auxBits != right.auxBits) { return false }
    for (i in 0..left.argLen) {
        if (!ArenaOptBind(types, types.TypeArgument(pattern, i), types.TypeArgument(actual, i), bindings)) {
            return false
        }
    }
    return true
}

func ArenaOptWithModal(types: ChirTypeArena, id: ChirTypeId, modal: UInt8): ChirTypeId {
    if (id == ARENA_INVALID_ID) { return id }
    var row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) {
        let inner = types.TypeArgument(id, 0)
        let updated = ArenaOptWithModal(types, inner, modal)
        return if (updated == inner) { id } else { types.ResolveOptType(row, [updated]) }
    }
    if (row.modal == modal) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(id, UInt32(i)) })
    row.modal = modal
    let interned = types.ResolveOptType(row, args)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.auxLen != 0 &&
        types.ReadType(interned).auxLen == 0) {
        if (types.IsReadOnly()) { throw ArenaOptTypeNotPrepared() }
        types.SetTypeAuxiliary(interned, Array<ChirTypeId>(Int64(row.auxLen), { i =>
            types.TypeAuxiliary(id, UInt32(i))
        }))
    }
    return interned
}

func ArenaOptSameTypeIgnoringModal(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    let right = types.ReadType(b)
    if (left.kind != right.kind || left.defId != right.defId || left.flags != right.flags ||
        left.auxBits != right.auxBits || left.argLen != right.argLen) { return false }
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
        let same = if (left.nameId != ARENA_INVALID_ID || right.nameId != ARENA_INVALID_ID) {
            left.nameId == right.nameId
        } else {
            left.binderId == right.binderId
        }
        if (!same) { return false }
    }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameTypeIgnoringModal(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) {
            return false
        }
    }
    return true
}

func ArenaOptSameType(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    var right = types.ReadType(b)
    // Importing a modal variant and applying its modal during substitution can
    // produce separate binders for the same named generic.
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && left.nameId != ARENA_INVALID_ID) {
        right.binderId = left.binderId
    }
    if (!ArenaSameTypeDescriptor(left, right) || left.argLen != right.argLen) { return false }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameType(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
    }
    return true
}

func ArenaOptSubstitute(types: ChirTypeArena, id: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
    if (id == ARENA_INVALID_ID || bindings.isEmpty()) { return id }
    if (let Some(mapped) <- bindings.get(id)) { return mapped }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.nameId != ARENA_INVALID_ID) {
        var fallback = ARENA_INVALID_ID
        for ((from, to) in bindings) {
            let candidate = types.ReadType(from)
            if (candidate.kind == row.kind && candidate.nameId == row.nameId && candidate.auxBits == row.auxBits) {
                if (candidate.modal == 0) {
                    return if (row.modal != 0) { ArenaOptWithModal(types, to, row.modal) } else { to }
                }
                if (fallback == ARENA_INVALID_ID) { fallback = to }
            }
        }
        if (fallback != ARENA_INVALID_ID) {
            return if (row.modal != 0) { ArenaOptWithModal(types, fallback, row.modal) } else { fallback }
        }
    }
    if (row.argLen == 0) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
        ArenaOptSubstitute(types, types.TypeArgument(id, UInt32(i)), bindings)
    })
    for (i in 0..row.argLen) {
        if (args[Int64(i)] != types.TypeArgument(id, i)) { return types.ResolveOptType(row, args) }
    }
    return id
}

func ArenaOptRefDepth(types: ChirTypeReader, id: ChirTypeId): Int64 {
    var depth = 0i64
    var current = id
    while (ArenaOptKind(types, current, TypeKind.TYPE_REFTYPE)) {
        depth++
        current = types.TypeArgument(current, 0)
    }
    return depth
}

func ArenaOptIsGenericRelated(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaOptIsGenericRelated(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaOptHasGenericInNonFuncScope(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))) { return false }
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaOptHasGenericInNonFuncScope(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaOptIsNumericKind(kind: TypeKind): Bool {
    let index = TypeKindIndex(kind)
    index >= TypeKindIndex(TypeKind.TYPE_INT8) && index <= TypeKindIndex(TypeKind.TYPE_FLOAT64)
}

private func ArenaOptIsUnsignedIntegerKind(kind: TypeKind): Bool {
    match (kind) {
        case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
            TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE => true
        case _ => false
    }
}

func ArenaOptIsValueKind(kind: TypeKind): Bool {
    if (ArenaOptIsNumericKind(kind)) { return true }
    return match (kind) {
        case TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_RUNE | TypeKind.TYPE_UNIT | TypeKind.TYPE_ENUM |
            TypeKind.TYPE_TUPLE | TypeKind.TYPE_STRUCT | TypeKind.TYPE_VARRAY | TypeKind.TYPE_CPOINTER |
            TypeKind.TYPE_CSTRING | TypeKind.TYPE_FUNC => true
        case _ => false
    }
}

func ArenaOptIsReferenceKind(kind: TypeKind): Bool {
    kind == TypeKind.TYPE_CLASS || kind == TypeKind.TYPE_RAWARRAY || kind == TypeKind.TYPE_BOXTYPE ||
        kind == TypeKind.TYPE_THIS
}

private func ArenaOptIsStructArray(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (!ArenaOptKind(types, id, TypeKind.TYPE_STRUCT)) { return false }
    let defId = types.ReadType(id).defId
    if (defId == ARENA_INVALID_ID) { return false }
    let def = types.ReadDefinition(defId)
    return def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
        types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Array"
}

func ArenaOptFixInstantiatedCast(types: ChirTypeArena, body: ChirFuncArena, expr: ExprId, kind: ExprKind,
    clonedSlot!: ValId = ARENA_INVALID_ID): ValId {
    if (body.IsDeleted(expr)) { return clonedSlot }
    var operand = body.Operand(expr, 0)
    let result = body.ReadExpr(expr).result
    let from = body.ReadValue(operand).typeId
    let to = body.ReadValue(result).typeId
    if (ArenaOptIsGenericRelated(types, if (kind == ExprKind.CAST_TO_GENERIC) { to } else { from })) {
        return clonedSlot
    }
    if (from == to) {
        if (kind == ExprKind.CLASS_STATIC_CAST) { return clonedSlot }
        if (ArenaValueTag(operand) != ARENA_LOCAL) {
            for (group in 0..body.GroupCount()) {
                if (body.ReadGroup(group).returnValue == result) {
                    // Return slots must remain local values.
                    ArenaOptRewrite(body, expr, ExprKind.CLASS_STATIC_CAST, [operand], [])
                    return clonedSlot
                }
            }
        }
        body.ReplaceUses(result, operand)
        ArenaOptRetargetReturnSlots(body, result, operand)
        let nextSlot = if (clonedSlot == result) { operand } else { clonedSlot }
        body.RemoveExpr(expr)
        return nextSlot
    }
    let srcBase = ArenaOptStripRefs(types, from)
    let dstBase = ArenaOptStripRefs(types, to)
    let srcDepth = ArenaOptRefDepth(types, from)
    let dstDepth = ArenaOptRefDepth(types, to)
    let srcKind = ArenaWireTypeKind(types.ReadType(srcBase).kind)
    let dstKind = ArenaWireTypeKind(types.ReadType(dstBase).kind)
    let srcValue = srcDepth <= 1 && ArenaOptIsValueKind(srcKind)
    let dstValue = dstDepth <= 1 && ArenaOptIsValueKind(dstKind)
    let srcRef = srcDepth == 1 && ArenaOptIsReferenceKind(srcKind)
    let dstRef = dstDepth == 1 && ArenaOptIsReferenceKind(dstKind)
    let srcBox = srcDepth == 1 && srcKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(srcBase, 0) == to
    let dstBox = dstDepth == 1 && dstKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(dstBase, 0) == from

    var replacement = ExprKind.CLASS_STATIC_CAST
    if (srcValue && dstRef) {
        if (srcDepth == 1) {
            let loaded = body.CreateValue(ARENA_LOCAL, srcBase)
            body.InsertBefore(expr, ExprKind.LOAD, [operand], result: loaded, loc: body.ReadExpr(expr).packedLoc)
            operand = loaded
        }
        replacement = ExprKind.BOX
    } else if (srcRef && dstValue) {
        replacement = if (dstDepth == 0) { ExprKind.UNBOX_TO_VALUE } else { ExprKind.UNBOX_TO_REF }
    } else if (srcBox) {
        replacement = ExprKind.UNBOX_TO_VALUE
    } else if (dstBox) {
        replacement = ExprKind.BOX
    } else {
        let enumTupleOrUInt = srcDepth == 0 && dstDepth == 0 && (
            (srcKind == TypeKind.TYPE_ENUM &&
                (dstKind == TypeKind.TYPE_TUPLE || ArenaOptIsUnsignedIntegerKind(dstKind))) ||
            (dstKind == TypeKind.TYPE_ENUM &&
                (srcKind == TypeKind.TYPE_TUPLE || ArenaOptIsUnsignedIntegerKind(srcKind))))
        let skipGeneric = enumTupleOrUInt || (ArenaOptIsStructArray(types, from) && ArenaOptIsStructArray(types, to))
        if (!skipGeneric && ArenaOptHasGenericInNonFuncScope(types, to) &&
            !ArenaOptHasGenericInNonFuncScope(types, from)) {
            replacement = ExprKind.CAST_TO_GENERIC
        } else if (!skipGeneric && ArenaOptHasGenericInNonFuncScope(types, from) &&
            !ArenaOptHasGenericInNonFuncScope(types, to)) {
            replacement = ExprKind.CAST_TO_CONCRETE
        } else if (srcDepth == 0 && dstDepth == 0 && ArenaOptIsNumericKind(srcKind) && ArenaOptIsNumericKind(dstKind)) {
            replacement = ExprKind.NUMERIC_CAST
        }
    }
    if (kind == ExprKind.CLASS_STATIC_CAST && replacement == ExprKind.CLASS_STATIC_CAST) { return clonedSlot }
    let payload: Array<UInt64> = if (replacement == ExprKind.NUMERIC_CAST) { [0u64] } else { [] }
    ArenaOptRewrite(body, expr, replacement, [operand], payload)
    return clonedSlot
}

func ArenaOptParents(types: ChirTypeArena, id: ChirTypeId): ArrayList<ChirTypeId> {
    let parents = ArrayList<ChirTypeId>()
    let owner = types.ReadType(id).defId
    if (owner == ARENA_INVALID_ID) { return parents }
    let def = types.ReadDefinition(owner)
    let bindings = HashMap<ChirTypeId, ChirTypeId>()
    if (!ArenaOptBind(types, def.typeId, id, bindings)) { return parents }
    if (def.superClass != ARENA_INVALID_ID) { parents.add(ArenaOptSubstitute(types, def.superClass, bindings)) }
    for (i in 0..def.parents.len) {
        parents.add(ArenaOptSubstitute(types, types.DeclarationIdAt(def.parents, i), bindings))
    }
    return parents
}

private func ArenaOptGeneric(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    if (ArenaOptKind(types, id, TypeKind.TYPE_GENERIC) || ArenaOptKind(types, id, TypeKind.TYPE_THIS)) { return true }
    for (i in 0..types.ReadType(id).argLen) {
        if (ArenaOptGeneric(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaOptSubtype(types: ChirTypeArena, child: ChirTypeId, parent: ChirTypeId): Bool {
    if (child == parent) { return child != ARENA_INVALID_ID }
    if (!ArenaOptKind(types, child, TypeKind.TYPE_CLASS) ||
        !ArenaOptKind(types, parent, TypeKind.TYPE_CLASS)) { return false }
    let seen = HashSet<ChirTypeId>([child])
    let work = ArrayList<ChirTypeId>([child])
    while (!work.isEmpty()) {
        for (base in ArenaOptParents(types, work.remove(at: work.size - 1))) {
            if (base == parent) { return true }
            if (seen.add(base)) { work.add(base) }
        }
    }
    return false
}

func ArenaCachedSubtype(types: ChirTypeArena, child: ChirTypeId, parent: ChirTypeId,
    subtypes: HashMap<UInt64, Bool>): Bool {
    if (child == parent) { return child != ARENA_INVALID_ID }
    let key = (UInt64(child) << 32) | UInt64(parent)
    if (let Some(cached) <- subtypes.get(key)) { return cached }
    let found = ArenaOptSubtype(types, child, parent)
    subtypes[key] = found
    return found
}

func ArenaOptWords(body: ChirBodyReader, expr: ExprId): Array<UInt64> {
    let payload = body.Payload(expr)
    Array<UInt64>(Int64(payload.len), { i => body.WordAt(payload, UInt32(i)) })
}

func ArenaOptOperands(body: ChirBodyReader, expr: ExprId): Array<ValId> {
    Array<ValId>(Int64(body.OperandCount(expr)), { i => body.Operand(expr, UInt32(i)) })
}

func ArenaOptCopyExprInfo(body: ChirFuncArena, expr: ExprId, low: UInt64, high: UInt64,
    annotations: Array<ArenaAnnotationSlot>): Unit {
    if (low != 0 || high != 0) { body.SetExprAttributes(expr, low, high) }
    if (annotations.size != 0) { body.SetExprAnnotations(expr, annotations) }
}

func ArenaOptRewrite(body: ChirFuncArena, expr: ExprId, kind: ExprKind, operands: Array<ValId>,
    words: Array<UInt64>, resultOverride!: Option<ValId> = None): ExprId {
    let row = body.ReadExpr(expr)
    let block = body.ReadLink(expr).parent
    let (low, high) = body.ExprAttributes(expr)
    let span = body.ExprAnnotations(expr)
    let annotations = Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) })
    let result = row.result
    let uses = if (result == ARENA_INVALID_ID) { 0u32 } else { body.ReadValue(result).userLen }
    // An unbound temporary releases the original result so the replacement can
    // retain its ID, annotations, return-slot identity and default-helper links.
    let temp = if (uses == 0) { ARENA_INVALID_ID } else {
        body.CreateValue(ARENA_LOCAL, body.ReadValue(result).typeId)
    }
    if (uses != 0) { body.ReplaceUses(result, temp) }
    let next = body.ReadLink(expr).next
    body.RemoveExpr(expr)
    let replacement = resultOverride ?? result
    let created = if (next == ARENA_INVALID_ID) {
        body.AppendExpr(block, kind, operands, result: replacement, payload: words, loc: row.packedLoc)
    } else {
        body.InsertBefore(next, kind, operands, result: replacement, payload: words, loc: row.packedLoc)
    }
    if (uses != 0) { body.ReplaceUses(temp, result) }
    ArenaOptCopyExprInfo(body, created, low, high, annotations)
    return created
}

private struct ArenaDispatchSlot {
    let owner: DefId
    let offset: UInt64
    let name: StrId
    let overflowName: Option<String>
    let staticCall: Bool

    init(owner: DefId, offset: UInt64, name: StrId, overflowName: Option<String>, staticCall: Bool) {
        this.owner = owner
        this.offset = offset
        this.name = name
        this.overflowName = overflowName
        this.staticCall = staticCall
    }

    func MatchesName(types: ChirTypeReader, candidate: StrId): Bool {
        if (let Some(expected) <- overflowName) {
            return candidate != ARENA_INVALID_ID && types.ReadString(candidate) == expected
        }
        return name == ARENA_INVALID_ID || candidate == name
    }
}

class ArenaDispatchTables {
    private let types: ChirTypeArena
    private let metadata: Option<WireMetadata>
    // Bucket vtables by nominal parent, with scalar definition/table pairs.
    private let tables: Array<ArrayList<(DefId, UInt32)>>

    private let directSubtypes: Array<Option<ArrayList<DefId>>>
    private let subtypeLists = HashMap<DefId, Array<DefId>>()
    private let subtypeMutex = Mutex()
    private let exactTables = HashMap<UInt64, ArrayList<(DefId, UInt32)>>()
    private let primitiveTables = HashMap<UInt64, ArrayList<(DefId, UInt32)>>()

    init(types: ChirTypeArena, forResolution!: Bool = false, metadata!: Option<WireMetadata> = None) {
        this.types = types
        this.metadata = metadata
        tables = Array<ArrayList<(DefId, UInt32)>>(Int64(types.DefinitionCount()),
            { _ => ArrayList<(DefId, UInt32)>() })
        directSubtypes = Array<Option<ArrayList<DefId>>>(if (forResolution) { tables.size } else { 0 }, repeat: None)
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            for (i in 0..def.vtables.len) {
                let table = types.DeclarationIdAt(def.vtables, i)
                let parent = Definition(types.ReadVTable(table).parent)
                if (parent == ARENA_INVALID_ID) { continue }
                tables[Int64(parent)].add((id, table))
                if (forResolution) {
                    IndexTable(parent, id, id, table)
                    let extended = Definition(def.extendedType)
                    if (extended != ARENA_INVALID_ID && extended != id) { IndexTable(parent, extended, id, table) }
                    if (extended == ARENA_INVALID_ID && def.extendedType != ARENA_INVALID_ID) {
                        let key = (UInt64(parent) << 32) | UInt64(def.extendedType)
                        if (!primitiveTables.contains(key)) { primitiveTables[key] = ArrayList<(DefId, UInt32)>() }
                        primitiveTables[key].add((id, table))
                    }
                }
            }
            if (forResolution) {
                AddDirectSubtype(Definition(def.superClass), id)
                for (j in 0..def.parents.len) {
                    AddDirectSubtype(Definition(types.DeclarationIdAt(def.parents, j)), id)
                }
                for (j in 0..def.extendInterfaces.len) {
                    AddDirectSubtype(Definition(types.DeclarationIdAt(def.extendInterfaces, j)), id)
                }
            }
        }
    }

    private func IndexTable(owner: DefId, receiver: DefId, id: DefId, table: UInt32): Unit {
        let key = (UInt64(owner) << 32) | UInt64(receiver)
        if (!exactTables.contains(key)) { exactTables[key] = ArrayList<(DefId, UInt32)>() }
        exactTables[key].add((id, table))
    }

    private func AddDirectSubtype(parent: DefId, child: DefId): Unit {
        if (parent == ARENA_INVALID_ID) { return }
        let index = Int64(parent)
        let children = directSubtypes[index] ?? ArrayList<DefId>()
        children.add(child)
        directSubtypes[index] = Some(children)
    }

    private func SubtypesOf(owner: DefId): Array<DefId> {
        synchronized(subtypeMutex) {
            if (let Some(cached) <- subtypeLists.get(owner)) { return cached }
            let seen = HashSet<DefId>([owner])
            let work = ArrayList<DefId>([owner])
            var at = 0
            while (at < work.size) {
                let children = directSubtypes[Int64(work[at])]
                at++
                if (let Some(ids) <- children) {
                    for (id in ids) { if (seen.add(id)) { work.add(id) } }
                }
            }
            // The nominal catalog is immutable during dispatch resolution.
            // Keep the same order for tie handling and deferred type preparation.
            sort(work)
            let result = work.toArray()
            subtypeLists[owner] = result
            result
        }
    }

    private func Definition(id: ChirTypeId): DefId {
        let base = ArenaOptStripRefs(types, id)
        if (base == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { types.ReadType(base).defId }
    }

    private func Slot(body: ChirBodyReader, expr: ExprId): Option<ArenaDispatchSlot> {
        let callee = body.ReadValue(body.Operand(expr, 0)).meta
        let fn = types.ReadFunction(callee)
        if (fn.owner == ARENA_INVALID_ID) { return None }
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let staticCall = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        let payload = body.Payload(expr)
        let overflow = body.WordAt(payload, 2)
        var name = fn.sourceName
        var overflowName: Option<String> = None
        if (overflow != 0 && name != ARENA_INVALID_ID) {
            let spelling = OverflowStrategyPrefix(FromOverflowIndex(overflow)) + types.ReadString(name)
            // Read-only devirtualization can match the spelling directly. The
            // writable call-graph path retains its interned dispatch names.
            if (types.IsReadOnly()) { overflowName = Some(spelling) }
            else { name = types.strings.Intern(spelling) }
        }
        if (body.WordAt(payload, 3) != 0) {
            return Some(ArenaDispatchSlot(fn.owner, body.WordAt(payload, 4), name, overflowName, staticCall))
        }
        for ((def, table) in tables[Int64(fn.owner)]) {
            if (def != fn.owner) { continue }
            let methods = types.ReadVTable(table).methods
            for (i in 0..methods.len) {
                let row = types.ReadVirtualMethod(types.DeclarationIdAt(methods, i))
                let slot = ArenaDispatchSlot(fn.owner, UInt64(i), name, overflowName, staticCall)
                if (row.implementation == callee && slot.MatchesName(types, row.name) &&
                    ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.STATIC) == staticCall) {
                    return Some(slot)
                }
            }
        }
        return None
    }

    private func Method(table: ArenaVTableSlot, slot: ArenaDispatchSlot): FuncId {
        if (slot.offset >= UInt64(table.methods.len)) { return ARENA_INVALID_ID }
        let row = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(slot.offset)))
        if (!slot.MatchesName(types, row.name) ||
            ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.STATIC) != slot.staticCall) { return ARENA_INVALID_ID }
        let target = row.implementation
        if (target == ARENA_INVALID_ID) { return target }
        let declaration = types.ReadFunction(target)
        if (!declaration.defined && ArenaOptAttr(declaration.attrBits, declaration.attrHigh, Attribute.ABSTRACT)) {
            return ARENA_INVALID_ID
        }
        if (let Some(meta) <- metadata) {
            if (let Some(extra) <- meta.funcs.get(target)) {
                for (i in 0..extra.annotations.len) {
                    let annotation = meta.annotations[extra.annotations.start + i]
                    if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) {
                        if (annotation.bits >= UInt64(types.FunctionCount())) { return ARENA_INVALID_ID }
                        return UInt32(annotation.bits)
                    }
                }
            }
        }
        return target
    }

    func PossibleTargets(body: ChirBodyReader, expr: ExprId): Array<FuncId> {
        let fallback = body.ReadValue(body.Operand(expr, 0)).meta
        let slot = Slot(body, expr) ?? return [fallback]
        let outgoing = ArrayList<FuncId>([fallback])
        for ((_, table) in tables[Int64(slot.owner)]) {
            let target = Method(types.ReadVTable(table), slot)
            if (target != ARENA_INVALID_ID) { outgoing.add(target) }
        }
        return outgoing.toArray()
    }

    func Resolve(body: ChirBodyReader, expr: ExprId, concrete: ChirTypeId, declared: ChirTypeId,
        closedWorld: Bool, packageName: StrId, subtypes: HashMap<UInt64, Bool>): (FuncId, ChirTypeId) {
        let slot = Slot(body, expr) ?? return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        let receiver = if (concrete == ARENA_INVALID_ID) { declared } else { concrete }
        let owner = Definition(receiver)
        if (owner == ARENA_INVALID_ID) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
        let parentHint = ArenaOptValueType(types, UInt32(body.WordAt(body.Payload(expr), 1)))
        let expectedParent = if (Definition(parentHint) == slot.owner) { parentHint } else if (
            Definition(declared) == slot.owner) { declared } else { ARENA_INVALID_ID }
        if (!slot.staticCall && !ArenaCachedSubtype(types, receiver, declared, subtypes)) {
            return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        }
        if (!slot.staticCall && expectedParent != ARENA_INVALID_ID &&
            !ArenaCachedSubtype(types, declared, expectedParent, subtypes)) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
        if (concrete != ARENA_INVALID_ID || ArenaOptFinal(types, receiver)) {
            let method = ExactTarget(slot, receiver, expectedParent)
            return (method, DeclaringReceiver(method, receiver))
        }
        let base = types.ReadDefinition(owner)
        if (!IsClosed(base, closedWorld, packageName)) {
            return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        }
        // Resolve every matching instantiation, including distinct paths to
        // the same nominal ancestor in an interface diamond.
        var target = ARENA_INVALID_ID
        var thisType = ARENA_INVALID_ID
        for (id in SubtypesOf(owner)) {
            let def = types.ReadDefinition(id)
            // A conditional extension interface does not encode its bounds
            // in the nominal parent relation used below.
            if (def.extendedType != ARENA_INVALID_ID) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
            let instances = SubtypeInstances(def, receiver, owner, subtypes) ?? return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            if (instances.isEmpty()) { continue }
            if (!ArenaOptFinal(types, def.typeId) && !IsClosed(def, closedWorld, packageName)) {
                return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            }
            if (def.isInterface || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) { continue }
            for (instance in instances) {
                let method = ExactTarget(slot, instance, expectedParent)
                let self = DeclaringReceiver(method, instance)
                if (self == ARENA_INVALID_ID || (target != ARENA_INVALID_ID &&
                    (method != target || self != thisType))) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
                target = method
                thisType = self
            }
        }
        return (target, thisType)
    }

    // Only specialize small, local interface families. Keep the dispatch on a
    // miss, so completeness of the nominal subtype catalog is never required.
    func GuardTargets(body: ChirBodyReader, expr: ExprId, packageName: StrId): ArrayList<FuncId> {
        let empty = ArrayList<FuncId>()
        let receiver = body.ReadValue(body.Operand(expr, 1)).typeId
        if (!ArenaOptKind(types, receiver, TypeKind.TYPE_REFTYPE)) { return empty }
        let base = types.TypeArgument(receiver, 0)
        if (!ArenaOptKind(types, base, TypeKind.TYPE_CLASS) || types.ReadType(base).argLen != 0) { return empty }
        let owner = Definition(base)
        if (owner == ARENA_INVALID_ID) { return empty }
        let iface = types.ReadDefinition(owner)
        if (!iface.isInterface || iface.packageName != packageName) { return empty }
        let slot = Slot(body, expr) ?? return empty
        let payload = body.Payload(expr)
        if (slot.owner != owner || ArenaOptValueType(types, UInt32(body.WordAt(payload, 1))) != base ||
            ArenaSpan.Unpack(body.WordAt(payload, 0)).len != 0) { return empty }
        let targets = ArrayList<FuncId>()
        for (id in SubtypesOf(owner)) {
            let def = types.ReadDefinition(id)
            if (def.isInterface || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) { continue }
            if (targets.size == 4 || def.packageName != packageName || def.extendedType != ARENA_INVALID_ID ||
                def.genericParams.len != 0 || !ArenaOptFinal(types, def.typeId)) { return empty }
            let method = ExactTarget(slot, def.typeId, base)
            if (method == ARENA_INVALID_ID) { return empty }
            let fn = types.ReadFunction(method)
            if (!fn.defined || fn.owner != id || fn.genericParams.len != 0 ||
                fn.signature == ARENA_INVALID_ID || types.ReadType(fn.signature).argLen != body.OperandCount(expr)) {
                return empty
            }
            // Require an identical call ABI except for the guarded downcast.
            let self = types.TypeArgument(fn.signature, 0)
            if (!ArenaOptKind(types, self, TypeKind.TYPE_REFTYPE) || types.TypeArgument(self, 0) != def.typeId) {
                return empty
            }
            for (i in 2u32..body.OperandCount(expr)) {
                if (body.ReadValue(body.Operand(expr, i)).typeId != types.TypeArgument(fn.signature, i - 1)) {
                    return empty
                }
            }
            let result = body.ReadExpr(expr).result
            if (result == ARENA_INVALID_ID ||
                body.ReadValue(result).typeId != types.TypeArgument(fn.signature, body.OperandCount(expr) - 1)) {
                return empty
            }
            targets.add(method)
        }
        return targets
    }

    private func Ancestors(child: ChirTypeId, owner: DefId): ArrayList<ChirTypeId> {
        let result = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>([child])
        let work = ArrayList<ChirTypeId>([child])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            if (Definition(current) == owner) { result.add(current); continue }
            for (parent in ArenaOptParents(types, current)) {
                if (seen.add(parent)) { work.add(parent) }
            }
        }
        return result
    }

    private func SubtypeInstances(def: DefSlot, receiver: ChirTypeId, owner: DefId,
        subtypes: HashMap<UInt64, Bool>): Option<ArrayList<ChirTypeId>> {
        if (def.typeId == ARENA_INVALID_ID) { return None }
        let result = ArrayList<ChirTypeId>()
        if (Definition(def.typeId) == owner) { result.add(receiver); return Some(result) }
        let parents = Ancestors(def.typeId, owner)
        for (parent in parents) {
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            if (!ArenaOptBind(types, parent, receiver, bindings)) {
                if (ArenaOptGeneric(types, receiver)) { return None }
                continue
            }
            for (i in 0..def.genericParams.len) {
                let binder = types.DeclarationIdAt(def.genericParams, i)
                if (!bindings.contains(binder)) { return None }
            }
            let instance = ArenaOptSubstitute(types, def.typeId, bindings)
            if (!ArenaCachedSubtype(types, instance, receiver, subtypes)) { return None }
            if (!result.contains(instance)) { result.add(instance) }
        }
        // A nominal descendant missing a parent relation cannot prove a closed set.
        if (parents.isEmpty()) { return None }
        return Some(result)
    }

    func DeclaringReceiver(method: FuncId, receiver: ChirTypeId): ChirTypeId {
        if (method == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let owner = types.ReadFunction(method).owner
        if (owner == ARENA_INVALID_ID || types.ReadDefinition(owner).extendedType != ARENA_INVALID_ID ||
            Definition(receiver) == owner) { return receiver }
        let ancestors = Ancestors(receiver, owner)
        return if (ancestors.size == 1) { ancestors[0] } else { ARENA_INVALID_ID }
    }

    private func IsClosed(def: DefSlot, closedWorld: Bool, packageName: StrId): Bool {
        def.packageName == packageName &&
            (closedWorld || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE))
    }

    func ResolveBoxedValue(body: ChirBodyReader, expr: ExprId, receiver: ChirTypeId,
        boxedType: ChirTypeId): FuncId {
        let slot = Slot(body, expr) ?? return ARENA_INVALID_ID
        let hint = ArenaOptValueType(types, UInt32(body.WordAt(body.Payload(expr), 1)))
        let declared = ArenaOptValueType(types, boxedType)
        let parent = if (Definition(hint) == slot.owner) { hint } else { declared }
        if (Definition(parent) != slot.owner) { return ARENA_INVALID_ID }
        return ExactTarget(slot, receiver, parent, boxedValue: true)
    }

    private func ExactTarget(slot: ArenaDispatchSlot, receiver: ChirTypeId, expectedParent: ChirTypeId,
        boxedValue!: Bool = false): FuncId {
        let receiverDef = Definition(receiver)
        var target = ARENA_INVALID_ID
        let prefix = UInt64(slot.owner) << 32
        let candidates = (if (receiverDef == ARENA_INVALID_ID) {
            primitiveTables.get(prefix | UInt64(receiver))
        } else {
            exactTables.get(prefix | UInt64(receiverDef))
        }) ?? return target
        for ((id, tableId) in candidates) {
            let def = types.ReadDefinition(id)
            let extended = def.extendedType
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            let pattern = if (extended == ARENA_INVALID_ID) { def.typeId } else { extended }
            if (pattern == ARENA_INVALID_ID || !ArenaOptBind(types, pattern, receiver, bindings)) { continue }
            let table = types.ReadVTable(tableId)
            let parent = ArenaOptSubstitute(types, table.parent, bindings)
            if (expectedParent != ARENA_INVALID_ID) {
                if (parent != expectedParent) { continue }
            } else if (types.ReadType(parent).argLen != 0) { continue }
            let found = Method(table, slot)
            if (found == ARENA_INVALID_ID) { continue }
            if (boxedValue && extended != ARENA_INVALID_ID) {
                // A matching type pattern proves an unconstrained extension
                // applies. Conditional extensions need a separate bounds proof.
                for (i in 0..def.genericParams.len) {
                    let binder = types.DeclarationIdAt(def.genericParams, i)
                    if (!bindings.contains(binder) || types.ReadType(binder).auxLen != 0) { return ARENA_INVALID_ID }
                }
            }
            if (target != ARENA_INVALID_ID && target != found) { return ARENA_INVALID_ID }
            target = found
        }
        return target
    }

    private func FromOverflowIndex(index: UInt64): OverflowStrategy {
        match (index) {
            case 2 => OverflowStrategy.WRAPPING
            case 3 => OverflowStrategy.THROWING
            case 4 => OverflowStrategy.SATURATING
            case _ => OverflowStrategy.NA
        }
    }
}

private class ArenaDevirtProgress {
    var analysis: Option<ArenaTypeAnalysis> = None
    var next = 0i64
    private var protectedValues: Option<HashSet<ValId>> = None

    func ProtectedValues(body: ChirFuncArena): HashSet<ValId> {
        if (let Some(values) <- protectedValues) { return values }
        let values = ArenaOptProtectedValues(body)
        protectedValues = Some(values)
        return values
    }
}

public class ArenaDevirtualization {
    public static func RunOnPackage(pkg: ChirArenaPackage, closedWorld!: Bool = false,
        jobs!: Int64 = Int64(GetHardwareConcurrency())): Int64 {
        let (changed, _) = RunOnPackageWithCandidates(pkg, closedWorld: closedWorld, jobs: jobs)
        return changed
    }

    public static func RunOnPackageWithCandidates(pkg: ChirArenaPackage, instantiatedOnly!: Bool = false,
        closedWorld!: Bool = false, jobs!: Int64 = Int64(GetHardwareConcurrency()),
        inlineFrozen!: Bool = false, inlineDirect!: Bool = false): (Int64, Bool) {
        let types = pkg.typeArena
        let candidates = Array<Option<ArrayList<ExprId>>>(Int64(types.FunctionCount()), repeat: None)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (instantiatedOnly) {
                    let fn = types.ReadFunction(id)
                    if (!ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.GENERIC_INSTANTIATED)) {
                        if (fn.owner == ARENA_INVALID_ID) { return }
                        let owner = types.ReadDefinition(fn.owner)
                        if (!ArenaOptAttr(owner.attrBits, owner.attrHigh, Attribute.GENERIC_INSTANTIATED)) { return }
                    }
                }
                candidates[Int64(id)] = DispatchCalls(body)
            })
        })
        if (!candidates.any({ calls => calls.isSome() })) { return (0, false) }

        let tables = types.WithReadOnlyTypes({ =>
            ArenaDispatchTables(types, forResolution: true, metadata: Some(pkg.wireMetadata))
        })
        let name = types.strings.Intern(pkg.name)
        let summaries = ArenaTypeSummaries(pkg, jobs: jobs)
        let calls = Array<Option<ArrayList<ExprId>>>(candidates.size, repeat: None)
        let deferred = Array<Option<() -> ArrayList<ExprId>>>(calls.size, repeat: None)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunctionWorkerStriped(pkg, jobs, { _ =>
                let subtypes = HashMap<UInt64, Bool>()
                { id: FuncId, body: ChirFuncArena =>
                    if (let Some(sites) <- candidates[Int64(id)]) {
                        calls[Int64(id)] = Run(body, sites, tables, summaries, closedWorld, name, subtypes, onDeferred: Some({ retry =>
                            deferred[Int64(id)] = Some(retry)
                        }))
                    }
                }
            })
        })
        for (i in 0..deferred.size) {
            if (let Some(retry) <- deferred[i]) { calls[i] = Some(retry()) }
        }
        var changed = 0i64
        var hadCandidates = false
        let frozen = ArenaFrozenInstances(pkg)
        let callers = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        let directCallers = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        let guarded = ArrayList<(ChirFuncArena, ArrayList<ExprId>)>()
        for (i in 0..calls.size) {
            let edits = calls[i] ?? continue
            hadCandidates = true
            // Expand only in the late pass, after ordinary CHA and inlining.
            if (closedWorld && inlineDirect && pkg.nativeTypeGuards) {
                let body = pkg.GetBody(UInt32(i)).getOrThrow()
                let caller = types.ReadFunction(UInt32(i))
                if (!ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.CONST) &&
                    !ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.IMPORTED)) {
                    let arms = ArrayList<ExprId>()
                    for (expr in candidates[i].getOrThrow()) {
                        if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.INVOKE) { continue }
                        let targets = tables.GuardTargets(body, expr, name)
                        if (targets.size >= 2) { GuardDispatch(body, expr, targets, arms) }
                    }
                    if (!arms.isEmpty()) {
                        guarded.add((body, arms))
                        edits.add(all: arms)
                    }
                }
            }
            changed += edits.size
            if (edits.isEmpty()) { continue }
            let body = pkg.GetBody(UInt32(i)).getOrThrow()
            ArenaOptClearWirePredecessors(pkg, body)
            let specialized = ArrayList<ExprId>()
            let direct = ArrayList<ExprId>()
            for (expr in edits) {
                if (let Some(apply) <- frozen.Specialize(body, expr, tables)) {
                    specialized.add(apply)
                } else if (inlineDirect && pkg.GetBody(body.ReadValue(body.Operand(expr, 0)).meta).isSome()) {
                    direct.add(expr)
                }
            }
            if (!specialized.isEmpty()) { callers.add((body, specialized)) }
            if (!direct.isEmpty()) { directCallers.add((body, direct)) }
        }
        let frozenSubtypes = HashMap<UInt64, Bool>()
        for (id in frozen.functions) {
            let body = pkg.GetBody(id).getOrThrow()
            let sites = DispatchCalls(body) ?? continue
            if (let Some(edits) <- Run(body, sites, tables, summaries, closedWorld, name, frozenSubtypes)) { changed += edits.size }
        }
        if (inlineFrozen && (!callers.isEmpty() || !directCallers.isEmpty())) {
            let inliner = ArenaFunctionInline(pkg, policy: ArenaInlinePolicy(alwaysInline: frozen.functions.toArray()), jobs: jobs)
            for (id in frozen.functions) {
                let body = pkg.GetBody(id).getOrThrow()
                for (expr in 0..body.ExprCount()) { inliner.TryInline(body, expr) }
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                body.Unfreeze()
            }
            let edited = MapPassInputs<(ChirFuncArena, ArrayList<ExprId>), Bool>(callers, jobs, { caller =>
                let (body, expressions) = caller
                let effects = ArenaOptEffectMap()
                var changed = false
                for (expr in expressions) {
                    if (inliner.TryInline(body, expr, localEffects: Some(effects))) { changed = true }
                }
                if (changed) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
                changed
            })
            for (i in 0..edited.size) {
                if (edited[i]) { ArenaOptClearWirePredecessors(pkg, callers[i][0]) }
            }
            // A callee can also contain edited sites. Clone these bodies serially.
            if (!guarded.isEmpty()) { inliner.InlineGuardedDispatch(guarded) }
            for ((body, expressions) in directCallers) {
                let effects = ArenaOptEffectMap()
                var inlined = 0i64
                for (expr in expressions) {
                    if (inlined >= 64) { break }
                    if (inliner.TryInline(body, expr, count: inlined, localEffects: Some(effects))) { inlined++ }
                }
                if (inlined != 0) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                    ArenaOptClearWirePredecessors(pkg, body)
                }
            }
        }
        if (changed != 0) { pkg.MarkGlobalUsesDirty() }
        return (changed, hadCandidates)
    }

    private static func GuardDispatch(body: ChirFuncArena, expr: ExprId, targets: ArrayList<FuncId>,
        edits: ArrayList<ExprId>): Unit {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        let row = body.ReadExpr(expr)
        let result = body.ReadValue(row.result)
        let used = result.userLen != 0
        if (ArenaOptKind(types, result.typeId, TypeKind.TYPE_NOTHING) ||
            (used && ArenaOptKind(types, result.typeId, TypeKind.TYPE_UNIT)) ||
            ArenaOptProtectedValues(body).contains(row.result)) { return }
        body.Unfreeze()
        var test = body.ReadLink(expr).parent
        let group = body.ReadBlock(test).group
        let join = body.CreateBlock(group)
        let loc = row.packedLoc
        let slot = if (used) {
            let address = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, result.typeId))
            body.InsertBefore(expr, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(result.typeId)], loc: loc)
            let merged = body.CreateValue(ARENA_LOCAL, result.typeId)
            body.AppendExpr(join, ExprKind.LOAD, [address], result: merged, loc: loc)
            body.ReplaceUses(row.result, merged)
            address
        } else { ARENA_INVALID_ID }
        let finish = { block: BlockId, value: ValId =>
            if (used) { body.AppendExpr(block, ExprKind.STORE, [value, slot], loc: loc) }
            body.AppendExpr(block, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
        }
        while (body.ReadLink(expr).next != ARENA_INVALID_ID) {
            body.MoveExpr(body.ReadLink(expr).next, join)
        }
        let fallback = body.CreateBlock(group)
        body.MoveExpr(expr, fallback)
        finish(fallback, row.result)
        let receiver = body.Operand(expr, 1)
        let args = ArenaOptOperands(body, expr)
        let bool = ArenaSmallOptType(types, TypeKind.TYPE_BOOLEAN)
        // RTTI is an unmanaged TypeInfo pointer. Use its actual representation
        // for equality, since the Unit placeholder for static dispatch would
        // make all comparisons fold to true.
        var pointer = TypeSlot()
        pointer.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CPOINTER))
        let rtti = types.InternType(pointer, [ArenaSmallOptType(types, TypeKind.TYPE_VOID)])
        let actual = body.CreateValue(ARENA_LOCAL, rtti)
        body.AppendExpr(test, ExprKind.GET_RTTI, [receiver], result: actual, loc: loc)
        for (i in 0..targets.size) {
            let target = targets[i]
            let fn = types.ReadFunction(target)
            let concrete = types.ReadDefinition(fn.owner).typeId
            let hit = body.CreateBlock(group)
            let miss = if (i + 1 == targets.size) { fallback } else { body.CreateBlock(group) }
            let expected = body.CreateValue(ARENA_LOCAL, rtti)
            body.AppendExpr(test, ExprKind.GET_RTTI_STATIC, [], result: expected, payload: [UInt64(concrete)], loc: loc)
            let matches = body.CreateValue(ARENA_LOCAL, bool)
            body.AppendExpr(test, ExprKind.EQUAL, [actual, expected], result: matches, payload: [0u64], loc: loc)
            body.AppendExpr(test, ExprKind.BRANCH, [matches, body.ReadBlock(hit).value, body.ReadBlock(miss).value],
                payload: [0u64], loc: loc)
            args[0] = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: target)
            args[1] = body.CreateValue(ARENA_LOCAL, types.TypeArgument(fn.signature, 0))
            body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [receiver], result: args[1], loc: loc)
            let value = body.CreateValue(ARENA_LOCAL, result.typeId)
            edits.add(body.AppendExpr(hit, ExprKind.APPLY, args, result: value,
                payload: [0u64, UInt64(concrete), 0u64], loc: loc))
            finish(hit, value)
            test = miss
        }
        body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        body.Unfreeze()
    }

    private static func DispatchCalls(body: ChirFuncArena): Option<ArrayList<ExprId>> {
        var calls: Option<ArrayList<ExprId>> = None
        for (expr in 0..body.ExprCount()) {
            let row = body.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0 || !ArenaOptDispatch(ArenaExprKind(row.kind))) { continue }
            let sites = calls ?? ArrayList<ExprId>()
            sites.add(expr)
            calls = Some(sites)
        }
        return calls
    }

    private static func Run(body: ChirFuncArena, calls: ArrayList<ExprId>, tables: ArenaDispatchTables,
        summaries: ArenaTypeSummaries, closedWorld: Bool, packageName: StrId, subtypes: HashMap<UInt64, Bool>,
        onDeferred!: Option<(() -> ArrayList<ExprId>) -> Unit> = None): Option<ArrayList<ExprId>> {
        let edits = ArrayList<ExprId>()
        let progress = ArenaDevirtProgress()
        let resume = { =>
            let facts = progress.analysis ?? ArenaTypeAnalysis(body, Some(summaries), subtypes: subtypes)
            progress.analysis = Some(facts)
            while (progress.next < calls.size) {
                let expr = calls[progress.next]
                if (let Some(edit) <- ResolveCall(body, expr, facts, tables, closedWorld, packageName, subtypes,
                    progress)) {
                    edits.add(edit)
                }
                progress.next++
            }
            if (!edits.isEmpty()) {
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                body.Unfreeze()
            }
            edits
        }
        try {
            return Some(resume())
        } catch (e: ArenaOptTypeNotPrepared) {
            let schedule = onDeferred ?? throw e
            schedule(resume)
            return None
        }
    }

    private static func ResolveCall(body: ChirFuncArena, expr: ExprId, analysis: ArenaTypeAnalysis,
        tables: ArenaDispatchTables, closedWorld: Bool, packageName: StrId,
        subtypes: HashMap<UInt64, Bool>, progress: ArenaDevirtProgress): Option<ExprId> {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let staticCall = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        let value = body.Operand(expr, 1)
        if (!staticCall && (let Some(apply) <- ResolveBoxedCall(body, expr, value, tables, subtypes, progress))) {
            return apply
        }
        let base = ArenaOptValueType(body.Types(), body.ReadValue(value).typeId)
        if (!staticCall && base == ARENA_INVALID_ID) { return None }
        let concrete = if (!staticCall) { analysis.ConcreteType(value) } else {
            let def = body.ReadValue(value).defExpr
            if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.GET_RTTI_STATIC) {
                return None
            }
            ArenaOptStripRefs(body.Types(), UInt32(body.WordAt(body.Payload(def), 0)))
        }
        let (callee, receiver) = tables.Resolve(body, expr, concrete, base, closedWorld, packageName, subtypes)
        if (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID) { return None }
        // Generic owner parameters bind against the declaring ancestor. This in a
        // specialized body binds against the concrete receiver of the dispatch.
        let thisType = if (concrete == ARENA_INVALID_ID) { receiver } else { concrete }
        return Rewrite(body, expr, callee, receiver, thisType, staticCall, subtypes)
    }

    private static func ResolveBoxedCall(body: ChirFuncArena, expr: ExprId, boxed: ValId,
        tables: ArenaDispatchTables, subtypes: HashMap<UInt64, Bool>,
        progress: ArenaDevirtProgress): Option<ExprId> {
        let value = body.ReadValue(boxed)
        let box = value.defExpr
        if (box == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(box).kind) != ExprKind.BOX) {
            return None
        }
        let input = body.Operand(box, 0)
        let receiver = body.ReadValue(input).typeId
        let receiverKind = ArenaWireTypeKind(body.Types().ReadType(receiver).kind)
        if (!ArenaOptIsValueKind(receiverKind) || ArenaOptGeneric(body.Types(), receiver)) { return None }
        let target = tables.ResolveBoxedValue(body, expr, receiver, value.typeId)
        if (target == ARENA_INVALID_ID) { return None }
        let removeBox = value.userLen == 1 && !progress.ProtectedValues(body).contains(boxed)
        let apply = Rewrite(body, expr, target, receiver, receiver, false, subtypes,
            boxedInput: Some(input), readBox: !removeBox) ?? return None
        if (removeBox) { body.RemoveExpr(box) }
        return apply
    }

    private static func Rewrite(body: ChirFuncArena, expr: ExprId, target: FuncId, receiver: ChirTypeId,
        thisType: ChirTypeId, staticCall: Bool, subtypes: HashMap<UInt64, Bool>,
        boxedInput!: Option<ValId> = None, readBox!: Bool = false): Option<ExprId> {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        let fn = types.ReadFunction(target)
        if (fn.signature == ARENA_INVALID_ID) { return None }
        let sig = types.ReadType(fn.signature)
        let words = ArenaOptWords(body, expr)
        let generics = ArenaSpan.Unpack(words[0])
        let firstArg = if (staticCall) { 2u32 } else { 1u32 }
        let dataEnd = body.FirstSuccessor(expr)
        if (sig.argLen != dataEnd - firstArg + 1 || generics.len != fn.genericParams.len) { return None }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..generics.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = body.IdAt(generics, i)
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 && !ArenaOptBind(types, pattern, receiver, bindings)) { return None }
        }
        let result = body.ReadExpr(expr).result
        let arguments = Array<ChirTypeId>(Int64(dataEnd - firstArg), repeat: ARENA_INVALID_ID)
        let conversions = Array<ExprKind>(arguments.size, repeat: ExprKind.INVALID)
        for (i in firstArg..dataEnd) {
            let expected = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, i - firstArg), bindings)
            if (i == firstArg && (let Some(input) <- boxedInput)) {
                // Only by-value entries can use this rewrite. Other uses may
                // mutate the boxed copy, so read it at the original call site.
                if (expected != body.ReadValue(input).typeId) { return None }
                if (readBox) {
                    arguments[0] = expected
                    conversions[0] = ExprKind.UNBOX_TO_VALUE
                }
                continue
            }
            let actual = body.ReadValue(body.Operand(expr, i)).typeId
            let at = Int64(i - firstArg)
            arguments[at] = expected
            if (actual == expected) { continue }
            let self = !staticCall && i == firstArg
            let from = ArenaOptValueType(types, actual)
            let to = ArenaOptValueType(types, expected)
            let cast = if (self && from != ARENA_INVALID_ID && to != ARENA_INVALID_ID &&
                ArenaOptKind(types, from, TypeKind.TYPE_CLASS) && ArenaOptKind(types, to, TypeKind.TYPE_CLASS) &&
                (actual == from) == (expected == to) && ArenaCachedSubtype(types, receiver, to, subtypes)) {
                ExprKind.CLASS_STATIC_CAST
            } else { ArenaDevirtConversion(types, actual, expected) }
            if (cast == ExprKind.INVALID) { return None }
            conversions[at] = cast
        }
        let expectedRet = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, sig.argLen - 1), bindings)
        var resultCast = ExprKind.INVALID
        if (result != ARENA_INVALID_ID) {
            let declared = body.ReadValue(result).typeId
            if (declared != expectedRet) {
                resultCast = ArenaDevirtConversion(types, expectedRet, declared)
                if (resultCast == ExprKind.INVALID) { return None }
            }
        }
        body.Unfreeze()
        let loc = body.ReadExpr(expr).packedLoc
        let callee = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: target)
        let args = ArrayList<ValId>([callee])
        for (i in firstArg..body.OperandCount(expr)) { args.add(body.Operand(expr, i)) }
        if (!readBox && (let Some(input) <- boxedInput)) { args[1] = input }
        for (i in 0..conversions.size) {
            if (conversions[i] == ExprKind.INVALID) { continue }
            let converted = body.CreateValue(ARENA_LOCAL, arguments[i])
            body.InsertBefore(expr, conversions[i], [args[i + 1]], result: converted, loc: loc)
            args[i + 1] = converted
        }
        let throwing = body.IsTerminator(expr)
        let kind = if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
        let payload = [words[0], UInt64(thisType), 0u64]
        if (resultCast == ExprKind.INVALID) { return Some(ArenaOptRewrite(body, expr, kind, args.toArray(), payload)) }

        let callResult = body.CreateValue(ARENA_LOCAL, expectedRet)
        let next = body.ReadLink(expr).next
        let block = body.ReadLink(expr).parent
        var success: BlockId = ARENA_INVALID_ID
        var continuation: ValId = ARENA_INVALID_ID
        if (throwing) {
            success = body.CreateBlock(body.ReadBlock(block).group)
            continuation = args[arguments.size + 1]
            args[arguments.size + 1] = body.ReadBlock(success).value
        }
        let apply = ArenaOptRewrite(body, expr, kind, args.toArray(), payload, resultOverride: Some(callResult))
        if (throwing) {
            body.AppendExpr(success, resultCast, [callResult], result: result, loc: loc)
            body.AppendExpr(success, ExprKind.GOTO, [continuation], loc: loc)
        } else if (next != ARENA_INVALID_ID) {
            body.InsertBefore(next, resultCast, [callResult], result: result, loc: loc)
        } else {
            body.AppendExpr(block, resultCast, [callResult], result: result, loc: loc)
        }
        return Some(apply)
    }
}

private func ArenaDevirtConversion(types: ChirTypeArena, source: ChirTypeId, target: ChirTypeId): ExprKind {
    let from = ArenaOptValueType(types, source)
    let to = ArenaOptValueType(types, target)
    if (from == ARENA_INVALID_ID || to == ARENA_INVALID_ID) { return ExprKind.INVALID }
    if ((from == source) == (to == target) && ArenaOptSubtype(types, from, to) &&
        ArenaOptKind(types, from, TypeKind.TYPE_CLASS)) { return ExprKind.CLASS_STATIC_CAST }
    if (to != target && ArenaOptKind(types, to, TypeKind.TYPE_BOXTYPE) &&
        types.TypeArgument(to, 0) == source) { return ExprKind.BOX }
    if (from != source && ArenaOptKind(types, from, TypeKind.TYPE_BOXTYPE) &&
        types.TypeArgument(from, 0) == to) {
        return if (target == to) { ExprKind.UNBOX_TO_VALUE } else { ExprKind.UNBOX_TO_REF }
    }
    return ExprKind.INVALID
}

// Source-imported bodies are available until ArenaReplaceSrcCodeImportedVal.
// A specialization is a local definition, with the original declaration
// retained for its external symbol and the existing vtable.
private class ArenaFrozenInstances {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let imported: HashSet<FuncId>
    private let instances = HashMap<String, FuncId>()
    let functions = ArrayList<FuncId>()

    init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
        imported = HashSet<FuncId>(pkg.srcCodeImportedFuncs)
    }

    func Specialize(body: ChirFuncArena, expr: ExprId, tables: ArenaDispatchTables): Option<ExprId> {
        let target = body.ReadValue(body.Operand(expr, 0)).meta
        if (!imported.contains(target)) { return None }
        let source = pkg.GetBody(target) ?? return None
        let fn = types.ReadFunction(target)
        let words = ArenaOptWords(body, expr)
        let receiver = UInt32(words[1])
        if (receiver == ARENA_INVALID_ID || ArenaOptGeneric(types, receiver)) { return None }
        let args = ArenaSpan.Unpack(words[0])
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        if (args.len != fn.genericParams.len) { return None }
        var key = target.toString() + ":" + receiver.toString()
        for (i in 0..args.len) {
            let actual = body.IdAt(args, i)
            if (ArenaOptGeneric(types, actual)) { return None }
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = actual
            key += ":" + actual.toString()
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                !ArenaOptBind(types, pattern, tables.DeclaringReceiver(target, receiver), bindings)) { return None }
        }
        if (bindings.isEmpty()) { return None }
        let specialized = instances.get(key) ?? CreateInstFuncIfPossible(source, fn, receiver, bindings) ?? return None
        instances[key] = specialized
        let argsAndTargets = ArenaOptOperands(body, expr)
        body.Unfreeze()
        argsAndTargets[0] = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(specialized).signature, meta: specialized)
        return Some(ArenaOptRewrite(body, expr, ArenaExprKind(body.ReadExpr(expr).kind), argsAndTargets,
            [0u64, UInt64(ARENA_INVALID_ID), 0u64]))
    }

    private func CreateInstFuncIfPossible(source: ChirFuncArena, raw: FuncSlot, receiver: ChirTypeId,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Option<FuncId> {
        let root = source.RootGroup()
        if (root == ARENA_INVALID_ID || source.ReadGroup(root).entry == ARENA_INVALID_ID ||
            raw.name == ARENA_INVALID_ID || ArenaOptAttr(raw.attrBits, raw.attrHigh, Attribute.NO_INLINE)) { return None }
        let map = HashMap<ChirTypeId, ChirTypeId>()
        let register = { ty: ChirTypeId => RegisterType(ty, receiver, bindings, map) }
        let signature = register(raw.signature)
        if (ArenaOptGeneric(types, signature)) { return None }
        for (i in 0..source.ValueCount()) {
            let value = source.ValueIdAt(i)
            let row = source.ReadValue(value)
            register(row.typeId)
            if (ArenaValueTag(value) == ARENA_LITERAL) { register(types.ReadConstant(row.meta).typeId) }
            RegisterAnnotations(source, source.ValueAnnotations(value), register)
        }
        for (block in 0..source.BlockCount()) {
            let catches = source.CatchTypes(block)
            for (i in 0..catches.len) { register(source.IdAt(catches, i)) }
        }
        for (expr in 0..source.ExprCount()) {
            if (source.IsDeleted(expr)) { continue }
            RegisterAnnotations(source, source.ExprAnnotations(expr), register)
            let payload = source.Payload(expr)
            match (ArenaOpcodePayload(ArenaExprKind(source.ReadExpr(expr).kind))) {
                case ArenaPayloadFormat.Type =>
                    register(UInt32(source.WordAt(payload, 0)))
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    register(UInt32(source.WordAt(payload, 1)))
                    RegisterTypeList(source, source.WordAt(payload, 0), register)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(source, source.WordAt(payload, 0), register)
                case ArenaPayloadFormat.Lambda =>
                    register(UInt32(source.WordAt(payload, 0)))
                    RegisterTypeList(source, source.WordAt(payload, 4), register)
                case _ => ()
            }
        }
        var fn = raw
        fn.signature = signature
        fn.sourceSignature = ARENA_INVALID_ID
        fn.name = types.strings.Intern(types.ReadString(raw.name) + "$devirt$" + types.FunctionCount().toString())
        fn.linkageName = types.strings.Intern("")
        fn.owner = ARENA_INVALID_ID
        fn.genericDecl = source.FunctionId()
        fn.genericParams = ArenaSpan()
        fn.defaultHelpers = ArenaSpan()
        fn.attrBits &= UInt64.Max ^ (ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.GENERIC) |
            ArenaAttr(Attribute.STATIC) | ArenaAttr(Attribute.VIRTUAL) | ArenaAttr(Attribute.OVERRIDE))
        fn.attrBits |= ArenaAttr(Attribute.GENERIC_INSTANTIATED) | ArenaAttr(Attribute.NO_REFLECT_INFO) |
            ArenaAttr(Attribute.COMPILER_ADD)
        fn.linkage = UInt8(CHIRFB_LINKAGE_INTERNAL)
        let id = types.AddFunction(fn)
        let clone = ChirFuncArena(types, functionId: id)
        let group = clone.CreateGroup()
        let entry = clone.CreateBlock(group)
        clone.SetRootGroup(group)
        clone.SetGroupEntry(group, entry)
        ChirArenaClone.CloneGroupInto(source, root, clone, entry, HashMap<ValId, ValId>(), typeMap: Some(map))
        FixCasts(clone)
        clone.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        clone.Unfreeze()
        pkg.AddFunctionBody(id, clone)
        if (let Some(extra) <- pkg.wireMetadata.funcs.get(source.FunctionId())) {
            var info = WireDeclExtra()
            info.loc = extra.loc
            pkg.wireMetadata.funcs[id] = info
        }
        functions.add(id)
        return Some(id)
    }

    private func RegisterType(id: ChirTypeId, receiver: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>,
        map: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
        if (id == ARENA_INVALID_ID) { return id }
        if (let Some(ty) <- map.get(id)) { return ty }
        let row = types.ReadType(id)
        let next = if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                ArenaOptSubstitute(types, id, bindings)
            } else if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) {
                if (row.modal != 0) { ArenaOptWithModal(types, receiver, row.modal) } else { receiver }
            } else if (let Some(ty) <- bindings.get(id)) {
                ty
            } else if (row.argLen == 0) {
                id
            } else {
                let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    RegisterType(types.TypeArgument(id, UInt32(i)), receiver, bindings, map)
                })
                var changed = false
                for (i in 0..args.size) {
                    if (args[i] != types.TypeArgument(id, UInt32(i))) { changed = true; break }
                }
                if (changed) { types.InternType(row, args) } else { id }
            }
        map[id] = next
        return next
    }

    private func RegisterTypeList(body: ChirBodyReader, word: UInt64, register: (ChirTypeId) -> ChirTypeId): Unit {
        let span = ArenaSpan.Unpack(word)
        for (i in 0..span.len) { register(body.IdAt(span, i)) }
    }

    private func RegisterAnnotations(body: ChirBodyReader, span: ArenaSpan,
        register: (ChirTypeId) -> ChirTypeId): Unit {
        for (i in 0..span.len) {
            let annotation = body.ReadAnnotation(span, i)
            if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                register(UInt32(annotation.bits))
            }
        }
    }

    private func FixCasts(body: ChirFuncArena): Unit {
        let count = body.ExprCount()
        for (expr in 0u32..count) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            if (kind != ExprKind.CAST_TO_GENERIC && kind != ExprKind.CAST_TO_CONCRETE &&
                kind != ExprKind.CLASS_STATIC_CAST) { continue }
            let _ = ArenaOptFixInstantiatedCast(types, body, expr, kind)
        }
    }
}
