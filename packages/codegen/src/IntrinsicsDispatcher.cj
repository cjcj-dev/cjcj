package cjcj::codegen

import cjcj::chir.*
import cjcj::option.OSType
import std.collection.*
import cjcj::utils.CJC_ASSERT

private let IS_SUBTYPE_INTRINSIC_NAME: String = "llvm.cj.is.subtype"
private let LLVM_POINTER_TYPE_KIND_FOR_INTRINSICS: Int32 = 12

public func GenerateIntrinsic(irBuilder: IRBuilder2, chirExpr: ArenaExpr): LLVMValueRef {
    return GenerateIntrinsic(irBuilder, chirExpr.GetIntrinsicKind(), chirExpr.GetArgs(),
        chirExpr.GetInstantiatedTypeArgs(), chirExpr.ResultType(),
        (chirExpr.Annotation(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND) ?? 1) != 0,
        Some(chirExpr.TopLevelFunc()))
}

private func IsExactNonFinalizableReceiver(receiver: ArenaVal): Bool {
    if (let Some(classType) <- (receiver.GetType().getOrThrow().StripAllRefs().AsClassType())) {
        let classDef = classType.GetClassDef()
        if (!classDef.CanBeInherited()) {
            return classDef.GetFinalizer().isNone()
        }
    }
    if (let Some(local) <- receiver.AsLocalVar()) {
        if (let Some(expression) <- local.DefExpr()) {
            if (let Some(allocation) <- expression.AsAllocation()) {
                if (let Some(classType) <- (allocation.TypeArg(0).AsClassType())) {
                    return classType.GetClassDef().GetFinalizer().isNone()
                }
            }
            if (expression.Kind() == ExprKind.CLASS_STATIC_CAST) {
                return IsExactNonFinalizableReceiver(expression.Operand(0))
            }
        }
    }
    return false
}

