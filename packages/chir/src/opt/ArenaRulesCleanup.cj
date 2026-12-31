package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OptimizationFlag}
import std.collection.*

private func ClearBlockAttr(body: ChirFuncArena, block: BlockId, attr: Attribute): Unit {
    let (low, high) = body.ValueAttributes(body.ReadBlock(block).value)
    let mask = 1u64 << UInt64(AttributeIndex(attr))
    if ((low & mask) != 0) { body.SetBlockAttributes(block, low & (UInt64.Max ^ mask), high) }
}

public func ArenaClearUnreachableMarkBlock(arena: ChirArenaPackage, jobs: Int64): Unit {
    arena.typeArena.WithReadOnlyTypes({ =>
        ArenaForEachFunction(arena, jobs, { _, body =>
            body.Unfreeze()
            for (block in 0..body.BlockCount()) { ClearBlockAttr(body, block, Attribute.UNREACHABLE) }
        })
    })
}

private func WithoutMatchCase(body: ChirFuncArena, span: ArenaSpan): Option<Array<ArenaAnnotationSlot>> {
    for (i in 0..span.len) {
        if (body.ReadAnnotation(span, i).kind != CHIRFB_ANNOTATION_MATCH_CASE_ID) { continue }
        let keep = ArrayList<ArenaAnnotationSlot>()
        for (j in 0..span.len) {
            let row = body.ReadAnnotation(span, j)
            if (row.kind != CHIRFB_ANNOTATION_MATCH_CASE_ID) { keep.add(row) }
        }
        return Some(keep.toArray())
    }
    return None
}

public func ArenaClearMatchMetadata(arena: ChirArenaPackage, jobs: Int64): Unit {
    let mask = 1u64 << UInt64(AttributeIndex(Attribute.MATCH_PATTERN))
    arena.typeArena.WithReadOnlyTypes({ =>
        ArenaForEachFunction(arena, jobs, { _, body =>
            body.Unfreeze()
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                if (ArenaValueTag(value) == ARENA_BLOCK) {
                    ClearBlockAttr(body, body.ReadValue(value).meta, Attribute.MATCH_PATTERN)
                }
                if (let Some(keep) <- WithoutMatchCase(body, body.ValueAnnotations(value))) {
                    body.SetValueAnnotations(value, keep)
                }
            }
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr)) { continue }
                let (low, high) = body.ExprAttributes(expr)
                if ((low & mask) != 0) { body.SetExprAttributes(expr, low & (UInt64.Max ^ mask), high) }
                if (let Some(keep) <- WithoutMatchCase(body, body.ExprAnnotations(expr))) {
                    body.SetExprAnnotations(expr, keep)
                }
            }
        })
    })
}

private class NothingCleanup {
    let body: ChirFuncArena
    var skipVic = false
    private var removedLambda = false

    private let nothingTypes: Array<Bool>

    init(body: ChirFuncArena, nothingTypes: Array<Bool>) {
        this.body = body
        this.nothingTypes = nothingTypes
    }

