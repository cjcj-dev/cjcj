package cjcj::chir

import std.collection.ArrayList
import std.core.Box as CoreBox
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine}
import cjcj::basic.Range as BasicRange
import cjcj::utils.OverflowStrategy

func ArenaAnnotationBits(body: ChirFuncArena, span: ArenaSpan, kind: UInt8, fallback: UInt64): UInt64 {
    for (i in 0..span.len) {
        let row = body.ReadAnnotation(span, i)
        if (row.kind == kind && row.present) { return row.bits }
    }
    return fallback
}

// Rewrites the expression's annotation rows as "every row of another kind, in order, then (kind, bits)".
// The span is read once (each ExprAnnotations call is a sparse-table lookup) and the result is sized
// exactly, so no intermediate ArrayList is grown and copied.
func ArenaSetExprAnnotation(body: ChirFuncArena, e: ExprId, kind: UInt8, bits: UInt64): Unit {
    let span = body.ExprAnnotations(e)
    var kept = 0
    for (i in 0..span.len) {
        if (body.ReadAnnotation(span, i).kind != kind) { kept++ }
    }
    let rows = Array<ArenaAnnotationSlot>(kept + 1, repeat: ArenaAnnotationSlot(kind, bits))
    var slot = 0
    for (i in 0..span.len) {
        let row = body.ReadAnnotation(span, i)
        if (row.kind != kind) {
            rows[slot] = row
            slot++
        }
    }
    body.SetExprAnnotations(e, rows)
}

// Get uses [array, indices...], set uses [array reference, value, indices...].
// Every dimension must prove its own lower and upper bound.
func ArenaVArrayTarget(body: ChirFuncArena, e: ExprId, check: (ValId, UInt64, UInt32) -> UInt32): UInt32 {
    let kind = ArenaKind(body, e)
    if (kind != ExprKind.INTRINSIC && kind != ExprKind.TRY_INTRINSIC) { return ARENA_INVALID_ID }
    let intrinsic = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(e), 1)))
    if (intrinsic != IntrinsicKind.VARRAY_GET && intrinsic != IntrinsicKind.VARRAY_SET) { return ARENA_INVALID_ID }
    let start = if (intrinsic == IntrinsicKind.VARRAY_GET) { 1u32 } else { 2u32 }
    if (body.FirstSuccessor(e) <= start) { return ARENA_INVALID_ID }
    let types = body.Types()
    var ty = body.ReadValue(body.Operand(e, 0)).typeId
    if (types.ReadType(ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) { ty = types.TypeArgument(ty, 0) }
    var target = 0u32
    for (i in start..body.FirstSuccessor(e)) {
        let row = types.ReadType(ty)
        if (row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))) { return ARENA_INVALID_ID }
        let dimension = check(body.Operand(e, i), row.auxBits, i - start)
        if (dimension == 1 || target == 0) { target = dimension }
        ty = types.TypeArgument(ty, 0)
    }
    return target
}

func ArenaBoundsHint(num: ArenaNumber, range: ArenaInterval, length: UInt64, dimension: UInt32): String {
    if (!range.Single()) {
        return "range of index ${dimension} is [${num.Text(range.lo)}, ${num.Text(range.hi)}], however the array size is ${length}"
    }
    if (range.lo < num.sign) { return "array index can not be negative" }
    return "array index ${num.Text(range.lo)} is past the end of array (which contains ${length} elements)"
}

private class ArenaRangeEdits {
    let constants = ArrayList<(ExprId, ConstSlot)>(0)
    var prepared: Array<ConstId> = []
    let branches = ArrayList<(ExprId, ValId)>(0)
    let bounds = ArrayList<ExprId>(0)
    let overflow = ArrayList<ExprId>(0)
}

