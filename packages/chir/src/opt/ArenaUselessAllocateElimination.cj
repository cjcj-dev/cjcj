package cjcj::chir.opt

import cjcj::chir.*
import std.collection.HashSet

public class ArenaUselessAllocateElimination {
    public static func Run(arena: ChirFuncArena): Int64 { Run(ArenaLocalEdits(arena)) }

    static func Run(editor: ArenaLocalEdits): Int64 {
        let arena = editor.arena
        let root = arena.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        let returns = HashSet<ValId>()
        for (id in 0..arena.GroupCount()) { returns.add(arena.ReadGroup(id).returnValue) }
        var changed = 0
        for (id in 0..arena.GroupCount()) {
            let group = arena.ReadGroup(id)
            for (i in 0..Int64(group.blockLen)) {
                var expr = arena.ReadBlock(ArenaBlockAt(arena, group, UInt32(i))).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let kind = ArenaKind(arena, expr)
                    var next = arena.ReadLink(expr).next
                    if (kind == ExprKind.ALLOCATE || kind == ExprKind.TRY_ALLOCATE) {
                        let result = arena.ReadExpr(expr).result
                        if (!returns.contains(result) && !HasFinalizer(arena, expr) && OnlyWritten(arena, result)) {
                            while (arena.ReadValue(result).userLen != 0) {
                                let user = arena.User(result, 0)
                                if (next == user) { next = arena.ReadLink(user).next }
                                editor.Remove(user)
                            }
                            if (kind == ExprKind.TRY_ALLOCATE) { editor.RemoveTry(expr, true) }
                            else { editor.Remove(expr) }
                            changed++
                        }
                    }
                    expr = next
                }
            }
        }
        // Dead copies into temporaries (including inlined return slots) no
        // longer obscure the uses of a freshly constructed aggregate.
        return changed + ArenaForwardPrivateFields(arena)
    }

    private static func HasFinalizer(arena: ChirFuncArena, expr: ExprId): Bool {
        let types = arena.Types()
        let ty = types.ReadType(ArenaPayloadType(arena, expr))
        if (ty.kind != UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))) { return false }
        let methods = types.ReadDefinition(ty.defId).methods
        for (i in 0..Int64(methods.len)) {
            let fn = types.ReadFunction(types.DeclarationIdAt(methods, UInt32(i)))
            if (fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) { return true }
        }
        return false
    }

    private static func OnlyWritten(arena: ChirFuncArena, value: ValId): Bool {
        for (i in 0..Int64(arena.ReadValue(value).userLen)) {
            let user = arena.User(value, UInt32(i))
            let kind = ArenaKind(arena, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if ((kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) && arena.Operand(user, 1) == value) {
                let result = arena.ReadExpr(user).result
                if (result == ARENA_INVALID_ID || arena.ReadValue(result).userLen == 0) { continue }
            }
            return false
        }
        return true
    }
}
