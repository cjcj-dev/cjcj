package cjcj::chir

import std.collection.*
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

    private let subtypesByOwner: Array<ArrayList<DefId>>
    private let exactTables = HashMap<UInt64, ArrayList<(DefId, UInt32)>>()

    private let receiverSubtypes = HashMap<UInt64, Bool>()
    private let receiverMutex = Mutex()

    init(types: ChirTypeArena, forResolution!: Bool = false) {
        this.types = types
        tables = Array<ArrayList<(DefId, UInt32)>>(Int64(types.DefinitionCount()),
            { _ => ArrayList<(DefId, UInt32)>() })
        subtypesByOwner = Array<ArrayList<DefId>>(if (forResolution) { tables.size } else { 0 }, { _ => ArrayList<DefId>() })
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
                }
            }
        }
        if (forResolution) { IndexSubtypes() }
    }

    private func IndexTable(owner: DefId, receiver: DefId, id: DefId, table: UInt32): Unit {
        let key = (UInt64(owner) << 32) | UInt64(receiver)
        if (!exactTables.contains(key)) { exactTables[key] = ArrayList<(DefId, UInt32)>() }
        exactTables[key].add((id, table))
    }

    private func IndexSubtypes(): Unit {
        let count = Int64(types.DefinitionCount())
        let parents = Array<ArrayList<DefId>>(count, { i =>
            let def = types.ReadDefinition(UInt32(i))
            let direct = ArrayList<DefId>()
            let base = Definition(def.superClass)
            if (base != ARENA_INVALID_ID) { direct.add(base) }
            for (span in [def.parents, def.extendInterfaces]) {
                for (j in 0..span.len) {
                    let parent = Definition(types.DeclarationIdAt(span, j))
                    if (parent != ARENA_INVALID_ID) { direct.add(parent) }
                }
            }
            direct
        })
        let seen = Array<DefId>(count, repeat: ARENA_INVALID_ID)
        let work = ArrayList<DefId>()
        // Append in declaration order. The child ID doubles as the visit stamp.
        for (child in 0..types.DefinitionCount()) {
            work.add(child)
            while (!work.isEmpty()) {
                let owner = work.remove(at: work.size - 1)
                if (seen[Int64(owner)] == child) { continue }
                seen[Int64(owner)] = child
                subtypesByOwner[Int64(owner)].add(child)
                for (parent in parents[Int64(owner)]) { work.add(parent) }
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
        closedWorld: Bool, packageName: StrId): (FuncId, ChirTypeId) {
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
        for (id in subtypesByOwner[Int64(owner)]) {
            let def = types.ReadDefinition(id)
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
        let key = (UInt64(child) << 32) | UInt64(parent)
        synchronized(receiverMutex) {
            if (let Some(cached) <- receiverSubtypes.get(key)) { return cached }
            let found = IsInstantiatedSubtype(child, parent)
            receiverSubtypes[key] = found
            return found
        }
    }

    private func IsInstantiatedSubtype(child: ChirTypeId, parent: ChirTypeId): Bool {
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

    private func IsClosed(def: DefSlot, closedWorld: Bool, packageName: StrId): Bool {
        def.packageName == packageName &&
            (closedWorld || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE))
    }

    private func ExactTarget(slot: ArenaDispatchSlot, receiver: ChirTypeId, expectedParent: ChirTypeId): FuncId {
        let receiverDef = Definition(receiver)
        var target = ARENA_INVALID_ID
        let key = (UInt64(slot.owner) << 32) | UInt64(receiverDef)
        let candidates = exactTables.get(key) ?? return target
        for ((id, tableId) in candidates) {
            let def = types.ReadDefinition(id)
            let extended = def.extendedType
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
    public static func RunOnPackage(pkg: ChirArenaPackage, closedWorld!: Bool = false,
        jobs!: Int64 = Int64(GetHardwareConcurrency())): Int64 {
        let (changed, _) = RunOnPackageWithCandidates(pkg, closedWorld: closedWorld, jobs: jobs)
        return changed
    }

    public static func RunOnPackageWithCandidates(pkg: ChirArenaPackage, instantiatedOnly!: Bool = false,
        closedWorld!: Bool = false, jobs!: Int64 = Int64(GetHardwareConcurrency())): (Int64, Bool) {
        let tables = ArenaDispatchTables(pkg.typeArena, forResolution: true)
        let name = pkg.typeArena.strings.Intern(pkg.name)
        let counts = Array<Option<Int64>>(Int64(pkg.typeArena.FunctionCount()), repeat: None)
        ArenaForEachFunction(pkg, jobs, { id, body =>
            if (instantiatedOnly) {
                let fn = pkg.typeArena.ReadFunction(id)
                if (!ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.GENERIC_INSTANTIATED)) {
                    if (fn.owner == ARENA_INVALID_ID) { return }
                    let owner = pkg.typeArena.ReadDefinition(fn.owner)
                    if (!ArenaOptAttr(owner.attrBits, owner.attrHigh, Attribute.GENERIC_INSTANTIATED)) { return }
                }
            }
            counts[Int64(id)] = Run(body, tables, closedWorld, name)
        })
        var changed = 0i64
        var hadCandidates = false
        for (count in counts) {
            if (let Some(n) <- count) {
                hadCandidates = true
                changed += n
            }
        }
        if (changed != 0) { pkg.RebuildGlobalUses() }
        return (changed, hadCandidates)
    }

    private static func Run(body: ChirFuncArena, tables: ArenaDispatchTables, closedWorld: Bool,
        packageName: StrId): Option<Int64> {
        let calls = ArrayList<ExprId>()
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ArenaOptDispatch(ArenaExprKind(body.ReadExpr(expr).kind))) { calls.add(expr) }
        }
        if (calls.isEmpty()) { return None }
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
            body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
            body.Unfreeze()
        }
        return Some(changed)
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
