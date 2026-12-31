package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList

public class ArenaRedundantGetOrThrowElimination {
    public static func Run(arena: ChirFuncArena): Int64 { Run(ArenaLocalEdits(arena)) }

    static func Run(editor: ArenaLocalEdits): Int64 {
        let arena = editor.arena
        let root = arena.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        let count = Int64(arena.ValueCount())
        let callee = Array<Bool>(count, repeat: false)
        let types = arena.Types()
        var anyCallee = false
        for (i in 0..count) {
            let value = arena.ValueIdAt(UInt32(i))
            if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
            let row = types.ReadFunction(arena.ReadValue(value).meta)
            callee[i] = IsCoreOptionGetOrThrow(types, row)
            if (callee[i]) { anyCallee = true }
        }
        // Every slot below is keyed by an IsArenaGetOrThrow match, which needs a
        // flagged callee; the walk is read-only, so with no callee it would end
        // with width == 0. Skip the slot array and the full expression walk.
        if (!anyCallee) { return 0 }
        let slots = Array<Int64>(count, repeat: -1)
        let slotMutableList = ArrayList<Bool>()
        var width = 0
        for (id in 0..arena.GroupCount()) {
            let group = arena.ReadGroup(id)
            for (i in 0..Int64(group.blockLen)) {
                var expr = arena.ReadBlock(ArenaBlockAt(arena, group, UInt32(i))).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    if (IsArenaGetOrThrow(arena, expr, callee)) {
                        let arg = arena.Operand(expr, 1)
                        let index = ArenaIndexOfValue(arg)
                        if (slots[index] < 0) {
                            slots[index] = width
                            let argTy = arena.ReadValue(arg).typeId
                            let isMutable = argTy != ARENA_INVALID_ID && (IsRef(types, argTy) ||
                                IsClass(types, argTy) ||
                                ArenaWireTypeKind(types.ReadType(argTy).kind) == TypeKind.TYPE_CPOINTER)
                            slotMutableList.add(isMutable)
                            width++
                        }
                    }
                    expr = arena.ReadLink(expr).next
                }
            }
        }
        if (width == 0) { return 0 }
        return ArenaGetOrThrowFlow(editor, slots, slotMutableList.toArray(), callee, width).Run()
    }
}

private func IsCoreOptionGetOrThrow(types: ChirTypeReader, row: FuncSlot): Bool {
    if (row.signature == ARENA_INVALID_ID || row.sourceName == ARENA_INVALID_ID ||
        row.packageName == ARENA_INVALID_ID || row.owner == ARENA_INVALID_ID) {
        return false
    }
    if (types.ReadString(row.sourceName) != "getOrThrow" ||
        types.ReadString(row.packageName) != "std.core") {
        return false
    }
    // Option::getOrThrow() takes only the receiver (1 param + 1 return = 2 type args).
    // Reject getOrThrow(exception: () -> Exception) which has 2 params and runs a user closure.
    if (types.ReadType(row.signature).argLen != 2u32) {
        return false
    }
    var ownerDef = types.ReadDefinition(row.owner)
    if (ownerDef.extendedType != ARENA_INVALID_ID) {
        let extTy = types.ReadType(ownerDef.extendedType)
        if (extTy.defId == ARENA_INVALID_ID) { return false }
        ownerDef = types.ReadDefinition(extTy.defId)
    }
    return ownerDef.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM)) &&
        ownerDef.sourceName != ARENA_INVALID_ID &&
        types.ReadString(ownerDef.sourceName) == "Option" &&
        (ownerDef.packageName == ARENA_INVALID_ID || types.ReadString(ownerDef.packageName) == "std.core")
}

private func IsArenaGetOrThrow(arena: ChirFuncArena, expr: ExprId, callee: Array<Bool>): Bool {
    let kind = ArenaKind(arena, expr)
    return (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && arena.FirstSuccessor(expr) == 2 &&
        callee[ArenaIndexOfValue(arena.Operand(expr, 0))]
}

private class ArenaGetOrThrowFlow <: ArenaLocalFlow {
    private let editor: ArenaLocalEdits
    private let slots: Array<Int64>
    private let slotMutable: Array<Bool>
    private let callee: Array<Bool>
    private let removed = ArrayList<ExprId>()

    init(editor: ArenaLocalEdits, slots: Array<Int64>, slotMutable: Array<Bool>, callee: Array<Bool>, width: Int64) {
        super(editor.arena, width)
        this.editor = editor
        this.slots = slots
        this.slotMutable = slotMutable
        this.callee = callee
    }

    func Run(): Int64 {
        RunFlow()
        for (expr in removed) {
            if (arena.IsTerminator(expr)) { editor.RemoveTry(expr, false) }
            else { editor.Remove(expr) }
        }
        return removed.size
    }

    private func InvalidateMutable(): Unit {
        for (i in 0..slotMutable.size) {
            if (slotMutable[i]) { state[i] = ARENA_NO_FACT }
        }
    }

    protected override func PrepareLambda(owner: ExprId): Unit {
        let _ = owner
        InvalidateMutable()
    }

    protected override func Transfer(expr: ExprId, replay: Bool): Unit {
        if (IsArenaGetOrThrow(arena, expr, callee)) {
            let slot = slots[ArenaIndexOfValue(arena.Operand(expr, 1))]
            if (slot < 0) { return }
            let previous = state[slot]
            if (replay && previous != ARENA_NO_FACT && previous != expr) {
                editor.Replace(arena.ReadExpr(expr).result, arena.ReadExpr(previous).result)
                removed.add(expr)
            }
            if (previous == ARENA_NO_FACT && !arena.IsTerminator(expr)) { state[slot] = expr }
            return
        }
        match (ArenaKind(arena, expr)) {
            case ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME |
                ExprKind.APPLY | ExprKind.TRY_APPLY |
                ExprKind.INVOKE | ExprKind.TRY_INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC |
                ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC | ExprKind.SPAWN | ExprKind.TRY_SPAWN |
                ExprKind.VARRAY_BUILDER => InvalidateMutable()
            case ExprKind.INLINE_ASM =>
                let flags = arena.WordAt(arena.Payload(expr), 2)
                if ((flags & (INLINE_ASM_FLAG_NOMEM | INLINE_ASM_FLAG_READONLY)) == 0) {
                    InvalidateMutable()
                }
            case _ => ()
        }
    }

    // The legacy domain keys on the argument's value identity. Stores and
    // unrelated calls do not alter those facts. A TryApply adds a fact only on
    // its normal edge and the error edge keeps the incoming state.
    protected override func EdgeFact(term: ExprId, successor: UInt32): (Int64, ExprId) {
        if (successor == 0 && IsArenaGetOrThrow(arena, term, callee) && arena.IsTerminator(term)) {
            let slot = slots[ArenaIndexOfValue(arena.Operand(term, 1))]
            if (slot >= 0 && state[slot] == ARENA_NO_FACT) { return (slot, term) }
        }
        return (-1, ARENA_NO_FACT)
    }
}
