package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{ArchType, OptimizationLevel}
import cjcj::utils.{CJC_ASSERT, CJC_ASSERT_WITH_MSG}

private let LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public func EmitCallLikeExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let expected = chirExpr.Operand(0).AsFunction().map({ fn => fn.GetGenericTypeParams().size }) ?? 0
    CJC_ASSERT_WITH_MSG(Int64(chirExpr.TypesSpan(0).len) == expected,
        "Incorrect ApplyExpr from CHIR, type arguments are missing.")
    irBuilder.EmitLocation(chirExpr)
    if (let Some(result) <- TryEmitKnownSizeOfCall(irBuilder, chirExpr)) { return result }
    if (let Some(result) <- TryEmitStringComparison(irBuilder, chirExpr)) { return result }
    if (let Some(result) <- TryEmitMathBitIntrinsic(irBuilder, chirExpr)) { return result }
    return GenerateApply(irBuilder, chirExpr.Operand(0), chirExpr.GetArgs(), thisType: chirExpr.GetThisType(),
        instTypeArgs: chirExpr.GetInstantiatedTypeArgs())
}

private enum MathBitIntrinsicKind {
    | LeadingZeros
    | TrailingZeros
    | CountOnes
    | CountOne
    | Reverse
    | Rotate
}

private func ExpectedMathBitType(kind: TypeKind, allowSigned!: Bool): Option<(String, UInt32)> {
    match (kind) {
        case TypeKind.TYPE_UINT8 => Some(("h", 8u32))
        case TypeKind.TYPE_UINT16 => Some(("t", 16u32))
        case TypeKind.TYPE_UINT32 => Some(("j", 32u32))
        case TypeKind.TYPE_UINT64 => Some(("m", 64u32))
        case TypeKind.TYPE_INT8 => if (allowSigned) { Some(("a", 8u32)) } else { None }
        case TypeKind.TYPE_INT16 => if (allowSigned) { Some(("s", 16u32)) } else { None }
        case TypeKind.TYPE_INT32 => if (allowSigned) { Some(("i", 32u32)) } else { None }
        case TypeKind.TYPE_INT64 => if (allowSigned) { Some(("l", 64u32)) } else { None }
        case _ => None
    }
}

