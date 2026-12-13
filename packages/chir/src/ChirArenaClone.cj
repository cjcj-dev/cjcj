package cjcj::chir

import std.collection.*

public class ChirArenaClone {
    // Graft the source entry onto dstBlock and put its other blocks in the
    // same destination group. EXITs are preserved for the inliner to rewrite.
    // Unmapped entry parameters become parameters of the destination group.
    // Both bodies use the same package declarations and string IDs.
    public static func CloneGroupInto(src: ChirBodyReader, srcGroup: GroupId, dst: ChirFuncArena, dstBlock: BlockId,
        valueMap: HashMap<UInt32, ValId>, typeMap!: Option<HashMap<UInt32, ChirTypeId>> = None): BlockId {
        ArenaRequire(refEq((src.Types() as ChirTypeArena).getOrThrow(), (dst.Types() as ChirTypeArena).getOrThrow()),
            "arena clone requires a shared package type arena")
        return ChirGroupClone(src, dst, valueMap, typeMap).Run(srcGroup, dstBlock)
    }
}

private class ChirGroupClone {
    private let src: ChirBodyReader
    private let dst: ChirFuncArena
    private let substitutions: HashMap<ValId, ValId>
    private let types: Option<HashMap<ChirTypeId, ChirTypeId>>
    private let values = HashMap<ValId, ValId>()
    private let groups = HashMap<GroupId, GroupId>()
    private let exprs = HashMap<ExprId, ExprId>()
    private let work = ArrayList<(ExprId, BlockId)>()
    private let defaults = ArrayList<(ValId, ValId)>()

    init(src: ChirBodyReader, dst: ChirFuncArena, valueMap: HashMap<ValId, ValId>,
        typeMap: Option<HashMap<ChirTypeId, ChirTypeId>>) {
        this.src = src
        this.dst = dst
        substitutions = valueMap
        types = typeMap
    }

    func Run(source: GroupId, block: BlockId): BlockId {
        let target = dst.ReadBlock(block)
        let group = src.ReadGroup(source)
        ArenaRequire(group.entry != ARENA_INVALID_ID && target.group != ARENA_INVALID_ID,
            "arena clone needs an entry and an attached destination block")
        ArenaRequire(target.lastExpr == ARENA_INVALID_ID || !dst.IsTerminator(target.lastExpr),
            "arena clone destination already has a terminator")
        ValidateCaptures(source)
        // A back edge to the source entry must bypass an existing prologue.
        let separateEntry = target.exprCount != 0 && src.ReadBlock(group.entry).predLen != 0
        let entry = if (separateEntry) { dst.CreateBlock(target.group) } else { block }
        let keepMetadata = target.exprCount != 0 || (target.flags & ARENA_LANDING_PAD) != 0 ||
            dst.CatchTypes(block).len != 0
        ReserveGroup(source, target.group, entry: entry, keepEntryMetadata: !separateEntry && keepMetadata)
        for ((expr, _) in work) {
            let result = src.ReadExpr(expr).result
            if (result != ARENA_INVALID_ID) { ReserveLocal(result) }
        }
        if (separateEntry) { dst.AppendExpr(block, ExprKind.GOTO, [dst.ReadBlock(entry).value]) }
        for (i in 0..work.size) { exprs[work[i][0]] = dst.ExprCount() + UInt32(i) }
        for ((expr, parent) in work) { CloneExpr(expr, parent) }
        for ((param, helper) in defaults) { dst.SetParameterDefaultValue(param, Value(helper)) }
        return entry
    }

