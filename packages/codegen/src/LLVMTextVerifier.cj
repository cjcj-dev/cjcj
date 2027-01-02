package cjcj::codegen

import std.collection.*
import cjcj::lltext.*

private const MAX_VERIFIER_ERRORS: Int64 = 16

private func SameLLType(a: LLType, b: LLType): Bool {
    if (refEq(a, b)) {
        return true
    }
    return a.kind == b.kind && a.bits == b.bits && a.count == b.count &&
        a.packed == b.packed && a.vararg == b.vararg && a.name == b.name && a.text == b.text
}

private func IsIntegerLLType(t: LLType): Bool {
    return t.kind == TK_INT && t.bits > 0u32
}

private func IsFloatLLType(t: LLType): Bool {
    return t.kind == TK_HALF || t.kind == TK_FLOAT || t.kind == TK_DOUBLE
}

private func IsPointerLLType(t: LLType): Bool {
    return t.kind == TK_PTR
}

private func IsFirstClassScalarOrVector(t: LLType, predicate: (LLType) -> Bool): Bool {
    if (predicate(t)) {
        return true
    }
    if (t.kind == TK_VECTOR) {
        if (let Some(elem) <- t.elem) {
            return predicate(elem)
        }
    }
    return false
}

private func VectorLaneCount(t: LLType): Option<UInt64> {
    return if (t.kind == TK_VECTOR) { Some(t.count) } else { None }
}

private func ScalarElementType(t: LLType): LLType {
    return if (t.kind == TK_VECTOR) { t.elem ?? t } else { t }
}

private func FloatBitWidth(t: LLType): UInt32 {
    return match (t.kind) {
        case 1 => 16u32
        case 2 => 32u32
        case 3 => 64u32
        case _ => 0u32
    }
}

private func ScalarBitWidth(t: LLType): Option<UInt64> {
    return match (t.kind) {
        case 1 => Some(16u64)
        case 2 => Some(32u64)
        case 3 => Some(64u64)
        case 8 => Some(UInt64(t.bits))
        case 13 =>
            if (let Some(elem) <- t.elem && let Some(w) <- ScalarBitWidth(elem)) {
                Some(w * t.count)
            } else {
                None
            }
        case _ => None
    }
}

private func IsI1OrI1Vector(t: LLType, expectedLanes: Option<UInt64>): Bool {
    return match (expectedLanes) {
        case Some(count) =>
            if (t.kind == TK_VECTOR && t.count == count) {
                if (let Some(elem) <- t.elem) { elem.kind == TK_INT && elem.bits == 1u32 } else { false }
            } else {
                false
            }
        case None => t.kind == TK_INT && t.bits == 1u32
    }
}

private func IsVoidLike(t: LLType): Bool {
    return t.kind == TK_VOID || t.kind == TK_LABEL || t.kind == TK_FUNC || t.kind == TK_METADATA
}

private func IsKnownLLOpcode(op: Int32): Bool {
    if ((op >= 8 && op <= 25) || (op >= 30 && op <= 41) || op == 60) {
        return true
    }
    return match (op) {
        case 1 | 2 | 3 | 5 | 7 | 26 | 27 | 28 | 29 | 42 | 43 | 44 | 45 | 46 |
            51 | 52 | 53 | 54 | 55 | 56 | 57 | 58 | 59 | 61 | 62 | 63 | 64 | 65 | 66 | 70 => true
        case _ => false
    }
}

private func IsFloatBinaryOpcode(op: Int32): Bool {
    return op == 9 || op == 11 || op == 13 || op == 16 || op == 19
}

private class LLTextVerifier {
    private let errors = ArrayList<String>()

    func Result(): LLVMModuleVerifyResult {
        if (errors.isEmpty()) {
            return LLVMModuleVerifyResult(true)
        }
        return LLVMModuleVerifyResult(false, message: String.join(errors.toArray(), delimiter: "\n"))
    }

    private func Fail(msg: String): Unit {
        if (errors.size < MAX_VERIFIER_ERRORS) {
            errors.add(msg)
        }
    }

    private func Full(): Bool {
        return errors.size >= MAX_VERIFIER_ERRORS
    }

    func VerifyModule(mod: LLModule): LLVMModuleVerifyResult {
        var cur = mod.globals.first
        while (let Some(v) <- cur) {
            if (Full()) { break }
            match (v as LLGlobal) {
                case Some(g) => VerifyGlobal(mod, g)
                case None => Fail("module global list contains non-global value")
            }
            cur = v.next
        }
        cur = mod.functions.first
        while (let Some(v) <- cur) {
            if (Full()) { break }
            match (v as LLGlobal) {
                case Some(f) => VerifyFunctionInModule(Some(mod), f)
                case None => Fail("module function list contains non-function value")
            }
            cur = v.next
        }
        return Result()
    }

    func VerifyFunction(fn: LLGlobal): LLVMModuleVerifyResult {
        VerifyFunctionInModule(None, fn)
        return Result()
    }

    private func VerifyGlobal(mod: LLModule, g: LLGlobal): Unit {
        let label = "global @" + g.name
        if (g.kind != VK.GVar) {
            Fail("${label}: expected global variable kind")
            return
        }
        if (!refEq(g.mod, mod)) {
            Fail("${label}: parent module mismatch")
        }
        if (IsVoidLike(g.valueTy) || g.valueTy.kind == TK_TOKEN) {
            Fail("${label}: invalid global variable value type '${g.valueTy.text}'")
        }
        if (g.ops.size > 1) {
            Fail("${label}: expected at most 1 initializer operand, found ${g.ops.size}")
            return
        }
        if (g.ops.size == 1) {
            match (g.ops[0].value) {
                case None => Fail("${label}: null initializer operand")
                case Some(initVal) =>
                    if (!initVal.isConstant) {
                        Fail("${label}: initializer is not a constant")
                    }
                    if (!SameLLType(initVal.ty, g.valueTy)) {
                        Fail("${label}: initializer type '${initVal.ty.text}' does not match global type '${g.valueTy.text}'")
                    }
            }
        }
    }