// std.math bit-manipulation functions are pure, total, and non-throwing across
// all 8/16/32/64-bit integer overloads, including signed two's-complement inputs.
private func TryEmitMathBitIntrinsic(ir: IRBuilder2, expr: ArenaExpr): Option<LLVMValueRef> {
    if (!expr.IsApply()) { return None }
    let callee = expr.Operand(0)
    let symbol = callee.GetIdentifierWithoutPrefix()
    if (!symbol.startsWith("_CNbg")) { return None }
    let (op, expectedSrc, prefix) = if (symbol.startsWith("_CNbg12leadingZerosH")) {
        (MathBitIntrinsicKind.LeadingZeros, "leadingZeros", "_CNbg12leadingZerosH")
    } else if (symbol.startsWith("_CNbg13trailingZerosH")) {
        (MathBitIntrinsicKind.TrailingZeros, "trailingZeros", "_CNbg13trailingZerosH")
    } else if (symbol.startsWith("_CNbg9countOnesH")) {
        (MathBitIntrinsicKind.CountOnes, "countOnes", "_CNbg9countOnesH")
    } else if (symbol.startsWith("_CNbg8countOneH")) {
        (MathBitIntrinsicKind.CountOne, "countOne", "_CNbg8countOneH")
    } else if (symbol.startsWith("_CNbg7reverseH")) {
        (MathBitIntrinsicKind.Reverse, "reverse", "_CNbg7reverseH")
    } else if (symbol.startsWith("_CNbg6rotateH")) {
        (MathBitIntrinsicKind.Rotate, "rotate", "_CNbg6rotateH")
    } else {
        return None
    }
    let target = callee.AsFunction() ?? return None
    if (target.GetPackageName() != "std.math" || target.IsMemberFunc() || target.IsInExtend() ||
        target.IsConstructor() || target.IsCFunc() || target.IsCFFIWrapper() || target.IsLambda() ||
        target.TestAttr(Attribute.STATIC) || target.TestAttr(Attribute.FOREIGN) ||
        !target.GetGenericTypeParams().isEmpty() || !expr.GetInstantiatedTypeArgs().isEmpty()) {
        return None
    }
    let srcName = target.GetSrcCodeIdentifier()
    if (!srcName.isEmpty() && srcName != expectedSrc) { return None }
    let funcTy = (callee.GetType() ?? return None).AsFuncType() ?? return None
    if (funcTy.IsCFunc() || funcTy.HasVarArg()) { return None }
    let params = funcTy.GetParamTypes()
    let retTy = funcTy.GetReturnType()
    let exprRetTy = expr.ResultType() ?? return None
    if (exprRetTy.GetTypeKind() != retTy.GetTypeKind()) { return None }
    let args = expr.GetArgs()
    var bits = 0u32
    match (op) {
        case MathBitIntrinsicKind.Rotate =>
            if (args.size != 2 || params.size != 2 || params[1].GetTypeKind() != TypeKind.TYPE_INT8 ||
                retTy.GetTypeKind() != params[0].GetTypeKind()) { return None }
            let (code, width) = ExpectedMathBitType(params[0].GetTypeKind(), allowSigned: true) ?? return None
            if (symbol != prefix + code + "a") { return None }
            if (args[0].GetType().map({ ty => ty.GetTypeKind() }) != Some(params[0].GetTypeKind()) ||
                args[1].GetType().map({ ty => ty.GetTypeKind() }) != Some(TypeKind.TYPE_INT8)) { return None }
            bits = width
        case MathBitIntrinsicKind.Reverse =>
            if (args.size != 1 || params.size != 1 || retTy.GetTypeKind() != params[0].GetTypeKind()) { return None }
            let (code, width) = ExpectedMathBitType(params[0].GetTypeKind(), allowSigned: false) ?? return None
            if (symbol != prefix + code ||
                args[0].GetType().map({ ty => ty.GetTypeKind() }) != Some(params[0].GetTypeKind())) { return None }
            bits = width
        case MathBitIntrinsicKind.LeadingZeros | MathBitIntrinsicKind.TrailingZeros |
            MathBitIntrinsicKind.CountOnes | MathBitIntrinsicKind.CountOne =>
            let expectedRet = match (op) {
                case MathBitIntrinsicKind.CountOne => TypeKind.TYPE_INT8
                case _ => TypeKind.TYPE_INT64
            }
            if (args.size != 1 || params.size != 1 || retTy.GetTypeKind() != expectedRet) { return None }
            let (code, width) = ExpectedMathBitType(params[0].GetTypeKind(), allowSigned: true) ?? return None
            if (symbol != prefix + code ||
                args[0].GetType().map({ ty => ty.GetTypeKind() }) != Some(params[0].GetTypeKind())) { return None }
            bits = width
    }
    let cgMod = ir.GetCGModule()
    let raw0 = cgMod.GetMappedCGValue(args[0]).GetRawValue()
    let raw0Ty = unsafe { LLVMTypeOf(raw0) }
    if (raw0Ty.isNull() || unsafe { LLVMGetTypeKind(raw0Ty) } != LLVM_INTEGER_TYPE_KIND ||
        unsafe { LLVMGetIntTypeWidth(raw0Ty) } != bits) { return None }
    let valTy = cgMod.GetArenaCGType(params[0]).GetLLVMType()
    let llvmRetTy = cgMod.GetArenaCGType(retTy).GetLLVMType()
    match (op) {
        case MathBitIntrinsicKind.LeadingZeros =>
            let counted = ir.CreateIntrinsicCallNoInvoke("llvm.ctlz", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0, ir.GetFalse()]))
            return Some(if (bits < 64u32) { ir.CreateZExt(counted, llvmRetTy) } else { counted })
        case MathBitIntrinsicKind.TrailingZeros =>
            let counted = ir.CreateIntrinsicCallNoInvoke("llvm.cttz", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0, ir.GetFalse()]))
            return Some(if (bits < 64u32) { ir.CreateZExt(counted, llvmRetTy) } else { counted })
        case MathBitIntrinsicKind.CountOnes =>
            let counted = ir.CreateIntrinsicCallNoInvoke("llvm.ctpop", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0]))
            return Some(if (bits < 64u32) { ir.CreateZExt(counted, llvmRetTy) } else { counted })
        case MathBitIntrinsicKind.CountOne =>
            let counted = ir.CreateIntrinsicCallNoInvoke("llvm.ctpop", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0]))
            return Some(if (bits > 8u32) { ir.CreateTrunc(counted, llvmRetTy) } else { counted })
        case MathBitIntrinsicKind.Reverse =>
            return Some(ir.CreateIntrinsicCallNoInvoke("llvm.bitreverse", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0])))
        case MathBitIntrinsicKind.Rotate =>
            let raw1 = cgMod.GetMappedCGValue(args[1]).GetRawValue()
            let raw1Ty = unsafe { LLVMTypeOf(raw1) }
            if (raw1Ty.isNull() || unsafe { LLVMGetTypeKind(raw1Ty) } != LLVM_INTEGER_TYPE_KIND ||
                unsafe { LLVMGetIntTypeWidth(raw1Ty) } != 8u32) { return None }
            let shift = if (bits > 8u32) { ir.CreateSExt(raw1, valTy) } else { raw1 }
            return Some(ir.CreateIntrinsicCallNoInvoke("llvm.fshl", ArrayList<LLVMTypeRef>([valTy]),
                ArrayList<LLVMValueRef>([raw0, raw0, shift])))
    }
}

private func TryEmitKnownSizeOfCall(ir: IRBuilder2, expr: ArenaExpr): Option<LLVMValueRef> {
    if (expr.Kind() != ExprKind.APPLY && expr.Kind() != ExprKind.TRY_APPLY) { return None }
    if (!expr.GetArgs().isEmpty()) { return None }
    let callee = expr.Operand(0)
    if (callee.GetIdentifierWithoutPrefix() != "_CNat6sizeOfIG_Hv") { return None }
    let target = callee.AsFunction() ?? return None
    if (target.GetPackageName() != "std.core") { return None }
    let typeArgs = expr.GetInstantiatedTypeArgs()
    if (typeArgs.size != 1) { return None }
    let argTy = typeArgs[0]
    let baseTy = DeRef(argTy)
    if (baseTy.IsGeneric()) { return None }
    let cgMod = ir.GetCGModule()
    if (!cgMod.GetArenaCGType(argTy).IsReference() && cgMod.GetArenaCGType(baseTy).GetSize().isNone()) {
        return None
    }
    let retTy = expr.ResultType() ?? return None
    let rawSize = ir.GetSize_Native(argTy)
    return Some(ir.CreateZExtOrTrunc(rawSize, cgMod.GetArenaCGType(retTy).GetLLVMType()))
}