private func GenerateIntrinsic(irBuilder: IRBuilder2, kind: IntrinsicKind, args: ArenaOperands,
    typeArgs: ArrayList<ArenaTypeRef>, resultType: Option<ArenaTypeRef>, needArrayBoundCheck: Bool,
    topLevelFunc: Option<ArenaFunction>): LLVMValueRef {
    if (IsOverflowIntrinsic(kind)) {
        return GenerateOverflowIntrinsic(irBuilder, kind, args, resultType)
    }
    if (kind == IntrinsicKind.PREINITIALIZE) {
        return GeneratePreInitializeIntrinsics(irBuilder)
    }
    if (kind == IntrinsicKind.REGISTER_FINALIZER) {
        let receiver = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
        if (IsExactNonFinalizableReceiver(args[0])) {
            return receiver
        }
        return irBuilder.CallRegisterFinalizer(receiver)
    }
    if (kind == IntrinsicKind.CG_UNSAFE_BEGIN || kind == IntrinsicKind.CG_UNSAFE_END) {
        return UnitOrNull(irBuilder, resultType)
    }
    if (kind == IntrinsicKind.BEGIN_CATCH) {
        let exceptionValue = irBuilder.GetCGModule().GetMappedCGValue(args[0])
        return irBuilder.CallPostThrowExceptionIntrinsic(exceptionValue.GetRawValue())
    }
    if (kind == IntrinsicKind.FUNC_REFEQ) {
        return GenerateFuncRefEq(irBuilder, args)
    }
    if (kind == IntrinsicKind.OBJECT_REFEQ || kind == IntrinsicKind.RAW_ARRAY_REFEQ) {
        if (args.size >= 2) {
            let lhs = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            let rhs = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
            return irBuilder.CreateICmp(LLVMIntPredicate.EQ, lhs, rhs, name: "refeq")
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.OBJECT_ZERO_VALUE) {
        return irBuilder.CallIntrinsicForUninitialized(resultType.getOrThrow())
    }
    if (kind == IntrinsicKind.SIZE_OF) {
        if (!typeArgs.isEmpty()) {
            return irBuilder.GetSize_Native(typeArgs[0])
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.ALIGN_OF) {
        if (!typeArgs.isEmpty()) {
            let cgRetTy = irBuilder.GetCGModule().GetArenaCGType(resultType.getOrThrow())
            return irBuilder.GetAlign(typeArgs[0], cgRetTy.GetLLVMType())
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.GET_TYPE_FOR_TYPE_PARAMETER) {
        if (!typeArgs.isEmpty()) {
            return irBuilder.GetTypeForTypeParameter(irBuilder.CreateTypeInfo(typeArgs[0]))
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.IS_SUBTYPE_TYPES) {
        if (typeArgs.size >= 2) {
            return GenerateIsSubtypeTypes(irBuilder, typeArgs[0], typeArgs[1])
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.CPOINTER_INIT0) {
        if (let Some(resultTy) <- resultType) {
            return unsafe { LLVMConstNull(irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType()) }
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.CPOINTER_INIT1 || kind == IntrinsicKind.CSTRING_INIT ||
        kind == IntrinsicKind.CSTRING_CONVERT_CSTR_TO_PTR) {
        if (!args.isEmpty()) {
            let rawArg = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            if (let Some(resultTy) <- resultType) {
                let resultLLVMType = irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType()
                return CastPointerLikeIfNeeded(irBuilder, rawArg, resultLLVMType)
            }
            return rawArg
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.CPOINTER_GET_POINTER_ADDRESS) {
        if (!args.isEmpty()) {
            let pointerValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            if (let Some(resultTy) <- resultType) {
                return irBuilder.CreatePtrToInt(pointerValue,
                    irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType(), name: "ptr.addr")
            }
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.CPOINTER_ADD) {
        return CPointerAdd(irBuilder, args, resultType)
    }
    if (kind == IntrinsicKind.CPOINTER_READ) {
        return CPointerRead(irBuilder, args, typeArgs, resultType)
    }
    if (kind == IntrinsicKind.CPOINTER_WRITE) {
        return CPointerWrite(irBuilder, args, typeArgs)
    }
    if (kind == IntrinsicKind.PTR_FROM_ADDR) {
        if (!args.isEmpty()) {
            let addrValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            if (let Some(resultTy) <- resultType) {
                let destPtrType = irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType()
                return irBuilder.CreateIntToPtr(addrValue, destPtrType, name: "ptr.from.addr")
            }
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.PTR_READ_ALIGNED) {
        return CPointerReadAligned(irBuilder, args, typeArgs, resultType)
    }
    if (kind == IntrinsicKind.PTR_WRITE_ALIGNED) {
        return CPointerWriteAligned(irBuilder, args, typeArgs)
    }
    if (IsPtrAtomicIntrinsic(kind)) {
        return irBuilder.CallPtrAtomicIntrinsics(kind, args, resultType)
    }
    if (kind == IntrinsicKind.ATOMIC_FENCE || kind == IntrinsicKind.COMPILER_FENCE) {
        let _ = irBuilder.CallFenceIntrinsic(kind, args)
        return UnitOrNull(irBuilder, resultType)
    }
    if (kind == IntrinsicKind.PTR_VOLATILE_READ || kind == IntrinsicKind.PTR_VOLATILE_WRITE) {
        return irBuilder.CallPtrVolatileIntrinsic(kind, args, resultType)
    }
    if (kind == IntrinsicKind.BIT_CAST) {
        if (!args.isEmpty() && resultType.isSome()) {
            let rawArg = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            if (let Some(resultTy) <- resultType) {
                return irBuilder.CreateBitCast(rawArg, irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType())
            }
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.INOUT_PARAM) {
        return GenerateInout(irBuilder, args)
    }
    if (kind == IntrinsicKind.IS_NULL) {
        if (!args.isEmpty()) {
            let rawArg = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            let nullValue = unsafe { LLVMConstNull(LLVMTypeOf(rawArg)) }
            return irBuilder.CreateICmp(LLVMIntPredicate.NE, rawArg, nullValue, name: "is.null")
        }
        return LLVMNullValue()
    }
    if (IsArrayIntrinsic(kind)) {
        return GenerateArraySyscall(irBuilder, kind, args, resultType)
    }
    if (IsVArrayIntrinsic(kind)) {
        return GenerateVarrayIntrinsics(irBuilder, kind, args, resultType, needArrayBoundCheck)
    }
    if (IsVectorIntrinsic(kind)) {
        return GenerateVectorIntrinsics(irBuilder, kind, args)
    }
    if (IsMathIntrinsic(kind)) {
        return irBuilder.CallMathIntrinsics(kind, args)
    }
    if (kind == IntrinsicKind.REFERENCE_INVOKE_FINALIZE || kind == IntrinsicKind.REFERENCE_WAIT_PENDING ||
        kind == IntrinsicKind.REFERENCE_RUNTIME_RUNNING || kind == IntrinsicKind.REFERENCE_NANO_TIME) {
        return irBuilder.CallReferenceRuntime(kind, args)
    }
    if (IsRuntimeIntrinsic(kind)) {
        return irBuilder.CallRuntimeIntrinsics(kind, args, resultType)
    }
    // CodeGen/Base/IntrinsicsDispatcher.h:163-167 IsReflectIntrinsic
    // IntrinsicsDispatcher.cpp:717-737 GenerateReflectIntrinsic
    if (IsReflectIntrinsic(kind)) {
        return GenerateReflectIntrinsic(irBuilder, kind, args, typeArgs, resultType, topLevelFunc)
    }
    if (IsFutureIntrinsic(kind)) {
        return irBuilder.CallRuntimeIntrinsics(kind, args, resultType)
    }
    if (IsSyncIntrinsic(kind)) {
        return irBuilder.CallSyncIntrinsics(kind, args, typeArgs, resultType)
    }
    if (IsStackTraceIntrinsic(kind)) {
        return irBuilder.CallStackTraceIntrinsic(kind, args, resultType)
    }
    if (IsThreadInfoIntrinsic(kind)) {
        return irBuilder.CallThreadInfoIntrinsic(kind, args, resultType)
    }
    if (IsInteropIntrinsic(kind)) {
        return irBuilder.CallInteropIntrinsics(kind, args, resultType)
    }
    if (kind == IntrinsicKind.EXCLUSIVE_SCOPE) {
        return GenerateExclusiveScope(irBuilder, args, resultType)
    }
    throw IllegalStateException("unsupported intrinsic kind: " + IntrinsicKindToString(kind))
}

private func IsArrayIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.ARRAY_BUILT_IN_COPY_TO ||
        kind == IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA ||
        kind == IntrinsicKind.ARRAY_RELEASE_RAW_DATA ||
        kind == IntrinsicKind.ARRAY_GET ||
        kind == IntrinsicKind.ARRAY_SET ||
        kind == IntrinsicKind.ARRAY_GET_UNCHECKED ||
        kind == IntrinsicKind.ARRAY_GET_REF_UNCHECKED ||
        kind == IntrinsicKind.ARRAY_SET_UNCHECKED ||
        kind == IntrinsicKind.ARRAY_SIZE ||
        kind == IntrinsicKind.ARRAY_CLONE ||
        kind == IntrinsicKind.ARRAY_INIT
}

private func IsFutureIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.FUTURE_INIT ||
        kind == IntrinsicKind.FUTURE_IS_COMPLETE ||
        kind == IntrinsicKind.FUTURE_WAIT ||
        kind == IntrinsicKind.FUTURE_NOTIFYALL ||
        kind == IntrinsicKind.IS_THREAD_OBJECT_INITED ||
        kind == IntrinsicKind.GET_THREAD_OBJECT ||
        kind == IntrinsicKind.SET_THREAD_OBJECT
}

private func IsVectorIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.VECTOR_COMPARE_32 || kind == IntrinsicKind.VECTOR_INDEX_BYTE_32
}

private func GenerateVectorIntrinsics(irBuilder: IRBuilder2, kind: IntrinsicKind,
    args: ArenaOperands): LLVMValueRef {
    let parameters = ArrayList<LLVMValueRef>()
    for (operandIndex in 0..args.size) {
        let arg = args[operandIndex]
        parameters.add(irBuilder.GetCGModule().GetMappedCGValue(arg).GetRawValue())
    }
    if (kind == IntrinsicKind.VECTOR_COMPARE_32) {
        return irBuilder.EmitVectorCompare32(parameters[0], parameters[1], parameters[2], parameters[3])
    }
    if (kind == IntrinsicKind.VECTOR_INDEX_BYTE_32) {
        return irBuilder.EmitVectorIndexByte32(parameters[0], parameters[1], parameters[2])
    }
    CJC_ASSERT(false)
    return LLVMNullValue()
}

private func IsPtrAtomicIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.PTR_ATOMIC_LOAD ||
        kind == IntrinsicKind.PTR_ATOMIC_STORE ||
        kind == IntrinsicKind.PTR_ATOMIC_SWAP ||
        kind == IntrinsicKind.PTR_ATOMIC_CAS ||
        kind == IntrinsicKind.PTR_ATOMIC_CAS_VAL ||
        kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK ||
        kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL ||
        kind == IntrinsicKind.PTR_ATOMIC_FETCH_ADD ||
        kind == IntrinsicKind.PTR_ATOMIC_FETCH_SUB ||
        kind == IntrinsicKind.PTR_ATOMIC_FETCH_AND ||
        kind == IntrinsicKind.PTR_ATOMIC_FETCH_OR ||
        kind == IntrinsicKind.PTR_ATOMIC_FETCH_XOR
}

private func IsSyncIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.SLEEP ||
        kind == IntrinsicKind.ATOMIC_LOAD ||
        kind == IntrinsicKind.ATOMIC_STORE ||
        kind == IntrinsicKind.ATOMIC_SWAP ||
        kind == IntrinsicKind.ATOMIC_COMPARE_AND_SWAP ||
        kind == IntrinsicKind.ATOMIC_FETCH_ADD ||
        kind == IntrinsicKind.ATOMIC_FETCH_SUB ||
        kind == IntrinsicKind.ATOMIC_FETCH_AND ||
        kind == IntrinsicKind.ATOMIC_FETCH_OR ||
        kind == IntrinsicKind.ATOMIC_FETCH_XOR ||
        kind == IntrinsicKind.MUTEX_INIT ||
        kind == IntrinsicKind.CJ_MUTEX_LOCK ||
        kind == IntrinsicKind.MUTEX_TRY_LOCK ||
        kind == IntrinsicKind.MUTEX_CHECK_STATUS ||
        kind == IntrinsicKind.MUTEX_UNLOCK ||
        kind == IntrinsicKind.WAITQUEUE_INIT ||
        kind == IntrinsicKind.MONITOR_INIT ||
        kind == IntrinsicKind.MOITIOR_WAIT ||
        kind == IntrinsicKind.MOITIOR_NOTIFY ||
        kind == IntrinsicKind.MOITIOR_NOTIFY_ALL ||
        kind == IntrinsicKind.MULTICONDITION_WAIT ||
        kind == IntrinsicKind.MULTICONDITION_NOTIFY ||
        kind == IntrinsicKind.MULTICONDITION_NOTIFY_ALL
}

private func IsMathIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.ABS ||
        kind == IntrinsicKind.FABS ||
        kind == IntrinsicKind.FLOOR ||
        kind == IntrinsicKind.CEIL ||
        kind == IntrinsicKind.TRUNC ||
        kind == IntrinsicKind.SIN ||
        kind == IntrinsicKind.COS ||
        kind == IntrinsicKind.EXP ||
        kind == IntrinsicKind.EXP2 ||
        kind == IntrinsicKind.LOG ||
        kind == IntrinsicKind.LOG2 ||
        kind == IntrinsicKind.LOG10 ||
        kind == IntrinsicKind.SQRT ||
        kind == IntrinsicKind.ROUND ||
        kind == IntrinsicKind.POW ||
        kind == IntrinsicKind.POWI
}

private func IsStackTraceIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.FILL_IN_STACK_TRACE ||
        kind == IntrinsicKind.DECODE_STACK_TRACE ||
        kind == IntrinsicKind.CANONICALIZE_STRING_BACKING
}

private func IsThreadInfoIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.DUMP_CURRENT_THREAD_INFO ||
        kind == IntrinsicKind.DUMP_ALL_THREADS_INFO
}

private func IsVArrayIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.VARRAY_SET ||
        kind == IntrinsicKind.VARRAY_GET
}

private func IsRuntimeIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.INVOKE_GC ||
        kind == IntrinsicKind.SET_GC_THRESHOLD ||
        kind == IntrinsicKind.DUMP_CJ_HEAP_DATA ||
        kind == IntrinsicKind.GET_GC_COUNT ||
        kind == IntrinsicKind.GET_GC_TIME_US ||
        kind == IntrinsicKind.GET_GC_FREED_SIZE ||
        kind == IntrinsicKind.START_CJ_CPU_PROFILING ||
        kind == IntrinsicKind.STOP_CJ_CPU_PROFILING ||
        kind == IntrinsicKind.BLACK_BOX ||
        kind == IntrinsicKind.GET_MAX_HEAP_SIZE ||
        kind == IntrinsicKind.GET_ALLOCATE_HEAP_SIZE ||
        kind == IntrinsicKind.GET_REAL_HEAP_SIZE ||
        kind == IntrinsicKind.GET_THREAD_NUMBER ||
        kind == IntrinsicKind.GET_BLOCKING_THREAD_NUMBER ||
        kind == IntrinsicKind.GET_NATIVE_THREAD_NUMBER
}

