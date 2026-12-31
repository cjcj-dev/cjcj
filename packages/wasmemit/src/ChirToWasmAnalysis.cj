package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*
import cjcj::utils.OverflowStrategy

func nonTryEquivalent(kind: ExprKind): ExprKind {
    match (kind) {
        case ExprKind.TRY_APPLY => ExprKind.APPLY
        case ExprKind.TRY_INVOKE => ExprKind.INVOKE
        case ExprKind.TRY_INVOKESTATIC => ExprKind.INVOKESTATIC
        case ExprKind.TRY_ADD => ExprKind.ADD
        case ExprKind.TRY_SUB => ExprKind.SUB
        case ExprKind.TRY_MUL => ExprKind.MUL
        case ExprKind.TRY_DIV => ExprKind.DIV
        case ExprKind.TRY_MOD => ExprKind.MOD
        case ExprKind.TRY_NEG => ExprKind.NEG
        case ExprKind.TRY_EXP => ExprKind.EXP
        case ExprKind.TRY_LSHIFT => ExprKind.LSHIFT
        case ExprKind.TRY_RSHIFT => ExprKind.RSHIFT
        case ExprKind.TRY_NUMERIC_CAST => ExprKind.NUMERIC_CAST
        case ExprKind.TRY_INTRINSIC => ExprKind.INTRINSIC
        case ExprKind.TRY_ALLOCATE => ExprKind.ALLOCATE
        case ExprKind.TRY_RAW_ARRAY_ALLOCATE => ExprKind.RAW_ARRAY_ALLOCATE
        case _ => kind
    }
}

func overflowStrategyOf(body: ChirBodyReader, eid: ExprId): OverflowStrategy {
    let payload = body.Payload(eid)
    if (payload.len == 0u32) { return OverflowStrategy.NA }
    match (body.WordAt(payload, 0u32)) {
        case 1 => OverflowStrategy.CHECKED
        case 2 => OverflowStrategy.WRAPPING
        case 3 => OverflowStrategy.THROWING
        case 4 => OverflowStrategy.SATURATING
        case _ => OverflowStrategy.NA
    }
}

private func annotationBits(body: ChirBodyReader, eid: ExprId, kind: UInt8, defaultVal: UInt64): UInt64 {
    let span = body.ExprAnnotations(eid)
    for (i in 0u32..span.len) {
        let slot = body.ReadAnnotation(span, i)
        if (slot.kind == kind) { return slot.bits }
    }
    return defaultVal
}

func hasNeverOverflowAnnotation(body: ChirBodyReader, eid: ExprId): Bool {
    return annotationBits(body, eid, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0u64) != 0u64
}

func needsArrayBoundCheck(body: ChirBodyReader, eid: ExprId): Bool {
    return annotationBits(body, eid, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1u64) != 0u64
}

// Imports must be declared before any Wasm function. Use the same expression
// kinds and annotation defaults as the lowering pass when predicting traps.
func scanRuntimeImportNeeds(wirePkg: ChirArenaWirePackage): (Bool, Bool) {
    let wireTypes = wirePkg.types
    let definedFuncs = HashSet<FuncId>()
    for (body in wirePkg.functions) {
        if (body.RootGroup() != ARENA_INVALID_ID) {
            let _ = definedFuncs.add(body.FunctionId())
        }
    }
    var needPrint = false
    var needPanic = false
    for (body in wirePkg.functions) {
        let rootId = body.RootGroup()
        if (rootId == ARENA_INVALID_ID) { continue }
        let root = body.ReadGroup(rootId)
        let blocksSpan = ArenaSpan(start: root.blockStart, len: root.blockLen)
        for (bi in 0..blocksSpan.len) {
            let blk = body.ReadBlock(body.IdAt(blocksSpan, bi))
            var eid = blk.firstExpr
            while (eid != ARENA_INVALID_ID) {
                let erow = body.ReadExpr(eid)
                let kind = nonTryEquivalent(ArenaExprKind(erow.kind))
                match (kind) {
                    case ExprKind.RAISE_EXCEPTION | ExprKind.INVOKE =>
                        needPanic = true
                    case ExprKind.DIV | ExprKind.MOD | ExprKind.LSHIFT | ExprKind.RSHIFT =>
                        if (!hasNeverOverflowAnnotation(body, eid)) {
                            needPanic = true
                        }
                    case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP | ExprKind.NUMERIC_CAST =>
                        // Rune validity is independent of the arithmetic overflow strategy.
                        if (kind == ExprKind.NUMERIC_CAST && erow.result != ARENA_INVALID_ID &&
                            wireTypes.ReadType(body.ReadValue(erow.result).typeId).kind == UInt8(TypeKindIndex(TypeKind.TYPE_RUNE))) {
                            needPanic = true
                        } else if (!hasNeverOverflowAnnotation(body, eid)) {
                            let strategy = overflowStrategyOf(body, eid)
                            if (strategy == OverflowStrategy.CHECKED || strategy == OverflowStrategy.THROWING) {
                                needPanic = true
                            }
                        }
                    case ExprKind.INTRINSIC =>
                        let ik = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(eid), 1u32)))
                        if ((ik == IntrinsicKind.ARRAY_GET || ik == IntrinsicKind.ARRAY_SET) &&
                            needsArrayBoundCheck(body, eid)) {
                            needPanic = true
                        }
                    case ExprKind.APPLY =>
                        let calleeVal = body.Operand(eid, 0u32)
                        if (ArenaValueTag(calleeVal) == 4u8) {
                            let calleeFid = body.ReadValue(calleeVal).meta
                            if (!definedFuncs.contains(calleeFid)) {
                                let nameId = wireTypes.ReadFunction(calleeFid).name
                                let rawName = if (nameId == ARENA_INVALID_ID) { "" } else { wireTypes.ReadString(nameId) }
                                let fname = if (rawName.startsWith("@")) { rawName[1..] } else { rawName }
                                if (fname.startsWith("_CNat7println") || fname.startsWith("_CNat5print") ||
                                    fname.startsWith("_CNat8eprintln")) {
                                    needPrint = true
                                } else if (fname == "_CNat6StringixHl" || fname == "_CNat5ArrayIG_EixHl" ||
                                    fname == "_CNat5ArrayIG_EixHlG_") {
                                    needPanic = true
                                }
                            }
                        }
                    case _ => ()
                }
                if (needPrint && needPanic) { return (true, true) }
                eid = body.ReadLink(eid).next
            }
        }
    }
    return (needPrint, needPanic)
}