    private func VerifyFunctionInModule(expectedMod: Option<LLModule>, fn: LLGlobal): Unit {
        let fnLabel = "function @" + fn.name
        if (fn.kind != VK.Func) {
            Fail("${fnLabel}: value is not a function")
            return
        }
        if (let Some(mod) <- expectedMod && !refEq(fn.mod, mod)) {
            Fail("${fnLabel}: parent module mismatch")
        }
        if (fn.valueTy.kind != TK_FUNC) {
            Fail("${fnLabel}: function value type '${fn.valueTy.text}' is not a function type")
            return
        }
        let retTy = match (fn.valueTy.elem) {
            case Some(t) => t
            case None =>
                Fail("${fnLabel}: function type is missing return type")
                return
        }
        if (fn.args.size != fn.valueTy.elems.size) {
            Fail("${fnLabel}: parameter count ${fn.args.size} does not match signature count ${fn.valueTy.elems.size}")
        } else {
            for (i in 0..fn.args.size) {
                let arg = fn.args[i]
                if (!refEq(arg.fn, fn)) {
                    Fail("${fnLabel}: parameter ${i} belongs to a different function")
                }
                if (!SameLLType(arg.ty, fn.valueTy.elems[i])) {
                    Fail("${fnLabel}: parameter ${i} type '${arg.ty.text}' does not match signature '${fn.valueTy.elems[i].text}'")
                }
            }
        }
        if (fn.isDecl) {
            return
        }

        // 1. Collect blocks and verify block ownership.
        let blocks = ArrayList<LLBlock>()
        let blockIdx = HashMap<UIntNative, Int64>()
        var curBlock = fn.blocks.first
        while (let Some(v) <- curBlock) {
            match (v as LLBlock) {
                case Some(b) =>
                    let id = LLHandles.Of(b)
                    if (blockIdx.contains(id)) {
                        Fail("${fnLabel}: duplicate basic block '${b.name}' in function block list")
                        return
                    }
                    if (let Some(owner) <- b.fn) {
                        if (!refEq(owner, fn)) {
                            Fail("${fnLabel}: basic block '${b.name}' owned by another function")
                        }
                    } else {
                        Fail("${fnLabel}: basic block '${b.name}' has no parent function")
                    }
                    blockIdx[id] = blocks.size
                    blocks.add(b)
                case None =>
                    Fail("${fnLabel}: function block list contains non-block value")
                    return
            }
            curBlock = v.next
        }
        if (blocks.isEmpty()) {
            return
        }

        let blockCount = blocks.size
        let succs = Array<ArrayList<Int64>>(blockCount, { _ => ArrayList<Int64>() })
        let preds = Array<ArrayList<Int64>>(blockCount, { _ => ArrayList<Int64>() })
        let instBlock = HashMap<UIntNative, Int64>()
        let instPos = HashMap<UIntNative, Int64>()
        let blockInsts = Array<ArrayList<LLInst>>(blockCount, { _ => ArrayList<LLInst>() })

        // 2. Structural walk of each block's instructions, terminators, and CFG edges.
        for (bi in 0..blockCount) {
            if (Full()) { return }
            let b = blocks[bi]
            let bLabel = "${fnLabel} block '${b.name}'"
            var curInst = b.insts.first
            var seenNonPhi = false
            var seenTerminator = false
            var pos = 0
            while (let Some(v) <- curInst) {
                let inst = match (v as LLInst) {
                    case Some(i) => i
                    case None =>
                        Fail("${bLabel}: instruction list contains non-instruction value")
                        break
                }
                if (let Some(parent) <- inst.parent) {
                    if (!refEq(parent, b)) {
                        Fail("${bLabel}: instruction parent block mismatch")
                    }
                } else {
                    Fail("${bLabel}: instruction has no parent block")
                }
                if (seenTerminator) {
                    Fail("${bLabel}: terminator found in the middle of a basic block")
                }
                if (inst.opcode == OP_PHI) {
                    if (seenNonPhi) {
                        Fail("${bLabel}: PHI nodes not grouped at top of basic block")
                    }
                } else {
                    if (inst.opcode == OP_LANDINGPAD && seenNonPhi) {
                        Fail("${bLabel}: landingpad instruction must be first non-PHI instruction in block")
                    }
                    seenNonPhi = true
                }
                if (inst.IsTerminator()) {
                    seenTerminator = true
                }
                let instId = LLHandles.Of(inst)
                instBlock[instId] = bi
                instPos[instId] = pos
                blockInsts[bi].add(inst)
                pos++
                curInst = v.next
            }
            if (blockInsts[bi].isEmpty()) {
                Fail("${bLabel}: basic block is empty (missing terminator)")
                continue
            }
            let last = blockInsts[bi][blockInsts[bi].size - 1]
            if (!last.IsTerminator()) {
                Fail("${bLabel}: basic block does not end with a terminator instruction")
            } else {
                VerifyTerminatorAndCollectEdges(fnLabel, bLabel, bi, last, retTy, blockIdx, succs, preds)
            }
        }

        // Entry block must not have predecessors in LLVM IR.
        if (!preds[0].isEmpty()) {
            Fail("${fnLabel}: entry block '${blocks[0].name}' must not have predecessors")
        }

        // 3. Per-instruction type, operand, and PHI checks.
        for (bi in 0..blockCount) {
            if (Full()) { return }
            let bLabel = "${fnLabel} block '${blocks[bi].name}'"
            for (inst in blockInsts[bi]) {
                if (Full()) { return }
                VerifyInstruction(fn, fnLabel, bLabel, bi, inst, blockIdx, preds[bi])
            }
        }
        if (!errors.isEmpty()) {
            return
        }

        // 4. SSA ownership and dominance verification.
        VerifyDominance(fn, fnLabel, blocks, blockInsts, blockIdx, succs, preds, instBlock, instPos)
    }

    private func SafeOperand(label: String, inst: LLInst, index: Int64): Option<LLValue> {
        if (index < 0 || index >= inst.ops.size) {
            Fail("${label}: operand index ${index} out of bounds (size ${inst.ops.size})")
            return None
        }
        match (inst.ops[index].value) {
            case Some(v) => return Some(v)
            case None =>
                Fail("${label}: null operand at index ${index}")
                return None
        }
    }

    private func CheckSuccessorBlock(label: String, value: LLValue, fromIdx: Int64,
        blockIdx: HashMap<UIntNative, Int64>, succs: Array<ArrayList<Int64>>,
        preds: Array<ArrayList<Int64>>): Unit {
        match (value as LLBlock) {
            case Some(target) =>
                if (let Some(ti) <- blockIdx.get(LLHandles.Of(target))) {
                    succs[fromIdx].add(ti)
                    preds[ti].add(fromIdx)
                } else {
                    Fail("${label}: terminator targets basic block '${target.name}' outside enclosing function")
                }
            case None =>
                Fail("${label}: terminator successor operand is not a basic block")
        }
    }