// CodeGen/Base/IntrinsicsDispatcher.cpp:717-737
private func GenerateReflectIntrinsic(irBuilder: IRBuilder2, kind: IntrinsicKind, args: ArenaOperands,
    typeArgs: ArrayList<ArenaTypeRef>, resultType: Option<ArenaTypeRef>, topLevelFunc: Option<ArenaFunction>): LLVMValueRef {
    if (kind == IntrinsicKind.GET_TYPE_BY_MANGLED_NAME) {
        if (typeArgs.isEmpty()) {
            throw IllegalStateException("GET_TYPE_BY_MANGLED_NAME has no instantiated type")
        }
        let instTy = typeArgs[0]
        var arg = LLVMNullValue()
        if (instTy.IsGeneric()) {
            if (let Some(fn) <- topLevelFunc) {
                let moduleHandle = irBuilder.GetCGModule().GetLLVMModule() ??
                    throw IllegalStateException("GET_TYPE_BY_MANGLED_NAME has no LLVM module")
                let name = fn.GetIdentifierWithoutPrefix()
                var llvmFn = LLVMNullValue()
                try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                    llvmFn = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                }
                if (llvmFn.isNull()) {
                    throw IllegalStateException("GET_TYPE_BY_MANGLED_NAME missing LLVM function")
                }
                arg = unsafe { LLVMGetParam(llvmFn, 0u32) }
            } else {
                throw IllegalStateException("GET_TYPE_BY_MANGLED_NAME generic type has no top-level function")
            }
        } else {
            arg = irBuilder.GetCGModule().GetArenaCGType(DeRef(instTy)).GetTypeInfo()
        }
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
        return irBuilder.CreateBitCast(arg, i8PtrTy)
    }
    return irBuilder.CallRuntimeIntrinsics(kind, args, resultType)
}