    func Run(): Int64 {
        var changes = 0i64
        for (group in 0..body.GroupCount()) {
            let row = body.ReadGroup(group)
            if (row.entry != ARENA_INVALID_ID && ArenaCallableEntry(body, group) == ARENA_INVALID_ID) {
                ClearImpossibleGroup(group)
                skipVic = true
                changes++
            }
        }
        for (block in 0..body.BlockCount()) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (ProducesNothing(expr)) {
                    if (!body.IsTerminator(expr)) {
                        TruncateAfter(block, expr)
                        changes++
                    } else if ([ExprKind.TRY_APPLY, ExprKind.TRY_INVOKE, ExprKind.TRY_INVOKESTATIC].contains(
                        ArenaKind(body, expr))) {
                        let dest = body.CreateBlock(body.ReadBlock(block).group)
                        AppendExit(dest, InRegion(block))
                        let first = body.FirstSuccessor(expr)
                        let success = body.Operand(expr, first)
                        for (i in first..body.OperandCount(expr)) {
                            if (body.Operand(expr, i) == success) { body.ReplaceSuccessor(expr, i - first, dest) }
                        }
                        changes++
                    }
                    break
                }
                expr = body.ReadLink(expr).next
            }
        }
        if (removedLambda) { ClearDeletedLambdaReferences() }
        return changes
    }

    private func ProducesNothing(expr: ExprId): Bool {
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID) { return false }
        let ty = body.ReadValue(result).typeId
        let isNothing = if (Int64(ty) < nothingTypes.size) { nothingTypes[Int64(ty)] }
            else { ArenaOptKind(body.Types(), ty, TypeKind.TYPE_NOTHING) }
        if (!isNothing) { return false }
        return ArenaKind(body, expr) != ExprKind.CONSTANT ||
            body.Types().ReadConstant(body.ReadValue(body.Operand(expr, 0)).meta).kind != UInt8(LiteralKindIndex(LiteralKind.NULL))
    }

    private func TruncateAfter(block: BlockId, expr: ExprId): Unit {
        while (body.ReadBlock(block).lastExpr != expr) { Erase(body.ReadBlock(block).lastExpr) }
        AppendExit(block, InRegion(block))
    }

    private func Blocks(group: GroupId): Array<BlockId> {
        let row = body.ReadGroup(group)
        let span = ArenaSpan(start: row.blockStart, len: row.blockLen)
        return Array<BlockId>(Int64(span.len), { i => body.IdAt(span, UInt32(i)) })
    }

    private func ClearImpossibleGroup(group: GroupId): Unit {
        let row = body.ReadGroup(group)
        let blocks = Blocks(group)
        for (block in blocks) {
            var expr = body.ReadBlock(block).lastExpr
            while (expr != ARENA_INVALID_ID) {
                let prev = body.ReadLink(expr).prev
                let keep = block == row.entry && ((row.returnValue != ARENA_INVALID_ID &&
                    body.ReadExpr(expr).result == row.returnValue) || (ArenaKind(body, expr) == ExprKind.DEBUGEXPR &&
                    ArenaValueTag(body.Operand(expr, 0)) == ARENA_PARAMETER))
                if (!keep) { Erase(expr) }
                expr = prev
            }
        }
        for (block in blocks) { if (block != row.entry) { body.RemoveBlock(block) } }
        AppendExit(row.entry, false)
    }

    private func Erase(expr: ExprId): Unit {
        if (ArenaKind(body, expr) == ExprKind.LAMBDA) { removedLambda = true }
        let children = body.DetachOwnedGroups(expr)
        let result = body.ReadExpr(expr).result
        // A successor may still reference a dead definition until the later CFG sweep.
        if (result != ARENA_INVALID_ID && body.ReadValue(result).userLen != 0) {
            body.ReplaceUses(result, ArenaOptLiteral(body, body.ReadValue(result).typeId, LiteralKind.NULL))
        }
        body.RemoveExpr(expr)
        for (group in children) {
            let blocks = Blocks(group)
            for (block in blocks) {
                while (body.ReadBlock(block).exprCount != 0) { Erase(body.ReadBlock(block).lastExpr) }
            }
            for (block in blocks) { body.RemoveBlock(block) }
            body.RemoveGroup(group)
        }
    }

    private func ClearDeletedLambdaReferences(): Unit {
        for (i in 0..body.ValueCount()) {
            let param = body.ValueIdAt(i)
            if (ArenaValueTag(param) != ARENA_PARAMETER) { continue }
            let helper = body.ParameterDefaultValue(param)
            if (ArenaValueTag(helper) == ARENA_LOCAL && body.ReadValue(helper).defExpr == ARENA_INVALID_ID) {
                body.SetParameterDefaultValue(param, ARENA_INVALID_ID)
            }
        }
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.LAMBDA) { continue }
            let payload = body.Payload(expr)
            let decl = ArenaLambdaPayload(body, payload).genericDecl
            if (decl != ARENA_INVALID_ID && body.IsDeleted(decl)) {
                let words = Array<UInt64>(7, { i => body.WordAt(payload, UInt32(i)) })
                words[6] = UInt64(ARENA_INVALID_ID)
                body.SetExprPayload(expr, words)
            }
        }
    }

    private func UnitResult(): ValId {
        var unit = TypeSlot()
        unit.kind = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
        return body.CreateValue(ARENA_LOCAL, (body.Types() as ChirTypeArena).getOrThrow().InternType(unit, []))
    }

    private func AppendExit(block: BlockId, endRegion: Bool): Unit {
        let ret = body.ReadGroup(body.ReadBlock(block).group).returnValue
        if (ret != ARENA_INVALID_ID) {
            let ty = body.Types().TypeArgument(body.ReadValue(ret).typeId, 0)
            let value = body.CreateValue(ARENA_LOCAL, ty)
            body.AppendExpr(block, ExprKind.CONSTANT, [ArenaOptLiteral(body, ty, LiteralKind.NULL)], result: value)
            body.AppendExpr(block, ExprKind.STORE, [value, ret], result: UnitResult())
        }
        if (endRegion) { body.AppendExpr(block, ExprKind.END_REGION, [], result: UnitResult()) }
        body.AppendExpr(block, ExprKind.EXIT, [])
    }

    private func InRegion(source: BlockId): Bool {
        let entry = body.ReadGroup(body.ReadBlock(source).group).entry
        if (entry == ARENA_INVALID_ID) { return false }
        let seen = HashSet<BlockId>()
        let pending = ArrayList<(BlockId, Int64)>([(entry, 0i64)])
        while (!pending.isEmpty()) {
            let index = pending.size - 1
            let (block, incoming) = pending[index]
            pending.remove(at: index)
            if (!seen.add(block)) { continue }
            var depth = incoming
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                match (ArenaKind(body, expr)) {
                    case ExprKind.START_REGION => depth++
                    case ExprKind.END_REGION => depth = max(0, depth - 1)
                    case _ => ()
                }
                expr = body.ReadLink(expr).next
            }
            if (block == source) { return depth > 0 }
            let term = body.ReadBlock(block).lastExpr
            if (term != ARENA_INVALID_ID) {
                for (i in body.FirstSuccessor(term)..body.OperandCount(term)) {
                    pending.add((body.ReadValue(body.Operand(term, i)).meta, depth))
                }
            }
        }
        return false
    }
}

