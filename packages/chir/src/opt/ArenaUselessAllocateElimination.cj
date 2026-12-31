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
                        if (!returns.contains(result) && !HasFinalizer(arena, expr) &&
                            OnlyWritten(arena, result, returns)) {
                            next = RemoveUsers(editor, result, next)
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
        var current = ArenaPayloadType(arena, expr)
        let visited = HashSet<ChirTypeId>()
        while (current != ARENA_INVALID_ID && visited.add(current)) {
            let ty = types.ReadType(current)
            if (ty.kind != UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) || ty.defId == ARENA_INVALID_ID) {
                return false
            }
            let def = types.ReadDefinition(ty.defId)
            if (DefHasFinalizer(types, def) ||
                (def.genericDecl != ARENA_INVALID_ID &&
                    DefHasFinalizer(types, types.ReadDefinition(def.genericDecl)))) {
                return true
            }
            if (IsObject(types, def.typeId)) { return false }
            let attrs = (def.attrBits, def.attrHigh)
            if (ArenaHasAttr(attrs, Attribute.IMPORTED) || ArenaHasAttr(attrs, Attribute.FOREIGN)) { return true }
            if (def.genericDecl != ARENA_INVALID_ID) {
                let genericDef = types.ReadDefinition(def.genericDecl)
                let genericAttrs = (genericDef.attrBits, genericDef.attrHigh)
                if (!IsObject(types, genericDef.typeId) &&
                    (ArenaHasAttr(genericAttrs, Attribute.IMPORTED) || ArenaHasAttr(genericAttrs, Attribute.FOREIGN))) {
                    return true
                }
            }
            current = def.superClass
        }
        return false
    }

    private static func DefHasFinalizer(types: ChirTypeReader, def: DefSlot): Bool {
        let methods = def.methods
        for (i in 0..Int64(methods.len)) {
            let fn = types.ReadFunction(types.DeclarationIdAt(methods, UInt32(i)))
            if (fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) { return true }
        }
        return false
    }

    // CLASS_STATIC_CAST also converts generic, enum and interface values; only a
    // class reference viewed as one of its superclasses is the same object.
    private static func IsUpcast(arena: ChirFuncArena, cast: ExprId): Bool {
        let types = arena.Types()
        let result = arena.ReadExpr(cast).result
        if (result == ARENA_INVALID_ID) { return false }
        let target = ClassUnderRef(types, arena.ReadValue(result).typeId)
        var owner = ClassUnderRef(types, arena.ReadValue(arena.Operand(cast, 0)).typeId)
        if (target == ARENA_INVALID_ID) { return false }
        while (owner != ARENA_INVALID_ID) {
            if (owner == target) { return true }
            if (!IsClass(types, owner) || types.ReadType(owner).defId == ARENA_INVALID_ID) { return false }
            owner = types.ReadDefinition(types.ReadType(owner).defId).superClass
        }
        return false
    }

    private static func ClassUnderRef(types: ChirTypeReader, ty: ChirTypeId): ChirTypeId {
        if (ty == ARENA_INVALID_ID || !IsRef(types, ty)) { return ARENA_INVALID_ID }
        let inner = types.TypeArgument(ty, 0)
        return if (inner != ARENA_INVALID_ID && IsClass(types, inner)) { inner } else { ARENA_INVALID_ID }
    }

    // Field addresses and superclass views of a never-read allocation are dead
    // too, as long as they are themselves only ever written through.
    private static func OnlyWritten(arena: ChirFuncArena, value: ValId, returns: HashSet<ValId>): Bool {
        for (i in 0..Int64(arena.ReadValue(value).userLen)) {
            let user = arena.User(value, UInt32(i))
            let kind = ArenaKind(arena, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if ((kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) && arena.Operand(user, 1) == value) {
                let result = arena.ReadExpr(user).result
                if (result == ARENA_INVALID_ID || arena.ReadValue(result).userLen == 0) { continue }
            }
            let view = kind == ExprKind.GET_ELEMENT_REF || (kind == ExprKind.CLASS_STATIC_CAST && IsUpcast(arena, user))
            if (view && arena.OperandCount(user) == 1 && arena.Operand(user, 0) == value) {
                let derived = arena.ReadExpr(user).result
                if (derived != ARENA_INVALID_ID && !returns.contains(derived) && OnlyWritten(arena, derived, returns)) {
                    continue
                }
            }
            return false
        }
        return true
    }

    // Removes every user of `value`, derived views before their definitions, and
    // returns the walk cursor advanced past anything that was deleted.
    private static func RemoveUsers(editor: ArenaLocalEdits, value: ValId, next: ExprId): ExprId {
        let arena = editor.arena
        var cursor = next
        while (arena.ReadValue(value).userLen != 0) {
            let user = arena.User(value, 0)
            let kind = ArenaKind(arena, user)
            if (kind == ExprKind.GET_ELEMENT_REF || kind == ExprKind.CLASS_STATIC_CAST) {
                let derived = arena.ReadExpr(user).result
                if (derived != ARENA_INVALID_ID) { cursor = RemoveUsers(editor, derived, cursor) }
            }
            if (cursor == user) { cursor = arena.ReadLink(user).next }
            editor.Remove(user)
        }
        return cursor
    }
}