// CodeGen/Base/IntrinsicsDispatcher.h:163-167
private func IsReflectIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.IS_INTERFACE ||
        kind == IntrinsicKind.IS_CLASS ||
        kind == IntrinsicKind.IS_PRIMITIVE ||
        kind == IntrinsicKind.IS_STRUCT ||
        kind == IntrinsicKind.IS_GENERIC ||
        kind == IntrinsicKind.IS_TUPLE ||
        kind == IntrinsicKind.IS_FUNCTION ||
        kind == IntrinsicKind.IS_ENUM ||
        kind == IntrinsicKind.IS_BOX ||
        kind == IntrinsicKind.GET_OR_CREATE_TYPEINFO_FOR_REFLECT ||
        kind == IntrinsicKind.GET_TYPETEMPLATE ||
        kind == IntrinsicKind.CHECK_METHOD_ACTUAL_ARGS ||
        kind == IntrinsicKind.METHOD_ENTRYPOINT_IS_NULL ||
        kind == IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE ||
        kind == IntrinsicKind.GET_TYPE_FOR_ANY ||
        kind == IntrinsicKind.GET_TYPE_BY_MANGLED_NAME ||
        kind == IntrinsicKind.GET_TYPE_NAME ||
        kind == IntrinsicKind.GET_TYPE_BY_QUALIFIED_NAME ||
        kind == IntrinsicKind.GET_TYPE_QUALIFIED_NAME_LENGTH ||
        kind == IntrinsicKind.GET_TYPE_QUALIFIED_NAME ||
        kind == IntrinsicKind.GET_NUM_OF_INTERFACE ||
        kind == IntrinsicKind.GET_INTERFACE ||
        kind == IntrinsicKind.IS_SUBTYPE ||
        kind == IntrinsicKind.GET_TYPE_INFO_MODIFIER ||
        kind == IntrinsicKind.GET_TYPE_INFO_ANNOTATIONS ||
        kind == IntrinsicKind.GET_OBJ_CLASS ||
        kind == IntrinsicKind.GET_SUPER_TYPE_INFO ||
        kind == IntrinsicKind.GET_TYPE_ARGS ||
        kind == IntrinsicKind.GET_NUM_OF_INSTANCE_METHOD_INFOS ||
        kind == IntrinsicKind.GET_INSTANCE_METHOD_INFO ||
        kind == IntrinsicKind.GET_NUM_OF_STATIC_METHOD_INFOS ||
        kind == IntrinsicKind.GET_STATIC_METHOD_INFO ||
        kind == IntrinsicKind.GET_METHOD_NAME ||
        kind == IntrinsicKind.GET_METHOD_RETURN_TYPE ||
        kind == IntrinsicKind.GET_METHOD_MODIFIER ||
        kind == IntrinsicKind.GET_METHOD_ANNOTATIONS ||
        kind == IntrinsicKind.APPLY_CJ_METHOD ||
        kind == IntrinsicKind.APPLY_CJ_STATIC_METHOD ||
        kind == IntrinsicKind.APPLY_CJ_GENERIC_METHOD ||
        kind == IntrinsicKind.APPLY_CJ_GENERIC_STATIC_METHOD ||
        kind == IntrinsicKind.GET_NUM_OF_ACTUAL_PARAMETERS ||
        kind == IntrinsicKind.GET_NUM_OF_GENERIC_PARAMETERS ||
        kind == IntrinsicKind.GET_ACTUAL_PARAMETER_INFO ||
        kind == IntrinsicKind.GET_GENERIC_PARAMETER_INFO ||
        kind == IntrinsicKind.GET_NUM_OF_INSTANCE_FIELD_INFOS ||
        kind == IntrinsicKind.GET_INSTANCE_FIELD_INFO ||
        kind == IntrinsicKind.GET_NUM_OF_STATIC_FIELD_INFOS ||
        kind == IntrinsicKind.GET_STATIC_FIELD_INFO ||
        kind == IntrinsicKind.GET_STATIC_FIELD_NAME ||
        kind == IntrinsicKind.GET_STATIC_FIELD_TYPE ||
        kind == IntrinsicKind.GET_STATIC_FIELD_ANNOTATIONS ||
        kind == IntrinsicKind.GET_INSTANCE_FIELD_NAME ||
        kind == IntrinsicKind.GET_INSTANCE_FIELD_TYPE ||
        kind == IntrinsicKind.GET_INSTANCE_FIELD_ANNOTATIONS ||
        kind == IntrinsicKind.GET_INSTANCE_FIELD_MODIFIER ||
        kind == IntrinsicKind.GET_STATIC_FIELD_MODIFIER ||
        kind == IntrinsicKind.GET_FIELD_VALUE ||
        kind == IntrinsicKind.SET_FIELD_VALUE ||
        kind == IntrinsicKind.GET_STATIC_FIELD_VALUE ||
        kind == IntrinsicKind.SET_STATIC_FIELD_VALUE ||
        kind == IntrinsicKind.GET_FIELD_DECLARING_TYPE ||
        kind == IntrinsicKind.GET_PARAMETER_INDEX ||
        kind == IntrinsicKind.GET_PARAMETER_NAME ||
        kind == IntrinsicKind.GET_PARAMETER_TYPE ||
        kind == IntrinsicKind.GET_PARAMETER_ANNOTATIONS ||
        kind == IntrinsicKind.GET_RELATED_PACKAGE_INF ||
        kind == IntrinsicKind.GET_PACKAGE_NAME ||
        kind == IntrinsicKind.GET_PACKAGE_NUM_OF_TYPE_INFOS ||
        kind == IntrinsicKind.GET_PACKAGE_TYPE_INFO ||
        kind == IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_METHODS ||
        kind == IntrinsicKind.GET_PACKAGE_GLOBAL_METHOD_INFO ||
        kind == IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_FIELD_INFOS ||
        kind == IntrinsicKind.GET_PACKAGE_GLOBAL_FIELD_INFO ||
        kind == IntrinsicKind.LOAD_PACKAGE ||
        kind == IntrinsicKind.GET_PACKAGE_BY_QUALIFIEDNAME ||
        kind == IntrinsicKind.GET_PACKAGE_VERSION ||
        kind == IntrinsicKind.GET_SUB_PACKAGES ||
        kind == IntrinsicKind.GET_NUM_OF_FIELD_TYPES ||
        kind == IntrinsicKind.GET_FIELD_TYPES ||
        kind == IntrinsicKind.NEW_AND_INIT_OBJECT ||
        kind == IntrinsicKind.GET_ASSOCIATED_VALUES ||
        kind == IntrinsicKind.GET_NUM_OF_FUNCTION_SIGNATURETYPES ||
        kind == IntrinsicKind.GET_FUNCTION_SIGNATURE_TYPES ||
        kind == IntrinsicKind.GET_NUM_OF_ENUM_CONSTRUCTOR_INFOS ||
        kind == IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO ||
        kind == IntrinsicKind.GET_ENUM_CONSTRUCTOR_NAME ||
        kind == IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO_FROM_ANY
}

private func IsInteropIntrinsic(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.CROSS_ACCESS_BARRIER ||
        kind == IntrinsicKind.CREATE_EXPORT_HANDLE ||
        kind == IntrinsicKind.GET_EXPORTED_REF ||
        kind == IntrinsicKind.REMOVE_EXPORTED_REF ||
        kind == IntrinsicKind.GET_JSLAMBDA_ADDR
}