    private func VerifyTerminatorAndCollectEdges(fnLabel: String, bLabel: String, bi: Int64,
        term: LLInst, retTy: LLType, blockIdx: HashMap<UIntNative, Int64>,
        succs: Array<ArrayList<Int64>>, preds: Array<ArrayList<Int64>>): Unit {
        match (term.opcode) {
            case 1 => // OP_RET
                if (retTy.kind == TK_VOID) {
                    if (term.ops.size != 0) {
                        Fail("${bLabel}: void function must return void, found ${term.ops.size} return operand(s)")
                    }
                } else {
                    if (term.ops.size != 1) {
                        Fail("${bLabel}: non-void function must return a value of type '${retTy.text}'")
                    } else if (let Some(retVal) <- SafeOperand(bLabel, term, 0)) {
                        if (!SameLLType(retVal.ty, retTy)) {
                            Fail("${bLabel}: return value type '${retVal.ty.text}' does not match function return type '${retTy.text}'")
                        }
                    }
                }
            case 70 => // OP_BR
                if (term.ops.size != 1) {
                    Fail("${bLabel}: unconditional br expects 1 operand, found ${term.ops.size}")
                } else if (let Some(dest) <- SafeOperand(bLabel, term, 0)) {
                    CheckSuccessorBlock(bLabel, dest, bi, blockIdx, succs, preds)
                }
            case 2 => // OP_CONDBR
                if (term.ops.size != 3) {
                    Fail("${bLabel}: conditional br expects 3 operands, found ${term.ops.size}")
                } else {
                    if (let Some(cond) <- SafeOperand(bLabel, term, 0)) {
                        if (cond.ty.kind != TK_INT || cond.ty.bits != 1u32) {
                            Fail("${bLabel}: branch condition must have type i1, found '${cond.ty.text}'")
                        }
                    }
                    if (let Some(trueDest) <- SafeOperand(bLabel, term, 2)) {
                        CheckSuccessorBlock(bLabel, trueDest, bi, blockIdx, succs, preds)
                    }
                    if (let Some(falseDest) <- SafeOperand(bLabel, term, 1)) {
                        CheckSuccessorBlock(bLabel, falseDest, bi, blockIdx, succs, preds)
                    }
                }
            case 3 => // OP_SWITCH
                if (term.ops.size < 2 || (term.ops.size % 2) != 0) {
                    Fail("${bLabel}: switch expects an even operand count >= 2, found ${term.ops.size}")
                    return
                }
                let condTy: Option<LLType> = match (SafeOperand(bLabel, term, 0)) {
                    case Some(cond) =>
                        if (!IsIntegerLLType(cond.ty)) {
                            Fail("${bLabel}: switch condition must have integer type, found '${cond.ty.text}'")
                        }
                        Some(cond.ty)
                    case None => None
                }
                if (let Some(defDest) <- SafeOperand(bLabel, term, 1)) {
                    CheckSuccessorBlock(bLabel, defDest, bi, blockIdx, succs, preds)
                }
                var k = 2
                while (k < term.ops.size) {
                    if (let Some(caseVal) <- SafeOperand(bLabel, term, k)) {
                        if (caseVal.kind != VK.CInt) {
                            Fail("${bLabel}: switch case value must be an integer constant")
                        } else if (let Some(ct) <- condTy && !SameLLType(caseVal.ty, ct)) {
                            Fail("${bLabel}: switch case type '${caseVal.ty.text}' does not match condition type '${ct.text}'")
                        }
                    }
                    if (let Some(caseDest) <- SafeOperand(bLabel, term, k + 1)) {
                        CheckSuccessorBlock(bLabel, caseDest, bi, blockIdx, succs, preds)
                    }
                    k += 2
                }
            case 5 => // OP_INVOKE
                if (term.ops.size < 3) {
                    Fail("${bLabel}: invoke expects at least 3 operands, found ${term.ops.size}")
                    return
                }
                if (let Some(normalDest) <- SafeOperand(bLabel, term, term.ops.size - 3)) {
                    CheckSuccessorBlock(bLabel, normalDest, bi, blockIdx, succs, preds)
                }
                if (let Some(unwindDest) <- SafeOperand(bLabel, term, term.ops.size - 2)) {
                    CheckSuccessorBlock(bLabel, unwindDest, bi, blockIdx, succs, preds)
                }
            case 7 => // OP_UNREACHABLE
                if (term.ops.size != 0) {
                    Fail("${bLabel}: unreachable expects 0 operands, found ${term.ops.size}")
                }
            case 58 => // OP_RESUME
                if (term.ops.size != 1) {
                    Fail("${bLabel}: resume expects 1 operand, found ${term.ops.size}")
                } else {
                    let _ = SafeOperand(bLabel, term, 0)
                }
            case 61 => // OP_CLEANUPRET
                if (term.ops.size < 1 || term.ops.size > 2) {
                    Fail("${bLabel}: cleanupret expects 1 or 2 operands, found ${term.ops.size}")
                } else {
                    if (let Some(pad) <- SafeOperand(bLabel, term, 0)) {
                        if (pad.ty.kind != TK_TOKEN) {
                            Fail("${bLabel}: cleanupret pad operand must have token type, found '${pad.ty.text}'")
                        }
                    }
                    if (term.ops.size == 2 && let Some(dest) <- SafeOperand(bLabel, term, 1)) {
                        CheckSuccessorBlock(bLabel, dest, bi, blockIdx, succs, preds)
                    }
                }
            case 62 => // OP_CATCHRET
                if (term.ops.size != 2) {
                    Fail("${bLabel}: catchret expects 2 operands, found ${term.ops.size}")
                } else {
                    if (let Some(pad) <- SafeOperand(bLabel, term, 0)) {
                        if (pad.ty.kind != TK_TOKEN) {
                            Fail("${bLabel}: catchret pad operand must have token type, found '${pad.ty.text}'")
                        }
                    }
                    if (let Some(dest) <- SafeOperand(bLabel, term, 1)) {
                        CheckSuccessorBlock(bLabel, dest, bi, blockIdx, succs, preds)
                    }
                }
            case 65 => // OP_CATCHSWITCH
                if (term.ops.size < 1) {
                    Fail("${bLabel}: catchswitch expects at least 1 operand")
                } else {
                    if (let Some(pad) <- SafeOperand(bLabel, term, 0)) {
                        if (pad.ty.kind != TK_TOKEN) {
                            Fail("${bLabel}: catchswitch parent pad must have token type, found '${pad.ty.text}'")
                        }
                    }
                    for (k in 1..term.ops.size) {
                        if (let Some(op) <- SafeOperand(bLabel, term, k)) {
                            CheckSuccessorBlock(bLabel, op, bi, blockIdx, succs, preds)
                        }
                    }
                }
            case _ =>
                Fail("${fnLabel}: unsupported terminator opcode ${term.opcode}")
        }
    }

