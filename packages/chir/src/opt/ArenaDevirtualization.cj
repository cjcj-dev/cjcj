package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.OptRemarks
import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sort.sort
import std.sync.Mutex
import cjcj::utils.OverflowStrategy
import cjcj::option.{GetHardwareConcurrency, OptimizationLevel}

func ArenaPackageSymbolTag(packageName: String): String {
    let hex = "0123456789abcdef".toArray()
    let out = StringBuilder()
    for (b in packageName.toArray()) {
        let isUpper = b >= 65u8 && b <= 90u8
        let isLower = b >= 97u8 && b <= 122u8
        let isDigit = b >= 48u8 && b <= 57u8
        if (isUpper || isLower || isDigit) {
            out.append(Rune(UInt32(b)))
        } else {
            out.append("_")
            out.append(Rune(UInt32(hex[Int64(b >> 4)])))
            out.append(Rune(UInt32(hex[Int64(b & 15u8)])))
        }
    }
    return out.toString()
}

func ArenaOptFixInstantiatedCast(types: ChirTypeArena, body: ChirFuncArena, expr: ExprId, kind: ExprKind,
    clonedSlot!: ValId = ARENA_INVALID_ID): ValId {
    if (body.IsDeleted(expr)) { return clonedSlot }
    var operand = body.Operand(expr, 0)
    let result = body.ReadExpr(expr).result
    let from = body.ReadValue(operand).typeId
    let to = body.ReadValue(result).typeId
    if (IsGenericRelated(types, if (kind == ExprKind.CAST_TO_GENERIC) { to } else { from }) &&
        !(kind == ExprKind.CAST_TO_CONCRETE && ArenaCastToConcreteNeedsBoxing(types, from, to))) {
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
    let (replacement, load) = ArenaCastKind(types, from, to)
    if (load) {
        let loaded = body.CreateValue(ARENA_LOCAL, StripRef(types, from))
        body.InsertBefore(expr, ExprKind.LOAD, [operand], result: loaded, loc: body.ReadExpr(expr).packedLoc)
        operand = loaded
    }
    if (kind == ExprKind.CLASS_STATIC_CAST && replacement == ExprKind.CLASS_STATIC_CAST) { return clonedSlot }
    let payload: Array<UInt64> = if (replacement == ExprKind.NUMERIC_CAST) { [0u64] } else { [] }
    ArenaOptRewrite(body, expr, replacement, [operand], payload)
    return clonedSlot
}

/**
 * S<T> is already a value type even while T is generic. Converting it to a reference type
 * (a class or a Box) must box the value instead of retaining CastToConcrete.
 */
func ArenaCastToConcreteNeedsBoxing(types: ChirTypeReader, from: ChirTypeId, to: ChirTypeId): Bool {
    if (from == ARENA_INVALID_ID || to == ARENA_INVALID_ID || ArenaOptRefDepth(types, to) == 0) { return false }
    let toBase = StripAllRefs(types, to)
    // Only bypass the generic guard when the rewrite really produces a Box.
    return IsValueType(types, StripAllRefs(types, from)) &&
        (ArenaTypeIs(types, toBase, TypeKind.TYPE_CLASS) || ArenaTypeIs(types, toBase, TypeKind.TYPE_BOXTYPE)) &&
        ArenaCastKind(types, from, to)[0] == ExprKind.BOX
}

private func ArenaOptGeneric(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    if (ArenaOptKind(types, id, TypeKind.TYPE_GENERIC) || ArenaOptKind(types, id, TypeKind.TYPE_THIS)) { return true }
    for (i in 0..types.ReadType(id).argLen) {
        if (ArenaOptGeneric(types, types.TypeArgument(id, i))) { return true }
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

struct ArenaGuardArm {
    let concrete: ChirTypeId
    let target: FuncId

    init(concrete: ChirTypeId, target: FuncId) {
        this.concrete = concrete
        this.target = target
    }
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
            // Keep the same order for tie handling and type interning.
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
        let dispatch = ArenaCallPayload(body, payload)
        let overflow = dispatch.overflow
        var name = fn.sourceName
        var overflowName: Option<String> = None
        if (overflow != 0 && name != ARENA_INVALID_ID) {
            let spelling = OverflowStrategyPrefix(FromOverflowIndex(overflow)) + types.ReadString(name)
            // Read-only devirtualization can match the spelling directly. The
            // writable call-graph path retains its interned dispatch names.
            if (types.IsReadOnly()) { overflowName = Some(spelling) }
            else { name = types.strings.Intern(spelling) }
        }
        if (let Some(offset) <- dispatch.virtualOffset) {
            return Some(ArenaDispatchSlot(fn.owner, offset, name, overflowName, staticCall))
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
        let parentHint = ArenaOptValueType(types, ArenaCallPayload(body, body.Payload(expr)).receiver)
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
        let fixed = NonOverridableTarget(slot, receiver, base, expectedParent, closedWorld)
        let fixedSelf = DeclaringReceiver(fixed, receiver)
        if (fixedSelf != ARENA_INVALID_ID) { return (fixed, fixedSelf) }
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
        // An open-world proof from a public sealed root may sit in a body that
        // importers inline, so it must not name a private method or class
        // (the same rule GuardTargets applies to open-world guards).
        let sealedProof = !closedWorld && !ArenaOptAttr(base.attrBits, base.attrHigh, Attribute.PRIVATE)
        if (sealedProof && target != ARENA_INVALID_ID && IsPrivateTarget(target)) {
            return (ARENA_INVALID_ID, ARENA_INVALID_ID)
        }
        return (target, thisType)
    }

    // Sema rejects an override of a class member that is not `open`
    // (StructInheritanceChecker, sema_cannot_override), in every package. The
    // method an open class dispatches to is therefore final for all of its
    // subclasses once it is itself non-open, even in open world. Interface
    // defaults and extension members do not follow that rule, `static` members
    // can be redefined, and the other part of a CJMP declaration may differ.
    private func NonOverridableTarget(slot: ArenaDispatchSlot, receiver: ChirTypeId, base: DefSlot,
        expectedParent: ChirTypeId, closedWorld: Bool): FuncId {
        if (slot.staticCall || !IsPlainClass(base) || ArenaOptGeneric(types, receiver)) { return ARENA_INVALID_ID }
        let method = ExactTarget(slot, receiver, expectedParent)
        if (method == ARENA_INVALID_ID) { return method }
        let fn = types.ReadFunction(method)
        let has = { attr: Attribute => ArenaOptAttr(fn.attrBits, fn.attrHigh, attr) }
        if (fn.owner == ARENA_INVALID_ID || !IsPlainClass(types.ReadDefinition(fn.owner)) ||
            !has(Attribute.FINAL) || !(has(Attribute.PUBLIC) || has(Attribute.PROTECTED)) ||
            has(Attribute.VIRTUAL) || has(Attribute.ABSTRACT) || has(Attribute.STATIC) ||
            has(Attribute.FOREIGN) || has(Attribute.COMMON) || has(Attribute.SPECIFIC)) { return ARENA_INVALID_ID }
        // As for a sealed proof, the caller's body may be inlined by importers.
        return if (!closedWorld && IsPrivateTarget(method)) { ARENA_INVALID_ID } else { method }
    }

    private func IsPlainClass(def: DefSlot): Bool {
        !def.isInterface && def.extendedType == ARENA_INVALID_ID && ArenaOptKind(types, def.typeId, TypeKind.TYPE_CLASS) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.FOREIGN) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.COMMON) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.SPECIFIC)
    }

    private func IsPrivateTarget(method: FuncId): Bool {
        let fn = types.ReadFunction(method)
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PRIVATE)) { return true }
        if (fn.owner == ARENA_INVALID_ID) { return false }
        let def = types.ReadDefinition(fn.owner)
        return ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE)
    }

    // Only specialize small, local families. The original dispatch handles
    // the base class itself and any receiver outside the exact leaf guards.
    // Closed world: up to four final local leaves. Open world (Graal-style
    // guarded monomorphic devirtualization): exactly one visible concrete leaf;
    // other packages may add subtypes, so the exact TypeInfo guard plus the
    // untouched INVOKE/TRY_INVOKE fallback is what keeps it sound, and the leaf need not
    // be final. Its class and method must not be private, because the guarded
    // body may be exported and inlined by importers. Interface roots use the
    // per-implementor rule in InterfaceGuardTargets instead.
    func GuardTargets(body: ChirBodyReader, expr: ExprId, packageName: StrId,
        closedWorld: Bool, hot: Bool, pkg: ChirArenaPackage): (ArrayList<ArenaGuardArm>, Bool) {
        let empty = ArrayList<ArenaGuardArm>()
        let receiver = body.ReadValue(body.Operand(expr, 1)).typeId
        if (!ArenaOptKind(types, receiver, TypeKind.TYPE_REFTYPE)) { return (empty, false) }
        let base = types.TypeArgument(receiver, 0)
        if (!ArenaOptKind(types, base, TypeKind.TYPE_CLASS)) { return (empty, false) }
        let owner = Definition(base)
        if (owner == ARENA_INVALID_ID) { return (empty, false) }
        let root = types.ReadDefinition(owner)
        if (root.isInterface) {
            return (InterfaceGuardTargets(body, expr, packageName, closedWorld, base, root, hot, pkg), false)
        }
        if (types.ReadType(base).argLen != 0) { return (empty, false) }
        if (root.packageName != packageName || root.genericParams.len != 0 ||
            root.extendedType != ARENA_INVALID_ID) { return (empty, false) }
        let slot = Slot(body, expr) ?? return (empty, false)
        let call = ArenaCallPayload(body, body.Payload(expr))
        if (slot.owner != owner || ArenaOptValueType(types, call.receiver) != base ||
            call.typeArgs.len != 0) { return (empty, false) }
        let targets = ArrayList<ArenaGuardArm>()
        let limit = if (closedWorld) { 4 } else { 1 }
        var allIntermediatePlainLocal = true
        for (id in SubtypesOf(owner)) {
            let def = types.ReadDefinition(id)
            if (id == owner || def.isInterface || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) {
                if (id != owner && (def.isInterface || !IsPlainClass(def) ||
                    ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED) ||
                    def.packageName != packageName || def.genericParams.len != 0)) {
                    allIntermediatePlainLocal = false
                }
                continue
            }
            if (targets.size == limit || def.packageName != packageName || def.extendedType != ARENA_INVALID_ID ||
                def.genericParams.len != 0 || (closedWorld && !ArenaOptFinal(types, def.typeId))) {
                return (empty, false)
            }
            if (!closedWorld && ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE)) { return (empty, false) }
            let method = ExactTarget(slot, def.typeId, base)
            if (method == ARENA_INVALID_ID) { return (empty, false) }
            let fn = types.ReadFunction(method)
            if (!closedWorld && (fn.packageName != packageName ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PRIVATE))) { return (empty, false) }
            if (!fn.defined || fn.owner != id || fn.genericParams.len != 0 ||
                fn.signature == ARENA_INVALID_ID || UInt64(fn.signature) >= UInt64(types.TypeCount()) ||
                !ArenaOptKind(types, fn.signature, TypeKind.TYPE_FUNC) ||
                types.ReadType(fn.signature).argLen != body.FirstSuccessor(expr)) {
                return (empty, false)
            }
            // Require an identical call ABI except for the guarded downcast.
            let self = types.TypeArgument(fn.signature, 0)
            if (!ArenaOptKind(types, self, TypeKind.TYPE_REFTYPE) || types.TypeArgument(self, 0) != def.typeId) {
                return (empty, false)
            }
            for (i in 2u32..body.FirstSuccessor(expr)) {
                if (body.ReadValue(body.Operand(expr, i)).typeId != types.TypeArgument(fn.signature, i - 1)) {
                    return (empty, false)
                }
            }
            let result = body.ReadExpr(expr).result
            if (result == ARENA_INVALID_ID ||
                body.ReadValue(result).typeId != types.TypeArgument(fn.signature, body.FirstSuccessor(expr) - 1)) {
                return (empty, false)
            }
            targets.add(ArenaGuardArm(def.typeId, method))
        }
        // In a closed-world executable, an abstract local plain class cannot be
        // instantiated directly; when every concrete subclass is covered by a
        // guard arm, the last arm is unconditional and needs no fallback INVOKE.
        let exhaustive = closedWorld && targets.size >= 2 && IsPlainClass(root) &&
            !ArenaOptAttr(root.attrBits, root.attrHigh, Attribute.IMPORTED) &&
            ArenaOptAttr(root.attrBits, root.attrHigh, Attribute.ABSTRACT) &&
            allIntermediatePlainLocal
        return (targets, exhaustive)
    }

    // Build exhaustive guard arms for a receiver proven to belong to a closed
    // set of 2..4 concrete classes (for example, elements of a non-escaping
    // local RawArray). Every leaf must resolve with compatible call ABI.
    func ExactSetGuardTargets(body: ChirBodyReader, expr: ExprId, elemTypes: Array<ChirTypeId>,
        packageName: StrId, closedWorld: Bool, subtypes: HashMap<UInt64, Bool>): ArrayList<ArenaGuardArm> {
        let empty = ArrayList<ArenaGuardArm>()
        if (elemTypes.size < 2 || elemTypes.size > 4) { return empty }
        let receiver = body.ReadValue(body.Operand(expr, 1)).typeId
        if (!ArenaOptKind(types, receiver, TypeKind.TYPE_REFTYPE)) { return empty }
        let declaredBase = types.TypeArgument(receiver, 0)
        let slot = Slot(body, expr) ?? return empty
        if (slot.staticCall) { return empty }
        let call = ArenaCallPayload(body, body.Payload(expr))
        if (call.typeArgs.len != 0) { return empty }
        let parentHint = ArenaOptValueType(types, call.receiver)
        let expectedParent = if (Definition(parentHint) == slot.owner) { parentHint } else if (
            Definition(declaredBase) == slot.owner) { declaredBase } else { return empty }
        let arity = body.FirstSuccessor(expr)
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID || arity < 2) { return empty }
        let targets = ArrayList<ArenaGuardArm>()
        for (leafTy in elemTypes) {
            if (!ArenaOptKind(types, leafTy, TypeKind.TYPE_CLASS) || types.ReadType(leafTy).argLen != 0) {
                return empty
            }
            let leafDefId = Definition(leafTy)
            if (leafDefId == ARENA_INVALID_ID) { return empty }
            let leafDef = types.ReadDefinition(leafDefId)
            if (leafDef.isInterface || ArenaOptAttr(leafDef.attrBits, leafDef.attrHigh, Attribute.ABSTRACT) ||
                !ArenaCachedSubtype(types, leafTy, declaredBase, subtypes)) {
                return empty
            }
            if (!closedWorld && (leafDef.packageName != packageName ||
                ArenaOptAttr(leafDef.attrBits, leafDef.attrHigh, Attribute.PRIVATE))) {
                return empty
            }
            let method = ExactTarget(slot, leafTy, expectedParent)
            if (method == ARENA_INVALID_ID) { return empty }
            let fn = types.ReadFunction(method)
            if (!closedWorld && (fn.packageName != packageName ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PRIVATE))) {
                return empty
            }
            if (!fn.defined || fn.owner == ARENA_INVALID_ID || fn.genericParams.len != 0 ||
                fn.signature == ARENA_INVALID_ID || UInt64(fn.signature) >= UInt64(types.TypeCount()) ||
                !ArenaOptKind(types, fn.signature, TypeKind.TYPE_FUNC) ||
                types.ReadType(fn.signature).argLen != arity) {
                return empty
            }
            let self = types.TypeArgument(fn.signature, 0)
            if (!ArenaOptKind(types, self, TypeKind.TYPE_REFTYPE)) { return empty }
            let selfClass = types.TypeArgument(self, 0)
            if (!ArenaOptKind(types, selfClass, TypeKind.TYPE_CLASS) ||
                !ArenaCachedSubtype(types, leafTy, selfClass, subtypes)) {
                return empty
            }
            if (body.ReadValue(result).typeId != types.TypeArgument(fn.signature, arity - 1)) { return empty }
            for (i in 2u32..arity) {
                if (body.ReadValue(body.Operand(expr, i)).typeId != types.TypeArgument(fn.signature, i - 1)) {
                    return empty
                }
            }
            targets.add(ArenaGuardArm(leafTy, method))
        }
        return targets
    }

    // Each arm tests exact TypeInfo equality. Even for a closed build, retain
    // INVOKE for other packages, boxed values, defaults and conditional extensions.
    // In loops allow a wider PIC, including non-final receivers and public imports.
    private func InterfaceGuardTargets(body: ChirBodyReader, expr: ExprId, packageName: StrId,
        closedWorld: Bool, base: ChirTypeId, root: DefSlot, hot: Bool, pkg: ChirArenaPackage): ArrayList<ArenaGuardArm> {
        let empty = ArrayList<ArenaGuardArm>()
        let owner = Definition(base)
        if (root.extendedType != ARENA_INVALID_ID || root.genericParams.len != types.ReadType(base).argLen ||
            (root.genericParams.len != 0 && (!hot || ArenaOptGeneric(types, base)))) { return empty }
        let slot = Slot(body, expr) ?? return empty
        let call = ArenaCallPayload(body, body.Payload(expr))
        if (slot.owner != owner || slot.staticCall || ArenaOptValueType(types, call.receiver) != base ||
            call.typeArgs.len != 0) { return empty }
        let arity = body.FirstSuccessor(expr)
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID || arity < 2) { return empty }
        let targets = ArrayList<ArenaGuardArm>()
        let importedTargets = ArrayList<ArenaGuardArm>()
        let limit = if (hot) { 6 } else { 4 }
        for (id in SubtypesOf(owner)) {
            let def = types.ReadDefinition(id)
            if (id == owner || !IsPlainClass(def) || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT) ||
                def.genericParams.len != 0 || (closedWorld && !hot && !ArenaOptFinal(types, def.typeId)) ||
                (!closedWorld && ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE))) { continue }
            // Only already-specialized owners can use the ordinary direct-call
            // ABI. Never invent a type argument or a generic witness here.
            if (types.ReadType(def.typeId).argLen != 0 && (!hot ||
                !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.GENERIC_INSTANTIATED) ||
                ArenaOptGeneric(types, def.typeId))) { continue }
            let imported = def.packageName != packageName || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED)
            // Prefer local arms with inlineable bodies. Unrelated imports can
            // otherwise turn a monomorphic loop into several out-of-line calls.
            if (imported && (!hot || !targets.isEmpty() || importedTargets.size > limit ||
                !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PUBLIC) ||
                pkg.DefinitionLinkTypeInfo(id) != BasicLinkage.EXTERNAL)) { continue }
            let method = ExactTarget(slot, def.typeId, base)
            if (method == ARENA_INVALID_ID) { continue }
            let fn = types.ReadFunction(method)
            if (imported || fn.packageName != packageName || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED)) {
                if (!hot || fn.packageName != def.packageName ||
                    !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
                    !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PUBLIC) ||
                    pkg.FunctionLinkTypeInfo(method) != BasicLinkage.EXTERNAL) { continue }
            } else if (!fn.defined || (!closedWorld && ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PRIVATE))) {
                continue
            }
            if (fn.owner != id || fn.genericParams.len != 0 ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.FOREIGN) ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.ABSTRACT) ||
                fn.signature == ARENA_INVALID_ID || UInt64(fn.signature) >= UInt64(types.TypeCount()) ||
                !ArenaOptKind(types, fn.signature, TypeKind.TYPE_FUNC) ||
                types.ReadType(fn.signature).argLen != arity) { continue }
            // The arm casts the interface reference to the leaf class, so the
            // target must take exactly that class reference as `this`.
            let self = types.TypeArgument(fn.signature, 0)
            if (!ArenaOptKind(types, self, TypeKind.TYPE_REFTYPE) || types.TypeArgument(self, 0) != def.typeId) {
                continue
            }
            var compatible = body.ReadValue(result).typeId == types.TypeArgument(fn.signature, arity - 1)
            for (i in 2u32..arity) {
                if (body.ReadValue(body.Operand(expr, i)).typeId != types.TypeArgument(fn.signature, i - 1)) {
                    compatible = false
                }
            }
            if (!compatible) { continue }
            if (imported) {
                importedTargets.add(ArenaGuardArm(def.typeId, method))
            } else {
                if (targets.size == limit) { return empty }
                targets.add(ArenaGuardArm(def.typeId, method))
            }
        }
        if (targets.isEmpty() && importedTargets.size <= limit) { return importedTargets }
        return targets
    }

    // True when the dispatch receiver is statically an interface reference.
    func InterfaceSite(body: ChirBodyReader, expr: ExprId): Bool {
        let receiver = body.ReadValue(body.Operand(expr, 1)).typeId
        if (!ArenaOptKind(types, receiver, TypeKind.TYPE_REFTYPE)) { return false }
        let owner = Definition(types.TypeArgument(receiver, 0))
        return owner != ARENA_INVALID_ID && types.ReadDefinition(owner).isInterface
    }

    private func Ancestors(child: ChirTypeId, owner: DefId): ArrayList<ChirTypeId> {
        let result = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>([child])
        let work = ArrayList<ChirTypeId>([child])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            if (Definition(current) == owner) { result.add(current); continue }
            for (parent in ArenaOptParentsWithUnconditionalExtends(types, current)) {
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

    // No other compilation unit can add a subtype of a closed definition:
    // everything is closed in a closed-world build, and in open world a local
    // `private` or local `sealed` definition is. Callers still check every
    // non-final descendant, so an `open` or non-sealed `abstract` child of a
    // sealed root (importers may subclass it) keeps the family open.
    private func IsClosed(def: DefSlot, closedWorld: Bool, packageName: StrId): Bool {
        def.packageName == packageName &&
            (closedWorld || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE) || IsLocallySealed(def))
    }

    // Sema rejects inheriting or implementing a `sealed` type outside its
    // declaring package (TypeCheckClassLikeCheckSealedInheritance). Like sema's
    // IsClosedSealedHierarchy, fail closed on imported and foreign definitions
    // and on CJMP common/specific ones, whose other part may add subtypes.
    private func IsLocallySealed(def: DefSlot): Bool {
        ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.SEALED) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.FOREIGN) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.COMMON) &&
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.SPECIFIC)
    }

    func ResolveBoxedValue(body: ChirBodyReader, expr: ExprId, receiver: ChirTypeId,
        boxedType: ChirTypeId): FuncId {
        let slot = Slot(body, expr) ?? return ARENA_INVALID_ID
        let hint = ArenaOptValueType(types, ArenaCallPayload(body, body.Payload(expr)).receiver)
        let declared = ArenaOptValueType(types, boxedType)
        let parent = if (Definition(hint) == slot.owner) { hint } else { declared }
        if (Definition(parent) != slot.owner) { return ARENA_INVALID_ID }
        return ExactTarget(slot, receiver, parent)
    }

    private func ExactTarget(slot: ArenaDispatchSlot, receiver: ChirTypeId, expectedParent: ChirTypeId): FuncId {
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
            if (extended != ARENA_INVALID_ID) {
                // A matching type pattern proves an unconstrained extension
                // applies. Conditional extensions need a separate bounds proof,
                // for boxed values and concrete receivers alike (Swift
                // ProtocolConformanceRef discipline), so bounded binders fail closed.
                if (!ArenaDevirtOwnerApplies(types, id, receiver)) { return ARENA_INVALID_ID }
            }
            // MergeSibling can place a bounded sibling extension's method into
            // this (possibly unbounded) table, so the implementation's own
            // declaring extension must be proven unconditional as well.
            if (!ArenaDevirtImplOwnerApplies(types, found, receiver)) { return ARENA_INVALID_ID }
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

private class ArenaDevirtScratch {
    private var protectedValues: Option<HashSet<ValId>> = None

    func ProtectedValues(body: ChirFuncArena): HashSet<ValId> {
        if (let Some(values) <- protectedValues) { return values }
        let values = ArenaOptProtectedValues(body)
        protectedValues = Some(values)
        return values
    }
}

// Upper bound on speculative (guarded) sites per caller in open-world builds.
let ARENA_OPEN_WORLD_GUARDS_PER_CALLER = 8

// Bounds on revisiting the bodies that late inlining edited.
let ARENA_LATE_DEVIRT_ROUNDS = 2
let ARENA_LATE_DEVIRT_INLINES = 16

public class ArenaDevirtualization {
    public static func RunOnPackage(pkg: ChirArenaPackage, closedWorld!: Bool = false,
        jobs!: Int64 = Int64(GetHardwareConcurrency())): Int64 {
        let (changed, _) = RunOnPackageWithCandidates(pkg, closedWorld: closedWorld, jobs: jobs)
        return changed
    }

    // `changedBodies` receives every function whose body this pass edited.
    public static func RunOnPackageWithCandidates(pkg: ChirArenaPackage, instantiatedOnly!: Bool = false,
        closedWorld!: Bool = false, jobs!: Int64 = Int64(GetHardwareConcurrency()),
        inlineFrozen!: Bool = false, inlineDirect!: Bool = false,
        optimizationLevel!: OptimizationLevel = OptimizationLevel.O2,
        changedBodies!: HashSet<FuncId> = HashSet<FuncId>(),
        hotFuncs!: Array<FuncId> = []): (Int64, Bool) {
        let profileHot = HashSet<FuncId>(hotFuncs)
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

        // Resolving the parents of a concrete factory return can intern types.
        let factoryReturns = ArenaFactoryReturns(pkg)
        let tables = types.WithReadOnlyTypes({ =>
            ArenaDispatchTables(types, forResolution: true, metadata: Some(pkg.wireMetadata))
        })
        let name = types.strings.Intern(pkg.name)
        let calls = Array<Option<ArrayList<ExprId>>>(candidates.size, repeat: None)
        let bodies = pkg.SnapshotBodies()
        types.RunTypeWorkers(bodies.size, jobs, { i, subtypes =>
            if (let Some(sites) <- candidates[i]) {
                calls[i] = Some(Run(bodies[i].getOrThrow(), sites, tables, closedWorld, name, subtypes, factoryReturns))
            }
        }, { i, maps =>
            let body = bodies[i].getOrThrow()
            if (body.hasProvisionalIds) {
                body.PatchProvisionalIds(maps)
                VerifyEdits(body)
            }
        })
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
            // Snapshot loop membership before splitting blocks for the guards.
            let arms = ArrayList<ExprId>()
            if (inlineDirect && pkg.nativeTypeGuards) {
                let body = pkg.GetBody(UInt32(i)).getOrThrow()
                let caller = types.ReadFunction(UInt32(i))
                if (!ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.CONST) &&
                    !ArenaOptAttr(caller.attrBits, caller.attrHigh, Attribute.IMPORTED)) {
                    var guardSubtypes: Option<HashMap<UInt64, Bool>> = None
                    var arrayTypes: Option<ArenaLocalArrayElementTypes> = None
                    let hotSites = HashSet<ExprId>()
                    let sites = candidates[i].getOrThrow()
                    let callerIsProfileHot = profileHot.contains(UInt32(i))
                    if (optimizationLevel == OptimizationLevel.O2 || optimizationLevel == OptimizationLevel.O3) {
                        let loops = ArenaInlineLoopBlocks(body)
                        for (expr in sites where !body.IsDeleted(expr)) {
                            if (callerIsProfileHot || loops[Int64(body.ReadLink(expr).parent)]) {
                                hotSites.add(expr)
                            }
                        }
                    }
                    // Visit hot (loop / profile-hot) sites before cold sites so
                    // cold calls earlier in the caller cannot exhaust armBudget.
                    let orderedSites = ArrayList<ExprId>()
                    for (expr in sites) {
                        if (hotSites.contains(expr)) { orderedSites.add(expr) }
                    }
                    for (expr in sites) {
                        if (!hotSites.contains(expr)) { orderedSites.add(expr) }
                    }
                    for (expr in orderedSites) {
                        let hot = hotSites.contains(expr)
                        let armBudget = if (hot) { 12 } else { ARENA_OPEN_WORLD_GUARDS_PER_CALLER }
                        if (!closedWorld && arms.size >= armBudget) { continue }
                        if (body.IsDeleted(expr)) { continue }
                        let site = ArenaKind(body, expr)
                        if (site != ExprKind.INVOKE && site != ExprKind.TRY_INVOKE) { continue }
                        var (targets, exhaustive) = tables.GuardTargets(body, expr, name, closedWorld, hot, pkg)
                        var valid = if (tables.InterfaceSite(body, expr)) {
                            !targets.isEmpty()
                        } else if (closedWorld) {
                            targets.size >= 2
                        } else {
                            targets.size == 1
                        }
                        if (!valid || (hot && !exhaustive && targets.size >= 2)) {
                            let st = guardSubtypes ?? HashMap<UInt64, Bool>()
                            guardSubtypes = Some(st)
                            let at = arrayTypes ?? ArenaLocalArrayElementTypes(body,
                                ArenaTypeAnalysis(body, subtypes: st, factoryReturns: factoryReturns), st)
                            arrayTypes = Some(at)
                            let elemTypes = at.ElementTypes(body.Operand(expr, 1))
                            if (elemTypes.size >= 2 && elemTypes.size <= 4) {
                                let exactArms = tables.ExactSetGuardTargets(body, expr, elemTypes, name,
                                    closedWorld, st)
                                if (exactArms.size == elemTypes.size) {
                                    targets = exactArms
                                    exhaustive = true
                                    valid = true
                                }
                            }
                        }
                        if (!valid) { continue }
                        if (!profileHot.isEmpty() && targets.size >= 2) {
                            let prioritized = ArrayList<ArenaGuardArm>()
                            for (arm in targets) {
                                if (profileHot.contains(arm.target)) { prioritized.add(arm) }
                            }
                            if (!prioritized.isEmpty() && prioritized.size < targets.size) {
                                for (arm in targets) {
                                    if (!profileHot.contains(arm.target)) { prioritized.add(arm) }
                                }
                                targets = prioritized
                            }
                        }
                        if (!closedWorld) {
                            if (arms.size + targets.size > armBudget) { continue }
                            // An exported body must not acquire a package-local symbol reference.
                            if (pkg.FunctionLinkTypeInfo(UInt32(i)) != BasicLinkage.INTERNAL) {
                                var local = false
                                for (arm in targets) {
                                    if (pkg.FunctionLinkTypeInfo(arm.target) == BasicLinkage.INTERNAL) { local = true }
                                }
                                if (local) { continue }
                            }
                        }
                        GuardDispatch(body, expr, targets, arms, exhaustive: exhaustive)
                        if (OptRemarks.IsEnabled()) {
                            OptRemarks.Record("devirt", true, ArenaRemarkName(types, body.FunctionId()),
                                "guarded", "targets=${targets.size} site=${expr}")
                        }
                    }
                    if (!arms.isEmpty()) {
                        edits.add(all: arms)
                    }
                }
            }
            changed += edits.size
            if (edits.isEmpty()) { continue }
            let body = pkg.GetBody(UInt32(i)).getOrThrow()
            ArenaOptClearWirePredecessors(pkg, body)
            changedBodies.add(UInt32(i))
            let armIndex = HashMap<ExprId, Int64>()
            for (k in 0..arms.size) { armIndex[arms[k]] = k }
            let specialized = ArrayList<ExprId>()
            let direct = ArrayList<ExprId>()
            for (expr in edits) {
                if (let Some(monoApply) <- frozen.FindExistingMono(body, expr)) {
                    if (let Some(k) <- armIndex.get(expr)) { arms[k] = monoApply }
                    if (inlineDirect) { direct.add(monoApply) }
                } else if (let Some(apply) <- frozen.Specialize(body, expr, tables)) {
                    if (let Some(k) <- armIndex.get(expr)) { arms[k] = apply }
                    specialized.add(apply)
                } else if (inlineDirect && pkg.GetBody(body.ReadValue(body.Operand(expr, 0)).meta).isSome()) {
                    direct.add(expr)
                }
            }
            if (!arms.isEmpty()) { guarded.add((body, arms)) }
            if (!specialized.isEmpty()) { callers.add((body, specialized)) }
            if (!direct.isEmpty()) { directCallers.add((body, direct)) }
        }
        let frozenSubtypes = HashMap<UInt64, Bool>()
        for (id in frozen.functions) {
            let body = pkg.GetBody(id).getOrThrow()
            let sites = DispatchCalls(body) ?? continue
            let edits = Run(body, sites, tables, closedWorld, name, frozenSubtypes, factoryReturns).size
            if (edits != 0) { changedBodies.add(id) }
            changed += edits
        }
        if (inlineFrozen && (!callers.isEmpty() || !directCallers.isEmpty())) {
            let inliner = ArenaFunctionInline(pkg, policy: ArenaInlinePolicy(optimizationLevel: optimizationLevel,
                alwaysInline: frozen.functions.toArray(), hotFuncs: hotFuncs), jobs: jobs)
            for (id in frozen.functions) {
                let body = pkg.GetBody(id).getOrThrow()
                for (expr in 0..body.ExprCount()) {
                    if (inliner.TryInline(body, expr)) { changedBodies.add(id) }
                }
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
                if (edited[i]) {
                    ArenaOptClearWirePredecessors(pkg, callers[i][0])
                    changedBodies.add(callers[i][0].FunctionId())
                }
            }
            // A callee can also contain edited sites. Clone these bodies serially.
            if (!guarded.isEmpty()) { inliner.InlineGuardedDispatch(guarded, changedBodies) }
            for ((body, expressions) in directCallers) {
                let effects = ArenaOptEffectMap()
                var inlined = 0i64
                for (expr in expressions) {
                    if (inlined >= 64) { break }
                    if (inliner.TryInline(body, expr, count: inlined, localEffects: Some(effects))) { inlined++ }
                }
                if (inlined != 0) {
                    changedBodies.add(body.FunctionId())
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                    ArenaOptClearWirePredecessors(pkg, body)
                }
            }
            if (inlineDirect) {
                changed += RevisitInlined(pkg, inliner, changedBodies, { body, sites =>
                    let rawEdits = Run(body, sites, tables, closedWorld, name, frozenSubtypes, factoryReturns)
                    let rewritten = ArrayList<ExprId>(rawEdits.size)
                    for (expr in rawEdits) {
                        rewritten.add(frozen.FindExistingMono(body, expr) ?? expr)
                    }
                    rewritten
                })
            }
        }
        if (changed != 0) { pkg.MarkGlobalUsesDirty() }
        return (changed, hadCandidates)
    }

    // A callee inlined by the late pass can contain a dispatch whose receiver
    // only the caller knows. No later pass resolves it, so revisit the edited
    // bodies, serially and in id order, for a bounded number of rounds.
    private static func RevisitInlined(pkg: ChirArenaPackage, inliner: ArenaFunctionInline, changedBodies: HashSet<FuncId>,
        resolve: (ChirFuncArena, ArrayList<ExprId>) -> ArrayList<ExprId>): Int64 {
        var changed = 0i64
        var work = ArrayList<FuncId>(changedBodies.toArray())
        sort(work)
        for (_ in 0..ARENA_LATE_DEVIRT_ROUNDS) {
            let next = ArrayList<FuncId>()
            for (id in work) {
                let body = pkg.GetBody(id) ?? continue
                let sites = DispatchCalls(body) ?? continue
                let edits = resolve(body, sites)
                if (edits.isEmpty()) { continue }
                changed += edits.size
                let effects = ArenaOptEffectMap()
                var inlined = 0i64
                for (expr in edits) {
                    if (inlined >= ARENA_LATE_DEVIRT_INLINES) { break }
                    if (inliner.TryInline(body, expr, count: inlined, localEffects: Some(effects))) { inlined++ }
                }
                if (inlined != 0) {
                    VerifyEdits(body)
                    next.add(id)
                }
                ArenaOptClearWirePredecessors(pkg, body)
            }
            if (next.isEmpty()) { break }
            work = next
        }
        return changed
    }

    private static func GuardDispatch(body: ChirFuncArena, expr: ExprId, targets: ArrayList<ArenaGuardArm>,
        edits: ArrayList<ExprId>, exhaustive!: Bool = false): Unit {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        if (targets.isEmpty() || (exhaustive && targets.size < 2)) { return }
        let row = body.ReadExpr(expr)
        let result = body.ReadValue(row.result)
        let used = result.userLen != 0
        if (ArenaOptKind(types, result.typeId, TypeKind.TYPE_NOTHING) ||
            (used && ArenaOptKind(types, result.typeId, TypeKind.TYPE_UNIT)) ||
            ArenaOptProtectedValues(body).contains(row.result)) { return }
        // Fail closed: every guarded direct call must pass the rewrite verifier
        // against its proven leaf receiver before the CFG is touched.
        let verified = HashMap<UInt64, Bool>()
        for (arm in targets) {
            if (arm.target == ARENA_INVALID_ID || UInt64(arm.target) >= UInt64(types.FunctionCount()) ||
                arm.concrete == ARENA_INVALID_ID ||
                !VerifyDevirtRewrite(types, body, expr, arm.target, arm.concrete, false, verified)) {
                return
            }
        }
        body.Unfreeze()
        var test = body.ReadLink(expr).parent
        let group = body.ReadBlock(test).group
        // A TRY_INVOKE terminates its block. Every arm and any fallback keep the
        // original exception successor. A dead result lets each arm reuse the
        // original normal successor; a used one gets a per-arm success block
        // that stores into the merge slot, and `join` loads it before falling
        // through to the original normal successor.
        let throwing = body.IsTerminator(expr)
        let successor = body.FirstSuccessor(expr)
        let normal = if (throwing) { body.Operand(expr, successor) } else { ARENA_INVALID_ID }
        let join = if (throwing && !used) { ARENA_INVALID_ID } else { body.CreateBlock(group) }
        let loc = row.packedLoc
        let slot = if (used) {
            let address = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, result.typeId))
            body.InsertBefore(expr, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(result.typeId)], loc: loc)
            let merged = body.CreateValue(ARENA_LOCAL, result.typeId)
            body.AppendExpr(join, ExprKind.LOAD, [address], result: merged, loc: loc)
            body.ReplaceUses(row.result, merged)
            address
        } else { ARENA_INVALID_ID }
        if (throwing && used) { body.AppendExpr(join, ExprKind.GOTO, [normal], loc: loc) }
        let finish = { block: BlockId, value: ValId =>
            if (used) { body.AppendExpr(block, ExprKind.STORE, [value, slot], loc: loc) }
            body.AppendExpr(block, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
        }
        while (body.ReadLink(expr).next != ARENA_INVALID_ID) {
            body.MoveExpr(body.ReadLink(expr).next, join)
        }
        let receiver = body.Operand(expr, 1)
        let args = ArenaOptOperands(body, expr)
        let fallback = if (exhaustive) {
            body.RemoveExpr(expr)
            ARENA_INVALID_ID
        } else {
            let fb = body.CreateBlock(group)
            body.MoveExpr(expr, fb)
            if (!throwing) {
                finish(fb, row.result)
            } else if (used) {
                let landed = body.CreateBlock(group)
                body.ReplaceSuccessor(expr, 0, landed)
                finish(landed, row.result)
            }
            fb
        }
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
            let arm = targets[i]
            let fn = types.ReadFunction(arm.target)
            let concrete = arm.concrete
            let isLastExhaustive = exhaustive && i + 1 == targets.size
            let hit = if (isLastExhaustive) {
                test
            } else {
                let hitBlock = body.CreateBlock(group)
                let miss = if (!exhaustive && i + 1 == targets.size) { fallback } else { body.CreateBlock(group) }
                let expected = body.CreateValue(ARENA_LOCAL, rtti)
                body.AppendExpr(test, ExprKind.GET_RTTI_STATIC, [], result: expected, payload: [UInt64(concrete)],
                    loc: loc)
                let matches = body.CreateValue(ARENA_LOCAL, bool)
                body.AppendExpr(test, ExprKind.EQUAL, [actual, expected], result: matches, payload: [0u64], loc: loc)
                body.AppendExpr(test, ExprKind.BRANCH, [matches, body.ReadBlock(hitBlock).value,
                    body.ReadBlock(miss).value], payload: [0u64], loc: loc)
                test = miss
                hitBlock
            }
            args[0] = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: arm.target)
            let selfTy = types.TypeArgument(fn.signature, 0)
            let leafRefTy = ArenaOptRef(types, concrete)
            let receiverTy = body.ReadValue(receiver).typeId
            if (selfTy == leafRefTy) {
                args[1] = body.CreateValue(ARENA_LOCAL, selfTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [receiver], result: args[1], loc: loc)
            } else if (receiverTy == selfTy) {
                args[1] = receiver
            } else {
                let leafCast = body.CreateValue(ARENA_LOCAL, leafRefTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [receiver], result: leafCast, loc: loc)
                args[1] = body.CreateValue(ARENA_LOCAL, selfTy)
                body.AppendExpr(hit, ExprKind.CLASS_STATIC_CAST, [leafCast], result: args[1], loc: loc)
            }
            let value = body.CreateValue(ARENA_LOCAL, result.typeId)
            let landed = if (throwing && used) { body.CreateBlock(group) } else { ARENA_INVALID_ID }
            if (throwing) { args[Int64(successor)] = if (used) { body.ReadBlock(landed).value } else { normal } }
            let kind = if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
            edits.add(body.AppendExpr(hit, kind, args, result: value,
                payload: [0u64, UInt64(concrete), 0u64], loc: loc))
            if (!throwing) { finish(hit, value) } else if (used) { finish(landed, value) }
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
        closedWorld: Bool, packageName: StrId,
        subtypes: HashMap<UInt64, Bool>, factoryReturns: HashMap<FuncId, ChirTypeId>): ArrayList<ExprId> {
        let edits = ArrayList<ExprId>()
        let scratch = ArenaDevirtScratch()
        let facts = ArenaTypeAnalysis(body, subtypes: subtypes, factoryReturns: factoryReturns)
        let arrayTypes = ArenaLocalArrayElementTypes(body, facts, subtypes)
        for (expr in calls) {
            if (let Some(edit) <- ResolveCall(body, expr, facts, arrayTypes, tables, closedWorld, packageName,
                subtypes, scratch)) {
                edits.add(edit)
                if (OptRemarks.IsEnabled()) {
                    ArenaCallRemark(body, expr, body.ReadValue(body.Operand(edit, 0)).meta, "devirt", true, "direct-call")
                }
            } else if (OptRemarks.IsEnabled()) {
                // PossibleTargets starts with the fallback declaration, which may be abstract.
                let targets = tables.PossibleTargets(body, expr)
                var reason = "unknown-receiver"
                for (i in 2..targets.size where targets[i] != targets[1]) {
                    reason = "multiple-targets"
                    break
                }
                ArenaCallRemark(body, expr, targets[0], "devirt", false, reason)
            }
        }
        if (!edits.isEmpty() && !body.hasProvisionalIds) { VerifyEdits(body) }
        return edits
    }

    private static func VerifyEdits(body: ChirFuncArena): Unit {
        body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        body.Unfreeze()
    }

    private static func ResolveCall(body: ChirFuncArena, expr: ExprId, analysis: ArenaTypeAnalysis,
        arrayTypes: ArenaLocalArrayElementTypes, tables: ArenaDispatchTables, closedWorld: Bool,
        packageName: StrId, subtypes: HashMap<UInt64, Bool>, scratch: ArenaDevirtScratch): Option<ExprId> {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let staticCall = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        let value = body.Operand(expr, 1)
        if (!staticCall && (let Some(apply) <- ResolveBoxedCall(body, expr, value, tables, subtypes, scratch))) {
            return apply
        }
        let base = ArenaOptValueType(body.Types(), body.ReadValue(value).typeId)
        if (!staticCall && base == ARENA_INVALID_ID) { return None }
        var concrete = if (!staticCall) { analysis.ConcreteType(value) } else {
            let def = body.ReadValue(value).defExpr
            if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.GET_RTTI_STATIC) {
                return None
            }
            ArenaOptStripRefs(body.Types(), ArenaPayloadType(body, def))
        }
        var (callee, receiver) = tables.Resolve(body, expr, concrete, base, closedWorld, packageName, subtypes)
        if (!staticCall && concrete == ARENA_INVALID_ID && (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID)) {
            let elemTypes = arrayTypes.ElementTypes(value)
            if (elemTypes.size == 1) {
                concrete = elemTypes[0]
                let (elemCallee, elemReceiver) = tables.Resolve(body, expr, concrete, base, closedWorld,
                    packageName, subtypes)
                callee = elemCallee
                receiver = elemReceiver
            } else if (elemTypes.size > 1) {
                var sharedCallee = ARENA_INVALID_ID
                var sharedReceiver = ARENA_INVALID_ID
                var uniform = true
                for (elemTy in elemTypes) {
                    let (c, r) = tables.Resolve(body, expr, elemTy, base, closedWorld, packageName, subtypes)
                    if (c == ARENA_INVALID_ID || r == ARENA_INVALID_ID ||
                        (sharedCallee != ARENA_INVALID_ID && (c != sharedCallee || r != sharedReceiver))) {
                        uniform = false
                        break
                    }
                    sharedCallee = c
                    sharedReceiver = r
                }
                if (uniform && sharedCallee != ARENA_INVALID_ID) {
                    callee = sharedCallee
                    receiver = sharedReceiver
                }
            }
        }
        if (!staticCall && concrete == ARENA_INVALID_ID && (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID)) {
            // Inlining leaves `cast<Base -> I>(value)` in front of the call. The
            // operand's static type can prove a target that `I` alone cannot.
            let bound = ArenaReceiverBound(body, subtypes).Of(value)
            if (bound != ARENA_INVALID_ID && bound != base) {
                let (narrowCallee, narrowReceiver) = tables.Resolve(body, expr, concrete, bound, closedWorld,
                    packageName, subtypes)
                callee = narrowCallee
                receiver = narrowReceiver
            }
        }
        if (callee == ARENA_INVALID_ID || receiver == ARENA_INVALID_ID) { return None }
        // Generic owner parameters bind against the declaring ancestor. This in a
        // specialized body binds against the concrete receiver of the dispatch.
        let thisType = if (concrete == ARENA_INVALID_ID) { receiver } else { concrete }
        return Rewrite(body, expr, callee, receiver, thisType, staticCall, subtypes)
    }

    private static func ResolveBoxedCall(body: ChirFuncArena, expr: ExprId, boxed: ValId,
        tables: ArenaDispatchTables, subtypes: HashMap<UInt64, Bool>,
        scratch: ArenaDevirtScratch): Option<ExprId> {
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
        let removeBox = value.userLen == 1 && !scratch.ProtectedValues(body).contains(boxed)
        let apply = Rewrite(body, expr, target, receiver, receiver, false, subtypes,
            boxedInput: Some(input), readBox: !removeBox) ?? return None
        if (removeBox) { body.RemoveExpr(box) }
        return apply
    }

    private static func Rewrite(body: ChirFuncArena, expr: ExprId, target: FuncId, receiver: ChirTypeId,
        thisType: ChirTypeId, staticCall: Bool, subtypes: HashMap<UInt64, Bool>,
        boxedInput!: Option<ValId> = None, readBox!: Bool = false): Option<ExprId> {
        let types = (body.Types() as ChirTypeArena).getOrThrow()
        if (!VerifyDevirtRewrite(types, body, expr, target, receiver, staticCall, subtypes)) { return None }
        let fn = types.ReadFunction(target)
        if (fn.signature == ARENA_INVALID_ID) { return None }
        let sig = types.ReadType(fn.signature)
        let generics = ArenaCallPayload(body, body.Payload(expr)).typeArgs
        let firstArg = if (staticCall) { 2u32 } else { 1u32 }
        let dataEnd = body.FirstSuccessor(expr)
        if (sig.argLen != dataEnd - firstArg + 1 || generics.len != fn.genericParams.len) { return None }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..generics.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = generics.At(body, i)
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
        let payload = [generics.span.Pack(), UInt64(thisType), 0u64]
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

// Fail-closed verifier run before every Invoke/InvokeStatic -> Apply rewrite.
// It returns false (skip the rewrite) unless the direct call is provably
// well-formed: a valid, non-abstract target with a valid signature, a receiver
// compatible with the target's owner, fully-specified generic arguments of the
// right arity, and a value operand count matching the target's parameters.
func VerifyDevirtRewrite(types: ChirTypeArena, body: ChirBodyReader, expr: ExprId, target: FuncId,
    receiver: ChirTypeId, staticCall: Bool, subtypes: HashMap<UInt64, Bool>,
    tableOwner!: DefId = ARENA_INVALID_ID): Bool {
    if (target == ARENA_INVALID_ID || UInt64(target) >= UInt64(types.FunctionCount())) { return false }
    let fn = types.ReadFunction(target)
    if (fn.signature == ARENA_INVALID_ID || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.ABSTRACT)) {
        return false
    }
    // Out-of-range or non-function signature ids fail closed.
    if (UInt64(fn.signature) >= UInt64(types.TypeCount()) || !ArenaOptKind(types, fn.signature, TypeKind.TYPE_FUNC)) {
        return false
    }
    let sig = types.ReadType(fn.signature)
    if (sig.argLen == 0) { return false }
    let firstArg = if (staticCall) { 2u32 } else { 1u32 }
    let dataEnd = body.FirstSuccessor(expr)
    if (dataEnd < firstArg || dataEnd > body.OperandCount(expr) || sig.argLen != dataEnd - firstArg + 1) {
        return false
    }
    let generics = ArenaCallPayload(body, body.Payload(expr)).typeArgs
    if (generics.len != fn.genericParams.len) { return false }
    for (i in 0..generics.len) {
        if (generics.At(body, i) == ARENA_INVALID_ID) { return false }
    }
    if (receiver == ARENA_INVALID_ID) { return false }
    // The vtable owner that supplied `target` (when the caller knows it) must
    // itself apply unconditionally: a bounded extension's table can dispatch to
    // an implementation owned by an unconstrained class or extension.
    if (!ArenaDevirtOwnerApplies(types, tableOwner, receiver)) { return false }
    if (fn.owner == ARENA_INVALID_ID) { return true }
    // A target declared by an extension must be unconditional for `receiver`.
    if (!ArenaDevirtImplOwnerApplies(types, target, receiver)) { return false }
    let owner = types.ReadDefinition(fn.owner)
    let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
    if (pattern == ARENA_INVALID_ID) { return false }
    let bindings = HashMap<ChirTypeId, ChirTypeId>()
    if (ArenaOptBind(types, pattern, receiver, bindings)) {
        for (i in 0..owner.genericParams.len) {
            let binder = types.DeclarationIdAt(owner.genericParams, i)
            if ((bindings.get(binder) ?? ARENA_INVALID_ID) == ARENA_INVALID_ID) { return false }
        }
        return true
    }
    // An inherited member of a non-generic owner: the receiver must be a
    // proven concrete subtype of the owner.
    return owner.genericParams.len == 0 && ArenaCachedSubtype(types, receiver, pattern, subtypes)
}