private func GeneratePreInitializeIntrinsics(irBuilder: IRBuilder2): LLVMValueRef {
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
    let args = ArrayList<LLVMValueRef>()
    let module = irBuilder.GetCGModule()
    // Zero starts the JS reactor. Package initializers are already inside it
    // and must use the image registry's reentrant initialization path.
    if (module.GetCGContext().GetCompileOptions().target.os == OSType.JS) {
        let byte = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
        args.add(GetOrInsertCodeGenGlobal(module, "__CJMetadataStart", byte))
    } else { args.add(unsafe { LLVMConstNull(i8PtrType) }) }
    return irBuilder.CreateIntrinsicCall("llvm.cj.pre.initialize.package", ArrayList<LLVMTypeRef>(), args)
}

private func GenerateInout(irBuilder: IRBuilder2, args: ArenaOperands): LLVMValueRef {
    let compileOptions = irBuilder.GetCGModule().GetCGContext().GetCompileOptions()
    if (compileOptions.EnableAsan() || compileOptions.EnableHwAsan()) {
        let function = irBuilder.GetInsertFunction()
        CJC_ASSERT(!function.isNull())
        AddFnAttr(function, "address_sanitize_stack")
    }
    let cgMod = irBuilder.GetCGModule()
    CJC_ASSERT(args.size == 1)
    let argVal = cgMod.GetMappedCGValue(args[0]).GetRawValue()
    let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
    if (!unsafe { LLVMIsALoadInst(argVal) }.isNull()) {
        let addr = unsafe { LLVMGetOperand(argVal, 0u32) }
        return irBuilder.CreatePointerCast(addr, i8PtrTy)
    }
    CJC_ASSERT(unsafe { LLVMGetTypeKind(LLVMTypeOf(argVal)) } == LLVM_POINTER_TYPE_KIND_FOR_INTRINSICS)
    return irBuilder.CreatePointerCast(argVal, i8PtrTy)
}

private func GenerateFuncRefEq(irBuilder: IRBuilder2, args: ArenaOperands): LLVMValueRef {
    let parameters = ArrayList<CGValue>()
    for (operandIndex in 0..args.size) {
        let arg = args[operandIndex]
        parameters.add(irBuilder.GetCGModule().GetMappedCGValue(arg))
    }
    return irBuilder.CallIntrinsicFuncRefEq(parameters)
}

private func GenerateExclusiveScope(irBuilder: IRBuilder2, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (args.size < 2 || resultType.isNone()) {
        return LLVMNullValue()
    }
    let parameters = ArrayList<CGValue>()
    parameters.add(irBuilder.GetCGModule().GetMappedCGValue(args[0]))
    parameters.add(irBuilder.GetCGModule().GetMappedCGValue(args[1]))
    let retTy = resultType.getOrThrow()
    return irBuilder.CallIntrinsicFunction(irBuilder.GetCGModule().GetArenaCGType(retTy).GetLLVMType(),
        PREFIX_OF_BACKEND_SYMS + "ExclusiveScope", parameters, ArrayList<String>())
}

private func GenerateVarrayIntrinsics(irBuilder: IRBuilder2, kind: IntrinsicKind, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>, needArrayBoundCheck: Bool): LLVMValueRef {
    let parameters = ArrayList<CGValue>()
    for (operandIndex in 0..args.size) {
        let arg = args[operandIndex]
        parameters.add(irBuilder.GetCGModule().GetMappedCGValue(arg))
    }
    if (parameters.isEmpty()) {
        return LLVMNullValue()
    }
    let varrPtr = parameters[0]
    if (kind == IntrinsicKind.VARRAY_SET) {
        let indices = ArrayList<LLVMValueRef>()
        var idx: Int64 = 2
        while (idx < parameters.size) {
            indices.add(parameters[idx].GetRawValue())
            idx++
        }
        if (needArrayBoundCheck) {
            irBuilder.CallVArrayIntrinsicIndexCheck(varrPtr, indices)
        }
        let elementPtr = irBuilder.CreateVArrayGEP(varrPtr, indices, name: "varr.idx.set.gep")
        irBuilder.CreateVArrayStore(parameters[1], elementPtr)
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.VARRAY_GET) {
        let indices = ArrayList<LLVMValueRef>()
        var idx: Int64 = 1
        while (idx < parameters.size) {
            indices.add(parameters[idx].GetRawValue())
            idx++
        }
        if (needArrayBoundCheck) {
            irBuilder.CallVArrayIntrinsicIndexCheck(varrPtr, indices)
        }
        let elementPtr = irBuilder.CreateVArrayGEP(varrPtr, indices, name: "varr.idx.get.gep")
        if (let Some(retTy) <- resultType) {
            let retCGType = irBuilder.GetCGModule().GetArenaCGType(retTy)
            return irBuilder.CreateLoad(retCGType.GetLLVMType(), elementPtr)
        }
        return LLVMNullValue()
    }
    throw IllegalStateException("unimplemented varray intrinsic")
}

private func GenerateArraySyscall(irBuilder: IRBuilder2, kind: IntrinsicKind, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (args.isEmpty()) {
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.ARRAY_GET || kind == IntrinsicKind.ARRAY_SET) {
        return GenerateArrayIndex(irBuilder, args, true)
    }
    if (kind == IntrinsicKind.ARRAY_GET_UNCHECKED || kind == IntrinsicKind.ARRAY_SET_UNCHECKED) {
        return GenerateArrayIndex(irBuilder, args, false)
    }
    if (kind == IntrinsicKind.ARRAY_GET_REF_UNCHECKED) {
        return GenerateArrayGetElemRef(irBuilder, args)
    }
    if (kind == IntrinsicKind.ARRAY_BUILT_IN_COPY_TO) {
        return GenerateArrayCopyTo(irBuilder, args, resultType)
    }
    if (kind == IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA) {
        return irBuilder.AcquireRawData(args)
    }
    if (kind == IntrinsicKind.ARRAY_RELEASE_RAW_DATA) {
        return irBuilder.ReleaseRawData(args)
    }
    if (kind == IntrinsicKind.ARRAY_SIZE) {
        let arrayValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
        return irBuilder.CallArrayIntrinsicGetSize(arrayValue)
    }
    if (kind == IntrinsicKind.ARRAY_CLONE) {
        if (let Some(rawArrayTy) <- GetRawArrayTypeFromArrayArg(args[0])) {
            let arrayValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
            return irBuilder.CallArrayIntrinsicCopy(rawArrayTy, arrayValue)
        }
        return LLVMNullValue()
    }
    if (kind == IntrinsicKind.ARRAY_INIT) {
        if (args.size == 3) {
            if (let Some(rawArrayTy) <- GetRawArrayTypeFromArrayArg(args[0])) {
                let arrayValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
                let elementValue = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
                let sizeValue = irBuilder.GetCGModule().GetMappedCGValue(args[2]).GetRawValue()
                let expr = args.expr
                let fresh = ArenaIsFreshArrayFill(expr.state.reader, expr.id, args[0].id, args[2].id)
                irBuilder.CallArrayInit(arrayValue, sizeValue, elementValue, rawArrayTy, fresh: fresh)
                if (let Some(resultTy) <- resultType) {
                    return irBuilder.CreateNullValue(resultTy)
                }
                return LLVMNullValue()
            }
        }
        return LLVMNullValue()
    }
    return LLVMNullValue()
}

