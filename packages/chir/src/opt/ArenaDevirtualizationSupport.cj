package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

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

func ArenaOptGeneric(types: ChirTypeReader, id: ChirTypeId): Bool {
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

func ArenaDevirtConversion(types: ChirTypeArena, source: ChirTypeId, target: ChirTypeId): ExprKind {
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