    private func VerifyInstruction(fn: LLGlobal, fnLabel: String, bLabel: String, bi: Int64,
        inst: LLInst, blockIdx: HashMap<UIntNative, Int64>, blockPreds: ArrayList<Int64>): Unit {
        let op = inst.opcode
        if (!IsKnownLLOpcode(op)) {
            Fail("${bLabel}: unsupported instruction opcode ${op}")
            return
        }
        // Check all operand slots are non-null up front.
        for (k in 0..inst.ops.size) {
            if (inst.ops[k].value.isNone()) {
                Fail("${bLabel}: instruction opcode ${op} has null operand at index ${k}")
                return
            }
        }
        if (op >= 8 && op <= 25) {
            VerifyBinaryInst(bLabel, inst)
            return
        }
        if ((op >= 30 && op <= 41) || op == 60) {
            VerifyCastInst(bLabel, inst)
            return
        }
        match (op) {
            case 1 | 2 | 3 | 7 | 58 | 61 | 62 | 65 | 70 => () // Already verified in terminator pass.
            case 5 | 45 => VerifyCallOrInvoke(bLabel, inst)
            case 26 => // OP_ALLOCA
                match (inst.srcTy) {
                    case Some(allocTy) =>
                        if (IsVoidLike(allocTy) || allocTy.kind == TK_TOKEN) {
                            Fail("${bLabel}: alloca cannot allocate type '${allocTy.text}'")
                        }
                    case None => Fail("${bLabel}: alloca is missing allocated element type")
                }
                if (!IsPointerLLType(inst.ty)) {
                    Fail("${bLabel}: alloca result must have pointer type, found '${inst.ty.text}'")
                }
                if (inst.ops.size > 1) {
                    Fail("${bLabel}: alloca expects 0 or 1 operand, found ${inst.ops.size}")
                } else if (inst.ops.size == 1 && !IsIntegerLLType(inst.Op(0).ty)) {
                    Fail("${bLabel}: alloca array size must have integer type, found '${inst.Op(0).ty.text}'")
                }
            case 27 => // OP_LOAD
                if (inst.ops.size != 1) {
                    Fail("${bLabel}: load expects 1 operand, found ${inst.ops.size}")
                } else if (!IsPointerLLType(inst.Op(0).ty)) {
                    Fail("${bLabel}: load pointer operand must have pointer type, found '${inst.Op(0).ty.text}'")
                }
                if (IsVoidLike(inst.ty)) {
                    Fail("${bLabel}: load result cannot have type '${inst.ty.text}'")
                }
            case 28 => // OP_STORE
                if (inst.ops.size != 2) {
                    Fail("${bLabel}: store expects 2 operands, found ${inst.ops.size}")
                } else {
                    if (IsVoidLike(inst.Op(0).ty)) {
                        Fail("${bLabel}: cannot store value of type '${inst.Op(0).ty.text}'")
                    }
                    if (!IsPointerLLType(inst.Op(1).ty)) {
                        Fail("${bLabel}: store destination must have pointer type, found '${inst.Op(1).ty.text}'")
                    }
                }
                if (inst.ty.kind != TK_VOID) {
                    Fail("${bLabel}: store instruction must have void type, found '${inst.ty.text}'")
                }
            case 29 => // OP_GEP
                if (inst.srcTy.isNone()) {
                    Fail("${bLabel}: getelementptr is missing source element type")
                }
                if (inst.ops.size < 1) {
                    Fail("${bLabel}: getelementptr expects at least 1 operand")
                } else {
                    if (!IsFirstClassScalarOrVector(inst.Op(0).ty, IsPointerLLType)) {
                        Fail("${bLabel}: getelementptr base must have pointer type, found '${inst.Op(0).ty.text}'")
                    }
                    for (k in 1..inst.ops.size) {
                        if (!IsFirstClassScalarOrVector(inst.Op(k).ty, IsIntegerLLType)) {
                            Fail("${bLabel}: getelementptr index ${k} must have integer type, found '${inst.Op(k).ty.text}'")
                        }
                    }
                }
                if (!IsFirstClassScalarOrVector(inst.ty, IsPointerLLType)) {
                    Fail("${bLabel}: getelementptr result must have pointer type, found '${inst.ty.text}'")
                }
            case 42 => // OP_ICMP
                if (inst.ops.size != 2) {
                    Fail("${bLabel}: icmp expects 2 operands, found ${inst.ops.size}")
                } else {
                    let lhs = inst.Op(0).ty
                    let rhs = inst.Op(1).ty
                    if (!SameLLType(lhs, rhs)) {
                        Fail("${bLabel}: icmp operand types '${lhs.text}' and '${rhs.text}' do not match")
                    }
                    if (!IsFirstClassScalarOrVector(lhs, { t => IsIntegerLLType(t) || IsPointerLLType(t) })) {
                        Fail("${bLabel}: icmp requires integer or pointer operands, found '${lhs.text}'")
                    }
                    if (!IsI1OrI1Vector(inst.ty, VectorLaneCount(lhs))) {
                        Fail("${bLabel}: icmp result must be i1 (or matching i1 vector), found '${inst.ty.text}'")
                    }
                }
            case 43 => // OP_FCMP
                if (inst.ops.size != 2) {
                    Fail("${bLabel}: fcmp expects 2 operands, found ${inst.ops.size}")
                } else {
                    let lhs = inst.Op(0).ty
                    let rhs = inst.Op(1).ty
                    if (!SameLLType(lhs, rhs)) {
                        Fail("${bLabel}: fcmp operand types '${lhs.text}' and '${rhs.text}' do not match")
                    }
                    if (!IsFirstClassScalarOrVector(lhs, IsFloatLLType)) {
                        Fail("${bLabel}: fcmp requires floating-point operands, found '${lhs.text}'")
                    }
                    if (!IsI1OrI1Vector(inst.ty, VectorLaneCount(lhs))) {
                        Fail("${bLabel}: fcmp result must be i1 (or matching i1 vector), found '${inst.ty.text}'")
                    }
                }
            case 44 => VerifyPhiInst(bLabel, bi, inst, blockIdx, blockPreds)
            case 46 => // OP_SELECT
                if (inst.ops.size != 3) {
                    Fail("${bLabel}: select expects 3 operands, found ${inst.ops.size}")
                } else {
                    let condTy = inst.Op(0).ty
                    let trueTy = inst.Op(1).ty
                    let falseTy = inst.Op(2).ty
                    let condValid = IsI1OrI1Vector(condTy, None) ||
                        (trueTy.kind == TK_VECTOR && IsI1OrI1Vector(condTy, VectorLaneCount(trueTy)))
                    if (!condValid) {
                        Fail("${bLabel}: select condition must have i1 or matching i1 vector type, found '${condTy.text}'")
                    }
                    if (!SameLLType(trueTy, falseTy) || !SameLLType(trueTy, inst.ty)) {
                        Fail("${bLabel}: select value types '${trueTy.text}', '${falseTy.text}', and result '${inst.ty.text}' must match")
                    }
                }
            case 51 => // OP_INSERTELEMENT
                if (inst.ops.size != 3) {
                    Fail("${bLabel}: insertelement expects 3 operands, found ${inst.ops.size}")
                } else {
                    let vecTy = inst.Op(0).ty
                    if (vecTy.kind != TK_VECTOR) {
                        Fail("${bLabel}: insertelement first operand must be a vector, found '${vecTy.text}'")
                    } else if (let Some(elemTy) <- vecTy.elem && !SameLLType(inst.Op(1).ty, elemTy)) {
                        Fail("${bLabel}: insertelement value type '${inst.Op(1).ty.text}' does not match vector element '${elemTy.text}'")
                    }
                    if (!IsIntegerLLType(inst.Op(2).ty)) {
                        Fail("${bLabel}: insertelement index must be an integer, found '${inst.Op(2).ty.text}'")
                    }
                    if (!SameLLType(inst.ty, vecTy)) {
                        Fail("${bLabel}: insertelement result type '${inst.ty.text}' does not match vector type '${vecTy.text}'")
                    }
                }
            case 52 => // OP_SHUFFLE
                if (inst.ops.size != 3) {
                    Fail("${bLabel}: shufflevector expects 3 operands, found ${inst.ops.size}")
                } else {
                    let v1Ty = inst.Op(0).ty
                    let v2Ty = inst.Op(1).ty
                    let maskTy = inst.Op(2).ty
                    if (v1Ty.kind != TK_VECTOR || !SameLLType(v1Ty, v2Ty)) {
                        Fail("${bLabel}: shufflevector operands must have matching vector types")
                    }
                    if (maskTy.kind != TK_VECTOR) {
                        Fail("${bLabel}: shufflevector mask must have vector type, found '${maskTy.text}'")
                    }
                    if (inst.ty.kind != TK_VECTOR || inst.ty.count != maskTy.count) {
                        Fail("${bLabel}: shufflevector result must be a vector matching mask length")
                    }
                }
            case 53 => // OP_EXTRACTVALUE
                if (inst.ops.size != 1) {
                    Fail("${bLabel}: extractvalue expects 1 operand, found ${inst.ops.size}")
                } else {
                    VerifyAggregateIndex(bLabel, "extractvalue", inst.Op(0).ty, inst.index, inst.ty)
                }
            case 54 => // OP_INSERTVALUE
                if (inst.ops.size != 2) {
                    Fail("${bLabel}: insertvalue expects 2 operands, found ${inst.ops.size}")
                } else {
                    let aggTy = inst.Op(0).ty
                    VerifyAggregateIndex(bLabel, "insertvalue", aggTy, inst.index, inst.Op(1).ty)
                    if (!SameLLType(inst.ty, aggTy)) {
                        Fail("${bLabel}: insertvalue result type '${inst.ty.text}' does not match aggregate '${aggTy.text}'")
                    }
                }
            case 55 => // OP_FENCE
                if (inst.ops.size != 0) {
                    Fail("${bLabel}: fence expects 0 operands, found ${inst.ops.size}")
                }
                if (inst.ordering == 0u32) {
                    Fail("${bLabel}: fence must have an atomic ordering")
                }
            case 56 => // OP_CMPXCHG
                if (inst.ops.size != 3) {
                    Fail("${bLabel}: cmpxchg expects 3 operands, found ${inst.ops.size}")
                } else {
                    if (!IsPointerLLType(inst.Op(0).ty)) {
                        Fail("${bLabel}: cmpxchg pointer must have pointer type, found '${inst.Op(0).ty.text}'")
                    }
                    if (!SameLLType(inst.Op(1).ty, inst.Op(2).ty)) {
                        Fail("${bLabel}: cmpxchg expected and new value types must match")
                    }
                    if (inst.ty.kind != TK_STRUCT || inst.ty.elems.size != 2 ||
                        !SameLLType(inst.ty.elems[0], inst.Op(1).ty) ||
                        !IsI1OrI1Vector(inst.ty.elems[1], None)) {
                        Fail("${bLabel}: cmpxchg result must be '{ T, i1 }', found '${inst.ty.text}'")
                    }
                }
            case 57 => // OP_RMW
                if (inst.ops.size != 2) {
                    Fail("${bLabel}: atomicrmw expects 2 operands, found ${inst.ops.size}")
                } else {
                    if (!IsPointerLLType(inst.Op(0).ty)) {
                        Fail("${bLabel}: atomicrmw pointer must have pointer type, found '${inst.Op(0).ty.text}'")
                    }
                    if (!SameLLType(inst.ty, inst.Op(1).ty)) {
                        Fail("${bLabel}: atomicrmw result type '${inst.ty.text}' does not match value type '${inst.Op(1).ty.text}'")
                    }
                }
            case 59 => // OP_LANDINGPAD
                if (fn.personality.value.isNone()) {
                    Fail("${bLabel}: landingpad in ${fnLabel} requires a personality function")
                }
                if (IsVoidLike(inst.ty)) {
                    Fail("${bLabel}: landingpad result cannot have type '${inst.ty.text}'")
                }
            case 63 | 64 => // OP_CATCHPAD / OP_CLEANUPPAD
                if (inst.ops.size < 1) {
                    Fail("${bLabel}: exception pad expects at least 1 parent pad operand")
                } else if (inst.Op(0).ty.kind != TK_TOKEN) {
                    Fail("${bLabel}: exception pad parent operand must have token type, found '${inst.Op(0).ty.text}'")
                }
                if (inst.ty.kind != TK_TOKEN) {
                    Fail("${bLabel}: exception pad result must have token type, found '${inst.ty.text}'")
                }
            case 66 => // OP_FNEG
                if (inst.ops.size != 1) {
                    Fail("${bLabel}: fneg expects 1 operand, found ${inst.ops.size}")
                } else {
                    let opTy = inst.Op(0).ty
                    if (!IsFirstClassScalarOrVector(opTy, IsFloatLLType)) {
                        Fail("${bLabel}: fneg requires floating-point operand, found '${opTy.text}'")
                    }
                    if (!SameLLType(inst.ty, opTy)) {
                        Fail("${bLabel}: fneg result type '${inst.ty.text}' does not match operand '${opTy.text}'")
                    }
                }
            case _ => ()
        }
    }