private func GenerateArrayIndex(irBuilder: IRBuilder2, args: ArenaOperands, isChecked: Bool): LLVMValueRef {
    if (args.size < 2) {
        return LLVMNullValue()
    }
    if (let Some(rawArrayTy) <- GetRawArrayTypeFromArrayArg(args[0])) {
        let arrayValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
        let indexValue = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
        if (args.size >= 3) {
            let elementValue = irBuilder.GetCGModule().GetMappedCGValue(args[2])
            return irBuilder.CallArrayIntrinsicSet(rawArrayTy, arrayValue, indexValue, elementValue, isChecked)
        }
        return irBuilder.CallArrayIntrinsicGet(rawArrayTy, arrayValue, indexValue, isChecked)
    }
    return LLVMNullValue()
}

private func GenerateArrayGetElemRef(irBuilder: IRBuilder2, args: ArenaOperands): LLVMValueRef {
    if (args.size != 2) {
        return LLVMNullValue()
    }
    // C++ IntrinsicsDispatcher.cpp:174-196 GenerateArrayGetElemRef — size-unknown → mul TI.size
    if (let Some(rawArrayTy) <- GetRawArrayTypeFromArrayArg(args[0])) {
        let cgMod = irBuilder.GetCGModule()
        let arrayValue = cgMod.GetMappedCGValue(args[0]).GetRawValue()
        let indexValue = cgMod.GetMappedCGValue(args[1]).GetRawValue()
        let rawArrayCGType = cgMod.GetArenaCGType(rawArrayTy)
        if (rawArrayCGType.GetSize().isNone()) {
            let elementCHIRType = rawArrayTy.GetElementType()
            let elementCGType = cgMod.GetArenaCGType(elementCHIRType)
            let elementType = elementCGType.GetLLVMType()
            var offset = irBuilder.CreateBinary(ExprKind.MUL, irBuilder.GetSize_64(elementCHIRType), indexValue)
            offset = irBuilder.CreateBinary(ExprKind.ADD, offset,
                irBuilder.GetInt64(Int64(irBuilder.GetPayloadOffset() + RuntimeLayout.ArrayLengthSize)))
            var elePtr = irBuilder.CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) },
                arrayValue, ArrayList<LLVMValueRef>([offset]))
            let arrayAddressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(arrayValue)) }
            elePtr = irBuilder.CreateBitCast(elePtr, unsafe { LLVMPointerType(elementType, arrayAddressSpace) })
            irBuilder.GetCGContext().SetBasePtr(elePtr, arrayValue)
            return elePtr
        }
        return irBuilder.GetArrayElementAddr(rawArrayTy, arrayValue, indexValue, false)
    }
    return LLVMNullValue()
}

private func GenerateArrayCopyTo(irBuilder: IRBuilder2, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (args.size != 5) {
        return LLVMNullValue()
    }
    if (let Some(rawArrayTy) <- GetRawArrayTypeFromArrayArg(args[0])) {
        let srcArray = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
        let dstArray = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
        let srcStart = irBuilder.GetCGModule().GetMappedCGValue(args[2]).GetRawValue()
        let dstStart = irBuilder.GetCGModule().GetMappedCGValue(args[3]).GetRawValue()
        let copyLen = irBuilder.GetCGModule().GetMappedCGValue(args[4]).GetRawValue()
        let _ = irBuilder.CallArrayIntrinsicCopyTo(rawArrayTy, srcArray, dstArray, srcStart, dstStart, copyLen)
        if (let Some(resultTy) <- resultType) {
            return irBuilder.CreateNullValue(resultTy)
        }
        return LLVMNullValue()
    }
    return LLVMNullValue()
}

private func GetRawArrayTypeFromArrayArg(arg: ArenaVal): Option<ArenaTypeRef> {
    if (let Some(argTy) <- arg.GetType()) {
        let typeArgs = argTy.GetTypeArgs()
        if (!typeArgs.isEmpty()) {
            if (let Some(rawArrayTy) <- (typeArgs[0].AsRawArrayType())) {
                return rawArrayTy
            }
        }
        if (let Some(rawArrayTy) <- (argTy.StripAllRefs().AsRawArrayType())) {
            return rawArrayTy
        }
    }
    return None
}

private func CPointerAdd(irBuilder: IRBuilder2, args: ArenaOperands,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (args.size < 2 || resultType.isNone()) {
        return LLVMNullValue()
    }
    let pointerValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
    let offsetValue = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
    if (let Some(resultTy) <- resultType) {
        let ptrAsInt = irBuilder.CreatePtrToInt(pointerValue, unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) },
            name: "ptr.int")
        // IntrinsicsDispatcher.cpp:541-546: generic element sizes come from TypeInfo.
        let typeArgs = resultTy.GetTypeArgs()
        CJC_ASSERT(typeArgs.size == 1)
        let elemSize = irBuilder.GetSize_64(typeArgs[0])
        let int64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
        let offsetI64 = CastIntegerValueToType(irBuilder, offsetValue, int64Ty)
        let byteOffset = irBuilder.CreateBinary(ExprKind.MUL, offsetI64,
            elemSize, name: "ptr.byte.offset")
        let newAddress = irBuilder.CreateBinary(ExprKind.ADD, ptrAsInt, byteOffset, name: "ptr.add")
        return irBuilder.CreateIntToPtr(newAddress, irBuilder.GetCGModule().GetArenaCGType(resultTy).GetLLVMType(),
            name: "ptr.add.cast")
    }
    return LLVMNullValue()
}

private func CastIntegerValueToType(irBuilder: IRBuilder2, value: LLVMValueRef, targetType: LLVMTypeRef): LLVMValueRef {
    let valueType = unsafe { LLVMTypeOf(value) }
    let valueBits = unsafe { LLVMGetIntTypeWidth(valueType) }
    let targetBits = unsafe { LLVMGetIntTypeWidth(targetType) }
    if (valueBits == targetBits) {
        return value
    }
    if (valueBits < targetBits) {
        return irBuilder.CreateSExt(value, targetType, name: "int.ext")
    }
    return irBuilder.CreateTrunc(value, targetType, name: "int.trunc")
}

