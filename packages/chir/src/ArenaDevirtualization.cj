package cjcj::chir

import std.collection.*
import cjcj::utils.OverflowStrategy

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

func ArenaOptSubstitute(types: ChirTypeArena, id: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
    if (let Some(mapped) <- bindings.get(id)) { return mapped }
    if (id == ARENA_INVALID_ID) { return id }
    let row = types.ReadType(id)
    if (row.argLen == 0) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
        ArenaOptSubstitute(types, types.TypeArgument(id, UInt32(i)), bindings)
    })
    for (i in 0..row.argLen) {
        if (args[Int64(i)] != types.TypeArgument(id, i)) { return types.InternType(row, args) }
    }
    return id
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
    words: Array<UInt64>): ExprId {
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
    let created = if (next == ARENA_INVALID_ID) {
        body.AppendExpr(block, kind, operands, result: result, payload: words, loc: row.packedLoc)
    } else {
        body.InsertBefore(next, kind, operands, result: result, payload: words, loc: row.packedLoc)
    }
    if (uses != 0) { body.ReplaceUses(temp, result) }
    ArenaOptCopyExprInfo(body, created, low, high, annotations)
    return created
}

private struct ArenaDispatchSlot {
    let owner: DefId
    let offset: UInt64
    let name: StrId
    let staticCall: Bool

    init(owner: DefId, offset: UInt64, name: StrId, staticCall: Bool) {
        this.owner = owner
        this.offset = offset
        this.name = name
        this.staticCall = staticCall
    }
}

class ArenaDispatchTables {
    private let types: ChirTypeArena
    // Bucket vtables by nominal parent, with scalar definition/table pairs.
    private let tables: Array<ArrayList<(DefId, UInt32)>>