    private func VerifyBinaryInst(bLabel: String, inst: LLInst): Unit {
        if (inst.ops.size != 2) {
            Fail("${bLabel}: binary instruction opcode ${inst.opcode} expects 2 operands, found ${inst.ops.size}")
            return
        }
        let lhs = inst.Op(0).ty
        let rhs = inst.Op(1).ty
        if (!SameLLType(lhs, rhs)) {
            Fail("${bLabel}: binary instruction operand types '${lhs.text}' and '${rhs.text}' do not match")
        }
        if (!SameLLType(inst.ty, lhs)) {
            Fail("${bLabel}: binary instruction result type '${inst.ty.text}' does not match operand type '${lhs.text}'")
        }
        if (IsFloatBinaryOpcode(inst.opcode)) {
            if (!IsFirstClassScalarOrVector(lhs, IsFloatLLType)) {
                Fail("${bLabel}: floating-point binary opcode ${inst.opcode} requires float operand, found '${lhs.text}'")
            }
        } else {
            if (!IsFirstClassScalarOrVector(lhs, IsIntegerLLType)) {
                Fail("${bLabel}: integer binary opcode ${inst.opcode} requires integer operand, found '${lhs.text}'")
            }
        }
    }

    private func VerifyCastInst(bLabel: String, inst: LLInst): Unit {
        if (inst.ops.size != 1) {
            Fail("${bLabel}: cast instruction opcode ${inst.opcode} expects 1 operand, found ${inst.ops.size}")
            return
        }
        let src = inst.Op(0).ty
        let dst = inst.ty
        if (inst.opcode != 41 && VectorLaneCount(src) != VectorLaneCount(dst)) {
            Fail("${bLabel}: cast opcode ${inst.opcode} vector shape mismatch between '${src.text}' and '${dst.text}'")
            return
        }
        let sElem = ScalarElementType(src)
        let dElem = ScalarElementType(dst)
        match (inst.opcode) {
            case 30 => // trunc
                if (!IsIntegerLLType(sElem) || !IsIntegerLLType(dElem) || sElem.bits <= dElem.bits) {
                    Fail("${bLabel}: invalid trunc from '${src.text}' to '${dst.text}'")
                }
            case 31 | 32 => // zext | sext
                if (!IsIntegerLLType(sElem) || !IsIntegerLLType(dElem) || sElem.bits >= dElem.bits) {
                    Fail("${bLabel}: invalid integer extension from '${src.text}' to '${dst.text}'")
                }
            case 33 | 34 => // fptoui | fptosi
                if (!IsFloatLLType(sElem) || !IsIntegerLLType(dElem)) {
                    Fail("${bLabel}: invalid fp-to-int cast from '${src.text}' to '${dst.text}'")
                }
            case 35 | 36 => // uitofp | sitofp
                if (!IsIntegerLLType(sElem) || !IsFloatLLType(dElem)) {
                    Fail("${bLabel}: invalid int-to-fp cast from '${src.text}' to '${dst.text}'")
                }
            case 37 => // fptrunc
                if (!IsFloatLLType(sElem) || !IsFloatLLType(dElem) || FloatBitWidth(sElem) <= FloatBitWidth(dElem)) {
                    Fail("${bLabel}: invalid fptrunc from '${src.text}' to '${dst.text}'")
                }
            case 38 => // fpext
                if (!IsFloatLLType(sElem) || !IsFloatLLType(dElem) || FloatBitWidth(sElem) >= FloatBitWidth(dElem)) {
                    Fail("${bLabel}: invalid fpext from '${src.text}' to '${dst.text}'")
                }
            case 39 => // ptrtoint
                if (!IsPointerLLType(sElem) || !IsIntegerLLType(dElem)) {
                    Fail("${bLabel}: invalid ptrtoint from '${src.text}' to '${dst.text}'")
                }
            case 40 => // inttoptr
                if (!IsIntegerLLType(sElem) || !IsPointerLLType(dElem)) {
                    Fail("${bLabel}: invalid inttoptr from '${src.text}' to '${dst.text}'")
                }
            case 41 => // bitcast
                if (IsVoidLike(src) || IsVoidLike(dst) || src.kind == TK_TOKEN || dst.kind == TK_TOKEN ||
                    src.IsAggregate() || dst.IsAggregate()) {
                    Fail("${bLabel}: invalid bitcast from '${src.text}' to '${dst.text}'")
                } else if (IsPointerLLType(src) && IsPointerLLType(dst)) {
                    if (src.bits != dst.bits) {
                        Fail("${bLabel}: bitcast cannot change pointer address space from '${src.text}' to '${dst.text}'")
                    }
                } else if (IsPointerLLType(src) || IsPointerLLType(dst)) {
                    Fail("${bLabel}: bitcast cannot convert between pointer and non-pointer ('${src.text}' to '${dst.text}')")
                } else if (let Some(sw) <- ScalarBitWidth(src) && let Some(dw) <- ScalarBitWidth(dst) && sw != dw) {
                    Fail("${bLabel}: bitcast bitwidth mismatch between '${src.text}' (${sw}) and '${dst.text}' (${dw})")
                }
            case 60 => // addrspacecast
                if (!IsPointerLLType(sElem) || !IsPointerLLType(dElem) || sElem.bits == dElem.bits) {
                    Fail("${bLabel}: invalid addrspacecast from '${src.text}' to '${dst.text}'")
                }
            case _ => ()
        }
    }