public func ArenaNothingTypeExprElimination(arena: ChirArenaPackage, jobs: Int64): Unit {
    let types = arena.typeArena
    // Workers can intern types while rewriting. Previously interned types keep their kind.
    let nothingTypes = Array<Bool>(Int64(types.TypeCount()), { i =>
        types.ReadType(UInt32(i)).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
    })
    let skips = Array<Bool>(Int64(arena.typeArena.FunctionCount()), repeat: false)
    RunArenaLocalPass(arena, jobs, { body =>
        let fn = arena.typeArena.ReadFunction(body.FunctionId())
        if (ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) { return 0i64 }
        body.Unfreeze()
        let cleanup = NothingCleanup(body, nothingTypes)
        let changes = cleanup.Run()
        skips[Int64(body.FunctionId())] = cleanup.skipVic
        return changes
    })
    // Declaration annotations share a package pool. Update it after the body workers join.
    let metadata = arena.wireMetadata
    for (i in 0..skips.size) {
        if (!skips[i]) { continue }
        let id: FuncId = UInt32(i)
        var extra = metadata.funcs.get(id) ?? WireDeclExtra()
        let entries = ArrayList<ArenaAnnotationSlot>()
        for (j in 0..extra.annotations.len) {
            let row = metadata.annotations[extra.annotations.start + j]
            if (row.kind != CHIRFB_ANNOTATION_SKIP_CHECK) { entries.add(row) }
        }
        entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_VIC))))
        extra.annotations = metadata.annotations.Append(entries.toArray())
        metadata.funcs[id] = extra
    }
}

