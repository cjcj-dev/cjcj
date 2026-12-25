package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::ast.ASM_OPT_NOMEM
import cjcj::ast.ASM_OPT_NORETURN
import cjcj::ast.ASM_OPT_NOSTACK
import cjcj::ast.ASM_OPT_PURE
import cjcj::ast.ASM_OPT_READONLY
import cjcj::ast.AsmOperand as AstAsmOperand
import cjcj::ast.AsmOperandKind as AstAsmOperandKind
import cjcj::ast.InlineAsmExpr as AstInlineAsmExpr

extend Translator {
    private func WildcardAsmOutputType(op: AstAsmOperand): ChirTypeId {
        if (op.isSplitInOut) {
            if (let Some(inE) <- op.inExpr) {
                return TranslateType(inE)
            }
        }
        let spec = op.regSpec
        if (spec == "reg_byte") { return pool.GetUInt8Ty() }
        if (spec == "xmm_reg" || spec == "vreg" || spec.startsWith("xmm")) { return pool.GetFloat64Ty() }
        match (spec) {
            case "al" | "ah" | "bl" | "bh" | "cl" | "ch" | "dl" | "dh" | "sil" | "dil" | "bpl" | "spl" =>
                return pool.GetUInt8Ty()
            case "ax" | "bx" | "cx" | "dx" | "si" | "di" | "bp" | "sp" =>
                return pool.GetUInt16Ty()
            case "eax" | "ebx" | "ecx" | "edx" | "esi" | "edi" | "ebp" | "esp" =>
                return pool.GetUInt32Ty()
            case _ => ()
        }
        if (spec.startsWith("r") && spec.size >= 3) {
            let last = spec[spec.size - 1]
            if (last == b'b') { return pool.GetUInt8Ty() }
            if (last == b'w') { return pool.GetUInt16Ty() }
            if (last == b'd') { return pool.GetUInt32Ty() }
        }
        if (spec.size >= 2) {
            let first = spec[0]
            if (first == b'w') { return pool.GetUInt32Ty() }
            if (first == b's') { return pool.GetFloat32Ty() }
            if (first == b'd' || first == b'v' || first == b'q') { return pool.GetFloat64Ty() }
            if (first == b'h') { return pool.GetFloat16Ty() }
            if (first == b'b') { return pool.GetUInt8Ty() }
        }
        return pool.GetUInt64Ty()
    }

    public func Visit(expr: AstInlineAsmExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)

        // 1. Collect output operand specs & types (in operand list order, matching Sema Pass 1).
        let outputOps = ArrayList<AstAsmOperand>()
        let outputTypes = ArrayList<ChirTypeId>()
        for (op in expr.operands) {
            if (!op.HasOutput()) { continue }
            outputOps.add(op)
            if (op.isWildcardOut) {
                outputTypes.add(WildcardAsmOutputType(op))
            } else if (let Some(outE) <- op.OutputExpr()) {
                outputTypes.add(TranslateType(outE))
            } else {
                outputTypes.add(pool.GetUInt64Ty())
            }
        }

        // 2. Evaluate all input operands (in operand list order, matching Sema Pass 2).
        //    For single-variable inout/inlateout, also cache the LeftValueInfo so we store back
        //    to the exact same destination without evaluating side effects twice.
        let inputs = ArrayList<IrVal>()
        let cachedInOutLvals = HashMap<Int64, ArenaLeftValueInfo>()
        for (idx in 0..expr.operands.size) {
            let op = expr.operands[idx]
            if (!op.HasInput()) { continue }
            if (op.kind == AstAsmOperandKind.SYM) {
                if (let Some(inE) <- op.inExpr && let Some(target) <- inE.GetTarget()) {
                    inputs.add(GetSymbolTable(target))
                }
            } else if ((op.kind == AstAsmOperandKind.INOUT || op.kind == AstAsmOperandKind.INLATEOUT) && !op.isSplitInOut) {
                let lvalExpr = op.inExpr.getOrThrow()
                let info = TranslateExprAsLeftValue(lvalExpr)
                cachedInOutLvals[idx] = info
                let loaded = LoadLeftValue(info, TranslateType(lvalExpr)).getOrThrow()
                inputs.add(loaded)
            } else {
                let inE = op.inExpr.getOrThrow()
                inputs.add(TranslateExprArg(inE))
            }
        }

        // 3. Determine CHIR result type of INLINE_ASM:
        //    - 0 outputs -> Nothing (if noreturn) or Unit
        //    - 1 output  -> outputTypes[0]
        //    - K >= 2    -> Tuple(outputTypes[0], ..., outputTypes[K-1])
        let isPure = expr.HasOption(ASM_OPT_PURE)
        let isNomem = expr.HasOption(ASM_OPT_NOMEM)
        let isReadonly = expr.HasOption(ASM_OPT_READONLY)
        let isNoStack = expr.HasOption(ASM_OPT_NOSTACK)
        let isNoReturn = expr.HasOption(ASM_OPT_NORETURN)

        let asmResultTy: ChirTypeId = if (outputTypes.isEmpty()) {
            if (isNoReturn) { pool.GetNothingTy() } else { pool.GetUnitTy() }
        } else if (outputTypes.size == 1) {
            outputTypes[0]
        } else {
            pool.GetTupleTy(outputTypes.toArray())
        }

        var flags: UInt64 = 0u64
        if (!isPure) { flags |= INLINE_ASM_FLAG_SIDE_EFFECT }
        if (!isNoStack) { flags |= INLINE_ASM_FLAG_ALIGN_STACK }
        if (expr.isIntelDialect) { flags |= INLINE_ASM_FLAG_INTEL_DIALECT }
        if (isNoReturn) { flags |= INLINE_ASM_FLAG_NORETURN }
        if (isPure) { flags |= INLINE_ASM_FLAG_PURE }
        if (isNomem) { flags |= INLINE_ASM_FLAG_NOMEM }
        if (isReadonly) { flags |= INLINE_ASM_FLAG_READONLY }
        flags |= (UInt64(outputTypes.size) << 32)

        let asmVal = emit.CreateInlineAsm(asmResultTy, inputs.toArray(), expr.loweredTemplate,
            expr.loweredConstraints, flags, CurrentBlock())
        SetExpressionLocation(asmVal, loc)

        // 4. Unpack outputs and store into destination lvalues.
        if (!outputOps.isEmpty()) {
            var outSlot: Int64 = 0
            for (idx in 0..expr.operands.size) {
                let op = expr.operands[idx]
                if (!op.HasOutput()) { continue }
                let slotIdx = outSlot
                outSlot++
                if (op.isWildcardOut) { continue }
                let outVal: IrVal = if (outputOps.size == 1) {
                    asmVal
                } else {
                    let fieldVal = emit.CreateField(outputTypes[slotIdx], asmVal, [UInt64(slotIdx)], CurrentBlock())
                    SetExpressionLocation(fieldVal, loc)
                    fieldVal
                }
                let lvalInfo: ArenaLeftValueInfo = if (let Some(cached) <- cachedInOutLvals.get(idx)) {
                    cached
                } else {
                    TranslateExprAsLeftValue(op.OutputExpr().getOrThrow())
                }
                if (let Some(baseVal) <- lvalInfo.base) {
                    if (!lvalInfo.path.isEmpty()) {
                        CreateAndAppendWrappedStoreElementByName(loc, outVal, baseVal, lvalInfo.path)
                    } else {
                        CreateAndAppendWrappedStore(outVal, baseVal, loc)
                    }
                }
            }
        }

        if (isNoReturn) {
            if (TerminatorOf(CurrentBlock()).isNone()) {
                let exitExpr = emit.CreateExit(None, CurrentBlock())
                SetExpressionLocation(exitExpr, loc)
            }
            return None
        }
        let unitVal = emit.CreateUnitConstant(pool.GetUnitTy(), CurrentBlock())
        SetExpressionLocation(unitVal, loc)
        SetSkipCheck(unitVal, SkipKind.SKIP_DCE_WARNING)
        return Some(unitVal)
    }
}