private func InstrumentPointerOps(irBuilder: IRBuilder2, instFunc: String, ptr: LLVMValueRef,
    typeSize: LLVMValueRef): Unit {
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
    let castVal = irBuilder.CreateBitCast(ptr, i8PtrType)
    let cgMod = irBuilder.GetCGModule()
    irBuilder.CallIntrinsicFunction(unsafe { LLVMVoidTypeInContext(irBuilder.GetLLVMContext().raw) }, instFunc,
        ArrayList<CGValue>([
            cgMod.CreateGhostCFuncArgValue(castVal, ArenaCGType.GetCStringCGType(cgMod)),
            cgMod.CreateGhostCFuncArgValue(typeSize, ArenaCGType.GetInt64CGType(cgMod))
        ]), ArrayList<String>([FAST_NATIVE_ATTR]))
}

private func InsertAsanInstrument(irBuilder: IRBuilder2, typeArgs: ArrayList<ArenaTypeRef>, gep: LLVMValueRef,
    asanFunc: String): Unit {
    let compileOptions = irBuilder.GetCGModule().GetCGContext().GetCompileOptions()
    if (compileOptions.EnableAsan() || compileOptions.EnableHwAsan()) {
        CJC_ASSERT(typeArgs.size == 1)
        let typeSize = irBuilder.GetSize_64(typeArgs[0])
        InstrumentPointerOps(irBuilder, asanFunc, gep, typeSize)
    }
}

private func CPointerRead(irBuilder: IRBuilder2, args: ArenaOperands, typeArgs: ArrayList<ArenaTypeRef>,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    CJC_ASSERT(args.size == 2)
    let resultTy = resultType.getOrThrow()
    let pointerValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
    let indexValue = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
    if (resultTy.IsGeneric()) {
        let typeInfoOfResult = irBuilder.CreateTypeInfo(resultTy)
        let resultTySize = irBuilder.GetLayoutSize_32(resultTy)
        let ret = irBuilder.CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([typeInfoOfResult, resultTySize]), isLocal: resultTy.IsLocalRegion())
        let fixedTypeSize = irBuilder.CreateZExtOrTrunc(resultTySize,
            unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }, name: "ptr.read.size")
        let offset = irBuilder.CreateBinary(ExprKind.MUL, fixedTypeSize, indexValue, name: "ptr.read.offset")
        let indices = ArrayList<LLVMValueRef>([offset])
        let gep = irBuilder.CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) },
            pointerValue, indices, name: "ele.ptr")
        InsertAsanInstrument(irBuilder, typeArgs, gep, "CJ_MCC_AsanRead")
        irBuilder.CallGCWriteGenericPayloadFromSrc(ret, gep, resultTySize, typeInfoOfResult)
        return ret
    }
    let resultCGType = irBuilder.GetCGModule().GetArenaCGType(resultTy)
    let typedPtr = irBuilder.CreateBitCast(pointerValue,
        unsafe { LLVMPointerType(resultCGType.GetLLVMType(), 0u32) }, name: "ptr.read.cast")
    let indices = ArrayList<LLVMValueRef>([indexValue])
    let addr = irBuilder.CreateInBoundsGEP(resultCGType.GetLLVMType(), typedPtr, indices, name: "ptr.read.addr")
    InsertAsanInstrument(irBuilder, typeArgs, addr, "CJ_MCC_AsanRead")
    return irBuilder.CreateLoad(resultCGType.GetLLVMType(), addr, name: "ptr.read")
}

private func CPointerWrite(irBuilder: IRBuilder2, args: ArenaOperands,
    typeArgs: ArrayList<ArenaTypeRef>): LLVMValueRef {
    CJC_ASSERT(args.size == 3)
    let pointerValue = irBuilder.GetCGModule().GetMappedCGValue(args[0]).GetRawValue()
    let indexValue = irBuilder.GetCGModule().GetMappedCGValue(args[1]).GetRawValue()
    let value = irBuilder.GetCGModule().GetMappedCGValue(args[2])
    let valueTy = args[2].GetType().getOrThrow()
    if (valueTy.IsGeneric()) {
        let valueTySize = irBuilder.GetLayoutSize_32(valueTy)
        let fixedTypeSize = irBuilder.CreateZExtOrTrunc(valueTySize,
            unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }, name: "ptr.write.size")
        let offset = irBuilder.CreateBinary(ExprKind.MUL, fixedTypeSize, indexValue, name: "ptr.write.offset")
        let indices = ArrayList<LLVMValueRef>([offset])
        let addr = irBuilder.CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) },
            pointerValue, indices, name: "ele.ptr")
        InsertAsanInstrument(irBuilder, typeArgs, addr, "CJ_MCC_AsanWrite")
        irBuilder.CallGCReadGenericPayload(addr, value.GetRawValue(), valueTySize)
        return LLVMNullValue()
    }
    let rawValue = value.GetRawValue()
    let rawValueType = unsafe { LLVMTypeOf(rawValue) }
    let pointerType = unsafe { LLVMTypeOf(pointerValue) }
    let pointerAddrSpace = unsafe { LLVMGetPointerAddressSpace(pointerType) }
    let valueCGType = value.GetCGType().getOrThrow()
    let isAggregatePtr = valueCGType.IsStructPtrType() || valueCGType.IsVArrayPtrType()
    let elementType = if (isAggregatePtr) { valueCGType.GetPointeeCGType().getOrThrow().GetLLVMType() }
        else { rawValueType }
    let typedPtr = irBuilder.CreateBitCast(pointerValue, unsafe { LLVMPointerType(elementType, pointerAddrSpace) },
        name: "ptr.write.cast")
    let indices = ArrayList<LLVMValueRef>([indexValue])
    let addr = irBuilder.CreateInBoundsGEP(elementType, typedPtr, indices,
        name: "ptr.write.addr")
    InsertAsanInstrument(irBuilder, typeArgs, addr, "CJ_MCC_AsanWrite")
    if (isAggregatePtr) {
        irBuilder.CopyNativeAggregate(elementType, rawValue, addr)
    } else {
        irBuilder.CreateStore(rawValue, addr)
    }
    return LLVMNullValue()
}

