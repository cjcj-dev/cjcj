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

func EmitArenaBasicBlocks(cgMod: CGModule, body: ArenaCodeGenBody, rawFunction: LLVMValueRef): Unit {
    let reader = body.reader
    let entry = body.Root().entry
    if (entry == ARENA_INVALID_ID) { return }
    let visited = Array<Bool>(Int64(reader.BlockCount()), repeat: false)
    let pending = ArrayList<BlockId>([entry])
    let order = ArrayList<BlockId>()
    try (builder = IRBuilder2(cgMod)) {
        while (!pending.isEmpty()) {
            let id = pending[pending.size - 1]
            pending.remove(at: pending.size - 1)
            if (visited[Int64(id)]) { continue }
            visited[Int64(id)] = true
            order.add(id)
            let block = body.BlockAt(id)
            cgMod.CreateOrGetMappedBB(builder, rawFunction, block)
            EmitLandingPad(cgMod, block)
            let successors = ArenaBlockSuccessors(reader, id)
            var i = successors.size
            while (i > 0) {
                i--
                pending.add(successors[i])
            }
        }
        for (id in order) {
            try (scope = CodeGenBlockScope(builder, body.BlockAt(id))) {
                let frozenBlock = Some((body.mappedBlocks[Int64(id)].getOrThrow(), body.function))
                var exprId = reader.ReadBlock(id).firstExpr
                if (exprId != ARENA_INVALID_ID) { PrepareExpressionBlock(cgMod, builder, body.function) }
                while (exprId != ARENA_INVALID_ID) {
                    let expr = body.ExpressionAt(exprId)
                    let raw = EmitOneExpression(cgMod, builder, expr, frozenBlock: frozenBlock, arenaExpr: Some(exprId))
                    let result = reader.ReadExpr(exprId).result
                    if (!raw.isNull() && result != ARENA_INVALID_ID) {
                        let value = body.ValueAt(result).AsLocalVar().getOrThrow()
                        body.mappedValues[Int64(ArenaValueIndex(result))] =
                            Some(GetExpressionResult(cgMod, builder, expr, value, raw))
                    }
                    exprId = reader.ReadLink(exprId).next
                }
            }
        }
    }
}

func EmitLandingPad(cgMod: CGModule, block: Block): Unit {
    if (!block.IsLandingPadBlock()) {
        return
    }
    try (irBuilder = IRBuilder2(cgMod), scope = CodeGenBlockScope(irBuilder, block)) {
        let landingPad = irBuilder.CreateLandingPad(irBuilder.GetLandingPadType(), 0u32)
        let exceptions = block.GetExceptions()
        if (exceptions.isEmpty()) {
            irBuilder.AddLandingPadCatchAllClause(landingPad)
            return
        }
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
        for (exceptClass in exceptions) {
            let typeInfo = irBuilder.CreateTypeInfo(exceptClass)
            irBuilder.AddLandingPadClause(landingPad, unsafe { LLVMConstBitCast(typeInfo, i8PtrType) })
        }
    }
}