    init(types: ChirTypeArena) {
        this.types = types
        tables = Array<ArrayList<(DefId, UInt32)>>(Int64(types.DefinitionCount()),
            { _ => ArrayList<(DefId, UInt32)>() })
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            for (i in 0..def.vtables.len) {
                let table = types.DeclarationIdAt(def.vtables, i)
                let parent = Definition(types.ReadVTable(table).parent)
                if (parent != ARENA_INVALID_ID) { tables[Int64(parent)].add((id, table)) }
            }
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
        let name = if (overflow == 0 || fn.sourceName == ARENA_INVALID_ID) { fn.sourceName } else {
            types.strings.Intern(OverflowStrategyPrefix(FromOverflowIndex(overflow)) + types.ReadString(fn.sourceName))
        }
        if (body.WordAt(payload, 3) != 0) {
            return Some(ArenaDispatchSlot(fn.owner, body.WordAt(payload, 4), name, staticCall))
        }
        for ((def, table) in tables[Int64(fn.owner)]) {
            if (def != fn.owner) { continue }
            let methods = types.ReadVTable(table).methods
            for (i in 0..methods.len) {
                let row = types.ReadVirtualMethod(types.DeclarationIdAt(methods, i))
                if (row.implementation == callee && (name == ARENA_INVALID_ID || name == row.name) &&
                    ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.STATIC) == staticCall) {
                    return Some(ArenaDispatchSlot(fn.owner, UInt64(i), name, staticCall))
                }
            }
        }
        return None
    }

    private func Method(table: ArenaVTableSlot, slot: ArenaDispatchSlot): FuncId {
        if (slot.offset >= UInt64(table.methods.len)) { return ARENA_INVALID_ID }
        let row = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, UInt32(slot.offset)))
        if ((slot.name != ARENA_INVALID_ID && row.name != slot.name) ||
            ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.STATIC) != slot.staticCall) { return ARENA_INVALID_ID }
        let target = row.implementation
        if (target == ARENA_INVALID_ID) { return target }
        let declaration = types.ReadFunction(target)
        if (!declaration.defined && ArenaOptAttr(declaration.attrBits, declaration.attrHigh, Attribute.ABSTRACT)) {
            return ARENA_INVALID_ID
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
        closedWorld: Bool, packageName: String): (FuncId, ChirTypeId) {
        let slot = Slot(body, expr) ?? return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        let receiver = if (concrete == ARENA_INVALID_ID) { declared } else { concrete }
        let owner = Definition(receiver)
        if (owner == ARENA_INVALID_ID) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
        let parentHint = ArenaOptStripRefs(types, UInt32(body.WordAt(body.Payload(expr), 1)))
        let expectedParent = if (Definition(parentHint) == slot.owner) { parentHint } else if (
            Definition(declared) == slot.owner) { declared } else { ARENA_INVALID_ID }
        if (!slot.staticCall && !ReceiverSubtype(receiver, declared)) {
            return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        }
        if (concrete != ARENA_INVALID_ID || ArenaOptFinal(types, receiver)) {
            return (ExactTarget(slot, receiver, expectedParent), receiver)
        }
        let base = types.ReadDefinition(owner)
        if (!IsClosed(base, closedWorld, packageName) || types.ReadType(receiver).argLen != 0) {
            return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        }
        // A missing implementation on any concrete subtype makes the result
        // inconclusive. The generic subtype set needs instantiated parents.
        var target = ARENA_INVALID_ID
        var thisType = ARENA_INVALID_ID
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            if (!IsSubtype(id, owner)) { continue }
            if (!ArenaOptFinal(types, def.typeId) && !IsClosed(def, closedWorld, packageName)) {
                return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            }
            if (def.isInterface || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) { continue }
            if (def.typeId == ARENA_INVALID_ID || def.genericParams.len != 0) {
                return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            }
            let method = ExactTarget(slot, def.typeId, expectedParent)
            if (method == ARENA_INVALID_ID || (target != ARENA_INVALID_ID && method != target)) {
                return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            }
            if (target == ARENA_INVALID_ID) {
                let targetDef = types.ReadFunction(method).owner
                thisType = if (targetDef == ARENA_INVALID_ID) { receiver } else { types.ReadDefinition(targetDef).typeId }
            }
            if (!slot.staticCall && !ReceiverSubtype(def.typeId, thisType)) {
                return (ARENA_INVALID_ID, ARENA_INVALID_ID)
            }
            target = method
        }
        return (target, thisType)
    }

    // Compare instantiated parent types. A matching definition alone does
    // not prove that e.g. Base<Int64>& can pass as Base<Bool>&.
    func ReceiverSubtype(child: ChirTypeId, parent: ChirTypeId): Bool {
        if (child == parent) { return true }
        if (!ArenaOptKind(types, child, TypeKind.TYPE_CLASS) ||
            !ArenaOptKind(types, parent, TypeKind.TYPE_CLASS)) { return false }
        let seen = HashSet<ChirTypeId>([child])
        let work = ArrayList<ChirTypeId>([child])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            let id = Definition(current)
            if (id == ARENA_INVALID_ID) { continue }
            let def = types.ReadDefinition(id)
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            if (!ArenaOptBind(types, def.typeId, current, bindings)) { continue }
            let parents = ArrayList<ChirTypeId>([def.superClass])
            for (i in 0..def.parents.len) { parents.add(types.DeclarationIdAt(def.parents, i)) }
            for (raw in parents) {
                if (raw == ARENA_INVALID_ID) { continue }
                let instantiated = ArenaOptSubstitute(types, raw, bindings)
                if (instantiated == parent) { return true }
                if (seen.add(instantiated)) { work.add(instantiated) }
            }
        }
        return false
    }

    private func IsClosed(def: DefSlot, closedWorld: Bool, packageName: String): Bool {
        def.packageName != ARENA_INVALID_ID && types.ReadString(def.packageName) == packageName &&
            (closedWorld || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE))
    }

    private func IsSubtype(child: DefId, parent: DefId): Bool {
        if (child == parent) { return true }
        let seen = HashSet<DefId>([child])
        let work = ArrayList<DefId>([child])
        while (!work.isEmpty()) {
            let def = types.ReadDefinition(work.remove(at: work.size - 1))
            let superDef = Definition(def.superClass)
            if (superDef == parent) { return true }
            if (superDef != ARENA_INVALID_ID && seen.add(superDef)) { work.add(superDef) }
            for (span in [def.parents, def.extendInterfaces]) {
                for (i in 0..span.len) {
                    let id = Definition(types.DeclarationIdAt(span, i))
                    if (id == parent) { return true }
                    if (id != ARENA_INVALID_ID && seen.add(id)) { work.add(id) }
                }
            }
        }
        return false
    }

    private func ExactTarget(slot: ArenaDispatchSlot, receiver: ChirTypeId, expectedParent: ChirTypeId): FuncId {
        let receiverDef = Definition(receiver)
        var target = ARENA_INVALID_ID
        for ((id, tableId) in tables[Int64(slot.owner)]) {
            let def = types.ReadDefinition(id)
            let extended = def.extendedType
            if (id != receiverDef && (extended == ARENA_INVALID_ID || Definition(extended) != receiverDef)) {
                continue
            }
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            let pattern = if (extended == ARENA_INVALID_ID) { def.typeId } else { extended }
            if (pattern != ARENA_INVALID_ID && !ArenaOptBind(types, pattern, receiver, bindings)) { continue }
            let table = types.ReadVTable(tableId)
            if (expectedParent != ARENA_INVALID_ID &&
                ArenaOptSubstitute(types, table.parent, bindings) != expectedParent) { continue }
            let found = Method(table, slot)
            if (found == ARENA_INVALID_ID) { continue }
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

public class ArenaDevirtualization {
    public static func RunOnPackage(pkg: ChirArenaPackage, closedWorld!: Bool = false): Int64 {
        let tables = ArenaDispatchTables(pkg.typeArena)
        var changed = 0i64
        for (id in 0..pkg.typeArena.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { changed += Run(body, tables, closedWorld, pkg.name) }
        }
        if (changed != 0) { pkg.RebuildGlobalUses() }
        return changed
    }

    private static func Run(body: ChirFuncArena, tables: ArenaDispatchTables, closedWorld: Bool,
        packageName: String): Int64 {
        let calls = ArrayList<ExprId>()
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaOptDispatch(ArenaExprKind(body.ReadExpr(expr).kind))) { calls.add(expr) }
        }
        if (calls.isEmpty()) { return 0 }
        let analysis = ArenaTypeAnalysis(body)
        var changed = 0i64
        for (expr in calls) {
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            let staticCall = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
            let value = body.Operand(expr, 1)
            let base = ArenaOptStripRefs(body.Types(), body.ReadValue(value).typeId)
            let concrete = if (!staticCall) { analysis.ConcreteType(value) } else {
                let def = body.ReadValue(value).defExpr
                if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.GET_RTTI_STATIC) {
                    continue
                }
                ArenaOptStripRefs(body.Types(), UInt32(body.WordAt(body.Payload(def), 0)))
            }
            let (callee, receiver) = tables.Resolve(body, expr, concrete, base, closedWorld, packageName)
            if (callee == ARENA_INVALID_ID) { continue }
            if (Rewrite(body, expr, callee, receiver, staticCall, changed == 0, tables)) { changed++ }
        }
        if (changed != 0) {
            body.Freeze(verify: true)
            body.Unfreeze()
        }
        return changed
    }

    private static func Rewrite(body: ChirFuncArena, expr: ExprId, target: FuncId, receiver: ChirTypeId,
        staticCall: Bool, firstEdit: Bool, tables: ArenaDispatchTables): Bool {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        let fn = types.ReadFunction(target)
        if (fn.signature == ARENA_INVALID_ID) { return false }
        let sig = types.ReadType(fn.signature)
        let words = ArenaOptWords(body, expr)
        let generics = ArenaSpan.Unpack(words[0])
        let firstArg = if (staticCall) { 2u32 } else { 1u32 }
        let dataEnd = body.FirstSuccessor(expr)
        if (sig.argLen != dataEnd - firstArg + 1 || generics.len != fn.genericParams.len) { return false }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..generics.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = body.IdAt(generics, i)
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 && !ArenaOptBind(types, pattern, receiver, bindings)) { return false }
        }
        let result = body.ReadExpr(expr).result
        for (i in firstArg..dataEnd) {
            let actual = body.ReadValue(body.Operand(expr, i)).typeId
            let expected = types.TypeArgument(fn.signature, i - firstArg)
            if ((staticCall || i != firstArg) &&
                ArenaOptSubstitute(types, expected, bindings) != actual) { return false }
        }
        let expectedRet = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, sig.argLen - 1), bindings)
        if (result != ARENA_INVALID_ID && body.ReadValue(result).typeId != expectedRet) { return false }
        var castTo = ARENA_INVALID_ID
        if (!staticCall) {
            let actual = body.ReadValue(body.Operand(expr, 1)).typeId
            let expected = ArenaOptSubstitute(types, types.TypeArgument(fn.signature, 0), bindings)
            if (actual != expected) {
                let actualRef = ArenaOptKind(types, actual, TypeKind.TYPE_REFTYPE)
                let expectedRef = ArenaOptKind(types, expected, TypeKind.TYPE_REFTYPE)
                let actualBase = if (actualRef) { types.TypeArgument(actual, 0) } else { actual }
                let expectedBase = if (expectedRef) { types.TypeArgument(expected, 0) } else { expected }
                if (actualRef != expectedRef || !ArenaOptKind(types, actualBase, TypeKind.TYPE_CLASS) ||
                    !ArenaOptKind(types, expectedBase, TypeKind.TYPE_CLASS) ||
                    !tables.ReceiverSubtype(receiver, expectedBase)) { return false }
                castTo = expected
            }
        }
        if (firstEdit) { body.Unfreeze() }
        let callee = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: target)
        let args = ArrayList<ValId>([callee])
        for (i in firstArg..body.OperandCount(expr)) { args.add(body.Operand(expr, i)) }
        if (castTo != ARENA_INVALID_ID) {
            let converted = body.CreateValue(ARENA_LOCAL, castTo)
            body.InsertBefore(expr, ExprKind.CLASS_STATIC_CAST, [args[1]], result: converted,
                loc: body.ReadExpr(expr).packedLoc)
            args[1] = converted
        }
        let kind = if (body.IsTerminator(expr)) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
        ArenaOptRewrite(body, expr, kind, args.toArray(), [words[0], UInt64(receiver), 0u64])
        return true
    }
}
