package cjcj::chir

class ArenaLocalEdits {
    let arena: ChirFuncArena

    init(arena: ChirFuncArena) {
        this.arena = arena
    }

    func Replace(from: ValId, to: ValId): Unit {
        arena.ReplaceUses(from, to)
    }

    func UpdateStaticReceiver(from: ValId, callee: ValId): Unit {
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let types = arena.Types()
        let method = types.ReadFunction(arena.ReadValue(callee).meta)
        if (method.owner == ARENA_INVALID_ID || !ArenaOptAttr(method.attrBits, method.attrHigh, Attribute.STATIC)) { return }
        let ty = types.ReadDefinition(method.owner).typeId
        ArenaRequire(ty != ARENA_INVALID_ID, "static member function is missing its receiver type")
        for (i in 0..Int64(arena.ReadValue(from).userLen)) {
            let user = arena.User(from, UInt32(i))
            let kind = ArenaKind(arena, user)
            if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && arena.Operand(user, 0) == from) {
                arena.SetApplyThisType(user, ty)
            }
        }
    }

    func Remove(expr: ExprId): Unit {
        arena.RemoveExpr(expr)
    }

    func RemoveTry(expr: ExprId, preserveLocation: Bool): Unit {
        let block = arena.ReadLink(expr).parent
        let target = arena.Operand(expr, arena.FirstSuccessor(expr))
        let loc = if (preserveLocation) { arena.ReadExpr(expr).packedLoc } else { 0u64 }
        Remove(expr)
        let _ = arena.AppendExpr(block, ExprKind.GOTO, [target], loc: loc)
    }
}

func ArenaIndexOfValue(id: ValId): Int64 { Int64(ArenaValueIndex(id)) }

func ArenaKind(arena: ChirFuncArena, expr: ExprId): ExprKind { ArenaExprKind(arena.ReadExpr(expr).kind) }

func ArenaHasAttr(bits: (UInt64, UInt64), attr: Attribute): Bool {
    let index = AttributeIndex(attr)
    let word = if (index < 64) { bits[0] } else { bits[1] }
    return (word & (1u64 << UInt64(index % 64))) != 0
}

func ArenaBlockAt(arena: ChirFuncArena, group: GroupSlot, index: UInt32): BlockId {
    arena.IdAt(ArenaSpan(start: group.blockStart, len: group.blockLen), index)
}