// SkipCP still permits for-in lowering to simplify its generated code when general propagation is off.
private func IsForInRewrite(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Bool {
    let generated = { id: ExprId =>
        ArenaAnnotationBits(body, body.ExprAnnotations(id), CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 0) != 0
    }
    if (generated(expr)) { return true }
    if (kind == ExprKind.BRANCH) {
        return body.WordAt(body.Payload(expr), 0) == UInt64(SourceExprIndex(SourceExpr.FOR_IN_EXPR))
    }
    if (kind != ExprKind.LOAD || ArenaValueTag(body.Operand(expr, 0)) != ARENA_LOCAL) { return false }
    let def = body.ReadValue(body.Operand(expr, 0)).defExpr
    return def != ARENA_INVALID_ID && generated(def)
}

private func HasForInCandidate(body: ChirFuncArena): Bool {
    for (expr in 0..body.ExprCount()) {
        if (body.IsDeleted(expr)) { continue }
        let kind = ArenaKind(body, expr)
        if ((kind == ExprKind.BRANCH || kind == ExprKind.MULTIBRANCH ||
            (kind != ExprKind.CONSTANT && body.ReadExpr(expr).result != ARENA_INVALID_ID)) &&
            IsForInRewrite(body, expr, kind)) { return true }
    }
    return false
}

private func RewriteForInConstants(body: ChirFuncArena, facts: ArenaConstFacts): Int64 {
    var changes = 0i64
    for (expr in 0..body.ExprCount()) {
        if (body.IsDeleted(expr)) { continue }
        let block = body.ReadLink(expr).parent
        let kind = ArenaKind(body, expr)
        if (!facts.Reached(block) || !IsForInRewrite(body, expr, kind)) { continue }
        if (kind == ExprKind.BRANCH || kind == ExprKind.MULTIBRANCH) {
            let target = facts.ResolvedTarget(block)
            if (target == ARENA_INVALID_ID) { continue }
            ArenaOptRewrite(body, expr, ExprKind.GOTO, [body.ReadBlock(target).value], [])
        } else {
            let result = body.ReadExpr(expr).result
            if (result == ARENA_INVALID_ID || kind == ExprKind.CONSTANT) { continue }
            let target = facts.ResolvedTarget(block)
            let checked = PlainExprKind(kind) != kind || kind == ExprKind.TRY_NUMERIC_CAST
            if (body.IsTerminator(expr) && (!checked || target == ARENA_INVALID_ID)) { continue }
            let cell = facts.Value(result)
            if (!cell.IsConstant()) { continue }
            let literalKind = if (cell.tag == ArenaConstCell.BoolValue) { LiteralKind.BOOL }
                else if (cell.tag == ArenaConstCell.Float) { LiteralKind.FLOAT }
                else if (cell.tag == ArenaConstCell.RuneValue) { LiteralKind.RUNE } else { LiteralKind.INT }
            let literal = ArenaOptLiteral(body, body.ReadValue(result).typeId, literalKind, bits: cell.value)
            let loc = body.ReadExpr(expr).packedLoc
            ArenaOptRewrite(body, expr, ExprKind.CONSTANT, [literal], [])
            if (checked) { body.AppendExpr(block, ExprKind.GOTO, [body.ReadBlock(target).value], loc: loc) }
        }
        changes++
    }
    return changes
}

// Follow every CFG edge, also retaining owners and definitions referenced by live metadata.
private func SweepForInUnreachable(body: ChirFuncArena): Unit {
    let live = HashSet<ValId>()
    let work = ArrayList<ValId>()
    let mark = { value: ValId =>
        if (value != ARENA_INVALID_ID && live.add(value)) { work.add(value) }
    }
    let markParent = { expr: ExprId =>
        if (expr != ARENA_INVALID_ID) { mark(body.ReadBlock(body.ReadLink(expr).parent).value) }
    }
    mark(body.ReadGroup(body.RootGroup()).value)
    for (i in 0..body.ValueCount()) {
        let value = body.ValueIdAt(i)
        if (ArenaValueTag(value) == ARENA_PARAMETER) { mark(body.ParameterDefaultValue(value)) }
    }
    var i = 0i64
    while (i < work.size) {
        let value = work[i]
        i++
        let row = body.ReadValue(value)
        if (ArenaValueTag(value) == ARENA_GROUP) {
            let group = body.ReadGroup(row.meta)
            if (group.entry != ARENA_INVALID_ID) { mark(body.ReadBlock(group.entry).value) }
            mark(group.returnValue)
            markParent(group.ownerExpr)
        } else if (ArenaValueTag(value) == ARENA_BLOCK) {
            let block = body.ReadBlock(row.meta)
            mark(body.ReadGroup(block.group).value)
            var expr = block.firstExpr
            while (expr != ARENA_INVALID_ID) {
                for (j in 0..body.OperandCount(expr)) { mark(body.Operand(expr, j)) }
                let children = body.OwnedGroups(expr)
                for (j in 0..children.len) { mark(body.ReadGroup(body.IdAt(children, j)).value) }
                if (ArenaKind(body, expr) == ExprKind.LAMBDA) { markParent(ArenaLambdaPayload(body, body.Payload(expr)).genericDecl) }
                expr = body.ReadLink(expr).next
            }
        } else { markParent(row.defExpr) }
    }
    for (block in 0..body.BlockCount()) {
        if (live.contains(body.ReadBlock(block).value)) { continue }
        var expr = body.ReadBlock(block).lastExpr
        while (expr != ARENA_INVALID_ID) {
            let prev = body.ReadLink(expr).prev
            let result = body.ReadExpr(expr).result
            if (result != ARENA_INVALID_ID && body.ReadValue(result).userLen != 0) {
                body.ReplaceUses(result, body.CreateValue(ARENA_LOCAL, body.ReadValue(result).typeId))
            }
            if (body.OwnedGroups(expr).len != 0) { body.DetachOwnedGroups(expr) }
            body.RemoveExpr(expr)
            expr = prev
        }
    }
    for (block in 0..body.BlockCount()) {
        let row = body.ReadBlock(block)
        if (row.group != ARENA_INVALID_ID && !live.contains(row.value)) { body.RemoveBlock(block) }
    }
    for (group in 0..body.GroupCount()) {
        let row = body.ReadGroup(group)
        if ((row.flags & ARENA_GROUP_FLAG_DELETED) == 0 && !live.contains(row.value)) { body.RemoveGroup(group) }
    }
}

private func HasNativeIntegerValue(body: ChirFuncArena): Bool {
    for (i in 0..body.ValueCount()) {
        let value = body.ReadValue(body.ValueIdAt(i))
        if (value.defExpr == ARENA_INVALID_ID && value.userLen == 0) { continue }
        if (ArenaOptKind(body.Types(), value.typeId, TypeKind.TYPE_INT_NATIVE) ||
            ArenaOptKind(body.Types(), value.typeId, TypeKind.TYPE_UINT_NATIVE)) { return true }
    }
    return false
}

public func ArenaRunConstantPropagation(arena: ChirArenaPackage, jobs: Int64, opts!: GlobalOptions): Unit {
    // SmallOpts traverses its package. Share only the modified bodies with its directory.
    let propagate = opts.IsOptimizationExisted(OptimizationFlag.CONST_PROPAGATION)
    let arch = opts.target.GetArchType()
    let native64 = arch == ArchType.X86_64 || arch == ArchType.AARCH64 || arch == ArchType.ARM64
    let changedBodies = Array<Bool>(Int64(arena.typeArena.FunctionCount()), repeat: false)
    let workers = if (opts.chirDebugOptimizer) { 1i64 } else { max(1i64, jobs) }
    let analyses = Array<Option<ArenaConstFacts>>(changedBodies.size, repeat: None)
    arena.typeArena.WithReadOnlyTypes({ =>
        ArenaForEachFunction(arena, workers, { id, body =>
            if (ArenaAnalysisEntry(body) == ARENA_INVALID_ID) { return }
            // Native integer value and successor facts assume 64-bit pointers.
            if (!native64 && HasNativeIntegerValue(body)) { return }
            if (!propagate && !HasForInCandidate(body)) { return }
            analyses[Int64(id)] = Some(ArenaConstAnalysis(body, foldGlobals: !opts.enIncrementalCompilation,
                is32BitPointer: !native64).Facts())
        })
    })
    var count = -1i64
    try {
        count = RunArenaLocalPass(arena, workers, { body =>
            let id = Int64(body.FunctionId())
            let facts = analyses[id] ?? return 0i64
            analyses[id] = None
            body.Unfreeze()
            let changes = if (propagate) { facts.Rewrite() } else { RewriteForInConstants(body, facts) }
            if (!propagate && changes != 0) { SweepForInUnreachable(body) }
            changedBodies[id] = changes != 0
            return changes
        })
        if (count == 0) { return }
        if (propagate) {
            let modified = ChirArenaPackage(arena.typeArena)
            try {
                for (i in 0..changedBodies.size) {
                    if (changedBodies[i]) { modified.AddFunctionBody(UInt32(i), arena.GetBody(UInt32(i)).getOrThrow()) }
                }
                let cleanup = ArenaSmallOpts(modified, jobs: workers)
                let pointerBits = if (opts.target.Is32BitPointer()) { 32u64 } else { 64u64 }
                cleanup.RunRemoveUnreachableBlocks(pointerBits: pointerBits)
                if (!opts.disableChirMergeBlocks && !opts.enableCompileDebug && !opts.enableCoverage) {
                    cleanup.RunMergeBlocks()
                }
            } finally {
                for (i in 0..changedBodies.size) {
                    if (changedBodies[i]) { modified.DetachBody(UInt32(i)) }
                }
            }
        }
    } finally {
        if (count != 0) {
            for (i in 0..changedBodies.size) {
                if (changedBodies[i]) { ArenaOptClearWirePredecessors(arena, arena.GetBody(UInt32(i)).getOrThrow()) }
            }
        }
    }
}
