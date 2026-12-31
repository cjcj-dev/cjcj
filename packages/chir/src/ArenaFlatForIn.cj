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

func ArenaMoveGroupBlocks(body: ChirFuncArena, source: GroupId, target: GroupId): BlockId {
    let entry = body.ReadGroup(source).entry
    body.AbsorbBlockGroup(source, target)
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
        FlattenBody(body, boolType, markAsCompileTimeValue)
    }

    // Direct emission completes structured loops even in bodies that later passes skip.
    func FlattenBody(body: ChirFuncArena, boolType: ChirTypeId, markAsCompileTimeValue: Bool): Unit {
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
        // Transfer all three groups before connecting them. Successor operands
        // stay within one group throughout the edit.
        let entries = subgroups.map({ g => body.ReadGroup(g).entry })
        let order = [first, second, third]
        let moved = order.map({ i => body.AbsorbBlockGroup(subgroups[i], group) })
        // All variants store availability in group 2. Iterators must test it
        // after each fetch, before binding the next element in group 0.
        let condition = 2
        let onTrue = if (first == 0) { third } else { 0 }
        for (part in 0..order.size) {
            let i = order[part]
            let target = if (i == condition) { test } else { entries[order[(part + 1) % order.size]] }
            let span = moved[part]
            for (n in 0..span.len) {
                let block = body.IdAt(span, n)
                let term = body.ReadBlock(block).lastExpr
                if (term != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(term).kind) == ExprKind.EXIT) {
                    body.RedirectExit(term, target)
                }
            }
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