private func CPointerReadAligned(irBuilder: IRBuilder2, args: ArenaOperands, typeArgs: ArrayList<ArenaTypeRef>,
    resultType: Option<ArenaTypeRef>): LLVMValueRef {
    CJC_ASSERT(args.size == 1 || args.size == 2)
    let resultTy = resultType.getOrThrow()
    let cgMod = irBuilder.GetCGModule()
    let pointerValue = cgMod.GetMappedCGValue(args[0]).GetRawValue()
    let indexValue = if (args.size == 2) {
        cgMod.GetMappedCGValue(args[1]).GetRawValue()
    } else {
        irBuilder.GetInt64(0)
    }
    if (resultTy.IsGeneric()) {
        return CPointerRead(irBuilder, args, typeArgs, resultType)
    }
    let resultCGType = cgMod.GetArenaCGType(resultTy)
    let elemType = resultCGType.GetLLVMType()
    let typedPtr = irBuilder.CreateBitCast(pointerValue,
        unsafe { LLVMPointerType(elemType, 0u32) }, name: "ptr.aligned.read.cast")
    let addr = irBuilder.CreateInBoundsGEP(elemType, typedPtr, ArrayList<LLVMValueRef>([indexValue]),
        name: "ptr.aligned.read.addr")
    if (!typeArgs.isEmpty()) {
        InsertAsanInstrument(irBuilder, typeArgs, addr, "CJ_MCC_AsanRead")
    }
    let align = irBuilder.NaturalAlignBytes(elemType, cgType: Some(resultCGType))
    let elemKind = unsafe { LLVMGetTypeKind(elemType) }
    if (elemKind == BUILDER_LLVM_STRUCT_TYPE_KIND || elemKind == BUILDER_LLVM_ARRAY_TYPE_KIND) {
        let tempVal = irBuilder.CreateEntryAlloca(resultCGType, name: "ptr.aligned.read.agg")
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw),
                cgMod.GetTypeStoreSize(elemType), 0)
        }
        let _ = unsafe { LLVMBuildMemCpy(irBuilder.builder.raw, tempVal, align, addr, align, size) }
        return tempVal
    }
    var loaded = LLVMNullValue()
    try (nameCString = InstructionName("ptr.aligned.read")) {
        loaded = unsafe { LLVMBuildLoad2(irBuilder.builder.raw, elemType, addr, nameCString.value) }
    }
    unsafe { LLVMSetAlignment(loaded, align) }
    return loaded
}

private func CPointerWriteAligned(irBuilder: IRBuilder2, args: ArenaOperands,
    typeArgs: ArrayList<ArenaTypeRef>): LLVMValueRef {
    CJC_ASSERT(args.size == 2 || args.size == 3)
    let cgMod = irBuilder.GetCGModule()
    let pointerValue = cgMod.GetMappedCGValue(args[0]).GetRawValue()
    let hasIndex = args.size == 3
    let indexValue = if (hasIndex) {
        cgMod.GetMappedCGValue(args[1]).GetRawValue()
    } else {
        irBuilder.GetInt64(0)
    }
    let valArgIdx = if (hasIndex) { 2 } else { 1 }
    let value = cgMod.GetMappedCGValue(args[valArgIdx])
    let valueTy = args[valArgIdx].GetType().getOrThrow()
    if (valueTy.IsGeneric()) {
        return CPointerWrite(irBuilder, args, typeArgs)
    }
    let rawValue = value.GetRawValue()
    let rawValueType = unsafe { LLVMTypeOf(rawValue) }
    let pointerType = unsafe { LLVMTypeOf(pointerValue) }
    let pointerAddrSpace = unsafe { LLVMGetPointerAddressSpace(pointerType) }
    let valueCGType = value.GetCGType().getOrThrow()
    let isAggregatePtr = valueCGType.IsStructPtrType() || valueCGType.IsVArrayPtrType()
    let elemCGType = if (isAggregatePtr) { valueCGType.GetPointeeCGType().getOrThrow() } else { valueCGType }
    let elementType = if (isAggregatePtr) { elemCGType.GetLLVMType() } else { rawValueType }
    let typedPtr = irBuilder.CreateBitCast(pointerValue, unsafe { LLVMPointerType(elementType, pointerAddrSpace) },
        name: "ptr.aligned.write.cast")
    let addr = irBuilder.CreateInBoundsGEP(elementType, typedPtr, ArrayList<LLVMValueRef>([indexValue]),
        name: "ptr.aligned.write.addr")
    if (!typeArgs.isEmpty()) {
        InsertAsanInstrument(irBuilder, typeArgs, addr, "CJ_MCC_AsanWrite")
    }
    let align = irBuilder.NaturalAlignBytes(elementType, cgType: Some(elemCGType))
    if (isAggregatePtr) {
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw),
                cgMod.GetTypeStoreSize(elementType), 0)
        }
        let _ = unsafe { LLVMBuildMemCpy(irBuilder.builder.raw, addr, align, rawValue, align, size) }
    } else {
        let store = unsafe { LLVMBuildStore(irBuilder.builder.raw, rawValue, addr) }
        unsafe { LLVMSetAlignment(store, align) }
    }
    return LLVMNullValue()
}

private func GenerateIsSubtypeTypes(irBuilder: IRBuilder2, leftTy: ArenaTypeRef, rightTy: ArenaTypeRef): LLVMValueRef {
    let args = ArrayList<LLVMValueRef>()
    args.add(CreateTypeInfoAsI8Ptr(irBuilder, leftTy))
    args.add(CreateTypeInfoAsI8Ptr(irBuilder, rightTy))
    return irBuilder.CreateIntrinsicCall(IS_SUBTYPE_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args, name: "is.subtype")
}

private func CreateStaticTypeInfo(irBuilder: IRBuilder2, ty: ArenaTypeRef): LLVMValueRef {
    return irBuilder.GetCGModule().GetArenaCGType(ty.StripAllRefs()).GetTypeInfo()
}

private func CreateTypeInfoAsI8Ptr(irBuilder: IRBuilder2, ty: ArenaTypeRef): LLVMValueRef {
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw), 0u32) }
    return irBuilder.CreateBitCast(CreateStaticTypeInfo(irBuilder, ty), i8PtrType, name: "ti.i8")
}

private func CastPointerLikeIfNeeded(irBuilder: IRBuilder2, value: LLVMValueRef, destType: LLVMTypeRef): LLVMValueRef {
    if (unsafe { LLVMGetTypeKind(LLVMTypeOf(value)) } == 8) {
        return irBuilder.CreateIntToPtr(value, destType)
    }
    return irBuilder.CreatePointerCast(value, destType)
}

private func UnitOrNull(irBuilder: IRBuilder2, resultType: Option<ArenaTypeRef>): LLVMValueRef {
    if (let Some(resultTy) <- resultType) {
        if (resultTy.IsUnit()) {
            return irBuilder.GetCGModule().GenerateUnitTypeValue()
        }
    }
    return LLVMNullValue()
}
