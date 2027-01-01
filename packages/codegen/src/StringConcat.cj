package cjcj::codegen

import cjcj::chir.*
import cjcj::option.{ArchType, MockMode, OptimizationLevel}
import std.collection.ArrayList

private func IsStringPlus(expr: ArenaExpr): Bool {
    if (expr.Kind() != ExprKind.APPLY || expr.OperandCount() != 3 ||
        expr.Operand(0).GetIdentifierWithoutPrefix() != "_CNat6StringplHRNatY0_E") { return false }
    let fn = expr.Operand(0).AsFunction() ?? return false
    let ty = expr.ResultType() ?? return false
    return fn.GetPackageName() == "std.core" && ty.IsString() && !ty.IsModal() &&
        expr.Operand(1).TypeId() == ty.id && expr.Operand(2).TypeId() == ty.id
}

// A left fold with no intervening computation except a static literal view.
// In particular never move a call, mutable load or TRY_APPLY across a plus.
private func MatchStringConcat(first: ArenaExpr): Option<ArrayList<ArenaExpr>> {
    if (!IsStringPlus(first)) { return None }
    let calls = ArrayList<ArenaExpr>([first])
    var at = first
    while (calls.size < 16) {
        let result = at.Result().getOrThrow()
        let next = result.SoleUser() ?? break
        if (result.IsRetValue() || at.state.ReturnValue() == Some(result) || at.Next() == ARENA_INVALID_ID ||
            !IsStringPlus(next) || next.Operand(1) != result || next.Operand(2) == result) { break }
        if (at.Next() != next.id) {
            let literal = at.state.ExpressionAt(at.Next())
            if (literal.Kind() != ExprKind.CONSTANT || literal.Next() != next.id ||
                literal.Result() != Some(next.Operand(2)) ||
                literal.Operand(0).ConstSlot().kind != UInt8(LiteralKindIndex(LiteralKind.STRING))) { break }
        }
        calls.add(next)
        at = next
    }
    return if (calls.size > 1) { Some(calls) } else { None }
}

func TryEmitStringConcat(ir: IRBuilder2, first: ArenaExpr): Option<(ArenaExpr, LLVMValueRef)> {
    let options = ir.GetCGContext().GetCompileOptions()
    if (options.disableBackendOpt || options.enableCompileDebug || options.target.arch != ArchType.X86_64 ||
        options.mock == MockMode.ON || options.enableCompileTest || options.exportForTest ||
        (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3)) {
        return None
    }
    let calls = MatchStringConcat(first) ?? return None
    if (ir.GetCGContext().GetCGPkgContext().arenaNoHeapAllocChecker.HasConstraints()) { return None }
    let mod = ir.GetCGModule()
    let last = calls[calls.size - 1]
    let target = mod.GetOrInsertCGFunction(last.Operand(0).AsFunction().getOrThrow())
    if (!target.IsSRet() || mod.GetArenaCGType(last.ResultType().getOrThrow()).GetSize().isNone()) { return None }
    let operands = ArrayList<ArenaVal>([first.Operand(1)])
    let literals = ArrayList<ArenaExpr>()
    for (i in 0..calls.size) {
        operands.add(calls[i].Operand(2))
        if (i != 0 && calls[i - 1].Next() != calls[i].id) {
            literals.add(first.state.ExpressionAt(calls[i - 1].Next()))
        }
    }
    // Require ordinary native String slots, not heap fields or register values.
    for (operand in operands) {
        if (literals.any({ lit => lit.Result() == Some(operand) })) { continue }
        let mapped = mod.GetMappedValue(operand) ?? return None
        let raw = mapped.GetRawValue()
        if (ir.GetPointerAddressSpace(raw) != Some(0u32) || !ir.IsPlainLocalReferenceAddress(raw)) { return None }
    }
    for (literal in literals) {
        let value = literal.Result().getOrThrow()
        let raw = EmitOneExpression(mod, ir, literal, ir.GetInsertBlock(), first.TopLevelFunc())
        mod.SetOrUpdateMappedCGValue(value, GetExpressionResult(mod, ir, literal, value, raw))
    }
    let addresses = ArrayList<LLVMValueRef>()
    for (operand in operands) { addresses.add(mod.GetMappedCGValue(operand).GetRawValue()) }
    return Some((last, EmitStringConcat(ir, calls, addresses)))
}

