package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sort.sort
import std.sync.Mutex
import cjcj::utils.OverflowStrategy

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
