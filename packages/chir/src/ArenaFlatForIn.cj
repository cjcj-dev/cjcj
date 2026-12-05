package cjcj::chir

import std.collection.*

func ArenaBodies(pkg: ChirArenaPackage): ArrayList<ChirFuncArena> {
    let bodies = ArrayList<ChirFuncArena>()
    for (id in 0..pkg.typeArena.FunctionCount()) {
        if ((let Some(body) <- pkg.GetBody(id)) && body.RootGroup() != ARENA_INVALID_ID) { bodies.add(body) }
    }
    return bodies
}

func ArenaGroupBlocks(body: ChirBodyReader, group: GroupId): Array<BlockId> {
    let row = body.ReadGroup(group)
    let span = ArenaSpan(start: row.blockStart, len: row.blockLen)
    return Array<BlockId>(Int64(span.len), { i => body.IdAt(span, UInt32(i)) })
}

func ArenaExprWords(body: ChirBodyReader, expr: ExprId): Array<UInt64> {
    let span = body.Payload(expr)
    return Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
}

func ArenaExprMetadata(body: ChirFuncArena, from: ExprId, to: ExprId): Unit {
    let (low, high) = body.ExprAttributes(from)
    body.SetExprAttributes(to, low, high)
    let rows = body.ExprAnnotations(from)
    if (rows.len != 0) {
        body.SetExprAnnotations(to, Array<ArenaAnnotationSlot>(Int64(rows.len), { i =>
            body.ReadAnnotation(rows, UInt32(i))
        }))
    }
}

func ArenaAppendGoto(body: ChirFuncArena, from: BlockId, to: BlockId): ExprId {
    return body.AppendExpr(from, ExprKind.GOTO, [body.ReadBlock(to).value])
}

func ArenaStripRefs(types: ChirTypeReader, id: ChirTypeId): ChirTypeId {
    var result = id
    while (result != ARENA_INVALID_ID && types.ReadType(result).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
        result = types.TypeArgument(result, 0)
    }
    return result
}

func ArenaPrimitive(types: ChirTypeArena, kind: TypeKind): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    return types.InternType(row, [])
}

func ArenaRefType(types: ChirTypeArena, base: ChirTypeId): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
    return types.InternType(row, [base])
}

private class ArenaMovedTerminator {
    let dest: BlockId
    let kind: ExprKind
    let operands: Array<ValId>
    let result: ValId
    let words: Array<UInt64>
    let loc: UInt64
    let attrs: (UInt64, UInt64)
    let annotations: Array<ArenaAnnotationSlot>
    let groups: Array<GroupId>

    init(body: ChirFuncArena, expr: ExprId, dest: BlockId, blockValues: HashMap<ValId, ValId>) {
        this.dest = dest
        let row = body.ReadExpr(expr)
        kind = ArenaExprKind(row.kind)
        operands = Array<ValId>(Int64(body.OperandCount(expr)), { i =>
            let value = body.Operand(expr, UInt32(i))
            blockValues.get(value) ?? value
        })
        result = row.result
        words = ArenaExprWords(body, expr)
        loc = row.packedLoc
        attrs = body.ExprAttributes(expr)
        let span = body.ExprAnnotations(expr)
        annotations = Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) })
        groups = body.DetachOwnedGroups(expr)
    }

    func Append(body: ChirFuncArena, replacement: ValId): Unit {
        let args = if (result == ARENA_INVALID_ID) { operands } else {
            operands.map({ operand => if (operand == result) { replacement } else { operand } })
        }
        let expr = body.AppendExpr(dest, kind, args, result: replacement, payload: words, loc: loc)
        body.SetExprAttributes(expr, attrs[0], attrs[1])
        if (annotations.size != 0) { body.SetExprAnnotations(expr, annotations) }
        if (groups.size != 0) { body.SetOwnedGroups(expr, groups) }
    }
}

// Move instructions by ID. Successor operands belong to a group, so give every
// block a destination before moving the terminators that connect them.
func ArenaMoveGroupBlocks(body: ChirFuncArena, source: GroupId, target: GroupId,
    exitTarget!: BlockId = ARENA_INVALID_ID, entryTarget!: BlockId = ARENA_INVALID_ID): BlockId {
    let sourceEntry = body.ReadGroup(source).entry
    let blocks = ArenaGroupBlocks(body, source)
    let destinations = HashMap<ValId, ValId>()
    for (old in blocks) {
        let block = if (old == sourceEntry && entryTarget != ARENA_INVALID_ID) { entryTarget }
            else { body.CreateBlock(target) }
        let row = body.ReadBlock(old)
        let value = body.ReadBlock(block).value
        destinations[row.value] = value
        let (low, high) = body.ValueAttributes(row.value)
        let (name, sourceName) = body.ValueNames(row.value)
        body.SetValueMetadata(value, ARENA_INVALID_ID, low, high, name: name, sourceName: sourceName, loc: row.loc)
        let types = body.CatchTypes(old)
        if (types.len != 0 || (row.flags & ARENA_LANDING_PAD) != 0) {
            body.SetCatchTypes(block, Array<ChirTypeId>(Int64(types.len), { i => body.IdAt(types, UInt32(i)) }),
                landingPad: (row.flags & ARENA_LANDING_PAD) != 0)
        }
        let info = body.ValueAnnotations(row.value)
        if (info.len != 0) {
            body.SetValueAnnotations(value, Array<ArenaAnnotationSlot>(Int64(info.len), { i =>
                body.ReadAnnotation(info, UInt32(i))
            }))
        }
    }
    let entry = body.ReadValue(destinations[body.ReadBlock(sourceEntry).value]).meta
    for (old in blocks) {
        let dest = body.ReadValue(destinations[body.ReadBlock(old).value]).meta
        var expr = body.ReadBlock(old).firstExpr
        while (expr != ARENA_INVALID_ID && !body.IsTerminator(expr)) {
            let next = body.ReadLink(expr).next
            body.MoveExpr(expr, dest)
            expr = next
        }
        if (expr == ARENA_INVALID_ID) { continue }
        let row = body.ReadExpr(expr)
        if (exitTarget != ARENA_INVALID_ID && ArenaExprKind(row.kind) == ExprKind.EXIT) {
            let jump = ArenaAppendGoto(body, dest, exitTarget)
            body.SetExprLocation(jump, row.packedLoc)
            ArenaExprMetadata(body, expr, jump)
            body.RemoveExpr(expr)
        } else {
            let term = ArenaMovedTerminator(body, expr, dest, destinations)
            // Try operations can define a result used in their normal successor.
            let result = if (term.result == ARENA_INVALID_ID) { ARENA_INVALID_ID }
                else { body.CreateValue(ARENA_LOCAL, body.ReadValue(term.result).typeId) }
            if (result != ARENA_INVALID_ID) {
                ArenaCopyValueInfo(body, term.result, result)
                body.ReplaceUses(term.result, result)
            }
            body.RemoveExpr(expr)
            term.Append(body, result)
        }
    }
    for (old in blocks) { body.RemoveBlock(old) }
    body.RemoveGroup(source)
    return entry
}

