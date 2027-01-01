package cjcj::codegen

import std.collection.ArrayList
import cjcj::chir.*

func ArenaBlockSuccessors(reader: ChirBodyReader, block: BlockId): ArrayList<BlockId> {
    let term = reader.ReadBlock(block).lastExpr
    if (term == ARENA_INVALID_ID || !reader.IsTerminator(term)) { return ArrayList<BlockId>(0) }
    let first = reader.FirstSuccessor(term)
    let count = reader.OperandCount(term)
    let blocks = ArrayList<BlockId>(Int64(count - first))
    for (i in Int64(first)..Int64(count)) {
        blocks.add(reader.ReadValue(reader.Operand(term, UInt32(i))).meta)
    }
    return blocks
}

func EmitArenaBasicBlocks(cgMod: CGModule, body: ArenaEmitState, cgFunc: CGFunction): Unit {
    let reader = body.reader
    let entry = body.Root().entry
    if (entry == ARENA_INVALID_ID) { return }
    let visited = Array<Bool>(Int64(reader.BlockCount()), repeat: false)
    let pending = ArrayList<BlockId>([entry])
    let order = ArrayList<BlockId>()
    try (builder = IRBuilder2(cgMod)) {
        builder.SetInsertCGFunction(cgFunc)
        while (!pending.isEmpty()) {
            let id = pending[pending.size - 1]
            pending.remove(at: pending.size - 1)
            if (visited[Int64(id)]) { continue }
            visited[Int64(id)] = true
            order.add(id)
            let block = cgMod.CreateOrGetMappedBB(builder, cgFunc.GetRawFunction(), id)
            EmitLandingPad(cgMod, body, id, block)
            let term = reader.ReadBlock(id).lastExpr
            if (term != ARENA_INVALID_ID && reader.IsTerminator(term)) {
                let expr = body.ExpressionAt(term)
                var i = expr.OperandCount() - expr.FirstSuccessor()
                while (i > 0) {
                    i--
                    pending.add(expr.Successor(i))
                }
            }
        }
        body.homes = HomePlan.Create(cgMod, body, builder, order, cgFunc)
        for (id in order) {
            let block = body.mappedBlocks[Int64(id)].getOrThrow()
            try (scope = CodeGenBlockScope(builder, block)) {
                var exprId = reader.ReadBlock(id).firstExpr
                if (exprId != ARENA_INVALID_ID) { builder.CreateGenericParaDeclare(cgFunc) }
                while (exprId != ARENA_INVALID_ID) {
                    var expr = body.ExpressionAt(exprId)
                    let raw = if (expr.Kind() == ExprKind.RAW_ARRAY_ALLOCATE &&
                        let Some((consumer, value)) <- TryEmitRuneStringUse(builder, expr)) {
                        expr = consumer
                        value
                    } else if (expr.Kind() == ExprKind.APPLY &&
                        let Some((last, combined)) <- TryEmitStringConcat(builder, expr)) {
                        expr = last
                        combined
                    } else {
                        EmitOneExpression(cgMod, builder, expr, block, body.function)
                    }
                    let result = reader.ReadExpr(expr.id).result
                    if (!raw.isNull() && result != ARENA_INVALID_ID) {
                        let value = body.ValueAt(result)
                        body.mappedValues[Int64(ArenaValueIndex(result))] =
                            Some(GetExpressionResult(cgMod, builder, expr, value, raw))
                    }
                    if (let Some(homes) <- body.homes) { homes.EndLifetimes(expr) }
                    if (expr.Kind() == ExprKind.INLINE_ASM &&
                        (expr.PayloadWord(2) & INLINE_ASM_FLAG_NORETURN) != 0u64) {
                        break
                    }
                    exprId = expr.Next()
                }
            }
        }
    }
}

func EmitLandingPad(cgMod: CGModule, body: ArenaEmitState, id: BlockId, block: LLVMBasicBlockRef): Unit {
    if ((body.reader.ReadBlock(id).flags & ARENA_LANDING_PAD) == 0) {
        return
    }
    try (irBuilder = IRBuilder2(cgMod), scope = CodeGenBlockScope(irBuilder, block)) {
        irBuilder.SetInsertCGFunction(cgMod.GetOrInsertCGFunction(body.function))
        let landingPad = irBuilder.CreateLandingPad(irBuilder.GetLandingPadType(), 0u32)
        let exceptions = body.reader.CatchTypes(id)
        if (exceptions.len == 0) {
            irBuilder.AddLandingPadCatchAllClause(landingPad)
            return
        }
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
        for (i in 0..exceptions.len) {
            let typeInfo = irBuilder.CreateTypeInfo(body.symbols.TypeAt(body.reader.IdAt(exceptions, i)))
            irBuilder.AddLandingPadClause(landingPad, unsafe { LLVMConstBitCast(typeInfo, i8PtrType) })
        }
    }
}