    private func VerifyCallOrInvoke(bLabel: String, inst: LLInst): Unit {
        let minOps = if (inst.opcode == OP_INVOKE) { 3 } else { 1 }
        if (inst.ops.size < minOps) {
            Fail("${bLabel}: call/invoke has too few operands (${inst.ops.size})")
            return
        }
        let fnTy = match (inst.fnTy) {
            case Some(ft) => ft
            case None =>
                Fail("${bLabel}: call/invoke is missing function type")
                return
        }
        if (fnTy.kind != TK_FUNC) {
            Fail("${bLabel}: call/invoke type '${fnTy.text}' is not a function type")
            return
        }
        if (let Some(retTy) <- fnTy.elem) {
            if (!SameLLType(inst.ty, retTy)) {
                Fail("${bLabel}: call/invoke result type '${inst.ty.text}' does not match return type '${retTy.text}'")
            }
        } else {
            Fail("${bLabel}: call/invoke function type is missing return type")
        }
        let callee = inst.Op(inst.ops.size - 1)
        if (!IsPointerLLType(callee.ty) && callee.kind != VK.Asm) {
            Fail("${bLabel}: call/invoke callee must have pointer type, found '${callee.ty.text}'")
        }
        let argCount = inst.argCount
        let expectedFixed = fnTy.elems.size
        if (fnTy.vararg) {
            if (argCount < expectedFixed) {
                Fail("${bLabel}: variadic call expects at least ${expectedFixed} argument(s), found ${argCount}")
                return
            }
        } else if (argCount != expectedFixed) {
            Fail("${bLabel}: call expects ${expectedFixed} argument(s), found ${argCount}")
            return
        }
        for (k in 0..expectedFixed) {
            let argTy = inst.Op(k).ty
            if (!SameLLType(argTy, fnTy.elems[k])) {
                Fail("${bLabel}: call argument ${k} type '${argTy.text}' does not match parameter type '${fnTy.elems[k].text}'")
            }
        }
    }