public class ArenaRangePropagation {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64,
        targetPtrBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8), diag!: Option<DiagnosticEngine> = None): Int64 {
        let count = if (diag.isSome()) { Int64(pkg.typeArena.FunctionCount()) } else { 0 }
        // Out-of-bounds reports are rare; keep a slot empty until its function produces one.
        let reports = Array<Option<ArrayList<(BasicRange, String)>>>(count, repeat: None)
        let types = pkg.typeArena
        let names = ArenaArrayNames(types.strings)
        let edits = Array<Option<ArenaRangeEdits>>(Int64(types.FunctionCount()), repeat: None)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                let report = { location: BasicRange, hint: String =>
                    let i = Int64(id)
                    let out = reports[i] ?? ArrayList<(BasicRange, String)>()
                    out.add((location, hint))
                    reports[i] = Some(out)
                }
                edits[Int64(id)] = CollectEdits(body, names, targetPtrBits, if (count != 0) { Some(report) } else { None })
            })
        })
        for (entry in edits) {
            if (let Some(plan) <- entry) {
                if (!plan.constants.isEmpty()) {
                    plan.prepared = Array<ConstId>(plan.constants.size, { i => types.InternConstant(plan.constants[i][1]) })
                }
            }
        }
        let changes = types.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                let plan = edits[Int64(body.FunctionId())] ?? return 0i64
                ApplyEdits(body, plan)
            })
        })
        if (let Some(engine) <- diag) {
            for (slot in reports) {
                let functionReports = slot ?? continue
                for ((range, hint) in functionReports) {
                    let report = engine.DiagnoseRefactor(DiagKindRefactor.chir_idx_out_of_bounds, range)
                    report.AddMainHintArguments(hint)
                    report.Emit()
                }
            }
        }
        return changes
    }

    private static func CollectEdits(body: ChirFuncArena, names: ArenaArrayNames, targetPtrBits: UInt64,
        report: Option<(BasicRange, String) -> Unit>): Option<ArenaRangeEdits> {
        let analysis = ArenaRangeAnalysis(body, names, true, targetPtrBits)
        let edits = CoreBox<Option<ArenaRangeEdits>>(None)
        let plan = { =>
            let pending = edits.value ?? ArenaRangeEdits()
            edits.value = Some(pending)
            pending
        }
        analysis.VisitExpressions({ e, kind, row =>
            let result = row.result
            let selected = analysis.Selected(e, kind)
            if (selected != ARENA_INVALID_ID) {
                plan().branches.add((e, body.Operand(e, body.FirstSuccessor(e) + selected)))
            } else if (result != ARENA_INVALID_ID && !ArenaOpcodeIsTerminator(row.kind) &&
                (ArenaCompare(kind) || ArenaArith(kind) || kind == ExprKind.NOT || kind == ExprKind.AND ||
                    kind == ExprKind.OR || kind == ExprKind.BITNOT || kind == ExprKind.BITAND || kind == ExprKind.BITOR ||
                    kind == ExprKind.BITXOR || kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT || kind == ExprKind.EXP ||
                    kind == ExprKind.NUMERIC_CAST || kind == ExprKind.LOAD || kind == ExprKind.FIELD)) {
                let num = analysis.Number(result)
                let range = analysis.Range(result)
                if (num.width != 0 && range.Single()) {
                    var literal = ConstSlot()
                    literal.kind = if (num.kind == 15) { 1u8 } else { 2u8 }
                    literal.typeId = body.ReadValue(result).typeId
                    literal.bits = num.Bits(range.lo)
                    plan().constants.add((e, literal))
                }
            }
            if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
                let annotations = body.ExprAnnotations(e)
                let target = analysis.VArrayTarget(e, outOfBounds: { num, range, length, dimension =>
                    if (let Some(out) <- report) {
                        let warning = ArenaAnnotationBits(body, annotations, CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, 0)
                        let (hasWarning, warningRange) = ToRangeIfNotZero(body.DecodeLocation(warning))
                        let location = if (hasWarning) { warningRange } else { ToRange(body.DecodeLocation(row.packedLoc)) }
                        out(location, ArenaBoundsHint(num, range, length, dimension))
                    }
                })
                if (target == 0 && ArenaAnnotationBits(body, annotations, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1) != 0) {
                    plan().bounds.add(e)
                }
            }
            let op = PlainExprKind(kind)
            if (ArenaArith(op) && result != ARENA_INVALID_ID &&
                ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0) == 0 &&
                ProvesNoOverflow(body, analysis, e, op, result)) { plan().overflow.add(e) }
        })
        return edits.value
    }

    private static func ApplyEdits(body: ChirFuncArena, edits: ArenaRangeEdits): Int64 {
        for (e in edits.bounds) { ArenaSetExprAnnotation(body, e, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0) }
        for (e in edits.overflow) { ArenaSetExprAnnotation(body, e, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
        for (i in 0..edits.prepared.size) { FoldConstant(body, edits.constants[i][0], edits.prepared[i]) }
        for ((e, target) in edits.branches) {
            let parent = body.ReadLink(e).parent
            let loc = body.ReadExpr(e).packedLoc
            body.RemoveExpr(e)
            body.AppendExpr(parent, ExprKind.GOTO, [target], loc: loc)
        }
        return edits.prepared.size + edits.branches.size + edits.bounds.size + edits.overflow.size
    }

    private static func ProvesNoOverflow(body: ChirFuncArena, analysis: ArenaRangeAnalysis, e: ExprId,
        op: ExprKind, result: ValId): Bool {
        let num = analysis.Number(result)
        if (num.width == 0 || num.kind == 15) { return false }
        let division = op == ExprKind.DIV || op == ExprKind.MOD
        let strategy = ArenaOverflow(body, e)
        if (!division && strategy != OverflowStrategy.THROWING) { return false }
        let x = analysis.Range(body.Operand(e, 0))
        let y = if (op == ExprKind.NEG) { x } else { analysis.Range(body.Operand(e, 1)) }
        if (division) {
            if (y.lo <= num.sign && y.hi >= num.sign) { return false }
            // Both LLVM sdiv and srem require excluding MIN / -1, even when
            // the Cangjie remainder or wrapping quotient is representable.
            return num.sign == 0 || x.lo != 0 || y.lo > num.sign - 1 || y.hi < num.sign - 1
        }
        for (a in 0..(if (x.Single()) { 1 } else { 2 })) {
            let lhs = if (a == 0) { x.lo } else { x.hi }
            for (b in 0..(if (y.Single()) { 1 } else { 2 })) {
                let rhs = if (b == 0) { y.lo } else { y.hi }
                if (ArenaArithmeticPoint(num, op, lhs, rhs, OverflowStrategy.THROWING).isOverflow) { return false }
            }
        }
        return true
    }

    private static func FoldConstant(body: ChirFuncArena, e: ExprId, literal: ConstId): Unit {
        let expr = body.ReadExpr(e)
        let link = body.ReadLink(e)
        let result = expr.result
        let ty = body.ReadValue(result).typeId
        let operand = body.CreateValue(ARENA_LITERAL, ty, meta: literal)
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
