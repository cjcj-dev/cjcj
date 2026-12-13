package cjcj::codegen

import cjcj::chir.*
import cjcj::option.{ArchType, OptimizationLevel}
import std.collection.ArrayList

// Match the straight-line expansion of String([rune]). Each skipped value
// must have exactly the uses accounted for below, including Unit results.
private func NextRuneExpr(expr: ArenaExpr, uses: UInt32, kind: ExprKind): Option<ArenaExpr> {
    let result = expr.Result() ?? return None
    if (expr.state.reader.ReadValue(result.id).userLen != uses || result.IsRetValue() ||
        expr.Next() == ARENA_INVALID_ID) { return None }
    return expr.state.ExpressionAt(expr.Next()).OfKind(kind)
}

private func StoresArrayField(store: ArenaExpr, array: ArenaVal, index: UInt64, value: ArenaVal): Bool {
    let path = store.IndexPath()
    return path.size == 1 && path[0] == index && store.Operand(0) == value && store.Operand(1) == array
}

private func MatchRuneStringUse(raw: ArenaExpr): Option<(ArenaVal, ArenaExpr)> {
    let length = raw.Operand(0)
    let count = length.DefExpr() ?? return None
    if (count.Kind() != ExprKind.CONSTANT || !count.IsIntLit() || count.GetUnsignedIntLitVal() != 1) { return None }
    let literal = NextRuneExpr(raw, 2, ExprKind.RAW_ARRAY_LITERAL_INIT) ?? return None
    let data = raw.Result().getOrThrow()
    if (literal.OperandCount() != 2 || literal.Operand(0) != data) { return None }
    let rune = literal.Operand(1)
    if (!(rune.GetType() ?? return None).IsRune()) { return None }

    let array = NextRuneExpr(literal, 0, ExprKind.ALLOCATE) ?? return None
    let zero = NextRuneExpr(array, 4, ExprKind.CONSTANT) ?? return None
    if (!zero.IsIntLit() || zero.GetUnsignedIntLitVal() != 0) { return None }
    let backing = NextRuneExpr(zero, 1, ExprKind.STORE_ELEMENT_REF) ?? return None
    let start = NextRuneExpr(backing, 0, ExprKind.STORE_ELEMENT_REF) ?? return None
    let size = NextRuneExpr(start, 0, ExprKind.STORE_ELEMENT_REF) ?? return None
    let unit = NextRuneExpr(size, 0, ExprKind.CONSTANT) ?? return None
    if (!(unit.ResultType() ?? return None).IsUnit()) { return None }
    let view = NextRuneExpr(unit, 0, ExprKind.LOAD) ?? return None
    let slot = array.Result().getOrThrow()
    if (!StoresArrayField(backing, slot, 0, data) ||
        !StoresArrayField(start, slot, 1, zero.Result().getOrThrow()) ||
        !StoresArrayField(size, slot, 2, length) || view.Operand(0) != slot) { return None }

    let string = NextRuneExpr(view, 1, ExprKind.ALLOCATE) ?? return None
    let ctor = NextRuneExpr(string, 2, ExprKind.APPLY) ?? return None
    let load = NextRuneExpr(ctor, 0, ExprKind.LOAD) ?? return None
    let consumer = NextRuneExpr(load, 1, ExprKind.APPLY) ?? return None
    if (ctor.OperandCount() != 3 || ctor.Operand(1) != string.Result().getOrThrow() ||
        ctor.Operand(2) != view.Result().getOrThrow() || load.Operand(0) != ctor.Operand(1) ||
        (ctor.Operand(0).AsFunction() ?? return None).GetPackageName() != "std.core" ||
        ctor.Operand(0).GetIdentifierWithoutPrefix() != "_CNat6String6<init>HRNat5ArrayIcE" ||
        consumer.OperandCount() < 2 || consumer.Operand(consumer.OperandCount() - 1) != load.Result().getOrThrow()) {
        return None
    }
    return Some((rune, consumer))
}

