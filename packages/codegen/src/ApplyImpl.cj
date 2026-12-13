package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{ArchType, OptimizationLevel, OSType}
import cjcj::utils.{CJC_ASSERT, CJC_ASSERT_WITH_MSG}

private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public func EmitCallLikeExpression(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    let expected = chirExpr.Operand(0).AsFunction().map({ fn => fn.GetGenericTypeParamsRef().size }) ?? 0
    CJC_ASSERT_WITH_MSG(Int64(chirExpr.TypesSpan(0).len) == expected,
        "Incorrect ApplyExpr from CHIR, type arguments are missing.")
    irBuilder.EmitLocation(chirExpr)
    if (let Some(result) <- TryEmitStringComparison(irBuilder, chirExpr)) { return result }
    return GenerateApply(irBuilder, chirExpr.Operand(0), chirExpr.GetArgs(), thisType: chirExpr.GetThisType(),
        instTypeArgs: chirExpr.GetInstantiatedTypeArgs())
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
    thisType!: Option<Type>, instTypeArgs!: ArrayList<Type> = ArrayList<Type>()): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: None, isMethodType: false, isStaticMethodType: false,
        thisType: thisType, instTypeArgs: instTypeArgs)
}

public func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<FuncType>,
    isMethodType!: Bool, isStaticMethodType!: Bool): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: callType, isMethodType: isMethodType,
        isStaticMethodType: isStaticMethodType, thisType: None)
}

public func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<FuncType>,
    isMethodType!: Bool, isStaticMethodType!: Bool, instTypeArgs!: ArrayList<Type>): LLVMValueRef {
    return GenerateApply(irBuilder, callee, args, callType: callType, isMethodType: isMethodType,
        isStaticMethodType: isStaticMethodType, thisType: None, instTypeArgs: instTypeArgs)
}

