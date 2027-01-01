package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

class ArenaInlineExpansion {
    private let types: ChirTypeArena
    private let dst: ChirFuncArena
    private let call: ExprId
    private let src: ChirFuncArena
    private let source: GroupSlot
    private let result: ValId
    private let resultType: ChirTypeId
    private let dataEnd: UInt32
    private let throwing: Bool
    private var concreteTypes: Array<Bool>
    private let bindings = HashMap<ChirTypeId, ChirTypeId>()
    private let mapped = HashMap<ValId, ValId>()
    private let argCasts: Array<ExprKind>
    private var clonedSlot = ARENA_INVALID_ID
    private var explicitSlot = ARENA_INVALID_ID
    private var unitResult = false
    private var used = false
    private var loadResult = false
    private var hasContextualTypes = false

    init(types: ChirTypeArena, dst: ChirFuncArena, call: ExprId, src: ChirFuncArena, concreteTypes: Array<Bool>) {
        this.concreteTypes = concreteTypes
        this.types = types
        this.dst = dst
        this.call = call
        this.src = src
        source = src.ReadGroup(src.RootGroup())
        result = dst.ReadExpr(call).result
        resultType = if (result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { dst.ReadValue(result).typeId }
        dataEnd = dst.FirstSuccessor(call)
        throwing = dst.IsTerminator(call)
        argCasts = Array<ExprKind>(Int64(source.paramLen), repeat: ExprKind.INVALID)
    }

    // Codegen reads the generic argument of GET_TYPE_BY_MANGLED_NAME from the first parameter of the enclosing
    // function, so the intrinsic is only valid in the function that declares it. C++ never meets this case here:
    // it imports the body of @Frozen functions only (AST2CHIR/Utils.cpp).
    private func UsesOwnTypeInfoParameter(): Bool {
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            let kind = ArenaKind(src, expr)
            if ((kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) &&
                ArenaPayloadIntrinsic(src, expr) == IntrinsicKind.GET_TYPE_BY_MANGLED_NAME) {
                return true
            }
        }
        return false
    }