public class ArenaFlatForIn {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        let _ = MapPassInputs<ChirFuncArena, Unit>(ArenaBodies(pkg), jobs, { body => RunOnFunc(body) })
    }

    public func RunOnFunc(body: ChirFuncArena): Unit {
        RunOnFunc(body, ARENA_INVALID_ID)
    }

    public func RunOnFunc(body: ChirFuncArena, boolType: ChirTypeId, markAsCompileTimeValue!: Bool = false): Unit {
        if (body.FunctionId() != ARENA_INVALID_ID &&
            (body.Types().ReadFunction(body.FunctionId()).attrBits & ArenaAttr(Attribute.SKIP_ANALYSIS)) != 0) {
            return
        }
        body.Unfreeze()
        let markConst = markAsCompileTimeValue || (body.FunctionId() != ARENA_INVALID_ID &&
            (body.Types().ReadFunction(body.FunctionId()).attrBits & ArenaAttr(Attribute.CONST)) != 0)
        FlattenGroup(body, body.RootGroup(), boolType, markConst)
    }

    private func FlattenGroup(body: ChirFuncArena, group: GroupId, boolType: ChirTypeId, markConst: Bool): Unit {
        for (block in ArenaGroupBlocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let children = body.OwnedGroups(expr)
                for (i in 0..children.len) { FlattenGroup(body, body.IdAt(children, i), boolType, markConst) }
                let next = body.ReadLink(expr).next
                match (ArenaExprKind(body.ReadExpr(expr).kind)) {
                    case ExprKind.FORIN_RANGE => Flatten(body, group, expr, boolType, markConst, 2, 0, 1)
                    case ExprKind.FORIN_ITER => Flatten(body, group, expr, boolType, markConst, 1, 2, 0)
                    case ExprKind.FORIN_CLOSED_RANGE => Flatten(body, group, expr, boolType, markConst, 0, 2, 1)
                    case _ => ()
                }
                expr = next
            }
        }
    }

    private func Flatten(body: ChirFuncArena, group: GroupId, expr: ExprId, boolType: ChirTypeId, markConst: Bool,
        first: Int64, second: Int64, third: Int64): Unit {
        let parent = body.ReadLink(expr).parent
        let continuation = body.CreateBlock(group)
        var next = body.ReadLink(expr).next
        while (next != ARENA_INVALID_ID) {
            let following = body.ReadLink(next).next
            body.MoveExpr(next, continuation)
            next = following
        }
        let test = body.CreateBlock(group)
        if (markConst) {
            body.SetBlockAttributes(continuation, ArenaAttr(Attribute.CONST), 0)
            body.SetBlockAttributes(test, ArenaAttr(Attribute.CONST), 0)
        }
        let cond = body.Operand(expr, 1)
        let loadedType = if (boolType == ARENA_INVALID_ID) { ArenaStripRefs(body.Types(), body.ReadValue(cond).typeId) }
            else { boolType }
        let loaded = body.CreateValue(ARENA_LOCAL, loadedType)
        body.AppendExpr(test, ExprKind.LOAD, [cond], result: loaded)
        let subgroups = body.DetachOwnedGroups(expr)
        body.RemoveExpr(expr)
        let kind = if (first == 0) { SourceExpr.OTHER } else { SourceExpr.FOR_IN_EXPR }
        // Preallocate entries so all three parts can target the next one.
        let entries = Array<BlockId>(3, repeat: ARENA_INVALID_ID)
        for (i in [first, second, third]) { entries[i] = body.CreateBlock(group) }
        let testAfter = if (first == 2) { first } else if (first == 1) { third } else { second }
        let onTrue = if (first == 0) { third } else { 0 }
        for (i in [first, second, third]) {
            let target = if (i == testAfter) { test }
                else if (i == first) { entries[second] }
                else if (i == second) { entries[third] }
                else { entries[first] }
            ArenaMoveGroupBlocks(body, subgroups[i], group, exitTarget: target, entryTarget: entries[i])
        }
        if (first == 0) {
            body.SetValueAnnotations(body.ReadBlock(test).value, [
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
            ])
        }
        body.AppendExpr(test, ExprKind.BRANCH, [loaded, body.ReadBlock(entries[onTrue]).value,
            body.ReadBlock(continuation).value], payload: [UInt64(SourceExprIndex(kind))])
        ArenaAppendGoto(body, parent, entries[first])
    }
}