// A resolved implementation declared by an extension (including a bounded
// sibling extension merged into another extension's vtable) applies to
// `receiver` only when the extension's pattern binds `receiver`, every binder
// is bound, and no binder carries an unproven `where` bound. Anything else
// fails closed.
func ArenaDevirtImplOwnerApplies(types: ChirTypeArena, found: FuncId, receiver: ChirTypeId): Bool {
    if (found == ARENA_INVALID_ID || UInt64(found) >= UInt64(types.FunctionCount())) { return false }
    ArenaDevirtOwnerApplies(types, types.ReadFunction(found).owner, receiver)
}

// A definition (vtable owner or implementation owner) applies to `receiver`
// unconditionally when it is absent, not an extension, or an extension whose
// pattern binds `receiver` with every binder bound and either free of `where`
// bounds or whose `where` bounds are already implied by the extended nominal.
func ArenaDevirtOwnerApplies(types: ChirTypeArena, ownerDefId: DefId, receiver: ChirTypeId): Bool {
    if (ownerDefId == ARENA_INVALID_ID) { return true }
    let def = types.ReadDefinition(ownerDefId)
    if (def.extendedType == ARENA_INVALID_ID) { return true }
    if (receiver == ARENA_INVALID_ID) { return false }
    let bindings = HashMap<ChirTypeId, ChirTypeId>()
    if (!ArenaOptBind(types, def.extendedType, receiver, bindings)) { return false }
    var hasBounds = false
    for (i in 0..def.genericParams.len) {
        let binder = types.DeclarationIdAt(def.genericParams, i)
        if (binder == ARENA_INVALID_ID ||
            (bindings.get(binder) ?? ARENA_INVALID_ID) == ARENA_INVALID_ID) { return false }
        if (types.ReadType(binder).auxLen != 0) { hasBounds = true }
    }
    return !hasBounds || ArenaExtensionBoundsImpliedByNominal(types, def)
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
    private let monoByGeneric = HashMap<FuncId, ArrayList<FuncId>>()
    let functions = ArrayList<FuncId>()

    init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
        imported = HashSet<FuncId>(pkg.srcCodeImportedFuncs)
        for (id in 0u32..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (!row.defined || row.genericDecl == ARENA_INVALID_ID || row.genericParams.len != 0 ||
                !ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.GENERIC_INSTANTIATED) ||
                ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) ||
                pkg.GetBody(id).isNone()) {
                continue
            }
            if (!monoByGeneric.contains(row.genericDecl)) {
                monoByGeneric[row.genericDecl] = ArrayList<FuncId>()
            }
            monoByGeneric[row.genericDecl].add(id)
        }
    }

    // Retarget a devirtualized concrete APPLY of a generic template directly to an
    // existing package-local monomorphized instance when the concrete signature
    // matches bit-for-bit. Only instance methods without method-level type params
    // are matched so the concrete `this` type uniquely pins all owner type args.
    func FindExistingMono(body: ChirFuncArena, expr: ExprId): Option<ExprId> {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return None }
        let opCount = body.FirstSuccessor(expr)
        if (opCount < 2) { return None }
        let target = body.ReadValue(body.Operand(expr, 0)).meta
        let candidates = monoByGeneric.get(target) ?? return None
        let targetRow = types.ReadFunction(target)
        if (targetRow.genericParams.len != 0 ||
            ArenaOptAttr(targetRow.attrBits, targetRow.attrHigh, Attribute.STATIC)) {
            return None
        }
        let resultVal = body.ReadExpr(expr).result
        if (resultVal == ARENA_INVALID_ID) { return None }
        let oldWords = ArenaOptWords(body, expr)
        let origThisType = if (oldWords.size > 1) { UInt32(oldWords[1]) } else { ARENA_INVALID_ID }
        let isSuperCall = if (oldWords.size > 2) { oldWords[2] } else { 0u64 }
        let thisType = if (origThisType != ARENA_INVALID_ID && !ArenaOptGeneric(types, origThisType)) {
            origThisType
        } else {
            let selfTy = body.ReadValue(body.Operand(expr, 1)).typeId
            if (ArenaOptKind(types, selfTy, TypeKind.TYPE_REFTYPE)) { types.TypeArgument(selfTy, 0) } else { selfTy }
        }
        if (thisType == ARENA_INVALID_ID || ArenaOptGeneric(types, thisType)) { return None }
        let expectedRet = body.ReadValue(resultVal).typeId
        let expectedArgCount = Int64(opCount - 1)
        for (instId in candidates) {
            let instRow = types.ReadFunction(instId)
            let sig = instRow.signature
            if (sig == ARENA_INVALID_ID || !ArenaOptKind(types, sig, TypeKind.TYPE_FUNC)) { continue }
            let paramCount = Int64(types.ReadType(sig).argLen) - 1
            if (paramCount != expectedArgCount) { continue }
            if (types.TypeArgument(sig, UInt32(paramCount)) != expectedRet) { continue }
            var matched = true
            for (i in 0..paramCount) {
                if (types.TypeArgument(sig, UInt32(i)) != body.ReadValue(body.Operand(expr, UInt32(i + 1))).typeId) {
                    matched = false
                    break
                }
            }
            if (!matched) { continue }
            let argsAndTargets = ArenaOptOperands(body, expr)
            body.Unfreeze()
            argsAndTargets[0] = body.CreateValue(ARENA_FUNCTION, sig, meta: instId)
            return Some(ArenaOptRewrite(body, expr, kind, argsAndTargets,
                [0u64, UInt64(thisType), isSuperCall]))
        }
        return None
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
            let binder = types.DeclarationIdAt(fn.genericParams, i)
            // A clone erases its parameter list. Keep the original call if a
            // bound would need a separate witness before that erasure.
            if (binder == ARENA_INVALID_ID || types.ReadType(binder).auxLen != 0) { return None }
            bindings[binder] = actual
            key += ":" + actual.toString()
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                !ArenaOptBind(types, pattern, tables.DeclaringReceiver(target, receiver), bindings)) { return None }
            for (i in 0..owner.genericParams.len) {
                let binder = types.DeclarationIdAt(owner.genericParams, i)
                if (binder == ARENA_INVALID_ID || types.ReadType(binder).auxLen != 0 ||
                    !bindings.contains(binder)) { return None }
            }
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
                    let call = ArenaCallPayload(source, payload)
                    register(call.receiver)
                    RegisterTypeList(source, call.typeArgs, register)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(source, ArenaTypeArgs(source.WordAt(payload, 0)), register)
                case ArenaPayloadFormat.Lambda =>
                    let lambda = ArenaLambdaPayload(source, payload)
                    register(lambda.signature)
                    RegisterTypeList(source, lambda.generics, register)
                case _ => ()
            }
        }
        var fn = raw
        fn.signature = signature
        fn.sourceSignature = ARENA_INVALID_ID
        // Multi-CGU codegen (--apc > 1) promotes cross-CGU INTERNAL functions to weak/linkonce
        // globals so sibling CGUs can link to them. Qualify `$devirt$` clones with the owning
        // package tag so distinct packages instantiating the same imported generic at the same
        // FunctionCount() cannot collide in the linker with incompatible ABIs.
        let pkgTag = ArenaPackageSymbolTag(pkg.name)
        let suffix = if (pkgTag.isEmpty()) { "" } else { "$P" + pkgTag }
        fn.name = types.strings.Intern(types.ReadString(raw.name) + "$devirt$" + types.FunctionCount().toString() + suffix)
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

    private func RegisterTypeList(body: ChirBodyReader, args: ArenaTypeArgs, register: (ChirTypeId) -> ChirTypeId): Unit {
        for (i in 0..args.len) { register(args.At(body, i)) }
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
