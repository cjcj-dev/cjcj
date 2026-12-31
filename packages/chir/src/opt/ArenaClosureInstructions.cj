package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

private struct PreparedIndirectCall {
    let expr: ExprId
    let invokeKind: ExprKind
    let method: FuncId
    let parent: ChirTypeId

    init(expr: ExprId, invokeKind: ExprKind, method: FuncId, parent: ChirTypeId) {
        this.expr = expr
        this.invokeKind = invokeKind
        this.method = method
        this.parent = parent
    }
}

private struct PreparedCastRewrite {
    let expr: ExprId
    let replacement: ExprKind

    init(expr: ExprId, replacement: ExprKind) {
        this.expr = expr
        this.replacement = replacement
    }
}

extend ArenaClosureConversionPass {
    func ConvertInstructionsParallel(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        skip: Array<Bool>): Unit {
        let countInt = min(Int64(count), bodies.size)
        let indirectCalls = Array<Option<ArrayList<ExprId>>>(countInt, repeat: None)
        let castRewrites = Array<Option<ArrayList<PreparedCastRewrite>>>(countInt, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(countInt, { id =>
                if (skip[id]) { return }
                let body = bodies[id] ?? return
                var calls: Option<ArrayList<ExprId>> = None
                var casts: Option<ArrayList<PreparedCastRewrite>> = None
                let exprCount = body.ExprCount()
                for (expr in 0..exprCount) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (kind == ccApplyKind || kind == ccTryApplyKind) {
                        let callee = body.Operand(expr, 0)
                        if (ArenaValueTag(callee) == ARENA_FUNCTION) { continue }
                        let original = ValueType(body, callee)
                        if (!IsCJFunction(StripRefs(original)) && !IsClosureClass(original)) { continue }
                        calls = Some(AppendClosureItem(calls, expr))
                        continue
                    }
                    if (kind != ccCastKind && kind != ccBoxExprKind && kind != ccUnboxExprKind) { continue }
                    let sourceType = ValueType(body, body.Operand(expr, 0))
                    let targetType = ValueType(body, row.result)
                    let source = IsCJFunction(sourceType) || IsClosureValue(sourceType)
                    let target = IsCJFunction(targetType) || IsClosureValue(targetType)
                    let replacement = if (kind == ccCastKind) {
                        if (target && !source) { Some(ExprKind.BOX) }
                        else if (source && !target) { Some(ExprKind.UNBOX_TO_VALUE) }
                        else { None<ExprKind> }
                    } else if (kind == ccBoxExprKind) {
                        if (source) { Some(ExprKind.CLASS_STATIC_CAST) } else { None<ExprKind> }
                    } else {
                        if (target) { Some(ExprKind.CLASS_STATIC_CAST) } else { None<ExprKind> }
                    }
                    if (let Some(rep) <- replacement) {
                        casts = Some(AppendClosureItem(casts, PreparedCastRewrite(expr, rep)))
                    }
                }
                indirectCalls[id] = calls
                castRewrites[id] = casts
            })
        })
        let preparedCalls = Array<Option<ArrayList<PreparedIndirectCall>>>(countInt, repeat: None)
        let editIds = ArrayList<Int64>()
        for (id in 0..countInt) {
            if (let Some(calls) <- indirectCalls[id]) {
                let body = bodies[id].getOrThrow()
                let prepared = ArrayList<PreparedIndirectCall>(calls.size)
                for (expr in calls) {
                    let kind = body.ReadExpr(expr).kind
                    let result = body.ReadExpr(expr).result
                    let callee = body.Operand(expr, 0)
                    let original = ValueType(body, callee)
                    let closure = ConvertType(original)
                    if (!IsClosureClass(closure)) { continue }
                    var parent = StripRefs(closure)
                    var def = types.ReadDefinition(types.ReadType(parent).defId)
                    while (!ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.ABSTRACT)) {
                        parent = Parent(parent)
                        def = types.ReadDefinition(types.ReadType(parent).defId)
                    }
                    if (IsCJFunction(original) && HasGenerics(original) && types.ReadType(parent).argLen != 0) {
                        let args = Array<ChirTypeId>(Int64(body.FirstSuccessor(expr)), { i =>
                            if (i + 1 == Int64(body.FirstSuccessor(expr))) { ValueType(body, result) }
                            else { ValueType(body, body.Operand(expr, UInt32(i + 1))) }
                        })
                        let old = Args(parent)
                        parent = ClassType(types.ReadType(parent).defId,
                            Array<ChirTypeId>(old.size, { i => if (HasGenerics(old[i])) { ConvertType(args[i], concrete: false) } else { old[i] } }),
                            mode: types.ReadType(parent).modal)
                    }
                    let method = types.DeclarationIdAt(def.methods, 0)
                    let invoke = if (kind == ccApplyKind) { ExprKind.INVOKE } else { ExprKind.TRY_INVOKE }
                    prepared.add(PreparedIndirectCall(expr, invoke, method, parent))
                }
                if (!prepared.isEmpty()) { preparedCalls[id] = Some(prepared) }
            }
            if (let None <- preparedCalls[id] && let None <- castRewrites[id]) { continue }
            editIds.add(id)
        }
        if (editIds.isEmpty()) { return }
        let editArr = editIds.toArray()
        let overflow = UInt64(OverflowStrategyIndex(OverflowStrategy.NA))
        // The workers only read these empty lists when a body has just one kind of edit.
        let noCalls = ArrayList<PreparedIndirectCall>(0)
        let noCasts = ArrayList<PreparedCastRewrite>(0)
        types.WithReadOnlyTypes({ =>
            RunParallel(editArr.size, { k =>
                let id = editArr[k]
                let body = bodies[id].getOrThrow()
                EnsureUnfrozen(body)
                let calls = preparedCalls[id] ?? noCalls
                let casts = castRewrites[id] ?? noCasts
                var ci = 0
                var ki = 0
                // Merge both lists in expression order so each rewrite sees earlier edits.
                while (ci < calls.size || ki < casts.size) {
                    if (ki == casts.size || (ci < calls.size && calls[ci].expr < casts[ki].expr)) {
                        let item = calls[ci]
                        ci++
                        Rewrite(body, item.expr, item.invokeKind,
                            AppendArrays([FuncRef(body, item.method)], Operands(body, item.expr)),
                            [0u64, UInt64(item.parent), overflow, 1u64, 0u64])
                    } else {
                        let item = casts[ki]
                        ki++
                        Rewrite(body, item.expr, item.replacement, Operands(body, item.expr), [])
                    }
                }
            })
        })
    }
}