    private func VerifyAggregateIndex(bLabel: String, opName: String, aggTy: LLType, index: UInt32,
        elemTy: LLType): Unit {
        if (!aggTy.IsAggregate()) {
            Fail("${bLabel}: ${opName} requires aggregate operand, found '${aggTy.text}'")
            return
        }
        if (aggTy.kind == TK_STRUCT) {
            if (aggTy.isOpaque) {
                Fail("${bLabel}: ${opName} cannot index into opaque struct '${aggTy.text}'")
                return
            }
            if (Int64(index) >= aggTy.elems.size) {
                Fail("${bLabel}: ${opName} index ${index} out of bounds for struct '${aggTy.text}'")
                return
            }
            let expected = aggTy.elems[Int64(index)]
            if (!SameLLType(elemTy, expected)) {
                Fail("${bLabel}: ${opName} element type '${elemTy.text}' does not match field type '${expected.text}'")
            }
        } else {
            if (UInt64(index) >= aggTy.count) {
                Fail("${bLabel}: ${opName} index ${index} out of bounds for array '${aggTy.text}'")
                return
            }
            if (let Some(expected) <- aggTy.elem) {
                if (!SameLLType(elemTy, expected)) {
                    Fail("${bLabel}: ${opName} element type '${elemTy.text}' does not match array element '${expected.text}'")
                }
            }
        }
    }

    private func VerifyPhiInst(bLabel: String, bi: Int64, inst: LLInst,
        blockIdx: HashMap<UIntNative, Int64>, blockPreds: ArrayList<Int64>): Unit {
        if (IsVoidLike(inst.ty)) {
            Fail("${bLabel}: PHI node cannot have type '${inst.ty.text}'")
        }
        if (inst.ops.size != inst.phiBlocks.size) {
            Fail("${bLabel}: PHI incoming value count (${inst.ops.size}) does not match incoming block count (${inst.phiBlocks.size})")
            return
        }
        if (bi == 0 && inst.ops.size > 0) {
            Fail("${bLabel}: entry block PHI node cannot have incoming edges")
            return
        }
        let expectedCounts = HashMap<Int64, Int64>()
        for (p in blockPreds) {
            expectedCounts[p] = (expectedCounts.get(p) ?? 0) + 1
        }
        let actualCounts = HashMap<Int64, Int64>()
        let seenValueByPred = HashMap<Int64, LLValue>()
        for (k in 0..inst.ops.size) {
            let val = inst.Op(k)
            if (!SameLLType(val.ty, inst.ty)) {
                Fail("${bLabel}: PHI incoming value ${k} type '${val.ty.text}' does not match PHI type '${inst.ty.text}'")
            }
            let inBlock = inst.phiBlocks[k]
            let inIdx = match (blockIdx.get(LLHandles.Of(inBlock))) {
                case Some(idx) => idx
                case None =>
                    Fail("${bLabel}: PHI references incoming block '${inBlock.name}' outside enclosing function")
                    continue
            }
            if (!expectedCounts.contains(inIdx)) {
                Fail("${bLabel}: PHI has incoming entry for non-predecessor block '${inBlock.name}'")
            }
            if (let Some(prevVal) <- seenValueByPred.get(inIdx)) {
                if (!refEq(prevVal, val)) {
                    Fail("${bLabel}: PHI has conflicting incoming values for predecessor block '${inBlock.name}'")
                }
            } else {
                seenValueByPred[inIdx] = val
            }
            actualCounts[inIdx] = (actualCounts.get(inIdx) ?? 0) + 1
        }
        if (inst.ops.size != blockPreds.size) {
            Fail("${bLabel}: PHI node has ${inst.ops.size} incoming edge(s), expected ${blockPreds.size}")
            return
        }
        for ((p, count) in expectedCounts) {
            if ((actualCounts.get(p) ?? 0) != count) {
                Fail("${bLabel}: PHI incoming edge count does not match predecessor CFG edges")
                return
            }
        }
    }