enum StringComparison { Equal | Prefix | Suffix }

private func TryEmitStringComparison(ir: IRBuilder2, expr: ArenaExpr): Option<LLVMValueRef> {
    if (expr.Kind() != ExprKind.APPLY) { return None }
    let callee = expr.Operand(0)
    let name = callee.GetIdentifierWithoutPrefix()
    let comparison = match (name) {
        // CHIR can inline String.== through its length check, leaving the
        // private equalBytes call on the equal-length path.
        case "_CNat6StringeqHRNatY0_E" | "_CNat6String10equalBytesHRNatY0_E" => StringComparison.Equal
        case "_CNat6String10startsWithHRNatY0_E" => StringComparison.Prefix
        case "_CNat6String8endsWithHRNatY0_E" => StringComparison.Suffix
        case _ => return None
    }
    let target = callee.AsFunction() ?? return None
    if (target.GetPackageName() != "std.core") { return None }
    let options = ir.GetCGContext().GetCompileOptions()
    if (options.disableBackendOpt || options.target.arch != ArchType.X86_64 ||
        (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3)) {
        return None
    }
    let args = expr.GetArgs()
    if (args.size != 2) { return None }
    let mod = ir.GetCGModule()
    let addresses = [mod.GetMappedCGValue(args[0]).GetRawValue(), mod.GetMappedCGValue(args[1]).GetRawValue()]
    let first = match (comparison) {
        case StringComparison.Equal => 0i64
        case _ => 1i64
    }
    for (i in first..2) {
        let def = args[i].DefExpr() ?? continue
        if (def.Kind() != ExprKind.CONSTANT) { continue }
        let constant = def.Operand(0)
        let slot = constant.ConstSlot()
        if (slot.kind != UInt8(LiteralKindIndex(LiteralKind.STRING))) { continue }
        let literal = constant.state.reader.Types().ReadString(UInt32(slot.bits))
        if (literal.size > 8) { continue }
        let raw = addresses[1 - i]
        if (ir.GetPointerAddressSpace(raw) != Some(0u32) || !ir.IsPlainLocalReferenceAddress(raw)) { continue }
        return Some(ir.EmitShortStringComparison(raw, literal.toArray(), comparison))
    }
    if (name != "_CNat6StringeqHRNatY0_E") { return None }
    if (addresses.any({ addr =>
        ir.GetPointerAddressSpace(addr) != Some(0u32) || !ir.IsPlainLocalReferenceAddress(addr)
    })) {
        return None
    }
    return Some(ir.EmitStringViewEquality(addresses[0], addresses[1], {
        => GenerateApply(ir, callee, args, thisType: expr.GetThisType(),
            instTypeArgs: expr.GetInstantiatedTypeArgs())
    }))
}

public func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, thisType: None)
}

private func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands,
    thisType!: Option<ArenaTypeRef>, instTypeArgs!: ArrayList<ArenaTypeRef> = ArrayList<ArenaTypeRef>()): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: None, isMethodType: false, isStaticMethodType: false,
        thisType: thisType, instTypeArgs: instTypeArgs)
}

public func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<ArenaTypeRef>,
    isMethodType!: Bool, isStaticMethodType!: Bool): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: callType, isMethodType: isMethodType,
        isStaticMethodType: isStaticMethodType, thisType: None)
}

public func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<ArenaTypeRef>,
    isMethodType!: Bool, isStaticMethodType!: Bool, instTypeArgs!: ArrayList<ArenaTypeRef>): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: callType, isMethodType: isMethodType,
        isStaticMethodType: isStaticMethodType, thisType: None, instTypeArgs: instTypeArgs)
}