func TryEmitRuneStringUse(ir: IRBuilder2, raw: ArenaExpr): Option<(ArenaExpr, LLVMValueRef)> {
    let options = ir.GetCGContext().GetCompileOptions()
    if (options.disableBackendOpt || options.enableCompileDebug || options.target.arch != ArchType.X86_64 ||
        (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3)) {
        return None
    }
    let (rune, consumer) = MatchRuneStringUse(raw) ?? return None
    let callee = consumer.Operand(0).AsFunction() ?? return None
    match (consumer.Operand(0).GetIdentifierWithoutPrefix()) {
        case "_CNat13StringBuilder6appendHRNat6StringE" =>
            if (consumer.OperandCount() != 3 || callee.GetPackageName() != "std.core") { return None }
            return TryEmitRuneAppend(ir, rune, consumer, callee)
        case "_CNaiXa8tryParseHRNat6StringE" | "_CNaiXh8tryParseHRNat6StringE" |
             "_CNaiXs8tryParseHRNat6StringE" | "_CNaiXt8tryParseHRNat6StringE" |
             "_CNaiXi8tryParseHRNat6StringE" | "_CNaiXj8tryParseHRNat6StringE" |
             "_CNaiXl8tryParseHRNat6StringE" | "_CNaiXm8tryParseHRNat6StringE" =>
            if (consumer.OperandCount() != 2 || callee.GetPackageName() != "std.convert") { return None }
            return TryEmitRuneParse(ir, rune, consumer)
        case _ => return None
    }
}

// Both overloads grow by the UTF-8 byte count and append the same encoding.
// Resolve the actual overload to retain its normal ABI and GC handling.
private func TryEmitRuneAppend(ir: IRBuilder2, rune: ArenaVal, append: ArenaExpr,
    callee: Function): Option<(ArenaExpr, LLVMValueRef)> {
    let owner = callee.GetParentCustomTypeDef() ?? return None
    for (method in owner.GetMethods()) {
        if (method.GetIdentifierWithoutPrefix() != "_CNat13StringBuilder6appendHc") { continue }
        let mod = ir.GetCGModule()
        let target = mod.GetOrInsertCGFunction(method)
        if (target.GetCGFunctionType().isNone()) { return None }
        ir.SetArenaExpression(append)
        ir.EmitLocation(append)
        let args = ArrayList<CGValue>([mod.GetMappedCGValue(append.Operand(1)), mod.GetMappedCGValue(rune)])
        return Some((append, ir.CreateCallOrInvoke(target, args: args, name: "call")))
    }
    return None
}

private func TryEmitRuneParse(ir: IRBuilder2, rune: ArenaVal, parse: ArenaExpr): Option<(ArenaExpr, LLVMValueRef)> {
    let mod = ir.GetCGModule()
    let result = (CGType.GetOrCreate(mod, parse.ResultType() ?? return None) as CGEnumType) ?? return None
    if (result.GetCGEnumTypeKind() != CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF ||
        result.GetSize().isNone() || result.IsAntiOptionLike()) { return None }
    let payload = result.GetAssociatedValueTypeOfOptionLike() ?? return None
    if (!payload.IsInteger()) { return None }
    ir.SetArenaExpression(parse)
    ir.EmitLocation(parse)
    // Only ASCII 0..9 can form a complete decimal integer in one Unicode
    // scalar. The cast producing the Rune (including its checks) still runs.
    let scalar = mod.GetMappedCGValue(rune).GetRawValue()
    let digit = ir.CreateBinary(ExprKind.SUB, scalar, ir.GetInt32(48))
    let none = ir.CreateICmp(LLVMIntPredicate.UGT, digit, ir.GetInt32(9), name: "digit.invalid")
    let number = ir.CreateZExtOrTrunc(digit, CGType.GetOrCreate(mod, payload).GetLLVMType())
    return Some((parse, EmitIntegerOption(ir, result, none, number)))
}