    private func VerifyDominance(fn: LLGlobal, fnLabel: String, blocks: ArrayList<LLBlock>,
        blockInsts: Array<ArrayList<LLInst>>, blockIdx: HashMap<UIntNative, Int64>,
        succs: Array<ArrayList<Int64>>, preds: Array<ArrayList<Int64>>,
        instBlock: HashMap<UIntNative, Int64>, instPos: HashMap<UIntNative, Int64>): Unit {
        let blockCount = blocks.size
        // Compute DFS postorder from entry block (0).
        let poIndex = Array<Int64>(blockCount, repeat: -1)
        let poBlocks = ArrayList<Int64>()
        let visited = Array<Bool>(blockCount, repeat: false)
        let stack = ArrayList<(Int64, Int64)>()
        visited[0] = true
        stack.add((0, 0))
        while (!stack.isEmpty()) {
            let top = stack.size - 1
            let (b, nextSucc) = stack[top]
            if (nextSucc < succs[b].size) {
                stack[top] = (b, nextSucc + 1)
                let s = succs[b][nextSucc]
                if (!visited[s]) {
                    visited[s] = true
                    stack.add((s, 0))
                }
            } else {
                stack.remove(at: top)
                poIndex[b] = poBlocks.size
                poBlocks.add(b)
            }
        }

        // Cooper-Harvey-Kennedy immediate dominators over postorder indices.
        let reachCount = poBlocks.size
        let idom = Array<Int64>(reachCount, repeat: -1)
        if (reachCount > 0) {
            idom[reachCount - 1] = reachCount - 1
            var changed = true
            while (changed) {
                changed = false
                for (n in (reachCount - 2)..=0 : -1) {
                    let b = poBlocks[n]
                    var best = -1
                    for (p in preds[b]) {
                        let pi = poIndex[p]
                        if (pi >= 0 && idom[pi] >= 0) {
                            best = if (best < 0) { pi } else { IntersectDom(idom, pi, best) }
                        }
                    }
                    if (best >= 0 && idom[n] != best) {
                        idom[n] = best
                        changed = true
                    }
                }
            }
        }

        let dominates = { defB: Int64, useB: Int64 =>
            let defPo = poIndex[defB]
            let usePo = poIndex[useB]
            if (defPo < 0 || usePo < 0) {
                return false
            }
            var cur = usePo
            while (cur < defPo) {
                let next = idom[cur]
                if (next == cur || next < 0) { return false }
                cur = next
            }
            return cur == defPo
        }

        // Matches LLVM DominatorTree::dominates(BasicBlockEdge(startB, endB), useB)
        // for a reachable use block (poIndex[useB] >= 0).
        let edgeDominatesBlock = { startB: Int64, endB: Int64, useB: Int64 =>
            if (poIndex[startB] < 0 || !dominates(endB, useB)) {
                return false
            }
            var seenStartEdge = false
            for (p in preds[endB]) {
                if (p == startB) {
                    if (seenStartEdge) {
                        // Multiple edges between startB and endB cannot uniquely dominate endB.
                        return false
                    }
                    seenStartEdge = true
                    continue
                }
                // Unreachable predecessors do not prevent dominance along (startB -> endB).
                if (poIndex[p] >= 0 && !dominates(endB, p)) {
                    return false
                }
            }
            return seenStartEdge
        }

        let invokeNormalDest = { def: LLInst =>
            if (def.ops.size < 3) {
                return Option<Int64>.None
            }
            match (def.Op(def.ops.size - 3) as LLBlock) {
                case Some(nb) => blockIdx.get(LLHandles.Of(nb))
                case None => Option<Int64>.None
            }
        }

        // Check every operand of every instruction.
        for (bi in 0..blockCount) {
            if (Full()) { return }
            let bLabel = "${fnLabel} block '${blocks[bi].name}'"
            let reachable = poIndex[bi] >= 0
            for (inst in blockInsts[bi]) {
                if (Full()) { return }
                let usePos = instPos[LLHandles.Of(inst)]
                if (inst.opcode == OP_PHI) {
                    for (k in 0..inst.ops.size) {
                        let val = inst.Op(k)
                        if (let Some(arg) <- (val as LLArg)) {
                            if (!refEq(arg.fn, fn)) {
                                Fail("${bLabel}: PHI uses argument belonging to another function")
                            }
                            continue
                        }
                        if (let Some(def) <- (val as LLInst)) {
                            let defId = LLHandles.Of(def)
                            let defB = match (instBlock.get(defId)) {
                                case Some(idx) => idx
                                case None =>
                                    Fail("${bLabel}: PHI uses instruction not belonging to enclosing function")
                                    continue
                            }
                            if (reachable) {
                                let inIdx = blockIdx[LLHandles.Of(inst.phiBlocks[k])]
                                if (poIndex[inIdx] >= 0) {
                                    if (def.opcode == OP_INVOKE) {
                                        // Invoke result is defined only along its normal edge
                                        // (LLVM DominatorTree::dominates(BasicBlockEdge, Use)).
                                        let normalIdxOpt = invokeNormalDest(def)
                                        let unwindBlock = def.Op(def.ops.size - 2)
                                        let normalBlock = def.Op(def.ops.size - 3)
                                        let isDirectNormalPhi = match (normalIdxOpt) {
                                            case Some(normalIdx) =>
                                                bi == normalIdx && inIdx == defB && !refEq(unwindBlock, normalBlock)
                                            case None => false
                                        }
                                        let dominated = if (isDirectNormalPhi) {
                                            poIndex[defB] >= 0
                                        } else {
                                            match (normalIdxOpt) {
                                                case Some(normalIdx) => edgeDominatesBlock(defB, normalIdx, inIdx)
                                                case None => false
                                            }
                                        }
                                        if (!dominated) {
                                            if (defB == inIdx && refEq(unwindBlock, blocks[bi]) && !refEq(normalBlock, blocks[bi])) {
                                                Fail("${bLabel}: invoke result cannot be used along unwind edge")
                                            } else {
                                                Fail("${bLabel}: invoke result in block '${blocks[defB].name}' does not dominate PHI incoming block '${inst.phiBlocks[k].name}'")
                                            }
                                        }
                                    } else if (!dominates(defB, inIdx)) {
                                        Fail("${bLabel}: instruction does not dominate PHI incoming block '${inst.phiBlocks[k].name}'")
                                    }
                                }
                            }
                        }
                    }
                    continue
                }
                for (k in 0..inst.ops.size) {
                    let val = inst.Op(k)
                    if (let Some(arg) <- (val as LLArg)) {
                        if (!refEq(arg.fn, fn)) {
                            Fail("${bLabel}: instruction uses argument belonging to another function")
                        }
                        continue
                    }
                    if (let Some(def) <- (val as LLInst)) {
                        let defId = LLHandles.Of(def)
                        let defB = match (instBlock.get(defId)) {
                            case Some(idx) => idx
                            case None =>
                                Fail("${bLabel}: instruction uses value not belonging to enclosing function")
                                continue
                        }
                        if (reachable) {
                            if (def.opcode == OP_INVOKE) {
                                let dominated = match (invokeNormalDest(def)) {
                                    case Some(normalIdx) => edgeDominatesBlock(defB, normalIdx, bi)
                                    case None => false
                                }
                                if (!dominated) {
                                    Fail("${bLabel}: invoke result in block '${blocks[defB].name}' does not dominate use in block '${blocks[bi].name}'")
                                }
                            } else if (defB == bi) {
                                if (instPos[defId] >= usePos) {
                                    Fail("${bLabel}: instruction does not dominate all uses (use before definition in same block)")
                                }
                            } else if (!dominates(defB, bi)) {
                                Fail("${bLabel}: instruction in block '${blocks[defB].name}' does not dominate use in block '${blocks[bi].name}'")
                            }
                        }
                    }
                }
            }
        }
    }

    private static func IntersectDom(idom: Array<Int64>, a0: Int64, b0: Int64): Int64 {
        var a = a0
        var b = b0
        while (a != b) {
            while (a < b) { a = idom[a] }
            while (b < a) { b = idom[b] }
        }
        return a
    }
}

public func VerifyTextModule(mod: LLModule): LLVMModuleVerifyResult {
    return LLTextVerifier().VerifyModule(mod)
}

public func VerifyTextFunction(fn: LLGlobal): LLVMModuleVerifyResult {
    return LLTextVerifier().VerifyFunction(fn)
}

internal func VerifyTextModuleByHandle(handle: UIntNative): LLVMModuleVerifyResult {
    if (handle == 0) {
        return LLVMModuleVerifyResult(false, message: "cannot verify null LLVM module")
    }
    match (LLHandles.Get(handle).flatMap({ obj => obj as LLModule })) {
        case Some(mod) => return VerifyTextModule(mod)
        case None => return LLVMModuleVerifyResult(false, message: "invalid or stale LLVM module handle")
    }
}

internal func VerifyTextFunctionByHandle(handle: UIntNative): LLVMModuleVerifyResult {
    if (handle == 0) {
        return LLVMModuleVerifyResult(false, message: "cannot verify null LLVM function")
    }
    match (LLHandles.Get(handle).flatMap({ obj => obj as LLGlobal })) {
        case Some(funcVal) => return VerifyTextFunction(funcVal)
        case None => return LLVMModuleVerifyResult(false, message: "value is not a valid LLVM function")
    }
}

internal func DispatchTextVerifyFailure(action: Int32, message: String): Unit {
    match (action) {
        case 0 => throw IllegalStateException("LLVM verification failed: " + message)
        case 1 => eprintln(message)
        case _ => ()
    }
}