    private func ValidateCaptures(source: GroupId): Unit {
        for (mapped in substitutions.values()) {
            dst.ReadValue(mapped)
            ArenaRequire(ArenaValueTag(mapped) < ARENA_BLOCK, "arena clone mapping requires a data value")
        }
        let ownedValues = HashSet<ValId>()
        let ownedExprs = HashSet<ExprId>()
        let references = HashSet<ValId>()
        let genericDecls = HashSet<ExprId>()
        let pending = ArrayList<GroupId>()
        let seen = HashSet<GroupId>()
        pending.add(source)
        var i = 0i64
        while (i < pending.size) {
            let group = pending[i]
            i++
            ArenaRequire(!seen.contains(group), "arena clone encountered a shared group")
            seen.add(group)
            let row = src.ReadGroup(group)
            ownedValues.add(row.value)
            ownedValues.add(row.returnValue)
            let params = ArenaSpan(start: row.paramStart, len: row.paramLen)
            for (j in 0..params.len) {
                let param = src.IdAt(params, j)
                if (group == source && substitutions.contains(param)) { continue }
                ownedValues.add(param)
                references.add(src.ParameterDefaultValue(param))
            }
            let blocks = ArenaSpan(start: row.blockStart, len: row.blockLen)
            for (j in 0..blocks.len) {
                let block = src.ReadBlock(src.IdAt(blocks, j))
                ownedValues.add(block.value)
                var expr = block.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let row = src.ReadExpr(expr)
                    ownedExprs.add(expr)
                    ownedValues.add(row.result)
                    for (k in 0..src.OperandCount(expr)) { references.add(src.Operand(expr, k)) }
                    if (ArenaExprKind(row.kind) == ExprKind.LAMBDA) {
                        let payload = src.Payload(expr)
                        references.add(ArenaLambdaPayload(src, payload).defaultHost)
                        genericDecls.add(ArenaLambdaPayload(src, payload).genericDecl)
                    }
                    let children = src.OwnedGroups(expr)
                    for (k in 0..children.len) { pending.add(src.IdAt(children, k)) }
                    expr = src.ReadLink(expr).next
                }
            }
        }
        for (id in references) {
            if (ownedValues.contains(id) || id == ARENA_INVALID_ID) { continue }
            let tag = ArenaValueTag(id)
            if (tag != ARENA_LITERAL && tag != ARENA_GLOBAL && tag != ARENA_FUNCTION) { Capture(id) }
        }
        for (id in genericDecls) {
            if (id != ARENA_INVALID_ID && !ownedExprs.contains(id)) { CapturedGenericDecl(id) }
        }
    }

    private func ReserveGroup(source: GroupId, target: GroupId, entry!: BlockId = ARENA_INVALID_ID,
        keepEntryMetadata!: Bool = false): Unit {
        let row = src.ReadGroup(source)
        ArenaRequire(!groups.contains(source), "arena clone encountered a shared group")
        groups[source] = target
        let graft = entry != ARENA_INVALID_ID
        let groupValue = dst.ReadGroup(target).value
        values[row.value] = groupValue
        if (!graft) { CopyValueMetadata(row.value, groupValue) }
        let blocks = ArenaSpan(start: row.blockStart, len: row.blockLen)
        let copies = Array<BlockId>(Int64(blocks.len), { i =>
            let origin = src.IdAt(blocks, UInt32(i))
            let mergeEntry = graft && origin == row.entry
            let cloned = if (mergeEntry) { entry } else { dst.CreateBlock(target) }
            let original = src.ReadBlock(origin)
            let value = dst.ReadBlock(cloned).value
            values[original.value] = value
            if (!mergeEntry || !keepEntryMetadata) {
                CopyValueMetadata(original.value, value)
                let catches = src.CatchTypes(origin)
                dst.SetCatchTypes(cloned, Array<ChirTypeId>(Int64(catches.len), { j => TypeId(src.IdAt(catches, UInt32(j))) }),
                    landingPad: (original.flags & ARENA_LANDING_PAD) != 0)
            }
            if (!graft && origin == row.entry) { dst.SetGroupEntry(target, cloned) }
            cloned
        })
        ReserveParameters(row, target, graft)
        for (i in 0..copies.size) {
            var expr = src.ReadBlock(src.IdAt(blocks, UInt32(i))).firstExpr
            while (expr != ARENA_INVALID_ID) {
                work.add((expr, copies[i]))
                let children = src.OwnedGroups(expr)
                for (j in 0..children.len) { ReserveGroup(src.IdAt(children, j), dst.CreateGroup()) }
                expr = src.ReadLink(expr).next
            }
        }
    }

    private func ReserveParameters(row: GroupSlot, target: GroupId, graft: Bool): Unit {
        let existing = dst.ReadGroup(target)
        let params = ArrayList<ValId>(Int64(existing.paramLen) + Int64(row.paramLen))
        let prior = ArenaSpan(start: existing.paramStart, len: existing.paramLen)
        for (i in 0..prior.len) { params.add(dst.IdAt(prior, i)) }
        let source = ArenaSpan(start: row.paramStart, len: row.paramLen)
        for (i in 0..source.len) {
            let id = src.IdAt(source, i)
            if (graft && substitutions.contains(id)) { continue }
            let param = dst.CreateValue(ARENA_PARAMETER, TypeId(src.ReadValue(id).typeId), meta: UInt32(params.size))
            values[id] = param
            CopyValueMetadata(id, param)
            params.add(param)
            let defaultValue = src.ParameterDefaultValue(id)
            if (defaultValue != ARENA_INVALID_ID) { defaults.add((param, defaultValue)) }
        }
        var result = existing.returnValue
        if (row.returnValue != ARENA_INVALID_ID) {
            let cloned = ReserveLocal(row.returnValue)
            if (result == ARENA_INVALID_ID && ArenaValueTag(cloned) == ARENA_LOCAL) { result = cloned }
        }
        dst.SetGroupParameters(target, params.toArray(), returnValue: result)
    }

    private func ReserveLocal(id: ValId): ValId {
        if (let Some(mapped) <- values.get(id)) { return mapped }
        if (let Some(mapped) <- substitutions.get(id)) {
            dst.ReadValue(mapped)
            return mapped
        }
        let value = NewValue(id, src.ReadValue(id).meta)
        values[id] = value
        return value
    }

    private func NewValue(id: ValId, meta: UInt32): ValId {
        let value = dst.CreateValue(ArenaValueTag(id), TypeId(src.ReadValue(id).typeId), meta: meta)
        CopyValueMetadata(id, value)
        return value
    }

    private func NewLiteral(id: ValId): ValId {
        let arena = (dst.Types() as ChirTypeArena).getOrThrow()
        var literal = arena.ReadConstant(src.ReadValue(id).meta)
        literal.typeId = TypeId(literal.typeId)
        return NewValue(id, arena.InternConstant(literal))
    }

    private func Capture(id: ValId): ValId {
        let mapped = substitutions.get(id)
        ArenaRequire(mapped.isSome(), "arena clone is missing an argument or capture mapping")
        let value = mapped.getOrThrow()
        dst.ReadValue(value)
        return value
    }

    private func Value(id: ValId): ValId {
        if (id == ARENA_INVALID_ID) { return id }
        if (let Some(mapped) <- values.get(id)) { return mapped }
        let value = match (ArenaValueTag(id)) {
            case 2 => NewLiteral(id)
            case 3 | 4 => NewValue(id, src.ReadValue(id).meta)
            case _ => return Capture(id)
        }
        values[id] = value
        return value
    }

    private func TypeId(id: ChirTypeId): ChirTypeId {
        if (id == ARENA_INVALID_ID) { return id }
        if (let Some(mapping) <- types) { return mapping.get(id) ?? id }
        return id
    }

    private func CopyValueMetadata(source: ValId, target: ValId): Unit {
        let (low, high) = src.ValueAttributes(source)
        let (name, sourceName) = src.ValueNames(source)
        dst.SetValueMetadata(target, TypeId(src.ReadValue(source).typeId), low, high, name: name,
            sourceName: sourceName, loc: Location(src.ValueLocation(source)))
        let annotations = src.ValueAnnotations(source)
        if (annotations.len != 0) { dst.SetValueAnnotations(target, Annotations(annotations)) }
    }

    private func Location(loc: UInt64): UInt64 {
        if (loc == 0) { return 0 }
        if (let Some(source) <- (src as ChirFuncArena)) { return dst.CopyLocation(source, loc) }
        return dst.EncodeLocation(src.DecodeLocation(loc))
    }

    private func Annotations(span: ArenaSpan): Array<ArenaAnnotationSlot> {
        return Array<ArenaAnnotationSlot>(Int64(span.len), { i =>
            let row = src.ReadAnnotation(span, UInt32(i))
            let bits = if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) {
                Location(row.bits)
            } else if (row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                UInt64(TypeId(UInt32(row.bits)))
            } else if (row.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                CopyIds(row.bits, { id => id })
            } else { row.bits }
            ArenaAnnotationSlot(row.kind, bits, present: row.present)
        })
    }

    private func CopyIds(word: UInt64, map: (UInt32) -> UInt32): UInt64 {
        let span = ArenaSpan.Unpack(word)
        dst.StoreIds(Array<UInt32>(Int64(span.len), { i => map(src.IdAt(span, UInt32(i))) })).Pack()
    }

    private func GenericDecl(id: ExprId): ExprId {
        if (id == ARENA_INVALID_ID) { return id }
        if (let Some(mapped) <- exprs.get(id)) { return mapped }
        return CapturedGenericDecl(id)
    }

    private func CapturedGenericDecl(id: ExprId): ExprId {
        if ((let Some(body) <- (src as ChirFuncArena)) && refEq(body, dst)) { return id }
        if (let Some(mapped) <- substitutions.get(src.ReadExpr(id).result)) {
            let def = dst.ReadValue(mapped).defExpr
            if (def != ARENA_INVALID_ID && !dst.IsDeleted(def) && ArenaExprKind(dst.ReadExpr(def).kind) == ExprKind.LAMBDA) {
                return def
            }
        }
        throw IllegalArgumentException("arena clone is missing a lambda declaration mapping")
    }

    private func Payload(expr: ExprId, kind: ExprKind): Array<UInt64> {
        let span = src.Payload(expr)
        let words = Array<UInt64>(Int64(span.len), { i => src.WordAt(span, UInt32(i)) })
        match (ArenaOpcodePayload(kind)) {
            case ArenaPayloadFormat.Type => words[0] = UInt64(TypeId(UInt32(words[0])))
            case ArenaPayloadFormat.NamePath => words[0] = CopyIds(words[0], { id => id })
            case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                words[0] = CopyIds(words[0], TypeId)
                words[1] = UInt64(TypeId(UInt32(words[1])))
            case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                words[0] = CopyIds(words[0], TypeId)
            case ArenaPayloadFormat.Lambda =>
                words[0] = UInt64(TypeId(UInt32(words[0])))
                words[4] = CopyIds(words[4], TypeId)
                let host = Value(UInt32(words[5]))
                words[5] = UInt64(if (ArenaValueTag(host) == ARENA_PARAMETER) { host } else { ARENA_INVALID_ID })
                words[6] = UInt64(GenericDecl(UInt32(words[6])))
            case _ => ()
        }
        return words
    }

    private func CloneExpr(source: ExprId, block: BlockId): Unit {
        let row = src.ReadExpr(source)
        let kind = ArenaExprKind(row.kind)
        let operands = if (kind == ExprKind.CONSTANT) {
            [NewLiteral(src.Operand(source, 0))]
        } else {
            Array<ValId>(Int64(src.OperandCount(source)), { i => Value(src.Operand(source, UInt32(i))) })
        }
        let expr = dst.AppendExpr(block, kind, operands, result: Value(row.result), payload: Payload(source, kind),
            loc: Location(row.packedLoc))
        ArenaRequire(expr == exprs.get(source).getOrThrow(), "arena clone expression reservation differs")
        let (low, high) = src.ExprAttributes(source)
        if (low != 0 || high != 0) { dst.SetExprAttributes(expr, low, high) }
        let annotations = src.ExprAnnotations(source)
        if (annotations.len != 0) { dst.SetExprAnnotations(expr, Annotations(annotations)) }
        let children = src.OwnedGroups(source)
        if (children.len != 0) {
            dst.SetOwnedGroups(expr, Array<GroupId>(Int64(children.len), { i =>
                groups.get(src.IdAt(children, UInt32(i))).getOrThrow()
            }))
        }
    }
}