private func GenerateApply(irBuilder: IRBuilder2, callee: ArenaVal, args: ArenaOperands, callType!: Option<FuncType>,
    isMethodType!: Bool, isStaticMethodType!: Bool, thisType!: Option<Type>,
    instTypeArgs!: ArrayList<Type> = ArrayList<Type>()): LLVMValueRef {
    let cgMod = irBuilder.GetCGModule()
    let calleeValue = irBuilder.GetCGModule().GetMappedCGValue(callee)
    if (let Some(chirFuncTy) <- (callee.GetType().getOrThrow() as FuncType)) {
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
        let curCHIRFunc = (curCGFunc.GetOriginal() as Function).getOrThrow()
        let curCHIRFuncParentTy = curCHIRFunc.GetParentCustomTypeOrExtendedType()
        let calleeFunc = callee.AsFunction().getOrThrow()
        let calleeFuncParentTy = calleeFunc.GetParentCustomTypeOrExtendedType()
        let sameParentType = match ((curCHIRFuncParentTy, calleeFuncParentTy)) {
            case (Some(left), Some(right)) => refEq(left, right)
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
            let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(irBuilder.GetLLVMContext())
            thisTypeInfoArg = Some(irBuilder.CreateBitCast(typeInfo, typeInfoPtrType, name: "call.this.ti"))
        }
        CJC_ASSERT(thisTypeInfoArg.isSome())
    }
    if (let Some(instFuncTy) <- callType) {
        let typeInfo = TypeExtraInfo(0u32, isMethodType, isStaticMethodType, true, instTypeArgs)
        var usesHeaderedReceiverWrapper = false
        if (let Some(fn) <- (calleeValue as CGFunction)) {
            if (let Some(fnType) <- fn.GetCGFunctionType()) {
                usesHeaderedReceiverWrapper = fnType.HasHeaderedValueReceiver()
            }
        }
        let instantiatedType = if (usesHeaderedReceiverWrapper) {
            CGFunctionType(cgMod, cgMod.GetCGContext(), instFuncTy, typeInfo,
                headeredReceiverWrapper: true)
        } else {
            CGType.GetOrCreate(cgMod, instFuncTy, extraInfo: typeInfo)
        }
        if (let Some(instCGFuncTy) <- (instantiatedType as CGFunctionType)) {
            let rawCallee = if (let Some(cgFunctionValue) <- (calleeValue as CGFunction)) {
                cgFunctionValue.GetRawValue()
            } else {
                calleeValue.GetRawValue()
            }
            let typedCallee = irBuilder.CreateBitCast(rawCallee,
                unsafe { LLVMPointerType(instCGFuncTy.GetLLVMFunctionType(), 0u32) },
                name: "call.callee")
            return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(instCGFuncTy, typedCallee, argValues,
                None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
        }
    }
    if (let Some(cgFunctionValue) <- (calleeValue as CGFunction)) {
        if (let Some(cgFuncTy) <- cgFunctionValue.GetCGFunctionType()) {
            var selectedFuncTy = cgFuncTy
            var rawFunction = SelectImportedGenericStructCtorEntry(irBuilder, callee, cgFunctionValue, cgFuncTy)
            var funcPtrType = unsafe { LLVMPointerType(cgFuncTy.GetLLVMFunctionType(), 0u32) }
            if (!callee.TestAttr(Attribute.STATIC) && !argValues.isEmpty() && IsStructOrExtendMethod(callee.AsFunction().getOrThrow())) {
                let firstArgType = unsafe { LLVMTypeOf(argValues[0].GetRawValue()) }
                if (!firstArgType.isNull() && unsafe { LLVMGetTypeKind(firstArgType) } == LLVM_POINTER_TYPE_KIND &&
                    unsafe { LLVMGetPointerAddressSpace(firstArgType) } == 1u32 &&
                    cgMod.GetCGContext().GetBasePtrOf(argValues[0].GetRawValue()).isNone()) {
                    let wrapper = cgFunctionValue.GetWrapperFunction()
                    CJC_ASSERT(!wrapper.isNull())
                    selectedFuncTy = (CGType.GetOrCreateWithNode(cgMod, callee.AsFunction().getOrThrow(),
                        allowBasePtr: true, forWrapper: true) as CGFunctionType).getOrThrow()
                    funcPtrType = unsafe { LLVMTypeOf(wrapper) }
                    rawFunction = wrapper
                }
            }
            let castedCallee = irBuilder.CreateBitCast(rawFunction, funcPtrType, name: "call.callee")
            return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(selectedFuncTy, castedCallee,
                argValues, None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
        }
        let functionType = (CGType.GetOrCreateWithNode(cgMod, callee.AsFunction().getOrThrow()) as CGFunctionType).getOrThrow()
        let typedCallee = irBuilder.CreateBitCast(cgFunctionValue.GetRawFunction(),
            unsafe { LLVMPointerType(functionType.GetLLVMFunctionType(), 0u32) }, name: "call.callee")
        return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(functionType, typedCallee, argValues,
            None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
    }
    if (let Some(calleeType) <- calleeValue.GetCGType()) {
        if (let Some(functionType) <- (calleeType as CGFunctionType)) {
            let selectedType = if (functionType.ReceiverNeedsValueCopy()) {
                functionType.GetReceiverWrapperType()
            } else { functionType }
            return irBuilder.CreateCallOrInvokeWithMethodTypeInfo(selectedType, calleeValue.GetRawValue(), argValues,
                None, instTypeArgs, thisTypeInfoArg: thisTypeInfoArg, name: "call")
        }
    }
    return LLVMNullValue()
}

private func AddSubWordIntParamAttrsForWrapper(cgMod: CGModule, funcTy: FuncType,
    call: LLVMValueRef, llvmArgs: ArrayList<LLVMValueRef>, sret: Bool): Unit {
    var index: Int64 = if (sret) { 1 } else { 0 }
    let params = funcTy.GetParamTypes()
    for (paramIndex in 0..params.size) {
        let ty = params[paramIndex]
        let count = cgMod.GetCGCFFI().GetLoweredParamCount(funcTy, paramIndex)
        if (count == 0) { continue }
        if (index >= llvmArgs.size) { break }
        let loweredTy = unsafe { LLVMTypeOf(llvmArgs[index]) }
        if ((ty.IsBoolean() || ty.IsInteger()) && unsafe { LLVMGetTypeKind(loweredTy) } == 8 &&
            unsafe { LLVMGetIntTypeWidth(loweredTy) } < 32u32) {
            AddParamAttr(call, UInt32(index), "noundef")
            AddParamAttr(call, UInt32(index), if (ty.IsSignedInteger()) { "signext" } else { "zeroext" })
        }
        // Aggregate coercion can occupy multiple slots in our full FFI implementation.
        index += count
    }
}

private func AddAttributeForWrapper(cgMod: CGModule, function: LLVMValueRef, callInst: LLVMValueRef, varFuncTy: LLVMTypeRef,
    chirFuncTy: FuncType, sret: Bool): Unit {
    AddLinkageTypeMetadata(function, LLVMLinkage.Internal, false)
    AddFnAttr(function, "noinline")
    AddFnAttr(function, CJ2C_ATTR)
    if (sret) {
        AddParamAttr(callInst, 0u32, "noalias")
        let sretType = CGType.GetOrCreate(cgMod, chirFuncTy.GetReturnType()).GetLLVMType()
        AddSRetAttribute(function, sretType)
        AddSRetAttribute(callInst, sretType)
        AddAlignAttributeAtIndex(function, 1u32, GetTypeAlignment(cgMod, chirFuncTy.GetReturnType()))
        AddAlignAttributeAtIndex(callInst, 1u32, GetTypeAlignment(cgMod, chirFuncTy.GetReturnType()))
        if (cgMod.GetCGContext().GetCompileOptions().target.os == OSType.WINDOWS) {
            let align = GetTypeAlignment(cgMod, sretType)
            var alignKind: UInt32 = 0u32
            try (attrCString = unsafe { LibC.mallocCString("align") }.asResource()) {
                alignKind = unsafe { LLVMGetEnumAttributeKindForName(attrCString.value, UIntNative(5)) }
            }
            if (alignKind != 0u32) {
                let functionAttrContext = unsafe { LLVMGetTypeContext(LLVMTypeOf(function)) }
                let callAttrContext = unsafe { LLVMGetTypeContext(LLVMTypeOf(callInst)) }
                if (!functionAttrContext.isNull()) {
                    let attr = unsafe { LLVMCreateEnumAttribute(functionAttrContext, alignKind, align) }
                    unsafe { LLVMAddAttributeAtIndex(function, 1u32, attr) }
                }
                if (!callAttrContext.isNull()) {
                    let attr = unsafe { LLVMCreateEnumAttribute(callAttrContext, alignKind, align) }
                    unsafe { LLVMAddCallSiteAttribute(callInst, 1u32, attr) }
                }
            }
        }
    }
    if (cgMod.GetCGContext().GetCompileOptions().target.arch == ArchType.AARCH64) {
        return
    }
    let funcRetType = unsafe { LLVMGetReturnType(varFuncTy) }
    if (!funcRetType.isNull() && unsafe { LLVMGetTypeKind(funcRetType) } == 8 &&
        unsafe { LLVMGetIntTypeWidth(funcRetType) } == 1u32) {
        AddRetAttr(function, "zeroext")
        SetZExtAttrForCFunc(callInst, varFuncTy)
    }
    if (cgMod.GetCGContext().GetCompileOptions().target.os == OSType.WINDOWS) {
        return
    }
    let chirParamTys = chirFuncTy.GetParamTypes()
    var paramIdx: Int64 = if (sret) { 1 } else { 0 }
    var idx: Int64 = 0
    while (idx < chirParamTys.size) {
        let chirParamTy = chirParamTys[idx]
        let count = cgMod.GetCGCFFI().GetLoweredParamCount(chirFuncTy, idx)
        if (count == 0) {
            idx++
            continue
        }
        if (IsCommonStruct(chirParamTy) && cgMod.GetCGCFFI().IsIndirectParam(chirFuncTy, idx)) {
            let byValType = CGType.GetOrCreate(cgMod, chirParamTy).GetLLVMType()
            let align = GetTypeAlignment(cgMod, chirParamTy)
            AddByValAttribute(function, UInt32(paramIdx + 1), byValType, align: align)
            AddByValAttribute(callInst, UInt32(paramIdx), byValType, align: align)
        }
        paramIdx += count
        idx++
    }
}

private func GenerateWrapperFuncBody(cgMod: CGModule, irBuilder: IRBuilder2, function: LLVMValueRef, varFuncTy: LLVMTypeRef,
    sret: Bool, chirFuncTy: FuncType): Unit {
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
        AddSubWordIntParamAttrsForWrapper(cgMod, chirFuncTy, callInst, llvmArgs, sret)
        AddAttributeForWrapper(cgMod, function, callInst, varFuncTy, chirFuncTy, sret)
    }
    irBuilder.SetInsertPoint(oldBlock)
}

private func GetIndirectCFuncCallWrapper(cgMod: CGModule, irBuilder: IRBuilder2,
    funcTy: FuncType): LLVMValueRef {
    let funcType = cgMod.GetCGCFFI().GetCFuncType(funcTy)
    let chirRetTy = funcTy.GetReturnType()
    let isSRet = IsCommonStruct(chirRetTy) && !IsZeroSizedTypeInC(cgMod, chirRetTy) &&
        unsafe { LLVMGetTypeKind(LLVMGetReturnType(funcType)) } == 0
    let wrapperParams = ArrayList<LLVMTypeRef>()
    let paramCount = unsafe { LLVMCountParamTypes(funcType) }
    if (paramCount == 0u32) {
        wrapperParams.add(unsafe { LLVMPointerType(funcType, 0u32) })
    } else {
        try (paramTypes = LibC.malloc<LLVMTypeRef>(count: Int64(paramCount)).asResource()) {
            unsafe { LLVMGetParamTypes(funcType, paramTypes.value) }
            var argIdx: UInt32 = 0u32
            if (isSRet) {
                wrapperParams.add(unsafe { (paramTypes.value + Int64(argIdx)).read() })
                argIdx++
            }
            wrapperParams.add(unsafe { LLVMPointerType(funcType, 0u32) })
            while (argIdx < paramCount) {
                wrapperParams.add(unsafe { (paramTypes.value + Int64(argIdx)).read() })
                argIdx++
            }
        }
    }
    var wrapperFuncType = LLVMNullType()
    if (wrapperParams.isEmpty()) {
        wrapperFuncType = unsafe {
            LLVMFunctionType(unsafe { LLVMGetReturnType(funcType) }, CPointer<LLVMTypeRef>(), 0u32,
                if (funcTy.HasVarArg()) { 1 } else { 0 })
        }
    } else {
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: wrapperParams.size).asResource()) {
            var idx: Int64 = 0
            while (idx < wrapperParams.size) {
                unsafe { (paramPtr.value + idx).write(wrapperParams[idx]) }
                idx++
            }
            wrapperFuncType = unsafe {
                LLVMFunctionType(unsafe { LLVMGetReturnType(funcType) }, paramPtr.value, UInt32(wrapperParams.size),
                    if (funcTy.HasVarArg()) { 1 } else { 0 })
            }
        }
    }
    let wrapper = cgMod.GetOrInsertFunction("wrapper." + MangleType(funcTy), wrapperFuncType)
    if (unsafe { LLVMIsDeclaration(wrapper) } != 0) {
        GenerateWrapperFuncBody(cgMod, irBuilder, wrapper, funcType, isSRet, funcTy)
    }
    return wrapper
}