    func Prepare(concreteBody!: Bool = false): Bool {
        if (UsesOwnTypeInfoParameter()) { return false }
        let fn = types.ReadFunction(src.FunctionId())
        let payload = ArenaCallPayload(dst, dst.Payload(call))
        let signature = types.ReadType(fn.signature)
        if (signature.argLen == 0 || (signature.flags & 1) != 0 ||
            ArenaOptKind(types, types.TypeArgument(fn.signature, signature.argLen - 1), TypeKind.TYPE_NOTHING)) {
            return false
        }
        let args = payload.typeArgs
        if (args.len != fn.genericParams.len) { return false }
        for (i in 0..args.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = args.At(dst, i)
        }
        var thisType = payload.receiver
        if (thisType == ARENA_INVALID_ID && fn.owner != ARENA_INVALID_ID &&
            !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) &&
            source.paramLen > 0 && dataEnd > 1) {
            thisType = dst.ReadValue(dst.Operand(call, 1)).typeId
        }
        let strippedThis = ArenaOptStripRefs(types, thisType)
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                (strippedThis == ARENA_INVALID_ID ||
                    !BindOwnerType(pattern, ArenaOptWithModal(types, strippedThis, 0)))) { return false }
        }
        if (concreteBody) {
            PrepareCloneTypes(ARENA_INVALID_ID)
            if (hasContextualTypes) { return false }
        } else if (!bindings.isEmpty() || strippedThis != ARENA_INVALID_ID) {
            // Explicit bindings take precedence, even if a caller supplied a concrete formal.
            for (id in bindings.keys()) {
                if (IsConcrete(id)) {
                    concreteTypes = []
                    break
                }
            }
            PrepareCloneTypes(strippedThis)
        }
        for (i in 0..source.paramLen) {
            let formal = src.ReadValue(src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)).typeId
            let actual = dst.ReadValue(dst.Operand(call, i + 1)).typeId
            let expected = ArenaOptSubstitute(types, formal, bindings)
            if (expected == actual || ArenaOptSameTypeIgnoringModal(types, actual, expected)) { continue }
            let cast = CastKind(actual, expected)
            if (throwing || cast == ExprKind.INVALID) { return false }
            argCasts[Int64(i)] = cast
        }
        return CheckExits()
    }

    private func PrepareCloneTypes(thisType: ChirTypeId): Unit {
        // CloneGroupInto consumes a flat map. Record only types reachable
        // from this body, including exception and annotation payloads.
        for (i in 0..src.ValueCount()) {
            let value = src.ValueIdAt(i)
            let row = src.ReadValue(value)
            RegisterType(row.typeId, thisType)
            if (ArenaValueTag(value) == ARENA_LITERAL) { RegisterType(types.ReadConstant(row.meta).typeId, thisType) }
            RegisterAnnotationTypes(src.ValueAnnotations(value), thisType)
        }
        for (block in 0..src.BlockCount()) {
            let span = src.CatchTypes(block)
            for (i in 0..span.len) { RegisterType(src.IdAt(span, i), thisType) }
        }
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            RegisterAnnotationTypes(src.ExprAnnotations(expr), thisType)
            let span = src.Payload(expr)
            match (ArenaOpcodePayload(ArenaExprKind(src.ReadExpr(expr).kind))) {
                case ArenaPayloadFormat.Type => RegisterType(UInt32(src.WordAt(span, 0)), thisType)
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    let call = ArenaCallPayload(src, span)
                    RegisterType(call.receiver, thisType)
                    RegisterTypeList(call.typeArgs, thisType)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(ArenaTypeArgs(src.WordAt(span, 0)), thisType)
                case ArenaPayloadFormat.Lambda =>
                    let lambda = ArenaLambdaPayload(src, span)
                    RegisterType(lambda.signature, thisType)
                    RegisterTypeList(lambda.generics, thisType)
                case _ => ()
            }
        }
    }

    private func IsConcrete(id: ChirTypeId): Bool {
        return Int64(id) < concreteTypes.size && concreteTypes[Int64(id)]
    }

    private func RegisterType(id: ChirTypeId, thisType: ChirTypeId): Unit {
        if (id == ARENA_INVALID_ID || IsConcrete(id) || bindings.contains(id)) { return }
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) ||
            row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) { hasContextualTypes = true }
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS)) && thisType != ARENA_INVALID_ID) {
            bindings[id] = if (row.modal != 0) { ArenaOptWithModal(types, thisType, row.modal) } else { thisType }
            return
        }
        for (i in 0..row.argLen) { RegisterType(types.TypeArgument(id, i), thisType) }
        let next = ArenaOptSubstitute(types, id, bindings)
        if (next != id) { bindings[id] = next }
    }

    private func RegisterTypeList(args: ArenaTypeArgs, thisType: ChirTypeId): Unit {
        for (i in 0..args.len) { RegisterType(args.At(src, i), thisType) }
    }

    private func RegisterAnnotationTypes(span: ArenaSpan, thisType: ChirTypeId): Unit {
        for (i in 0..span.len) {
            let annotation = src.ReadAnnotation(span, i)
            if (annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                RegisterType(UInt32(annotation.bits), thisType)
            }
        }
    }

    private func BindOwnerType(pattern: ChirTypeId, actual: ChirTypeId): Bool {
        if (ArenaOptBind(types, pattern, actual, bindings)) { return true }
        let seen = HashSet<ChirTypeId>([actual])
        let work = ArrayList<ChirTypeId>([actual])
        while (!work.isEmpty()) {
            let current = work.remove(at: work.size - 1)
            let defId = types.ReadType(current).defId
            if (defId == ARENA_INVALID_ID) { continue }
            let def = types.ReadDefinition(defId)
            let localBindings = HashMap<ChirTypeId, ChirTypeId>()
            let defPattern = if (def.extendedType == ARENA_INVALID_ID) { def.typeId } else { def.extendedType }
            if (defPattern != ARENA_INVALID_ID && !ArenaOptBind(types, defPattern, current, localBindings)) {
                continue
            }
            let parents = ArrayList<ChirTypeId>()
            if (def.superClass != ARENA_INVALID_ID) { parents.add(def.superClass) }
            for (i in 0..def.parents.len) { parents.add(types.DeclarationIdAt(def.parents, i)) }
            for (i in 0..def.extendInterfaces.len) { parents.add(types.DeclarationIdAt(def.extendInterfaces, i)) }
            for (raw in parents) {
                if (raw == ARENA_INVALID_ID) { continue }
                let instantiated = ArenaOptStripRefs(types, ArenaOptSubstitute(types, raw, localBindings))
                let trial = HashMap<ChirTypeId, ChirTypeId>(bindings)
                if (ArenaOptBind(types, pattern, instantiated, trial)) {
                    for ((k, v) in trial) { bindings[k] = v }
                    return true
                }
                if (seen.add(instantiated)) { work.add(instantiated) }
            }
        }
        return false
    }

    private func CastKind(from: ChirTypeId, to: ChirTypeId): ExprKind {
        let fromBase = ArenaOptStripRefs(types, from)
        let toBase = ArenaOptStripRefs(types, to)
        let fromDepth = ArenaOptRefDepth(types, from)
        let toDepth = ArenaOptRefDepth(types, to)
        if (fromDepth == toDepth &&
            ArenaOptKind(types, fromBase, TypeKind.TYPE_CLASS) &&
            ArenaOptKind(types, toBase, TypeKind.TYPE_CLASS)) {
            return ExprKind.CLASS_STATIC_CAST
        }
        let fromGeneric = ArenaOptKind(types, fromBase, TypeKind.TYPE_GENERIC)
        let toGeneric = ArenaOptKind(types, toBase, TypeKind.TYPE_GENERIC)
        if (fromGeneric && toGeneric) { return ExprKind.INVALID }
        if (fromGeneric && (fromDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_CONCRETE
        }
        if (toGeneric && (toDepth == 0 || fromDepth == toDepth)) {
            return ExprKind.CAST_TO_GENERIC
        }
        return ExprKind.INVALID
    }

    private func CheckExits(): Bool {
        if (result != ARENA_INVALID_ID) {
            used = dst.ReadValue(result).userLen != 0
            // Stop at the first group returning the result instead of scanning every remaining group.
            if (!used) {
                for (group in 0..dst.GroupCount()) {
                    if (dst.ReadGroup(group).returnValue == result) {
                        used = true
                        break
                    }
                }
            }
        }
        unitResult = used && ArenaOptKind(types, resultType, TypeKind.TYPE_UNIT)
        if (used && !unitResult && source.returnValue != ARENA_INVALID_ID) {
            let ty = ArenaOptSubstitute(types, src.ReadValue(source.returnValue).typeId, bindings)
            loadResult = ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)
            let valueType = if (loadResult) { types.TypeArgument(ty, 0) } else { ty }
            if (valueType != resultType && !ArenaOptSameTypeIgnoringModal(types, valueType, resultType) &&
                (throwing || CastKind(valueType, resultType) == ExprKind.INVALID)) {
                return false
            }
        }
        if (throwing && used && source.returnValue == ARENA_INVALID_ID &&
            ArenaOptKind(types, resultType, TypeKind.TYPE_CLASS)) {
            return false
        }
        // An ordinary call already unwinds out of this function. For TRY_APPLY
        // every escaping throw in the callee must acquire the caller's handler.
        for (expr in 0..src.ExprCount()) {
            if (src.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(src.ReadExpr(expr).kind)
            if (throwing && ThrowingForm(src, expr, kind, substitute: true) == ExprKind.INVALID) { return false }
            let block = src.ReadBlock(src.ReadLink(expr).parent)
            if (block.group != src.RootGroup()) { continue }
            if (kind == ExprKind.EXIT && used && !unitResult && source.returnValue == ARENA_INVALID_ID) {
                let exitTy = ArenaOptSubstitute(types, src.ReadValue(src.Operand(expr, 0)).typeId, bindings)
                if (src.FirstSuccessor(expr) != 1 ||
                    (exitTy != resultType && !ArenaOptSameTypeIgnoringModal(types, exitTy, resultType))) {
                    return false
                }
            }
        }
        return true
    }

    func CanInlineStraightLine(): Bool {
        if (throwing || used || source.returnValue != ARENA_INVALID_ID || source.blockLen != 1) { return false }
        let block = src.ReadBlock(source.entry)
        if (block.predLen != 0 || block.lastExpr == ARENA_INVALID_ID || (block.flags & ARENA_LANDING_PAD) != 0 ||
            ArenaKind(src, block.lastExpr) != ExprKind.EXIT) { return false }
        var expr = block.firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (src.OwnedGroups(expr).len != 0) { return false }
            expr = src.ReadLink(expr).next
        }
        return true
    }

    func Run(straightLine!: Bool = false): Unit {
        dst.Unfreeze()
        let callRow = dst.ReadExpr(call)
        let callerBlock = dst.ReadLink(call).parent
        let targetGroup = dst.ReadBlock(callerBlock).group
        let continuation = if (straightLine) { ARENA_INVALID_ID } else { dst.CreateBlock(targetGroup) }
        let entry = dst.CreateBlock(targetGroup)
        let handler = if (throwing) { dst.Operand(call, dataEnd + 1) } else { ARENA_INVALID_ID }
        if (throwing) {
            dst.AppendExpr(continuation, ExprKind.GOTO, [dst.Operand(call, dataEnd)], loc: callRow.packedLoc)
        } else if (!straightLine) {
            MoveSuffix(dst.ReadLink(call).next, continuation)
        }
        for (i in 0..source.paramLen) {
            let param = src.IdAt(ArenaSpan(start: source.paramStart, len: source.paramLen), i)
            let actual = dst.Operand(call, i + 1)
            let expected = ArenaOptSubstitute(types, src.ReadValue(param).typeId, bindings)
            let kind = argCasts[Int64(i)]
            if (kind == ExprKind.INVALID) { mapped[param] = actual }
            else {
                let adapted = dst.CreateValue(ARENA_LOCAL, expected)
                dst.InsertBefore(call, kind, [actual], result: adapted, loc: callRow.packedLoc)
                mapped[param] = adapted
            }
        }
        if (source.returnValue != ARENA_INVALID_ID) {
            let slot = src.ReadValue(source.returnValue)
            let ty = ArenaOptSubstitute(types, slot.typeId, bindings)
            clonedSlot = dst.CreateValue(ARENA_LOCAL, ty, meta: slot.meta)
            let (low, high) = src.ValueAttributes(source.returnValue)
            let (name, sourceName) = src.ValueNames(source.returnValue)
            let srcLoc = src.ValueLocation(source.returnValue)
            let loc = if (srcLoc == 0) { 0u64 } else { dst.EncodeLocation(src.DecodeLocation(srcLoc)) }
            dst.SetValueMetadata(clonedSlot, ty, low, high, name: name, sourceName: sourceName, loc: loc)
            mapped[source.returnValue] = clonedSlot
        } else if (used && !unitResult) {
            explicitSlot = dst.CreateValue(ARENA_LOCAL, ArenaOptRef(types, resultType))
            dst.InsertBefore(call, ExprKind.ALLOCATE, [], result: explicitSlot, payload: [UInt64(resultType)])
            loadResult = true
        }
        let first = dst.ExprCount()
        ChirArenaClone.CloneGroupInto(src, src.RootGroup(), dst, entry, mapped, typeMap: Some(bindings))
        // A graft into a group with no return slot may install the cloned slot.
        // The slot belongs to the inline expansion, so restore the caller ABI.
        if (clonedSlot != ARENA_INVALID_ID && dst.ReadGroup(targetGroup).returnValue == clonedSlot) {
            let g = dst.ReadGroup(targetGroup)
            dst.SetGroupParameters(targetGroup, ArenaOptParameters(dst, g))
        }
        let end = dst.ExprCount()
        for (expr in first..end) {
            let kind = ArenaExprKind(dst.ReadExpr(expr).kind)
            if (kind == ExprKind.DEBUGEXPR) {
                dst.RemoveExpr(expr)
                continue
            }
            if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
                PreserveBoundsLocation(expr)
            }
            dst.SetExprLocation(expr, callRow.packedLoc)
            if (!bindings.isEmpty() && (kind == ExprKind.CAST_TO_CONCRETE || kind == ExprKind.CAST_TO_GENERIC ||
                kind == ExprKind.CLASS_STATIC_CAST)) {
                clonedSlot = ArenaOptFixInstantiatedCast(types, dst, expr, kind, clonedSlot: clonedSlot)
                continue
            }
            let block = dst.ReadLink(expr).parent
            if (dst.ReadBlock(block).group != targetGroup) { continue }
            let row = dst.ReadExpr(expr)
            if (kind == ExprKind.EXIT) {
                if (straightLine) { continue }
                if (explicitSlot != ARENA_INVALID_ID) {
                    dst.InsertBefore(expr, ExprKind.STORE, [dst.Operand(expr, 0), explicitSlot], loc: row.packedLoc)
                }
                ArenaOptRewrite(dst, expr, ExprKind.GOTO, [dst.ReadBlock(continuation).value], [])
            } else if (throwing) {
                RedirectThrow(expr, kind, handler, targetGroup)
            }
        }
        if (straightLine) {
            // Move the cloned body rather than the potentially huge caller suffix.
            dst.RemoveExpr(dst.ReadBlock(entry).lastExpr)
            var expr = dst.ReadBlock(entry).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let next = dst.ReadLink(expr).next
                dst.MoveExpr(expr, callerBlock, before: call)
                expr = next
            }
            dst.RemoveBlock(entry)
            dst.RemoveExpr(call)
            return
        }
        if (used) {
            let replacement = ResultAt(continuation, callRow.packedLoc)
            dst.ReplaceUses(result, replacement)
            ArenaOptRetargetReturnSlots(dst, result, replacement)
        }
        dst.RemoveExpr(call)
        dst.AppendExpr(callerBlock, ExprKind.GOTO, [dst.ReadBlock(entry).value], loc: callRow.packedLoc)
    }

    private func PreserveBoundsLocation(expr: ExprId): Unit {
        let intrinsic = ArenaPayloadIntrinsic(dst, expr)
        let loc = dst.ReadExpr(expr).packedLoc
        let warning = CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING
        if ((intrinsic == IntrinsicKind.VARRAY_GET || intrinsic == IntrinsicKind.VARRAY_SET) && loc != 0 &&
            ArenaAnnotationBits(dst, dst.ExprAnnotations(expr), warning, 0) == 0) {
            ArenaSetExprAnnotation(dst, expr, warning, loc)
        }
    }

    private func MoveSuffix(first: ExprId, to: BlockId): Unit {
        var expr = first
        while (expr != ARENA_INVALID_ID) {
            let next = dst.ReadLink(expr).next
            dst.MoveExpr(expr, to)
            expr = next
        }
    }

    private func ResultAt(block: BlockId, loc: UInt64): ValId {
        if (unitResult) {
            let value = dst.CreateValue(ARENA_LOCAL, resultType)
            let literal = ArenaOptLiteral(dst, resultType, LiteralKind.UNIT)
            Place(block, ExprKind.CONSTANT, [literal], value, loc)
            return value
        }
        let slot = if (clonedSlot != ARENA_INVALID_ID) { clonedSlot } else { explicitSlot }
        var value = slot
        var currentType = dst.ReadValue(slot).typeId
        if (loadResult) {
            currentType = types.TypeArgument(currentType, 0)
            value = dst.CreateValue(ARENA_LOCAL, currentType)
            Place(block, ExprKind.LOAD, [slot], value, loc)
        }
        if (currentType == resultType || ArenaOptSameTypeIgnoringModal(types, currentType, resultType)) { return value }
        let adapted = dst.CreateValue(ARENA_LOCAL, resultType)
        // Put the conversion after the load, before the continuation body.
        if (loadResult) {
            let next = dst.ReadLink(dst.ReadValue(value).defExpr).next
            if (next != ARENA_INVALID_ID) {
                dst.InsertBefore(next, CastKind(currentType, resultType), [value], result: adapted, loc: loc)
                return adapted
            }
        }
        if (loadResult) { dst.AppendExpr(block, CastKind(currentType, resultType), [value], result: adapted, loc: loc) }
        else { Place(block, CastKind(currentType, resultType), [value], adapted, loc) }
        return adapted
    }

    private func Place(block: BlockId, kind: ExprKind, operands: Array<ValId>, value: ValId, loc: UInt64): Unit {
        let first = dst.ReadBlock(block).firstExpr
        if (first == ARENA_INVALID_ID) { dst.AppendExpr(block, kind, operands, result: value, loc: loc) }
        else { dst.InsertBefore(first, kind, operands, result: value, loc: loc) }
    }

    private func RedirectThrow(expr: ExprId, kind: ExprKind, handler: ValId, group: GroupId): Unit {
        let replacement = ThrowingForm(dst, expr, kind)
        ArenaRequire(replacement != ExprKind.INVALID, "inline exception preflight disagrees with clone")
        if (replacement == kind) { return }
        let success = dst.CreateBlock(group)
        MoveSuffix(dst.ReadLink(expr).next, success)
        let operands = ArenaOptOperands(dst, expr).concat([dst.ReadBlock(success).value, handler])
        let words = ArenaOptWords(dst, expr)
        if (replacement == ExprKind.TRY_APPLY) { words[2] = 0 }
        ArenaOptRewrite(dst, expr, replacement, operands, words)
    }

    // INVALID rejects the call before changing its CFG. Existing exception
    // terminators need handler composition to preserve the caller's catches.
    private func ThrowingForm(body: ChirBodyReader, expr: ExprId, kind: ExprKind,
        substitute!: Bool = false): ExprKind {
        return match (kind) {
            case ExprKind.APPLY =>
                let value = body.Operand(expr, 0)
                let raw = body.ReadValue(value).typeId
                let signature = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaValueTag(value) == ARENA_FUNCTION) {
                    let row = types.ReadFunction(body.ReadValue(value).meta)
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.DOES_NOT_THROW)) { return kind }
                    if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.FOREIGN)) { return ExprKind.INVALID }
                }
                if (signature == ARENA_INVALID_ID || (types.ReadType(signature).flags & 2) != 0 ||
                    ArenaCallPayload(body, body.Payload(expr)).isSuperCall) {
                    ExprKind.INVALID
                }
                else { ExprKind.TRY_APPLY }
            case ExprKind.INVOKE => ExprKind.TRY_INVOKE
            case ExprKind.INTRINSIC => ArenaInlineIntrinsicThrowingForm(body, expr)
            case ExprKind.ALLOCATE =>
                let raw = ArenaPayloadType(body, expr)
                let allocated = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (ArenaOptKind(types, allocated, TypeKind.TYPE_THIS) || IsGenericRelated(types, allocated)) {
                    ExprKind.INVALID
                }
                else { kind }
            case ExprKind.LSHIFT => ExprKind.TRY_LSHIFT
            case ExprKind.RSHIFT => ExprKind.TRY_RSHIFT
            case ExprKind.DIV | ExprKind.MOD =>
                // BCHIR's exception form forces THROWING. Keep the call if
                // changing strategy could also change signed overflow behavior.
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return ExprKind.INVALID }
                if (kind == ExprKind.DIV) { ExprKind.TRY_DIV } else { ExprKind.TRY_MOD }
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                if (body.WordAt(body.Payload(expr), 0) != 3u64) { return kind }
                match (kind) {
                    case ExprKind.NEG => ExprKind.TRY_NEG
                    case ExprKind.ADD => ExprKind.TRY_ADD
                    case ExprKind.SUB => ExprKind.TRY_SUB
                    case ExprKind.MUL => ExprKind.TRY_MUL
                    case _ => ExprKind.TRY_EXP
                }
            case ExprKind.NUMERIC_CAST =>
                let raw = body.ReadValue(body.ReadExpr(expr).result).typeId
                let target = if (substitute) { ArenaOptSubstitute(types, raw, bindings) } else { raw }
                if (ArenaOptKind(types, target, TypeKind.TYPE_RUNE)) { return ExprKind.INVALID }
                if (body.WordAt(body.Payload(expr), 0) == 3u64) { ExprKind.INVALID } else { kind }
            case ExprKind.CLASS_STATIC_CAST =>
                if (substitute && IsGenericRelated(types, body.ReadValue(body.Operand(expr, 0)).typeId)) {
                    ExprKind.INVALID
                } else { kind }
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT |
                ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.LOAD | ExprKind.STORE | ExprKind.GET_ELEMENT_REF |
                ExprKind.STORE_ELEMENT_REF | ExprKind.CONSTANT | ExprKind.DEBUGEXPR |
                ExprKind.TUPLE | ExprKind.FIELD | ExprKind.INSTANCEOF |
                ExprKind.UNBOX_TO_VALUE | ExprKind.UNBOX_TO_REF |
                ExprKind.GET_EXCEPTION => kind
            case _ => ExprKind.INVALID
        }
    }
}