private func EmitStringConcat(ir: IRBuilder2, calls: ArrayList<ArenaExpr>, addresses: ArrayList<LLVMValueRef>): LLVMValueRef {
    let layout = ir.GetCGContext().GetCjStringType()
    let i32 = unsafe { LLVMInt32TypeInContext(ir.GetLLVMContext().raw) }
    let offsets = ArrayList<LLVMValueRef>()
    let lengths = ArrayList<LLVMValueRef>()
    var total = ir.GetInt64(0)
    var empty = ir.GetFalse()
    for (addr in addresses) {
        let size = ir.BuildPlainLoad(i32, ir.CreateStructGEP(layout, addr, 2u32), "concat.length")
        empty = ir.CreateOr(empty, ir.CreateICmp(LLVMIntPredicate.EQ, size, ir.GetInt32(0)))
        let length = ir.CreateZExt(size, ir.GetSizetLLVMType())
        offsets.add(total)
        lengths.add(length)
        total = ir.CreateBinary(ExprKind.ADD, total, length)
    }
    // At most 17 zero-extended UInt32 lengths. Every prefix fits iff the
    // total fits. Replay the original chain for the exact first error/message
    // or an empty operand (String.+ may return an existing slice unchanged).
    let large = ir.CreateICmp(LLVMIntPredicate.UGT, total, ir.GetInt64(0xffffffff))
    let blocks = ir.CreateAndInsertBasicBlocks(ArrayList<String>(["concat.slow", "concat.copy", "concat.end"]))
    ir.CreateCondBr(ir.CreateOr(empty, large), blocks[0], blocks[1])
    ir.SetInsertPoint(blocks[0])
    let mod = ir.GetCGModule()
    var dest = LLVMNullValue()
    for (call in calls) {
        dest = EmitOneExpression(mod, ir, call, ir.GetInsertBlock(), call.TopLevelFunc())
        // The outer emitter maps the final result after the join.
        if (call == calls[calls.size - 1]) { break }
        let value = call.Result().getOrThrow()
        mod.SetOrUpdateMappedCGValue(value, GetExpressionResult(mod, ir, call, value, dest))
    }
    ir.CreateBr(blocks[2])

    // The fixed-size String sret slot is an entry alloca or the caller's
    // sret argument. Both paths fill that same slot. Derive all byte pointers
    // after the allocating safepoint and copy just the views, not their owners.
    ir.SetInsertPoint(blocks[1])
    let decls = ir.GetCGContext().declarations
    let bytes = decls.GetRawArrayTy(decls.GetUInt8Ty())
    let data = ir.AllocateArray(bytes, total)
    for (i in 0..addresses.size) {
        let addr = addresses[i]
        let backing = ir.CreateReferenceLoad(ArenaCGType.GetRefType(ir.GetLLVMContext()),
            ir.CreateStructGEP(layout, addr, 0u32), "concat.backing")
        let start = ir.BuildPlainLoad(i32, ir.CreateStructGEP(layout, addr, 1u32), "concat.start")
        let src = ir.GetArrayElementAddr(bytes, backing, ir.CreateZExt(start, ir.GetSizetLLVMType()), false)
        let dst = ir.GetArrayElementAddr(bytes, data, offsets[i], false)
        ir.CreateMemCpy(dst, 1u32, src, 1u32, lengths[i])
    }
    ir.CreateStore(data, ir.CreateStructGEP(layout, dest, 0u32))
    ir.CreateStore(ir.GetInt32(0), ir.CreateStructGEP(layout, dest, 1u32))
    ir.CreateStore(ir.CreateTrunc(total, i32), ir.CreateStructGEP(layout, dest, 2u32))
    ir.CreateBr(blocks[2])
    ir.SetInsertPoint(blocks[2])
    return dest
}