private func UpdateCFuncCalleeAndArgs(cgMod: CGModule, irBuilder: IRBuilder2, callee: CGValue,
    args: ArrayList<CGValue>, funcTy: FuncType): LLVMValueRef {
    if (unsafe { LLVMIsAFunction(callee.GetRawValue()) }.isNull()) {
        let wrapper = GetIndirectCFuncCallWrapper(cgMod, irBuilder, funcTy)
        let cfuncType = CGType.GetOrCreate(cgMod, funcTy)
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
    args: ArrayList<CGValue>, retTy: Type, isSRet: Bool): ArrayList<LLVMValueRef> {
    let llvmArgs = ArrayList<LLVMValueRef>()
    if (isSRet) {
        llvmArgs.add(irBuilder.CreateEntryAlloca(CGType.GetOrCreate(cgMod, retTy)))
    }
    for (arg in args) {
        let ty = arg.GetCGType().getOrThrow().GetOriginal()
        if (IsZeroSizedTypeInC(cgMod, ty)) { continue }
        if (HasAddrSpace(arg.GetRawValue(), 1u32)) {
            llvmArgs.add(irBuilder.CreateAddrSpaceCast(arg.GetRawValue(),
                CGType.GetOrCreate(cgMod, ty).GetLLVMType()))
        } else {
            llvmArgs.add(arg.GetRawValue())
        }
    }
    return llvmArgs
}

private func CopyCalleeDeclAttrsToCallSite(cgMod: CGModule, callee: LLVMValueRef,
    call: LLVMValueRef): Unit {
    if (cgMod.GetCGContext().GetCompileOptions().target.arch != ArchType.AARCH64) {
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

private func AddSubWordIntParamAttrsForDirectCall(cgMod: CGModule, callee: LLVMValueRef,
    call: LLVMValueRef, args: ArrayList<CGValue>, llvmArgs: ArrayList<LLVMValueRef>, sret: Bool): Unit {
    let fixedCount = Int64(unsafe { LLVMCountParams(callee) })
    CJC_ASSERT(fixedCount <= llvmArgs.size)
    var index: Int64 = if (sret) { 1 } else { 0 }
    for (arg in args) {
        if (index >= fixedCount || index >= llvmArgs.size) { break }
        let ty = arg.GetCGType().getOrThrow().GetOriginal()
        if (IsZeroSizedTypeInC(cgMod, ty)) { continue }
        if (ty.IsBoolean() || ty.IsInteger()) {
            AddParamAttr(call, UInt32(index), "noundef")
            let loweredTy = unsafe { LLVMTypeOf(llvmArgs[index]) }
            if (unsafe { LLVMGetTypeKind(loweredTy) } == 8 &&
                unsafe { LLVMGetIntTypeWidth(loweredTy) } < 32u32) {
                AddParamAttr(call, UInt32(index), if (ty.IsSignedInteger()) { "signext" } else { "zeroext" })
            }
        }
        index++
    }
}

private func CreateCFuncCallOrInvoke(cgMod: CGModule, irBuilder: IRBuilder2, callee: LLVMValueRef,
    args: ArrayList<CGValue>, retTy: Type, isSRet: Bool): LLVMValueRef {
    let llvmArgs = CreateCFuncCallArgs(cgMod, irBuilder, args, retTy, isSRet)
    let calleeType = unsafe { LLVMGlobalGetValueType(callee) }
    let callRet = irBuilder.CreateCallOrInvoke(callee, calleeType, llvmArgs)
    CopyCalleeDeclAttrsToCallSite(cgMod, callee, callRet)
    AddSubWordIntParamAttrsForDirectCall(cgMod, callee, callRet, args, llvmArgs, isSRet)
    // Retain our complete SysV FFI lowering: variadic memory aggregates have no
    // declaration parameter from which to copy byval and alignment.
    if (cgMod.GetCGContext().GetCompileOptions().target.arch == ArchType.X86_64 &&
        cgMod.GetCGContext().GetCompileOptions().target.os != OSType.WINDOWS) {
        let fixedCount = unsafe { LLVMCountParams(callee) }
        var index = if (isSRet) { 1u32 } else { 0u32 }
        for (arg in args) {
            let ty = CGType.GetOrCreate(cgMod, arg.GetCGType().getOrThrow().GetOriginal().StripAllRefs())
            if (IsZeroSizedTypeInC(cgMod, ty.GetOriginal())) { continue }
            if (index >= fixedCount && ty.GetOriginal().IsStruct() &&
                unsafe { LLVMGetTypeKind(LLVMTypeOf(arg.GetRawValue())) } == LLVM_POINTER_TYPE_KIND) {
                AddByValAttribute(callRet, index, ty.GetLLVMType(), align: UInt64(ty.GetAlign().getOrThrow()))
            }
            index++
        }
    }
    if (isSRet) {
        let ret = llvmArgs[0]
        AddParamAttr(callRet, 0u32, "noalias")
        AddSRetAttribute(callRet, CGType.GetOrCreate(cgMod, retTy).GetLLVMType())
        return ret
    }
    return callRet
}

private func HandleVarargTypePromotion(cgMod: CGModule, irBuilder: IRBuilder2, cgArg: CGValue): CGValue {
    let argTy = cgArg.GetCGType().getOrThrow().GetOriginal()
    let chirContext = cgMod.GetCGContext().GetCHIRBuilder().context
    match (argTy.GetTypeKind()) {
        case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 =>
            let promotedType = CGType.GetOrCreate(cgMod, chirContext.GetFloat64Ty())
            return CGValue(irBuilder.CreateFPExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 =>
            let promotedType = CGType.GetOrCreate(cgMod, chirContext.GetInt32Ty())
            return CGValue(irBuilder.CreateSExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_BOOLEAN =>
            let promotedType = CGType.GetOrCreate(cgMod, chirContext.GetInt32Ty())
            return CGValue(irBuilder.CreateZExt(cgArg.GetRawValue(), promotedType.GetLLVMType()), promotedType)
        case _ => return cgArg
    }
}

private func HandleForeignFuncCall(cgMod: CGModule, irBuilder: IRBuilder2, args: ArrayList<CGValue>,
    funcTy: FuncType): ArrayList<CGValue> {
    if (!funcTy.HasVarArg()) {
        return args
    }
    let processedArgs = ArrayList<CGValue>()
    var paramSize: Int64 = 0
    for (paramTy in funcTy.GetParamTypes()) {
        if (!IsZeroSizedTypeInC(cgMod, paramTy)) {
            paramSize++
        }
    }
    var argCount: Int64 = 0
    for (arg in args) {
        argCount++
        if (IsZeroSizedTypeInC(cgMod, arg.GetCGType().getOrThrow().GetOriginal())) {
            continue
        }
        if (argCount > paramSize) {
            processedArgs.add(HandleVarargTypePromotion(cgMod, irBuilder, arg))
        } else {
            processedArgs.add(arg)
        }
    }
    return processedArgs
}

private func HandleApplyCFunc(cgMod: CGModule, irBuilder: IRBuilder2, callee: ArenaVal, calleeValue: CGValue,
    chirArgs: ArenaOperands, funcTy: FuncType): LLVMValueRef {
    let args = ArrayList<CGValue>()
    for (operandIndex in 0..chirArgs.size) {
        let arg = chirArgs[operandIndex]
        let argTy = arg.GetType().getOrThrow()
        if (IsZeroSizedTypeInC(cgMod, argTy)) {
            continue
        }
        args.add(cgMod.GetMappedCGValue(arg))
    }
    let processedArgs = HandleForeignFuncCall(cgMod, irBuilder, args, funcTy)
    let cffi = cgMod.GetCGCFFI()
    var invocationType = funcTy
    // SysV variadic aggregates consume the same register budget as fixed
    // arguments. Classify the promoted actual types, including sret, together.
    let target = cgMod.GetCGContext().GetCompileOptions().target
    if (funcTy.HasVarArg() && (target.os == OSType.LINUX || target.os == OSType.DARWIN) && target.arch == ArchType.X86_64) {
        let actualTypes = ArrayList<Type>()
        for (arg in processedArgs) { actualTypes.add(arg.GetCGType().getOrThrow().GetOriginal().StripAllRefs()) }
        invocationType = cgMod.GetCGContext().GetCHIRBuilder().context.GetFuncTy(actualTypes,
            funcTy.GetReturnType(), hasVarLenParam: true, isCFunc: true)
        let _ = cffi.GetCFuncType(invocationType)
    }
    let handleRet = cffi.ProcessInvocation(invocationType, processedArgs, irBuilder)
    let cfunc = UpdateCFuncCalleeAndArgs(cgMod, irBuilder, calleeValue, processedArgs, funcTy)
    let chirRetTy = funcTy.GetReturnType()
    let isSRet = !handleRet && chirRetTy.IsStruct() && !IsZeroSizedTypeInC(cgMod, chirRetTy)
    let ret = CreateCFuncCallOrInvoke(cgMod, irBuilder, cfunc, processedArgs, chirRetTy, isSRet)
    if (IsZeroSizedTypeInC(cgMod, chirRetTy)) {
        return irBuilder.CreateEntryAlloca(CGType.GetOrCreate(cgMod, chirRetTy), name: callee.GetSrcCodeIdentifier() + ".ret")
    }
    if (!handleRet) {
        return ret
    }
    let sret = irBuilder.CreateEntryAlloca(CGType.GetOrCreate(cgMod, chirRetTy))
    return cffi.ProcessCallRet(chirRetTy, ret, sret, irBuilder)
}

private func SelectImportedGenericStructCtorEntry(irBuilder: IRBuilder2, callee: ArenaVal, cgFunctionValue: CGFunction,
    cgFuncTy: CGFunctionType): LLVMValueRef {
    let fn = callee.AsFunction() ?? return cgFunctionValue.GetRawFunction()
    if (!fn.TestAttr(Attribute.IMPORTED) || !fn.IsConstructor() || !ImportedGenericStructCtorNeedsWithoutTI(fn)) {
        return cgFunctionValue.GetRawFunction()
    }
    return irBuilder.GetCGModule().GetOrInsertFunction(fn.GetIdentifierWithoutPrefix() + POSTFIX_WITHOUT_TI,
        cgFuncTy.GetLLVMFunctionType())
}

private func ImportedGenericStructCtorNeedsWithoutTI(fn: Function): Bool {
    let funcTy = fn.GetFuncType() ?? return false
    let params = funcTy.GetParamTypes()
    if (params.isEmpty() || !params[0].IsRef()) {
        return false
    }
    let thisTy = params[0].StripAllRefs()
    if (!thisTy.IsStruct() || !thisTy.IsGenericRelated()) {
        return false
    }
    if (let Some(customTy) <- (thisTy as CustomType)) {
        for (field in customTy.GetCustomTypeDef().GetAllInstanceVars()) {
            if (field.ty.IsGeneric()) {
                return true
            }
        }
    }
    return false
}