private func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<ArenaTypeRef>,
    isMethodType!: Bool, isStaticMethodType!: Bool, thisType!: Option<ArenaTypeRef>,
    instTypeArgs!: ArrayList<ArenaTypeRef> = ArrayList<ArenaTypeRef>()): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let calleeValue = irBuilder.GetCGModule().GetMappedCGValue(callee)
    if (let Some(chirFuncTy) <- (callee.GetType().getOrThrow().AsFuncType())) {
        if (chirFuncTy.IsCFunc()) {
            return HandleApplyCFunc(cgMod, irBuilder, callee, calleeValue, args, chirFuncTy)
        }
    }
    let argValues = ArrayList<CGValue>()
    for (operandIndex in 0..args.size) {
        let arg = args[operandIndex]
        argValues.add(irBuilder.GetCGModule().GetMappedCGValue(arg))
    }
    var thisTypeInfoArg: Option<LLVMValueRef> = None
    if (callee.TestAttr(Attribute.STATIC)) {
        let curCGFunc = irBuilder.GetInsertCGFunction().getOrThrow()
        let curCHIRFunc = (curCGFunc.GetOriginal() as ArenaFunction).getOrThrow()
        let curCHIRFuncParentTy = curCHIRFunc.GetParentCustomTypeOrExtendedType()
        let calleeFunc = callee.AsFunction().getOrThrow()
        let calleeFuncParentTy = calleeFunc.GetParentCustomTypeOrExtendedType()
        let sameParentType = match ((curCHIRFuncParentTy, calleeFuncParentTy)) {
            case (Some(left), Some(right)) => left == right
            case (None, None) => true
            case _ => false
        }
        let curParentIsReference = match (curCHIRFuncParentTy) {
            case Some(parentTy) => parentTy.IsReferenceType()
            case None => false
        }
        let rawCurFunc = curCGFunc.GetRawFunction()
        if (curCHIRFunc.TestAttr(Attribute.STATIC) && sameParentType) {
            thisTypeInfoArg = Some(unsafe { LLVMGetParam(rawCurFunc, LLVMCountParams(rawCurFunc) - 1u32) })
        } else if (sameParentType && curParentIsReference) {
            let thisParamIdx: UInt32 = if (curCGFunc.IsSRet()) { 1u32 } else { 0u32 }
            let thisParam = unsafe { LLVMGetParam(rawCurFunc, thisParamIdx) }
            thisTypeInfoArg = Some(irBuilder.GetTypeInfoFromObject(thisParam))
        } else {
            let typeInfo = irBuilder.CreateTypeInfo(thisType.getOrThrow())
            let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(irBuilder.GetLLVMContext())
            thisTypeInfoArg = Some(irBuilder.CreateBitCast(typeInfo, typeInfoPtrType, name: "call.this.ti"))
        }
        CJC_ASSERT(thisTypeInfoArg.isSome())
    }
    if (let Some(instFuncTy) <- callType) {
        let headered = (calleeValue as CGFunction).map({ fn => fn.signature.HasHeaderedValueReceiver() }) ?? false
        let signature = cgMod.BuildCallSignature(instFuncTy, instantiatedCount: instTypeArgs.size,
            isMethod: isMethodType, isStatic: isStaticMethodType, headeredReceiver: headered)
        let typedCallee = irBuilder.CreateBitCast(calleeValue.GetRawValue(),
            unsafe { LLVMPointerType(signature.LLVMType(), 0u32) }, name: "call.callee")
        return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(signature, typedCallee, argValues,
            None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
    }
    if (let Some(cgFunctionValue) <- (calleeValue as CGFunction)) {
        let cgFuncTy = cgFunctionValue.signature
        var selectedFuncTy = cgFuncTy
        var rawFunction = SelectImportedGenericStructCtorEntry(irBuilder, callee, cgFunctionValue, cgFuncTy)
        var funcPtrType = unsafe { LLVMPointerType(cgFuncTy.LLVMType(), 0u32) }
        if (!callee.TestAttr(Attribute.STATIC) && !argValues.isEmpty() && IsStructOrExtendMethod(callee.AsFunction().getOrThrow())) {
            let firstArgType = unsafe { LLVMTypeOf(argValues[0].GetRawValue()) }
            if (!firstArgType.isNull() && unsafe { LLVMGetTypeKind(firstArgType) } == LLVM_POINTER_TYPE_KIND &&
                unsafe { LLVMGetPointerAddressSpace(firstArgType) } == 1u32 &&
                cgMod.GetCGContext().GetBasePtrOf(argValues[0].GetRawValue()).isNone()) {
                let wrapper = cgFunctionValue.GetWrapperFunction()
                CJC_ASSERT(!wrapper.isNull())
                selectedFuncTy = cgFuncTy.ReceiverWrapper()
                funcPtrType = unsafe { LLVMTypeOf(wrapper) }
                rawFunction = wrapper
            }
        }
        let castedCallee = irBuilder.CreateBitCast(rawFunction, funcPtrType, name: "call.callee")
        return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(selectedFuncTy, castedCallee,
            argValues, None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
    }
    let ty = calleeValue.GetCGType().getOrThrow().GetOriginal()
    let signature = cgMod.BuildCallSignature(ty, instantiatedCount: instTypeArgs.size)
    return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(signature, calleeValue.GetRawValue(), argValues,
        None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
}

private func AddSubWordIntParamAttrsForWrapper(abi: ArenaCGCFunctionType, funcTy: ArenaTypeRef,
    function: LLVMValueRef, call: LLVMValueRef, llvmArgs: ArrayList<LLVMValueRef>, sret: Bool): Unit {
    var index: Int64 = if (sret) { 1 } else { 0 }
    let params = funcTy.GetParamTypes()
    for (paramIndex in 0..params.size) {
        let ty = params[paramIndex]
        let count = abi.GetLoweredParamCount(paramIndex)
        if (count == 0) { continue }
        if (index >= llvmArgs.size) { break }
        let kind = ty.GetTypeKind()
        if (abi.target.NeedsIntegerParamNoUndef(kind)) {
            AddParamAttr(call, UInt32(index), "noundef")
            AddParamAttr(function, UInt32(index + 1), "noundef")
        }
        if (let Some(ext) <- abi.target.NarrowScalarExtAttr(kind)) {
            let loweredTy = unsafe { LLVMTypeOf(llvmArgs[index]) }
            if (unsafe { LLVMGetTypeKind(loweredTy) } == 8 &&
                unsafe { LLVMGetIntTypeWidth(loweredTy) } < 32u32) {
                AddParamAttr(call, UInt32(index), ext)
                AddParamAttr(function, UInt32(index + 1), ext)
            }
        }
        // Aggregate coercion can occupy multiple slots in our full FFI implementation.
        index += count
    }
}

private func AddAttributeForWrapper(cgMod: CGModule, function: LLVMValueRef, callInst: LLVMValueRef, varFuncTy: LLVMTypeRef,
    chirFuncTy: ArenaTypeRef, abi: ArenaCGCFunctionType, sret: Bool): Unit {
    AddLinkageTypeMetadata(function, LLVMLinkage.Internal, false)
    AddFnAttr(function, "noinline")
    if (!cgMod.GetCGContext().GetCompileOptions().freestanding) {
        AddFnAttr(function, CJ2C_ATTR)
    }
    if (sret) {
        AddParamAttr(callInst, 0u32, "noalias")
        let sretType = cgMod.GetArenaCGType(chirFuncTy.GetReturnType()).GetLLVMType()
        AddSRetAttribute(function, sretType)
        AddSRetAttribute(callInst, sretType)
        let align = if (abi.target.windows) {
            max(GetTypeAlignment(cgMod, sretType), GetTypeAlignment(cgMod, chirFuncTy.GetReturnType()))
        } else {
            GetTypeAlignment(cgMod, chirFuncTy.GetReturnType())
        }
        AddAlignAttributeAtIndex(function, 1u32, align)
        AddAlignAttributeAtIndex(callInst, 1u32, align)
    } else if (let Some(ext) <- abi.target.NarrowScalarExtAttr(chirFuncTy.GetReturnType().GetTypeKind())) {
        let funcRetType = unsafe { LLVMGetReturnType(varFuncTy) }
        if (!funcRetType.isNull() && unsafe { LLVMGetTypeKind(funcRetType) } == 8 &&
            unsafe { LLVMGetIntTypeWidth(funcRetType) } < 32u32) {
            AddRetAttr(function, ext)
            AddRetAttr(callInst, ext)
        }
    }
    if (!abi.target.sysV && !abi.target.wasm) { return }
    let chirParamTys = chirFuncTy.GetParamTypes()
    var paramIdx: Int64 = if (sret) { 1 } else { 0 }
    var idx: Int64 = 0
    while (idx < chirParamTys.size) {
        let chirParamTy = chirParamTys[idx]
        let count = abi.GetLoweredParamCount(idx)
        if (count == 0) {
            idx++
            continue
        }
        if (IsCommonStruct(chirParamTy) && abi.IsIndirectParam(idx)) {
            let byValType = cgMod.GetArenaCGType(chirParamTy).GetLLVMType()
            let align = GetTypeAlignment(cgMod, chirParamTy)
            AddByValAttribute(function, UInt32(paramIdx + 1), byValType, align: align)
            AddByValAttribute(callInst, UInt32(paramIdx), byValType, align: align)
        }
        paramIdx += count
        idx++
    }
}

private func GenerateWrapperFuncBody(cgMod: CGModule, irBuilder: IRBuilder2, function: LLVMValueRef, varFuncTy: LLVMTypeRef,
    abi: ArenaCGCFunctionType, chirFuncTy: ArenaTypeRef): Unit {
    let sret = abi.HasIndirectResult()
    let oldBlock = irBuilder.GetInsertBlock()
    try (debugLocGuard = TemporarilySetDebugLocInThisScope(irBuilder, LLVMNullMetadata())) {
        let entry = irBuilder.CreateEntryBasicBlock(function, "entry")
        irBuilder.SetInsertPoint(entry)
        let llvmArgs = ArrayList<LLVMValueRef>()
        if (sret) {
            llvmArgs.add(unsafe { LLVMGetParam(function, 0u32) })
        }
        var idx = if (sret) { 2u32 } else { 1u32 }
        let paramCount = unsafe { LLVMCountParams(function) }
        while (idx < paramCount) {
            llvmArgs.add(unsafe { LLVMGetParam(function, idx) })
            idx++
        }
        let calleeIdx = if (sret) { 1u32 } else { 0u32 }
        let callInst = irBuilder.CreateCall(unsafe { LLVMGetParam(function, calleeIdx) }, varFuncTy, llvmArgs)
        let retTy = unsafe { LLVMGetReturnType(varFuncTy) }
        if (sret || (!retTy.isNull() && unsafe { LLVMGetTypeKind(retTy) } == 0)) {
            let _ = irBuilder.CreateRetVoid()
        } else {
            let _ = irBuilder.CreateRet(callInst)
        }
        AddSubWordIntParamAttrsForWrapper(abi, chirFuncTy, function, callInst, llvmArgs, sret)
        AddAttributeForWrapper(cgMod, function, callInst, varFuncTy, chirFuncTy, abi, sret)
    }
    irBuilder.SetInsertPoint(oldBlock)
}

private func GetIndirectCFuncCallWrapper(cgMod: CGModule, irBuilder: IRBuilder2,
    funcTy: ArenaTypeRef, invocationType: ArenaTypeRef): LLVMValueRef {
    let calleeSig = cgMod.GetCSignature(cgMod.ArenaTypeId(funcTy)).getOrThrow()
    let invokeSig = cgMod.GetCSignature(cgMod.ArenaTypeId(invocationType)).getOrThrow()
    let abi = invokeSig.cABI.getOrThrow()
    let funcType = calleeSig.LLVMType()
    let wrapperParams = ArrayList<LLVMTypeRef>(invokeSig.args)
    wrapperParams.add(unsafe { LLVMPointerType(funcType, 0) }, at: if (abi.HasIndirectResult()) { 1 } else { 0 })
    let wrapperFuncType = ArenaCGType.GetCodeGenFunctionType(cgMod.GetLLVMContext(), invokeSig.result, wrapperParams,
        variadic: false)
    let wrapperName = if (funcTy.HasVarArg()) {
        "wrapper.vararg." + MangleArenaType(funcTy) + "." + MangleArenaType(invocationType)
    } else {
        "wrapper." + MangleArenaType(funcTy)
    }
    let wrapper = cgMod.GetOrInsertFunction(wrapperName, wrapperFuncType)
    if (unsafe { LLVMIsDeclaration(wrapper) } != 0) {
        GenerateWrapperFuncBody(cgMod, irBuilder, wrapper, funcType, abi, invocationType)
    }
    return wrapper
}

private func UpdateCFuncCalleeAndArgs(cgMod: CGModule, irBuilder: IRBuilder2, callee: CGValue,
    args: ArrayList<CGValue>, funcTy: ArenaTypeRef, invocationType: ArenaTypeRef): LLVMValueRef {
    if (unsafe { LLVMIsAFunction(callee.GetRawValue()) }.isNull()) {
        let wrapper = GetIndirectCFuncCallWrapper(cgMod, irBuilder, funcTy, invocationType)
        let cfuncType = cgMod.GetArenaCGType(funcTy)
        let castCallee = irBuilder.CreateBitCast(callee.GetRawValue(), cfuncType.GetLLVMType())
        let insertedValue = cgMod.CreateGhostCFuncArgValue(castCallee, cfuncType)
        let oldArgs = ArrayList<CGValue>()
        for (arg in args) {
            oldArgs.add(arg)
        }
        args.clear()
        args.add(insertedValue)
        for (arg in oldArgs) {
            args.add(arg)
        }
        return wrapper
    }
    return callee.GetRawValue()
}

private func HasAddrSpace(value: LLVMValueRef, addrSpace: UInt32): Bool {
    let llvmType = unsafe { LLVMTypeOf(value) }
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == 12 &&
        unsafe { LLVMGetPointerAddressSpace(llvmType) } == addrSpace
}

private func CreateCFuncCallArgs(cgMod: CGModule, irBuilder: IRBuilder2,
    args: ArrayList<CGValue>, retTy: ArenaTypeRef, isSRet: Bool): ArrayList<LLVMValueRef> {
    let llvmArgs = ArrayList<LLVMValueRef>()
    if (isSRet) {
        llvmArgs.add(irBuilder.CreateEntryAlloca(cgMod.GetArenaCGType(retTy)))
    }
    for (arg in args) {
        let ty = arg.GetCGType().getOrThrow().GetOriginal()
        if (HasAddrSpace(arg.GetRawValue(), 1u32)) {
            llvmArgs.add(irBuilder.CreateAddrSpaceCast(arg.GetRawValue(),
                cgMod.GetArenaCGType(ty).GetLLVMType()))
        } else {
            llvmArgs.add(arg.GetRawValue())
        }
    }
    return llvmArgs
}

private func CopyCalleeDeclAttrsToCallSite(cgMod: CGModule, callee: LLVMValueRef,
    call: LLVMValueRef): Unit {
    let target = cgMod.GetArenaLLVMDeclarations().layouts.cABI
    if (target.sysV || target.wasm) {
        var index = 0u32
        while (index < unsafe { LLVMCountParams(callee) }) {
            if (let Some(byValType) <- GetTypeAttributeValueAtIndex(callee, index + 1u32, "byval")) {
                AddTypeAttributeAtIndex(call, index + 1u32, "byval", byValType)
                let alignment = GetAttributeAtIndex(callee, index + 1u32, "align")
                if (!alignment.isNull()) {
                    unsafe { LLVMAddCallSiteAttribute(call, index + 1u32, alignment) }
                }
            }
            index++
        }
    }
    for (ext in ["signext", "zeroext"]) {
        if (HasAttributeAtIndex(callee, 0u32, ext)) { AddRetAttr(call, ext) }
    }
}

private func AddSubWordIntParamAttrsForDirectCall(target: CTargetABI, calleeType: LLVMTypeRef,
    call: LLVMValueRef, args: ArrayList<CGValue>, llvmArgs: ArrayList<LLVMValueRef>, sret: Bool): Unit {
    let fixedCount = Int64(unsafe { LLVMCountParamTypes(calleeType) })
    CJC_ASSERT(fixedCount <= llvmArgs.size)
    var index: Int64 = if (sret) { 1 } else { 0 }
    for (arg in args) {
        if (index >= fixedCount || index >= llvmArgs.size) { break }
        let ty = arg.GetCGType().getOrThrow().GetOriginal()
        let kind = ty.GetTypeKind()
        if (target.NeedsIntegerParamNoUndef(kind)) {
            AddParamAttr(call, UInt32(index), "noundef")
        }
        if (let Some(ext) <- target.NarrowScalarExtAttr(kind)) {
            let loweredTy = unsafe { LLVMTypeOf(llvmArgs[index]) }
            if (unsafe { LLVMGetTypeKind(loweredTy) } == 8 &&
                unsafe { LLVMGetIntTypeWidth(loweredTy) } < 32u32) {
                AddParamAttr(call, UInt32(index), ext)
            }
        }
        index++
    }
}

private func CreateCFuncCallOrInvoke(cgMod: CGModule, irBuilder: IRBuilder2, callee: LLVMValueRef,
    args: ArrayList<CGValue>, retTy: ArenaTypeRef, isSRet: Bool,
    callFuncType!: Option<LLVMTypeRef> = None,
    variadicAbi!: Option<(ArenaCGCFunctionType, ArenaTypeRef)> = None): LLVMValueRef {
    let llvmArgs = CreateCFuncCallArgs(cgMod, irBuilder, args, retTy, isSRet)
    let declType = unsafe { LLVMGlobalGetValueType(callee) }
    let calleeType = callFuncType ?? declType
    let callRet = irBuilder.CreateCallOrInvoke(callee, calleeType, llvmArgs)
    if (calleeType.toUIntNative() == declType.toUIntNative()) {
        CopyCalleeDeclAttrsToCallSite(cgMod, callee, callRet)
    }
    let target = cgMod.GetArenaLLVMDeclarations().layouts.cABI
    AddSubWordIntParamAttrsForDirectCall(target, calleeType, callRet, args, llvmArgs, isSRet)
    // Variadic memory aggregates have no declaration parameter from which to copy
    // byval and alignment on SysV and Wasm targets. Use the ABI's indirect-param
    // classification so DIRECT/EXPAND coerced pointer structs never receive byval.
    if ((target.sysV || target.wasm) && (let Some((vAbi, vType)) <- variadicAbi)) {
        let fixedCount = Int64(unsafe { LLVMCountParamTypes(calleeType) })
        let chirParamTys = vType.GetParamTypes()
        var paramIdx: Int64 = if (isSRet) { 1 } else { 0 }
        for (idx in 0..chirParamTys.size) {
            let count = vAbi.GetLoweredParamCount(idx)
            if (count == 0) { continue }
            let chirParamTy = chirParamTys[idx]
            if (paramIdx >= fixedCount && IsCommonStruct(chirParamTy) && vAbi.IsIndirectParam(idx)) {
                let byValType = cgMod.GetArenaCGType(chirParamTy).GetLLVMType()
                let align = GetTypeAlignment(cgMod, chirParamTy)
                AddByValAttribute(callRet, UInt32(paramIdx), byValType, align: align)
            }
            paramIdx += count
        }
    }
    if (isSRet) {
        let ret = llvmArgs[0]
        let sretType = cgMod.GetArenaCGType(retTy).GetLLVMType()
        AddParamAttr(callRet, 0u32, "noalias")
        AddSRetAttribute(callRet, sretType)
        let align = if (target.windows) {
            max(GetTypeAlignment(cgMod, sretType), GetTypeAlignment(cgMod, retTy))
        } else {
            GetTypeAlignment(cgMod, retTy)
        }
        AddAlignAttributeAtIndex(callRet, 1u32, align)
        return ret
    }
    return callRet
}

private func HandleVarargTypePromotion(cgMod: CGModule, irBuilder: IRBuilder2, cgArg: CGValue): CGValue {
    let argTy = cgArg.GetCGType().getOrThrow().GetOriginal()
    let chirContext = cgMod.GetCGContext().declarations
    match (argTy.GetTypeKind()) {
        case TypeKind.TYPE_FLOAT32 =>
            let promotedType = cgMod.GetArenaCGType(chirContext.GetFloat64Ty())
            return CGValue(irBuilder.CreateFPExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 =>
            let promotedType = cgMod.GetArenaCGType(chirContext.GetInt32Ty())
            return CGValue(irBuilder.CreateSExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_BOOLEAN =>
            let promotedType = cgMod.GetArenaCGType(chirContext.GetInt32Ty())
            return CGValue(irBuilder.CreateZExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case _ => return cgArg
    }
}

// std.binary declares its byte swaps as runtime functions. They are pure and
// cannot throw, so emit the LLVM intrinsic instead of a call or an invoke.
private func TryEmitByteSwap(cgMod: CGModule, ir: IRBuilder2, callee: ArenaVal, args: ArenaOperands,
    funcTy: ArenaTypeRef): Option<LLVMValueRef> {
    let kind = match (callee.GetIdentifierWithoutPrefix()) {
        case "CJ_Bswap16" => TypeKind.TYPE_UINT16
        case "CJ_Bswap32" => TypeKind.TYPE_UINT32
        case "CJ_Bswap64" => TypeKind.TYPE_UINT64
        case _ => return None
    }
    let target = callee.AsFunction() ?? return None
    if (target.GetPackageName() != "std.binary" || !target.TestAttr(Attribute.FOREIGN)) { return None }
    let params = funcTy.GetParamTypes()
    if (args.size != 1 || params.size != 1 || funcTy.HasVarArg() || params[0].GetTypeKind() != kind ||
        funcTy.GetReturnType().GetTypeKind() != kind) { return None }
    let value = cgMod.GetMappedCGValue(args[0]).GetRawValue()
    let ty = cgMod.GetArenaCGType(params[0]).GetLLVMType()
    return ir.CreateIntrinsicCallNoInvoke("llvm.bswap", ArrayList<LLVMTypeRef>([ty]), ArrayList<LLVMValueRef>([value]))
}

private func HandleApplyCFunc(cgMod: CGModule, irBuilder: IRBuilder2, callee: ArenaVal, calleeValue: CGValue,
    chirArgs: ArenaOperands, funcTy: ArenaTypeRef): LLVMValueRef {
    if (let Some(swapped) <- TryEmitByteSwap(cgMod, irBuilder, callee, chirArgs, funcTy)) { return swapped }
    let processedArgs = ArrayList<CGValue>()
    for (operandIndex in 0..chirArgs.size) {
        let arg = chirArgs[operandIndex]
        if (IsZeroSizedTypeInC(cgMod, arg.state.reader.ReadValue(arg.id).typeId)) { continue }
        let value = cgMod.GetMappedCGValue(arg)
        if (funcTy.HasVarArg() && operandIndex >= funcTy.GetNumOfParams()) {
            processedArgs.add(HandleVarargTypePromotion(cgMod, irBuilder, value))
        } else { processedArgs.add(value) }
    }
    var invocationType = funcTy
    // Variadic aggregates consume target ABI classification, coercion, and
    // caller-copy rules on all targets (SysV, Win64, AArch64, Darwin, Wasm, ARM32).
    if (funcTy.HasVarArg()) {
        let actualTypes = ArrayList<ArenaTypeRef>()
        for (arg in processedArgs) { actualTypes.add(arg.GetCGType().getOrThrow().GetOriginal().StripAllRefs()) }
        invocationType = cgMod.GetCGContext().declarations.GetFuncTy(actualTypes,
            funcTy.GetReturnType(), hasVarLenParam: true, isCFunc: true)
    }
    let abi = cgMod.GetCABI(cgMod.ArenaTypeId(invocationType))
    let handleRet = abi.ProcessInvocation(processedArgs, irBuilder)
    let isDirectCallee = !unsafe { LLVMIsAFunction(calleeValue.GetRawValue()) }.isNull()
    let cfunc = UpdateCFuncCalleeAndArgs(cgMod, irBuilder, calleeValue, processedArgs, funcTy, invocationType)
    let chirRetTy = funcTy.GetReturnType()
    // When two packages in the same module declare the same foreign C symbol with
    // distinct C-ABI-compatible prototypes (e.g. Int64 vs CPointer<T> under --freestanding
    // where CFFI wrappers are omitted), use the call-site C signature rather than the first
    // LLVM declaration's type so LLVMBuildCall2 matches the lowered call arguments.
    let directCallType: Option<LLVMTypeRef> = if (isDirectCallee) {
        cgMod.GetCSignature(cgMod.ArenaTypeId(funcTy)).map({ sig => sig.LLVMType() })
    } else {
        None
    }
    let directVariadicAbi: Option<(ArenaCGCFunctionType, ArenaTypeRef)> = if (isDirectCallee && funcTy.HasVarArg()) {
        Some((abi, invocationType))
    } else {
        None
    }
    let ret = CreateCFuncCallOrInvoke(cgMod, irBuilder, cfunc, processedArgs, chirRetTy, abi.HasIndirectResult(),
        callFuncType: directCallType, variadicAbi: directVariadicAbi)
    if (IsZeroSizedTypeInC(cgMod, cgMod.ArenaTypeId(chirRetTy))) {
        return irBuilder.CreateEntryAlloca(cgMod.GetArenaCGType(chirRetTy), name: callee.GetSrcCodeIdentifier() + ".ret")
    }
    if (!handleRet) {
        return ret
    }
    let sret = irBuilder.CreateEntryAlloca(cgMod.GetArenaCGType(chirRetTy))
    return abi.ProcessCallRet(ret, sret, irBuilder)
}

private func SelectImportedGenericStructCtorEntry(irBuilder: IRBuilder2, callee: ArenaVal, cgFunctionValue: CGFunction,
    cgFuncTy: ArenaCGFunctionSignature): LLVMValueRef {
    let fn = callee.AsFunction() ?? return cgFunctionValue.GetRawFunction()
    if (!fn.TestAttr(Attribute.IMPORTED) || !fn.IsConstructor() || !ImportedGenericStructCtorNeedsWithoutTI(fn)) {
        return cgFunctionValue.GetRawFunction()
    }
    return irBuilder.GetCGModule().GetOrInsertFunction(fn.GetIdentifierWithoutPrefix() + POSTFIX_WITHOUT_TI,
        cgFuncTy.LLVMType())
}

private func ImportedGenericStructCtorNeedsWithoutTI(fn: ArenaFunction): Bool {
    let funcTy = fn.GetFuncType() ?? return false
    let params = funcTy.GetParamTypes()
    if (params.isEmpty() || !params[0].IsRef()) {
        return false
    }
    let thisTy = params[0].StripAllRefs()
    if (!thisTy.IsStruct() || !thisTy.IsGenericRelated()) {
        return false
    }
    if (let Some(customTy) <- (thisTy.AsCustomType())) {
        for (field in customTy.GetCustomTypeDef().GetAllInstanceVars()) {
            if (field.ty.IsGeneric()) {
                return true
            }
        }
    }
    return false
}
