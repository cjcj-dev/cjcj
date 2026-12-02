package cjcj::chir

import std.collection.ArrayList
import cjcj::utils.OverflowStrategy

func ArenaAnnotationBits(body: ChirFuncArena, span: ArenaSpan, kind: UInt8, fallback: UInt64): UInt64 {
    for (i in 0..span.len) {
        let row = body.ReadAnnotation(span, i)
        if (row.kind == kind && row.present) { return row.bits }
    }
    return fallback
}

private func SetRangeAnnotation(body: ChirFuncArena, e: ExprId, kind: UInt8, bits: UInt64): Unit {
    let rows = ArrayList<ArenaAnnotationSlot>()
    for (i in 0..body.ExprAnnotations(e).len) {
        let row = body.ReadAnnotation(body.ExprAnnotations(e), i)
        if (row.kind != kind) { rows.add(row) }
    }
    rows.add(ArenaAnnotationSlot(kind, bits))
    body.SetExprAnnotations(e, rows.toArray())
}

// Get uses [array, indices...], set uses [array reference, value, indices...].
// Every dimension must prove its own lower and upper bound.
func ArenaVArrayDimensions(body: ChirFuncArena, e: ExprId, check: (ValId, UInt64) -> Bool): Bool {
    let kind = ArenaKind(body, e)
    if (kind != ExprKind.INTRINSIC && kind != ExprKind.TRY_INTRINSIC) { return false }
    let intrinsic = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(e), 1)))
    if (intrinsic != IntrinsicKind.VARRAY_GET && intrinsic != IntrinsicKind.VARRAY_SET) { return false }
    let start = if (intrinsic == IntrinsicKind.VARRAY_GET) { 1u32 } else { 2u32 }
    if (body.FirstSuccessor(e) <= start) { return false }
    let types = body.Types()
    var ty = body.ReadValue(body.Operand(e, 0)).typeId
    if (types.ReadType(ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) { ty = types.TypeArgument(ty, 0) }
    for (i in start..body.FirstSuccessor(e)) {
        let row = types.ReadType(ty)
        if (row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY)) || !check(body.Operand(e, i), row.auxBits)) {
            return false
        }
        ty = types.TypeArgument(ty, 0)
    }
    return true
}

public class ArenaRangePropagation {
    public static func Run(body: ChirFuncArena): Int64 {
        let analysis = ArenaRangeAnalysis(body)
        let constants = ArrayList<(ExprId, UInt64)>()
        let branches = ArrayList<(ExprId, ValId)>()
        let bounds = ArrayList<ExprId>()
        let overflow = ArrayList<ExprId>()
        analysis.Visit({ e =>
            let kind = ArenaKind(body, e)
            let result = body.ReadExpr(e).result
            let selected = analysis.Selected(e)
            if (selected != ARENA_INVALID_ID) {
                branches.add((e, body.Operand(e, body.FirstSuccessor(e) + selected)))
            } else if (result != ARENA_INVALID_ID && !body.IsTerminator(e) &&
                (ArenaCompare(kind) || ArenaArith(kind) || kind == ExprKind.NOT || kind == ExprKind.AND ||
                    kind == ExprKind.OR || kind == ExprKind.BITNOT || kind == ExprKind.BITAND || kind == ExprKind.BITOR ||
                    kind == ExprKind.BITXOR || kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT || kind == ExprKind.EXP ||
                    kind == ExprKind.NUMERIC_CAST || kind == ExprKind.LOAD)) {
                let num = ArenaNumberFor(body, result)
                let range = analysis.Range(result)
                if (num.width != 0 && range.Single()) { constants.add((e, num.Bits(range.lo))) }
            }
            if (ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1) != 0 &&
                ArenaVArrayDimensions(body, e, { index, length =>
                    let num = ArenaNumberFor(body, index)
                    let range = analysis.Range(index)
                    num.width != 0 && range.lo >= num.sign && num.Bits(range.hi) < length
                })) { bounds.add(e) }
            if (ArenaArith(PlainExprKind(kind)) && result != ARENA_INVALID_ID &&
                ArenaOverflow(body, e) == OverflowStrategy.THROWING &&
                ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0) == 0 &&
                ProvesNoOverflow(body, analysis, e)) { overflow.add(e) }
        })
        for (e in bounds) { SetRangeAnnotation(body, e, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0) }
        for (e in overflow) { SetRangeAnnotation(body, e, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
        for ((e, bits) in constants) { FoldConstant(body, e, bits) }
        for ((e, target) in branches) {
            let parent = body.ReadLink(e).parent
            let loc = body.ReadExpr(e).packedLoc
            body.RemoveExpr(e)
            body.AppendExpr(parent, ExprKind.GOTO, [target], loc: loc)
        }
        return constants.size + branches.size + bounds.size + overflow.size
    }

    private static func ProvesNoOverflow(body: ChirFuncArena, analysis: ArenaRangeAnalysis, e: ExprId): Bool {
        let op = PlainExprKind(ArenaKind(body, e))
        let num = ArenaNumberFor(body, body.ReadExpr(e).result)
        if (num.width == 0 || num.kind == 15) { return false }
        let x = analysis.Range(body.Operand(e, 0))
        let y = if (op == ExprKind.NEG) { x } else { analysis.Range(body.Operand(e, 1)) }
        if ((op == ExprKind.DIV || op == ExprKind.MOD) && y.lo <= num.sign && y.hi >= num.sign) { return false }
        for (a in [x.lo, x.hi]) {
            for (b in [y.lo, y.hi]) {
                if (ArenaArithmeticPoint(num, op, a, b, OverflowStrategy.THROWING).isOverflow) { return false }
            }
        }
        return true
    }

    private static func FoldConstant(body: ChirFuncArena, e: ExprId, bits: UInt64): Unit {
        let expr = body.ReadExpr(e)
        let link = body.ReadLink(e)
        let result = expr.result
        let ty = body.ReadValue(result).typeId
        var literal = ConstSlot()
        literal.kind = if (ArenaNumberFor(body, result).kind == 15) { 1u8 } else { 2u8 }
        literal.bits = bits
        literal.typeId = ty
        let id = (body.Types() as ChirTypeArena).getOrThrow().InternConstant(literal)
        let operand = body.CreateValue(ARENA_LITERAL, ty, meta: id)
        // Keep the result ValId, including references outside the operand use list.
        let scratch = body.CreateValue(ARENA_LOCAL, ty)
        let annotations = body.ExprAnnotations(e)
        let attrs = body.ExprAttributes(e)
        body.ReplaceUses(result, scratch)
        body.RemoveExpr(e)
        let replacement = if (link.next == ARENA_INVALID_ID) {
            body.AppendExpr(link.parent, ExprKind.CONSTANT, [operand], result: result, loc: expr.packedLoc)
        } else { body.InsertBefore(link.next, ExprKind.CONSTANT, [operand], result: result, loc: expr.packedLoc) }
        body.ReplaceUses(scratch, result)
        body.SetExprAttributes(replacement, attrs[0], attrs[1])
        if (annotations.len > 0) {
            body.SetExprAnnotations(replacement, Array<ArenaAnnotationSlot>(Int64(annotations.len),
                { i => body.ReadAnnotation(annotations, UInt32(i)) }))
        }
    }
}
