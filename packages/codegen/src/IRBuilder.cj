package cjcj::codegen

import cjcj::chir.*
import std.sync.Mutex
import std.collection.*
import cjcj::option.{ArchType, EnvironmentType, OptimizationLevel, enumIndex}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, IsDebugAssertEnabled, InternalError, StaticCast}

private let CREATE_OVERFLOW_EXCEPTION_FUNC_NAME: String = "rt$CreateOverflowException_msg"
private let CREATE_ARITHMETIC_EXCEPTION_FUNC_NAME: String = "rt$CreateArithmeticException_msg"
private let THROW_EXCEPTION_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "ThrowException"
private let THROW_EXCEPTION_INTRINSIC_NAME: String = "llvm.cj.throw.exception"
private let GET_EXCEPTION_WRAPPER_INTRINSIC_NAME: String = "llvm.cj.get.exception.wrapper"
private let POST_THROW_EXCEPTION_INTRINSIC_NAME: String = "llvm.cj.post.throw.exception"
internal let MALLOC_ARRAY_INTRINSIC_NAME: String = "llvm.cj.malloc.array"
internal let MALLOC_ARRAY_GENERIC_INTRINSIC_NAME: String = "llvm.cj.malloc.array.generic"
private let ARRAY_COPY_REF_INTRINSIC_NAME: String = "llvm.cj.array.copy.ref"
private let ARRAY_COPY_STRUCT_INTRINSIC_NAME: String = "llvm.cj.array.copy.struct"
private let ARRAY_COPY_GENERIC_INTRINSIC_NAME: String = "llvm.cj.array.copy.generic"
private let ALLOCA_GENERIC_INTRINSIC_NAME: String = "llvm.cj.alloca.generic"
private let ASSIGN_GENERIC_INTRINSIC_NAME: String = "llvm.cj.assign.generic"
private let GET_TYPE_INFO_INTRINSIC_NAME: String = "llvm.cj.get.type.info"
private let IS_REFERENCE_INTRINSIC_NAME: String = "llvm.cj.is.reference"
private let GET_FIELD_OFFSET_INTRINSIC_NAME: String = "llvm.cj.get.field.offset"
private let GCREAD_GENERIC_INTRINSIC_NAME: String = "llvm.cj.gcread.generic"
private let GCWRITE_GENERIC_INTRINSIC_NAME: String = "llvm.cj.gcwrite.generic"
private let GCWRITE_GENERIC_PAYLOAD_INTRINSIC_NAME: String = "llvm.cj.gcwrite.generic.payload"
private let GCREAD_GENERIC_PAYLOAD_INTRINSIC_NAME: String = "llvm.cj.gcread.generic.payload"
internal let MALLOC_OBJECT_INTRINSIC_NAME: String = "llvm.cj.malloc.object"
private let localDiagnosticMutex = Mutex()
private let localDiagnosticPosition = Expression(ExprKind.DEBUGEXPR, None)

private let CJ_MEMSET_INTRINSIC_NAME: String = "llvm.cj.memset"
private let GCWRITE_REF_INTRINSIC_NAME: String = "llvm.cj.gcwrite.ref"
private let GCREAD_WEAK_REF_INTRINSIC_NAME: String = "llvm.cj.gcread.weakref"
private let GCREAD_STATIC_REF_INTRINSIC_NAME: String = "llvm.cj.gcread.static.ref"
private let GCWRITE_STATIC_REF_INTRINSIC_NAME: String = "llvm.cj.gcwrite.static.ref"
private let SET_LOCATION_INTRINSIC_NAME: String = "llvm.cj.set.location"
private let PTR_ANNOTATION_INTRINSIC_NAME: String = "llvm.ptr.annotation"
private let PLAIN_SAFE_REPRESENTATION_MARKER: String = "cj.repr.plain_safe.v1"
private let PLAIN_SAFE_REPRESENTATION_GLOBAL: String = ".cj.repr.plain_safe"
private let PLAIN_SAFE_REPRESENTATION_CONTRACT: String = "plain_safe"
private let PLAIN_SAFE_RETURN_CONTRACT: String = "cj.repr.ret"
private let FILL_IN_STACK_TRACE_INTRINSIC_NAME: String = "llvm.cj.fill.in.stack.trace"
private let STRING_DEDUP_CANONICAL_INTRINSIC_NAME: String = "llvm.cj.string.dedup.canonical"
private let NEW_CJ_THREAD_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "NewCJThread"
private let NEW_CJ_THREAD_NO_RETURN_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "NewCJThreadNoReturn"
private let MIN_ANDROID_ARM32_ENUM_ALIGN: UInt32 = 4u32
private let SEQ_CST_AS_INT32: Int64 = 5
private let LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_FUNCTION_TYPE_KIND: Int32 = 9
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_POINTER_TYPE_KIND: Int32 = 12
private let LLVM_VECTOR_TYPE_KIND: Int32 = 13
private let LLVM_SCALABLE_VECTOR_TYPE_KIND: Int32 = 17

// Upstream 1bac07c4 CJNativeIRBuilder.cpp:27-92.
private func IsIgnoredExprBetweenTailCallAndExit(expr: ArenaExpr, retValue: ArenaVal,
    applyResult: ArenaVal): Bool {
    if (expr.Kind() == ExprKind.DEBUGEXPR) {
        return true
    }
    if (expr.Kind() != ExprKind.STORE) {
        return false
    }
    let store = expr
    if (store.Operand(1) != retValue) {
        return false
    }
    let value = store.Operand(0)
    return value == applyResult || value.GetType().getOrThrow().IsUnit()
}

private func IsTailPositionApply(cgMod: CGModule, applyWrapper: ArenaExpr): Bool {
    let callerFunc = applyWrapper.TopLevelFunc()
    let retValue = cgMod.GetCodeGenReturnValue(callerFunc) ?? return false
    let applyExpr = applyWrapper
    let applyResult = applyExpr.Result().getOrThrow()
    var id = applyExpr.Next()
    var seenApplyResultStore = false
    while (id != ARENA_INVALID_ID) {
        let expr = applyExpr.state.ExpressionAt(id)
        if (expr.Kind() == ExprKind.EXIT) { return seenApplyResultStore }
        if (!IsIgnoredExprBetweenTailCallAndExit(expr, retValue, applyResult)) { return false }
        if (expr.Kind() == ExprKind.STORE) { seenApplyResultStore = true }
        id = expr.Next()
    }
    return false
}

private func SignedInt64Bits(value: Int64): UInt64 {
    if (value >= 0) {
        return UInt64(value)
    }
    return 0x8000000000000000u64 + UInt64(value - Int64.Min)
}

private func IsLoadExprForAllocatedGenericRef(chirExpression: ArenaExpr): Bool {
    if (chirExpression.Kind() != ExprKind.LOAD) {
        return false
    }
    let loadExpression = chirExpression
    let location = loadExpression.Operand(0)
    if (!location.IsLocalVar() || !IsGenericRef(location.GetType().getOrThrow())) {
        return false
    }
    let locationExpr = location.AsLocalVar().getOrThrow().DefExpr().getOrThrow()
    let locationExprKind = locationExpr.Kind()
    return locationExprKind == ExprKind.ALLOCATE || locationExprKind == ExprKind.TRY_ALLOCATE
}

private func IntrinsicRuntimeFunctionName(kind: IntrinsicKind): Option<String> {
    return match (kind) {
        case IntrinsicKind.FUTURE_INIT => Some("CJ_MCC_FutureInit")
        case IntrinsicKind.FUTURE_IS_COMPLETE => Some("CJ_MCC_FutureIsComplete")
        case IntrinsicKind.FUTURE_WAIT => Some("CJ_MCC_FutureWait")
        case IntrinsicKind.FUTURE_NOTIFYALL => Some("CJ_MCC_FutureNotifyAll")
        case IntrinsicKind.IS_THREAD_OBJECT_INITED => Some("CJ_MCC_IsThreadObjectInited")
        case IntrinsicKind.GET_THREAD_OBJECT => Some("CJ_MCC_GetCurrentCJThreadObject")
        case IntrinsicKind.SET_THREAD_OBJECT => Some("CJ_MCC_SetCurrentCJThreadObject")
        case IntrinsicKind.MUTEX_INIT => Some("CJ_MCC_MutexInit")
        case IntrinsicKind.CJ_MUTEX_LOCK => Some("CJ_MCC_MutexLock")
        case IntrinsicKind.MUTEX_TRY_LOCK => Some("CJ_MCC_MutexTryLock")
        case IntrinsicKind.MUTEX_CHECK_STATUS => Some("CJ_MCC_MutexCheckStatus")
        case IntrinsicKind.MUTEX_UNLOCK => Some("CJ_MCC_MutexUnlock")
        case IntrinsicKind.WAITQUEUE_INIT => Some("CJ_MCC_WaitQueueInit")
        case IntrinsicKind.MONITOR_INIT => Some("CJ_MCC_WaitQueueForMonitorInit")
        case IntrinsicKind.MOITIOR_WAIT => Some("CJ_MCC_MonitorWait")
        case IntrinsicKind.MOITIOR_NOTIFY => Some("CJ_MCC_MonitorNotify")
        case IntrinsicKind.MOITIOR_NOTIFY_ALL => Some("CJ_MCC_MonitorNotifyAll")
        case IntrinsicKind.MULTICONDITION_WAIT => Some("CJ_MCC_MultiConditionMonitorWait")
        case IntrinsicKind.MULTICONDITION_NOTIFY => Some("CJ_MCC_MultiConditionMonitorNotify")
        case IntrinsicKind.MULTICONDITION_NOTIFY_ALL => Some("CJ_MCC_MultiConditionMonitorNotifyAll")
        case IntrinsicKind.SLEEP => Some("CJ_MRT_Sleep")
        // CodeGen/Utils/CGCommonDef.h reflection map via LLVMReflectionIntrinsics.def
        case IntrinsicKind.IS_INTERFACE => Some("CJ_MCC_IsInterface")
        case IntrinsicKind.IS_CLASS => Some("CJ_MCC_IsClass")
        case IntrinsicKind.IS_PRIMITIVE => Some("CJ_MCC_IsPrimitive")
        case IntrinsicKind.IS_STRUCT => Some("CJ_MCC_IsStruct")
        case IntrinsicKind.IS_GENERIC => Some("CJ_MCC_IsGeneric")
        case IntrinsicKind.IS_TUPLE => Some("CJ_MCC_IsTuple")
        case IntrinsicKind.IS_FUNCTION => Some("CJ_MCC_IsFunction")
        case IntrinsicKind.IS_ENUM => Some("CJ_MCC_IsEnum")
        case IntrinsicKind.IS_BOX => Some("CJ_MCC_IsBox")
        case IntrinsicKind.GET_OR_CREATE_TYPEINFO_FOR_REFLECT => Some("CJ_MCC_GetOrCreateTypeInfoForReflect")
        case IntrinsicKind.GET_TYPETEMPLATE => Some("CJ_MCC_GetTypeTemplate")
        case IntrinsicKind.CHECK_METHOD_ACTUAL_ARGS => Some("CJ_MCC_CheckMethodActualArgs")
        case IntrinsicKind.METHOD_ENTRYPOINT_IS_NULL => Some("CJ_MCC_MethodEntryPointIsNull")
        case IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE => Some("CJ_MCC_IsReflectUnsupportedType")
        case IntrinsicKind.GET_TYPE_FOR_ANY => Some("CJ_MCC_GetTypeForAny")
        case IntrinsicKind.GET_TYPE_BY_MANGLED_NAME => Some("CJ_MCC_GetTypeByMangledName")
        case IntrinsicKind.GET_TYPE_NAME => Some("CJ_MCC_GetTypeName")
        case IntrinsicKind.GET_TYPE_BY_QUALIFIED_NAME => Some("CJ_MCC_getTypeByQualifiedName")
        case IntrinsicKind.GET_TYPE_QUALIFIED_NAME_LENGTH => Some("CJ_MCC_GetQualifiedNameLength")
        case IntrinsicKind.GET_TYPE_QUALIFIED_NAME => Some("CJ_MCC_GetQualifiedName")
        case IntrinsicKind.GET_NUM_OF_INTERFACE => Some("CJ_MCC_GetNumOfInterface")
        case IntrinsicKind.GET_INTERFACE => Some("CJ_MCC_GetInterface")
        case IntrinsicKind.IS_SUBTYPE => Some("CJ_MCC_IsSubType")
        case IntrinsicKind.GET_TYPE_INFO_MODIFIER => Some("CJ_MCC_GetTypeInfoModifier")
        case IntrinsicKind.GET_TYPE_INFO_ANNOTATIONS => Some("CJ_MCC_GetTypeInfoAnnotations")
        case IntrinsicKind.GET_OBJ_CLASS => Some("CJ_MCC_GetObjClass")
        case IntrinsicKind.GET_SUPER_TYPE_INFO => Some("CJ_MCC_GetSuperTypeInfo")
        case IntrinsicKind.GET_TYPE_ARGS => Some("CJ_MCC_GetTypeArgs")
        case IntrinsicKind.GET_NUM_OF_INSTANCE_METHOD_INFOS => Some("CJ_MCC_GetNumOfInstanceMethodInfos")
        case IntrinsicKind.GET_INSTANCE_METHOD_INFO => Some("CJ_MCC_GetInstanceMethodInfo")
        case IntrinsicKind.GET_NUM_OF_STATIC_METHOD_INFOS => Some("CJ_MCC_GetNumOfStaticMethodInfos")
        case IntrinsicKind.GET_STATIC_METHOD_INFO => Some("CJ_MCC_GetStaticMethodInfo")
        case IntrinsicKind.GET_METHOD_NAME => Some("CJ_MCC_GetMethodName")
        case IntrinsicKind.GET_METHOD_RETURN_TYPE => Some("CJ_MCC_GetMethodReturnType")
        case IntrinsicKind.GET_METHOD_MODIFIER => Some("CJ_MCC_GetMethodModifier")
        case IntrinsicKind.GET_METHOD_ANNOTATIONS => Some("CJ_MCC_GetMethodAnnotations")
        case IntrinsicKind.APPLY_CJ_METHOD => Some("CJ_MCC_ApplyCJInstanceMethod")
        case IntrinsicKind.APPLY_CJ_STATIC_METHOD => Some("CJ_MCC_ApplyCJStaticMethod")
        case IntrinsicKind.APPLY_CJ_GENERIC_METHOD => Some("CJ_MCC_ApplyCJGenericInstanceMethod")
        case IntrinsicKind.APPLY_CJ_GENERIC_STATIC_METHOD => Some("CJ_MCC_ApplyCJGenericStaticMethod")
        case IntrinsicKind.GET_NUM_OF_ACTUAL_PARAMETERS => Some("CJ_MCC_GetNumOfActualParameters")
        case IntrinsicKind.GET_NUM_OF_GENERIC_PARAMETERS => Some("CJ_MCC_GetNumOfGenericParameters")
        case IntrinsicKind.GET_ACTUAL_PARAMETER_INFO => Some("CJ_MCC_GetActualParameterInfo")
        case IntrinsicKind.GET_GENERIC_PARAMETER_INFO => Some("CJ_MCC_GetGenericParameterInfo")
        case IntrinsicKind.GET_NUM_OF_INSTANCE_FIELD_INFOS => Some("CJ_MCC_GetNumOfInstanceFieldInfos")
        case IntrinsicKind.GET_INSTANCE_FIELD_INFO => Some("CJ_MCC_GetInstanceFieldInfo")
        case IntrinsicKind.GET_NUM_OF_STATIC_FIELD_INFOS => Some("CJ_MCC_GetNumOfStaticFieldInfos")
        case IntrinsicKind.GET_STATIC_FIELD_INFO => Some("CJ_MCC_GetStaticFieldInfo")
        case IntrinsicKind.GET_STATIC_FIELD_NAME => Some("CJ_MCC_GetStaticFieldName")
        case IntrinsicKind.GET_STATIC_FIELD_TYPE => Some("CJ_MCC_GetStaticFieldType")
        case IntrinsicKind.GET_STATIC_FIELD_ANNOTATIONS => Some("CJ_MCC_GetStaticFieldAnnotations")
        case IntrinsicKind.GET_INSTANCE_FIELD_NAME => Some("CJ_MCC_GetInstanceFieldName")
        case IntrinsicKind.GET_INSTANCE_FIELD_TYPE => Some("CJ_MCC_GetInstanceFieldType")
        case IntrinsicKind.GET_INSTANCE_FIELD_ANNOTATIONS => Some("CJ_MCC_GetInstanceFieldAnnotations")
        case IntrinsicKind.GET_INSTANCE_FIELD_MODIFIER => Some("CJ_MCC_GetInstanceFieldModifier")
        case IntrinsicKind.GET_STATIC_FIELD_MODIFIER => Some("CJ_MCC_GetStaticFieldModifier")
        case IntrinsicKind.GET_FIELD_VALUE => Some("CJ_MCC_GetInstanceFieldValue")
        case IntrinsicKind.SET_FIELD_VALUE => Some("CJ_MCC_SetInstanceFieldValue")
        case IntrinsicKind.GET_STATIC_FIELD_VALUE => Some("CJ_MCC_GetStaticFieldValue")
        case IntrinsicKind.SET_STATIC_FIELD_VALUE => Some("CJ_MCC_SetStaticFieldValue")
        case IntrinsicKind.GET_FIELD_DECLARING_TYPE => Some("CJ_MCC_GetFieldDeclaringType")
        case IntrinsicKind.GET_PARAMETER_INDEX => Some("CJ_MCC_GetParameterIndex")
        case IntrinsicKind.GET_PARAMETER_NAME => Some("CJ_MCC_GetParameterName")
        case IntrinsicKind.GET_PARAMETER_TYPE => Some("CJ_MCC_GetParameterType")
        case IntrinsicKind.GET_PARAMETER_ANNOTATIONS => Some("CJ_MCC_GetParameterAnnotations")
        case IntrinsicKind.GET_RELATED_PACKAGE_INF => Some("CJ_MCC_GetRelatedPackageInfo")
        case IntrinsicKind.GET_PACKAGE_NAME => Some("CJ_MCC_GetPackageName")
        case IntrinsicKind.GET_PACKAGE_NUM_OF_TYPE_INFOS => Some("CJ_MCC_GetPackageNumOfTypeInfos")
        case IntrinsicKind.GET_PACKAGE_TYPE_INFO => Some("CJ_MCC_GetPackageTypeInfo")
        case IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_METHODS => Some("CJ_MCC_GetPackageNumOfGlobalMethodInfos")
        case IntrinsicKind.GET_PACKAGE_GLOBAL_METHOD_INFO => Some("CJ_MCC_GetPackageGlobalMethodInfo")
        case IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_FIELD_INFOS => Some("CJ_MCC_GetPackageNumOfGlobalFieldInfos")
        case IntrinsicKind.GET_PACKAGE_GLOBAL_FIELD_INFO => Some("CJ_MCC_GetPackageGlobalFieldInfo")
        case IntrinsicKind.LOAD_PACKAGE => Some("CJ_MCC_LoadPackage")
        case IntrinsicKind.GET_PACKAGE_BY_QUALIFIEDNAME => Some("CJ_MCC_GetPackageByQualifiedName")
        case IntrinsicKind.GET_PACKAGE_VERSION => Some("CJ_MCC_GetPackageVersion")
        case IntrinsicKind.GET_SUB_PACKAGES => Some("CJ_MCC_GetSubPackages")
        case IntrinsicKind.GET_NUM_OF_FIELD_TYPES => Some("CJ_MCC_GetNumOfFieldTypes")
        case IntrinsicKind.GET_FIELD_TYPES => Some("CJ_MCC_GetFieldTypes")
        case IntrinsicKind.NEW_AND_INIT_OBJECT => Some("CJ_MCC_NewAndInitEnumTupleObject")
        case IntrinsicKind.GET_ASSOCIATED_VALUES => Some("CJ_MCC_GetAssociatedValues")
        case IntrinsicKind.GET_NUM_OF_FUNCTION_SIGNATURETYPES => Some("CJ_MCC_GetNumOfFunctionSignatureTypes")
        case IntrinsicKind.GET_FUNCTION_SIGNATURE_TYPES => Some("CJ_MCC_GetFunctionSignatureTypes")
        case IntrinsicKind.GET_NUM_OF_ENUM_CONSTRUCTOR_INFOS => Some("CJ_MCC_GetNumOfEnumConstructorInfos")
        case IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO => Some("CJ_MCC_GetEnumConstructorInfo")
        case IntrinsicKind.GET_ENUM_CONSTRUCTOR_NAME => Some("CJ_MCC_GetEnumConstructorName")
        case IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO_FROM_ANY => Some("CJ_MCC_GetEnumConstructorInfoFromAny")
        case _ => None
    }
}

private func IntrinsicHasFastNativeAttr(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.FUTURE_INIT ||
        kind == IntrinsicKind.FUTURE_IS_COMPLETE ||
        kind == IntrinsicKind.FUTURE_NOTIFYALL ||
        kind == IntrinsicKind.IS_THREAD_OBJECT_INITED ||
        kind == IntrinsicKind.GET_THREAD_OBJECT ||
        kind == IntrinsicKind.SET_THREAD_OBJECT ||
        kind == IntrinsicKind.MUTEX_INIT ||
        kind == IntrinsicKind.MUTEX_TRY_LOCK ||
        kind == IntrinsicKind.MUTEX_CHECK_STATUS ||
        kind == IntrinsicKind.MUTEX_UNLOCK ||
        kind == IntrinsicKind.WAITQUEUE_INIT ||
        kind == IntrinsicKind.MONITOR_INIT ||
        kind == IntrinsicKind.MOITIOR_NOTIFY ||
        kind == IntrinsicKind.MOITIOR_NOTIFY_ALL ||
        kind == IntrinsicKind.MULTICONDITION_NOTIFY ||
        kind == IntrinsicKind.MULTICONDITION_NOTIFY_ALL
}

private func IntrinsicFunctionAttributes(kind: IntrinsicKind): ArrayList<String> {
    let attributes = ArrayList<String>()
    if (IntrinsicHasFastNativeAttr(kind)) {
        attributes.add(FAST_NATIVE_ATTR)
    }
    return attributes
}

private func IntrinsicLLVMName(kind: IntrinsicKind): Option<String> {
    return match (kind) {
        case IntrinsicKind.GET_MAX_HEAP_SIZE => Some("llvm.cj.get.max.heap.size")
        case IntrinsicKind.GET_ALLOCATE_HEAP_SIZE => Some("llvm.cj.get.allocated.heap.size")
        case IntrinsicKind.GET_REAL_HEAP_SIZE => Some("llvm.cj.get.real.heap.size")
        case IntrinsicKind.GET_THREAD_NUMBER => Some("llvm.cj.get.thread.number")
        case IntrinsicKind.GET_BLOCKING_THREAD_NUMBER => Some("llvm.cj.get.blocking.thread.number")
        case IntrinsicKind.GET_NATIVE_THREAD_NUMBER => Some("llvm.cj.get.native.thread.number")
        case IntrinsicKind.DUMP_CJ_HEAP_DATA => Some("llvm.cj.dump.heap.data")
        case IntrinsicKind.GET_GC_COUNT => Some("llvm.cj.get.gc.count")
        case IntrinsicKind.GET_GC_TIME_US => Some("llvm.cj.get.gc.time.us")
        case IntrinsicKind.GET_GC_FREED_SIZE => Some("llvm.cj.get.gc.freed.size")
        case IntrinsicKind.START_CJ_CPU_PROFILING => Some("llvm.cj.start.cpu.profiling")
        case IntrinsicKind.STOP_CJ_CPU_PROFILING => Some("llvm.cj.stop.cpu.profiling")
        case IntrinsicKind.INVOKE_GC => Some("llvm.cj.invoke.gc")
        case IntrinsicKind.SET_GC_THRESHOLD => Some("llvm.cj.set.gc.threshold")
        case IntrinsicKind.CROSS_ACCESS_BARRIER => Some("llvm.cj.cross.access.barrier")
        case IntrinsicKind.CREATE_EXPORT_HANDLE => Some("llvm.cj.create.export.handle")
        case IntrinsicKind.GET_EXPORTED_REF => Some("llvm.cj.get.exported.ref")
        case IntrinsicKind.REMOVE_EXPORTED_REF => Some("llvm.cj.remove.exported.ref")
        case IntrinsicKind.GET_JSLAMBDA_ADDR => Some("llvm.cj.get.lambda.addr")
        case IntrinsicKind.ABS => Some("llvm.abs")
        case IntrinsicKind.FABS => Some("llvm.fabs")
        case IntrinsicKind.FLOOR => Some("llvm.floor")
        case IntrinsicKind.CEIL => Some("llvm.ceil")
        case IntrinsicKind.TRUNC => Some("llvm.trunc")
        case IntrinsicKind.SIN => Some("llvm.sin")
        case IntrinsicKind.COS => Some("llvm.cos")
        case IntrinsicKind.EXP => Some("llvm.exp")
        case IntrinsicKind.EXP2 => Some("llvm.exp2")
        case IntrinsicKind.LOG => Some("llvm.log")
        case IntrinsicKind.LOG2 => Some("llvm.log2")
        case IntrinsicKind.LOG10 => Some("llvm.log10")
        case IntrinsicKind.SQRT => Some("llvm.sqrt")
        case IntrinsicKind.ROUND => Some("llvm.round")
        case IntrinsicKind.POW => Some("llvm.pow")
        case IntrinsicKind.POWI => Some("llvm.powi")
        case IntrinsicKind.ATOMIC_STORE => Some("llvm.cj.atomic.store")
        case IntrinsicKind.ATOMIC_COMPARE_AND_SWAP => Some("llvm.cj.atomic.compare.swap")
        case IntrinsicKind.ATOMIC_LOAD => Some("llvm.cj.atomic.load")
        case IntrinsicKind.ATOMIC_SWAP => Some("llvm.cj.atomic.swap")
        case IntrinsicKind.BLACK_BOX => Some("llvm.cj.blackhole")
        case _ => None
    }
}

private func IsPlatformDependent(kind: IntrinsicKind): Bool {
    return kind == IntrinsicKind.GET_MAX_HEAP_SIZE ||
        kind == IntrinsicKind.GET_ALLOCATE_HEAP_SIZE ||
        kind == IntrinsicKind.GET_REAL_HEAP_SIZE ||
        kind == IntrinsicKind.GET_THREAD_NUMBER ||
        kind == IntrinsicKind.GET_BLOCKING_THREAD_NUMBER ||
        kind == IntrinsicKind.GET_NATIVE_THREAD_NUMBER ||
        kind == IntrinsicKind.GET_GC_COUNT ||
        kind == IntrinsicKind.GET_GC_FREED_SIZE
}

private func IsReflectIntrinsicFunctionName(name: String): Bool {
    return name == "CJ_MCC_ApplyCJInstanceMethod" ||
        name == "CJ_MCC_ApplyCJStaticMethod" ||
        name == "CJ_MCC_ApplyCJGenericInstanceMethod" ||
        name == "CJ_MCC_ApplyCJGenericStaticMethod" ||
        name == "CJ_MCC_CheckMethodActualArgs" ||
        name == "CJ_MCC_GetOrCreateTypeInfoForReflect" ||
        name == "CJ_MCC_NewAndInitEnumTupleObject"
}

private class ByteArrayInfo {
    public let arrPtr: LLVMValueRef
    public let arrType: LLVMTypeRef
    public let dataSize: LLVMValueRef
    public let index: LLVMValueRef

    public init(arrPtr: LLVMValueRef, arrType: LLVMTypeRef, dataSize: LLVMValueRef, index: LLVMValueRef) {
        this.arrPtr = arrPtr
        this.arrType = arrType
        this.dataSize = dataSize
        this.index = index
    }
}

private func CreateArrayMemSet(irBuilder: IRBuilder2, arrInfo: ByteArrayInfo, value: LLVMValueRef): Unit {
    let valueType = unsafe { LLVMTypeOf(value) }
    let isInputValid = irBuilder.GetCGModule().GetTypeSize(valueType) == 1u64
    CJC_ASSERT(isInputValid)
    let memSetValue = if (unsafe { LLVMGetTypeKind(valueType) } == LLVM_INTEGER_TYPE_KIND &&
        unsafe { LLVMGetIntTypeWidth(valueType) } == 8u32) {
        value
    } else {
        irBuilder.CreateZExt(value, unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) })
    }
    let dataPtr = irBuilder.CreateGEP(arrInfo.arrType, arrInfo.arrPtr, ArrayList<LLVMValueRef>(
        [irBuilder.GetInt32(0), irBuilder.GetInt32(1), arrInfo.index]))
    let _ = irBuilder.CreateMemSet(dataPtr, memSetValue, arrInfo.dataSize, align: 1u32)
}

private func InitByteArrayData(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, arrayType: LLVMTypeRef): Unit {
    let arrayPtr = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(arrPtr),
        unsafe { LLVMPointerType(arrayType, 1u32) })
    let valType = unsafe { LLVMTypeOf(value) }
    let initValue = if (unsafe { LLVMGetTypeKind(valType) } == LLVM_POINTER_TYPE_KIND) {
        let i8Type = unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) }
        let addressSpace = unsafe { LLVMGetPointerAddressSpace(valType) }
        irBuilder.CreateLoad(i8Type, irBuilder.CreateBitCast(value, unsafe { LLVMPointerType(i8Type, addressSpace) }))
    } else {
        value
    }
    if (unsafe { LLVMSelfhostIsConstantInt(arrayLen) } != 0 &&
        unsafe { LLVMConstIntGetZExtValue(arrayLen) } <= 2147483647u64) {
        CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, arrayLen, irBuilder.GetInt64(0)), initValue)
        return
    }

    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("byte.arr.init.start"),
        GenNameForBB("byte.arr.init.body"), GenNameForBB("byte.arr.init.end")]))
    CJC_ASSERT(blocks.size >= 3)
    let whileLoopHeader = blocks[0]
    let whileLoopBody = blocks[1]
    let afterWhileLoop = blocks[2]
    let sizeOf2G = irBuilder.GetInt64(2147483647)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let iterator = irBuilder.CreateEntryAlloca(i64Ty, name: "iterator")
    irBuilder.CreateStore(irBuilder.GetInt64(0), iterator)
    irBuilder.CreateBr(whileLoopHeader)

    irBuilder.SetInsertPoint(whileLoopHeader)
    let iteratorPlus2G = irBuilder.CreateBinary(ExprKind.ADD, irBuilder.CreateLoad(i64Ty, iterator), sizeOf2G)
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, iteratorPlus2G, arrayLen, name: "max.size")
    irBuilder.CreateCondBr(cmpResult, whileLoopBody, afterWhileLoop)

    irBuilder.SetInsertPoint(whileLoopBody)
    let iteratorIndex = irBuilder.CreateLoad(i64Ty, iterator)
    CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, sizeOf2G, iteratorIndex), initValue)
    let newIterator = irBuilder.CreateBinary(ExprKind.ADD, iteratorIndex, sizeOf2G)
    irBuilder.CreateStore(newIterator, iterator)
    irBuilder.CreateBr(whileLoopHeader)

    irBuilder.SetInsertPoint(afterWhileLoop)
    let index = irBuilder.CreateLoad(i64Ty, iterator)
    let residualSize = irBuilder.CreateBinary(ExprKind.SUB, arrayLen, index)
    CreateArrayMemSet(irBuilder, ByteArrayInfo(arrayPtr, arrayType, residualSize, index), initValue)
}

private func InitArrayDataUG(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, _: LLVMTypeRef, arrTy: RawArrayType): Unit {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.init.start"),
        GenNameForBB("arr.init.body"), GenNameForBB("arr.init.end")]))
    CJC_ASSERT(blocks.size >= 3)
    let startBB = blocks[0]
    let bodyBB = blocks[1]
    let endBB = blocks[2]
    let isNotZeroLen = irBuilder.GenerateCallExpectFunction(irBuilder.CreateICmp(LLVMIntPredicate.NE, arrayLen,
        irBuilder.GetInt64(0)), irBuilder.GetTrue())
    irBuilder.CreateCondBr(isNotZeroLen, startBB, endBB)
    irBuilder.SetInsertPoint(startBB)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let iterator = irBuilder.CreateEntryAlloca(i64Ty, name: "iterator")
    irBuilder.CreateStore(irBuilder.GetInt64(0), iterator, isVolatile: true)
    irBuilder.CreateBr(bodyBB)

    irBuilder.SetInsertPoint(bodyBB)
    let index = irBuilder.CreateLoad(i64Ty, iterator)
    var offset = irBuilder.CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>([
        irBuilder.CreateTypeInfo(arrTy), index, irBuilder.GetInt32(8)]))
    offset = irBuilder.CreateBinary(ExprKind.ADD, offset, unsafe {
        LLVMConstInt(LLVMTypeOf(offset), irBuilder.GetPayloadOffset(), 0)
    })
    let fieldType = arrTy.GetElementType()
    var fieldAddr = irBuilder.CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(irBuilder.GetLLVMContext().raw) },
        arrPtr, ArrayList<LLVMValueRef>([offset]))
    let fieldAddrCGType = CGType.GetOrCreate(irBuilder.GetCGModule(),
        CGType.GetRefTypeOf(irBuilder.GetCGContext().GetCHIRBuilder(), fieldType))
    let fieldCGType = CGType.GetOrCreate(irBuilder.GetCGModule(), fieldType)
    if (!fieldType.IsGeneric()) {
        fieldAddr = irBuilder.CreateBitCast(fieldAddr, unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), 1u32) })
    }
    irBuilder.GetCGContext().SetBasePtr(fieldAddr, arrPtr)
    if (irBuilder.IsStaticHeapClassOrRawArrayType(arrTy) &&
        irBuilder.IsProvenManagedHeapBase(arrPtr) &&
        (irBuilder.GetPointerAddressSpace(fieldAddr) ?? 0u32) == 1u32) {
        irBuilder.GetCGContext().MarkProvenHeapSlot(fieldAddr)
    }
    irBuilder.CreateStore(CGValue(value, fieldCGType), CGValue(fieldAddr, fieldAddrCGType))
    let incremented = irBuilder.CreateBinary(ExprKind.ADD, index, irBuilder.GetInt64(1))
    irBuilder.CreateStore(incremented, iterator)
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, incremented, arrayLen, name: "iterator.size.cmp")
    irBuilder.CreateCondBr(cmpResult, bodyBB, endBB)
    irBuilder.SetInsertPoint(endBB)
}

private func InitArrayData(irBuilder: IRBuilder2, arrPtr: LLVMValueRef, arrayLen: LLVMValueRef,
    value: LLVMValueRef, arrayType: LLVMTypeRef, arrTy: RawArrayType, writeKind: ModalWriteKind,
    fresh: Bool): Unit {
    let preheader = irBuilder.GetInsertBlock()
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.init.body"),
        GenNameForBB("arr.init.end")]))
    let bodyBB = blocks[0]
    let endBB = blocks[1]
    irBuilder.CreateBr(bodyBB)
    irBuilder.SetInsertPoint(bodyBB)
    let i64Ty = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let index = irBuilder.CreatePHI(i64Ty, name: "iterator")
    let arrHead = irBuilder.CreateBitCast(irBuilder.GetPayloadFromObject(arrPtr),
        unsafe { LLVMPointerType(arrayType, 1u32) })
    let elemPtr = irBuilder.CreateGEP(arrayType, arrHead, ArrayList<LLVMValueRef>([
        irBuilder.GetInt32(0), irBuilder.GetInt32(1), index]))
    let elemType = unsafe { LLVMGetElementType(LLVMStructGetTypeAtIndex(arrayType, 1u32)) }
    let isOrdinaryWrite = match (writeKind) {
        case ModalWriteKind.ORDINARY => true
        case _ => false
    }
    if (isOrdinaryWrite && irBuilder.IsStaticHeapClassOrRawArrayType(arrTy) &&
        irBuilder.IsProvenManagedHeapBase(arrPtr) &&
        (irBuilder.GetPointerAddressSpace(elemPtr) ?? 0u32) == 1u32) {
        irBuilder.GetCGContext().MarkProvenHeapSlot(elemPtr)
    }
    let elemKind = unsafe { LLVMGetTypeKind(elemType) }
    if (elemKind == LLVM_STRUCT_TYPE_KIND || elemKind == LLVM_ARRAY_TYPE_KIND) {
        if (!fresh || !isOrdinaryWrite || !irBuilder.TryFillFreshArrayElement(elemType, arrPtr, elemPtr, value)) {
            irBuilder.StoreHeapPayload(elemType, arrPtr, elemPtr, value)
        }
    } else if (elemType.toUIntNative() == CGType.GetRefType(irBuilder.GetLLVMContext()).toUIntNative()) {
        irBuilder.CallGCWrite(value, arrPtr, elemPtr, GCWriteStrength.STRONG, writeKind: writeKind)
    } else {
        irBuilder.CreateStore(value, elemPtr)
    }
    let incremented = irBuilder.CreateBinary(ExprKind.ADD, index, irBuilder.GetInt64(1))
    let latch = irBuilder.GetInsertBlock()
    irBuilder.AddIncoming(index, ArrayList<LLVMValueRef>([irBuilder.GetInt64(0), incremented]),
        ArrayList<LLVMBasicBlockRef>([preheader, latch]))
    let cmpResult = irBuilder.CreateICmp(LLVMIntPredicate.SLT, incremented, arrayLen, name: "iterator.size.cmp")
    irBuilder.CreateCondBr(cmpResult, bodyBB, endBB)
    irBuilder.SetInsertPoint(endBB)
}

// Mirrors CodeGen/IRBuilder.h:267-286 IRBuilder2::CodeGenFieldInfo.
public class CodeGenFieldInfo {
    public var className: String
    public var qualifiedName: String
    public var fieldName: String
    public var fieldChirType: Option<Type>
    public var fieldType: Option<CGType>
    public var instance: LLVMValueRef
    public let baseTy: Type

    public init(className: String, qualifiedName: String, fieldName: String, fieldChirType: Option<Type>,
        fieldType: Option<CGType>, instance: LLVMValueRef, baseTy: Type) {
        this.className = className
        this.qualifiedName = qualifiedName
        this.fieldName = fieldName
        this.fieldChirType = fieldChirType
        this.fieldType = fieldType
        this.instance = instance
        this.baseTy = baseTy
    }
}

// Keep the fixed names used by instruction helpers for the process lifetime.
private let instructionNames = CacheInstructionNames()

private func CacheInstructionNames(): HashMap<String, CString> {
    let names = HashMap<String, CString>()
    for (name in ["bitcast", "trunc", "zext", "sext", "zextortrunc", "sextortrunc",
        "fptrunc", "fpext", "fptoui", "fptosi", "uitofp", "sitofp", "ptrtoint", "inttoptr", "ptrcast",
        "addrspacecast", "landingpad", "catchpad", "cleanuppad", "catchswitch", "sret", "call",
        "and", "icmpeq", "icmpsgt", "typed.copy.leaf", "val.is-zero", "vec2", "ti.arg", "ti"]) {
        names[name] = unsafe { LibC.mallocCString(name) }
    }
    return names
}

private struct InstructionName <: Resource {
    let value: CString
    private let owned: Option<CStringResource>

    init(name: String) {
        if (name.isEmpty()) {
            value = EMPTY_CSTRING
            owned = None
        } else if (let Some(cached) <- instructionNames.get(name)) {
            value = cached
            owned = None
        } else {
            let resource = unsafe { LibC.mallocCString(name) }.asResource()
            value = resource.value
            owned = Some(resource)
        }
    }

    public func isClosed(): Bool { return owned?.isClosed() ?? false }
    public func close(): Unit {
        if (let Some(resource) <- owned) {
            resource.close()
        }
    }
}

private let intrinsicIDs = LLVMNameIDCache({ name, size => unsafe { LLVMLookupIntrinsicID(name, size) } })

private struct LLVMOperandScratch {
    private var data = CPointer<CPointer<Unit>>()
    private var capacity: Int64 = 0

    mut func Copy(operands: ArrayList<CPointer<Unit>>): CPointer<CPointer<Unit>> {
        let count = operands.size
        if (count == 0) {
            return CPointer<CPointer<Unit>>()
        }
        if (count > capacity) {
            let doubled = capacity * 2
            let minimum = if (doubled < 8) { 8 } else { doubled }
            let nextCapacity = if (count > minimum) { count } else { minimum }
            let next = unsafe { LibC.malloc<CPointer<Unit>>(count: nextCapacity) }
            if (next.isNull()) {
                throw IllegalStateException("unable to allocate LLVM operand scratch buffer")
            }
            if (!data.isNull()) {
                unsafe { LibC.free(data) }
            }
            data = next
            capacity = nextCapacity
        }
        for (i in 0..count) {
            unsafe { (data + i).write(operands[i]) }
        }
        return data
    }

    mut func Release(): Unit {
        if (!data.isNull()) {
            unsafe { LibC.free(data) }
            data = CPointer<CPointer<Unit>>()
            capacity = 0
        }
    }
}

public class IRBuilder2 <: Resource {
    private let cgMod: CGModule
    private let builder: LLVMBuilderHandle
    private let nameAddressTemporaries: Bool
    private var chirExpr: Option<ArenaExpr> = None
    // Outer TypeInfo already produced by a fused interface lookup
    // (llvm.cj.get.mtable.func.outertype) for one Invoke/TryInvoke. It is
    // consumed once, by CreateOuterTypeInfo for that same CHIR expression.
    private var fusedOuterTypeInfo: Option<(ArenaExpr, LLVMValueRef)> = None
    private var cgFunction: Option<CGFunction> = None
    private var closed: Bool = false
    // LLVM copies the arrays synchronously. Between Copy and the native call, helpers must
    // not emit more IR through this builder. PHIs need a second array for incoming blocks.
    private var operands = LLVMOperandScratch()
    private var incomingBlocks = LLVMOperandScratch()

    public init(cgMod: CGModule) {
        this.cgMod = cgMod
        let options = cgMod.GetCGContext().GetCompileOptions()
        nameAddressTemporaries = options.enableCompileDebug || enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2)
        builder = LLVMBuilderHandle.Create(cgMod.GetLLVMContext())
        if (options.fastMathMode) {
            unsafe { LLVMSelfhostBuilderSetFastMath(builder.raw) }
        }
    }

    public init(cgMod: CGModule, theBB: LLVMBasicBlockRef) {
        this.cgMod = cgMod
        let options = cgMod.GetCGContext().GetCompileOptions()
        nameAddressTemporaries = options.enableCompileDebug || enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2)
        builder = LLVMBuilderHandle.Create(cgMod.GetLLVMContext())
        unsafe { LLVMPositionBuilderAtEnd(builder.raw, theBB) }
        if (options.fastMathMode) {
            unsafe { LLVMSelfhostBuilderSetFastMath(builder.raw) }
        }
    }

    // The arena body already selected the CGFunction, including its with-TI wrapper.
    func SetArenaExpression(expr: ArenaExpr): Unit {
        chirExpr = Some(expr)
        expr.state.prepForVirtualCallBB = LLVMNullBasicBlock()
    }

    public func EmitLocation(debugNode: ArenaExpr, removable!: Bool = false): Unit {
        if (!cgMod.GetCGContext().IsLineInfoEnabled()) {
            return
        }
        if (let Some(diBuilder) <- cgMod.GetDIBuilder()) {
            let diLoc = diBuilder.CreateDILoc(debugNode, removable: removable)
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, diLoc) }
        }
    }

    public func EmitDeclare(debugNode: ArenaExpr, pointerWrapper!: Bool = false): Unit {
        CJC_ASSERT(cgMod.GetCGContext().GetCompileOptions().enableCompileDebug)
        cgMod.GetDIBuilder().getOrThrow().EmitDeclare(debugNode, GetInsertBlock(), pointerWrapper: pointerWrapper)
        EmitLocation(debugNode)
    }

    public func CreateLocalVarPointer(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        CJC_ASSERT(cgMod.GetCGContext().GetCompileOptions().enableCompileDebug)
        let cgType = cgValue.GetCGType().getOrThrow()
        let arg = cgValue.GetRawValue()
        let argType = unsafe { LLVMTypeOf(arg) }
        let tmpArg = CreateEntryAlloca(argType, name: debugNode.DebugName() + ".debug")
        let inst = CreateStore(arg, tmpArg)
        unsafe {
            LLVMInstructionSetDebugLoc(tmpArg, LLVMNullMetadata())
            LLVMInstructionSetDebugLoc(inst, LLVMNullMetadata())
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tmpArg, cgType))
        EmitDeclare(debugNode)
        cgMod.SetValuesToLoad(debugNode.Operand(0), argType, tmpArg)
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
    }

    public func CreateUnBoxDeclare(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let operandTy = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        CJC_ASSERT(operandTy.IsClass())
        let capturedTy = (operandTy as ClassType).getOrThrow().GetClassDef().GetDirectInstanceVar(0).ty
        let capturedCGType = CGType.GetOrCreate(cgMod, capturedTy)
        let load = CreateLoad(cgValue)
        let eleType = cgValue.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow()
            .GetPointeeCGType().getOrThrow()
        var ret = GetPayloadFromObject(load)
        let layoutType = (eleType as CGClassType).getOrThrow().GetLayoutType()
        ret = CreateBitCast(ret, unsafe { LLVMPointerType(layoutType, 1u32) })
        ret = CreateStructGEP(layoutType, ret, 0u32)
        CJC_ASSERT(unsafe { LLVMGetTypeKind(LLVMTypeOf(ret)) } == LLVM_POINTER_TYPE_KIND)
        let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
        let alloca = if (capturedCGType.IsRefType() || capturedCGType.IsStructType()) {
            let value = CreateEntryAlloca(i8PtrTy1, name: debugNode.DebugName() + ".debug")
            let bitCast = CreateBitCast(ret, i8PtrTy1)
            CreateStore(bitCast, value)
            value
        } else {
            let value = CreateEntryAlloca(unsafe { LLVMTypeOf(ret) },
                name: debugNode.DebugName() + ".debug")
            CreateStore(ret, value)
            value
        }
        cgMod.GetDIBuilder().getOrThrow().EmitUnBoxDeclare(debugNode, DeRef(capturedTy),
            debugNode.DebugName(), alloca, GetInsertBlock())
        EmitLocation(debugNode)
    }

    public func HandleArgPointerType(argType: CGType): LLVMTypeRef {
        let elementType = argType.GetPointeeCGType().getOrThrow().GetLLVMType()
        return unsafe { LLVMPointerType(elementType, if (argType.IsRefType()) { 1u32 } else { 0u32 }) }
    }

    public func CreateValuePointer(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let cgType = cgValue.GetCGType().getOrThrow()
        let isRefType = cgType.IsRefType()
        let arg = cgValue.GetRawValue()
        var argType = unsafe { LLVMTypeOf(arg) }
        let isDeriveType = unsafe { LLVMGetTypeKind(argType) } == LLVM_POINTER_TYPE_KIND && !isRefType
        argType = if (cgType.IsPointerType()) { HandleArgPointerType(cgType) } else { argType }
        let debugArg = if (isDeriveType) { CreateAddrSpaceCast(arg, argType) } else { arg }
        let argName = LLVMCStringToString(unsafe { LLVMGetValueName(arg) }) ?? ""
        let tmpArg = CreateEntryAlloca(argType, name: argName + ".debug")
        let inst = CreateStore(debugArg, tmpArg)
        unsafe {
            LLVMInstructionSetDebugLoc(tmpArg, LLVMNullMetadata())
            LLVMInstructionSetDebugLoc(inst, LLVMNullMetadata())
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tmpArg, cgType))
        EmitDeclare(debugNode)
        if (!isDeriveType) {
            cgMod.SetValuesToLoad(debugNode.Operand(0), argType, tmpArg)
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
    }

    public func CreateBoxedValueForValueType(debugNode: ArenaExpr, cgValue: CGValue): Unit {
        let curLoc = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
        let arg = cgValue.GetRawValue()
        let cgType = cgValue.GetCGType().getOrThrow()
        let payloadSize = GetLayoutSize_32(debugNode.Operand(0).GetType().getOrThrow())
        let argType = unsafe { LLVMTypeOf(arg) }
        let argName = LLVMCStringToString(unsafe { LLVMGetValueName(arg) }) ?? ""
        let tiValue = CreateTypeInfo(DeRef(debugNode.Operand(0).GetType().getOrThrow()))
        let thisDebug = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([tiValue, payloadSize]))
        try (nameCString = unsafe { LibC.mallocCString(argName + ".generic.alloca") }.asResource()) {
            unsafe { LLVMSetValueName2(thisDebug, nameCString.value, UIntNative((argName + ".generic.alloca").size)) }
        }
        let ty = DeRef(debugNode.Operand(0).GetType().getOrThrow())
        if (debugNode.Operand(0).IsParameter()) {
            let payload = GetPayloadFromObject(thisDebug)
            let castedPtr = CreateBitCast(payload, unsafe { LLVMPointerType(argType, 1u32) })
            let addrType = CGType.GetOrCreate(cgMod,
                CGType.GetRefTypeOf(cgMod.GetCGContext().GetCHIRBuilder(), debugNode.Operand(0).GetType().getOrThrow()),
                extraInfo: TypeExtraInfo(1u32))
            CreateStore(cgValue, CGValue(castedPtr, addrType))
            if (ty.IsStruct()) {
                let curCHIRFunc = (GetInsertCGFunction().getOrThrow().GetOriginal() as Function).getOrThrow()
                let shouldUpdateThis = curCHIRFunc.GetSrcCodeIdentifier() == "init" ||
                    curCHIRFunc.TestAttr(Attribute.MUT)
                if (shouldUpdateThis && argName == "this") {
                    cgMod.GetCGContext().debugValue = thisDebug
                }
            }
        }
        var tempAlloca = thisDebug
        var pointerWrapper = false
        let isZeroSize = CGType.GetOrCreate(cgMod, ty).GetSize() == Some(0)
        if (argName != "this" || unsafe { LLVMGetTypeKind(argType) } != LLVM_POINTER_TYPE_KIND || isZeroSize) {
            let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            tempAlloca = CreateEntryAlloca(i8PtrTy1, name: argName + ".debug")
            CreateStore(thisDebug, tempAlloca)
            pointerWrapper = true
        } else {
            try (nameCString = unsafe { LibC.mallocCString(argName + ".debug") }.asResource()) {
                unsafe { LLVMSetValueName2(thisDebug, nameCString.value, UIntNative((argName + ".debug").size)) }
            }
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(tempAlloca, cgType))
        EmitDeclare(debugNode, pointerWrapper: pointerWrapper)
        let isStructThis = ty.IsStruct() && debugNode.DebugName() == "this"
        if (!debugNode.Operand(0).IsParameter() || isStructThis) {
            cgMod.SetBoxedValuesToLoad(debugNode.Operand(0), argType, thisDebug)
        }
        cgMod.SetOrUpdateMappedCGValue(debugNode.Operand(0), CGValue(arg, cgType))
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, curLoc) }
    }

    public func CreateLoadInstForParameter(chirExpression: ArenaExpr): Unit {
        let operands = chirExpression.Operands(0)
        for (operandIndex in 0..operands.size) {
            let operand = operands[operandIndex]
            if (let Some((elementType, valueToLoad)) <- cgMod.GetValuesToLoad(operand)) {
                let loadInst = unsafe { LLVMBuildLoad2(builder.raw, elementType, valueToLoad, EMPTY_CSTRING) }
                SetMemoryAlignment(loadInst, valueToLoad)
                if (let Some(basePtr) <-
                    GetCGContext().GetBasePtrOf(cgMod.GetMappedCGValue(operand).GetRawValue())) {
                    GetCGContext().SetBasePtr(loadInst, basePtr)
                }
                FixedCGTypeOfFuncArg(cgMod, operand, loadInst)
            }
            if (let Some((pointerType, boxedValue)) <- cgMod.GetBoxedValuesToLoad(operand)) {
                let operandType = operand.GetType().getOrThrow()
                let storageType = if (let Some(refType) <- (operandType as RefType)) { refType.GetBaseType() }
                    else { operandType }
                let elementType = CGType.GetOrCreate(cgMod, storageType).GetLLVMType()
                let managedPointerType = unsafe { LLVMPointerType(elementType, 1u32) }
                if (chirExpression.Kind() == ExprKind.STORE_ELEMENT_REF &&
                    chirExpression.Operand(1) == operand) {
                    let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
                    let gep = CreateGEP(i8Type, boxedValue, ArrayList<LLVMValueRef>([GetInt64(Int64(GetPayloadOffset()))]))
                    // The debug box's payload remains in managed memory.
                    TrackBasePtr(gep, boxedValue)
                    let castToCurrentValue = CreateBitCast(gep, managedPointerType)
                    FixedCGTypeOfFuncArg(cgMod, operand, castToCurrentValue)
                    continue
                }
                let payload = GetPayloadFromObject(boxedValue)
                let castedPtr = CreateBitCast(payload, managedPointerType)
                if (chirExpression.Kind() == ExprKind.STORE && chirExpression.Operand(1) == operand) {
                    FixedCGTypeOfFuncArg(cgMod, operand, castedPtr)
                    continue
                }
                let castedPtrType = unsafe { LLVMTypeOf(castedPtr) }
                CJC_ASSERT(unsafe { LLVMGetTypeKind(castedPtrType) } == LLVM_POINTER_TYPE_KIND &&
                    unsafe { LLVMGetTypeKind(pointerType) } == LLVM_POINTER_TYPE_KIND)
                var temp = castedPtr
                if (unsafe { LLVMGetTypeKind(elementType) } == LLVM_STRUCT_TYPE_KIND &&
                    unsafe { LLVMGetPointerAddressSpace(pointerType) } == 0u32) {
                    let boxedValueName = LLVMCStringToString(unsafe { LLVMGetValueName(boxedValue) }) ?? ""
                    temp = CreateEntryAlloca(elementType, name: boxedValueName + ".copied")
                    let size = unsafe {
                        LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(elementType), 0)
                    }
                    // A boxed value's payload is always in managed address space (1).
                    // Reference aggregates use the typed GC read; non-reference
                    // aggregates retain their managed addresses through typed copies.
                    if (IsTypeContainsRef(elementType)) {
                        CallGCReadAgg(elementType,
                            ArrayList<LLVMValueRef>([temp, boxedValue, castedPtr, size]))
                    } else {
                        CopyNoRefOrMemCpy(elementType, temp, castedPtr, size)
                    }
                }
                FixedCGTypeOfFuncArg(cgMod, operand, temp)
            }
        }
    }

    // Mirrors CodeGen/IRBuilder.cpp:467-495 IRBuilder2::CreateGenericParaDeclare.
    public func CreateGenericParaDeclare(cgFunc: CGFunction): Unit {
        if (!cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
            return
        }
        let chirFunc = (cgFunc.GetOriginal() as Function).getOrThrow()
        if (chirFunc.TestAttr(Attribute.NO_DEBUG_INFO)) {
            return
        }
        var genericIndex: Int64 = 0
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let nullValue = unsafe { LLVMConstNull(i8PtrType) }
        let curBB = GetInsertBlock()
        if (cgFunc.GetCGFunctionType().getOrThrow().GetOuterTypeInfoIndex().isSome()) {
            let outerDef = chirFunc.GetParentCustomTypeDef().getOrThrow()
            for (genericTy in outerDef.GetGenericTypeParams()) {
                cgMod.GetDIBuilder().getOrThrow().EmitGenericDeclare(genericTy, nullValue, curBB, genericIndex)
                genericIndex++
            }
        }
        for (genericTy in chirFunc.GetGenericTypeParams()) {
            cgMod.GetDIBuilder().getOrThrow().EmitGenericDeclare(genericTy, nullValue, curBB, genericIndex)
            genericIndex++
        }
    }

    public func SetInsertCGFunction(cgFunc: CGFunction): Unit {
        cgFunction = cgFunc
    }

    public func GetInsertCGFunction(): Option<CGFunction> { return cgFunction }
    public func GetCGModule(): CGModule { return cgMod }
    public func GetCGContext(): CGContext { return cgMod.GetCGContext() }
    public func GetLLVMContext(): LLVMContextHandle { return cgMod.GetLLVMContext() }
    public func GetBuilder(): LLVMBuilderHandle { return builder }

    // The single emission choke point for Local Mode symbols (CGPkgContext.GetLocalLoweringChecker). It runs
    // before LLVMLookupIntrinsicID or the runtime declaration, so an unsupported target never sees the name.
    public func GuardLocalLowering(symbol: String): Unit {
        if (!IsLocalLoweringSymbol(symbol)) { return }
        let checker = GetCGContext().GetCGPkgContext().GetLocalLoweringChecker()
        if (checker.IsSupported()) { return }
        var chirFunction: Option<Function> = None
        if (let Some(currentFunction) <- cgFunction) {
            chirFunction = (currentFunction.GetOriginal() as Function)
        }
        if (let Some(expr) <- chirExpr) {
            // The checker takes a CHIR node solely to read its warning and source positions.
            // Reuse one detached location carrier across unsupported-target diagnostics.
            synchronized(localDiagnosticMutex) {
                localDiagnosticPosition.SetDebugLocation(expr.GetDebugLocation())
                localDiagnosticPosition.SetDebugLocationInfoForWarning(expr.WarningLocation())
                checker.Check(symbol, chirFunction, Some(localDiagnosticPosition))
            }
        } else { checker.Check(symbol, chirFunction, None) }
    }

    public func CheckNoHeapAlloc(operation: String): Unit {
        let context = GetCGContext().GetCGPkgContext()
        let checker = context.arenaNoHeapAllocChecker
        if (!checker.HasConstraints()) { return }
        let currentFunction = cgFunction ?? return
        let chirFunction = (currentFunction.GetOriginal() as Function) ?? return
        let id = context.arenaSymbols.pkg.FindFunctionId(chirFunction) ?? return ()
        checker.CheckFunction(id, chirExpr.map({ e => e.id }), operation, body: cgMod.GetFrozenBody(chirFunction))
    }

    public func CheckNoWriteBarrierRec(): Unit {
        let context = GetCGContext().GetCGPkgContext()
        let checker = context.arenaNoWriteBarrierRecChecker
        if (!checker.HasConstraints()) { return }
        let currentFunction = cgFunction ?? return
        let chirFunction = (currentFunction.GetOriginal() as Function) ?? return
        let id = context.arenaSymbols.pkg.FindFunctionId(chirFunction) ?? return ()
        checker.CheckFunction(id, chirExpr.map({ e => e.id }), body: cgMod.GetFrozenBody(chirFunction))
    }

    public func GetPtrSize(): UInt64 {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) { 4u64 } else { 8u64 }
    }

    public func GetSizetLLVMType(): LLVMTypeRef {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        } else {
            unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        }
    }

    public func GetTypeKindFromType(ty: Type): TypeKind {
        var typeKind = ty.GetTypeKind()
        let isArm32 = GetCGContext().GetCompileOptions().target.Is32BitPointer()
        if (typeKind == TypeKind.TYPE_UINT_NATIVE) {
            typeKind = if (isArm32) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
        } else if (typeKind == TypeKind.TYPE_INT_NATIVE) {
            typeKind = if (isArm32) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 }
        }
        return typeKind
    }

    public func GetPayloadOffset(): UInt64 {
        let target = GetCGContext().GetCompileOptions().target
        // W4 traces fields after an eight-byte object header. Its array length
        // is at +8 and its first element at +16 even on wasm32.
        return if (target.IsWasm()) {
            RuntimeLayout.ObjectHeaderSize
        } else if (target.Is32BitPointer()) {
            GetPtrSize() + 4u64
        } else {
            RuntimeLayout.ObjectHeaderSize
        }
    }

    public func close(): Unit {
        operands.Release()
        incomingBlocks.Release()
        if (closed) {
            return
        }
        builder.close()
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }

    public func GetTrue(): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt1TypeInContext(GetLLVMContext().raw), 1u64, 0) }
    }

    public func GetFalse(): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt1TypeInContext(GetLLVMContext().raw), 0u64, 0) }
    }

    public func GetInt32(value: Int64): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), SignedInt64Bits(value), 1) }
    }

    public func GetInt64(value: Int64): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), SignedInt64Bits(value), 1) }
    }

    public func CreateEntryAlloca(valueType: LLVMTypeRef, name!: String = ""): LLVMValueRef {
        CJC_ASSERT(!valueType.isNull())
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        CJC_ASSERT(!currentBlock.isNull())
        let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        CJC_ASSERT(!currentFunction.isNull())
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        SetInsertPointToAllocas(currentFunction)
        let result = CreateAllocaAtCurrentPoint(valueType, name)
        // GC stackmaps may mark AS1/ref slots live before the first store (workerfix:
        // PerformCHIRCompilation FA-104 live at +823, first store at +0xA28). Residual
        // stack garbage then aborts in CheckAndPush via IsVaildType. Prefer late live
        // over early: null-init at birth so safepoints before assignment see null.
        // Official AddZeroInitForStructWithRefField (CGFunction.cpp:304-358) only covers
        // struct allocas at first-use NCA and misses plain AS1 pointer cells + safepoint
        // windows that are not IR uses — do not replicate that hole.
        if (IsTypeContainsRef(valueType)) {
            let nullVal = unsafe { LLVMConstNull(valueType) }
            CreateStore(nullVal, result)
        }
        RestoreInsertPoint(currentBlock, currentInsertPoint)
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return result
    }

    internal func CreateAllocaAtCurrentPoint(valueType: LLVMTypeRef, name: String): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildAlloca(builder.raw, valueType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildAlloca(builder.raw, valueType, nameCString.value) }
            }
        }
        if (let Some(requestedAlign) <- cgMod.GetCGContext().GetLLVMTypeAlignment(valueType)) {
            if (requestedAlign > cgMod.GetABITypeAlignment(valueType)) {
                unsafe { LLVMSetAlignment(result, requestedAlign) }
            }
        }
        return result
    }

    public func CreateEntryAlloca(cgType: CGType, name!: String = ""): LLVMValueRef {
        if (cgType.GetSize().isSome()) {
            let allocatedType = if (let Some(functionCGType) <- (cgType as CGFunctionType)) {
                unsafe { LLVMPointerType(functionCGType.GetLLVMFunctionType(), 0u32) }
            } else {
                cgType.GetLLVMType()
            }
            let allocaInst = CreateEntryAlloca(allocatedType, name: name)
            if (let Some(requestedAlign) <- cgType.GetAlign()) {
                let abiAlign = Int64(cgMod.GetABITypeAlignment(allocatedType))
                if (requestedAlign > abiAlign) {
                    unsafe { LLVMSetAlignment(allocaInst, UInt32(requestedAlign)) }
                }
            }
            let options = cgMod.GetCGContext().GetCompileOptions()
            let isOptionLikeNonRef = if (let Some(enumCGType) <- (cgType as CGEnumType)) {
                enumCGType.IsOptionLikeNonRef()
            } else {
                false
            }
            let isAllAssociatedValuesAreNonRef = if (let Some(enumCGType) <- (cgType as CGEnumType)) {
                enumCGType.IsAllAssociatedValuesAreNonRef()
            } else {
                false
            }
            if ((unsafe { LLVMGetTypeKind(allocatedType) } == LLVM_STRUCT_TYPE_KIND && options.enableCompileDebug &&
                options.optimizationLevel == OptimizationLevel.O0) || (options.cjdbMode && isOptionLikeNonRef)) {
                CreateMemsetStructWith0(allocaInst)
            }
            let target = GetCGContext().GetCompileOptions().target
            if (target.arch == ArchType.ARM32 && target.env == EnvironmentType.ANDROID &&
                isAllAssociatedValuesAreNonRef) {
                unsafe { LLVMSetAlignment(allocaInst, MIN_ANDROID_ARM32_ENUM_ALIGN) }
            }
            return allocaInst
        }

        if (cgType.GetOriginal().IsGeneric()) {
            let refType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            return CreateEntryAlloca(refType, name: name)
        }

        let typeInfoValue = CreateTypeInfo(cgType.GetOriginal())
        let size = GetLayoutSize32(cgType.GetOriginal(), cgType)
        var allocaInst = LLVMNullValue()
        try (debugLocGuard = TemporarilySetDebugLocInThisScope(this, LLVMNullMetadata())) {
            allocaInst = CallAllocaGenericWithTypeInfoAndSize(cgType.GetOriginal(), typeInfoValue, size)
        }
        return allocaInst
    }

    public func CreateAnonymousStructType(elementTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        if (elementTypes.isEmpty()) {
            return unsafe { LLVMStructTypeInContext(GetLLVMContext().raw, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        var result = LLVMNullType()
        try (typePtr = LibC.malloc<LLVMTypeRef>(count: elementTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < elementTypes.size) {
                unsafe { (typePtr.value + idx).write(elementTypes[idx]) }
                idx++
            }
            result = unsafe {
                LLVMStructTypeInContext(GetLLVMContext().raw, typePtr.value, UInt32(elementTypes.size), 0)
            }
        }
        return result
    }

    // Alignment belongs to the address, not its pointee type. In particular a
    // packed field keeps its parent's guarantee across GEPs and pointer casts.
    // Reconstruct from the IR so facts survive different expression builders.
    private func AlignmentAtOffset(alignment: UInt32, offset: UInt64): UInt32 {
        var result = alignment
        while (result > 1u32 && offset % UInt64(result) != 0u64) {
            result /= 2u32
        }
        return result
    }

    public func GetAddressAlignment(address: LLVMValueRef): UInt32 {
        let isAlloca = !unsafe { LLVMIsAAllocaInst(address) }.isNull()
        if (isAlloca || !unsafe { LLVMIsAGlobalVariable(address) }.isNull()) {
            let explicitAlign = unsafe { LLVMGetAlignment(address) }
            if (explicitAlign != 0u32) { return explicitAlign }
            let storageType = if (isAlloca) { unsafe { LLVMGetAllocatedType(address) } }
                else { unsafe { LLVMGlobalGetValueType(address) } }
            return cgMod.GetABITypeAlignment(storageType)
        }
        if (!unsafe { LLVMIsABitCastInst(address) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(address) }.isNull()) {
            return GetAddressAlignment(unsafe { LLVMGetOperand(address, 0u32) })
        }
        if (!unsafe { LLVMIsAGetElementPtrInst(address) }.isNull()) {
            let base = unsafe { LLVMGetOperand(address, 0u32) }
            var alignment = GetAddressAlignment(base)
            if (alignment == 1u32) { return alignment }
            var element = unsafe { LLVMGetGEPSourceElementType(address) }
            let count = UInt32(unsafe { LLVMGetNumOperands(address) })
            var index = 1u32
            while (index < count) {
                let operand = unsafe { LLVMGetOperand(address, index) }
                let constant = unsafe { LLVMSelfhostIsConstantInt(operand) } != 0
                if (index > 1u32 && unsafe { LLVMGetTypeKind(element) } == LLVM_STRUCT_TYPE_KIND) {
                    CJC_ASSERT(constant)
                    let field = UInt32(unsafe { LLVMConstIntGetZExtValue(operand) })
                    alignment = AlignmentAtOffset(alignment, cgMod.GetOffsetOfElement(element, field))
                    element = unsafe { LLVMStructGetTypeAtIndex(element, field) }
                } else {
                    if (index > 1u32) {
                        let kind = unsafe { LLVMGetTypeKind(element) }
                        CJC_ASSERT(kind == LLVM_ARRAY_TYPE_KIND || kind == LLVM_VECTOR_TYPE_KIND ||
                            kind == LLVM_SCALABLE_VECTOR_TYPE_KIND)
                        element = unsafe { LLVMGetElementType(element) }
                    }
                    let stride = cgMod.GetTypeSize(element)
                    // Only the low alignment bits matter; avoid overflow for
                    // negative indices represented as unsigned LLVM constants.
                    let factor = if (constant) {
                        unsafe { LLVMConstIntGetZExtValue(operand) } % UInt64(alignment)
                    } else { 1u64 }
                    alignment = AlignmentAtOffset(alignment, (stride % UInt64(alignment)) * factor)
                }
                index++
            }
            return alignment
        }
        // A raw pointer, join, or constant expression has no proven alignment.
        // Do not promote its guarantee from a cast's destination type.
        return 1u32
    }

    private func SetMemoryAlignment(instruction: LLVMValueRef, address: LLVMValueRef): Unit {
        unsafe { LLVMSetAlignment(instruction, GetAddressAlignment(address)) }
    }

    private func BuildPlainLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        if (name.isEmpty()) {
            return CreateLoad(elementType, addr, EMPTY_CSTRING)
        }
        return BuildNamedLoad(elementType, addr, name)
    }

    private func BuildNamedLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = CreateLoad(elementType, addr, nameCString.value)
        }
        return result
    }

    // A native byte payload is copied directly. A native reference slot
    // contains the managed pointer to pass to generic assignment.
    private func IsNativeBytePayload(address: LLVMValueRef, elementType: LLVMTypeRef): Bool {
        if (GetPointerAddressSpace(address) != Some(0u32)) { return false }
        let storageType = if (!unsafe { LLVMIsAAllocaInst(address) }.isNull()) {
            unsafe { LLVMGetAllocatedType(address) }
        } else if (!unsafe { LLVMIsAGlobalVariable(address) }.isNull()) {
            unsafe { LLVMGlobalGetValueType(address) }
        } else {
            let gepType = unsafe { LLVMSelfhostGetGEPResultElementType(address) }
            if (gepType.isNull()) { elementType } else { gepType }
        }
        return storageType.toUIntNative() == unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }.toUIntNative()
    }

    public func CreateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name!: String = ""): LLVMValueRef {
        let elementKind = unsafe { LLVMGetTypeKind(elementType) }
        let isAggregate = elementKind == LLVM_STRUCT_TYPE_KIND || elementKind == LLVM_ARRAY_TYPE_KIND
        let global = unsafe { LLVMIsAGlobalVariable(LLVMSelfhostStripInBoundsOffsets(addr)) }
        if (!global.isNull()) {
            if (unsafe { LLVMIsGlobalConstant(global) } != 0) {
                return CreateReadOnlyGlobalLoad(elementType, addr, name, isAggregate)
            }
            if (IsTypeContainsRef(elementType)) {
                return CreateStaticReferenceLoad(elementType, addr, isAggregate)
            }
        }
        if (isAggregate) {
            return CreateAggregateLoad(elementType, addr, elementKind)
        }
        if (elementKind == LLVM_FUNCTION_TYPE_KIND) {
            return addr
        }
        if (let Some(expr) <- chirExpr) {
            if (let Some(loaded) <- TryCreateContextualLoad(elementType, addr, name, expr)) {
                return loaded
            }
        }
        if (elementKind == LLVM_POINTER_TYPE_KIND &&
            elementType.toUIntNative() == CGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            return CreateReferenceLoad(elementType, addr, name)
        }
        return BuildPlainLoad(elementType, addr, name)
    }

    // Package visibility keeps the special-case frames out of CreateLoad in optimized builds.
    internal func CreateReadOnlyGlobalLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        isAggregate: Bool): LLVMValueRef {
        // Immutable literal storage contains linker addresses in the plain ABI.
        if (isAggregate) {
            let tempVal = CreateEntryAlloca(elementType)
            CopyNativeAggregate(elementType, addr, tempVal)
            return tempVal
        }
        let loaded = BuildPlainLoad(elementType, addr, name)
        if (elementType.toUIntNative() == CGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            TrackBasePtr(loaded, loaded)
        }
        return loaded
    }

    internal func CreateStaticReferenceLoad(elementType: LLVMTypeRef, addr: LLVMValueRef,
        isAggregate: Bool): LLVMValueRef {
        if (!isAggregate) {
            return CallGCReadStaticRef(addr)
        }
        let tempVal = CreateEntryAlloca(elementType)
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(elementType), 0)
        }
        CallGCReadStaticAgg(elementType, ArrayList<LLVMValueRef>([tempVal, addr, size]))
        return tempVal
    }

    internal func CreateAggregateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, elementKind: Int32): LLVMValueRef {
        if (elementKind == LLVM_STRUCT_TYPE_KIND) {
            let structName = LLVMCStringToString(unsafe { LLVMGetStructName(elementType) }) ?? ""
            if (structName == UNIT_TYPE_STR) {
                return cgMod.GenerateUnitTypeValue()
            }
        }
        let tempVal = CreateEntryAlloca(elementType)
        let sizeInBytes = cgMod.GetTypeSize(elementType)
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), sizeInBytes, 0)
        }
        if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
            if (TryLoadManagedView(elementType, addr, baseObject, tempVal)) {
                return tempVal
            } else if (IsTypeContainsRef(elementType)) {
                CallGCReadAgg(elementType, ArrayList<LLVMValueRef>([tempVal, baseObject, addr, size]))
            } else {
                CopyNoRefOrMemCpy(elementType, tempVal, addr, size)
            }
            return tempVal
        }
        let isCTypeAggregate = IsCurrentLoadCTypeAggregate()
        let sourceAddressSpace = GetPointerAddressSpace(addr) ?? 0u32
        let containsRef = IsTypeContainsRef(elementType)
        if (containsRef || isCTypeAggregate) {
            if (containsRef && !isCTypeAggregate && sourceAddressSpace == 1u32) {
                InternalError("non-CType reference aggregate load has addrspace(1) source without managed base")
                return LLVMNullValue()
            }
            let expectedSourceType = unsafe { LLVMPointerType(elementType, sourceAddressSpace) }
            let typedSource = if (unsafe { LLVMTypeOf(addr) }.toUIntNative() ==
                expectedSourceType.toUIntNative()) {
                addr
            } else {
                CreateBitCast(addr, expectedSourceType, name: "typed.copy.source")
            }
            CopyNativeAggregate(elementType, typedSource, tempVal)
        } else if (sizeInBytes != 0u64) {
            let align = cgMod.GetABITypeAlignment(elementType)
            CreateMemCpy(tempVal, align, addr, align, size)
        }
        return tempVal
    }

    func TryLoadManagedView(layout: LLVMTypeRef, source: LLVMValueRef, owner: LLVMValueRef,
        destination: LLVMValueRef): Bool {
        let options = GetCGContext().GetCompileOptions()
        // The field check below assumes 64-bit words; the LLVM barrier split
        // (CJBarrierSplit.cpp:454) skips 32-bit pointer targets as well.
        if (options.target.IsWasm() || options.target.Is32BitPointer() ||
            (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3) ||
            unsafe { LLVMGetTypeKind(layout) } != LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsPackedStruct(layout) } != 0 ||
            unsafe { LLVMCountStructElementTypes(layout) } != 3u32 ||
            GetPointerAddressSpace(source) != Some(1u32)) {
            return false
        }
        let refTy = CGType.GetRefType(GetLLVMContext())
        let indexTy = match (LLVMCStringToString(unsafe { LLVMGetStructName(layout) }) ?? "") {
            case "record.std.core:Array<T>" => unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
            case "record.std.core:String" => unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
            case _ => return false
        }
        if (unsafe { LLVMStructGetTypeAtIndex(layout, 0u32) }.toUIntNative() != refTy.toUIntNative() ||
            unsafe { LLVMStructGetTypeAtIndex(layout, 1u32) }.toUIntNative() != indexTy.toUIntNative() ||
            unsafe { LLVMStructGetTypeAtIndex(layout, 2u32) }.toUIntNative() != indexTy.toUIntNative()) {
            return false
        }
        // Preserve the field types for alias analysis before LLVM splits
        // aggregate barriers. Keep the scalar read barrier on the backing array.
        let backing = CallGCReadRef(owner, CreateStructGEP(layout, source, 0u32))
        CreateStore(backing, CreateStructGEP(layout, destination, 0u32))
        for (index in 1u32..3u32) {
            let value = BuildPlainLoad(indexTy, CreateStructGEP(layout, source, index), "")
            CreateStore(value, CreateStructGEP(layout, destination, index))
        }
        return true
    }

    internal func TryCreateContextualLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        expr: ArenaExpr): Option<LLVMValueRef> {
        let kind = expr.Kind()
        if (kind != ExprKind.INTRINSIC && kind != ExprKind.LOAD && kind != ExprKind.FIELD) {
            return None
        }
        return TryCreateGenericLoad(elementType, addr, name, expr)
    }

    internal func TryCreateGenericLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        expr: ArenaExpr): Option<LLVMValueRef> {
        let elemCHIRType = expr.Result().getOrThrow().GetType().getOrThrow()
        let baseElemTy = DeRef(elemCHIRType)
        if (baseElemTy.IsGeneric()) {
            if (IsLoadExprForAllocatedGenericRef(expr)) {
                return Some(BuildPlainLoad(elementType, addr, name))
            }
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(
                ["handle_load_ref", "handle_load_non_ref", "load_exit"]))
            if (blocks.size == 3) {
                let typeInfo = CreateTypeInfo(baseElemTy)
                CreateCondBr(CreateTypeInfoIsReferenceCall(baseElemTy), blocks[0], blocks[1])
                SetInsertPoint(blocks[0])
                let refVal = if (IsPlainLocalReferenceAddress(addr)) {
                    // The runtime generic-kind branch changes the value
                    // type, not the ownership of the argument/local slot.
                    let refType = CGType.GetRefType(GetLLVMContext())
                    let slotType = unsafe { LLVMPointerType(refType, GetPointerAddressSpace(addr) ?? 0u32) }
                    let loaded = BuildPlainLoad(refType, CreateBitCast(addr, slotType), "generic.plain.root")
                    TrackBasePtr(loaded, loaded)
                    loaded
                } else if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                    CallGCRead(ArrayList<LLVMValueRef>([baseObject, addr]))
                } else {
                    CallGCReadStaticRef(addr)
                }
                CreateBr(blocks[2])
                SetInsertPoint(blocks[1])
                let typeInfoSize = GetLayoutSize_32(baseElemTy)
                let valueVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([typeInfo, typeInfoSize]), isLocal: elemCHIRType.IsLocalRegion())
                if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                    CallGCReadGeneric(valueVal, baseObject, addr, typeInfoSize)
                } else {
                    if (IsNativeBytePayload(addr, elementType)) {
                        CallGCWriteGenericPayload(valueVal, addr, typeInfoSize)
                    } else {
                        let i8PtrTy1 = unsafe {
                            LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32)
                        }
                        CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>(
                            [valueVal, BuildPlainLoad(i8PtrTy1, addr, ""), typeInfo]), isLocal: elemCHIRType.IsLocalRegion())
                    }
                }
                CreateBr(blocks[2])
                SetInsertPoint(blocks[2])
                let phi = CreatePHI(elementType)
                AddIncoming(phi, ArrayList<LLVMValueRef>([refVal, valueVal]),
                    ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
                return Some(phi)
            }
        } else if (CGType.GetOrCreate(cgMod, elemCHIRType).GetSize().isNone()) {
            let typeInfoOfElement = CreateTypeInfo(elemCHIRType)
            let typeInfoSize = GetSizeFromTypeInfo(typeInfoOfElement)
            let valueVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>(
                [typeInfoOfElement, typeInfoSize]), isLocal: elemCHIRType.IsLocalRegion())
            if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                CallGCReadGeneric(valueVal, baseObject, addr, typeInfoSize)
            } else {
                if (IsNativeBytePayload(addr, elementType)) {
                    CallGCWriteGenericPayload(valueVal, addr, typeInfoSize)
                } else {
                    let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
                    CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>(
                        [valueVal, BuildPlainLoad(i8PtrTy1, addr, ""), typeInfoOfElement]), isLocal: elemCHIRType.IsLocalRegion())
                }
            }
            return Some(valueVal)
        }
        return None
    }

    internal func CreateReferenceLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        if (IsPlainLocalReferenceAddress(addr)) {
            let loaded = BuildPlainLoad(elementType, addr, name)
            TrackBasePtr(loaded, GetTrackedBasePtr(loaded) ?? loaded)
            return loaded
        }
        if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
            return CallGCRead(ArrayList<LLVMValueRef>([baseObject, addr]))
        }
        // C++ CJNativeIRBuilder.cpp:765-784 identifies Allocate-backed local loads;
        // TerminatorExprDispatcher.cpp:49-66 also returns through a plain slot load.
        var isUntaggedLocalRefLoad = false
        if (let Some(currentExpr) <- chirExpr) {
            let expression = currentExpr
            if (expression.Kind() == ExprKind.EXIT &&
                !unsafe { LLVMIsAAllocaInst(addr) }.isNull()) {
                isUntaggedLocalRefLoad = true
            } else if (let Some(loadExpr) <- expression.OfKind(ExprKind.LOAD)) {
                if (let Some(localVar) <- loadExpr.Operand(0).AsLocalVar()) {
                    if (let Some(locationExpr) <- localVar.DefExpr()) {
                        let locationExprKind = locationExpr.Kind()
                        isUntaggedLocalRefLoad = locationExprKind == ExprKind.ALLOCATE ||
                            locationExprKind == ExprKind.TRY_ALLOCATE
                    }
                }
            }
        }
        if (!isUntaggedLocalRefLoad) {
            return CallGCReadStaticRef(addr)
        }
        let loaded = BuildPlainLoad(elementType, addr, name)
        // Local reference slots contain plain addresses. Heap/static field
        // values go through their GC read intrinsics, whose lowering owns uncolor.
        // Preserve the base fact formerly attached to the redundant ptrmask result.
        let base = GetTrackedBasePtr(loaded) ?? loaded
        TrackBasePtr(loaded, base)
        return loaded
    }

    public func CreateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: CString): LLVMValueRef {
        let result = unsafe { LLVMBuildLoad2(builder.raw, elementType, addr, name) }
        SetMemoryAlignment(result, addr)
        return result
    }

    public func CreateLoad(cgVal: CGValue, name!: String = ""): LLVMValueRef {
        let pointerCGType = cgVal.GetCGType().getOrThrow()
        let elementCGType = pointerCGType.GetPointeeCGType().getOrThrow()
        let elementType = elementCGType.GetLLVMType()
        let originalType = elementCGType.GetOriginal()
        if (elementCGType.GetSize().isNone() && !originalType.IsGeneric()) {
            let typeInfo = CreateTypeInfo(originalType)
            let payloadSize = GetLayoutSize32(originalType, elementCGType)
            let tempVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([typeInfo, payloadSize]), isLocal: originalType.IsLocalRegion())
            let basePtr = GetTrackedManagedBase(cgVal.GetRawValue())
            let addrSpace = GetPointerAddressSpace(cgVal.GetRawValue()) ?? 0u32
            if (basePtr.isNone()) {
                if (addrSpace == 1u32) {
                    CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([tempVal, cgVal.GetRawValue(), typeInfo]), isLocal: originalType.IsLocalRegion())
                } else {
                    CallGCWriteGenericPayload(tempVal, cgVal.GetRawValue(), payloadSize)
                }
            } else {
                CJC_ASSERT(addrSpace == 1u32)
                CallGCReadGeneric(tempVal, basePtr.getOrThrow(), cgVal.GetRawValue(), payloadSize)
            }
            return tempVal
        }
        let loaded = CreateLoad(elementType, cgVal.GetRawValue(), name: name)
        if (originalType.IsEnum()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "untrusted_ref",
                GetCGContext().GetEmptyMDTuple())
        }
        return loaded
    }

    // Colour ABI: AS1 dest may still carry colour bits (Walker.WalkNode store of
    // visitedByWalkerID: lea 0x8(%r14); mov %ecx,0x84(%rax) with no peel — REPORT-
    // walkernode2). Symmetric to CreateLoad's addr at :1118 /
    // a0fa6500. Official CreateStore is plain (CJNativeIRBuilder.cpp) — correct only
    // while heap refs stay uncoloured. Helper = UncolorIfGCPtr :1386 (AddressMask
    // same as CJBarrierLowering::uncolorIfGCPtr).
    public func CreateStore(value: LLVMValueRef, addr: LLVMValueRef, isVolatile!: Bool = false): LLVMValueRef {
        let store = unsafe { LLVMBuildStore(builder.raw, value, addr) }
        SetMemoryAlignment(store, addr)
        if (isVolatile) {
            unsafe { LLVMSetVolatile(store, 1) }
        }
        return store
    }

    public func CreateStore(value: LLVMValueRef, dest: CGValue): LLVMValueRef {
        return CreateStore(value, dest.GetRawValue())
    }

    public func CreateStore(value: CGValue, dest: CGValue): LLVMValueRef {
        return CreateTypedStoreForAddress(this, value, dest)
    }

    public func CreateStore(value: LLVMValueRef, dest: LLVMValueRef, elementType: Type): LLVMValueRef {
        let refType = GetCGContext().GetCHIRBuilder().context.GetRefTy(elementType)
        let refCGType = CGType.GetOrCreate(cgMod, refType)
        return CreateStore(CGValue(value, refCGType), CGValue(dest, refCGType))
    }

    public func CreateStore(value: CGValue, dest: CGValue, elementType: Type): LLVMValueRef {
        return CreateTypedStoreForAddress(this, value, dest, boxType: Some(elementType))
    }

    public func IsGlobalVariableBasePtr(value: LLVMValueRef): Bool {
        return !unsafe { LLVMIsAGlobalVariable(LLVMSelfhostStripInBoundsOffsets(value)) }.isNull()
    }

    public func TryCreateGenericStore(value: CGValue, dest: CGValue, boxType!: Option<Type> = None,
        strength!: GCWriteStrength = GCWriteStrength.UNKNOWN, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): Option<LLVMValueRef> {
        let valueCGType = value.GetCGType() ?? return None
        let destCGType = dest.GetCGType() ?? return None
        let destElementCGType = destCGType.GetPointeeCGType() ?? return None
        if (!(valueCGType.GetOriginal().IsGeneric() && valueCGType.GetSize().isNone() &&
            destElementCGType.GetOriginal().IsGeneric() && destElementCGType.GetSize().isNone())) {
            return None
        }

        let rawValue = value.GetRawValue()
        let rawDest = dest.GetRawValue()
        if (GetTrackedBasePtr(rawDest).isSome()) {
            return None
        }
        let destTy = destElementCGType.GetOriginal()
        let typeInfoTy = boxType ?? destTy
        let typeInfo = CreateTypeInfo(typeInfoTy)
        let managedBase = GetTrackedManagedBase(rawDest)
        let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
        let rawDestType = unsafe { LLVMTypeOf(rawDest) }
        let rawDestAddrSpace = if (!rawDestType.isNull() && unsafe { LLVMGetTypeKind(rawDestType) } == LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(rawDestType) }
        } else {
            0u32
        }
        let genericDest = CreateBitCast(rawDest, unsafe { LLVMPointerType(i8PtrTy1, rawDestAddrSpace) },
            name: "generic.store.dest")
        let genericSize = if (managedBase.isSome()) { GetSize32(typeInfoTy, valueCGType) } else { LLVMNullValue() }
        let blockNames = ArrayList<String>()
        blockNames.add("handle_store_ref")
        blockNames.add("handle_store_non_ref")
        blockNames.add("store_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return Some(LLVMNullValue())
        }
        let baseTypeInfoTy = typeInfoTy.StripAllRefs()
        if (baseTypeInfoTy.IsGeneric()) {
            CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfoTy), blocks[0], blocks[1])
        } else if (CGType.GetOrCreate(cgMod, baseTypeInfoTy).IsReference()) {
            CreateBr(blocks[0])
        } else {
            CreateBr(blocks[1])
        }

        SetInsertPoint(blocks[0])
        if (let Some(baseObject) <- managedBase) {
            CallGCWrite(rawValue, baseObject, rawDest, strength, writeKind: writeKind)
        } else {
            CreateStore(rawValue, genericDest)
        }
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        if (let Some(baseObject) <- managedBase) {
            CallGCWriteGeneric(baseObject, rawDest, rawValue, genericSize, writeKind: writeKind)
        } else {
            let destStorage = if (dest.IsSRetArg() && IsLLVMArgument(rawDest)) {
                CreateLoad(destElementCGType.GetLLVMType(), rawDest, name: "generic.store.sret")
            } else {
                let tmp = CallAllocaGenericWithTypeInfo(typeInfoTy, typeInfo)
                CreateStore(tmp, genericDest)
                tmp
            }
            CallAssignGeneric(destStorage, rawValue, typeInfo, isLocal: typeInfoTy.IsLocalRegion())
        }
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return Some(LLVMNullValue())
    }

    public func StoreGenericMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        baseTy: Type, fieldTy: Option<Type>): LLVMValueRef {
        let valueCGType = value.GetCGType() ?? return LLVMNullValue()
        let valueTy = valueCGType.GetOriginal().StripAllRefs()
        let rawValue = value.GetRawValue()
        let typeInfo = GetGenericFieldTypeInfo(baseTy, fieldTy) ?? CreateTypeInfo(valueTy)
        let source = if (valueCGType.GetSize().isSome() && !valueCGType.IsReference()) {
            let tmp = CallAllocaGenericWithTypeInfo(valueTy, typeInfo)
            StoreValueToObjectPayload(tmp, rawValue, valueTy)
            tmp
        } else {
            rawValue
        }
        let blockNames = ArrayList<String>()
        blockNames.add("gcwrite_ref")
        blockNames.add("gcwrite_non_ref")
        blockNames.add("gcwrite_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfo), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        CallGCWrite(source, baseObject, dest, GCWriteStrength.UNKNOWN)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        CallGCWriteGeneric(baseObject, dest, source, GetSize32(valueTy, valueCGType))
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return LLVMNullValue()
    }

    public func LoadGenericFieldValue(baseObject: LLVMValueRef, source: LLVMValueRef, elementType: CGType,
        baseTy: Type, fieldTy: Option<Type>): LLVMValueRef {
        let valueTy = elementType.GetOriginal().StripAllRefs()
        let typeInfo = GetGenericFieldTypeInfo(baseTy, fieldTy) ?? CreateTypeInfo(valueTy)
        let blockNames = ArrayList<String>()
        blockNames.add("handle_load_ref")
        blockNames.add("handle_load_non_ref")
        blockNames.add("load_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(typeInfo), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        let refValue = CallGCReadRef(baseObject, source)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        let size = GetLayoutSize32ForAllocaGeneric(elementType, typeInfo)
        let value = CallAllocaGenericWithTypeInfoAndSize(valueTy, typeInfo, size)
        CallGCReadGeneric(value, baseObject, source, size)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        let phi = CreatePHI(elementType.GetLLVMType(), name: "load.generic")
        let values = ArrayList<LLVMValueRef>()
        values.add(refValue)
        values.add(value)
        let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
        incomingBlocks.add(blocks[0])
        incomingBlocks.add(blocks[1])
        AddIncoming(phi, values, incomingBlocks)
        return phi
    }

    private func GetGenericFieldTypeInfo(baseTy: Type, fieldTy: Option<Type>): Option<LLVMValueRef> {
        let genericFieldTy = (fieldTy ?? return None).StripAllRefs()
        if (!genericFieldTy.IsGeneric()) {
            return None
        }
        let customTy = (baseTy.StripAllRefs() as CustomType) ?? return None
        var idx: Int64 = 0
        for (arg in customTy.GetGenericArgs()) {
            if (arg.StripAllRefs().IsEqual(genericFieldTy)) {
                return Some(GetTypeInfoFromTypeInfoArgs(CreateTypeInfo(customTy), idx))
            }
            idx++
        }
        return None
    }

    private func IsLLVMArgument(value: LLVMValueRef): Bool {
        return !value.isNull() && !unsafe { LLVMIsAArgument(value) }.isNull()
    }

    // ZGC uncolored local roots: the storage owner determines the load kind.
    // A field of an sret/local aggregate is still stack storage after GEP/casts.
    public func IsPlainLocalReferenceAddress(address: LLVMValueRef): Bool {
        var base = address
        while (!base.isNull()) {
            if (!unsafe { LLVMIsAAllocaInst(base) }.isNull()) {
                return true
            }
            // By-reference value arguments are native ABI storage, including
            // String/Array records passed by pointer. Their oop fields are plain.
            if (!unsafe { LLVMIsAArgument(base) }.isNull() &&
                unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(base)) } == 0u32) {
                return true
            }
            if (!unsafe { LLVMIsAGetElementPtrInst(base) }.isNull() ||
                !unsafe { LLVMIsABitCastInst(base) }.isNull() ||
                !unsafe { LLVMIsAAddrSpaceCastInst(base) }.isNull()) {
                base = unsafe { LLVMGetOperand(base, 0u32) }
            } else {
                return false
            }
        }
        return false
    }

    private func TrackBasePtr(value: LLVMValueRef, baseObject: LLVMValueRef): Unit {
        if (value.isNull()) {
            return
        }
        GetCGContext().SetBasePtr(value, baseObject)
    }

    public func GetTrackedBasePtr(value: LLVMValueRef): Option<LLVMValueRef> {
        if (value.isNull()) {
            return None
        }
        return GetCGContext().GetBasePtrOf(value)
    }

    internal func GetPointerAddressSpace(value: LLVMValueRef): Option<UInt32> {
        let valueType = unsafe { LLVMTypeOf(value) }
        if (valueType.isNull() || unsafe { LLVMGetTypeKind(valueType) } != 12) {
            return None
        }
        return Some(unsafe { LLVMGetPointerAddressSpace(valueType) })
    }

    private func DirectCallOrInvokeCalleeName(value: LLVMValueRef): String {
        if (value.isNull()) {
            return ""
        }
        if (unsafe { LLVMIsACallInst(value) }.isNull() && unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            return ""
        }
        let callee = unsafe { LLVMGetCalledValue(value) }
        if (callee.isNull() || unsafe { LLVMIsAFunction(callee) }.isNull()) {
            return ""
        }
        return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
    }

    // Strip same-address-space BitCast/GEP pointer offsets without ever crossing AddrSpaceCast or IntToPtr.
    private func StripSameAddrSpacePointerOffsets(value: LLVMValueRef, expectedAS: UInt32): LLVMValueRef {
        var current = value
        var steps: Int64 = 0
        while (!current.isNull() && steps < 32) {
            if ((GetPointerAddressSpace(current) ?? UInt32.Max) != expectedAS) {
                return LLVMNullValue()
            }
            if (!unsafe { LLVMIsAGlobalVariable(current) }.isNull()) {
                return current
            }
            if (!unsafe { LLVMIsABitCastInst(current) }.isNull() ||
                !unsafe { LLVMIsAGetElementPtrInst(current) }.isNull()) {
                current = unsafe { LLVMGetOperand(current, 0u32) }
                steps++
                continue
            }
            if (!unsafe { LLVMIsAConstant(current) }.isNull() && unsafe { LLVMGetNumOperands(current) } >= 1) {
                let op0 = unsafe { LLVMGetOperand(current, 0u32) }
                if (!op0.isNull() && (GetPointerAddressSpace(op0) ?? UInt32.Max) == expectedAS) {
                    let curStripped = unsafe { LLVMSelfhostStripInBoundsOffsets(current) }
                    let op0Stripped = unsafe { LLVMSelfhostStripInBoundsOffsets(op0) }
                    if (!curStripped.isNull() && curStripped.toUIntNative() == op0Stripped.toUIntNative()) {
                        current = op0
                        steps++
                        continue
                    }
                }
            }
            break
        }
        if (current.isNull() || (GetPointerAddressSpace(current) ?? UInt32.Max) != expectedAS) {
            return LLVMNullValue()
        }
        return current
    }

    // Prove that a `llvm.cj.gcread.static.ref(slotPtr)` slot originates from an actual AS0 GlobalVariable
    // (rejecting arbitrary fallback pointers from generic loads such as IRBuilder.cj:1249).
    private func IsProvenGlobalStaticSlot(slotPtr: LLVMValueRef): Bool {
        let base = StripSameAddrSpacePointerOffsets(slotPtr, 0u32)
        return !base.isNull() && !unsafe { LLVMIsAGlobalVariable(base) }.isNull()
    }

    // Tier A: Positive, fail-closed proof that `value` is a globally escaped GC-managed heap root
    // (static global ref from a proven GlobalVariable slot, or weakref/gcread.ref where BOTH owner
    // operand 0 and the stripped field slot base of operand 1 are proven Tier A). Such references cannot
    // hold stack-promoted PEA objects (CJPartialEscapeAnalysis.cpp:594-609) or @local! objects,
    // so chaining gcread.ref through them preserves managed-heap provenance.
    private func IsProvenGlobalEscapedHeapBaseRec(value: LLVMValueRef, active: HashSet<UIntNative>,
        memo: HashMap<UIntNative, Bool>): Bool {
        if (value.isNull() || (GetPointerAddressSpace(value) ?? 0u32) != 1u32) {
            return false
        }
        let key = value.toUIntNative()
        if (let Some(cached) <- memo.get(key)) {
            return cached
        }
        if (active.size >= 32 || memo.size >= 64 || !active.add(key)) {
            return false
        }
        var proven = false
        if (!unsafe { LLVMIsAConstant(value) }.isNull() ||
            !unsafe { LLVMIsAAllocaInst(value) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(value) }.isNull() ||
            !unsafe { LLVMIsAArgument(value) }.isNull() ||
            (!unsafe { LLVMIsAInstruction(value) }.isNull() &&
                unsafe { LLVMGetInstructionOpcode(value) } == 40)) {
            proven = false
        } else if (!unsafe { LLVMIsACallInst(value) }.isNull() || !unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            let calleeName = DirectCallOrInvokeCalleeName(value)
            if (calleeName == GCREAD_STATIC_REF_INTRINSIC_NAME) {
                proven = unsafe { LLVMGetNumOperands(value) } >= 1 &&
                    IsProvenGlobalStaticSlot(unsafe { LLVMGetOperand(value, 0u32) })
            } else if (calleeName == "llvm.cj.gcread.ref" ||
                calleeName == GCREAD_WEAK_REF_INTRINSIC_NAME) {
                if (unsafe { LLVMGetNumOperands(value) } >= 2) {
                    let ownerOp = unsafe { LLVMGetOperand(value, 0u32) }
                    let slotBase = StripSameAddrSpacePointerOffsets(unsafe { LLVMGetOperand(value, 1u32) }, 1u32)
                    proven = !slotBase.isNull() &&
                        IsProvenGlobalEscapedHeapBaseRec(ownerOp, active, memo) &&
                        IsProvenGlobalEscapedHeapBaseRec(slotBase, active, memo)
                }
            }
        } else if (!unsafe { LLVMIsABitCastInst(value) }.isNull()) {
            proven = IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 0u32) }, active, memo)
        } else if (!unsafe { LLVMIsASelectInst(value) }.isNull()) {
            proven = IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 1u32) }, active, memo) &&
                IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetOperand(value, 2u32) }, active, memo)
        } else if (!unsafe { LLVMIsAPHINode(value) }.isNull()) {
            let count = unsafe { LLVMCountIncoming(value) }
            if (count > 0u32) {
                var allProven = true
                var idx: UInt32 = 0u32
                while (idx < count) {
                    if (!IsProvenGlobalEscapedHeapBaseRec(unsafe { LLVMGetIncomingValue(value, idx) }, active, memo)) {
                        allProven = false
                        break
                    }
                    idx++
                }
                proven = allProven
            }
        }
        active.remove(key)
        memo[key] = proven
        return proven
    }

    // Tier B: Positive, fail-closed proof that `value` addresses a GC-managed heap object for direct
    // slot metadata `!cj.heap.slot` (ZGC zBarrierSetC2.cpp:342,362; LLVM CJBarrierLowering.cpp:877,920-928;
    // CJPartialEscapeAnalysis.cpp:594-609).
    // - Function `Argument` values ALWAYS fail closed: callers may pass PEA stack-promoted closures/objects
    //   (`alloca + addrspacecast`), `@local!` allocations, or globals across the call boundary where callee
    //   `CJBarrierLowering` cannot see the caller's `AllocaInst`.
    // - Same-function `MALLOC_*` allocations are proven for direct field accesses only (if PEA later stack-promotes
    //   them in the same function, `CJBarrierLowering.cpp:925` `hasProvenNonHeapDestination` intercepts the
    //   `AllocaInst`); `gcread.ref`/`gcread.weakref`/`gcread.static.ref` delegate to Tier A (single source of truth),
    //   requiring proven global static slots and matching owner+slot provenance.
    internal func IsProvenManagedHeapBase(value: LLVMValueRef): Bool {
        let managedActive = HashSet<UIntNative>()
        let managedMemo = HashMap<UIntNative, Bool>()
        let globalActive = HashSet<UIntNative>()
        let globalMemo = HashMap<UIntNative, Bool>()
        return IsProvenManagedHeapBaseRec(value, managedActive, managedMemo, globalActive, globalMemo)
    }

    private func IsProvenManagedHeapBaseRec(value: LLVMValueRef, active: HashSet<UIntNative>,
        memo: HashMap<UIntNative, Bool>, globalActive: HashSet<UIntNative>,
        globalMemo: HashMap<UIntNative, Bool>): Bool {
        if (value.isNull() || (GetPointerAddressSpace(value) ?? 0u32) != 1u32) {
            return false
        }
        let key = value.toUIntNative()
        if (let Some(cached) <- memo.get(key)) {
            return cached
        }
        if (active.size >= 32 || memo.size >= 64 || !active.add(key)) {
            return false
        }
        var proven = false
        if (!unsafe { LLVMIsAConstant(value) }.isNull() ||
            !unsafe { LLVMIsAAllocaInst(value) }.isNull() ||
            !unsafe { LLVMIsAAddrSpaceCastInst(value) }.isNull() ||
            !unsafe { LLVMIsAArgument(value) }.isNull() ||
            (!unsafe { LLVMIsAInstruction(value) }.isNull() &&
                unsafe { LLVMGetInstructionOpcode(value) } == 40)) {
            proven = false
        } else if (!unsafe { LLVMIsACallInst(value) }.isNull() || !unsafe { LLVMIsAInvokeInst(value) }.isNull()) {
            let calleeName = DirectCallOrInvokeCalleeName(value)
            if (calleeName == MALLOC_OBJECT_INTRINSIC_NAME ||
                calleeName == MALLOC_ARRAY_INTRINSIC_NAME ||
                calleeName == MALLOC_ARRAY_GENERIC_INTRINSIC_NAME) {
                proven = true
            } else if (calleeName == GCREAD_STATIC_REF_INTRINSIC_NAME ||
                calleeName == GCREAD_WEAK_REF_INTRINSIC_NAME ||
                calleeName == "llvm.cj.gcread.ref") {
                proven = IsProvenGlobalEscapedHeapBaseRec(value, globalActive, globalMemo)
            }
        } else if (!unsafe { LLVMIsABitCastInst(value) }.isNull()) {
            proven = IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 0u32) }, active, memo,
                globalActive, globalMemo)
        } else if (!unsafe { LLVMIsASelectInst(value) }.isNull()) {
            proven = IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 1u32) }, active, memo,
                globalActive, globalMemo) &&
                IsProvenManagedHeapBaseRec(unsafe { LLVMGetOperand(value, 2u32) }, active, memo,
                    globalActive, globalMemo)
        } else if (!unsafe { LLVMIsAPHINode(value) }.isNull()) {
            let count = unsafe { LLVMCountIncoming(value) }
            if (count > 0u32) {
                var allProven = true
                var idx: UInt32 = 0u32
                while (idx < count) {
                    if (!IsProvenManagedHeapBaseRec(unsafe { LLVMGetIncomingValue(value, idx) }, active, memo,
                        globalActive, globalMemo)) {
                        allProven = false
                        break
                    }
                    idx++
                }
                proven = allProven
            }
        }
        active.remove(key)
        memo[key] = proven
        return proven
    }

    internal func IsStaticHeapClassOrRawArrayType(chirTy: Type): Bool {
        if (chirTy.IsModal()) {
            return false
        }
        let baseTy = DeRef(chirTy)
        if (baseTy.IsModal()) {
            return false
        }
        if (let Some(classTy) <- (baseTy as ClassType)) {
            return !classTy.GetClassDef().IsInterface()
        }
        return baseTy.IsRawArray()
    }

    private func IsConstantOwner(value: LLVMValueRef, bits: UInt64): Bool {
        if (value.isNull()) {
            return bits == 0u64
        }
        if (!unsafe { LLVMIsAConstantPointerNull(value) }.isNull()) {
            return bits == 0u64
        }
        return false
    }

    private func IsStackPlainOwner(value: LLVMValueRef): Bool {
        return IsConstantOwner(value, 0u64)
    }

    public func GetTrackedManagedBase(value: LLVMValueRef): Option<LLVMValueRef> {
        if (IsPlainLocalReferenceAddress(value) || IsStackPlainOwner(value)) {
            return None
        }
        let baseObject = GetTrackedBasePtr(value) ?? return None
        if (IsStackPlainOwner(baseObject) || IsConstantOwner(baseObject, 1u64)) {
            return None
        }
        if ((GetPointerAddressSpace(baseObject) ?? 0u32) == 1u32) {
            return Some(baseObject)
        }
        return None
    }

    public func TryCreateManagedMemberStore(value: CGValue, dest: CGValue,
        strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): Option<LLVMValueRef> {
        let baseObject = GetTrackedManagedBase(dest.GetRawValue()) ?? return None
        let valueCGType = value.GetCGType() ?? return None
        let destCGType = dest.GetCGType() ?? return None
        let destElementCGType = destCGType.GetPointeeCGType() ?? return None
        if (destElementCGType.GetSize().isNone()) {
            return Some(StoreUnknownSizeManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType,
                destElementCGType, strength, writeKind: writeKind))
        }
        if (valueCGType.IsStructPtrType()) {
            return Some(StoreStructManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType))
        }
        if (IsVArrayPtrValue(valueCGType) && destElementCGType.IsVArrayType()) {
            return Some(StoreVArrayManagedMemberValue(baseObject, dest.GetRawValue(), value, valueCGType))
        }
        if (valueCGType.IsReference() || IsOptionLikeRefValue(valueCGType)) {
            return Some(CallGCWrite(value.GetRawValue(), baseObject, dest.GetRawValue(), strength, writeKind: writeKind))
        }
        return None
    }

    private func StoreUnknownSizeManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: CGType, destElementCGType: CGType, strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let destTy = destElementCGType.GetOriginal()
        let blockNames = ArrayList<String>()
        blockNames.add("gcwrite_ref")
        blockNames.add("gcwrite_non_ref")
        blockNames.add("gcwrite_exit")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 3) {
            return LLVMNullValue()
        }
        let size = GetSize_32(valueCGType.GetOriginal())
        CreateCondBr(CreateTypeInfoIsReferenceCall(destTy), blocks[0], blocks[1])

        SetInsertPoint(blocks[0])
        CallGCWrite(value.GetRawValue(), baseObject, dest, strength, writeKind: writeKind)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[1])
        CallGCWriteGeneric(baseObject, dest, value.GetRawValue(), size, writeKind: writeKind)
        CreateBr(blocks[2])

        SetInsertPoint(blocks[2])
        return LLVMNullValue()
    }

    private func StoreStructManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: CGType): LLVMValueRef {
        let structCGType = valueCGType.GetPointeeCGType() ?? return CreateStore(value.GetRawValue(), dest)
        let structType = structCGType.GetLLVMType()
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(structType), 0)
        }
        if (IsTypeContainsRef(structType)) {
            return CallGCWriteAgg(structType, ArrayList<LLVMValueRef>([baseObject, dest, value.GetRawValue(), size]))
        }
        CopyNativeAggregate(structType, value.GetRawValue(), dest)
        return LLVMNullValue()
    }

    private func StoreVArrayManagedMemberValue(baseObject: LLVMValueRef, dest: LLVMValueRef, value: CGValue,
        valueCGType: CGType): LLVMValueRef {
        let varrayCGType = valueCGType.GetPointeeCGType() ?? return CreateStore(value.GetRawValue(), dest)
        let varrayType = varrayCGType.GetLLVMType()
        let size = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(varrayType), 0)
        }
        if (IsTypeContainsRef(varrayType)) {
            return CallGCWriteAgg(varrayCGType.GetLayoutType(),
                ArrayList<LLVMValueRef>([baseObject, dest, value.GetRawValue(), size]))
        }
        CopyNativeAggregate(varrayType, value.GetRawValue(), dest)
        return LLVMNullValue()
    }

    internal func ReadManagedAggregateSourceIfNeeded(source: LLVMValueRef, structType: LLVMTypeRef,
        size: LLVMValueRef, sourceBase!: Option<LLVMValueRef> = None): LLVMValueRef {
        let sourceRoot = unsafe { LLVMSelfhostStripInBoundsOffsets(source) }
        let isGlobal = !unsafe { LLVMIsAGlobalVariable(sourceRoot) }.isNull()
        if (isGlobal) {
            if (unsafe { LLVMIsGlobalConstant(sourceRoot) } != 0) {
                return source
            }
        } else if ((GetPointerAddressSpace(source) ?? 0u32) != 1u32 || IsPlainLocalReferenceAddress(source)) {
            return source
        }
        let tempType = if (unsafe { LLVMGetTypeKind(structType) } == LLVM_STRUCT_TYPE_KIND) {
            structType
        } else {
            // CJ IR requires a struct stack root for arrays that contain references.
            CreateAnonymousStructType(ArrayList<LLVMTypeRef>([structType]))
        }
        let temp = CreateEntryAlloca(tempType, name: "gcwrite.agg.tmp")
        // The native CJ IR verifier requires cj.memset on struct roots.
        if (!GetCGContext().GetCompileOptions().target.IsWasm()) {
            CreateCJMemSetStructWith0(temp)
        }
        let address = CreateBitCast(temp, unsafe { LLVMPointerType(structType, 0u32) })
        if (isGlobal) {
            CallGCReadStaticAgg(structType, ArrayList<LLVMValueRef>([address, source, size]))
        } else {
            let base = sourceBase ?? GetTrackedManagedBase(source) ?? source
            CallGCReadAgg(structType, ArrayList<LLVMValueRef>([address, base, source, size]))
        }
        return address
    }

    private func IsVArrayPtrValue(cgType: CGType): Bool {
        if (!cgType.IsPointerType()) {
            return false
        }
        let elementType = cgType.GetPointeeCGType() ?? return false
        return elementType.IsVArrayType()
    }

    private func PropagateBasePtr(source: LLVMValueRef, result: LLVMValueRef): Unit {
        if (source.isNull() || result.isNull()) {
            return
        }
        if (let Some(baseObject) <- GetTrackedBasePtr(source)) {
            TrackBasePtr(result, baseObject)
            return
        }
        if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32) {
            TrackBasePtr(result, source)
        }
    }

    // baseprop: multi-operand join (PHI/select). Same base → attach; conflicting managed bases → ICE.
    private func PropagateBasePtrFromOperands(result: LLVMValueRef, operands: ArrayList<LLVMValueRef>): Unit {
        if (result.isNull() || operands.isEmpty()) {
            return
        }
        var commonBase = LLVMNullValue()
        var hasBase = false
        for (operand in operands) {
            if (operand.isNull()) {
                continue
            }
            if (let Some(basePtr) <- GetTrackedBasePtr(operand)) {
                if (!hasBase) {
                    commonBase = basePtr
                    hasBase = true
                } else if (commonBase.toUIntNative() != basePtr.toUIntNative()) {
                    let managedConflict =
                        (GetPointerAddressSpace(commonBase) ?? 0u32) == 1u32 ||
                        (GetPointerAddressSpace(basePtr) ?? 0u32) == 1u32
                    if (managedConflict) {
                        InternalError(
                            "baseprop: PHI/select operands carry conflicting managed basePtr")
                    }
                    return
                }
            }
        }
        if (hasBase) {
            TrackBasePtr(result, commonBase)
        }
    }

    public func CreateMemSet(pointer: LLVMValueRef, value: LLVMValueRef, len: LLVMValueRef,
        align!: UInt32 = 0u32): LLVMValueRef {
        let _ = align
        return unsafe { LLVMBuildMemSet(builder.raw, pointer, value, len, GetAddressAlignment(pointer)) }
    }

    public func CreateMemCpy(dest: LLVMValueRef, _: UInt32, src: LLVMValueRef, _: UInt32,
        size: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildMemCpy(builder.raw, dest, GetAddressAlignment(dest),
            src, GetAddressAlignment(src), size) }
    }

    public func CreateMemMove(dest: LLVMValueRef, _: UInt32, src: LLVMValueRef, _: UInt32,
        size: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildMemMove(builder.raw, dest, GetAddressAlignment(dest),
            src, GetAddressAlignment(src), size) }
    }

    // A fresh Wasm box has an eight-byte header on a four-byte-pointer machine.
    // Initialize its fields from native storage, applying the ordinary strong
    // barrier to each managed reference before publishing the object.
    private func InitializeWasmBox(ty: LLVMTypeRef, source: LLVMValueRef, box: LLVMValueRef,
        payload: LLVMValueRef): Bool {
        if (!GetCGContext().GetCompileOptions().target.IsWasm() ||
            unsafe { LLVMGetTypeKind(ty) } != LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsOpaqueStruct(ty) } != 0 || !IsTypeContainsRef(ty) ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32) {
            return false
        }
        CopyAggregateTyped(ty, source, payload, owner: box)
        return true
    }

    func TryFillFreshArrayElement(layout: LLVMTypeRef, array: LLVMValueRef, destination: LLVMValueRef,
        source: LLVMValueRef): Bool {
        let options = GetCGContext().GetCompileOptions()
        if ((options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3) ||
            options.enableCompileDebug || !GetCGContext().IsProvenHeapSlot(destination) ||
            unsafe { LLVMGetTypeKind(layout) } != LLVM_STRUCT_TYPE_KIND ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32 ||
            unsafe { LLVMIsAAllocaInst(source) }.isNull() ||
            unsafe { LLVMGetAllocatedType(source) }.toUIntNative() != layout.toUIntNative() ||
            cgMod.GetTypeSize(layout) > 64u64 || !IsTypeContainsRef(layout) || !HasScalarFillFields(layout)) {
            return false
        }
        CopyAggregateTyped(layout, source, destination, owner: array, fresh: true)
        return true
    }

    private func HasScalarFillFields(layout: LLVMTypeRef): Bool {
        let count = unsafe { LLVMCountStructElementTypes(layout) }
        for (index in 0u32..count) {
            let field = unsafe { LLVMStructGetTypeAtIndex(layout, index) }
            let kind = unsafe { LLVMGetTypeKind(field) }
            if (cgMod.GetTypeSize(field) == 0u64 || kind == LLVM_ARRAY_TYPE_KIND ||
                kind == LLVM_VECTOR_TYPE_KIND || kind == LLVM_SCALABLE_VECTOR_TYPE_KIND) {
                return false
            }
            if (kind == LLVM_STRUCT_TYPE_KIND && !HasScalarFillFields(field)) { return false }
        }
        return true
    }

    private func CopyAggregateTyped(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef, owner!: LLVMValueRef = LLVMNullValue(), fresh!: Bool = false): Unit {
        let kind = unsafe { LLVMGetTypeKind(aggregateType) }
        if (kind == LLVM_STRUCT_TYPE_KIND) {
            CJC_ASSERT(unsafe { LLVMIsOpaqueStruct(aggregateType) } == 0)
            let fieldCount = unsafe { LLVMCountStructElementTypes(aggregateType) }
            var index = 0u32
            while (index < fieldCount) {
                let fieldType = unsafe { LLVMStructGetTypeAtIndex(aggregateType, index) }
                let sourceField = CreateStructGEP(aggregateType, source, index, name: "typed.copy.src.field")
                let destinationField = CreateStructGEP(
                    aggregateType, destination, index, name: "typed.copy.dst.field")
                CopyAggregateTyped(fieldType, sourceField, destinationField, owner: owner, fresh: fresh)
                index++
            }
            return
        }
        if (kind == LLVM_ARRAY_TYPE_KIND) {
            let elementType = unsafe { LLVMGetElementType(aggregateType) }
            let elementCount = unsafe { LLVMGetArrayLength(aggregateType) }
            var index = 0u32
            while (index < elementCount) {
                let indices = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(Int64(index))])
                let sourceElement = CreateInBoundsGEP(
                    aggregateType, source, indices, name: "typed.copy.src.element")
                let destinationElement = CreateInBoundsGEP(
                    aggregateType, destination, indices, name: "typed.copy.dst.element")
                CopyAggregateTyped(elementType, sourceElement, destinationElement, owner: owner, fresh: fresh)
                index++
            }
            return
        }
        var leaf = LLVMNullValue()
        try (nameCString = InstructionName("typed.copy.leaf")) {
            leaf = unsafe { LLVMBuildLoad2(builder.raw, aggregateType, source, nameCString.value) }
        }
        SetMemoryAlignment(leaf, source)
        if (!owner.isNull() && kind == LLVM_POINTER_TYPE_KIND && unsafe { LLVMGetPointerAddressSpace(aggregateType) } == 1u32) {
            if (fresh) {
                // Each element is visited once before the array is published. A
                // null source leaves the existing null slot and needs no barrier.
                let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["arr.init.write.ref", "arr.init.next.field"]))
                let nonNull = CreateICmp(LLVMIntPredicate.NE, leaf, unsafe { LLVMConstNull(aggregateType) })
                CreateCondBr(nonNull, blocks[0], blocks[1])
                SetInsertPoint(blocks[0])
                GetCGContext().MarkProvenHeapSlot(destination)
                CallGCWrite(leaf, owner, destination, GCWriteStrength.STRONG)
                CreateBr(blocks[1])
                SetInsertPoint(blocks[1])
            } else {
                CallGCWrite(leaf, owner, destination, GCWriteStrength.STRONG)
            }
        } else {
            let _ = CreateStore(leaf, destination)
        }
    }

    // Keep managed addresses and unconstrained native aliases on the typed
    // leaf path. This complete no-ref result copy has two distinct owners:
    // a local entry alloca and the current function's typed noalias sret.
    private func TryCopyNativeResultAggregate(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef): Bool {
        if (unsafe { LLVMGetTypeKind(aggregateType) } != LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsOpaqueStruct(aggregateType) } != 0 || IsTypeContainsRef(aggregateType) ||
            (LLVMCStringToString(unsafe { LLVMGetStructName(aggregateType) }) ?? "").isEmpty() ||
            (GetPointerAddressSpace(source) ?? 1u32) != 0u32 ||
            (GetPointerAddressSpace(destination) ?? 1u32) != 0u32 ||
            unsafe { LLVMIsAAllocaInst(source) }.isNull()) {
            return false
        }
        if (unsafe { LLVMGetAllocatedType(source) }.toUIntNative() != aggregateType.toUIntNative()) {
            return false
        }
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (unsafe { LLVMGetInstructionParent(source) }.toUIntNative() !=
            unsafe { LLVMGetEntryBasicBlock(currentFunction) }.toUIntNative() ||
            unsafe { LLVMCountParams(currentFunction) } == 0u32 ||
            unsafe { LLVMGetParam(currentFunction, 0u32) }.toUIntNative() != destination.toUIntNative() ||
            !HasAttributeAtIndex(currentFunction, 1u32, "noalias") ||
            (GetTypeAttributeValueAtIndex(currentFunction, 1u32, "sret") ?? LLVMNullType()).toUIntNative() !=
                aggregateType.toUIntNative() ||
            HasAttributeAtIndex(currentFunction, 1u32, "byval")) {
            return false
        }
        let count = unsafe { LLVMGetOperand(source, 0u32) }
        if (unsafe { LLVMSelfhostIsConstantInt(count) } == 0 ||
            unsafe { LLVMConstIntGetZExtValue(count) } != 1u64) {
            return false
        }
        let byteSize = cgMod.GetTypeSize(aggregateType)
        if (byteSize == 0u64) {
            return false
        }
        let size = unsafe { LLVMConstInt(GetSizetLLVMType(), byteSize, 0) }
        CallCopyNoRefStruct(aggregateType, destination, source, size)
        return true
    }

    public func CopyNativeAggregate(aggregateType: LLVMTypeRef, source: LLVMValueRef,
        destination: LLVMValueRef): Unit {
        CJC_ASSERT(!aggregateType.isNull())
        let kind = unsafe { LLVMGetTypeKind(aggregateType) }
        CJC_ASSERT(kind == LLVM_STRUCT_TYPE_KIND || kind == LLVM_ARRAY_TYPE_KIND)
        if (TryCopyNativeResultAggregate(aggregateType, source, destination)) {
            return
        }
        // CJNativeIRBuilder.cpp:837-847 copies the bytes at these addresses.
        // Debug boxing may cast an object payload to pointer-to-argument type
        // (IRBuilder.cpp:379-385); that does not add a slot to dereference.
        // Our typed copy needs aggregate pointers for GEP, preserving each address.
        let sourceType = unsafe { LLVMPointerType(aggregateType, LLVMGetPointerAddressSpace(LLVMTypeOf(source))) }
        let destinationType = unsafe {
            LLVMPointerType(aggregateType, LLVMGetPointerAddressSpace(LLVMTypeOf(destination)))
        }
        let typedSource = CreateBitCast(source, sourceType, name: "typed.copy.source")
        let typedDestination = CreateBitCast(destination, destinationType, name: "typed.copy.destination")
        CopyAggregateTyped(aggregateType, typedSource, typedDestination)
    }

    private func IsCurrentLoadCTypeAggregate(): Bool {
        if (let Some(currentExpr) <- chirExpr) {
            if (let Some(result) <- currentExpr.Result()) {
                if (let Some(resultType) <- result.GetType()) {
                    return DeRef(resultType).SatisfyCType()
                }
            }
        }
        return false
    }

    public func CreateCJMemSetStructWith0(addr: LLVMValueRef): LLVMValueRef {
        let allocatedType = unsafe { LLVMGetAllocatedType(addr) }
        CJC_ASSERT(unsafe { LLVMGetTypeKind(allocatedType) } == LLVM_STRUCT_TYPE_KIND)
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let pointerType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let dest = CreateBitCast(addr, pointerType, name: "cj.memset.addr")
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(pointerType)
        let len = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(allocatedType), 0)
        }
        let align = GetAddressAlignment(dest)
        let zero = unsafe { LLVMConstInt(i8Type, 0u64, 0) }
        // CJSpecificOpt.cpp removes dead allocas initialized by cj.memset
        // before lowering the remaining calls to llvm.memset.
        let callee = GetOrInsertIntrinsicDeclaration(CJ_MEMSET_INTRINSIC_NAME, overloadedTypes)
        let memsetCall = if (callee.isNull()) {
            CreateMemSet(dest, zero, len, align: align)
        } else {
            let call = CreateCall(callee, unsafe { LLVMGlobalGetValueType(callee) },
                ArrayList<LLVMValueRef>([dest, zero, len, GetFalse()]))
            let attr = unsafe { LLVMCreateEnumAttribute(GetLLVMContext().raw, GetAttributeKind("align"), UInt64(align)) }
            unsafe { LLVMAddCallSiteAttribute(call, 1u32, attr) }
            call
        }
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return memsetCall
    }

    public func CreateMemsetStructWith0(addr: LLVMValueRef, allocatedType: LLVMTypeRef): LLVMValueRef {
        let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
        CJC_ASSERT(!currentBlock.isNull())
        let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        CJC_ASSERT(!currentFunction.isNull())
        let currentLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
        SetInsertPointToAllocas(currentFunction)
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(currentFunction) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        SetInsertPointBefore(terminator)

        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let pointerType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let dest = CreateBitCast(addr, pointerType, name: "memset.addr")
        let len = unsafe {
            LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(allocatedType), 0)
        }
        let align = cgMod.GetABITypeAlignment(allocatedType)
        let result = CreateMemSet(dest, unsafe { LLVMConstInt(i8Type, 0u64, 0) }, len, align: align)

        RestoreInsertPoint(currentBlock, currentInsertPoint)
        unsafe { LLVMSetCurrentDebugLocation2(builder.raw, currentLocation) }
        return result
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:899-921 IRBuilder2::CreateMemsetStructWith0.
    public func CreateMemsetStructWith0(addr: LLVMValueRef): LLVMValueRef {
        let allocatedType = unsafe { LLVMGetAllocatedType(addr) }
        CJC_ASSERT(unsafe { LLVMGetTypeKind(allocatedType) } == LLVM_STRUCT_TYPE_KIND)
        return CreateMemsetStructWith0(addr, allocatedType)
    }

    public func CreateBr(dest: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildBr(builder.raw, dest) }
    }

    public func CreateCondBr(cond: LLVMValueRef, trueBranch: LLVMBasicBlockRef, falseBranch: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCondBr(builder.raw, cond, trueBranch, falseBranch) }
    }

    public func AttachColdBranchWeights(branchInst: LLVMValueRef, trueIsCold: Bool): Unit {
        if (branchInst.isNull() || unsafe { LLVMSelfhostIsBranchInst(branchInst) == 0 ||
            LLVMGetNumSuccessors(branchInst) != 2 }) {
            return
        }
        let md = if (trueIsCold) {
            GetCGContext().GetColdTrueBranchWeightsMD()
        } else {
            GetCGContext().GetColdFalseBranchWeightsMD()
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), branchInst, "prof", md)
    }

    public func CreateSwitch(cond: LLVMValueRef, defaultDest: LLVMBasicBlockRef, caseCountHint: UInt32): LLVMValueRef {
        return unsafe { LLVMBuildSwitch(builder.raw, cond, defaultDest, caseCountHint) }
    }

    public func AddSwitchCase(switchValue: LLVMValueRef, caseValue: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
        unsafe { LLVMAddCase(switchValue, caseValue, dest) }
    }

    public func CreateICmp(predicate: LLVMIntPredicate, left: LLVMValueRef, right: LLVMValueRef,
        name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(predicate), left, right, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(predicate), left, right, nameCString.value) }
        }
        return result
    }

    public func CreateAnd(left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildAnd(builder.raw, left, right, EMPTY_CSTRING) }
    }

    public func CreateOr(left: LLVMValueRef, right: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildOr(builder.raw, left, right, EMPTY_CSTRING) }
    }

    public func CreateFCmpOLT(left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right, EMPTY_CSTRING)
            }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right,
                    nameCString.value)
            }
        }
        return result
    }

    public func CreateFCmpUNE(left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.UNE), left, right, EMPTY_CSTRING)
            }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.UNE), left, right,
                    nameCString.value)
            }
        }
        return result
    }

    public func CreateRetVoid(): LLVMValueRef {
        return unsafe { LLVMBuildRetVoid(builder.raw) }
    }

    public func CreateRet(value: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildRet(builder.raw, value) }
    }

    public func CreateEntryBasicBlock(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        return CreateEntryBasicBlockBeforeFirst(parent, name)
    }

    public func CreateBasicBlockAtEnd(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var result = LLVMNullBasicBlock()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { LLVMAppendBasicBlockInContext(GetLLVMContext().raw, parent, nameCString.value) }
        }
        return result
    }

    public func CreateEntryBasicBlockBeforeFirst(parent: LLVMValueRef, name: String): LLVMBasicBlockRef {
        var result = LLVMNullBasicBlock()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            let oldEntry = unsafe { LLVMGetFirstBasicBlock(parent) }
            if (oldEntry.isNull()) {
                result = unsafe { LLVMAppendBasicBlockInContext(GetLLVMContext().raw, parent, nameCString.value) }
            } else {
                result = unsafe { LLVMInsertBasicBlockInContext(GetLLVMContext().raw, oldEntry, nameCString.value) }
            }
        }
        return result
    }

    private func SetInsertPointToAllocas(currentFunction: LLVMValueRef): Unit {
        var entryBlock = unsafe { LLVMGetEntryBasicBlock(currentFunction) }
        if (!IsBasicBlockNamedAllocas(entryBlock)) {
            let allocaBlock = CreateEntryBasicBlock(currentFunction, "allocas")
            SetInsertPoint(allocaBlock)
            let savedLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
            CreateBr(entryBlock)
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, savedLocation) }
            entryBlock = allocaBlock
        }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        SetInsertPointBefore(terminator)
    }

    private func RestoreInsertPoint(block: LLVMBasicBlockRef, insertPoint: LLVMValueRef): Unit {
        if (insertPoint.isNull()) {
            unsafe { LLVMPositionBuilderAtEnd(builder.raw, block) }
        } else {
            unsafe { LLVMPositionBuilderBefore(builder.raw, insertPoint) }
        }
    }

    public func CreateAndInsertBasicBlock(name: String): LLVMBasicBlockRef {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return LLVMNullBasicBlock()
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return LLVMNullBasicBlock()
        }
        let inserted = CreateEntryBasicBlock(currentFunction, name)
        unsafe { LLVMMoveBasicBlockAfter(inserted, currentBlock) }
        return inserted
    }

    public func CreateAndInsertBasicBlocks(names: ArrayList<String>): ArrayList<LLVMBasicBlockRef> {
        let result = ArrayList<LLVMBasicBlockRef>()
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return result
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return result
        }
        var insertAfter = currentBlock
        for (name in names) {
            let created = CreateEntryBasicBlock(currentFunction, name)
            unsafe { LLVMMoveBasicBlockAfter(created, insertAfter) }
            result.add(created)
            insertAfter = created
        }
        return result
    }

    public func SetInsertPoint(block: LLVMBasicBlockRef): Unit {
        if (block.isNull()) {
            ClearInsertionPoint()
            return
        }
        unsafe { LLVMPositionBuilderAtEnd(builder.raw, block) }
    }

    public func SetInsertPoint(block: LLVMBasicBlockRef, insertPoint: LLVMValueRef): Unit {
        RestoreInsertPoint(block, insertPoint)
    }

    public func GetInsertBlock(): LLVMBasicBlockRef {
        return unsafe { LLVMGetInsertBlock(builder.raw) }
    }

    public func GetInsertFunction(): LLVMValueRef {
        let block = GetInsertBlock()
        if (block.isNull()) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetBasicBlockParent(block) }
    }

    public func SetInsertPointBefore(inst: LLVMValueRef): Unit {
        if (inst.isNull()) {
            ClearInsertionPoint()
            return
        }
        unsafe { LLVMPositionBuilderBefore(builder.raw, inst) }
    }

    public func SetInsertPointForPreparingTypeInfo(): Unit {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return
        }
        let firstBlock = unsafe { LLVMGetFirstBasicBlock(currentFunction) }
        if (firstBlock.isNull()) {
            return
        }
        let prepBlock = if (IsBasicBlockNamed(firstBlock, "prepTi")) {
            firstBlock
        } else if (IsBasicBlockNamed(firstBlock, "allocas")) {
            FindOrCreatePrepTiAfterAllocas(currentFunction, firstBlock)
        } else {
            let created = CreateEntryBasicBlock(currentFunction, "prepTi")
            SetInsertPoint(created)
            CreateBr(firstBlock)
            created
        }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(prepBlock) }
        if (terminator.isNull()) {
            SetInsertPoint(prepBlock)
        } else {
            SetInsertPointBefore(terminator)
        }
    }

    public func ClearInsertionPoint(): Unit {
        unsafe { LLVMClearInsertionPosition(builder.raw) }
    }

    public func CreateBinary(kind: ExprKind, left: LLVMValueRef, right: LLVMValueRef, name!: String = ""): LLVMValueRef {
        return CreateBinaryTyped(kind, left, right, None, None, name: name)
    }

    public func CreateBinaryTyped(kind: ExprKind, left: LLVMValueRef, right: LLVMValueRef,
        operandType: Option<Type>, resultType: Option<Type>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let compareType = if (operandType.isSome()) { operandType } else { resultType }
            if (IsFloatOperand(compareType)) {
                result = match (kind) {
                    case ExprKind.ADD => unsafe { LLVMBuildFAdd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.SUB => unsafe { LLVMBuildFSub(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MUL => unsafe { LLVMBuildFMul(builder.raw, left, right, nameCString.value) }
                    case ExprKind.DIV => unsafe { LLVMBuildFDiv(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MOD => unsafe { LLVMBuildFRem(builder.raw, left, right, nameCString.value) }
                    case ExprKind.EQUAL => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OEQ), left, right, nameCString.value) }
                    case ExprKind.NOTEQUAL => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.ONE), left, right, nameCString.value) }
                    case ExprKind.LT => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLT), left, right, nameCString.value) }
                    case ExprKind.LE => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OLE), left, right, nameCString.value) }
                    case ExprKind.GT => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OGT), left, right, nameCString.value) }
                    case ExprKind.GE => unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OGE), left, right, nameCString.value) }
                    case _ => LLVMNullValue()
                }
            } else {
                result = match (kind) {
                    case ExprKind.ADD => unsafe { LLVMBuildAdd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.SUB => unsafe { LLVMBuildSub(builder.raw, left, right, nameCString.value) }
                    case ExprKind.MUL => unsafe { LLVMBuildMul(builder.raw, left, right, nameCString.value) }
                    case ExprKind.DIV => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildUDiv(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildSDiv(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.MOD => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildURem(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildSRem(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.LSHIFT => unsafe { LLVMBuildShl(builder.raw, left, right, nameCString.value) }
                    case ExprKind.RSHIFT => if (IsUnsignedOperand(compareType)) {
                        unsafe { LLVMBuildLShr(builder.raw, left, right, nameCString.value) }
                    } else {
                        unsafe { LLVMBuildAShr(builder.raw, left, right, nameCString.value) }
                    }
                    case ExprKind.BITAND | ExprKind.AND => unsafe { LLVMBuildAnd(builder.raw, left, right, nameCString.value) }
                    case ExprKind.BITOR | ExprKind.OR => unsafe { LLVMBuildOr(builder.raw, left, right, nameCString.value) }
                    case ExprKind.BITXOR => unsafe { LLVMBuildXor(builder.raw, left, right, nameCString.value) }
                    case ExprKind.EQUAL => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(LLVMIntPredicate.EQ), left, right, nameCString.value) }
                    case ExprKind.NOTEQUAL => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(LLVMIntPredicate.NE), left, right, nameCString.value) }
                    case ExprKind.LT => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectLessThanPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.LE => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectLessEqualPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.GT => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectGreaterThanPredicate(compareType)), left, right, nameCString.value) }
                    case ExprKind.GE => unsafe { LLVMBuildICmp(builder.raw, LLVMIntPredicateValue(SelectGreaterEqualPredicate(compareType)), left, right, nameCString.value) }
                    case _ => LLVMNullValue()
                }
            }
        }
        return result
    }

    public func CreateUnary(kind: ExprKind, value: LLVMValueRef, name!: String = ""): LLVMValueRef {
        return CreateUnaryTyped(kind, value, None, name: name)
    }

    public func CreateUnaryTyped(kind: ExprKind, value: LLVMValueRef, operandType: Option<Type>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = match (kind) {
                case ExprKind.NEG => if (IsFloatOperand(operandType)) {
                    unsafe { LLVMBuildFNeg(builder.raw, value, nameCString.value) }
                } else {
                    unsafe { LLVMBuildNeg(builder.raw, value, nameCString.value) }
                }
                case ExprKind.NOT | ExprKind.BITNOT => unsafe { LLVMBuildNot(builder.raw, value, nameCString.value) }
                case _ => LLVMNullValue()
            }
        }
        return result
    }

    public func CreateNullValue(ty: Type): LLVMValueRef {
        let cgType = CGType.GetOrCreate(cgMod, ty)
        let llvmTy = cgType.GetLLVMType()
        if (GetInsertBlock().isNull()) {
            return unsafe { LLVMConstNull(llvmTy) }
        }
        if (cgType.GetSize().isNone()) {
            let typeInfo = CreateTypeInfo(ty)
            return CallAllocaGenericWithTypeInfoAndSize(ty, typeInfo, GetLayoutSize_32(ty))
        }
        if (ty.IsUnit()) {
            return cgMod.GenerateUnitTypeValue()
        }
        let llvmKind = unsafe { LLVMGetTypeKind(llvmTy) }
        if (llvmKind == LLVM_STRUCT_TYPE_KIND) {
            let allocaInst = CreateEntryAlloca(llvmTy)
            if (!IsTypeContainsRef(llvmTy)) {
                CreateMemsetStructWith0(allocaInst)
            }
            return allocaInst
        }
        if (llvmKind == LLVM_ARRAY_TYPE_KIND) {
            let allocaInst = CreateEntryAlloca(llvmTy)
            let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
            let sizeOf2G: UInt64 = 2147483647u64
            let typeSize = cgMod.GetTypeSize(llvmTy)
            var idx: UInt64 = 0u64
            while (idx + sizeOf2G < typeSize) {
                let dataPtr = CreateGEP(llvmTy, allocaInst,
                    ArrayList<LLVMValueRef>([GetInt64(0), unsafe {
                        LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), idx, 0)
                    }]))
                CreateMemSet(dataPtr, unsafe { LLVMConstInt(i8Type, 0u64, 0) },
                    unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), sizeOf2G, 0) }, align: 1u32)
                idx += sizeOf2G
            }
            let dataPtr = CreateGEP(llvmTy, allocaInst,
                ArrayList<LLVMValueRef>([GetInt64(0), unsafe {
                    LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), idx, 0)
                }]))
            CreateMemSet(dataPtr, unsafe { LLVMConstInt(i8Type, 0u64, 0) },
                unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), typeSize - idx, 0) }, align: 1u32)
            return allocaInst
        }
        return unsafe { LLVMConstNull(llvmTy) }
    }

    func CreateLiteralValue(value: ArenaVal, ty: Type): LLVMValueRef {
        let literal = value.ConstSlot()
        return match (literal.kind) {
            case 0 => CreateNullValue(ty)
            case 1 => if (literal.bits == 0) { GetFalse() } else { GetTrue() }
            case 2 | 4 =>
                unsafe { LLVMConstInt(CGType.GetOrCreate(cgMod, ty).GetLLVMType(), literal.bits,
                    if (literal.kind == 2) { 1 } else { 0 }) }
            case 3 => unsafe { LLVMConstReal(CGType.GetOrCreate(cgMod, ty).GetLLVMType(), Float64.fromBits(literal.bits)) }
            case 5 =>
                let string = value.state.reader.Types().ReadString(UInt32(literal.bits))
                if (ty.IsMustLocalRegion()) { CreateLocalStringLiteral(string) } else { CreateStringLiteral(string) }
            case 6 => cgMod.GenerateUnitTypeValue()
            case _ => throw IllegalStateException("invalid CHIR constant kind")
        }
    }

    public func CreateLiteralValue(literal: LiteralValue, resultType: Type): LLVMValueRef {
        if (literal.IsUnitLit()) {
            return cgMod.GenerateUnitTypeValue()
        }
        if (literal.IsNullLit()) {
            return CreateNullValue(resultType)
        }
        if (let Some(boolLiteral) <- (literal as BoolLiteral)) {
            return if (boolLiteral.value) { GetTrue() } else { GetFalse() }
        }
        if (let Some(intLiteral) <- (literal as IntLiteral)) {
            let intTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstInt(intTy, SignedInt64Bits(intLiteral.value), 1) }
        }
        if (let Some(floatLiteral) <- (literal as FloatLiteral)) {
            let floatTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstReal(floatTy, floatLiteral.value) }
        }
        if (let Some(runeLiteral) <- (literal as RuneLiteral)) {
            let runeTy = CGType.GetOrCreate(cgMod, resultType).GetLLVMType()
            return unsafe { LLVMConstInt(runeTy, UInt64(UInt32(runeLiteral.value)), 0) }
        }
        if (let Some(stringLiteral) <- (literal as StringLiteral)) {
            if (resultType.IsMustLocalRegion()) { return CreateLocalStringLiteral(stringLiteral.value) }
            return CreateStringLiteral(stringLiteral.value)
        }
        CJC_ABORT()
        return LLVMNullValue()
    }

    public func CreateDefaultLiteralValue(literal: LiteralValue): LLVMValueRef {
        if (let Some(boolLiteral) <- (literal as BoolLiteral)) {
            return if (boolLiteral.value) { GetTrue() } else { GetFalse() }
        }
        if (let Some(intLiteral) <- (literal as IntLiteral)) {
            return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), SignedInt64Bits(intLiteral.value), 1) }
        }
        if (let Some(floatLiteral) <- (literal as FloatLiteral)) {
            return unsafe { LLVMConstReal(LLVMDoubleTypeInContext(GetLLVMContext().raw), floatLiteral.value) }
        }
        if (let Some(runeLiteral) <- (literal as RuneLiteral)) {
            return unsafe {
                LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(UInt32(runeLiteral.value)), 0)
            }
        }
        if (let Some(stringLiteral) <- (literal as StringLiteral)) {
            return CreateStringLiteral(stringLiteral.value)
        }
        return unsafe { LLVMConstNull(LLVMInt8TypeInContext(GetLLVMContext().raw)) }
    }

    public func CreateCall(callee: LLVMValueRef, calleeType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            result = unsafe {
                LLVMSelfhostCreateCall(builder.raw, calleeType, callee, argsPtr, UInt32(args.size), nameCString.value)
            }
        }
        return result
    }

    public func CreateInvoke(callee: LLVMValueRef, calleeType: LLVMTypeRef, normalDest: LLVMBasicBlockRef,
        unwindDest: LLVMBasicBlockRef, args: ArrayList<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            result = unsafe {
                LLVMBuildInvoke2(builder.raw, calleeType, callee, argsPtr, UInt32(args.size),
                    normalDest, unwindDest, nameCString.value)
            }
        }
        return result
    }

    public func CreateCallOrInvoke(callee: LLVMValueRef, calleeType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        if (let Some(unwindBlock) <- GetCGContext().TopUnwindBlockStack()) {
            let currentBlock = unsafe { LLVMGetInsertBlock(builder.raw) }
            if (!currentBlock.isNull()) {
                let parentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
                if (!parentFunction.isNull()) {
                    let normalDest = CreateEntryBasicBlock(parentFunction, "normalDest")
                    unsafe { LLVMMoveBasicBlockAfter(normalDest, currentBlock) }
                    let invokeValue = CreateInvoke(callee, calleeType, normalDest, unwindBlock, args, name: name)
                    SetInsertPoint(normalDest)
                    return invokeValue
                }
            }
        }
        return CreateCall(callee, calleeType, args, name: name)
    }

    public func CreateCallOrInvoke(callee: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let callBase = CreateCallOrInvoke(callee, unsafe { LLVMGlobalGetValueType(callee) }, args, name: name)
        if (unsafe { LLVMSelfhostFunctionHasStructRetAttr(callee) } != 0) {
            AddNoAliasAttribute(callBase)
            AddSRetAttribute(callBase, GetTypeAttributeValueAtIndex(callee, 1u32, "sret").getOrThrow())
        }
        return callBase
    }

    public func CreateCallOrInvoke(calleeType: CGFunctionType, callee: LLVMValueRef, args: ArrayList<CGValue>,
        name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, None, name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfo(calleeType: CGFunctionType, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg,
            ArrayList<Type>(), name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfo(calleeType: CGFunctionType, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<Type>,
        thisTypeInfoArg!: Option<LLVMValueRef> = None, name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg, instTypeArgs,
            None, thisTypeInfoArg, name: name)
    }

    public func CreateCallOrInvokeWithMethodTypeInfoAndSRetTypeInfo(calleeType: CGFunctionType, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateCallOrInvokeWithMethodTypeInfo(calleeType, callee, args, methodTypeInfoArg,
            ArrayList<Type>(), sretTypeInfoArg, None, name: name)
    }

    private func CreateCallOrInvokeWithMethodTypeInfo(calleeType: CGFunctionType, callee: LLVMValueRef,
        args: ArrayList<CGValue>, methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<Type>,
        sretTypeInfoArg: Option<LLVMValueRef>, thisTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let callArgs = TransformFuncArgs(calleeType, args, methodTypeInfoArg, instTypeArgs, sretTypeInfoArg,
            thisTypeInfoArg, name: name)
        let llvmCallArgs = TransformLLVMCallArgs(calleeType, callArgs, name: name)
        CallSetLocation()
        if (let Some(funcType) <- (calleeType.GetOriginal() as FuncType)) {
            let retTy = funcType.GetReturnType()
            let callName = if (retTy.IsUnit() || retTy.IsNothing() || retTy.IsVoid() || calleeType.HasSRet()) {
                ""
            } else {
                name
            }
            let callType = calleeType.GetLLVMFunctionType()
            let callBase = CreateCallOrInvoke(callee, callType, llvmCallArgs, name: callName)
            // An opaque-pointer bitcast can return the declaration even for a specialized call ABI.
            let callsDeclaredSignature = !unsafe { LLVMIsAFunction(callee) }.isNull() &&
                unsafe { LLVMGlobalGetValueType(callee) }.toUIntNative() == callType.toUIntNative()
            if (callsDeclaredSignature && HasAttributeAtIndex(callee, UInt32.Max, HAS_WITH_TI_WRAPPER_ATTR)) {
                let currentExpression = chirExpr.getOrThrow()
                var applyExprWrapper: Option<ArenaExpr> = None
                if (let Some(applyExpr) <- currentExpression.OfKind(ExprKind.APPLY)) {
                    applyExprWrapper = Some(applyExpr)
                } else if (let Some(tryApplyExpr) <- currentExpression.OfKind(ExprKind.TRY_APPLY)) {
                    applyExprWrapper = Some(tryApplyExpr)
                }
                let applyWrapper = applyExprWrapper.getOrThrow()
                let caller = cgMod.GetOrInsertCGFunction(applyWrapper.TopLevelFunc())
                let calleeFunc = cgMod.GetOrInsertCGFunction(applyWrapper.Operand(0).AsFunction().getOrThrow())
                let thisParamType = applyWrapper.GetThisParam().getOrThrow().GetType().getOrThrow()
                cgMod.GetCGContext().AddCallBaseToReplace(CallBaseToReplaceInfo(callBase, caller, calleeFunc,
                    thisParamType, applyWrapper.IsCalleeStructMutOrCtorMethod()))
            }
            if (funcType.IsCFunc()) {
                SetZExtAttrForCFunc(callBase, callType)
            }
            let isIndirectManagedRefResult = !funcType.IsCFunc() && calleeType.HasSRet() == false &&
                !callsDeclaredSignature && IsTypeContainsRef(unsafe { LLVMTypeOf(callBase) })
            if (isIndirectManagedRefResult) {
                AddStringAttributeAtIndex(callBase, 0u32, PLAIN_SAFE_RETURN_CONTRACT,
                    attrValue: PLAIN_SAFE_REPRESENTATION_CONTRACT)
            }
            let retValue = GetReturnValue(calleeType, callBase, callArgs)
            if (isIndirectManagedRefResult) {
                return CreatePlainSafeRepresentationMarker(retValue)
            }
            return retValue
        }
        return CreateCallOrInvoke(callee, calleeType.GetLLVMFunctionType(), llvmCallArgs, name: name)
    }

    public func CreateCallOrInvoke(callee: CGFunction, args!: ArrayList<CGValue> = ArrayList<CGValue>(),
        name!: String = ""): LLVMValueRef {
        if (let Some(functionType) <- callee.GetCGFunctionType()) {
            return CreateCallOrInvoke(functionType, callee.GetRawFunction(), args, name: name)
        }
        return LLVMNullValue()
    }

    private func TransformLLVMCallArgs(calleeType: CGFunctionType, callArgs: ArrayList<LLVMValueRef>,
        name!: String = ""): ArrayList<LLVMValueRef> {
        if (!calleeType.HasSRet() || callArgs.isEmpty()) {
            return callArgs
        }
        let fixedArgs = ArrayList<LLVMValueRef>()
        for (arg in callArgs) {
            fixedArgs.add(arg)
        }
        if (let Some(sretParamType) <- GetLLVMFunctionParamType(calleeType.GetLLVMFunctionType(), 0u32)) {
            let castName = if (name.isEmpty()) { "sret.arg" } else { name + ".sret.arg" }
            fixedArgs[0] = CreatePointerCast(fixedArgs[0], sretParamType, name: castName)
        }
        return fixedArgs
    }

    private func GetLLVMFunctionParamType(functionType: LLVMTypeRef, paramIndex: UInt32): Option<LLVMTypeRef> {
        if (functionType.isNull()) {
            return None
        }
        let paramCount = unsafe { LLVMCountParamTypes(functionType) }
        if (paramIndex >= paramCount) {
            return None
        }
        var result: Option<LLVMTypeRef> = None
        try (paramTypes = LibC.malloc<LLVMTypeRef>(count: Int64(paramCount)).asResource()) {
            unsafe { LLVMGetParamTypes(functionType, paramTypes.value) }
            result = Some(unsafe { (paramTypes.value + Int64(paramIndex)).read() })
        }
        return result
    }

    private func ReuseCallerSRetForApply(applyWrapper: ArenaExpr, calleeType: CGFunctionType): Bool {
        if (GetCGContext().GetCompileOptions().optimizationLevel == OptimizationLevel.O0) {
            return false
        }
        let callerCGFunc = GetInsertCGFunction().getOrThrow()
        if (!callerCGFunc.IsSRet()) {
            return false
        }
        let callerSRetArg = unsafe { LLVMGetParam(GetInsertFunction(), 0u32) }
        let calleeSRetArgTy = GetLLVMFunctionParamType(calleeType.GetLLVMFunctionType(), 0u32).getOrThrow()
        if (unsafe { LLVMTypeOf(callerSRetArg) }.toUIntNative() != calleeSRetArgTy.toUIntNative()) {
            return false
        }
        let callerStorage = GetTypeAttributeValueAtIndex(GetInsertFunction(), 1u32, "sret") ?? return false
        let calleeRet = (calleeType.GetOriginal() as FuncType).getOrThrow().GetReturnType()
        let calleeStorage = GetSRetAttributeType(calleeRet, CGType.GetOrCreate(cgMod, calleeRet))
        return callerStorage.toUIntNative() == calleeStorage.toUIntNative() && IsTailPositionApply(cgMod, applyWrapper)
    }

    private func TransformFuncArgs(calleeType: CGFunctionType, args: ArrayList<CGValue>,
        methodTypeInfoArg: Option<LLVMValueRef>, instTypeArgs: ArrayList<Type>,
        sretTypeInfoArg: Option<LLVMValueRef>, thisTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): ArrayList<LLVMValueRef> {
        let callArgs = ArrayList<LLVMValueRef>()
        var applyExprWrapper: Option<ArenaExpr> = None
        var callExprWrapper: Option<ArenaExpr> = None
        if (let Some(exprWrapper) <- chirExpr) {
            let currentExpression = exprWrapper
            if (let Some(applyExpr) <- currentExpression.OfKind(ExprKind.APPLY)) {
                applyExprWrapper = Some(applyExpr)
            } else if (let Some(tryApplyExpr) <- currentExpression.OfKind(ExprKind.TRY_APPLY)) {
                applyExprWrapper = Some(tryApplyExpr)
            }
            if (let Some(callExpr) <- exprWrapper.AsCall()) {
                callExprWrapper = Some(callExpr)
            }
        }
        if (calleeType.HasSRet()) {
            if (let Some(funcType) <- (calleeType.GetOriginal() as FuncType)) {
                let retCGType = CGType.GetOrCreate(cgMod, funcType.GetReturnType())
                let canReuseCallerSRet = callExprWrapper.isSome() &&
                    ReuseCallerSRetForApply(callExprWrapper.getOrThrow(), calleeType)
                if (canReuseCallerSRet) {
                    callArgs.add(unsafe { LLVMGetParam(GetInsertFunction(), 0u32) })
                } else {
                    callArgs.add(CreateSRetAlloca(funcType.GetReturnType(), retCGType, sretTypeInfoArg, name: name))
                }
            }
        }
        if (let Some(funcType) <- (calleeType.GetOriginal() as FuncType)) {
            let paramTys = funcType.GetParamTypes()
            var idx: Int64 = 0
            for (arg in args) {
                var allocatedOwner: Option<LLVMValueRef> = None
                let fixedArg = if (idx < paramTys.size) {
                    let paramType = calleeType.GetParamType(idx)
                    let isThis = idx == 0 && applyExprWrapper.isSome() &&
                        applyExprWrapper.getOrThrow().IsCalleeStructInstanceMethod()
                    var llvmVal = if (idx == 0 && calleeType.ReceiverNeedsValueCopy()) {
                        CreateReceiverValueCopy(arg, paramType)
                    } else if (idx == 0 && calleeType.HasHeaderedValueReceiver() &&
                        calleeType.IsReceiverWrapper()) {
                        // A wrapper accepts the source header and makes the copy.
                        let raw = arg.GetRawValue()
                        if (GetTrackedBasePtr(raw).isNone() &&
                            unsafe { LLVMSelfhostIsAddrSpaceCastOperator(raw) } == 0 &&
                            (GetPointerAddressSpace(raw) ?? 0u32) == 1u32) {
                            raw
                        } else {
                            CreateReceiverValueCopy(arg, paramType)
                        }
                    } else if (isThis) {
                        DoSimpleCast(arg, paramType, name)
                    } else {
                        let (value, owner) = FixFuncArgAndOwner(arg, paramType, name: name)
                        allocatedOwner = owner
                        value
                    }
                    llvmVal
                } else {
                    arg.GetRawValue()
                }
                let realIndices = calleeType.GetRealArgIndices()
                let needsBasePtr = idx < realIndices.size &&
                    calleeType.GetStructParamNeedsBasePtrIndices().contains(realIndices[idx])
                let owner: Option<LLVMValueRef> = if (needsBasePtr) {
                    // Resolve the owner of the final argument, not of storage
                    // that FixFuncArg may have copied into a new object.
                    Some(allocatedOwner ?? GetTrackedBasePtr(fixedArg) ??
                        GetUntrackedFuncArgBasePtr(fixedArg))
                } else {
                    None
                }
                let untrackedGlobalArg = needsBasePtr && allocatedOwner.isNone() &&
                    GetTrackedBasePtr(fixedArg).isNone() && IsGlobalVariableBasePtr(fixedArg)
                let finalArg = if (untrackedGlobalArg && NeedsAArch64GlobalStructTag()) {
                    TagAArch64GlobalStructPtr(fixedArg, owner.getOrThrow())
                } else {
                    fixedArg
                }
                callArgs.add(finalArg)
                if (let Some(ownerVal) <- owner) {
                    callArgs.add(ownerVal)
                }
                idx++
            }
            if (callExprWrapper.isNone() && chirExpr.isSome() &&
                chirExpr.getOrThrow().Kind() == ExprKind.VARRAY_BUILDER) {
                let varrayBuilder = chirExpr.getOrThrow()
                let autoEnvOfInitFunc = varrayBuilder.Operand(2)
                let autoEnvVal = cgMod.GetMappedCGValue(autoEnvOfInitFunc).GetRawValue()
                let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
                let typeInfo = CreateBitCast(GetTypeInfoFromObject(autoEnvVal), typeInfoPtrType)
                callArgs.add(typeInfo)
                return callArgs
            }
            let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
            for (instTy in instTypeArgs) {
                let typeInfo = CreateTypeInfo(instTy)
                callArgs.add(CreateBitCast(typeInfo, typeInfoPtrType,
                    name: if (name.isEmpty()) { "generic.ti" } else { name + ".generic.ti" }))
            }
            if (calleeType.IsMethodType()) {
                if (let Some(callExpr) <- callExprWrapper) {
                    callArgs.add(CreateOuterTypeInfo(callExpr, thisTypeInfoArg))
                } else if (let Some(overrideTypeInfo) <- methodTypeInfoArg) {
                    if (calleeType.IsConstructorType() && !args.isEmpty()) {
                        callArgs.add(CreateOuterTypeInfoArg(args[0]) ?? overrideTypeInfo)
                    } else {
                        callArgs.add(overrideTypeInfo)
                    }
                } else if (!args.isEmpty()) {
                    if (let Some(thisTypeInfo) <- CreateOuterTypeInfoArg(args[0])) {
                        callArgs.add(thisTypeInfo)
                    }
                }
            }
            if (calleeType.IsStaticMethodType()) {
                var staticThisTypeInfoArg = thisTypeInfoArg
                if (staticThisTypeInfoArg.isNone()) {
                    staticThisTypeInfoArg = methodTypeInfoArg
                }
                if (let Some(staticThisTypeInfo) <- staticThisTypeInfoArg) {
                    callArgs.add(staticThisTypeInfo)
                } else {
                    callArgs.add(unsafe { LLVMConstNull(CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())) })
                }
            }
            return callArgs
        }
        for (arg in args) {
            callArgs.add(arg.GetRawValue())
        }
        return callArgs
    }

    private func CreateOuterTypeInfo(callExprWrapper: ArenaExpr,
        thisTypeInfo: Option<LLVMValueRef>): LLVMValueRef {
        let outerCHIRType = callExprWrapper.GetOuterType(GetCGContext().GetCHIRBuilder())
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())

        let callExpression = callExprWrapper
        if (callExpression.OfKind(ExprKind.APPLY).isSome() || callExpression.OfKind(ExprKind.TRY_APPLY).isSome()) {
            return CreateBitCast(CreateTypeInfo(outerCHIRType), typeInfoPtrType)
        }

        let outerCHIRClassType = (outerCHIRType as ClassType).getOrThrow()
        if (callExprWrapper.IsCalleeStatic()) {
            if (GetCGContext().GetCGPkgContext().NeedOuterTypeInfo(outerCHIRClassType)) {
                let invokeStaticWrapper = callExprWrapper
                let backupBB = GetInsertBlock()
                let prepForVirtualCallBB = invokeStaticWrapper.state.prepForVirtualCallBB
                if (!prepForVirtualCallBB.isNull()) {
                    SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(prepForVirtualCallBB) })
                }
                let typeInfo = if (DeRef(callExprWrapper.GetThisType().getOrThrow()).IsThis()) {
                    thisTypeInfo.getOrThrow()
                } else {
                    CreateBitCast(CreateTypeInfo(callExprWrapper.GetThisType().getOrThrow()), typeInfoPtrType)
                }
                let methodOuterTypeArgs = ArrayList<LLVMValueRef>()
                methodOuterTypeArgs.add(typeInfo)
                methodOuterTypeArgs.add(CreateTypeInfo(outerCHIRType))
                methodOuterTypeArgs.add(GetInt64(Int64(invokeStaticWrapper.InvokeMethodOffset())))
                let outerType = CallIntrinsicMethodOuterType(methodOuterTypeArgs)
                if (!prepForVirtualCallBB.isNull()) {
                    GetCGContext().SetGetOuterTypeInst(GetInsertCGFunction().getOrThrow(), prepForVirtualCallBB,
                        outerType)
                    SetInsertPoint(backupBB)
                }
                return CreateBitCast(outerType, typeInfoPtrType)
            } else {
                return unsafe { LLVMConstNull(typeInfoPtrType) }
            }
        }

        let invokeWrapper = callExprWrapper
        if (DeRef(invokeWrapper.Operand(1).GetType().getOrThrow()).IsAutoEnv()) {
            return GetTypeInfoFromObject(cgMod.GetMappedCGValue(callExprWrapper.GetThisParam().getOrThrow()).GetRawValue())
        } else if (GetCGContext().GetCGPkgContext().NeedOuterTypeInfo(outerCHIRClassType)) {
            if (let Some((fusedExpr, fusedOuter)) <- fusedOuterTypeInfo) {
                if (fusedExpr == callExpression) {
                    // Same receiver TypeInfo, interface and method offset as the
                    // cj.get.method.outertype call below; already looked up.
                    fusedOuterTypeInfo = None
                    return CreateBitCast(fusedOuter, typeInfoPtrType)
                }
            }
            let backupBB = GetInsertBlock()
            let prepForVirtualCallBB = invokeWrapper.state.prepForVirtualCallBB
            if (!prepForVirtualCallBB.isNull()) {
                SetInsertPointBefore(unsafe { LLVMGetBasicBlockTerminator(prepForVirtualCallBB) })
            }
            let typeInfo = GetTypeInfoFromObject(
                cgMod.GetMappedCGValue(callExprWrapper.GetThisParam().getOrThrow()).GetRawValue())
            let methodOuterTypeArgs = ArrayList<LLVMValueRef>()
            methodOuterTypeArgs.add(typeInfo)
            methodOuterTypeArgs.add(CreateTypeInfo(outerCHIRType))
            methodOuterTypeArgs.add(GetInt64(Int64(invokeWrapper.InvokeMethodOffset())))
            let outerType = CallIntrinsicMethodOuterType(methodOuterTypeArgs)
            if (!prepForVirtualCallBB.isNull()) {
                GetCGContext().SetGetOuterTypeInst(GetInsertCGFunction().getOrThrow(), prepForVirtualCallBB, outerType)
                SetInsertPoint(backupBB)
            }
            return CreateBitCast(outerType, typeInfoPtrType)
        } else {
            return unsafe { LLVMConstNull(typeInfoPtrType) }
        }
    }

    private func IsOptionLikeRefValue(argCGType: CGType): Bool {
        if (let Some(enumCGType) <- (CGType.GetOrCreate(cgMod, argCGType.GetOriginal()) as CGEnumType)) {
            return enumCGType.IsOptionLikeRef()
        }
        return false
    }

    private func DoSimpleCast(arg: CGValue, destType: CGType, name: String): LLVMValueRef {
        var raw = arg.GetRawValue()
        var rawTy = unsafe { LLVMTypeOf(raw) }
        let destPtrTy = destType.GetLLVMType()
        // A first-class aggregate (the SSA String of a local string literal, CreateLocalStringLiteral) has no
        // address; a struct passed by reference takes a spilled copy, as MaterializeAggSource does for
        // llvm.cj.gcwrite.struct. Passing the value itself mismatches the declared pointer parameter.
        var spilled = false
        if (!rawTy.isNull() && !destPtrTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 10 && // 10: LLVMStructTypeKind
            unsafe { LLVMGetTypeKind(destPtrTy) } == LLVM_POINTER_TYPE_KIND) {
            raw = MaterializeAggSource(raw)
            rawTy = unsafe { LLVMTypeOf(raw) }
            spilled = true
        }
        let argCGType = arg.GetCGType() ?? return raw
        if (!spilled && !argCGType.IsStructPtrType() && !argCGType.IsVArrayPtrType()) {
            return raw
        }
        if (rawTy.isNull() || unsafe { LLVMGetTypeKind(rawTy) } != LLVM_POINTER_TYPE_KIND ||
            unsafe { LLVMGetTypeKind(destPtrTy) } != LLVM_POINTER_TYPE_KIND) {
            return raw
        }
        let rawAddrspace = unsafe { LLVMGetPointerAddressSpace(rawTy) }
        let destAddrspace = destType.GetAddrspace()
        if (rawAddrspace != destAddrspace) {
            return CreateAddrSpaceCast(raw, destPtrTy,
                name: if (name.isEmpty()) { "arg.cast" } else { name + ".arg.cast" })
        }
        return CreateBitCast(raw, destPtrTy, name: if (name.isEmpty()) { "arg.cast" } else { name + ".arg.cast" })
    }

    private func FixFuncArg(arg: CGValue, destType: CGType, name!: String = ""): LLVMValueRef {
        return FixFuncArgAndOwner(arg, destType, name: name)[0]
    }

    private func NeedsAArch64GlobalStructTag(): Bool {
        let target = GetCGContext().GetCompileOptions().target
        return target.arch == ArchType.AARCH64 && target.env != EnvironmentType.ANDROID
    }

    private func TagAArch64GlobalStructPtr(value: LLVMValueRef, owner: LLVMValueRef): LLVMValueRef {
        let i64Ty = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let ptrInt = CreatePtrToInt(value, i64Ty)
        let tagMask = unsafe { LLVMConstInt(i64Ty, 1u64 << 63, 0) }
        let tagged = CreateOr(ptrInt, tagMask)
        TrackBasePtr(tagged, owner)
        return CreateIntToPtr(tagged, unsafe { LLVMTypeOf(value) })
    }

    private func GetUntrackedFuncArgBasePtr(value: LLVMValueRef): LLVMValueRef {
        let refType = CGType.GetRefType(GetLLVMContext())
        // Distinguish global aggregate roots from plain stack storage across all
        // targets. Non-Android AArch64 additionally tags bit 63 on the pointer
        // itself (CompilerCalls.cpp:114); keeping $BP non-null (inttoptr(1))
        // ensures callees and post-inline barrier lowering still emit gcwrite.
        if (GetCGContext().GetCompileOptions().target.arch != ArchType.WASM32 &&
            IsGlobalVariableBasePtr(value)) {
            let intPtrTy = unsafe {
                LLVMIntTypeInContext(GetLLVMContext().raw, UInt32(GetPtrSize() * 8))
            }
            return unsafe { LLVMConstIntToPtr(LLVMConstInt(intPtrTy, 1u64, 0), refType) }
        }
        return unsafe { LLVMConstNull(refType) }
    }

    private func FixFuncArgAndOwner(arg: CGValue, destType: CGType,
        name!: String = ""): (LLVMValueRef, Option<LLVMValueRef>) {
        let raw = arg.GetRawValue()
        let rawTy = unsafe { LLVMTypeOf(raw) }
        let argCGType = arg.GetCGType() ?? return (raw, None)
        let destDerefType = CGType.GetOrCreate(cgMod, destType.GetOriginal().StripAllRefs())
        let isValueOrAddr0 = rawTy.isNull() || unsafe { LLVMGetTypeKind(rawTy) } != LLVM_POINTER_TYPE_KIND ||
            unsafe { LLVMGetPointerAddressSpace(rawTy) } == 0u32
        if ((isValueOrAddr0 || IsOptionLikeRefValue(argCGType)) && destDerefType.GetSize().isNone()) {
            let argTy = argCGType.GetOriginal().StripAllRefs()
            let objectValue = CallAllocaGeneric(argTy)
            let payloadPtr = GetPayloadFromObject(objectValue)
            let argDerefCGType = CGType.GetOrCreate(cgMod, argTy)
            if (argTy.IsStruct()) {
                let size = GetLayoutSize_64(argTy)
                if (IsTypeContainsRef(argDerefCGType.GetLLVMType())) {
                    CallGCWriteAgg(argDerefCGType.GetLayoutType(),
                        ArrayList<LLVMValueRef>([objectValue, payloadPtr, raw, size]))
                } else {
                    CopyNoRefOrMemCpy(argDerefCGType.GetLLVMType(), payloadPtr, raw, size)
                }
            } else {
                let addr = CreateBitCast(payloadPtr, unsafe { LLVMPointerType(argDerefCGType.GetLLVMType(), 1u32) })
                let addrType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetRefTy(argTy),
                    extraInfo: TypeExtraInfo(1u32))
                CreateStore(arg, CGValue(addr, addrType))
            }
            // Do not mark the header address as a headerless payload in the
            // general GEP provenance map. This owner belongs to this call.
            return (objectValue, Some(objectValue))
        }
        return (DoSimpleCast(arg, destType, name), None)
    }

    public func CreateReceiverCopyFromHeader(source: LLVMValueRef, recordType: Type): LLVMValueRef {
        let typeInfo = GetTypeInfoFromObject(source)
        let size = GetSizeFromTypeInfo(typeInfo)
        let copy = CallAllocaGenericWithTypeInfoAndSize(recordType, typeInfo, size)
        // source is used after the allocating safepoint as a real GC base.
        // Derive its payload here so the statepoint sees the actual SSA chain.
        let payload = GetPayloadFromObject(source)
        CallGCReadGeneric(copy, source, payload, size)
        return copy
    }

    private func CreateReceiverValueCopy(arg: CGValue, destType: CGType): LLVMValueRef {
        let source = arg.GetRawValue()
        if ((GetPointerAddressSpace(source) ?? 0u32) == 0u32) {
            let recordType = arg.GetCGType().getOrThrow().GetOriginal().StripAllRefs()
            let recordCGType = CGType.GetOrCreate(cgMod, recordType)
            CJC_ASSERT(recordCGType.GetSize().isSome())
            var native = source
            let rawType = unsafe { LLVMTypeOf(source) }
            if (unsafe { LLVMGetTypeKind(rawType) } != LLVM_POINTER_TYPE_KIND) {
                native = CreateEntryAlloca(recordCGType.GetLLVMType(), name: "receiver.source")
                CreateStore(source, native)
            }
            // Native source references are in their real typed slot before the
            // allocation. Always allocate, including a concrete wrapper view.
            let copy = CallAllocaGeneric(recordType)
            let payload = GetPayloadFromObject(copy)
            let size = GetLayoutSize_64(recordType)
            if (IsTypeContainsRef(recordCGType.GetLLVMType())) {
                CallGCWriteAgg(recordCGType.GetLayoutType(),
                    ArrayList<LLVMValueRef>([copy, payload, native, size]))
            } else {
                CopyNoRefOrMemCpy(recordCGType.GetLLVMType(), payload, native, size)
            }
            return copy
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let native = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            if ((GetPointerAddressSpace(native) ?? 1u32) == 0u32) {
                let argType = arg.GetCGType().getOrThrow().GetOriginal()
                let nativeType = CGType.GetOrCreate(cgMod, argType, extraInfo: TypeExtraInfo(0u32))
                return CreateReceiverValueCopy(CGValue(GetNativePayloadSource(source), nativeType), destType)
            }
        }
        let recordType = arg.GetCGType().getOrThrow().GetOriginal().StripAllRefs()
        if (let Some(base) <- GetTrackedManagedBase(source)) {
            let typeInfo = CreateTypeInfo(recordType)
            let size = GetLayoutSize_32(recordType)
            let copy = CallAllocaGenericWithTypeInfoAndSize(recordType, typeInfo, size)
            // source is a genuine derived GC pointer; both it and base remain
            // SSA operands of the barrier after the allocation.
            CallGCReadGeneric(copy, base, source, size)
            return copy
        }
        // Unsized generic values use the established whole-header AS1 ABI.
        CJC_ASSERT(CGType.GetOrCreate(cgMod, recordType).GetSize().isNone() ||
            IsFreshHeapAllocation(source))
        return CreateReceiverCopyFromHeader(source, recordType)
    }

    private func StoreAggregateArgToSlot(raw: LLVMValueRef, slot: LLVMValueRef): LLVMValueRef {
        return CreateStore(raw, slot)
    }

    private func CreateOuterTypeInfoArg(thisArg: CGValue): Option<LLVMValueRef> {
        if (let Some(thisCGType) <- thisArg.GetCGType()) {
            let thisTy = thisCGType.GetOriginal().StripAllRefs()
            if (thisTy.IsStruct() || thisTy.IsTuple() || thisTy.IsClass() || thisTy.IsEnum()) {
                if (CGType.GetOrCreate(cgMod, thisTy).IsDynamicGI()) {
                    return Some(CreatePointerCast(CreateTypeInfo(thisTy),
                        CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext()), name: "this.ti"))
                }
                return Some(CGType.GetOrCreate(cgMod, thisTy).GetOrCreateTypeInfo())
            }
        }
        return None
    }

    private func CreateSRetAlloca(retTy: Type, retCGType: CGType, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        let allocaName = if (name.isEmpty()) { "sret" } else { name + ".sret" }
        let resultTy = CurrentExpressionResultType() ?? retTy
        if (retCGType.GetSize().isSome()) {
            return CreateEntryAlloca(retCGType, name: allocaName)
        }
        return CreateSRetForUnknownSize(retTy, resultTy, sretTypeInfoArg, name: allocaName)
    }

    private func CurrentExpressionResultType(): Option<Type> {
        if (let Some(exprWrapper) <- chirExpr) {
            if (let Some(resultTy) <- exprWrapper.ResultType()) {
                return Some(resultTy)
            }
        }
        return None
    }

    private func CreateSRetForUnknownSize(returnTy: Type, resultTy: Type, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = "sret"): LLVMValueRef {
        let returnCGType = CGType.GetOrCreate(cgMod, returnTy)
        if (let Some(genericResultTy) <- GetGenericSRetRuntimeType(returnTy, resultTy)) {
            return CreateSRetGeneric(returnCGType, genericResultTy, sretTypeInfoArg, name: name)
        }
        if (returnTy.IsGeneric()) {
            let slot = CreateEntryAlloca(returnCGType, name: name)
            CreateStore(unsafe { LLVMConstNull(CGType.GetRefType(GetLLVMContext())) }, slot)
            let resultCGType = CGType.GetOrCreate(cgMod, resultTy)
            if (!resultCGType.IsReference()) {
                let storage = if (let Some(typeInfo) <- sretTypeInfoArg) {
                    CallAllocaGenericWithTypeInfo(resultTy, typeInfo)
                } else {
                    CallAllocaGeneric(resultTy)
                }
                CreateStore(storage, slot)
            }
            return slot
        }
        if (returnTy.IsStruct() || returnTy.IsTuple() || returnTy.IsEnum()) {
            return CallAllocaGeneric(resultTy)
        }
        return CreateEntryAlloca(returnCGType.GetLLVMType(), name: name)
    }

    private func GetGenericSRetRuntimeType(returnTy: Type, resultTy: Type): Option<Type> {
        if (returnTy.IsGeneric() && resultTy.IsRef()) {
            if (let Some(boxTy) <- (resultTy.StripAllRefs() as BoxType)) {
                return Some(boxTy.GetBaseType())
            }
        }
        if (resultTy.IsGeneric()) {
            return Some(resultTy)
        }
        return None
    }

    private func CreateSRetGeneric(returnCGType: CGType, resultTy: Type, sretTypeInfoArg: Option<LLVMValueRef>,
        name!: String = "sret"): LLVMValueRef {
        let slot = CreateEntryAlloca(returnCGType, name: name)
        CreateStore(unsafe { LLVMConstNull(CGType.GetRefType(GetLLVMContext())) }, slot)
        let typeInfo = if (let Some(overrideTypeInfo) <- sretTypeInfoArg) {
            overrideTypeInfo
        } else {
            CreateTypeInfo(resultTy)
        }
        let blockNames = ArrayList<String>()
        blockNames.add("prepNRSRet")
        blockNames.add("end")
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        if (blocks.size < 2) {
            return slot
        }
        CreateCondBr(CreateTypeInfoIsReferenceCall(resultTy), blocks[1], blocks[0])
        SetInsertPoint(blocks[0])
        CreateStore(CallAllocaGenericWithTypeInfo(resultTy, typeInfo), slot)
        CreateBr(blocks[1])
        SetInsertPoint(blocks[1])
        return slot
    }

    public func CallAllocaGeneric(chirTy: Type): LLVMValueRef {
        let tyForInfo = chirTy.StripAllRefs()
        let typeInfoValue = CreateTypeInfo(tyForInfo)
        return CallAllocaGenericWithTypeInfo(tyForInfo, typeInfoValue)
    }

    private func CallAllocaGenericWithTypeInfo(chirTy: Type, typeInfoValue: LLVMValueRef): LLVMValueRef {
        let tyForInfo = chirTy.StripAllRefs()
        let cgTy = CGType.GetOrCreate(cgMod, tyForInfo)
        return CallAllocaGenericWithTypeInfoAndSize(tyForInfo, typeInfoValue,
            GetLayoutSize32ForAllocaGeneric(cgTy, typeInfoValue))
    }

    public func CallAllocaGenericWithTypeInfoAndSize(chirTy: Type, typeInfoValue: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        let tyForInfo = chirTy.StripAllRefs()
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let typeInfoArg = CreateBitCast(typeInfoValue, i8PtrType, name: "sret.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfoArg)
        args.add(size)
        let intrinsicName = if (tyForInfo.IsLocalRegion()) { "llvm.cj.alloca.local.generic" } else { ALLOCA_GENERIC_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        return CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "sret.generic")
    }

    public func CallIntrinsicAllocaGeneric(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType, name: "alloca.generic.ti"))
        args.add(parameters[1])
        let intrinsicName = if (isLocal) { "llvm.cj.alloca.local.generic" } else { ALLOCA_GENERIC_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        return CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "sret.generic")
    }

    private func GetLayoutSize32ForAllocaGeneric(cgTy: CGType, typeInfoValue: LLVMValueRef): LLVMValueRef {
        if (let Some(staticSize) <- cgTy.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        return GetSizeFromTypeInfo(typeInfoValue)
    }

    private func GetReturnValue(calleeType: CGFunctionType, callBase: LLVMValueRef,
        callArgs: ArrayList<LLVMValueRef>): LLVMValueRef {
        let funcType = (calleeType.GetOriginal() as FuncType).getOrThrow()
        let returnTy = funcType.GetReturnType()
        let returnCGType = CGType.GetOrCreate(cgMod, returnTy)
        var retValue = callBase
        if (calleeType.HasSRet()) {
            AddNoAliasAttribute(callBase)
            if (!GetCGContext().GetCompileOptions().target.IsWasm() || returnCGType.GetSize().isSome() || returnTy.IsGeneric()) {
                AddSRetAttribute(callBase, GetSRetAttributeType(returnTy, returnCGType))
            }
            retValue = callArgs[0]
            let applyWrapper: Option<ArenaExpr> = if (let Some(expr) <- chirExpr) {
                expr.AsCall()
            } else {
                None
            }
            if (returnCGType.GetSize().isNone() &&
                (applyWrapper.isNone() || !ReuseCallerSRetForApply(applyWrapper.getOrThrow(), calleeType))) {
                let expression = chirExpr.getOrThrow()
                let resultTy = if (expression.Kind() == ExprKind.VARRAY_BUILDER) {
                    let varrayBuilder = expression
                    let varrayType = (varrayBuilder.Result().getOrThrow().GetType().getOrThrow() as
                        VArrayType).getOrThrow()
                    varrayType.GetElementType()
                } else {
                    expression.Result().getOrThrow().GetType().getOrThrow()
                }
                let resultCGType = CGType.GetOrCreate(cgMod, resultTy)
                if (returnTy.IsGeneric()) {
                    retValue = CreateLoad(returnCGType.GetLLVMType(), retValue, name: "sret.load")
                }
                if (resultCGType.GetSize().isNone() && !resultTy.IsGeneric()) {
                    retValue = CopyUnknownSizeSRetReturn(retValue, resultTy)
                } else if (resultCGType.GetSize().isSome() && !resultCGType.IsReference()) {
                    let elementType = resultCGType.GetLLVMType()
                    let payload = GetPayloadFromObject(retValue)
                    let payloadType = unsafe { LLVMPointerType(elementType, 1u32) }
                    let typedPayload = CreateBitCast(payload, payloadType, name: "sret.payload")
                    return CreateLoad(elementType, typedPayload)
                }
            }
        }
        if (returnTy.IsUnit()) {
            retValue = cgMod.GenerateUnitTypeValue()
        }
        return retValue
    }

    private func CopyUnknownSizeSRetReturn(retValue: LLVMValueRef, resultTy: Type): LLVMValueRef {
        let typeInfo = CreateTypeInfo(resultTy)
        let tmp = CallAllocaGenericWithTypeInfo(resultTy, typeInfo)
        CallAssignGeneric(tmp, retValue, typeInfo, isLocal: resultTy.IsLocalRegion())
        return tmp
    }

    private func GetSRetAttributeType(retType: Type, retCGType: CGType): LLVMTypeRef {
        if (retCGType.GetSize().isNone() && !retType.IsGeneric()) {
            return unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        }
        return retCGType.GetLLVMType()
    }

    private func ReportUnknownLLVMIntrinsic(intrinsicName: String): Nothing {
        InternalError("unknown LLVM intrinsic: ${intrinsicName}")
        throw IllegalStateException("unknown LLVM intrinsic: ${intrinsicName}")
    }

    public func GetOrInsertIntrinsicDeclaration(intrinsicName: String): LLVMValueRef {
        return GetOrInsertIntrinsicDeclaration(intrinsicName, ArrayList<LLVMTypeRef>())
    }

    public func GetOrInsertIntrinsicDeclaration(intrinsicName: String,
        overloadedTypes: ArrayList<LLVMTypeRef>): LLVMValueRef {
        GuardLocalLowering(intrinsicName)
        let intrinsicID = LookupIntrinsicID(intrinsicName)
        if (intrinsicID == 0u32) {
            ReportUnknownLLVMIntrinsic(intrinsicName)
        }
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            let typePtr = operands.Copy(overloadedTypes)
            return unsafe {
                LLVMGetIntrinsicDeclaration(moduleHandle.raw, intrinsicID, typePtr, UIntNative(overloadedTypes.size))
            }
        }
        return LLVMNullValue()
    }

    public func GetIntrinsicFunctionType(intrinsicName: String): LLVMTypeRef {
        return GetIntrinsicFunctionType(intrinsicName, ArrayList<LLVMTypeRef>())
    }

    public func GetIntrinsicFunctionType(intrinsicName: String, overloadedTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        let intrinsicID = LookupIntrinsicID(intrinsicName)
        if (intrinsicID == 0u32) {
            return LLVMNullType()
        }
        let context = GetLLVMContext().raw
        let typePtr = operands.Copy(overloadedTypes)
        return unsafe { LLVMIntrinsicGetType(context, intrinsicID, typePtr, UIntNative(overloadedTypes.size)) }
    }

    public func CallIntrinsicFloatToIntegerSat(destTy: LLVMTypeRef, sourceValue: LLVMValueRef,
        isSigned: Bool): LLVMValueRef {
        let intrinsicName = if (isSigned) { "llvm.fptosi.sat" } else { "llvm.fptoui.sat" }
        let overloadedTypes = ArrayList<LLVMTypeRef>([destTy, unsafe { LLVMTypeOf(sourceValue) }])
        let function = GetOrInsertIntrinsicDeclaration(intrinsicName, overloadedTypes)
        return CreateCall(function, unsafe { LLVMGlobalGetValueType(function) },
            ArrayList<LLVMValueRef>([sourceValue]))
    }

    public func CreateIntrinsicCall(intrinsicName: String, overloadedTypes: ArrayList<LLVMTypeRef>,
        args: ArrayList<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        let callee = GetOrInsertIntrinsicDeclaration(intrinsicName, overloadedTypes)
        if (callee.isNull()) {
            ReportUnknownLLVMIntrinsic(intrinsicName)
        }
        let calleeType = GetIntrinsicFunctionType(intrinsicName, overloadedTypes)
        if (calleeType.isNull()) {
            ReportUnknownLLVMIntrinsic(intrinsicName)
        }
        return CreateCallOrInvoke(callee, args, name: name)
    }

    public func CreateIntrinsicCallNoInvoke(intrinsicName: String, overloadedTypes: ArrayList<LLVMTypeRef>,
        args: ArrayList<LLVMValueRef>, name!: String = ""): LLVMValueRef {
        let callee = GetOrInsertIntrinsicDeclaration(intrinsicName, overloadedTypes)
        if (callee.isNull()) {
            ReportUnknownLLVMIntrinsic(intrinsicName)
        }
        let calleeType = GetIntrinsicFunctionType(intrinsicName, overloadedTypes)
        if (calleeType.isNull()) {
            ReportUnknownLLVMIntrinsic(intrinsicName)
        }
        return CreateCall(callee, calleeType, args, name: name)
    }

    public func CallSetLocation(): LLVMValueRef {
        if (!GetCGContext().GetCompileOptions().enableCompileDebug) {
            return LLVMNullValue()
        }
        let callInst = CreateIntrinsicCallNoInvoke(SET_LOCATION_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
            ArrayList<LLVMValueRef>())
        if (!callInst.isNull() && !GetCGContext().GetCompileOptions().target.IsArm32() &&
            !GetCGContext().GetCompileOptions().target.IsWasm()) {
            unsafe { LLVMSelfhostSetAnyRegCallingConv(callInst) }
        }
        return callInst
    }

    public func CallRuntimeIntrinsics(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<Type>): LLVMValueRef {
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallInteropIntrinsics(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<Type>): LLVMValueRef {
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallSyncIntrinsics(kind: IntrinsicKind, args: ArenaOperands, typeArgs: ArrayList<Type>,
        resultType: Option<Type>): LLVMValueRef {
        if (IsAtomicIntrinsicKind(kind)) {
            return CallAtomicIntrinsics(kind, MapIntrinsicArguments(args), typeArgs, resultType)
        }
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallStackTraceIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<Type>): LLVMValueRef {
        let parameters = MapIntrinsicArguments(args)
        if (kind == IntrinsicKind.FILL_IN_STACK_TRACE) {
            CJC_ASSERT(!parameters.isEmpty())
            let retTy = resultType.getOrThrow()
            let uint64ArrayTy = (DeRef(retTy) as RawArrayType).getOrThrow()
            let funcArgs = RawValuesOfCGValues(parameters)
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            funcArgs[0] = CreateBitCast(CreateTypeInfo(uint64ArrayTy), i8PtrTy)
            return CreateIntrinsicCallNoInvoke(FILL_IN_STACK_TRACE_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                funcArgs)
        }
        if (kind == IntrinsicKind.CANONICALIZE_STRING_BACKING) {
            CJC_ASSERT(!parameters.isEmpty())
            let retTy = resultType.getOrThrow()
            let uint8ArrayTy = (DeRef(retTy) as RawArrayType).getOrThrow()
            let funcArgs = RawValuesOfCGValues(parameters)
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            funcArgs.add(CreateBitCast(CreateTypeInfo(uint8ArrayTy), i8PtrTy), at: 0)
            return CreateIntrinsicCallNoInvoke(STRING_DEDUP_CANONICAL_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                funcArgs)
        }
        if (kind == IntrinsicKind.DECODE_STACK_TRACE) {
            let retTy = resultType.getOrThrow()
            let retCGType = CGType.GetOrCreate(cgMod, retTy)
            let resultStructTy = (retTy as StructType).getOrThrow()
            let uint8ArrayTy = (DeRef(resultStructTy.GetStructDef().GetInstanceVar(0).ty) as RawArrayType)
                .getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(uint8ArrayTy))
            return CallIntrinsicFunction(retCGType.GetLLVMType(), "CJ_MCC_DecodeStackTrace", parameters,
                ArrayList<String>())
        }
        throw IllegalStateException("unsupported stack trace intrinsic")
    }

    public func CallThreadInfoIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<Type>): LLVMValueRef {
        let parameters = MapIntrinsicArguments(args)
        let retTy = resultType.getOrThrow()
        let retCGType = CGType.GetOrCreate(cgMod, retTy)
        if (kind == IntrinsicKind.DUMP_CURRENT_THREAD_INFO) {
            let snapshotInfoDef = (retTy as StructType).getOrThrow().GetStructDef()
            let stackTraceArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(2).ty) as RawArrayType).getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(stackTraceArrayTy))
            let charArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(0).ty) as RawArrayType).getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(charArrayTy))
            return CallIntrinsicFunction(retCGType.GetLLVMType(), "CJ_MCC_GetCurrentThreadSnapshot", parameters,
                ArrayList<String>())
        }
        if (kind == IntrinsicKind.DUMP_ALL_THREADS_INFO) {
            let snapshotArrayTy = (DeRef(retTy) as RawArrayType).getOrThrow()
            let snapshotInfoDef = (snapshotArrayTy.GetElementType() as StructType).getOrThrow().GetStructDef()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(snapshotArrayTy))
            let stackTraceArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(2).ty) as RawArrayType).getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(stackTraceArrayTy))
            let charArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(0).ty) as RawArrayType).getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(charArrayTy))
            return CallIntrinsicFunction(retCGType.GetLLVMType(), "CJ_MCC_GetAllThreadSnapshot", parameters,
                ArrayList<String>())
        }
        throw IllegalStateException("unsupported thread info intrinsic")
    }

    public func CallMathIntrinsics(kind: IntrinsicKind, args: ArenaOperands): LLVMValueRef {
        let parameters = RawValuesOfCGValues(MapIntrinsicArguments(args))
        CJC_ASSERT(!parameters.isEmpty())
        if (kind == IntrinsicKind.POWI) {
            CJC_ASSERT(parameters.size == 2)
            let overloadedTypes = ArrayList<LLVMTypeRef>()
            overloadedTypes.add(unsafe { LLVMTypeOf(parameters[0]) })
            overloadedTypes.add(unsafe { LLVMTypeOf(parameters[1]) })
            return CallMappedLLVMIntrinsic(kind, parameters, overloadedTypes)
        }
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(unsafe { LLVMTypeOf(parameters[0]) })
        if (kind == IntrinsicKind.ABS) {
            parameters.add(GetFalse())
        }
        return CallMappedLLVMIntrinsic(kind, parameters, overloadedTypes)
    }

    public func CallIntrinsicForUninitialized(ty: Type): LLVMValueRef {
        if (ty.IsGeneric()) {
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([
                GenNameForBB("handle_ref"), GenNameForBB("handle_non_ref"), GenNameForBB("handle_nothing"),
                GenNameForBB("get_uninitialized_value")]))
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            let ti = CreateBitCast(CreateTypeInfo(ty), i8PtrTy)
            let nothingTi = CreateBitCast(CGType.GetNothingCGType(cgMod).GetOrCreateTypeInfo(), i8PtrTy)
            let isNothing = GenerateCallExpectFunction(
                CreateICmp(LLVMIntPredicate.EQ, ti, nothingTi), GetFalse())
            CreateCondBr(isNothing, blocks[2], blocks[0])

            SetInsertPoint(blocks[2])
            CreateRunTimeInvalidGenericParamException()
            CreateUnreachable()

            SetInsertPoint(blocks[0])
            let isRef = CreateTypeInfoIsReferenceCall(ti)
            let lastBBOfHandleRef = GetInsertBlock()
            CreateCondBr(isRef, blocks[3], blocks[1])

            SetInsertPoint(blocks[1])
            let zeroValue = CreateNullValue(ty)
            let lastBBOfHandleNonRef = GetInsertBlock()
            CreateBr(blocks[3])

            SetInsertPoint(blocks[3])
            let p1i8 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            let phi = CreatePHI(p1i8)
            AddIncoming(phi, ArrayList<LLVMValueRef>([unsafe { LLVMConstNull(p1i8) }, zeroValue]),
                ArrayList<LLVMBasicBlockRef>([lastBBOfHandleRef, lastBBOfHandleNonRef]))
            return phi
        }
        return CreateNullValue(ty)
    }

    public func CallIntrinsicFunction(retType: LLVMTypeRef, name: String, parameters: ArrayList<CGValue>,
        attributes: ArrayList<String>): LLVMValueRef {
        CJC_ASSERT(!retType.isNull())
        GuardLocalLowering(name)
        let parameterTypes = BuildIntrinsicFunctionParamTypes(name, parameters)
        let hasSRet = IntrinsicFunctionNeedsSRet(retType)
        let functionType = BuildIntrinsicFunctionType(retType, parameterTypes, hasSRet)
        let functionValue = GetOrCreateIntrinsicFunction(name, functionType, retType, hasSRet, attributes)
        let callArgs = BuildIntrinsicFunctionCallArgs(name, retType, hasSRet, parameters)
        let callInst = CreateCallOrInvoke(functionValue, callArgs)
        if (hasSRet) {
            return callArgs[0]
        }
        return callInst
    }

    public func CallReferenceRuntime(kind: IntrinsicKind, args: ArenaOperands): LLVMValueRef {
        let name = match (kind) {
            case IntrinsicKind.REFERENCE_INVOKE_FINALIZE => "CJ_MCC_ReferenceInvokeFinalize"
            case IntrinsicKind.REFERENCE_WAIT_PENDING => "CJ_MCC_ReferenceWaitPending"
            case IntrinsicKind.REFERENCE_RUNTIME_RUNNING => "CJ_MCC_ReferenceRuntimeRunning"
            case IntrinsicKind.REFERENCE_NANO_TIME => "CJ_MCC_ReferenceNanoTime"
            case _ => throw IllegalArgumentException("invalid Reference runtime operation")
        }
        let returnType = match (kind) {
            case IntrinsicKind.REFERENCE_WAIT_PENDING => CGType.GetRefType(GetLLVMContext())
            case IntrinsicKind.REFERENCE_RUNTIME_RUNNING => unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            case IntrinsicKind.REFERENCE_NANO_TIME => unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
            case _ => unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }
        }
        let parameters = RawValuesOfCGValues(MapIntrinsicArguments(args))
        let functionTy = MakeFunctionTypeFromArgs(returnType, parameters)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(name, functionTy), parameters)
    }

    public func PublishReferenceMethods(methods: ArrayList<LLVMValueRef>): Unit {
        let functionTy = MakeFunctionTypeFromArgs(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, methods)
        let _ = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_SetReferenceMethods", functionTy), methods)
    }

    public func CallReferenceVolatileLoad(address: LLVMValueRef): LLVMValueRef {
        let base = GetTrackedManagedBase(address).getOrThrow()
        let refPlaceTy = unsafe { LLVMPointerType(CGType.GetRefType(GetLLVMContext()), 1u32) }
        let args = ArrayList<LLVMValueRef>([base, CreatePointerCast(address, refPlaceTy),
            GetInt32(SEQ_CST_AS_INT32)])
        return CallMappedLLVMIntrinsic(IntrinsicKind.ATOMIC_LOAD, args, ArrayList<LLVMTypeRef>())
    }

    public func CallReferenceVolatileStore(value: LLVMValueRef, address: LLVMValueRef): LLVMValueRef {
        let base = GetTrackedManagedBase(address).getOrThrow()
        let refTy = CGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let args = ArrayList<LLVMValueRef>([CreatePointerCast(value, refTy), base,
            CreatePointerCast(address, refPlaceTy), GetInt32(SEQ_CST_AS_INT32)])
        return CallMappedLLVMIntrinsic(IntrinsicKind.ATOMIC_STORE, args, ArrayList<LLVMTypeRef>())
    }

    public func CallGCReadWeakRef(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 2)
        let refTy = CGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(args[0], refTy, name: "gcread.weak.base"))
        fixedArgs.add(CreatePointerCast(args[1], refPlaceTy, name: "gcread.weak.place"))
        return CreateIntrinsicCallNoInvoke(GCREAD_WEAK_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs,
            name: "gcread.weak")
    }

    public func CallVArrayIntrinsicIndexCheck(arrayPtr: CGValue, indices: ArrayList<LLVMValueRef>): Unit {
        var arrayType = arrayPtr.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
        for (index in indices) {
            CJC_ASSERT(unsafe { LLVMGetTypeKind(arrayType) } == LLVM_ARRAY_TYPE_KIND)
            let len = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), UInt64(LLVMGetArrayLength(arrayType)), 0)
            }
            CallIntrinsicIndexCheck(len, index)
            let elementType = unsafe { LLVMGetElementType(arrayType) }
            if (elementType.isNull() || unsafe { LLVMGetTypeKind(elementType) } != LLVM_ARRAY_TYPE_KIND) {
                return
            }
            arrayType = elementType
        }
    }

    public func CreateRefStore(cgValue: CGValue, basePtr: LLVMValueRef, place: LLVMValueRef,
        isBaseObjStruct: Bool): Unit {
        let currentFunction = GetInsertFunction()
        CJC_ASSERT(!currentFunction.isNull())
        let inStructMut = HasAttributeAtIndex(currentFunction, UInt32.Max, STRUCT_MUT_FUNC_ATTR)
        let valueCGType = cgValue.GetCGType().getOrThrow()
        let value = cgValue.GetRawValue()
        var base = basePtr
        let isDstAddrspace1 = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(base)) } == 1u32
        // $BP three-way (GPT-6 P01): 0/null = stack plain, 1 = global colored, else heap.
        if (IsStackPlainOwner(base) || IsPlainLocalReferenceAddress(place)) {
            if (valueCGType.IsPointerType()) {
                CreateStore(cgValue, CGValue(place, valueCGType))
            } else {
                CreateStore(value, place)
            }
            return
        }
        if (isBaseObjStruct) {
            if (IsGlobalVariableBasePtr(place) && valueCGType.IsPointerType() &&
                IsTypeContainsRef(valueCGType.GetPointeeCGType().getOrThrow().GetLLVMType())) {
                CreateWriteBarrierForGlobalVariable(cgValue, CGValue(place, valueCGType))
                return
            }
            if (!inStructMut || unsafe { LLVMIsAArgument(base) }.isNull()) {
                if (valueCGType.IsPointerType()) {
                    CreateStore(cgValue, CGValue(place, valueCGType))
                } else {
                    CreateStore(value, place)
                }
                return
            } else {
                let baseName = LLVMCStringToString(unsafe { LLVMGetValueName(base) }) ?? ""
                if (baseName == "this") {
                    base = unsafe { LLVMGetPreviousParam(base) }
                }
            }
        }
        if (valueCGType.IsStructPtrType()) {
            let structCGType = valueCGType.GetPointeeCGType().getOrThrow()
            let structType = structCGType.GetLLVMType()
            let size = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(structType), 0)
            }
            if (IsTypeContainsRef(structType)) {
                if (isDstAddrspace1) {
                    StoreStructManagedMemberValue(base, place, cgValue, valueCGType)
                } else if (IsGlobalVariableBasePtr(place)) {
                    let source = ReadManagedAggregateSourceIfNeeded(value, structType, size)
                    CallGCWriteStaticAgg(structType, ArrayList<LLVMValueRef>([place, source, size]))
                } else {
                    CopyReferenceAggregateToNative(structType, place, value, size)
                }
            } else if (isDstAddrspace1) {
                CopyNoRefOrMemCpy(structType, place, value, size)
            } else {
                let align = cgMod.GetABITypeAlignment(structType)
                CreateMemCpy(place, align, value, align, size)
            }
        } else if (isDstAddrspace1 && valueCGType.IsVArrayPtrType()) {
            let valueType = valueCGType.GetPointeeCGType().getOrThrow()
            StoreHeapPayload(valueType.GetLLVMType(), base, place, value)
        } else if (isDstAddrspace1 && valueCGType.IsRefType()) {
            CallGCWrite(value, base, place, GCWriteStrength.UNKNOWN)
        } else {
            CreateStore(value, place)
        }
    }

    func CopyReferenceAggregateToNative(aggregateType: LLVMTypeRef, destination: LLVMValueRef,
        source: LLVMValueRef, size: LLVMValueRef): Unit {
        if ((GetPointerAddressSpace(destination) ?? 0u32) == 1u32) {
            // Aggregate read barriers require an AS0 destination, even for AS1 stack aliases.
            let staged = ReadManagedAggregateSourceIfNeeded(source, aggregateType, size)
            // CJ IR restricts addrspacecast users to calls and stores. Address
            // fields through the backing slot when the destination is a cast.
            let slot = if (unsafe { LLVMIsAAddrSpaceCastInst(destination) }.isNull()) {
                destination
            } else {
                unsafe { LLVMGetOperand(destination, 0u32) }
            }
            CopyNativeAggregate(aggregateType, staged, slot)
            return
        }
        let sourceRoot = unsafe { LLVMSelfhostStripInBoundsOffsets(source) }
        if (!unsafe { LLVMIsAGlobalVariable(sourceRoot) }.isNull() &&
            unsafe { LLVMIsGlobalConstant(sourceRoot) } == 0) {
            CallGCReadStaticAgg(aggregateType, ArrayList<LLVMValueRef>([destination, source, size]))
        } else if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32 &&
            !IsPlainLocalReferenceAddress(source)) {
            let base = GetTrackedManagedBase(source) ?? source
            CallGCReadAgg(aggregateType, ArrayList<LLVMValueRef>([destination, base, source, size]))
        } else {
            CopyNativeAggregate(aggregateType, source, destination)
        }
    }

    public func CreateVArrayStore(cgValue: CGValue, place: LLVMValueRef): Unit {
        var basePtr = unsafe { LLVMConstNull(CGType.GetRefType(GetLLVMContext())) }
        var isBaseObjStruct = true
        if (!unsafe { LLVMIsAGetElementPtrInst(place) }.isNull()) {
            var operand = unsafe { LLVMGetOperand(place, 0u32) }
            while (!unsafe { LLVMIsAGetElementPtrInst(operand) }.isNull()) {
                operand = unsafe { LLVMGetOperand(operand, 0u32) }
                if (!unsafe { LLVMIsABitCastInst(operand) }.isNull()) {
                    basePtr = unsafe { LLVMGetOperand(operand, 0u32) }
                    isBaseObjStruct = false
                    break
                }
            }
        }
        CreateRefStore(cgValue, basePtr, place, isBaseObjStruct)
    }

    public func GetUUIDFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.uuidIndex), name: "ti.uuid")
        let uuid = CreateLoad(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }, ptr, name: "ti.uuid")
        LLVMSetInstructionMetadata(GetLLVMContext(), uuid, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return uuid
    }

    public func GetTypeKindFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.typeIndex), name: "ti.kind")
        let kind = CreateLoad(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ptr, name: "ti.kind")
        LLVMSetInstructionMetadata(GetLLVMContext(), kind, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return kind
    }

    public func CallIntrinsicFuncRefEq(parameters: ArrayList<CGValue>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let realUUID0 = GetRealUUIDForAutoEnvClass(parameters[0].GetRawValue())
        let realUUID1 = GetRealUUIDForAutoEnvClass(parameters[1].GetRawValue())
        return CreateICmp(LLVMIntPredicate.EQ, realUUID0, realUUID1, name: "refeq")
    }

    private func CallMappedIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<Type>): LLVMValueRef {
        return CallMappedIntrinsicWithCGValues(kind, MapIntrinsicArguments(args), resultType)
    }

    private func CallMappedIntrinsicWithCGValues(kind: IntrinsicKind, parameters: ArrayList<CGValue>,
        resultType: Option<Type>): LLVMValueRef {
        if (let Some(funcName) <- IntrinsicRuntimeFunctionName(kind)) {
            let result = CallIntrinsicFunction(ResultLLVMType(resultType), funcName, parameters,
                IntrinsicFunctionAttributes(kind))
            if (kind == IntrinsicKind.GET_THREAD_OBJECT) {
                return CreatePlainSafeRepresentationMarker(result)
            }
            return result
        }
        return CallMappedLLVMIntrinsic(kind, RawValuesOfCGValues(parameters), ArrayList<LLVMTypeRef>())
    }

    private func CreatePlainSafeRepresentationMarker(value: LLVMValueRef): LLVMValueRef {
        if (value.isNull()) {
            return value
        }
        let valueType = unsafe { LLVMTypeOf(value) }
        if (valueType.isNull() || unsafe { LLVMGetTypeKind(valueType) } != LLVM_POINTER_TYPE_KIND) {
            return value
        }
        let context = GetLLVMContext().raw
        let i8Type = unsafe { LLVMInt8TypeInContext(context) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let marker = GetOrCreateRepresentationMarkerString(i8PtrType)
        let args = ArrayList<LLVMValueRef>([
            value,
            marker,
            unsafe { LLVMConstNull(i8PtrType) },
            GetInt32(0),
            unsafe { LLVMConstNull(i8PtrType) }
        ])
        let annotation = CreateIntrinsicCallNoInvoke(PTR_ANNOTATION_INTRINSIC_NAME,
            ArrayList<LLVMTypeRef>([valueType]), args, name: "repr.plain_safe")
        if (!annotation.isNull()) {
            // This marker describes a value for the ABI verifier. It has no
            // runtime effect and can disappear when the value becomes dead.
            AddFnAttr(annotation, "readnone")
            AddFnAttr(annotation, "willreturn")
        }
        return annotation
    }

    private func GetOrCreateRepresentationMarkerString(i8PtrType: LLVMTypeRef): LLVMValueRef {
        let moduleHandle = cgMod.GetLLVMModule() ?? return unsafe { LLVMConstNull(i8PtrType) }
        var markerGlobal = LLVMNullValue()
        try (nameCString = unsafe { LibC.mallocCString(PLAIN_SAFE_REPRESENTATION_GLOBAL) }.asResource()) {
            markerGlobal = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            if (markerGlobal.isNull()) {
                var markerConstant = LLVMNullValue()
                try (markerCString = unsafe { LibC.mallocCString(PLAIN_SAFE_REPRESENTATION_MARKER) }.asResource()) {
                    markerConstant = unsafe {
                        LLVMConstStringInContext(GetLLVMContext().raw, markerCString.value,
                            UInt32(PLAIN_SAFE_REPRESENTATION_MARKER.size), 0)
                    }
                }
                markerGlobal = unsafe {
                    LLVMAddGlobal(moduleHandle.raw, LLVMTypeOf(markerConstant), nameCString.value)
                }
                unsafe {
                    LLVMSetInitializer(markerGlobal, markerConstant)
                    LLVMSetGlobalConstant(markerGlobal, 1)
                    LLVMSetLinkage(markerGlobal, LLVMLinkageValue(LLVMLinkage.Private))
                    LLVMSetUnnamedAddress(markerGlobal, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
                    LLVMSetAlignment(markerGlobal, 1u32)
                }
            }
        }
        return unsafe { LLVMConstBitCast(markerGlobal, i8PtrType) }
    }

    private func CallMappedLLVMIntrinsic(kind: IntrinsicKind, args: ArrayList<LLVMValueRef>,
        overloadedTypes: ArrayList<LLVMTypeRef>): LLVMValueRef {
        if (let Some(intrinsicName) <- IntrinsicLLVMName(kind)) {
            let finalOverloadedTypes = ArrayList<LLVMTypeRef>()
            if (IsPlatformDependent(kind)) {
                finalOverloadedTypes.add(GetSizetLLVMType())
            } else {
                for (overloadedType in overloadedTypes) {
                    finalOverloadedTypes.add(overloadedType)
                }
            }
            if (kind == IntrinsicKind.BLACK_BOX) {
                CJC_ASSERT(args.size == 1)
                let argType = unsafe { LLVMTypeOf(args[0]) }
                if (argType.isNull() || unsafe { LLVMGetTypeKind(argType) } != LLVM_POINTER_TYPE_KIND) {
                    return args[0]
                }
                let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
                if (unsafe { LLVMGetPointerAddressSpace(argType) } == 0u32) {
                    let arg = CreateBitCast(args[0], i8PtrTy)
                    return CreateBitCast(CreateIntrinsicCallNoInvoke(intrinsicName, finalOverloadedTypes,
                        ArrayList<LLVMValueRef>([arg])), argType)
                }
                let arg = CreateAddrSpaceCast(args[0], i8PtrTy)
                return CreateAddrSpaceCast(CreateIntrinsicCallNoInvoke(intrinsicName, finalOverloadedTypes,
                    ArrayList<LLVMValueRef>([arg])), argType)
            }
            return CreateIntrinsicCallNoInvoke(intrinsicName, finalOverloadedTypes, args)
        }
        throw IllegalStateException("unsupported LLVM intrinsic")
    }

    private func MapIntrinsicArguments(args: ArenaOperands): ArrayList<CGValue> {
        let parameters = ArrayList<CGValue>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            parameters.add(cgMod.GetMappedCGValue(arg))
        }
        return parameters
    }

    private func RawValuesOfCGValues(parameters: ArrayList<CGValue>): ArrayList<LLVMValueRef> {
        let rawValues = ArrayList<LLVMValueRef>()
        for (parameter in parameters) {
            rawValues.add(parameter.GetRawValue())
        }
        return rawValues
    }

    private func ResultLLVMType(resultType: Option<Type>): LLVMTypeRef {
        if (let Some(retTy) <- resultType) {
            return CGType.GetOrCreate(cgMod, retTy).GetLLVMType()
        }
        return CGType.GetUnitType(GetLLVMContext())
    }

    private func CreateTypeInfoAsInt8RefCGValue(chirTy: Type): CGValue {
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        return CGValue(CreateBitCast(CreateTypeInfo(chirTy), i8PtrTy),
            CGType.GetOrCreate(cgMod, CGType.GetRefTypeOfCHIRInt8(GetCGContext().GetCHIRBuilder())))
    }

    private func IntrinsicFunctionNeedsSRet(retType: LLVMTypeRef): Bool {
        return retType.toUIntNative() != CGType.GetUnitType(GetLLVMContext()).toUIntNative() &&
            unsafe { LLVMGetTypeKind(retType) } == LLVM_STRUCT_TYPE_KIND
    }

    private func BuildIntrinsicFunctionParamTypes(name: String,
        parameters: ArrayList<CGValue>): ArrayList<LLVMTypeRef> {
        let parameterTypes = ArrayList<LLVMTypeRef>()
        for (parameter in parameters) {
            let valueCGType = parameter.GetCGType().getOrThrow()
            var paramType = unsafe { LLVMTypeOf(parameter.GetRawValue()) }
            if (!valueCGType.IsCGTI() && valueCGType.IsStructPtrType()) {
                if (!IsReflectIntrinsicFunctionName(name)) {
                    parameterTypes.add(CGType.GetRefType(GetLLVMContext()))
                }
                if (unsafe { LLVMGetPointerAddressSpace(paramType) } != 1u32) {
                    let elementCGType = valueCGType.GetPointeeCGType().getOrThrow()
                    paramType = unsafe { LLVMPointerType(elementCGType.GetLLVMType(), 1u32) }
                }
            }
            parameterTypes.add(paramType)
        }
        return parameterTypes
    }

    private func BuildIntrinsicFunctionType(retType: LLVMTypeRef, parameterTypes: ArrayList<LLVMTypeRef>,
        hasSRet: Bool): LLVMTypeRef {
        if (!hasSRet) {
            return MakeFunctionType(retType, parameterTypes)
        }
        let fixedParameterTypes = ArrayList<LLVMTypeRef>()
        fixedParameterTypes.add(unsafe { LLVMPointerType(retType, 0u32) })
        for (parameterType in parameterTypes) {
            fixedParameterTypes.add(parameterType)
        }
        return MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, fixedParameterTypes)
    }

    private func GetOrCreateIntrinsicFunction(name: String, functionType: LLVMTypeRef, retType: LLVMTypeRef,
        hasSRet: Bool, attributes: ArrayList<String>): LLVMValueRef {
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var functionValue = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                functionValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (functionValue.isNull()) {
                    functionValue = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                    if (hasSRet) {
                        AddNoAliasAttribute(functionValue)
                        AddSRetAttribute(functionValue, retType)
                    }
                    AddLinkageTypeMetadata(functionValue, LLVMLinkage.External,
                        GetCGContext().IsCGParallelEnabled())
                    for (attribute in attributes) {
                        AddFnAttr(functionValue, attribute)
                    }
                }
            }
            return functionValue
        }
        throw IllegalStateException("cannot create intrinsic function without an LLVM module")
    }

    private func BuildIntrinsicFunctionCallArgs(name: String, retType: LLVMTypeRef, hasSRet: Bool,
        parameters: ArrayList<CGValue>): ArrayList<LLVMValueRef> {
        let callArgs = ArrayList<LLVMValueRef>()
        if (hasSRet) {
            callArgs.add(CreateEntryAlloca(retType))
        }
        for (parameter in parameters) {
            let valueCGType = parameter.GetCGType().getOrThrow()
            var llvmVal = parameter.GetRawValue()
            let llvmValType = unsafe { LLVMTypeOf(llvmVal) }
            if (!valueCGType.IsCGTI() && valueCGType.IsStructPtrType()) {
                if (!IsReflectIntrinsicFunctionName(name)) {
                    callArgs.add(GetTrackedBasePtr(llvmVal) ??
                        unsafe { LLVMConstNull(CGType.GetRefType(GetLLVMContext())) })
                }
                if (unsafe { LLVMGetPointerAddressSpace(llvmValType) } != 1u32) {
                    let elementCGType = valueCGType.GetPointeeCGType().getOrThrow()
                    llvmVal = CreateAddrSpaceCast(llvmVal,
                        unsafe { LLVMPointerType(elementCGType.GetLLVMType(), 1u32) })
                }
            }
            callArgs.add(llvmVal)
        }
        return callArgs
    }

    private func IsAtomicIntrinsicKind(kind: IntrinsicKind): Bool {
        return kind == IntrinsicKind.ATOMIC_LOAD ||
            kind == IntrinsicKind.ATOMIC_STORE ||
            kind == IntrinsicKind.ATOMIC_SWAP ||
            kind == IntrinsicKind.ATOMIC_COMPARE_AND_SWAP ||
            kind == IntrinsicKind.ATOMIC_FETCH_ADD ||
            kind == IntrinsicKind.ATOMIC_FETCH_SUB ||
            kind == IntrinsicKind.ATOMIC_FETCH_AND ||
            kind == IntrinsicKind.ATOMIC_FETCH_OR ||
            kind == IntrinsicKind.ATOMIC_FETCH_XOR
    }

    private func AtomicRMWOp(kind: IntrinsicKind): Option<UInt32> {
        return match (kind) {
            case IntrinsicKind.ATOMIC_SWAP => Some(0u32)
            case IntrinsicKind.ATOMIC_FETCH_ADD => Some(1u32)
            case IntrinsicKind.ATOMIC_FETCH_SUB => Some(2u32)
            case IntrinsicKind.ATOMIC_FETCH_AND => Some(3u32)
            case IntrinsicKind.ATOMIC_FETCH_OR => Some(5u32)
            case IntrinsicKind.ATOMIC_FETCH_XOR => Some(6u32)
            case _ => None
        }
    }

    private func CallAtomicIntrinsics(kind: IntrinsicKind, args: ArrayList<CGValue>, typeArgs: ArrayList<Type>,
        resultType: Option<Type>): LLVMValueRef {
        CJC_ASSERT(!args.isEmpty())
        let field = CreateGEP(args[0], ArrayList<UInt64>([0u64]), name: "atomic.field")
        let fieldPtr = field.GetRawValue()
        CJC_ASSERT(typeArgs.size == 2)
        if (typeArgs[1].IsPrimitive()) {
            let fieldType = field.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
            return CallAtomicPrimitiveIntrinsics(kind, args, fieldPtr, fieldType)
        }
        let parameters = ArrayList<LLVMValueRef>()
        let isCompareAndSwap = kind == IntrinsicKind.ATOMIC_COMPARE_AND_SWAP
        var valueArgLimit = args.size - 1
        if (isCompareAndSwap) {
            valueArgLimit = args.size - 2
        }
        var argIdx: Int64 = 1
        while (argIdx < valueArgLimit) {
            parameters.add(args[argIdx].GetRawValue())
            argIdx++
        }
        parameters.add(args[0].GetRawValue())
        let fieldPtrType = unsafe { LLVMTypeOf(fieldPtr) }
        let fieldPtrAddrSpace = if (!fieldPtrType.isNull() &&
            unsafe { LLVMGetTypeKind(fieldPtrType) } == LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(fieldPtrType) }
        } else {
            0u32
        }
        let fixedFieldPtrType = unsafe { LLVMPointerType(CGType.GetRefType(GetLLVMContext()), fieldPtrAddrSpace) }
        parameters.add(CreateBitCast(fieldPtr, fixedFieldPtrType))
        if (isCompareAndSwap) {
            parameters.add(GetInt32(SEQ_CST_AS_INT32))
            parameters.add(GetInt32(SEQ_CST_AS_INT32))
        } else {
            parameters.add(GetInt32(SEQ_CST_AS_INT32))
        }
        if (kind == IntrinsicKind.ATOMIC_STORE || kind == IntrinsicKind.ATOMIC_SWAP) {
            // Function parameters can carry RefType(Option<T>) as their ABI
            // representation. Classify the intrinsic's logical value type:
            // testing the mapped pointer size would publish the box itself.
            let valueType = typeArgs[1]
            let valueCGType = CGType.GetOrCreate(cgMod, valueType)
            if (valueCGType.GetSize().isNone() && !valueType.IsGeneric()) {
                let payloadPtr = GetPayloadFromObject(args[1].GetRawValue())
                parameters[0] = CallGCRead(ArrayList<LLVMValueRef>([args[1].GetRawValue(), payloadPtr]))
            }
        }
        let result = CallMappedLLVMIntrinsic(kind, parameters, ArrayList<LLVMTypeRef>())
        if (let Some(retTy) <- resultType) {
            if (!retTy.IsGeneric()) {
                let retCGType = CGType.GetOrCreate(cgMod, retTy)
                if (retCGType.GetSize().isNone()) {
                    CJC_ASSERT(kind == IntrinsicKind.ATOMIC_LOAD || kind == IntrinsicKind.ATOMIC_SWAP)
                    let boxVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([CreateTypeInfo(retTy), GetInt32(8)]))
                    let payloadPtr = GetPayloadFromObject(boxVal)
                    CallGCWrite(result, boxVal, payloadPtr, GCWriteStrength.STRONG)
                    return boxVal
                }
            }
        }
        return result
    }

    // Colour ABI: atomic fieldPtr is a GEP off an AS1 object base; peel before
    // bare cmpxchg/rmw/store/load (same UncolorIfGCPtr as CreateStore/CreateLoad).
    private func CallAtomicPrimitiveIntrinsics(kind: IntrinsicKind, args: ArrayList<CGValue>,
        fieldPtr: LLVMValueRef, fieldType: LLVMTypeRef): LLVMValueRef {
        let plainFieldPtr = fieldPtr
        if (kind == IntrinsicKind.ATOMIC_COMPARE_AND_SWAP) {
            let cas = unsafe {
                LLVMSelfhostCreateAtomicCmpXchg(builder.raw, plainFieldPtr, args[1].GetRawValue(),
                    args[2].GetRawValue())
            }
            return CreateExtractValue(cas, 1u32)
        }
        if (let Some(op) <- AtomicRMWOp(kind)) {
            return unsafe { LLVMSelfhostCreateAtomicRMW(builder.raw, op, plainFieldPtr, args[1].GetRawValue()) }
        }
        let align = UInt32(unsafe { LLVMSelfhostGetPrimitiveSizeInBits(fieldType) })
        if (kind == IntrinsicKind.ATOMIC_STORE) {
            let _ = unsafe {
                LLVMSelfhostCreateAtomicStore(builder.raw, args[1].GetRawValue(), plainFieldPtr, align)
            }
            return LLVMNullValue()
        }
        if (kind == IntrinsicKind.ATOMIC_LOAD) {
            return unsafe {
                LLVMSelfhostCreateAtomicLoad(builder.raw, fieldType, plainFieldPtr, align, EMPTY_CSTRING)
            }
        }
        return LLVMNullValue()
    }

    private func GetRealUUIDForAutoEnvClass(obj: LLVMValueRef): LLVMValueRef {
        let i8PtrTy0 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let i8PtrTy1 = CGType.GetRefType(GetLLVMContext())
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["judge", "wrapperClass", "end"]))
        CJC_ASSERT(blocks.size == 3)
        let judgeBB = blocks[0]
        let wrapperClassBB = blocks[1]
        let endBB = blocks[2]
        let newObjPtr = CreateEntryAlloca(i8PtrTy1, name: "obj")
        CreateStore(obj, newObjPtr)
        CreateBr(judgeBB)

        SetInsertPoint(judgeBB)
        let newObj0 = CreateLoad(i8PtrTy1, newObjPtr)
        let typeInfoValue = CreateBitCast(GetTypeInfoFromObject(newObj0), i8PtrTy0)
        let cgTi = CGValue(typeInfoValue,
            CGType.GetOrCreate(cgMod, CGType.GetRefTypeOfCHIRInt8(GetCGContext().GetCHIRBuilder())))
        let wrapperArgs = ArrayList<CGValue>()
        wrapperArgs.add(cgTi)
        let isWrapperClass = CallIntrinsicFunction(unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) },
            "CJ_MCC_IsWrapperClassForAutoEnv", wrapperArgs, ArrayList<String>())
        CreateCondBr(isWrapperClass, wrapperClassBB, endBB)

        SetInsertPoint(wrapperClassBB)
        let newObj1 = CreateLoad(i8PtrTy1, newObjPtr)
        let payload = GetPayloadFromObject(newObj1)
        let realAutoEnvClassPtrType = unsafe { LLVMPointerType(i8PtrTy1, 1u32) }
        let realAutoEnvClass = CreateGEP(i8PtrTy1, CreateBitCast(payload, realAutoEnvClassPtrType),
            ArrayList<LLVMValueRef>([GetInt32(2)]), name: "realAutoEnvClass")
        let loadInst = CallGCRead(ArrayList<LLVMValueRef>([newObj1, realAutoEnvClass]))
        CreateStore(loadInst, newObjPtr)
        CreateBr(judgeBB)

        SetInsertPoint(endBB)
        let newObj2 = CreateLoad(i8PtrTy1, newObjPtr)
        return GetUUIDFromTypeInfo(GetTypeInfoFromObject(newObj2))
    }

    public func GenerateCallExpectFunction(val: LLVMValueRef, expectVal: LLVMValueRef): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(val) }
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(valueType)
        paramTypes.add(valueType)
        let functionType = MakeFunctionType(valueType, paramTypes)
        let bitWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        let expectFunction = cgMod.GetOrInsertFunction("llvm.expect.i" + bitWidth.toString(), functionType)
        let args = ArrayList<LLVMValueRef>()
        args.add(val)
        args.add(expectVal)
        return CreateCall(expectFunction, functionType, args)
    }

    public func CallAssignGeneric(dest: LLVMValueRef, source: LLVMValueRef, typeInfo: LLVMValueRef,
        isLocal!: Bool = false): LLVMValueRef {
        return CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([dest, source, typeInfo]), isLocal: isLocal)
    }

    public func CallIntrinsicAssignGeneric(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let args = ArrayList<LLVMValueRef>()
        args.add(parameters[0])
        args.add(parameters[1])
        args.add(CreateBitCast(parameters[2],
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            name: "assign.generic.ti"))
        let name = if (isLocal) { "llvm.cj.assign.local.generic" } else { ASSIGN_GENERIC_INTRINSIC_NAME }
        return CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCWrite(value: LLVMValueRef, baseObj: LLVMValueRef, fieldPtr: LLVMValueRef,
        strength: GCWriteStrength, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let gcRefType = CGType.GetRefType(GetLLVMContext())
        let gcRefPtrType = unsafe { LLVMPointerType(gcRefType, 1u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(value, gcRefType, name: "gcwrite.val"))
        args.add(CreatePointerCast(baseObj, gcRefType, name: "gcwrite.base"))
        args.add(CreatePointerCast(fieldPtr, gcRefPtrType, name: "gcwrite.field"))
        let isOrdinary = match (writeKind) {
            case ModalWriteKind.ORDINARY => true
            case _ => false
        }
        let name = match (writeKind) {
            case ModalWriteKind.ORDINARY =>
                args.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), strength.Encode(), 0) })
                GCWRITE_REF_INTRINSIC_NAME
            case ModalWriteKind.MAYBE_LOCAL => "llvm.cj.maybe.local.write.ref"
            case ModalWriteKind.DEMODE => "llvm.cj.demode.write.ref"
        }
        CheckNoWriteBarrierRec()
        let call = CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
        if (isOrdinary) { SetHeapSlotMetadata(call, baseObj, fieldPtr) }
        return call
    }

    private func SetHeapSlotMetadata(call: LLVMValueRef, owner: LLVMValueRef, slot: LLVMValueRef): Unit {
        if (call.isNull() || !GetCGContext().IsProvenHeapSlot(slot)) { return }
        let base = StripSameAddrSpacePointerOffsets(slot, 1u32)
        if (base.isNull() ||
            base.toUIntNative() != StripSameAddrSpacePointerOffsets(owner, 1u32).toUIntNative() ||
            !IsProvenManagedHeapBase(base)) { return }
        LLVMSetInstructionMetadata(GetLLVMContext(), call, "cj.heap.slot", GetCGContext().GetEmptyMDTuple())
    }

    public func CallGCWriteStaticRef(value: LLVMValueRef, place: LLVMValueRef): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(value)
        args.add(place)
        CheckNoWriteBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCWRITE_STATIC_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    private func SetAggTypeMetadata(call: LLVMValueRef, aggregateType: LLVMTypeRef,
        layoutPrefix!: String = "cjcj.aggregate."): Unit {
        if (call.isNull()) { return }
        if (aggregateType.isNull() || unsafe { LLVMTypeIsSized(aggregateType) } == 0) {
            InternalError("struct barrier requires a sized LLVM aggregate")
            return
        }
        let kind = unsafe { LLVMGetTypeKind(aggregateType) }
        var layout = aggregateType
        if (kind != LLVM_STRUCT_TYPE_KIND || unsafe { LLVMGetStructName(layout) }.isNull()) {
            // AggType is a name lookup after bitcode readback. Give literal layouts an
            // identified equivalent, preserving packed fields and array element counts.
            let spelling = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(aggregateType) })
            layout = GetOrCreateNamedStructType(GetLLVMContext(), layoutPrefix + spelling)
            if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) {
                if (kind == LLVM_STRUCT_TYPE_KIND) {
                    SetStructTypeBody(layout, GetStructElements(aggregateType),
                        packed: unsafe { LLVMIsPackedStruct(aggregateType) } != 0)
                } else {
                    SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([aggregateType]))
                }
            }
        }
        let name = LLVMCStringToString(unsafe { LLVMGetStructName(layout) }).getOrThrow()
        // KeepSomeTypesManually retains the layout even when opaque pointers and
        // the metadata string are its only uses in this submodule.
        GetCGContext().AddGeneratedStructType(name)
        LLVMSetInstructionMetadata(GetLLVMContext(), call, "AggType", LLVMCreateMDTupleFromString(GetLLVMContext(), name))
    }

    public func CallGCWriteStaticAgg(structType: LLVMTypeRef,
        args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 3)
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateGCWriteStaticAgg(builder.raw, moduleHandle.raw, structType, args[0], args[1],
                    args[2], GetSizetLLVMType())
            }
        }
        SetAggTypeMetadata(call, structType)
        return call
    }

    public func CopyNoRefOrMemCpy(aggregateType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        // The source and destination operands have already been emitted by every
        // caller before reaching this helper. A zero-layout no-reference
        // aggregate therefore has no bytes to transfer, while skipping only the
        // copy here preserves any operand-evaluation side effects.
        if (!IsTypeContainsRef(aggregateType) && cgMod.GetTypeSize(aggregateType) == 0u64) {
            return LLVMNullValue()
        }
        // A heap-derived address must stay in AS1 so statepoint rewriting can
        // replace it after a moving safepoint. The native no-ref intrinsic
        // converts its operands to AS0; CSE can then retain an entry address
        // across a call even when the managed base has been relocated.
        if ((GetPointerAddressSpace(source) ?? 0u32) == 1u32 ||
            (GetPointerAddressSpace(dest) ?? 0u32) == 1u32) {
            CJC_ASSERT(!IsTypeContainsRef(aggregateType))
            CopyNativeAggregate(aggregateType, source, dest)
            return LLVMNullValue()
        }
        let call = CallCopyNoRefStruct(aggregateType, dest, source, size)
        if (call.isNull()) {
            InternalError("llvm.cj.copy.no.ref.struct emission returned null")
        }
        return call
    }

    public func CallCopyNoRefStruct(structType: LLVMTypeRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateCopyNoRefStruct(builder.raw, moduleHandle.raw, structType, dest, source, size,
                    GetSizetLLVMType())
            }
        }
        if (call.isNull()) {
            InternalError("llvm.cj.copy.no.ref.struct call is null")
        }
        SetAggTypeMetadata(call, structType, layoutPrefix: "cjcj.copy.no.ref.array.")
        return call
    }

    public func CreateWriteBarrierForGlobalVariable(value: CGValue, globalVar: CGValue): LLVMValueRef {
        let valueType = value.GetCGType().getOrThrow()
        var inst = LLVMNullValue()
        if (valueType.IsStructPtrType()) {
            let structType = valueType.GetPointeeCGType().getOrThrow().GetLLVMType()
            let size = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), cgMod.GetTypeSize(structType), 0)
            }
            let source = ReadManagedAggregateSourceIfNeeded(value.GetRawValue(), structType, size)
            inst = CallGCWriteStaticAgg(structType, ArrayList<LLVMValueRef>([globalVar.GetRawValue(), source, size]))
        } else {
            inst = CallGCWriteStaticRef(value.GetRawValue(), globalVar.GetRawValue())
        }
        if (!unsafe { LLVMIsAConstantPointerNull(value.GetRawValue()) }.isNull() && !inst.isNull()) {
            LLVMEraseInstructionMetadata(GetLLVMContext(), inst, "dbg")
        }
        return inst
    }

    public func CallGCWriteGeneric(baseObject: LLVMValueRef, dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, writeKind!: ModalWriteKind = ModalWriteKind.ORDINARY): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let basePtrTy = CGType.GetRefType(GetLLVMContext())
        let destPtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(baseObject, basePtrTy, name: "gcwrite.generic.base"))
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcwrite.generic.dest"))
        args.add(source)
        args.add(size)
        CheckNoWriteBarrierRec()
        let name = match (writeKind) {
            case ModalWriteKind.ORDINARY => GCWRITE_GENERIC_INTRINSIC_NAME
            case _ => "llvm.cj.maybe.local.write.generic"
        }
        return CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCWriteGenericPayload(dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        let sourceAddrSpace = GetPointerAddressSpace(source)
        if (sourceAddrSpace.isNone() || sourceAddrSpace.getOrThrow() != 0u32) {
            InternalError("generic payload source must be an addrspace(0) pointer")
            return LLVMNullValue()
        }
        let sourceType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(dest)
        args.add(CreatePointerCast(source, sourceType, name: "gcwrite.generic.payload.source"))
        args.add(size)
        CheckNoWriteBarrierRec()
        return CreateIntrinsicCallNoInvoke(GCWRITE_GENERIC_PAYLOAD_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    // Return the AS0 origin of a direct AS0 -> AS1 native view.  The LLVM
    // operator query deliberately covers both instructions and constant
    // expressions; treating only instructions here would silently misclassify
    // a constant-expression native view as a whole managed object.
    public static func GetNativePayloadSource(addrSpaceCast: LLVMValueRef): LLVMValueRef {
        let source = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(addrSpaceCast) }
        if (source.isNull()) {
            InternalError("generic payload native view is not an addrspace cast")
            return LLVMNullValue()
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let nestedSource = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            let nestedType = unsafe { LLVMTypeOf(nestedSource) }
            let isManagedRoundTrip = !nestedType.isNull() &&
                unsafe { LLVMGetTypeKind(nestedType) } == LLVM_POINTER_TYPE_KIND &&
                unsafe { LLVMGetPointerAddressSpace(nestedType) } == 1u32
            if (isManagedRoundTrip) {
                InternalError("managed payload source round-trip")
                return LLVMNullValue()
            }
        }
        return source
    }

    public func CallGCWriteGenericPayloadFromSrc(dest: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, typeInfo: LLVMValueRef): LLVMValueRef {
        let sourceAddrSpace = GetPointerAddressSpace(source)
        if (sourceAddrSpace.isNone()) {
            InternalError("generic payload source must be a pointer")
            return LLVMNullValue()
        }
        if (sourceAddrSpace.getOrThrow() == 0u32) {
            return CallGCWriteGenericPayload(dest, source, size)
        }
        if (let Some(baseObject) <- GetTrackedManagedBase(source)) {
            return CallGCReadGeneric(dest, baseObject, source, size)
        }
        if (unsafe { LLVMSelfhostIsAddrSpaceCastOperator(source) } != 0) {
            let nativeSource = unsafe { LLVMSelfhostAddrSpaceCastOperatorGetOperand(source) }
            if ((GetPointerAddressSpace(nativeSource) ?? 1u32) == 0u32) {
                let checkedNativeSource = IRBuilder2.GetNativePayloadSource(source)
                if (checkedNativeSource.isNull()) {
                    return LLVMNullValue()
                }
                return CallGCWriteGenericPayload(dest, checkedNativeSource, size)
            }
        }
        if (typeInfo.isNull()) {
            InternalError("whole managed generic payload source requires TypeInfo")
            return LLVMNullValue()
        }
        return CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([dest, source, typeInfo]))
    }

    public func CallGCReadRef(baseObject: LLVMValueRef, place: LLVMValueRef): LLVMValueRef {
        let refTy = CGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 1u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(baseObject, refTy, name: "gcread.ref.base"))
        args.add(CreatePointerCast(place, refPlaceTy, name: "gcread.ref.place"))
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.ref", ArrayList<LLVMTypeRef>(), args, name: "gcread.ref")
        SetHeapSlotMetadata(call, baseObject, place)
        return call
    }

    public func CallGCRead(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 2)
        return CallGCReadRef(args[0], args[1])
    }

    public func CallGCReadStaticRef(place: LLVMValueRef): LLVMValueRef {
        let refTy = CGType.GetRefType(GetLLVMContext())
        let refPlaceTy = unsafe { LLVMPointerType(refTy, 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(place, refPlaceTy, name: "gcread.static.place"))
        return CreateIntrinsicCallNoInvoke(GCREAD_STATIC_REF_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCReadStaticAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 3)
        var call = LLVMNullValue()
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            call = unsafe {
                LLVMSelfhostCreateGCReadStaticAgg(builder.raw, moduleHandle.raw, structType, args[0], args[1], args[2],
                    GetSizetLLVMType())
            }
        }
        SetAggTypeMetadata(call, structType)
        return call
    }

    // The callee name of a direct call instruction, or "" for any other value.
    private func DirectCalleeName(value: LLVMValueRef): String {
        if (value.isNull() || unsafe { LLVMIsAInstruction(value) }.isNull() ||
            unsafe { LLVMGetInstructionOpcode(value) } != 45) { return "" } // 45: LLVMCall
        let callee = unsafe { LLVMGetCalledValue(value) }
        if (callee.isNull()) { return "" }
        return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
    }

    public func CallGCReadGeneric(dest: LLVMValueRef, baseObject: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        // A value read out of a local generic box is local as well, although its CHIR type may have lost the mode
        // (the (K, V) element of an `Array<(K, V)> @local!` in generic code). Its fresh destination box joins the
        // region instead of the heap, where the runtime escape check (StoreMaybeLocalRef) rejects the local
        // references the read copies (modal_std_collection forin_tuple_local).
        if (DirectCalleeName(dest) == ALLOCA_GENERIC_INTRINSIC_NAME &&
            DirectCalleeName(baseObject) == "llvm.cj.alloca.local.generic") {
            unsafe { LLVMSetOperand(dest, 2u32, LLVMGetCalledValue(baseObject)) } // 2: callee after (ti, size)
        }
        let args = ArrayList<LLVMValueRef>()
        args.add(dest)
        args.add(CreatePointerCast(baseObject, CGType.GetRefType(GetLLVMContext()), name: "gcread.generic.base"))
        args.add(CreatePointerCast(source,
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) },
            name: "gcread.generic.source"))
        args.add(size)
        return CreateIntrinsicCallNoInvoke(GCREAD_GENERIC_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args)
    }

    public func CallGCReadGenericPayload(dest: LLVMValueRef, object: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        if ((GetPointerAddressSpace(dest) ?? 1u32) != 0u32) {
            InternalError("generic payload destination must be an addrspace(0) pointer")
            return LLVMNullValue()
        }
        if ((GetPointerAddressSpace(object) ?? 0u32) != 1u32) {
            InternalError("generic payload object must be an addrspace(1) pointer")
            return LLVMNullValue()
        }
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let objectType = unsafe { LLVMPointerType(i8Type, 1u32) }
        let sizeType = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let functionType = MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) },
            ArrayList<LLVMTypeRef>([destType, objectType, sizeType]))
        let function = cgMod.GetOrInsertFunction(GCREAD_GENERIC_PAYLOAD_INTRINSIC_NAME, functionType)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dest, destType, name: "gcread.generic.payload.dest"))
        args.add(CreatePointerCast(object, objectType, name: "gcread.generic.payload.object"))
        args.add(CreateZExtOrTrunc(size, sizeType, name: "gcread.generic.payload.size"))
        return CreateCall(function, functionType, args)
    }

    public func CallGetFieldOffset(typeInfo: LLVMValueRef, index: UInt64, preOffset: UInt64): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfo)
        args.add(unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), index, 0) })
        args.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), preOffset, 0) })
        return CallIntrinsicGetFieldOffset(args)
    }

    public func CallIntrinsicGetFieldOffset(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2 || parameters.size == 3)
        CJC_ASSERT(unsafe { LLVMGetTypeKind(LLVMTypeOf(parameters[1])) } == LLVM_INTEGER_TYPE_KIND &&
            unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(parameters[1])) } == 64u32)
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(parameters[0],
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            name: "field.offset.ti"))
        fixedArgs.add(parameters[1])
        if (parameters.size == 2) {
            fixedArgs.add(GetInt32(0))
        } else {
            fixedArgs.add(parameters[2])
        }
        return CreateIntrinsicCallNoInvoke(GET_FIELD_OFFSET_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs)
    }

    public func CallGCWriteStruct(baseObject: LLVMValueRef, dest: LLVMValueRef, rawSource: LLVMValueRef,
        size: LLVMValueRef, structType: LLVMTypeRef): LLVMValueRef {
        let source = MaterializeAggSource(rawSource)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let sourceRawTy = unsafe { LLVMTypeOf(source) }
        let sourceAddrSpace = if (!sourceRawTy.isNull() && unsafe { LLVMGetTypeKind(sourceRawTy) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(sourceRawTy) }
        } else {
            0u32
        }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, sourceAddrSpace) }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(sourcePtrTy)
        overloadedTypes.add(i64Type)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(baseObject, CGType.GetRefType(GetLLVMContext()), name: "gcwrite.struct.base"))
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcwrite.struct.dest"))
        args.add(CreatePointerCast(source, sourcePtrTy, name: "gcwrite.struct.source"))
        args.add(size)
        CheckNoWriteBarrierRec()
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcwrite.struct", overloadedTypes, args)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, baseObject, dest)
        return call
    }

    // `llvm.cj.gcwrite.struct` copies `size` bytes from a source address. A first-class aggregate
    // (e.g. the SSA String of a local string literal, CreateLocalStringLiteral) has no address,
    // so it is spilled to an entry slot first; an addrspacecast of the value itself is invalid IR.
    private func MaterializeAggSource(source: LLVMValueRef): LLVMValueRef {
        let ty = unsafe { LLVMTypeOf(source) }
        if (ty.isNull() || unsafe { LLVMGetTypeKind(ty) } == LLVM_POINTER_TYPE_KIND) { return source }
        let slot = CreateEntryAlloca(ty, name: "gcwrite.agg.spill")
        CreateStore(source, slot)
        return slot
    }

    // Classify the storage being copied. A byte-backed enum and a VArray of
    // managed references both have LLVM array type.
    func StoreHeapPayload(payload: LLVMTypeRef, base: LLVMValueRef, dest: LLVMValueRef,
        source: LLVMValueRef): LLVMValueRef {
        let size = GetInt64(Int64(cgMod.GetTypeSize(payload)))
        if (IsTypeContainsRef(payload)) {
            return CallGCWriteAgg(payload, ArrayList<LLVMValueRef>([base, dest, source, size]))
        }
        let address = MaterializeAggSource(source)
        let kind = unsafe { LLVMGetTypeKind(payload) }
        if (kind == LLVM_STRUCT_TYPE_KIND || kind == LLVM_ARRAY_TYPE_KIND) {
            CopyNativeAggregate(payload, address, dest)
            return LLVMNullValue()
        }
        let align = cgMod.GetABITypeAlignment(payload)
        return CreateMemCpy(dest, align, address, align, size)
    }

    public func CallGCWriteAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>,
        sourceBase!: Option<LLVMValueRef> = None): LLVMValueRef {
        CJC_ASSERT(args.size == 4)
        let sizeValue = args[3]
        let sizeType = unsafe { LLVMTypeOf(sizeValue) }
        if (!sizeType.isNull() && unsafe { LLVMGetTypeKind(sizeType) } == 8 &&
            unsafe { LLVMIsAInstruction(sizeValue) }.isNull() && unsafe { LLVMIsAArgument(sizeValue) }.isNull() &&
            unsafe { LLVMConstIntGetZExtValue(sizeValue) } == 0u64) {
            return LLVMNullValue()
        }
        CheckNoWriteBarrierRec()
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        // Both the write barrier and Wasm box initialization need plain source slots.
        let address = MaterializeAggSource(args[2])
        let source = ReadManagedAggregateSourceIfNeeded(address, structType, sizeValue, sourceBase: sourceBase)
        if (GetCGContext().GetCompileOptions().target.IsWasm() &&
            DirectCalleeName(args[0]) == MALLOC_OBJECT_INTRINSIC_NAME &&
            unsafe { LLVMSelfhostIsConstantInt(sizeValue) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(sizeValue) } == cgMod.GetTypeSize(structType) &&
            InitializeWasmBox(structType, source, args[0], args[1])) {
            return unsafe { LLVMGetLastInstruction(GetInsertBlock()) }
        }
        let sourceRawTy = unsafe { LLVMTypeOf(source) }
        let sourceAddrSpace = if (!sourceRawTy.isNull() && unsafe { LLVMGetTypeKind(sourceRawTy) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(sourceRawTy) }
        } else {
            0u32
        }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, sourceAddrSpace) }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(sourcePtrTy)
        overloadedTypes.add(i64Type)
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(args[0], CGType.GetRefType(GetLLVMContext()), name: "gcwrite.agg.base"))
        fixedArgs.add(CreatePointerCast(args[1], destPtrTy, name: "gcwrite.agg.dest"))
        fixedArgs.add(CreatePointerCast(source, sourcePtrTy, name: "gcwrite.agg.source"))
        fixedArgs.add(CreateZExtOrTrunc(sizeValue, i64Type, name: "gcwrite.agg.size"))
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcwrite.struct", overloadedTypes, fixedArgs)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, args[0], args[1])
        return call
    }

    public func CallGCReadStruct(dest: LLVMValueRef, baseObject: LLVMValueRef, source: LLVMValueRef,
        size: LLVMValueRef, structType: LLVMTypeRef): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destRawTy = unsafe { LLVMTypeOf(dest) }
        let destAddrSpace = if (!destRawTy.isNull() && unsafe { LLVMGetTypeKind(destRawTy) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(destRawTy) }
        } else {
            0u32
        }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, destAddrSpace) }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, 1u32) }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(i64Type)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dest, destPtrTy, name: "gcread.struct.dest"))
        args.add(CreatePointerCast(baseObject, CGType.GetRefType(GetLLVMContext()), name: "gcread.struct.base"))
        args.add(CreatePointerCast(source, sourcePtrTy, name: "gcread.struct.source"))
        args.add(size)
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.struct", overloadedTypes, args)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, baseObject, source)
        return call
    }

    public func CallGCReadAgg(structType: LLVMTypeRef, args: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(args.size == 4)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destRawTy = unsafe { LLVMTypeOf(args[0]) }
        let destAddrSpace = if (!destRawTy.isNull() && unsafe { LLVMGetTypeKind(destRawTy) } == LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(destRawTy) }
        } else {
            0u32
        }
        let destPtrTy = unsafe { LLVMPointerType(i8Type, destAddrSpace) }
        let sourceRawTy = unsafe { LLVMTypeOf(args[2]) }
        let sourceAddrSpace = if (!sourceRawTy.isNull() &&
            unsafe { LLVMGetTypeKind(sourceRawTy) } == LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(sourceRawTy) }
        } else {
            0u32
        }
        let sourcePtrTy = unsafe { LLVMPointerType(i8Type, sourceAddrSpace) }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(i64Type)
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreatePointerCast(args[0], destPtrTy, name: "gcread.agg.dest"))
        fixedArgs.add(CreatePointerCast(args[1], CGType.GetRefType(GetLLVMContext()), name: "gcread.agg.base"))
        fixedArgs.add(CreatePointerCast(args[2], sourcePtrTy, name: "gcread.agg.source"))
        fixedArgs.add(CreateZExtOrTrunc(args[3], i64Type, name: "gcread.agg.size"))
        let call = CreateIntrinsicCallNoInvoke("llvm.cj.gcread.struct", overloadedTypes, fixedArgs)
        SetAggTypeMetadata(call, structType)
        SetHeapSlotMetadata(call, args[1], args[2])
        return call
    }

    public func CreateGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateIndexedGEP(elementType, pointer, indices, name, true)
    }

    public func CreateInBoundsGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateGEP(elementType, pointer, indices, name: name)
    }

    public func CreateRawGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        return CreateIndexedGEP(elementType, pointer, indices, name, false)
    }

    private func CreateIndexedGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, indices: ArrayList<LLVMValueRef>,
        name: String, inBounds: Bool): LLVMValueRef {
        if (indices.isEmpty()) {
            return pointer
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let idxPtr = operands.Copy(indices)
            let count = UInt32(indices.size)
            result = if (inBounds) {
                unsafe { LLVMBuildInBoundsGEP2(builder.raw, elementType, pointer, idxPtr, count, nameCString.value) }
            } else {
                unsafe { LLVMBuildGEP2(builder.raw, elementType, pointer, idxPtr, count, nameCString.value) }
            }
        }
        PropagateBasePtr(pointer, result)
        return result
    }

    public func CreateStructGEP(elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildStructGEP2(builder.raw, elementType, pointer, index, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildStructGEP2(builder.raw, elementType, pointer, index, nameCString.value) }
            }
        }
        PropagateBasePtr(pointer, result)
        if (GetCGContext().IsProvenHeapSlot(pointer) &&
            (GetPointerAddressSpace(pointer) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    // These intermediate names are useful when inspecting debug IR. Optimized
    // bitcode only needs the name supplied for the field address itself.
    private func AddressTemporaryName(prefix: String, suffix: String): String {
        return if (nameAddressTemporaries) { prefix + suffix } else { "" }
    }

    public func CreateGEP(cgVal: CGValue, idxList: ArrayList<UInt64>, name!: String = ""): CGValue {
        var ret = cgVal.GetRawValue()
        let pointerCGType = cgVal.GetCGType() ?? throw IllegalArgumentException("expected CGValue with CGType")
        var eleType = pointerCGType.GetPointeeCGType() ?? throw IllegalArgumentException("expected pointer CGType")
        var basePtr = GetTrackedBasePtr(ret)
        var hasSkippedTypeInfo = basePtr.isSome() && !eleType.IsReference()
        var provenHeapSlot = GetCGContext().IsProvenHeapSlot(ret) &&
            (GetPointerAddressSpace(ret) ?? 0u32) == 1u32
        let retType = unsafe { LLVMTypeOf(ret) }
        if (basePtr.isNone() && eleType.GetSize().isNone() && !retType.isNull() &&
            unsafe { LLVMGetTypeKind(retType) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(retType) } == 1u32) {
            basePtr = Some(ret)
        }
        for (idx in idxList) {
            if (eleType.IsReference() || eleType.IsOptionLikeRef()) {
                basePtr = Some(ret)
            }
            let stepEleIsStaticHeap = IsStaticHeapClassOrRawArrayType(eleType.GetOriginal()) &&
                IsProvenManagedHeapBase(ret)
            var stepSkippedHeader = false
            let offsetForAutoEnv = if (IsAutoEnvType(eleType.GetOriginal())) { 2u64 } else { 0u64 }
            if (chirExpr.isSome() && eleType.GetSize().isNone()) {
                let typeInfo = CreateTypeInfo(eleType.GetOriginal())
                let preOffset = if (eleType.GetOriginal().IsRawArray()) { RuntimeLayout.ArrayLengthSize } else { 0u64 }
                var offset = CallGetFieldOffset(typeInfo, idx + offsetForAutoEnv, preOffset)
                var skipPayloadOffset = false
                if (let Some(currentFunction) <- cgFunction) {
                    let rawFunction = currentFunction.GetRawFunction()
                    if (HasAttributeAtIndex(rawFunction, UInt32.Max, HAS_WITH_TI_WRAPPER_ATTR) ||
                        HasAttributeAtIndex(rawFunction, UInt32.Max, THIS_PARAM_HAS_BP)) {
                        if (let Some(expr) <- chirExpr && expr.state.Root().paramLen > 0) {
                            if (let Some(receiver) <- cgMod.GetMappedValue(expr.state.ParameterAt(0))) {
                                let raw = receiver.GetRawValue()
                                skipPayloadOffset = !raw.isNull() && raw.toUIntNative() == ret.toUIntNative()
                            }
                        }
                    }
                }
                if (skipPayloadOffset) {
                    // CJNativeIRBuilder.cpp:1256: headerless this consumes the one-header budget.
                    hasSkippedTypeInfo = true
                    stepSkippedHeader = true
                } else if (!hasSkippedTypeInfo) {
                    let payloadOffset = unsafe {
                        LLVMConstInt(LLVMTypeOf(offset), GetPayloadOffset(), 0)
                    }
                    offset = CreateBinary(ExprKind.ADD, offset, payloadOffset)
                    hasSkippedTypeInfo = true
                }
                let indices = ArrayList<LLVMValueRef>()
                indices.add(offset)
                ret = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ret, indices,
                    name: name)
            } else if (let Some(classCGType) <- (eleType as CGClassType)) {
                ret = GetPayloadFromObject(ret)
                let layoutType = classCGType.GetLayoutType()
                ret = CreateBitCast(ret, unsafe { LLVMPointerType(layoutType, 1u32) }, name: AddressTemporaryName(name, ".payload"))
                ret = CreateStructGEP(layoutType, ret, UInt32(idx + offsetForAutoEnv), name: name)
            } else if (let Some(arrayCGType) <- (eleType as CGArrayType)) {
                let rawArrayTy = (arrayCGType.GetOriginal() as RawArrayType) ??
                    throw IllegalArgumentException("expected raw array type")
                ret = GetArrayElementAddr(rawArrayTy, ret, GetInt64(Int64(idx)), false)
            } else {
                let retRawType = unsafe { LLVMTypeOf(ret) }
                let retAddrspace = if (!retRawType.isNull() &&
                    unsafe { LLVMGetTypeKind(retRawType) } == LLVM_POINTER_TYPE_KIND) {
                    unsafe { LLVMGetPointerAddressSpace(retRawType) }
                } else {
                    0u32
                }
                ret = CreateBitCast(ret, unsafe { LLVMPointerType(eleType.GetLLVMType(), retAddrspace) },
                    name: AddressTemporaryName(name, ".base"))
                ret = CreateStructGEP(eleType.GetLLVMType(), ret, UInt32(idx), name: name)
            }
            if (stepEleIsStaticHeap && !stepSkippedHeader) {
                provenHeapSlot = true
            }
            if (let Some(arrayCGTypeForUpdate) <- (eleType as CGArrayType)) {
                eleType = arrayCGTypeForUpdate.GetElementCGType() ??
                    throw IllegalArgumentException("expected array element CGType")
            } else {
                eleType = eleType.GetContainedTypeAt(idx + offsetForAutoEnv)
                if (!eleType.GetOriginal().IsGeneric()) {
                    let retRawType = unsafe { LLVMTypeOf(ret) }
                    let retAddrspace = if (!retRawType.isNull() &&
                        unsafe { LLVMGetTypeKind(retRawType) } == LLVM_POINTER_TYPE_KIND) {
                        unsafe { LLVMGetPointerAddressSpace(retRawType) }
                    } else {
                        0u32
                    }
                    ret = CreateBitCast(ret, unsafe { LLVMPointerType(eleType.GetLLVMType(), retAddrspace) },
                        name: AddressTemporaryName(name, ".cast"))
                }
            }
            if (let Some(trackedBase) <- basePtr) {
                TrackBasePtr(ret, trackedBase)
            }
        }
        if (provenHeapSlot && (GetPointerAddressSpace(ret) ?? 0u32) == 1u32) {
            if (let Some(trackedBase) <- GetTrackedManagedBase(ret)) {
                if (IsProvenManagedHeapBase(trackedBase)) {
                    GetCGContext().MarkProvenHeapSlot(ret)
                }
            }
        }
        let refTy = GetCGContext().GetCHIRBuilder().context.GetRefTy(eleType.GetOriginal())
        return CGValue(ret, CGType.GetOrCreate(cgMod, refTy))
    }

    public func GetPayloadFromObject(objectValue: LLVMValueRef): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let objectSlotType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
        // C++: CJNativeIRBuilder.cpp:2199-2204 GetPayloadFromObject; object header is always
        // ObjectHeaderSize (8 bytes), so payload is 2 pointer slots on 32-bit targets and 1 on 64-bit.
        let objectSlot = CreateBitCast(objectValue, objectSlotType, name: AddressTemporaryName("", "obj.payload.slot"))
        CJC_ASSERT(RuntimeLayout.ObjectHeaderSize % GetPtrSize() == 0u64)
        let headerSlots = RuntimeLayout.ObjectHeaderSize / GetPtrSize()
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), headerSlots, 0) })
        let payload = CreateRawGEP(i8PtrType, objectSlot, indices, name: AddressTemporaryName("", "obj.payload"))
        TrackBasePtr(payload, objectValue)
        return payload
    }

    public func CallIntrinsicNull(): LLVMValueRef {
        return unsafe { LLVMConstNull(CGType.GetRefType(GetLLVMContext())) }
    }

    public func CallIntrinsicIsNull(value: LLVMValueRef): LLVMValueRef {
        return CreateICmp(LLVMIntPredicate.EQ, value, CallIntrinsicNull())
    }

    public func CallIntrinsicIsNonNull(value: LLVMValueRef): LLVMValueRef {
        return CreateICmp(LLVMIntPredicate.NE, value, CallIntrinsicNull())
    }

    public func CreateConstGEP1_32(elementType: LLVMTypeRef, pointer: LLVMValueRef, index: UInt32,
        name!: String = ""): LLVMValueRef {
        return CreateGEP(elementType, pointer,
            ArrayList<LLVMValueRef>([unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw),
                UInt64(index), 0) }]), name: name)
    }

    public func CreateEnumGEP(field: ArenaExpr): LLVMValueRef {
        CJC_ASSERT(field.IndexPath().size == 1)
        if (field.IndexPath()[0] == 0u64) {
            return GetEnumTag(field)
        }
        let resultValue = GetEnumAssociatedValue(field)
        if (let Some(enumCGType) <- (CGType.GetOrCreate(cgMod,
            field.Result().getOrThrow().GetType().getOrThrow()) as CGEnumType)) {
            if (enumCGType.IsOptionLikeRef()) {
                LLVMSetInstructionMetadata(GetLLVMContext(), resultValue, "untrusted_ref",
                    GetCGContext().GetEmptyMDTuple())
            }
        }
        return resultValue
    }

    public func GetEnumTag(field: ArenaExpr): LLVMValueRef {
        let cgEnum = cgMod.GetMappedValue(field.Operand(0)).getOrThrow()
        CJC_ASSERT(field.Operand(0).GetType().getOrThrow().IsEnum())
        let enumValue = cgEnum.GetRawValue()
        let chirType = (field.Operand(0).GetType().getOrThrow() as EnumType).getOrThrow()
        let cgEnumType = (CGType.GetOrCreate(cgMod, chirType) as CGEnumType).getOrThrow()
        let enumKind = cgEnumType.GetCGEnumTypeKind()
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED) {
            return enumValue
        }
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) {
            let payload = GetPayloadFromObject(enumValue)
            let tagType = CGType.GetOrCreate(cgMod, field.Result().getOrThrow().GetType().getOrThrow()).GetLLVMType()
            return CreateLoad(tagType, CreateBitCast(payload, unsafe { LLVMPointerType(tagType, 1u32) }))
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF) {
            let tagType = CGType.GetOrCreate(cgMod, field.Result().getOrThrow().GetType().getOrThrow()).GetLLVMType()
            return CreateLoad(tagType, CreateBitCast(enumValue, unsafe { LLVMPointerType(tagType, 0u32) }))
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T) {
            let i1Type = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            let payload = GetPayloadFromObject(enumValue)
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["ref", "nonRef", "end"]))
            if (blocks.size != 3) {
                return LLVMNullValue()
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(chirType.GetTypeArgs()[0]), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            let refPayload = CallGCRead(ArrayList<LLVMValueRef>([enumValue, payload]))
            let refResult = if (cgEnumType.IsAntiOptionLike()) {
                CallIntrinsicIsNonNull(refPayload)
            } else {
                CallIntrinsicIsNull(refPayload)
            }
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefResult = CreateLoad(i1Type, CreateBitCast(payload, unsafe { LLVMPointerType(i1Type, 1u32) }))
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let phi = CreatePHI(i1Type)
            AddIncoming(phi, ArrayList<LLVMValueRef>([refResult, nonRefResult]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return phi
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF) {
            return if (cgEnumType.IsAntiOptionLike()) {
                CallIntrinsicIsNonNull(cgEnum.GetRawValue())
            } else {
                CallIntrinsicIsNull(cgEnum.GetRawValue())
            }
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF) {
            let i1Type = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
            if (cgEnumType.GetSize().isSome()) {
                let enumType = cgEnumType.GetLLVMType()
                let addrSpace = GetPointerAddressSpace(enumValue) ?? 0u32
                let casted = CreateBitCast(enumValue, unsafe { LLVMPointerType(enumType, addrSpace) })
                return CreateLoad(i1Type, CreateStructGEP(enumType, casted, 0u32))
            }
            let casted = CreateBitCast(GetPayloadFromObject(enumValue), unsafe { LLVMPointerType(i1Type, 1u32) })
            return CreateLoad(i1Type, casted)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE) {
            return GetInt32(0)
        }
        CJC_ASSERT(false)
        return LLVMNullValue()
    }

    private func GetOptionLikeNonRefAssociatedValue(enumType: Type, associatedValueType: Type,
        enumValueWithTI: LLVMValueRef): LLVMValueRef {
        let associatedValueTypeTI = CreateTypeInfo(associatedValueType)
        let sizeOfAssociatedValueType = GetLayoutSize_32(associatedValueType)
        let nonRefResult = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>(
            [associatedValueTypeTI, sizeOfAssociatedValueType]), isLocal: associatedValueType.IsLocalRegion())
        let typeInfo = CreateTypeInfo(enumType)
        let associatedValOffset = CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>(
            [typeInfo, GetInt64(1), GetInt32(Int64(GetPayloadOffset()))]))
        let associatedValPtr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) },
            enumValueWithTI, ArrayList<LLVMValueRef>([associatedValOffset]))
        CallGCReadGeneric(nonRefResult, enumValueWithTI, associatedValPtr, sizeOfAssociatedValueType)
        return nonRefResult
    }

    private func GetCommonEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let elemTypes = ArrayList<LLVMTypeRef>()
        var isSized = true
        let args = field.Operand(0).GetType().getOrThrow().GetTypeArgs()
        var argIdx: Int64 = 0
        while (argIdx < args.size) {
            let cgType = CGType.GetOrCreate(cgMod, args[argIdx])
            if (cgType.GetSize().isSome()) {
                elemTypes.add(cgType.GetLLVMType())
            } else {
                isSized = false
                break
            }
            argIdx++
        }
        let enumVal = cgEnum.GetRawValue()
        let associatedValIdx = UInt32(field.IndexPath()[0])
        if (isSized) {
            let layoutType = CreateAnonymousStructType(elemTypes)
            let castedEnumValPtr = CreateBitCast(GetPayloadFromObject(enumVal),
                unsafe { LLVMPointerType(layoutType, 1u32) })
            let fieldPtr = CreateStructGEP(layoutType, castedEnumValPtr, associatedValIdx)
            TrackBasePtr(fieldPtr, enumVal)
            return CreateLoad(elemTypes[Int64(associatedValIdx)], fieldPtr)
        }
        let typeCastExpr = field.Operand(0).DefExpr().getOrThrow()
        let chirEnumType = (typeCastExpr.Operand(0).GetType().getOrThrow() as EnumType).getOrThrow()
        CJC_ASSERT(typeCastExpr.Result().getOrThrow().GetEnumCaseIndex().isSome())
        let typeArgs = ArrayList<Type>()
        for (typeArg in GetGenericArgsFromCHIRType(chirEnumType.GetEnumDef().GetType().getOrThrow())) {
            typeArgs.add(GetTypeInnerType(typeCastExpr.Operand(0).GetType().getOrThrow(), typeArg))
        }
        let fieldType = field.Result().getOrThrow().GetType().getOrThrow()
        let fieldAddrType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetRefTy(fieldType))
        let enumCaseTT = cgMod.GetOrCreateEnumCtorTIOrTT(chirEnumType,
            typeCastExpr.Result().getOrThrow().GetEnumCaseIndex().getOrThrow())
        let enumCaseTI = CallIntrinsicGetTypeInfo(ArrayList<LLVMValueRef>(
            [enumCaseTT, GetInt32(typeArgs.size), CreateTypeInfoArray(typeArgs)]))
        var fieldOffset = CallIntrinsicGetFieldOffset(ArrayList<LLVMValueRef>(
            [enumCaseTI, GetInt64(Int64(associatedValIdx))]))
        fieldOffset = CreateBinary(ExprKind.ADD, fieldOffset,
            unsafe { LLVMConstInt(LLVMTypeOf(fieldOffset), GetPayloadOffset(), 0) })
        var fieldAddr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) },
            enumVal, ArrayList<LLVMValueRef>([fieldOffset]))
        if (!fieldType.IsGeneric()) {
            let fieldCGType = CGType.GetOrCreate(cgMod, fieldType)
            let addrSpace = GetPointerAddressSpace(fieldAddr) ?? 0u32
            fieldAddr = CreateBitCast(fieldAddr, unsafe { LLVMPointerType(fieldCGType.GetLLVMType(), addrSpace) })
        }
        TrackBasePtr(fieldAddr, enumVal)
        return CreateLoad(CGValue(fieldAddr, fieldAddrType))
    }

    private func GetZeroSizeEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let fieldType = field.Result().getOrThrow().GetType().getOrThrow()
        let fieldAddrType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetRefTy(fieldType))
        return CreateLoad(CGValue(cgEnum.GetRawValue(), fieldAddrType))
    }

    private func GetAssociatedNonRefEnumAssociatedValue(field: ArenaExpr, cgEnum: CGValue): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let associatedValIdx = UInt32(field.IndexPath()[0])
        let args = field.Operand(0).GetType().getOrThrow().GetTypeArgs()
        CJC_ASSERT(Int64(associatedValIdx) < args.size)
        let fieldTypes = ArrayList<Type>()
        for (arg in args) {
            fieldTypes.add(arg)
        }
        let fieldPtr = if (CGEnumType.NeedAndroidArm32AlignedEnumLayout(GetCGContext().GetCompileOptions().target)) {
            let layoutType = CGEnumType.GetAndroidArm32AssociatedNonRefLayoutType(cgMod, fieldTypes)
            let casted = CreateBitCast(cgEnum.GetRawValue(), unsafe { LLVMPointerType(layoutType, 0u32) })
            CreateStructGEP(layoutType, casted, associatedValIdx, name: "enum.field.ptr")
        } else {
            let layout = CGEnumType.ComputeAssociatedNonRefLayout(cgMod, fieldTypes)
            let casted = CreateBitCast(cgEnum.GetRawValue(), unsafe { LLVMPointerType(i8Type, 0u32) })
            CreateConstGEP1_32(i8Type, casted, layout.offsets[Int64(associatedValIdx)], name: "enum.field.ptr")
        }
        let retLLVMType = CGType.GetOrCreate(cgMod, field.Result().getOrThrow().GetType().getOrThrow()).GetLLVMType()
        return CreateLoad(retLLVMType, CreateBitCast(fieldPtr, unsafe { LLVMPointerType(retLLVMType, 0u32) }))
    }

    public func GetEnumAssociatedValue(field: ArenaExpr): LLVMValueRef {
        CJC_ASSERT(field.Operand(0).IsLocalVar())
        let typeCast = field.Operand(0).DefExpr().getOrThrow()
        let cgEnumType = (CGType.GetOrCreate(cgMod,
            typeCast.Operand(0).GetType().getOrThrow()) as CGEnumType).getOrThrow()
        let cgEnum = cgMod.GetMappedValue(field.Operand(0)).getOrThrow()
        CJC_ASSERT(field.IndexPath().size == 1)
        let index = field.IndexPath()[0]
        let enumKind = cgEnumType.GetCGEnumTypeKind()
        if (enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
            enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) {
            return GetCommonEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE) {
            return GetZeroSizeEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF) {
            return GetAssociatedNonRefEnumAssociatedValue(field, cgEnum)
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T) {
            CJC_ASSERT(index == 1u64)
            let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["ref", "nonRef", "end"]))
            if (blocks.size != 3) {
                return LLVMNullValue()
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(cgEnumType.GetOriginal().GetTypeArgs()[0]),
                blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            let enumValue = cgEnum.GetRawValue()
            let payload = CreateBitCast(GetPayloadFromObject(enumValue), i8PtrType)
            let refResult = CallGCRead(ArrayList<LLVMValueRef>([enumValue, payload]))
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let associatedValueType = field.Result().getOrThrow().GetType().getOrThrow()
            let nonRefResult = GetOptionLikeNonRefAssociatedValue(cgEnum.GetCGType().getOrThrow().GetOriginal(),
                associatedValueType, enumValue)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let phi = CreatePHI(i8PtrType)
            AddIncoming(phi, ArrayList<LLVMValueRef>([refResult, nonRefResult]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return phi
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF) {
            CJC_ASSERT(index == 1u64)
            return cgEnum.GetRawValue()
        }
        if (enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF) {
            CJC_ASSERT(index == 1u64)
            if (cgEnumType.GetSize().isSome()) {
                let enumVal = cgEnum.GetRawValue()
                let enumType = cgEnumType.GetLLVMType()
                let addrSpace = GetPointerAddressSpace(enumVal) ?? 0u32
                let casted = CreateBitCast(enumVal, unsafe { LLVMPointerType(enumType, addrSpace) })
                let associatedLLVMType = CGType.GetOrCreate(cgMod,
                    field.Result().getOrThrow().GetType().getOrThrow()).GetLLVMType()
                return CreateLoad(associatedLLVMType, CreateStructGEP(enumType, casted, 1u32))
            }
            let associatedValueType = field.Result().getOrThrow().GetType().getOrThrow()
            return GetOptionLikeNonRefAssociatedValue(cgEnum.GetCGType().getOrThrow().GetOriginal(),
                associatedValueType, cgEnum.GetRawValue())
        }
        CJC_ASSERT(false)
        return LLVMNullValue()
    }

    public func CallArrayIntrinsicGetSize(array: LLVMValueRef): LLVMValueRef {
        return LoadArrayLength(GetPayloadFromObject(array))
    }

    private func LoadArrayLength(payload: LLVMValueRef): LLVMValueRef {
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let arrayBaseType = CGType.GetArrayBaseType(GetCGContext())
        let payloadPtr = CreateBitCast(payload,
            unsafe { LLVMPointerType(arrayBaseType, 1u32) }, name: "array.base")
        let ptrToArrayLen = CreateBitCast(payloadPtr, unsafe { LLVMPointerType(i64Type, 1u32) },
            name: "array.len.ptr")
        // Every allocated array has a nonnegative Int64 length, including
        // empty arrays. The header field is a scalar for every element type.
        let length = BuildPlainLoad(i64Type, ptrToArrayLen, "array.len")
        LLVMSetInstructionMetadata(GetLLVMContext(), length, "range", GetCGContext().GetArrayLengthRange())
        // MArray::SetLength initializes the header before allocation returns.
        // Element writes and GC relocation preserve its value.
        LLVMSetInstructionMetadata(GetLLVMContext(), length, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return length
    }

    public func CallArrayIntrinsicIndexCheck(array: LLVMValueRef, index: LLVMValueRef): Unit {
        EmitIndexCheck(CallArrayIntrinsicGetSize(array), index, true)
    }

    public func CallIntrinsicIndexCheck(len: LLVMValueRef, index: LLVMValueRef): Unit {
        EmitIndexCheck(len, index, false)
    }

    private func EmitIndexCheck(len: LLVMValueRef, index: LLVMValueRef, nonnegativeLength: Bool): Unit {
        let indexI64 = CastIntegerToInt64(index)
        let lenI64 = CastIntegerToInt64(len)
        let isThrow = if (nonnegativeLength || (unsafe { LLVMSelfhostIsConstantInt(lenI64) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(lenI64) } <= UInt64(Int64.Max))) {
            // A negative signed index is greater than every legal array length as an unsigned integer.
            CreateICmp(LLVMIntPredicate.UGE, indexI64, lenI64, name: "arr.idx.throw")
        } else {
            let negative = CreateICmp(LLVMIntPredicate.SLT, indexI64, GetInt64(0))
            let pastEnd = CreateICmp(LLVMIntPredicate.SGE, indexI64, lenI64)
            CreateBinary(ExprKind.OR, negative, pastEnd, name: "arr.idx.throw")
        }
        if (unsafe { LLVMSelfhostIsNullConstant(isThrow) } != 0) { return }
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["arr.if.then", "arr.if.else"]))
        if (blocks.size < 2) {
            return
        }
        let idxCheckBr = CreateCondBr(isThrow, blocks[0], blocks[1])
        AttachColdBranchWeights(idxCheckBr, true)
        SetInsertPoint(blocks[0])
        CreateOutOfBoundException()
        let _ = CreateUnreachable()
        SetInsertPoint(blocks[1])
    }

    public func GetArrayElementAddr(rawArrayTy: RawArrayType, array: LLVMValueRef, index: LLVMValueRef,
        isChecked: Bool): LLVMValueRef {
        let payload = GetPayloadFromObject(array)
        if (isChecked) {
            EmitIndexCheck(LoadArrayLength(payload), index, true)
        }
        let arrayLayoutType = CGArrayType.GenerateArrayLayoutType(cgMod, rawArrayTy)
        let typedPayload = CreateBitCast(payload, unsafe { LLVMPointerType(arrayLayoutType, 1u32) },
            name: "arr.payload")
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 0u64, 0) })
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 1u64, 0) })
        indices.add(CastIntegerToInt64(index))
        let elemPtr = CreateInBoundsGEP(arrayLayoutType, typedPayload, indices, name: "arr.idx.get.gep")
        if (IsStaticHeapClassOrRawArrayType(rawArrayTy) && IsProvenManagedHeapBase(array) &&
            (GetPointerAddressSpace(elemPtr) ?? 0u32) == 1u32) {
            GetCGContext().MarkProvenHeapSlot(elemPtr)
        }
        return elemPtr
    }

    public func CallArrayIntrinsicGet(rawArrayTy: RawArrayType, array: LLVMValueRef, index: LLVMValueRef,
        isChecked: Bool): LLVMValueRef {
        let elementCHIRType = rawArrayTy.GetElementType()
        let elementCGType = CGType.GetOrCreate(cgMod, elementCHIRType)
        let elementType = elementCGType.GetLLVMType()
        let rawArrayCGType = CGType.GetOrCreate(cgMod, rawArrayTy)
        var elementPtr = LLVMNullValue()
        if (rawArrayCGType.GetSize().isNone()) {
            var offset = CreateBinary(ExprKind.MUL, GetSize_64(elementCHIRType), index)
            offset = CreateBinary(ExprKind.ADD, offset, GetInt64(Int64(GetPayloadOffset() + RuntimeLayout.ArrayLengthSize)))
            elementPtr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, array,
                ArrayList<LLVMValueRef>([offset]))
            let arrayAddressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(array)) }
            elementPtr = CreateBitCast(elementPtr, unsafe { LLVMPointerType(elementType, arrayAddressSpace) })
            GetCGContext().SetBasePtr(elementPtr, array)
            if (arrayAddressSpace == 1u32 && IsStaticHeapClassOrRawArrayType(rawArrayTy) &&
                IsProvenManagedHeapBase(array)) {
                GetCGContext().MarkProvenHeapSlot(elementPtr)
            }
        } else {
            elementPtr = GetArrayElementAddr(rawArrayTy, array, index, isChecked)
        }
        let loaded = CreateLoad(elementType, elementPtr, name: "arr.idx.get")
        if (elementCHIRType.IsEnum()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "untrusted_ref", GetCGContext().GetEmptyMDTuple())
        }
        return loaded
    }

    public func CallArrayIntrinsicSet(rawArrayTy: RawArrayType, array: LLVMValueRef, index: LLVMValueRef,
        elementValue: CGValue, isChecked: Bool): LLVMValueRef {
        let elementCHIRType = rawArrayTy.GetElementType()
        let elementCGType = CGType.GetOrCreate(cgMod, elementCHIRType)
        let elementType = elementCGType.GetLLVMType()
        let rawArrayCGType = CGType.GetOrCreate(cgMod, rawArrayTy)
        if (rawArrayCGType.GetSize().isNone()) {
            var offset = CreateBinary(ExprKind.MUL, GetSize_64(elementCHIRType), index)
            offset = CreateBinary(ExprKind.ADD, offset, GetInt64(Int64(GetPayloadOffset() + RuntimeLayout.ArrayLengthSize)))
            var fieldAddr = CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, array,
                ArrayList<LLVMValueRef>([offset]))
            let arrayAddressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(array)) }
            fieldAddr = CreateBitCast(fieldAddr, unsafe { LLVMPointerType(elementType, arrayAddressSpace) })
            GetCGContext().SetBasePtr(fieldAddr, array)
            if (arrayAddressSpace == 1u32 && IsStaticHeapClassOrRawArrayType(rawArrayTy) &&
                IsProvenManagedHeapBase(array)) {
                GetCGContext().MarkProvenHeapSlot(fieldAddr)
            }
            let fieldAddrCGType = CGType.GetOrCreate(cgMod,
                GetCGContext().GetCHIRBuilder().context.GetRefTy(elementCHIRType))
            return CreateTypedStoreForAddress(this, elementValue, CGValue(fieldAddr, fieldAddrCGType),
                writeKind: RegionWriteKind(rawArrayTy))
        }
        let rawValue = elementValue.GetRawValue()
        let elementPtr = GetArrayElementAddr(rawArrayTy, array, index, isChecked)
        let kind = unsafe { LLVMGetTypeKind(elementType) }
        if (kind == LLVM_STRUCT_TYPE_KIND || kind == LLVM_ARRAY_TYPE_KIND) {
            return StoreHeapPayload(elementType, array, elementPtr, rawValue)
        } else if (elementType.toUIntNative() == CGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            return CallGCWrite(rawValue, array, elementPtr, GCWriteStrength.STRONG, writeKind: RegionWriteKind(rawArrayTy))
        } else {
            return CreateStore(rawValue, elementPtr)
        }
    }

    public func CallArrayIntrinsicCopy(rawArrayTy: RawArrayType, srcArray: LLVMValueRef): LLVMValueRef {
        let srcLen = CallArrayIntrinsicGetSize(srcArray)
        let dstArray = AllocateArray(rawArrayTy, srcLen)
        if (dstArray.isNull()) {
            return LLVMNullValue()
        }
        CallArrayIntrinsicCopyTo(rawArrayTy, srcArray, dstArray, GetInt64(0), GetInt64(0), srcLen)
        return dstArray
    }

    public func CallArrayIntrinsicCopyTo(rawArrayTy: RawArrayType, srcArray: LLVMValueRef, dstArray: LLVMValueRef,
        srcStart: LLVMValueRef, dstStart: LLVMValueRef, copyLen: LLVMValueRef): LLVMValueRef {
        let elementSizeValue = GetSize_64(rawArrayTy.GetElementType())
        let copyLenI64 = CastIntegerToInt64(copyLen)
        let dataSize = CreateBinary(ExprKind.MUL, copyLenI64, elementSizeValue, name: "arr.data.len")
        let elemType = CGType.GetOrCreate(cgMod, rawArrayTy.GetElementType())
        let elemLLVMType = elemType.GetLLVMType()
        let isRefFree = elemType.GetSize().isSome() && !IsTypeContainsRef(elemLLVMType)
        let arrayLayoutType = CGArrayType.GenerateArrayLayoutType(cgMod, rawArrayTy)
        let srcData = CreateStructGEP(arrayLayoutType, CreateBitCast(GetPayloadFromObject(srcArray),
            unsafe { LLVMPointerType(arrayLayoutType, 1u32) }, name: "src.arr.ptr"), 1u32, name: "src.arr.data")
        let dstData = CreateStructGEP(arrayLayoutType, CreateBitCast(GetPayloadFromObject(dstArray),
            unsafe { LLVMPointerType(arrayLayoutType, 1u32) }, name: "dst.arr.ptr"), 1u32, name: "dst.arr.data")
        let srcIndex = CastIntegerToInt64(srcStart)
        let dstIndex = CastIntegerToInt64(dstStart)
        // CJIRVerifier.cpp:1874-1947 recognizes the (0, 1) ArrayLayout
        // selector followed by an element GEP or a byte GEP.
        let (srcArrPtr, dstArrPtr) = if (isRefFree &&
            elemType.GetSize().getOrThrow() == Int64(cgMod.GetTypeSize(elemLLVMType))) {
            let elementPtrType = unsafe { LLVMPointerType(elemLLVMType, 1u32) }
            (CreateGEP(elemLLVMType, CreateBitCast(srcData, elementPtrType),
                ArrayList<LLVMValueRef>([srcIndex]), name: "src.arr.elem"),
                CreateGEP(elemLLVMType, CreateBitCast(dstData, elementPtrType),
                ArrayList<LLVMValueRef>([dstIndex]), name: "dst.arr.elem"))
        } else {
            let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
            let bytePtrType = unsafe { LLVMPointerType(i8Type, 1u32) }
            let srcByteIndex = CreateBinary(ExprKind.MUL, srcIndex, elementSizeValue, name: "src.index")
            let dstByteIndex = CreateBinary(ExprKind.MUL, dstIndex, elementSizeValue, name: "dst.index")
            (CreateGEP(i8Type, CreateBitCast(srcData, bytePtrType),
                ArrayList<LLVMValueRef>([srcByteIndex]), name: "src.arr.i8"),
                CreateGEP(i8Type, CreateBitCast(dstData, bytePtrType),
                ArrayList<LLVMValueRef>([dstByteIndex]), name: "dst.arr.i8"))
        }
        let copy = ArrayCopyToInfo(srcArray, dstArray, srcArrPtr, dstArrPtr, dataSize, elemType)
        if (isRefFree) {
            // Keep the full range in one memmove so either overlap direction works.
            CreateCopyTo(copy)
        } else {
            ArrayCopyInChunks(copy)
        }
        return LLVMNullValue()
    }

    public func AcquireRawData(args: ArenaOperands): LLVMValueRef {
        let llvmArgs = ArrayList<LLVMValueRef>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            llvmArgs.add(cgMod.GetMappedCGValue(arg).GetRawValue())
        }
        CJC_ASSERT(llvmArgs.size == 1)
        let int1Ty = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
        let tmp = CreateEntryAlloca(int1Ty)
        let _ = CreateStore(GetFalse(), tmp)
        let isCopyPtr = CreateBitCast(tmp, unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) })
        let callArgs = ArrayList<LLVMValueRef>()
        callArgs.add(llvmArgs[0])
        callArgs.add(isCopyPtr)
        return CreateIntrinsicCall("llvm.cj.acquire.rawdata", ArrayList<LLVMTypeRef>(), callArgs)
    }

    public func ReleaseRawData(args: ArenaOperands): LLVMValueRef {
        let llvmArgs = ArrayList<LLVMValueRef>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            llvmArgs.add(cgMod.GetMappedCGValue(arg).GetRawValue())
        }
        CJC_ASSERT(llvmArgs.size == 2)
        let mode = unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), 0u64, 0) }
        let callArgs = ArrayList<LLVMValueRef>()
        callArgs.add(llvmArgs[0])
        callArgs.add(llvmArgs[1])
        callArgs.add(mode)
        return CreateIntrinsicCall("llvm.cj.release.rawdata", ArrayList<LLVMTypeRef>(), callArgs)
    }

    public func CallArrayInit(arrPtr: LLVMValueRef, arrayLen: LLVMValueRef, elemValue: LLVMValueRef,
        arrTy: RawArrayType, fresh!: Bool = false): Unit {
        if (unsafe { LLVMSelfhostIsNullConstant(elemValue) } != 0) {
            return
        }
        let arrayType = CGArrayType.GenerateArrayLayoutType(cgMod, arrTy)
        let elemCGType = CGType.GetOrCreate(cgMod, arrTy.GetElementType())
        if (elemCGType.GetSize().isNone()) {
            InitArrayDataUG(this, arrPtr, arrayLen, elemValue, arrayType, arrTy)
            return
        }
        let elemType = unsafe { LLVMTypeOf(elemValue) }
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([
            GenNameForBB("arr.init.non-opt"), GenNameForBB("arr.init.opt")]))
        CJC_ASSERT(blocks.size >= 2)
        let nonOptBB = blocks[0]
        let optBB = blocks[1]
        var isValNull = LLVMNullValue()
        if (IsFPType(elemType)) {
            try (name = InstructionName("val.is-zero")) {
                isValNull = unsafe { LLVMBuildFCmp(builder.raw, LLVMRealPredicateValue(LLVMRealPredicate.OEQ),
                    elemValue, LLVMConstReal(elemType, 0.0), name.value) }
            }
        } else {
            isValNull = CreateICmp(LLVMIntPredicate.EQ, elemValue, unsafe { LLVMConstNull(elemType) },
                name: "val.is-null")
        }
        let isZeroSize = CreateICmp(LLVMIntPredicate.EQ, arrayLen, GetInt64(0), name: "size.is-zero")
        CreateCondBr(CreateBinary(ExprKind.OR, isZeroSize, isValNull), optBB, nonOptBB)
        SetInsertPoint(nonOptBB)
        let typeSize = GetCGModule().GetTypeSize(elemType)
        CJC_ASSERT(typeSize > 0u64)
        if (typeSize == 1u64) {
            InitByteArrayData(this, arrPtr, arrayLen, elemValue, arrayType)
            CreateBr(optBB)
            SetInsertPoint(optBB)
            return
        }
        InitArrayData(this, arrPtr, arrayLen, elemValue, arrayType, arrTy, RegionWriteKind(arrTy), fresh)
        CreateBr(optBB)
        SetInsertPoint(optBB)
    }

    public func CreateVArrayGEP(varrayPtr: CGValue, indices: ArrayList<LLVMValueRef>,
        name!: String = ""): LLVMValueRef {
        indices.add(GetInt64(0), at: 0)
        let elementType = varrayPtr.GetCGType().getOrThrow().GetPointeeCGType().getOrThrow().GetLLVMType()
        let varrayType = if (!elementType.isNull() &&
            unsafe { LLVMGetTypeKind(elementType) } == LLVM_ARRAY_TYPE_KIND) {
            elementType
        } else {
            LLVMNullType()
        }
        return CreateGEP(varrayType, varrayPtr.GetRawValue(), indices, name: name)
    }

    public func VArrayInitedByLambda(varrayLen: LLVMValueRef, autoEnv: CGValue,
        vArrayType: VArrayType): LLVMValueRef {
        let autoEnvCGType = autoEnv.GetCGType().getOrThrow()
        let autoEnvClassTy = (autoEnvCGType.GetOriginal().StripAllRefs() as ClassType).getOrThrow()
        let autoEnvClsDef = autoEnvClassTy.GetClassDef()
        let methods = autoEnvClsDef.GetMethods()
        CJC_ASSERT(methods.size == 1)
        let abstractMethod = methods[methods.size - 1]
        let abstractMethodIdx = GetMethodIdxInAutoEnvObject(abstractMethod.GetSrcCodeIdentifier())
        let initFuncCGType = (CGType.GetOrCreate(cgMod, abstractMethod.GetType().getOrThrow(),
            extraInfo: TypeExtraInfo(0u32, true, false, true, ArrayList<Type>())) as CGFunctionType).getOrThrow()
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let autoEnvPayload = GetPayloadFromObject(autoEnv.GetRawValue())
        let autoEnvPayloadPtr = CreateBitCast(autoEnvPayload, unsafe { LLVMPointerType(i8PtrType, 1u32) })
        let funcPtrIndices = ArrayList<LLVMValueRef>()
        funcPtrIndices.add(unsafe {
            LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), abstractMethodIdx, 0)
        })
        var initFuncPtr = CreateGEP(i8PtrType, autoEnvPayloadPtr, funcPtrIndices, name: "virtualFPtr")
        initFuncPtr = CreateLoad(i8PtrType, initFuncPtr)
        initFuncPtr = CreateBitCast(initFuncPtr, unsafe { LLVMPointerType(initFuncCGType.GetLLVMFunctionType(), 0u32) })

        let arrayCGType = CGType.GetOrCreate(cgMod, vArrayType)
        let varrPtr = CreateEntryAlloca(arrayCGType, name: "varray.initialized.by.lambda")
        let blockNames = ArrayList<String>()
        blockNames.add(GenNameForBB("varr.init.start"))
        blockNames.add(GenNameForBB("varr.init.body"))
        blockNames.add(GenNameForBB("varr.init.end"))
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        let startBB = blocks[0]
        let bodyBB = blocks[1]
        let endBB = blocks[2]
        CreateBr(startBB)

        SetInsertPoint(startBB)
        let indexCGType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetInt64Ty())
        let iterator = CreateEntryAlloca(indexCGType, name: "iterator")
        CreateStore(GetInt64(0), iterator)
        CreateBr(bodyBB)

        SetInsertPoint(bodyBB)
        let index = CreateLoad(indexCGType.GetLLVMType(), iterator)
        let cgValueOfIdx = CGValue(index, indexCGType)
        let args = ArrayList<CGValue>()
        args.add(autoEnv)
        args.add(cgValueOfIdx)
        let value = CreateCallOrInvoke(initFuncCGType, initFuncPtr, args)
        let elemType = vArrayType.GetElementType()
        let elemCGType = CGType.GetOrCreate(cgMod, elemType)
        let elemRefType = GetCGContext().GetCHIRBuilder().context.GetRefTy(elemType)
        let elemPtrCGType = CGType.GetOrCreate(cgMod, elemRefType)
        let elemIndices = ArrayList<LLVMValueRef>()
        elemIndices.add(GetInt64(0))
        elemIndices.add(index)
        let elemPtr = CreateGEP(arrayCGType.GetLLVMType(), varrPtr, elemIndices, name: "varr.idx")
        if (elemCGType.IsVArrayType() || elemCGType.IsStructType()) {
            CreateStore(CGValue(value, elemPtrCGType), CGValue(elemPtr, elemPtrCGType))
        } else {
            CreateStore(CGValue(value, elemCGType), CGValue(elemPtr, elemPtrCGType))
        }

        let incremented = CreateBinary(ExprKind.ADD, index, GetInt64(1), name: "iterator.next")
        CreateStore(incremented, iterator)
        let cmpResult = CreateICmp(LLVMIntPredicate.SLT, incremented, varrayLen, name: "iterator.size.cmp")
        CreateCondBr(cmpResult, bodyBB, endBB)

        SetInsertPoint(endBB)
        return varrPtr
    }

    public func VArrayInitedByItem(varrayLen: LLVMValueRef, cgVal: CGValue, vArrayType: Type): LLVMValueRef {
        let arrayCGType = CGType.GetOrCreate(cgMod, vArrayType)
        let arrayType = arrayCGType.GetLLVMType()
        let varrPtr = CreateEntryAlloca(arrayCGType, name: "varray.initialized.by.item")
        let blockNames = ArrayList<String>()
        blockNames.add(GenNameForBB("varr.init.start"))
        blockNames.add(GenNameForBB("varr.init.body"))
        blockNames.add(GenNameForBB("varr.init.end"))
        let blocks = CreateAndInsertBasicBlocks(blockNames)
        let startBB = blocks[0]
        let bodyBB = blocks[1]
        let endBB = blocks[2]
        CreateBr(startBB)

        SetInsertPoint(startBB)
        let indexCGType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetInt64Ty())
        let iterator = CreateEntryAlloca(indexCGType, name: "iterator")
        CreateStore(GetInt64(0), iterator)
        CreateBr(bodyBB)

        SetInsertPoint(bodyBB)
        let index = CreateLoad(indexCGType.GetLLVMType(), iterator)
        let elemIndices = ArrayList<LLVMValueRef>()
        elemIndices.add(GetInt64(0))
        elemIndices.add(index)
        let elemPtr = CreateGEP(arrayType, varrPtr, elemIndices, name: "varr.idx")
        let vArrayTypeValue = (vArrayType as VArrayType).getOrThrow()
        let elementRefTy = GetCGContext().GetCHIRBuilder().context.GetRefTy(vArrayTypeValue.GetElementType())
        let elementPtrCGType = CGType.GetOrCreate(cgMod, elementRefTy)
        CreateStore(cgVal, CGValue(elemPtr, elementPtrCGType))
        let incremented = CreateBinary(ExprKind.ADD, index, GetInt64(1), name: "iterator.next")
        CreateStore(incremented, iterator)
        let cmpResult = CreateICmp(LLVMIntPredicate.SLT, incremented, varrayLen, name: "iterator.size.cmp")
        CreateCondBr(cmpResult, bodyBB, endBB)

        SetInsertPoint(endBB)
        return varrPtr
    }

    public func CreatePHI(valueType: LLVMTypeRef, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildPhi(builder.raw, valueType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildPhi(builder.raw, valueType, nameCString.value) }
        }
        return result
    }

    public func AddIncoming(phi: LLVMValueRef, values: ArrayList<LLVMValueRef>,
        blocks: ArrayList<LLVMBasicBlockRef>): Unit {
        if (values.size != blocks.size) {
            throw IllegalArgumentException("PHI incoming values and blocks must have the same length")
        }
        if (values.isEmpty()) {
            return
        }
        let valuePtr = operands.Copy(values)
        let blockPtr = incomingBlocks.Copy(blocks)
        unsafe { LLVMAddIncoming(phi, valuePtr, blockPtr, UInt32(values.size)) }
        // baseprop: CreatePHI has no operands yet; propagate when incomings land.
        // C++ IRBuilder.h:183-191 only BitCast; PHI join is selfhost guard.
        PropagateBasePtrFromOperands(phi, values)
    }

    public func CreateSelect(cond: LLVMValueRef, trueValue: LLVMValueRef, falseValue: LLVMValueRef,
        name!: String = ""): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMBuildSelect(builder.raw, cond, trueValue, falseValue, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildSelect(builder.raw, cond, trueValue, falseValue, nameCString.value) }
            }
        }
        // baseprop: same invariant as BitCast (IRBuilder.h:183-191) for multi-arm join.
        PropagateBasePtrFromOperands(result, ArrayList<LLVMValueRef>([trueValue, falseValue]))
        return result
    }

    public func CreateBitCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "bitcast"): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty() || (!nameAddressTemporaries && name == "bitcast")) {
            result = unsafe { LLVMBuildBitCast(builder.raw, value, destType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMBuildBitCast(builder.raw, value, destType, nameCString.value) }
            }
        }
        if (let Some(basePtr) <- GetCGContext().GetBasePtrOf(value)) {
            if (IsDebugAssertEnabled()) {
                CJC_ASSERT((GetPointerAddressSpace(value) ?? 0u32) == 1u32)
            }
            GetCGContext().SetBasePtr(result, basePtr)
        }
        if (GetCGContext().IsProvenHeapSlot(value) &&
            (GetPointerAddressSpace(value) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32 &&
            unsafe { LLVMIsAAddrSpaceCastInst(result) }.isNull()) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    public func CreateTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "trunc"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildTrunc(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildTrunc(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateZExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "zext"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildZExt(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildZExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateZExtOrTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "zextortrunc"): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(value) }
        let valueWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        let destWidth = unsafe { LLVMGetIntTypeWidth(destType) }
        if (valueWidth == destWidth) {
            return value
        }
        if (valueWidth < destWidth) {
            return CreateZExt(value, destType, name: name)
        }
        return CreateTrunc(value, destType, name: name)
    }

    public func CreateSExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "sext"): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildSExt(builder.raw, value, destType, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildSExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateSExtOrTrunc(value: LLVMValueRef, destType: LLVMTypeRef,
        name!: String = "sextortrunc"): LLVMValueRef {
        let valueWidth = unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(value)) }
        let destWidth = unsafe { LLVMGetIntTypeWidth(destType) }
        if (valueWidth == destWidth) {
            return value
        }
        if (valueWidth < destWidth) {
            return CreateSExt(value, destType, name: name)
        }
        return CreateTrunc(value, destType, name: name)
    }

    public func CreateFPTrunc(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptrunc"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPTrunc(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPExt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fpext"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPExt(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPToUI(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptoui"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPToUI(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateFPToSI(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "fptosi"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildFPToSI(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateUIToFP(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "uitofp"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildUIToFP(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateSIToFP(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "sitofp"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildSIToFP(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreatePtrToInt(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "ptrtoint"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildPtrToInt(builder.raw, value, destType, nameCString.value) }
        }
        // baseprop: keep base across integer relay so CreateIntToPtr can restore it.
        if (let Some(basePtr) <- GetTrackedBasePtr(value)) {
            TrackBasePtr(result, basePtr)
        }
        return result
    }

    public func CreateIntToPtr(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "inttoptr"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildIntToPtr(builder.raw, value, destType, nameCString.value) }
        }
        // baseprop: integer→pointer cannot invent a base. Propagate if present;
        // dest addrspace(1) without base is an explicit ICE (no silent untracked managed ptr).
        if (let Some(basePtr) <- GetTrackedBasePtr(value)) {
            TrackBasePtr(result, basePtr)
        } else if (!destType.isNull() &&
            unsafe { LLVMGetTypeKind(destType) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(destType) } == 1u32) {
            InternalError(
                "baseprop: CreateIntToPtr to addrspace(1) without tracked basePtr")
        }
        return result
    }

    public func CreatePointerCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "ptrcast"): LLVMValueRef {
        var result = LLVMNullValue()
        if (name.isEmpty()) {
            result = unsafe { LLVMSelfhostCreatePointerCast(builder.raw, value, destType, EMPTY_CSTRING) }
        } else {
            try (nameCString = InstructionName(name)) {
                result = unsafe { LLVMSelfhostCreatePointerCast(builder.raw, value, destType, nameCString.value) }
            }
        }
        if (let Some(basePtr) <- GetCGContext().GetBasePtrOf(value)) {
            if (IsDebugAssertEnabled()) {
                CJC_ASSERT((GetPointerAddressSpace(value) ?? 0u32) == 1u32)
            }
            GetCGContext().SetBasePtr(result, basePtr)
        }
        if (GetCGContext().IsProvenHeapSlot(value) &&
            (GetPointerAddressSpace(value) ?? 0u32) == 1u32 &&
            (GetPointerAddressSpace(result) ?? 0u32) == 1u32 &&
            unsafe { LLVMIsAAddrSpaceCastInst(result) }.isNull()) {
            GetCGContext().MarkProvenHeapSlot(result)
        }
        return result
    }

    public func CreateBitOrPointerCast(value: LLVMValueRef, destType: LLVMTypeRef,
        name!: String = ""): LLVMValueRef {
        let sourceType = unsafe { LLVMTypeOf(value) }
        if (unsafe { LLVMGetTypeKind(sourceType) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetTypeKind(destType) } == LLVM_POINTER_TYPE_KIND) {
            return CreatePointerCast(value, destType, name: name)
        }
        return CreateBitCast(value, destType, name: name)
    }

    public func CreateAddrSpaceCast(value: LLVMValueRef, destType: LLVMTypeRef, name!: String = "addrspacecast"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildAddrSpaceCast(builder.raw, value, destType, nameCString.value) }
        }
        return result
    }

    public func CreateUnreachable(): LLVMValueRef {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return LLVMNullValue()
        }
        if (!unsafe { LLVMGetBasicBlockTerminator(currentBlock) }.isNull()) {
            return LLVMNullValue()
        }
        return unsafe { LLVMBuildUnreachable(builder.raw) }
    }

    public func GetLandingPadType(): LLVMTypeRef {
        return unsafe { LLVMTokenTypeInContext(GetLLVMContext().raw) }
    }

    public func CreateLandingPad(landingPadType: LLVMTypeRef, numClauses: UInt32,
        name!: String = "landingpad"): LLVMValueRef {
        // A retained import can have a declaration cached before its body is emitted.
        let function = GetInsertFunction()
        if (!function.isNull() && !cgMod.HasPersonalityFunction(function)) {
            cgMod.SetExceptionIntrinsicPersonality(function)
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe {
                LLVMBuildLandingPad(builder.raw, landingPadType, LLVMNullValue(), numClauses, nameCString.value)
            }
        }
        return result
    }

    public func CreateLandingPad(numClauses: UInt32, name!: String = "landingpad"): LLVMValueRef {
        return CreateLandingPad(GetLandingPadType(), numClauses, name: name)
    }

    public func AddLandingPadClause(landingPad: LLVMValueRef, clause: LLVMValueRef): Unit {
        if (!landingPad.isNull() && !clause.isNull()) {
            unsafe { LLVMAddClause(landingPad, clause) }
        }
    }

    public func AddLandingPadCatchAllClause(landingPad: LLVMValueRef): Unit {
        let catchAll = unsafe {
            LLVMConstNull(LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32))
        }
        AddLandingPadClause(landingPad, catchAll)
    }

    public func GetLandingPadClauseCount(landingPad: LLVMValueRef): UInt32 {
        if (landingPad.isNull()) {
            return 0u32
        }
        return unsafe { LLVMGetNumClauses(landingPad) }
    }

    public func GetLandingPadClause(landingPad: LLVMValueRef, index: UInt32): LLVMValueRef {
        if (landingPad.isNull() || index >= GetLandingPadClauseCount(landingPad)) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetClause(landingPad, index) }
    }

    public func SetLandingPadCleanup(landingPad: LLVMValueRef, cleanup: Bool): Unit {
        if (!landingPad.isNull()) {
            unsafe { LLVMSetCleanup(landingPad, if (cleanup) { 1 } else { 0 }) }
        }
    }

    public func IsLandingPadCleanup(landingPad: LLVMValueRef): Bool {
        return !landingPad.isNull() && unsafe { LLVMIsCleanup(landingPad) } != 0
    }

    public func CreateResume(exceptionValue: LLVMValueRef): LLVMValueRef {
        return unsafe { LLVMBuildResume(builder.raw, exceptionValue) }
    }

    public func CreateCleanupRet(catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCleanupRet(builder.raw, catchPad, block) }
    }

    public func CreateCatchRet(catchPad: LLVMValueRef, block: LLVMBasicBlockRef): LLVMValueRef {
        return unsafe { LLVMBuildCatchRet(builder.raw, catchPad, block) }
    }

    public func CreateCatchPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = "catchpad"): LLVMValueRef {
        return CreateFuncletPad(parentPad, args, true, name: name)
    }

    public func CreateCleanupPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>,
        name!: String = "cleanuppad"): LLVMValueRef {
        return CreateFuncletPad(parentPad, args, false, name: name)
    }

    private func CreateFuncletPad(parentPad: LLVMValueRef, args: ArrayList<LLVMValueRef>, isCatch: Bool,
        name!: String): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            let argsPtr = operands.Copy(args)
            let count = UInt32(args.size)
            result = if (isCatch) {
                unsafe { LLVMBuildCatchPad(builder.raw, parentPad, argsPtr, count, nameCString.value) }
            } else {
                unsafe { LLVMBuildCleanupPad(builder.raw, parentPad, argsPtr, count, nameCString.value) }
            }
        }
        return result
    }

    public func CreateCatchSwitch(parentPad: LLVMValueRef, unwindBlock: LLVMBasicBlockRef, handlerCountHint: UInt32,
        name!: String = "catchswitch"): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildCatchSwitch(builder.raw, parentPad, unwindBlock, handlerCountHint, nameCString.value) }
        }
        return result
    }

    public func AddCatchSwitchHandler(catchSwitch: LLVMValueRef, dest: LLVMBasicBlockRef): Unit {
        if (!catchSwitch.isNull() && !dest.isNull()) {
            unsafe { LLVMAddHandler(catchSwitch, dest) }
        }
    }

    public func CreateAggregateValue(aggregateType: LLVMTypeRef, elements: ArrayList<LLVMValueRef>,
        name!: String = "agg"): LLVMValueRef {
        var aggregate = unsafe { LLVMGetUndef(aggregateType) }
        var idx: Int64 = 0
        while (idx < elements.size) {
            try (nameCString = unsafe { LibC.mallocCString(name + ".${idx}") }.asResource()) {
                aggregate = unsafe { LLVMBuildInsertValue(builder.raw, aggregate, elements[idx], UInt32(idx), nameCString.value) }
            }
            idx++
        }
        return aggregate
    }

    public func CreateExtractValue(aggregate: LLVMValueRef, index: UInt32, name!: String = ""): LLVMValueRef {
        if (name.isEmpty()) {
            return unsafe { LLVMBuildExtractValue(builder.raw, aggregate, index, EMPTY_CSTRING) }
        }
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = unsafe { LLVMBuildExtractValue(builder.raw, aggregate, index, nameCString.value) }
        }
        return result
    }

    public func EmitVectorCompare32(arr1: LLVMValueRef, offset1: LLVMValueRef,
        arr2: LLVMValueRef, offset2: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8Type = unsafe { LLVMInt8TypeInContext(context) }
        let i32Type = unsafe { LLVMInt32TypeInContext(context) }
        let arrayType = CGArrayType.GenerateArrayLayoutTypeInfo(GetCGContext(), ARRAY_LAYOUT_PREFIX + "UInt8", i8Type)
        let vectorType = unsafe { LLVMVectorType(i8Type, 32u32) }
        let vectorPtrType = unsafe { LLVMPointerType(vectorType, 1u32) }
        let arrayPtrType = unsafe { LLVMPointerType(arrayType, 1u32) }
        let indices1 = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset1])
        let ptr1 = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr1), arrayPtrType), indices1)
        let vector1 = CreateLoad(vectorType, CreateBitCast(ptr1, vectorPtrType), name: "vec1")
        unsafe { LLVMSetAlignment(vector1, 1u32) }
        let indices2 = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset2])
        let ptr2 = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr2), arrayPtrType), indices2)
        let vector2 = CreateLoad(vectorType, CreateBitCast(ptr2, vectorPtrType), name: "vec2")
        unsafe { LLVMSetAlignment(vector2, 1u32) }
        let compared = CreateICmp(LLVMIntPredicate.NE, vector1, vector2)
        let bitVector = CreateTrunc(compared, unsafe { LLVMVectorType(LLVMInt1TypeInContext(context), 32u32) })
        let bits = CreateBitCast(bitVector, i32Type)
        let result = CreateIntrinsicCallNoInvoke("llvm.cttz", ArrayList<LLVMTypeRef>([i32Type]),
            ArrayList<LLVMValueRef>([bits, GetFalse()]))
        return CreateZExt(result, unsafe { LLVMInt64TypeInContext(context) })
    }

    public func EmitVectorIndexByte32(arr: LLVMValueRef, offset: LLVMValueRef,
        byte: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8Type = unsafe { LLVMInt8TypeInContext(context) }
        let i32Type = unsafe { LLVMInt32TypeInContext(context) }
        let arrayType = CGArrayType.GenerateArrayLayoutTypeInfo(GetCGContext(), ARRAY_LAYOUT_PREFIX + "UInt8", i8Type)
        let vectorType = unsafe { LLVMVectorType(i8Type, 32u32) }
        let vectorPtrType = unsafe { LLVMPointerType(vectorType, 1u32) }
        let arrayPtrType = unsafe { LLVMPointerType(arrayType, 1u32) }
        let indices = ArrayList<LLVMValueRef>([GetInt32(0), GetInt32(1), offset])
        let ptr = CreateGEP(arrayType, CreateBitCast(GetPayloadFromObject(arr), arrayPtrType), indices)
        let vector1 = CreateLoad(vectorType, CreateBitCast(ptr, vectorPtrType), name: "vec1")
        unsafe { LLVMSetAlignment(vector1, 1u32) }
        let poison = unsafe { LLVMGetPoison(vectorType) }
        var inserted = LLVMNullValue()
        try (name = InstructionName("")) {
            inserted = unsafe { LLVMBuildInsertElement(builder.raw, poison, byte, GetInt32(0), name.value) }
        }
        let maskValues = ArrayList<LLVMValueRef>()
        var index: Int64 = 0
        while (index < 32) {
            maskValues.add(GetInt32(0))
            index++
        }
        var vector2 = LLVMNullValue()
        try (maskPtr = LibC.malloc<LLVMValueRef>(count: maskValues.size).asResource(),
            name = InstructionName("vec2")) {
            var maskIndex: Int64 = 0
            while (maskIndex < maskValues.size) {
                unsafe { (maskPtr.value + maskIndex).write(maskValues[maskIndex]) }
                maskIndex++
            }
            let mask = unsafe { LLVMConstVector(maskPtr.value, UInt32(maskValues.size)) }
            vector2 = unsafe { LLVMBuildShuffleVector(builder.raw, inserted, poison, mask, name.value) }
        }
        let compared = CreateICmp(LLVMIntPredicate.EQ, vector1, vector2)
        let bitVector = CreateTrunc(compared, unsafe { LLVMVectorType(LLVMInt1TypeInContext(context), 32u32) })
        let bits = CreateBitCast(bitVector, i32Type)
        let result = CreateIntrinsicCallNoInvoke("llvm.cttz", ArrayList<LLVMTypeRef>([i32Type]),
            ArrayList<LLVMValueRef>([bits, GetFalse()]))
        return CreateZExt(result, unsafe { LLVMInt64TypeInContext(context) })
    }

    public func CreateOverflowOrArithmeticException(ident: String, isOverflow!: Bool = true): Unit {
        let helperName = if (isOverflow) { CREATE_OVERFLOW_EXCEPTION_FUNC_NAME } else {
            CREATE_ARITHMETIC_EXCEPTION_FUNC_NAME
        }
        var cache = LLVMNullValue()
        // Without an insertion point this only declares the ordinary module
        // literal cache. Materializing its String here would create a GC root
        // in the caller's entry, even when the check never fails.
        try (declarations = IRBuilder2(cgMod)) {
            cache = declarations.CreateStringLiteral(ident)
        }
        // Use the collision-resolved global name, not just the literal hash.
        let cacheName = LLVMCStringToString(unsafe { LLVMGetValueName(cache) }).getOrThrow()
        let functionType = MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) },
            ArrayList<LLVMTypeRef>())
        let function = cgMod.GetOrInsertFunction(helperName + ".cold." + cacheName, functionType)
        if (unsafe { LLVMCountBasicBlocks(function) } == 0u32) {
            AddLinkageTypeMetadata(function, LLVMLinkage.Internal, false)
            SetCangjieGC(function)
            cgMod.SetExceptionIntrinsicPersonality(function)
            AddFnAttr(function, "noinline")
            AddFnAttr(function, "noreturn")
            AddFnAttr(function, "cold")
            try (body = IRBuilder2(cgMod),
                unwindScope = CodeGenUnwindBlockScope(cgMod, LLVMNullBasicBlock())) {
                body.SetInsertPoint(body.CreateEntryBasicBlock(function, "entry"))
                // Preserve the global read barrier and normal entry alloca
                // initialization/registration in the function owning the root.
                // No caller value or inferred storage lifetime crosses this call.
                let literal = body.ReadStringLiteralCache(cache)
                let (constructor, _) = body.GetOrInsertRuntimeExceptionHelper(helperName)
                let exceptionValue = body.CreateCallOrInvoke(constructor,
                    ArrayList<LLVMValueRef>([literal]), name: "exception")
                body.CallExceptionIntrinsicThrow(exceptionValue)
            }
            // Generated functions do not pass through CGFunction.Opt. Finish
            // their aggregate initialization through the same producer used by
            // ordinary functions, including the required cj.memset intrinsic.
            // CreateEntryAlloca's entry null store remains in place as well.
            CGFunction.AddZeroInitForStructWithRefField(cgMod, function)
        }
        // The helper may unwind both while constructing and while throwing.
        // Its body must not inherit this function's landing pad; this call must.
        let _ = CreateCallOrInvoke(function, ArrayList<LLVMValueRef>())
        let _ = CreateUnreachable()
    }

    internal func EmitStringViewEquality(left: LLVMValueRef, right: LLVMValueRef,
        compareContents: () -> LLVMValueRef): LLVMValueRef {
        // Read only the view for length and identity checks. One-byte views
        // have exactly one byte to compare after both lengths are known.
        let layout = GetCGContext().GetCjStringType()
        let i32 = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let i1 = unsafe { LLVMInt1TypeInContext(GetLLVMContext().raw) }
        let field = { address: LLVMValueRef, index: UInt32 =>
            BuildPlainLoad(i32, CreateStructGEP(layout, address, index), "")
        }
        let leftLength = field(left, 2u32)
        let rightLength = field(right, 2u32)
        let sameLength = CreateICmp(LLVMIntPredicate.EQ, leftLength, rightLength, name: "string.same.length")
        let start = GetInsertBlock()
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["string.compare.view", "string.compare.size",
            "string.compare.byte", "string.compare.contents", "string.compare.end"]))
        let end = blocks[4]
        CreateCondBr(sameLength, blocks[0], end)

        SetInsertPoint(blocks[0])
        let refType = CGType.GetRefType(GetLLVMContext())
        let leftBacking = CreateReferenceLoad(refType, CreateStructGEP(layout, left, 0u32), "string.left.backing")
        let rightBacking = CreateReferenceLoad(refType, CreateStructGEP(layout, right, 0u32), "string.right.backing")
        let leftStart = field(left, 1u32)
        let rightStart = field(right, 1u32)
        let sameBacking = CreateICmp(LLVMIntPredicate.EQ, leftBacking, rightBacking)
        let sameStart = CreateICmp(LLVMIntPredicate.EQ, leftStart, rightStart)
        let empty = CreateICmp(LLVMIntPredicate.EQ, leftLength, GetInt32(0))
        let sameView = CreateOr(empty, CreateAnd(sameBacking, sameStart))
        CreateCondBr(sameView, end, blocks[1])

        SetInsertPoint(blocks[1])
        let oneByte = CreateICmp(LLVMIntPredicate.EQ, leftLength, GetInt32(1), name: "string.length.is.one")
        CreateCondBr(oneByte, blocks[2], blocks[3])

        SetInsertPoint(blocks[2])
        let byteType = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let leftByte = BuildPlainLoad(byteType, GetStringDataAddress(leftBacking, leftStart), "string.left.byte")
        let rightByte = BuildPlainLoad(byteType, GetStringDataAddress(rightBacking, rightStart), "string.right.byte")
        let bytesEqual = CreateICmp(LLVMIntPredicate.EQ, leftByte, rightByte)
        CreateBr(end)

        SetInsertPoint(blocks[3])
        let contentsEqual = compareContents()
        let contentsEnd = GetInsertBlock()
        CreateBr(end)
        SetInsertPoint(end)
        let result = CreatePHI(i1, name: "string.equal")
        AddIncoming(result, ArrayList<LLVMValueRef>([GetFalse(), GetTrue(), bytesEqual, contentsEqual]),
            ArrayList<LLVMBasicBlockRef>([start, blocks[0], blocks[2], contentsEnd]))
        return result
    }

    private func GetStringDataAddress(backing: LLVMValueRef, start: LLVMValueRef): LLVMValueRef {
        let ctx = GetLLVMContext().raw
        let index = CreateZExt(start, unsafe { LLVMInt64TypeInContext(ctx) })
        let offset = CreateBinary(ExprKind.ADD, index, GetInt64(Int64(RuntimeLayout.ArrayHeaderSize)))
        return CreateInBoundsGEP(unsafe { LLVMInt8TypeInContext(ctx) }, backing, ArrayList<LLVMValueRef>([offset]))
    }

    internal func EmitShortStringEquality(address: LLVMValueRef, bytes: Array<UInt8>): LLVMValueRef {
        let layout = GetCGContext().GetCjStringType()
        let ctx = GetLLVMContext().raw
        let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
        let length = BuildPlainLoad(i32, CreateStructGEP(layout, address, 2u32), "string.length")
        let matchesLength = CreateICmp(LLVMIntPredicate.EQ, length, GetInt32(bytes.size))
        if (bytes.isEmpty()) { return matchesLength }

        let from = GetInsertBlock()
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(["string.compare.bytes", "string.compare.end"]))
        let compare = blocks[0]
        let end = blocks[1]
        CreateCondBr(matchesLength, compare, end)
        SetInsertPoint(compare)
        let backing = CreateReferenceLoad(CGType.GetRefType(GetLLVMContext()), CreateStructGEP(layout, address, 0u32),
            "string.backing")
        let start = BuildPlainLoad(i32, CreateStructGEP(layout, address, 1u32), "string.start")
        let byteType = unsafe { LLVMInt8TypeInContext(ctx) }
        let data = GetStringDataAddress(backing, start)

        // A non-power-of-two length uses two overlapping chunks within the
        // slice. This neither reads beyond the view nor assumes alignment.
        let width = match (bytes.size) {
            case 8 => 8i64
            case 4 | 5 | 6 | 7 => 4i64
            case 2 | 3 => 2i64
            case _ => 1i64
        }
        let chunkType = unsafe { LLVMIntTypeInContext(ctx, UInt32(width * 8)) }
        let chunkPtrType = unsafe { LLVMPointerType(chunkType, 1u32) }
        let compareChunk = { offset: Int64 =>
            var bits = 0u64
            for (i in 0..width) { bits |= UInt64(bytes[offset + i]) << UInt64(8 * i) }
            let position = CreateInBoundsGEP(byteType, data, ArrayList<LLVMValueRef>([GetInt64(offset)]))
            let value = BuildPlainLoad(chunkType, CreateBitCast(position, chunkPtrType), "string.bytes")
            CreateICmp(LLVMIntPredicate.EQ, value, unsafe { LLVMConstInt(chunkType, bits, 0) })
        }
        var equal = compareChunk(0)
        if (width != bytes.size) {
            equal = CreateBinary(ExprKind.AND, equal, compareChunk(bytes.size - width))
        }
        CreateBr(end)
        SetInsertPoint(end)
        let result = CreatePHI(unsafe { LLVMInt1TypeInContext(ctx) }, name: "string.equal")
        AddIncoming(result, ArrayList<LLVMValueRef>([GetFalse(), equal]),
            ArrayList<LLVMBasicBlockRef>([from, compare]))
        return result
    }

    // Every module literal slices the same managed array. Referent identity
    // stays fixed, while the static root itself can be updated by ZGC.
    private func ReadStringLiteralCache(cache: LLVMValueRef): LLVMValueRef {
        if (GetInsertBlock().isNull()) { return cache }
        let ctx = GetCGContext()
        let layout = ctx.GetCjStringType()
        let backing = CallGCReadStaticRef(ctx.GetOrCreateCjStringBacking(cgMod.GetLLVMModule().getOrThrow()))
        let value = CreateEntryAlloca(layout, name: "string.literal")
        CreateStore(backing, CreateStructGEP(layout, value, 0u32))
        for (index in 1u32..3u32) {
            let field = CreateStructGEP(layout, cache, index)
            let loaded = CreateLoad(unsafe { LLVMStructGetTypeAtIndex(layout, index) }, field)
            LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "invariant.load", ctx.GetEmptyMDTuple())
            CreateStore(loaded, CreateStructGEP(layout, value, index))
        }
        return value
    }

    private func CreateLocalStringLiteral(value: String): LLVMValueRef {
        let context = GetCGContext().GetCHIRBuilder().context
        let ty = context.GetRawArrayTy(context.GetUInt8Ty(), modal: ModalInfo(CHIRMode.MUST))
        let array = AllocateArray(ty, GetInt64(value.size))
        if (!value.isEmpty()) {
            var data = LLVMNullValue()
            try (bytes = unsafe { LibC.mallocCString(value) }.asResource()) {
                data = unsafe { LLVMConstStringInContext(GetLLVMContext().raw, bytes.value, UInt32(value.size), 1) }
            }
            let source = cgMod.GetOrCreateGlobalVariable(data, value, false)
            // Same indexed element address as the global literal materializer
            // (EmitCjStringLiteralIR.cj:152): AS0 constant bytes into a fresh
            // UInt8 RawArray payload carry no managed slot to barrier.
            let dest = GetArrayElementAddr(ty, array, GetInt64(0), false)
            CreateMemCpy(dest, 1u32, source, 1u32, GetInt64(value.size))
        }
        return CreateAggregateValue(GetCGContext().GetCjStringType(),
            ArrayList<LLVMValueRef>([array, GetInt32(0), GetInt32(value.size)]), name: "localstr")
    }

    public func CreateStringLiteral(value: String): LLVMValueRef {
        let baseName = GetCjStringLiteralName(value)
        var cjStringName = baseName
        let cgCtx = GetCGContext()
        var collisionId: UIntNative = 1
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            while (true) {
                var namedValue = LLVMNullValue()
                try (nameCString = unsafe { LibC.mallocCString(cjStringName) }.asResource()) {
                    namedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                    if (namedValue.isNull()) {
                        namedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                    }
                    if (namedValue.isNull()) {
                        namedValue = unsafe {
                            LLVMGetNamedGlobalAlias(moduleHandle.raw, nameCString.value, UIntNative(cjStringName.size))
                        }
                    }
                    if (namedValue.isNull()) {
                        namedValue = unsafe {
                            LLVMGetNamedGlobalIFunc(moduleHandle.raw, nameCString.value, UIntNative(cjStringName.size))
                        }
                    }
                }
                if (namedValue.isNull()) {
                    break
                }
                if (!unsafe { LLVMIsAGlobalVariable(namedValue) }.isNull()) {
                    if (let Some(existing) <- cgCtx.GetCJString(cjStringName)) {
                        if (existing == value) {
                            return ReadStringLiteralCache(namedValue)
                        }
                    }
                }
                cjStringName = baseName + "." + collisionId.toString()
                collisionId++
            }

            let _ = CGArrayType.GenerateArrayLayoutTypeInfo(cgCtx, ARRAY_LAYOUT_PREFIX + "UInt8",
                unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) })
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(cjStringName) }.asResource()) {
                result = unsafe { LLVMAddGlobal(moduleHandle.raw, cgCtx.GetCjStringType(), nameCString.value) }
            }
            unsafe {
                LLVMSetInitializer(result, LLVMConstNull(cgCtx.GetCjStringType()))
                LLVMSetGlobalConstant(result, 0)
                addAttribute(result, CJSTRING_LITERAL_ATTR)
                addAttribute(result, CJGLOBAL_VALUE_ATTR)
                LLVMSetLinkage(result, LLVMLinkageValue(LLVMLinkage.Private))
            }
            cgCtx.AddCJString(cjStringName, value, privateLiteral: true)
            return ReadStringLiteralCache(result)
        }
        throw IllegalStateException("cannot create string literal without an LLVM module")
    }

    public func CallExceptionIntrinsicThrow(exceptionValue: LLVMValueRef): Unit {
        let throwArgs = ArrayList<LLVMValueRef>()
        throwArgs.add(exceptionValue)
        let intrinsicCall = CreateIntrinsicCall(THROW_EXCEPTION_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), throwArgs)
        if (intrinsicCall.isNull()) {
            let throwType = GetThrowExceptionFunctionType()
            let throwFunction = GetOrInsertRuntimeFunction(THROW_EXCEPTION_FUNC_NAME, throwType)
            let _ = CreateCallOrInvoke(throwFunction, throwArgs)
        }
        let _ = CreateUnreachable()
    }

    public func CallExceptionIntrinsicGetExceptionValue(): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        let exceptionValue = CreateIntrinsicCall(GET_EXCEPTION_WRAPPER_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args,
            name: "exception.wrapper")
        if (!exceptionValue.isNull()) {
            return exceptionValue
        }
        let fallbackType = MakeFunctionType(unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) },
            ArrayList<LLVMTypeRef>())
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetExceptionWrapper", fallbackType), args,
            name: "exception.wrapper")
    }

    public func CallPostThrowExceptionIntrinsic(exceptionValue: LLVMValueRef): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>()
        args.add(exceptionValue)
        let postThrowValue = CreateIntrinsicCall(POST_THROW_EXCEPTION_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args,
            name: "post.throw")
        if (!postThrowValue.isNull()) {
            return postThrowValue
        }
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) })
        let fallbackType = MakeFunctionType(CGType.GetRefType(GetLLVMContext()), paramTypes)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_PostThrowException", fallbackType), args,
            name: "post.throw")
    }

    public func CallSpawnIntrinsic(obj: CGValue, cgFunc: CGFunction, threadCtx: Option<CGValue>,
        spawnWithFuture: Bool): LLVMValueRef {
        return CallSpawnIntrinsic(obj, cgFunc, threadCtx, spawnWithFuture, None)
    }

    public func CallSpawnIntrinsic(obj: CGValue, cgFunc: CGFunction, threadCtx: Option<CGValue>,
        spawnWithFuture: Bool, futureTI: Option<LLVMValueRef>): LLVMValueRef {
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(cgFunc.GetRawFunction())
        args.add(obj.GetRawValue())
        if (let Some(ctxValue) <- threadCtx) {
            args.add(ctxValue.GetRawValue())
        } else {
            args.add(unsafe { LLVMConstNull(i8PtrTy) })
        }
        if (!spawnWithFuture) {
            let futureTIValue = if (let Some(value) <- futureTI) {
                value
            } else {
                return LLVMNullValue()
            }
            args.add(CreateBitCast(futureTIValue, i8PtrTy, name: "future.ti"))
        }
        let runtimeName = if (spawnWithFuture) { NEW_CJ_THREAD_FUNC_NAME } else { NEW_CJ_THREAD_NO_RETURN_FUNC_NAME }
        let runtimeType = MakeFunctionTypeFromArgs(i8PtrTy, args)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(runtimeName, runtimeType), args, name: "spawn.thread")
    }

    public func CreateSpawnException(): Unit {
        let spawnExceptionClassName = "_CNat14SpawnExceptionE"
        let spawnExceptionInitFuncName = "_CNat14SpawnException6<init>Hv"
        CreateExceptionAndThrow(this, spawnExceptionClassName, spawnExceptionInitFuncName)
    }

    public func CreateSetRuntimeCJThreadHandleCall(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        let helperName = "_CNat6Thread24setRuntimeCJThreadHandleHPu"
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
            return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
        }
        let helperType = MakeFunctionTypeFromArgs(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, args)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(helperName, helperType), args)
    }

    public func CreateExecAtExitCallbacksCall(): LLVMValueRef {
        let helperName = "_CNat27CJ_CORE_ExecAtexitCallbacksHv"
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateEntryAlloca(CGType.GetUnitType(GetLLVMContext())))
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
            return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
        }
        return CreateImplicitUsedFunctionCall(helperName, args)
    }

    public func CreateGetCommandLineArgsCall(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        return CreateImplicitUsedFunctionCall("_CNat18getCommandLineArgsHv", args)
    }

    public func CreateHandleExceptionCall(exceptionValue: LLVMValueRef): LLVMValueRef {
        let helperName = "_CNat15handleExceptionHCNat9ExceptionE"
        if (let Some(helperValue) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            if (let Some(helperNode) <- (helperValue as Function)) {
                let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
                if (let Some(helperFuncType) <- helperFunc.GetCGFunctionType()) {
                    if (let Some(funcTy) <- helperNode.GetFuncType()) {
                        let args = ArrayList<LLVMValueRef>()
                        args.add(CreateEntryAlloca(CGType.GetUnitType(GetLLVMContext())))
                        args.add(FixFuncArg(CGValue(exceptionValue, CGType.GetOrCreate(cgMod, funcTy.GetParamType(0))),
                            helperFuncType.GetParamType(0)))
                        return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
                    }
                }
            }
        }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateEntryAlloca(CGType.GetUnitType(GetLLVMContext())))
        args.add(exceptionValue)
        return CreateImplicitUsedFunctionCall(helperName, args)
    }

    // Internal std.core declaration imported through IMPLICIT_USED. In
    // particular do not synthesize an external declaration for an old CJO.
    // CHIRType translates an Any interface parameter as exactly Ref<Any>.
    // A raw class value or a reference-to-reference is a different ABI.
    public static func IsResetFailureValueType(ty: Type): Bool {
        if (let Some(reference) <- (ty as RefType)) {
            return reference.GetBaseType().IsAny()
        }
        return false
    }

    public func CreateResetFailureReportCall(exceptionRoot: LLVMValueRef, context: LLVMValueRef,
        notify: LLVMValueRef): LLVMValueRef {
        var helper: Option<Function> = None
        for (fn in GetCGContext().GetCGPkgContext().GetCHIRPackage().GetGlobalFunctions()) {
            if (fn.GetPackageName() == "std.core" && fn.GetSrcCodeIdentifier() == "reportResetFailureV1") {
                if (helper.isSome()) {
                    throw IllegalStateException("ambiguous std.core reportResetFailureV1 declaration")
                }
                helper = Some(fn)
            }
        }
        let fn = helper ?? throw IllegalStateException("std.core lacks reportResetFailureV1; rebuild the paired standard library")
        let funcTy = fn.GetFuncType().getOrThrow()
        let cgFunc = cgMod.GetOrInsertCGFunction(fn)
        let cgFuncTy = cgFunc.GetCGFunctionType().getOrThrow()
        let retTy = CGType.GetOrCreate(cgMod, funcTy.GetReturnType()).GetLLVMType()
        if (funcTy.GetParamTypes().size != 4 || !IsResetFailureValueType(funcTy.GetParamType(0)) || cgFuncTy.HasSRet() ||
            funcTy.GetReturnType().GetTypeKind() != TypeKind.TYPE_INT32 ||
            unsafe { LLVMGetTypeKind(retTy) } != LLVM_INTEGER_TYPE_KIND ||
            unsafe { LLVMGetIntTypeWidth(retTy) } != 32u32 ||
            unsafe { LLVMCountParams(cgFunc.GetRawFunction()) } != 4u32) {
            throw IllegalStateException("incompatible std.core reportResetFailureV1 declaration")
        }
        for (i in 1..4) {
            let nativePointer = (funcTy.GetParamType(i) as CPointerType) ??
                throw IllegalStateException("reportResetFailureV1 requires native pointer parameters")
            let element = nativePointer.GetElementType()
            if ((i == 1 && element.GetTypeKind() != TypeKind.TYPE_UINT8) || (i > 1 && !element.IsUnit())) {
                throw IllegalStateException("incompatible reportResetFailureV1 pointer parameter")
            }
        }
        let ptrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let refTy = CGType.GetRefType(GetLLVMContext())
        // These are the existing target-runtime services. Only metadata and
        // native UTF-8 storage cross the later notification, never this ref.
        let typeForAnyTy = MakeFunctionType(ptrTy, ArrayList<LLVMTypeRef>([refTy]))
        let typeInfo = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetTypeForAny", typeForAnyTy),
            ArrayList<LLVMValueRef>([CreateLoad(refTy, exceptionRoot)]))
        let typeNameTy = MakeFunctionType(ptrTy, ArrayList<LLVMTypeRef>([ptrTy]))
        let typeName = CreateCallOrInvoke(GetOrInsertRuntimeFunction("CJ_MCC_GetTypeName", typeNameTy),
            ArrayList<LLVMValueRef>([typeInfo]))
        let values = ArrayList<LLVMValueRef>([CreateLoad(refTy, exceptionRoot), typeName, context, notify])
        let args = ArrayList<LLVMValueRef>()
        for (i in 0..4) {
            args.add(FixFuncArg(CGValue(values[i], CGType.GetOrCreate(cgMod, funcTy.GetParamType(i))),
                cgFuncTy.GetParamType(i)))
        }
        return CreateCallOrInvoke(cgFunc.GetRawFunction(), args)
    }

    public func CreateEPrintlnCall(message: String): LLVMValueRef {
        let helperName = "_CNat8eprintlnHRNat6StringE"
        if (let Some(helperValue) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            if (let Some(helperNode) <- (helperValue as Function)) {
                let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
                if (let Some(helperFuncType) <- helperFunc.GetCGFunctionType()) {
                    if (let Some(funcTy) <- helperNode.GetFuncType()) {
                        let paramRefTy = GetCGContext().GetCHIRBuilder().context.GetRefTy(funcTy.GetParamType(0))
                        let args = ArrayList<LLVMValueRef>()
                        args.add(CreateEntryAlloca(CGType.GetUnitType(GetLLVMContext())))
                        args.add(FixFuncArg(CGValue(CreateStringLiteral(message), CGType.GetOrCreate(cgMod, paramRefTy)),
                            helperFuncType.GetParamType(0)))
                        return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
                    }
                }
            }
        }
        return LLVMNullValue()
    }

    public func CallClassIntrinsicInstanceOf(instance: LLVMValueRef, targetTy: Type): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 1u32) }
        let instanceInt8Ptr = CreateBitCast(instance, i8PtrPtrType, name: "inst.i8ptr")
        let instanceTypeInfo = CreateLoad(i8PtrType, instanceInt8Ptr, name: "inst.ti")
        let targetTypeInfo = CreateBitCast(CreateTypeInfo(targetTy), i8PtrType, name: "target.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(instanceTypeInfo)
        args.add(targetTypeInfo)
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.subtype", ArrayList<LLVMTypeRef>(), args, name: "is.subtype")
    }

    public func CallIntrinsicIsSubtype(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.subtype", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicIsTupleTypeOf(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrType1 = unsafe { LLVMPointerType(i8Type, 1u32) }
        let objectLLVMType = unsafe { LLVMTypeOf(parameters[0]) }
        let isRefType = unsafe { LLVMGetTypeKind(objectLLVMType) } == LLVM_POINTER_TYPE_KIND &&
            unsafe { LLVMGetPointerAddressSpace(objectLLVMType) } == 1u32
        let objectParamType = if (isRefType) { i8PtrType1 } else { i8PtrType }
        let args = ArrayList<LLVMValueRef>([
            CreateBitCast(parameters[0], objectParamType),
            CreateBitCast(parameters[1], i8PtrType),
            CreateBitCast(parameters[2], i8PtrType)
        ])
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.tupletype.of", ArrayList<LLVMTypeRef>([objectParamType]), args)
    }

    public func CallIntrinsicIsTypeEqualTo(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.is.typeinfo.equal", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicGetVTableFunc(ti: LLVMValueRef, introTypeIdx: LLVMValueRef,
        funcOffset: LLVMValueRef, introTI: LLVMValueRef): LLVMValueRef {
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(ti, i8PtrType))
        args.add(introTypeIdx)
        args.add(funcOffset)
        args.add(CreateBitCast(introTI, i8PtrType))
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.vtable.func", ArrayList<LLVMTypeRef>(), args)
    }

    public func CallIntrinsicMTable(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.mtable.func", ArrayList<LLVMTypeRef>(), args)
    }

    // {method pointer, outer TypeInfo} of one interface dispatch in a single
    // runtime lookup. Operands are those of CallIntrinsicMTable.
    public func CallIntrinsicMTableAndOuterType(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.mtable.func.outertype", ArrayList<LLVMTypeRef>(), args)
    }

    public func SetFusedOuterTypeInfo(expr: ArenaExpr, outerTypeInfo: LLVMValueRef): Unit {
        CJC_ASSERT(fusedOuterTypeInfo.isNone())
        fusedOuterTypeInfo = Some((expr, outerTypeInfo))
    }

    public func HasFusedOuterTypeInfo(): Bool {
        return fusedOuterTypeInfo.isSome()
    }

    public func CallIntrinsicMethodOuterType(parameters: ArrayList<LLVMValueRef>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 3)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType))
        args.add(CreateBitCast(parameters[1], i8PtrType))
        args.add(parameters[2])
        return CreateIntrinsicCallNoInvoke("llvm.cj.get.method.outertype", ArrayList<LLVMTypeRef>(), args)
    }

    public func CreateNegativeArraySizeException(): Unit {
        let negativeArraySizeExceptionClassName = "_CNat26NegativeArraySizeExceptionE"
        let negativeArraySizeExceptionInitFuncName = "_CNat26NegativeArraySizeException6<init>Hv"
        CreateExceptionAndThrow(this, negativeArraySizeExceptionClassName, negativeArraySizeExceptionInitFuncName)
    }

    public func CreateOutOfBoundException(): Unit {
        let indexOutOfBoundsExceptionClassName = "_CNat25IndexOutOfBoundsExceptionE"
        let indexOutOfBoundsExceptionInitFuncName = "_CNat25IndexOutOfBoundsException6<init>Hv"
        CreateExceptionAndThrow(this, indexOutOfBoundsExceptionClassName, indexOutOfBoundsExceptionInitFuncName)
    }

    public func CreateRunTimeInvalidGenericParamException(): Unit {
        let invalidGenericParamExceptionClassName = "_CNat9ExceptionE"
        let invalidGenericParamExceptionInitFuncName = "_CNat9Exception6<init>Hv"
        CreateExceptionAndThrow(this, invalidGenericParamExceptionClassName, invalidGenericParamExceptionInitFuncName)
    }

    public func AllocateArray(rawArrayTy: RawArrayType, length: LLVMValueRef): LLVMValueRef {
        // C++: CodeGen/CJNative/CJNativeIRBuilder.cpp:1168-1185 IRBuilder2::AllocateArray.
        let rawTypeInfo = CreateTypeInfo(rawArrayTy)
        let rawTypeInfoArg = CreateBitCast(rawTypeInfo,
            unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }, name: "rawarray.ti")
        let lengthArg = CastIntegerToInt64(length)
        let elementSize = GetSize_64(rawArrayTy.GetElementType())
        let isArrayElementGeneric = CGType.GetOrCreate(cgMod, rawArrayTy.GetElementType()).IsDynamicGI()
        let args = ArrayList<LLVMValueRef>()
        args.add(rawTypeInfoArg)
        args.add(lengthArg)
        let intrinsicName = if (isArrayElementGeneric) {
            if (rawArrayTy.IsLocalRegion()) { "llvm.cj.malloc.local.array.generic" } else { MALLOC_ARRAY_GENERIC_INTRINSIC_NAME }
        } else {
            args.add(elementSize)
            if (rawArrayTy.IsLocalRegion()) { "llvm.cj.malloc.local.array" } else { MALLOC_ARRAY_INTRINSIC_NAME }
        }
        CheckNoHeapAlloc(intrinsicName)
        let arrayValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args, name: "rawarray")
        if (arrayValue.isNull()) {
            return LLVMNullValue()
        }
        AddRetAttr(arrayValue, "noalias")
        return arrayValue
    }

    private func GetOrInsertRuntimeExceptionHelper(funcName: String): (LLVMValueRef, LLVMTypeRef) {
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcName)) {
            let cgFunctionValue = cgMod.GetOrInsertCGFunction(helperNode)
            if (let Some(functionType) <- cgFunctionValue.GetCGFunctionType()) {
                return (cgFunctionValue.GetRawFunction(), functionType.GetLLVMFunctionType())
            }
        }
        let fallbackType = GetRuntimeExceptionHelperType()
        return (GetOrInsertRuntimeFunction(funcName, fallbackType), fallbackType)
    }

    private func CreateImplicitUsedFunctionCall(helperName: String, args: ArrayList<LLVMValueRef>): LLVMValueRef {
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
            if (let Some(helperFuncType) <- helperFunc.GetCGFunctionType()) {
                return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
            }
        }
        let helperType = MakeFunctionTypeFromArgs(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, args)
        return CreateCallOrInvoke(GetOrInsertRuntimeFunction(helperName, helperType), args)
    }

    public func CallClassIntrinsicAlloc(classTy: Type): LLVMValueRef {
        let objectValue = CallClassIntrinsicAlloc(ArrayList<LLVMValueRef>([CreateTypeInfo(classTy),
            GetLayoutSize_32(classTy)]), isLocal: classTy.IsLocalRegion())
        if (!objectValue.isNull()) {
            if (classTy.IsClass()) {
                AddClassMallocMetadata(objectValue, classTy)
            }
            if (IsSizeTrustedInCompileUnit(cgMod, classTy)) {
                LLVMSetInstructionMetadata(GetLLVMContext(), objectValue, "TrustedSize",
                    GetCGContext().GetEmptyMDTuple())
            }
        }
        return objectValue
    }

    public func CallClassIntrinsicAlloc(parameters: ArrayList<LLVMValueRef>, isLocal!: Bool = false): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(parameters[0], i8PtrType, name: "class.ti"))
        args.add(parameters[1])
        let intrinsicName = if (isLocal) { "llvm.cj.malloc.local.object" } else { MALLOC_OBJECT_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        let objectValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "class.alloc")
        if (!objectValue.isNull()) {
            AddRetAttr(objectValue, "noalias")
        }
        return objectValue
    }

    public func CallRegisterFinalizer(receiver: LLVMValueRef): LLVMValueRef {
        let typeInfo = GetTypeInfoFromObject(receiver)
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let flagAddress = CreateStructGEP(typeInfoType, typeInfo,
            UInt32(TypeInfoLayout.flagIndex), name: "finalizer.flags.addr")
        let flagType = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let flags = CreateLoad(flagType, flagAddress, name: "finalizer.flags")
        let mask = unsafe { LLVMConstInt(flagType, 2u64, 0) }
        let needsRegistration = CreateICmp(LLVMIntPredicate.NE, CreateAnd(flags, mask),
            unsafe { LLVMConstNull(flagType) }, name: "finalizer.required")
        let originalBlock = GetInsertBlock()
        let registerBlock = CreateAndInsertBasicBlock("finalizer.register")
        let returnBlock = CreateAndInsertBasicBlock("finalizer.return")
        CreateCondBr(needsRegistration, registerBlock, returnBlock)
        SetInsertPoint(registerBlock)
        let refType = CGType.GetRefType(GetLLVMContext())
        let functionType = MakeFunctionType(refType, ArrayList<LLVMTypeRef>([refType]))
        let callee = GetOrCreateIntrinsicFunction("CJ_MCC_OnFinalizerCreated", functionType,
            refType, false, ArrayList<String>(["cj-runtime"]))
        let registered = CreateCallOrInvoke(callee,
            ArrayList<LLVMValueRef>([CreateBitCast(receiver, refType)]))
        // An invoke creates a new normal continuation. The exceptional edge has
        // no returned receiver and must not be an incoming edge of this PHI.
        let registeredBlock = GetInsertBlock()
        CreateBr(returnBlock)
        SetInsertPoint(returnBlock)
        let updated = CreatePHI(refType, name: "finalizer.receiver")
        AddIncoming(updated, ArrayList<LLVMValueRef>([receiver, registered]),
            ArrayList<LLVMBasicBlockRef>([originalBlock, registeredBlock]))
        return updated
    }

    private func AddClassMallocMetadata(objectValue: LLVMValueRef, classTy: Type): Unit {
        let classType = (classTy as ClassType).getOrThrow()
        CJC_ASSERT(!classTy.IsAutoEnvBase())
        let classDef = classType.GetClassDef()
        let mallocType = ArrayList<LLVMMetadataRef>()
        if (classDef.GetFinalizer().isSome()) {
            mallocType.add(LLVMCreateMDString(GetLLVMContext(), "HasFinalizer"))
        }
        if (IsCoreFutureClass(classDef) || IsSyncRelatedClass(classDef) || IsWeakRefClass(classDef)) {
            let name = match (classDef.GetSrcCodeIdentifier()) {
                case "ReferenceMutex" => "Mutex"
                case "ReferenceMonitor" => "Monitor"
                case other => other
            }
            mallocType.add(LLVMCreateMDString(GetLLVMContext(), name))
        }
        if (!mallocType.isEmpty()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), objectValue, "MallocType",
                LLVMCreateMDTuple(GetLLVMContext(), mallocType))
        }
    }

    public func CallValueIntrinsicAlloc(sourceTy: Type): LLVMValueRef {
        let valueTy = sourceTy.StripAllRefs()
        let valueCGType = CGType.GetOrCreate(cgMod, valueTy)
        let typeInfo = if (valueCGType.IsDynamicGI()) {
            CreateTypeInfo(valueTy)
        } else {
            valueCGType.GetOrCreateTypeInfo()
        }
        let typeInfoArg = CreateBitCast(typeInfo, unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw),
            0u32) }, name: "generic.ti")
        let args = ArrayList<LLVMValueRef>()
        args.add(typeInfoArg)
        args.add(GetLayoutSize32(valueTy, valueCGType))
        let intrinsicName = if (valueTy.IsLocalRegion()) { "llvm.cj.malloc.local.object" } else { MALLOC_OBJECT_INTRINSIC_NAME }
        CheckNoHeapAlloc(intrinsicName)
        let objectValue = CreateIntrinsicCall(intrinsicName, ArrayList<LLVMTypeRef>(), args,
            name: "generic.alloc")
        if (!objectValue.isNull()) {
            AddRetAttr(objectValue, "noalias")
        }
        return objectValue
    }

    public func StoreValueToObjectPayload(objectValue: LLVMValueRef, sourceValue: LLVMValueRef, sourceTy: Type): Unit {
        let valueTy = sourceTy.StripAllRefs()
        if (valueTy.IsUnit()) {
            return
        }
        let valueCGType = CGType.GetOrCreate(cgMod, valueTy)
        let payload = GetPayloadFromObject(objectValue)
        let payloadType = unsafe { LLVMPointerType(valueCGType.GetLLVMType(), 1u32) }
        let typedPayload = CreateBitCast(payload, payloadType, name: "generic.payload")
        let storedValue = if (ShouldLoadGenericAggregateBoxSource(sourceValue, valueTy, valueCGType)) {
            CreateLoad(valueCGType.GetLLVMType(), sourceValue, name: "generic.payload.value")
        } else {
            sourceValue
        }
        if (valueCGType.IsReference() || IsOptionLikeRefValue(valueCGType)) {
            CallGCWrite(storedValue, objectValue, typedPayload, GCWriteStrength.STRONG)
            return
        }
        if ((valueTy.IsStruct() || valueTy.IsTuple()) && IsTypeContainsRef(valueCGType.GetLLVMType())) {
            let storedValueType = unsafe { LLVMTypeOf(storedValue) }
            let sourcePtr = if (!storedValueType.isNull() && unsafe { LLVMGetTypeKind(storedValueType) } == 12) {
                storedValue
            } else {
                let tmp = CreateEntryAlloca(valueCGType, name: "generic.tuple")
                StoreAggregateArgToSlot(storedValue, tmp)
                tmp
            }
            let size = unsafe {
                LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw),
                    cgMod.GetTypeSize(valueCGType.GetLLVMType()), 0)
            }
            CallGCWriteAgg(valueCGType.GetLayoutType(),
                ArrayList<LLVMValueRef>([objectValue, typedPayload, sourcePtr, size]))
            return
        }
        let addrType = CGType.GetOrCreate(cgMod, GetCGContext().GetCHIRBuilder().context.GetRefTy(valueTy),
            extraInfo: TypeExtraInfo(1u32))
        CreateStore(CGValue(storedValue, valueCGType), CGValue(typedPayload, addrType))
    }

    private func ShouldLoadGenericAggregateBoxSource(sourceValue: LLVMValueRef, valueTy: Type, valueCGType: CGType): Bool {
        if (!(valueTy.IsStruct() || valueTy.IsTuple() || valueTy.IsEnum() || valueTy.IsVArray() || valueTy.IsUnit())) {
            return false
        }
        if (let Some(enumCGType) <- (valueCGType as CGEnumType)) {
            if (enumCGType.IsOptionLikeRef()) {
                return false
            }
        }
        if (valueCGType.GetSize().isNone()) {
            return false
        }
        let rawTy = unsafe { LLVMTypeOf(sourceValue) }
        return !rawTy.isNull() && unsafe { LLVMGetTypeKind(rawTy) } == 12
    }

    public func GetLayoutSize32(chirTy: Type, cgType: CGType): LLVMValueRef {
        let sizeValue = if (chirTy.StripAllRefs().IsClass()) {
            cgMod.GetTypeSize(cgType.GetLayoutType())
        } else if (let Some(staticSize) <- cgType.GetSize()) {
            UInt64(staticSize)
        } else {
            return GetLayoutSize32ForAllocaGeneric(cgType, CreateTypeInfo(chirTy))
        }
        return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), sizeValue, 0) }
    }

    public func GetLayoutSize_32(chirTy: Type): LLVMValueRef {
        let baseType = DeRef(chirTy)
        let cgType = CGType.GetOrCreate(cgMod, baseType)
        if (let Some(staticSize) <- cgType.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        return GetSizeFromTypeInfo(CreateTypeInfo(baseType))
    }

    public func GetLayoutSize_64(chirTy: Type): LLVMValueRef {
        let baseType = DeRef(chirTy)
        let cgType = CGType.GetOrCreate(cgMod, baseType)
        if (let Some(staticSize) <- cgType.GetSize()) {
            return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), UInt64(staticSize), 0) }
        }
        let typeInfo = CreateTypeInfo(baseType)
        return CreateSExt(GetSizeFromTypeInfo(typeInfo), unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) })
    }

    public func GetSize_32(chirTy: Type): LLVMValueRef {
        let baseType = DeRef(chirTy)
        if (baseType.IsGeneric()) {
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("get_ref_size"),
                GenNameForBB("get_non_ref_size"), GenNameForBB("get_size_exit")]))
            CreateCondBr(CreateTypeInfoIsReferenceCall(chirTy), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefSize = GetLayoutSize_32(chirTy)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let sizePhi = CreatePHI(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) })
            AddIncoming(sizePhi, ArrayList<LLVMValueRef>([
                unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }, nonRefSize]),
                ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
            return sizePhi
        } else if (CGType.GetOrCreate(cgMod, chirTy).IsReference()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }
        } else {
            return GetLayoutSize_32(chirTy)
        }
    }

    public func GetSize_64(chirTy: Type): LLVMValueRef {
        return CreateSExt(GetSize_32(chirTy), unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) })
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:1876-1879 IRBuilder2::GetSize_Native.
    public func GetSize_Native(chirTy: Type): LLVMValueRef {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            GetSize_32(chirTy)
        } else {
            GetSize_64(chirTy)
        }
    }

    // Mirrors CJNativeIRBuilder.cpp:2109-2130: alignment comes from instantiated typeinfo.
    public func GetAlign(chirTy: Type, targetType: LLVMTypeRef): LLVMValueRef {
        let typeInfo = CreateTypeInfo(chirTy)
        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("get_ref_align"),
            GenNameForBB("get_non_ref_align"), GenNameForBB("get_align_exit")]))
        CreateCondBr(CreateTypeInfoIsReferenceCall(chirTy), blocks[0], blocks[1])
        SetInsertPoint(blocks[0])
        CreateBr(blocks[2])
        SetInsertPoint(blocks[1])
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType),
            UInt32(TypeInfoLayout.alignIndex), name: "ti.align")
        let alignValue = CreateLoad(unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }, ptr,
            name: "ti.align")
        LLVMSetInstructionMetadata(GetLLVMContext(), alignValue, "invariant.load", GetCGContext().GetEmptyMDTuple())
        let nonRefAlign = CreateSExt(alignValue, targetType)
        CreateBr(blocks[2])
        SetInsertPoint(blocks[2])
        let alignPhi = CreatePHI(targetType)
        AddIncoming(alignPhi, ArrayList<LLVMValueRef>([
            unsafe { LLVMConstInt(targetType, GetPayloadOffset(), 0) }, nonRefAlign]),
            ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
        return alignPhi
    }

    public func GetSizeFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let currentBlock = GetInsertBlock()
        let blockKey = currentBlock.toUIntNative()
        let typeInfoKey = typeInfo.toUIntNative()
        let cacheMap = GetCGContext().genericParamsSizeBlockLevelCacheMap
        if (cacheMap.contains(blockKey)) {
            let blockCacheMap = cacheMap[blockKey]
            if (blockCacheMap.contains(typeInfoKey)) {
                return blockCacheMap[typeInfoKey]
            }
        }
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let ptr = CreateStructGEP(typeInfoType, CreateBitCast(typeInfo, typeInfoPtrType), UInt32(TypeInfoLayout.instanceSizeIndex),
            name: "ti.size")
        var sizeValue = LLVMNullValue()
        try (nameCString = InstructionName("")) {
            sizeValue = unsafe {
                LLVMBuildLoad2(builder.raw, LLVMInt32TypeInContext(GetLLVMContext().raw), ptr, nameCString.value)
            }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), sizeValue, "invariant.load", GetCGContext().GetEmptyMDTuple())
        if (!cacheMap.contains(blockKey)) {
            cacheMap[blockKey] = HashMap<UIntNative, LLVMValueRef>()
        }
        cacheMap[blockKey][typeInfoKey] = sizeValue
        return sizeValue
    }

    public func GetSize32(chirTy: Type, cgType: CGType): LLVMValueRef {
        let baseTy = chirTy.StripAllRefs()
        if (baseTy.IsGeneric()) {
            let blockNames = ArrayList<String>()
            blockNames.add("get_ref_size")
            blockNames.add("get_non_ref_size")
            blockNames.add("get_size_exit")
            let blocks = CreateAndInsertBasicBlocks(blockNames)
            if (blocks.size < 3) {
                return GetLayoutSize32(baseTy, cgType)
            }
            CreateCondBr(CreateTypeInfoIsReferenceCall(baseTy), blocks[0], blocks[1])
            SetInsertPoint(blocks[0])
            CreateBr(blocks[2])
            SetInsertPoint(blocks[1])
            let nonRefSize = GetLayoutSize32(baseTy, cgType)
            CreateBr(blocks[2])
            SetInsertPoint(blocks[2])
            let sizePhi = CreatePHI(unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }, name: "generic.size")
            let values = ArrayList<LLVMValueRef>()
            values.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) })
            values.add(nonRefSize)
            let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
            incomingBlocks.add(blocks[0])
            incomingBlocks.add(blocks[1])
            AddIncoming(sizePhi, values, incomingBlocks)
            return sizePhi
        }
        if (cgType.IsReference()) {
            return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), GetPtrSize(), 0) }
        }
        return GetLayoutSize32(baseTy, cgType)
    }

    public func CreateTypeInfo(chirTy: Type): LLVMValueRef {
        let typeInfoProviders = if (let Some(currentFunction) <- cgFunction) {
            currentFunction.genericParamsMap
        } else {
            HashMap<Int64, (IRBuilder2) -> LLVMValueRef>()
        }
        return CreateTypeInfo(chirTy, typeInfoProviders)
    }

    public func CreateTypeInfo(chirTy: Type, typeInfoProviders: HashMap<Int64, (IRBuilder2) -> LLVMValueRef>,
        canChangeBB!: Bool = true): LLVMValueRef {
        let baseTy = chirTy.StripAllRefs().GetDataType(GetCGContext().GetCHIRBuilder())
        if (baseTy.IsThis()) {
            let currentFunction = cgFunction ?? throw IllegalStateException("ThisType requires current CGFunction")
            let cgFuncType = currentFunction.GetCGFunctionType() ??
                throw IllegalStateException("ThisType requires CGFunctionType")
            if (cgFuncType.IsStaticMethodType()) {
                let thisTypeInfoIndex = cgFuncType.GetThisTypeInfoIndex() ??
                    throw IllegalStateException("static method ThisType has no TypeInfo parameter")
                return unsafe { LLVMGetParam(currentFunction.GetRawFunction(), UInt32(thisTypeInfoIndex)) }
            }
            if (!cgFuncType.IsMethodType()) {
                throw IllegalStateException("ThisType is used outside a method")
            }
            let rawFunction = currentFunction.GetRawFunction()
            let thisArgIndex: UInt32 = if (currentFunction.IsSRet() || unsafe { LLVMSelfhostFunctionHasStructRetAttr(rawFunction) } != 0) {
                1u32
            } else {
                0u32
            }
            let thisArg = unsafe { LLVMGetParam(rawFunction, thisArgIndex) }
            let thisArgTy = unsafe { LLVMTypeOf(thisArg) }
            CJC_ASSERT(unsafe { LLVMGetTypeKind(thisArgTy) } == LLVM_POINTER_TYPE_KIND &&
                unsafe { LLVMGetPointerAddressSpace(thisArgTy) } == 1u32)
            return GetTypeInfoFromObject(thisArg)
        }

        let insertFunction = GetInsertFunction()
        let functionKey = insertFunction.toUIntNative()
        let cacheMaps = GetCGContext().genericParamsCacheMap
        if (!cacheMaps.contains(functionKey)) {
            cacheMaps[functionKey] = HashMap<Int64, LLVMValueRef>()
        }
        let cacheMap = cacheMaps[functionKey]
        if (let Some(cached) <- cacheMap.get(baseTy.objectId)) {
            return cached
        }

        let cgTy = CGType.GetOrCreate(cgMod, baseTy)
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let genericArgs = ArrayList<Type>()
        var typeTemplate = LLVMNullValue()
        var result = LLVMNullValue()
        try (debugLocGuard = TemporarilySetDebugLocInThisScope(this, LLVMNullMetadata())) {
            if (let Some(typeInfoProvider) <- typeInfoProviders.get(baseTy.objectId)) {
                let currentBlock = GetInsertBlock()
                let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
                if (canChangeBB) {
                    SetInsertPointForPreparingTypeInfo()
                }
                result = typeInfoProvider(this)
                RestoreInsertPoint(currentBlock, currentInsertPoint)
            } else if (baseTy.IsGeneric()) {
                CJC_ASSERT(false)
                return LLVMNullValue()
            } else if (cgTy.IsConcrete()) {
                result = cgTy.GetOrCreateTypeInfo()
            } else if (cgTy.IsStaticGI()) {
                result = cgTy.GetOrCreateTypeInfo()
            } else if (let Some(tupleType) <- (baseTy as TupleType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                for (elementType in tupleType.GetElementTypes()) {
                    genericArgs.add(elementType)
                }
            } else if (let Some(funcType) <- (baseTy as FuncType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                genericArgs.add(funcType.GetReturnType())
                for (paramType in funcType.GetParamTypes()) {
                    genericArgs.add(paramType)
                }
            } else if (let Some(varrayType) <- (baseTy as VArrayType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                var arrayIndex: UInt64 = 0u64
                while (arrayIndex < varrayType.GetSize()) {
                    genericArgs.add(varrayType.GetElementType())
                    arrayIndex++
                }
            } else if (let Some(rawArrayType) <- (baseTy as RawArrayType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                genericArgs.add(rawArrayType.GetElementType())
            } else if (let Some(cPointerType) <- (baseTy as CPointerType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                genericArgs.add(cPointerType.GetElementType())
            } else if (let Some(boxType) <- (baseTy as BoxType)) {
                typeTemplate = CGType.GetOrCreate(cgMod, baseTy).GetOrCreateTypeTemplate()
                genericArgs.add(boxType.GetBaseType())
            } else {
                var customType = StaticCast<CustomType>(baseTy)
                typeTemplate = CGType.GetOrCreate(cgMod,
                    customType.GetCustomTypeDef().GetType().getOrThrow()).GetOrCreateTypeTemplate()
                if (customType.IsAutoEnvBase()) {
                    if (customType.IsAutoEnvInstBase()) {
                        customType = StaticCast<ClassType>(customType).GetSuperClassTy(
                            builder: Some(GetCGContext().GetCHIRBuilder())).getOrThrow()
                    }
                    CJC_ASSERT(customType.IsAutoEnvGenericBase())
                    let autoEnvArgs = customType.GetGenericArgs()
                    let paramTypes = ArrayList<Type>()
                    var index: Int64 = 0
                    while (index + 1 < autoEnvArgs.size) {
                        paramTypes.add(autoEnvArgs[index])
                        index++
                    }
                    genericArgs.add(GetCGContext().GetCHIRBuilder().context.GetFuncTy(
                        paramTypes, autoEnvArgs[autoEnvArgs.size - 1]))
                } else {
                    for (genericArg in customType.GetGenericArgs()) {
                        genericArgs.add(genericArg)
                    }
                }
            }
            if (!genericArgs.isEmpty()) {
                let currentBlock = GetInsertBlock()
                let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
                if (canChangeBB) {
                    SetInsertPointForPreparingTypeInfo()
                }
                let typeArgsArray = CreateTypeInfoArray(genericArgs, typeInfoProviders, canChangeBB: canChangeBB)
                result = CallIntrinsicGetTypeInfo(ArrayList<LLVMValueRef>([
                    typeTemplate,
                    unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(genericArgs.size), 0) },
                    typeArgsArray
                ]))
                RestoreInsertPoint(currentBlock, currentInsertPoint)
            }
        }

        if (!result.isNull() && !unsafe { LLVMIsAGlobalVariable(result) }.isNull() &&
            unsafe { LLVMGlobalGetValueType(result) }.toUIntNative() == typeInfoPtrType.toUIntNative()) {
            if (!canChangeBB) { return CreateLoad(typeInfoPtrType, result) }
            let currentBlock = GetInsertBlock()
            let currentInsertPoint = unsafe { LLVMSelfhostGetInsertPointInstruction(builder.raw) }
            SetInsertPointForPreparingTypeInfo()
            result = CreateLoad(typeInfoPtrType, result)
            RestoreInsertPoint(currentBlock, currentInsertPoint)
        }
        cacheMap[baseTy.objectId] = result
        return result
    }

    public func GetTypeArgsFromTypeInfo(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        var typedTypeInfo = LLVMNullValue()
        try (typedTypeInfoName = InstructionName("")) {
            typedTypeInfo = unsafe { LLVMBuildBitCast(builder.raw, typeInfo, typeInfoPtrType, typedTypeInfoName.value) }
        }
        let typeArgsPtr = CreateStructGEP(typeInfoType, typedTypeInfo, UInt32(TypeInfoLayout.typeArgsIndex), name: "ti.typeArgs")
        var typeArgsRaw = LLVMNullValue()
        try (typeArgsName = InstructionName("")) {
            typeArgsRaw = unsafe { LLVMBuildLoad2(builder.raw, i8PtrType, typeArgsPtr, typeArgsName.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeArgsRaw, "invariant.load", GetCGContext().GetEmptyMDTuple())
        var typedTypeArgs = LLVMNullValue()
        try (typedTypeArgsName = InstructionName("")) {
            typedTypeArgs = unsafe {
                LLVMBuildBitCast(builder.raw, typeArgsRaw, unsafe { LLVMPointerType(typeInfoPtrType, 0u32) },
                    typedTypeArgsName.value)
            }
        }
        return typedTypeArgs
    }

    // Mirrors CodeGen/CJNative/CJNativeIRBuilder.cpp:1929-1939 IRBuilder2::GetTypeForTypeParameter.
    public func GetTypeForTypeParameter(typeInfo: LLVMValueRef): LLVMValueRef {
        let typeInfoType = CGType.GetOrCreateTypeInfoType(GetLLVMContext())
        let typeInfoPtrType = unsafe { LLVMPointerType(typeInfoType, 0u32) }
        let typedTypeInfo = CreateBitCast(typeInfo, typeInfoPtrType)
        let namePtr = CreateStructGEP(typeInfoType, typedTypeInfo, UInt32(TypeInfoLayout.typeInfoNameIndex))
        let nameType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        let typeInfoName = CreateLoad(nameType, namePtr, name: "ti.typeInfoName")
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfoName, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfoName
    }

    public func GetTypeInfoFromTiArray(tiArray: LLVMValueRef, index: Int64, name!: String = ""): LLVMValueRef {
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(index), 0) })
        let typeInfoSlot = CreateInBoundsGEP(typeInfoPtrType, tiArray, indices)
        var typeInfo = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            typeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfo
    }

    public func GetTypeInfoFromTiArrayPlain(tiArray: LLVMValueRef, index: Int64, name!: String = ""): LLVMValueRef {
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(index), 0) })
        let typeInfoSlot = CreateGEP(typeInfoPtrType, tiArray, indices)
        return CreateLoad(typeInfoPtrType, typeInfoSlot, name: name)
    }

    public func GetTypeInfoFromTypeInfoArgs(typeInfo: LLVMValueRef, index: Int64): LLVMValueRef {
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let typeArgs = GetTypeArgsFromTypeInfo(typeInfo)
        let indices = ArrayList<LLVMValueRef>()
        indices.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), UInt64(index), 0) })
        let typeInfoSlot = CreateInBoundsGEP(typeInfoPtrType, typeArgs, indices, name: "ti.arg")
        var argTypeInfo = LLVMNullValue()
        try (nameCString = InstructionName("ti.arg")) {
            argTypeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), argTypeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return argTypeInfo
    }

    public func GetTypeInfoFromObject(obj: LLVMValueRef): LLVMValueRef {
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let typeInfoSlotType = unsafe { LLVMPointerType(typeInfoPtrType, 1u32) }
        // C++: CJNativeIRBuilder.cpp:2190-2196 GetTypeInfoFromObject; peel the AS1 load base with
        // CJBarrierLowering.cpp:1217-1227 uncolorIfGCPtr before reading the object header.
        let typeInfoSlot = CreateBitCast(obj, typeInfoSlotType, name: "obj.ti.slot")
        var typeInfo = LLVMNullValue()
        try (nameCString = InstructionName("ti")) {
            typeInfo = unsafe { LLVMBuildLoad2(builder.raw, typeInfoPtrType, typeInfoSlot, nameCString.value) }
        }
        LLVMSetInstructionMetadata(GetLLVMContext(), typeInfo, "invariant.load", GetCGContext().GetEmptyMDTuple())
        return typeInfo
    }

    public func CallIntrinsicGetTypeInfo(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
        let fixedArgs = ArrayList<LLVMValueRef>()
        fixedArgs.add(CreateBitCast(args[0], i8PtrType, name: "ti.template.raw"))
        fixedArgs.add(args[1])
        fixedArgs.add(CreateBitCast(args[2], i8PtrPtrType, name: "ti.args.i8"))
        return CreateIntrinsicCallNoInvoke(GET_TYPE_INFO_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), fixedArgs, name: "ti")
    }

    public func CreateTypeInfoArray(typeArgs: ArrayList<Type>): LLVMValueRef {
        let typeInfoProviders = if (let Some(currentFunction) <- cgFunction) {
            currentFunction.genericParamsMap
        } else {
            HashMap<Int64, (IRBuilder2) -> LLVMValueRef>()
        }
        return CreateTypeInfoArray(typeArgs, typeInfoProviders)
    }

    public func CreateTypeInfoArray(typeArgs: ArrayList<Type>,
        typeInfoProviders: HashMap<Int64, (IRBuilder2) -> LLVMValueRef>, canChangeBB!: Bool = true): LLVMValueRef {
        let typeInfoPtrType = CGType.GetOrCreateTypeInfoPtrType(GetLLVMContext())
        let arrayType = unsafe { LLVMArrayType(typeInfoPtrType, UInt32(typeArgs.size)) }
        let slot = CreateEntryAlloca(arrayType, name: "ti.args")
        let storeInst = CreateStore(unsafe { LLVMConstNull(arrayType) }, slot)
        let typeInfoElements = ArrayList<LLVMValueRef>()
        var hasStaticTypeInfo = false
        let i32Type = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            let argTy = typeArgs[idx].StripAllRefs()
            let argCGType = CGType.GetOrCreate(cgMod, argTy)
            if (argCGType.IsDynamicGI()) {
                typeInfoElements.add(unsafe { LLVMConstNull(typeInfoPtrType) })
                let rawTypeInfo = CreateTypeInfo(argTy, typeInfoProviders, canChangeBB: canChangeBB)
                let argTypeInfo = CreateBitCast(rawTypeInfo, typeInfoPtrType, name: "ti.arg.cast")
                let indices = ArrayList<LLVMValueRef>()
                indices.add(unsafe { LLVMConstInt(i32Type, 0u64, 0) })
                indices.add(unsafe { LLVMConstInt(i32Type, UInt64(idx), 0) })
                let argSlot = CreateInBoundsGEP(arrayType, slot, indices, name: "ti.arg")
                CreateStore(argTypeInfo, argSlot)
            } else {
                typeInfoElements.add(unsafe {
                    LLVMConstBitCast(argCGType.GetOrCreateTypeInfo(), typeInfoPtrType)
                })
                hasStaticTypeInfo = true
            }
            idx++
        }
        var realConstantArray = LLVMNullValue()
        if (typeInfoElements.isEmpty()) {
            realConstantArray = unsafe { LLVMConstArray(typeInfoPtrType, CPointer<LLVMValueRef>(), 0u32) }
        } else {
            try (valuePtr = LibC.malloc<LLVMValueRef>(count: typeInfoElements.size).asResource()) {
                var elementIdx: Int64 = 0
                while (elementIdx < typeInfoElements.size) {
                    unsafe { (valuePtr.value + elementIdx).write(typeInfoElements[elementIdx]) }
                    elementIdx++
                }
                realConstantArray = unsafe {
                    LLVMConstArray(typeInfoPtrType, valuePtr.value, UInt32(typeInfoElements.size))
                }
            }
        }
        if (!hasStaticTypeInfo) {
            unsafe { LLVMInstructionEraseFromParent(storeInst) }
        } else {
            unsafe { LLVMSetOperand(storeInst, 0u32, realConstantArray) }
        }
        return slot
    }

    public func CreateTypeInfoIsReferenceCall(chirTy: Type): LLVMValueRef {
        let baseTy = chirTy.StripAllRefs()
        if (!baseTy.IsGeneric()) {
            return if (CGType.GetOrCreate(cgMod, baseTy).IsReference()) { GetTrue() } else { GetFalse() }
        }
        let typeInfoValue = CreateTypeInfo(baseTy)
        return CreateTypeInfoIsReferenceCall(typeInfoValue)
    }

    public func CreateTypeInfoIsReferenceCall(typeInfoValue: LLVMValueRef): LLVMValueRef {
        let functionType = GetIntrinsicFunctionType(IS_REFERENCE_INTRINSIC_NAME)
        let parameterType = GetLLVMFunctionParamType(functionType, 0u32).getOrThrow()
        let args = ArrayList<LLVMValueRef>()
        args.add(CreateBitCast(typeInfoValue, parameterType, name: "isref.ti"))
        return CreateIntrinsicCallNoInvoke(IS_REFERENCE_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(), args, name: "isref")
    }

    private func GetRuntimeExceptionHelperType(): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(GetCjStringRefType())
        return MakeFunctionType(CGType.GetRefType(GetLLVMContext()), paramTypes)
    }

    private func GetThrowExceptionFunctionType(): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        paramTypes.add(CGType.GetRefType(GetLLVMContext()))
        return MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) }, paramTypes)
    }

    private func GetCjStringRefType(): LLVMTypeRef {
        // `String` is a fully-sized struct, so a String* parameter lives in address space 0, not 1
        // (mirror C++ CGFunctionType.cpp:117-125: getPointerTo(cgType->GetSize() ? 0U : 1U)).
        return unsafe { LLVMPointerType(GetCGContext().GetCjStringType(), 0u32) }
    }

    private func GetOrInsertRuntimeFunction(name: String, functionType: LLVMTypeRef): LLVMValueRef {
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                }
            }
            return result
        }
        throw IllegalStateException("cannot create runtime function without an LLVM module")
    }

    private func MakeFunctionType(returnType: LLVMTypeRef, paramTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        if (paramTypes.isEmpty()) {
            return unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 0) }
        }
        var result = LLVMNullType()
        try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
            var idx: Int64 = 0
            while (idx < paramTypes.size) {
                unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
                idx++
            }
            result = unsafe { LLVMFunctionType(returnType, paramPtr.value, UInt32(paramTypes.size), 0) }
        }
        return result
    }

    private func MakeFunctionTypeFromArgs(returnType: LLVMTypeRef, args: ArrayList<LLVMValueRef>): LLVMTypeRef {
        let paramTypes = ArrayList<LLVMTypeRef>()
        for (arg in args) {
            paramTypes.add(unsafe { LLVMTypeOf(arg) })
        }
        return MakeFunctionType(returnType, paramTypes)
    }

    private func CastIntegerToInt64(value: LLVMValueRef): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(value) }
        let bitWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        if (bitWidth == 64u32) {
            return value
        }
        let int64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        if (bitWidth < 64u32) {
            return CreateSExt(value, int64Type, name: "array.length.i64")
        }
        return CreateTrunc(value, int64Type, name: "array.length.i64")
    }

    public func CreateCopyTo(arrayCopyToInfo: ArrayCopyToInfo): Unit {
        let elemCGType = arrayCopyToInfo.elemType
        let src = arrayCopyToInfo.srcArrPtr
        let dst = arrayCopyToInfo.dstArrPtr
        let elemLLVMType = elemCGType.GetLLVMType()
        let intrinsicName = if (elemCGType.GetSize().isNone()) {
            ARRAY_COPY_GENERIC_INTRINSIC_NAME
        } else if (!IsTypeContainsRef(elemLLVMType)) {
            let align = cgMod.GetPrefTypeAlignment(elemLLVMType)
            CreateMemMove(dst, align, src, align, arrayCopyToInfo.dataSize)
            return
        } else if (elemLLVMType.toUIntNative() == CGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            ARRAY_COPY_REF_INTRINSIC_NAME
        } else {
            ARRAY_COPY_STRUCT_INTRINSIC_NAME
        }
        let dataSize = CreateZExtOrTrunc(arrayCopyToInfo.dataSize, GetSizetLLVMType())
        _ = CreateArrayCopyIntrinsic(intrinsicName, arrayCopyToInfo.dstBP, dst, arrayCopyToInfo.srcBP, src, dataSize)
    }

    // Keep the final segment outside the loop so a single copy bypasses the
    // loop backedge, including its GC safepoint.
    private func ArrayCopyInChunks(arrayCopyToInfo: ArrayCopyToInfo): Unit {
        let copyLen = arrayCopyToInfo.dataSize
        if (unsafe { LLVMSelfhostIsConstantInt(copyLen) } != 0 &&
            unsafe { LLVMConstIntGetZExtValue(copyLen) } <= 2147483647u64) {
            CreateCopyTo(arrayCopyToInfo)
            return
        }

        let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([GenNameForBB("arr.copy.cond"),
            GenNameForBB("arr.copy.body"), GenNameForBB("arr.copy.remainder"),
            GenNameForBB("arr.copy.tail"), GenNameForBB("arr.copy.exit")]))
        let header = blocks[0]
        let body = blocks[1]
        let remainder = blocks[2]
        let tail = blocks[3]
        let exit = blocks[4]
        // CodeGen/Base/IntrinsicsDispatcher.cpp:231-233: fixed 8-byte-aligned INT32_MAX chunk.
        // Do not query elemType.GetSize() here: for generic/unknown element types it is 0/None and
        // incorrectly ICE'd std.unittest* while upstream still emits the copy loop.
        let sizeOfSingleCopy = GetInt64(2147483640)
        let i64Ty = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        let preBlock = GetInsertBlock()
        CreateBr(header)

        SetInsertPoint(header)
        let offset = CreatePHI(i64Ty, name: "offset")
        AddIncoming(offset, ArrayList<LLVMValueRef>([GetInt64(0)]), ArrayList<LLVMBasicBlockRef>([preBlock]))
        let remaining = CreateBinary(ExprKind.SUB, copyLen, offset)
        let isLarge = CreateICmp(LLVMIntPredicate.UGT, remaining, sizeOfSingleCopy, name: "arr.copy.large")
        CreateCondBr(isLarge, body, remainder)

        SetInsertPoint(body)
        CopyArraySegment(arrayCopyToInfo, offset, sizeOfSingleCopy)
        let nextOffset = CreateBinary(ExprKind.ADD, offset, sizeOfSingleCopy)
        let backEdge = GetInsertBlock()
        CreateBr(header)
        AddIncoming(offset, ArrayList<LLVMValueRef>([nextOffset]), ArrayList<LLVMBasicBlockRef>([backEdge]))

        SetInsertPoint(remainder)
        let hasRemainder = CreateICmp(LLVMIntPredicate.NE, remaining, GetInt64(0), name: "arr.copy.nonempty")
        CreateCondBr(hasRemainder, tail, exit)
        SetInsertPoint(tail)
        CopyArraySegment(arrayCopyToInfo, offset, remaining)
        CreateBr(exit)
        SetInsertPoint(exit)
    }

    private func CopyArraySegment(copy: ArrayCopyToInfo, offset: LLVMValueRef, size: LLVMValueRef): Unit {
        let byteType = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let indices = ArrayList<LLVMValueRef>([offset])
        let src = CreateGEP(byteType, copy.srcArrPtr, indices, name: "src.arr.chunk")
        let dst = CreateGEP(byteType, copy.dstArrPtr, indices, name: "dst.arr.chunk")
        CreateCopyTo(ArrayCopyToInfo(copy.srcBP, copy.dstBP, src, dst, size, copy.elemType))
    }

    private func CreateArrayCopyIntrinsic(intrinsicName: String, dstBase: LLVMValueRef, dstData: LLVMValueRef,
        srcBase: LLVMValueRef, srcData: LLVMValueRef, dataSize: LLVMValueRef): LLVMValueRef {
        let overloadedTypes = ArrayList<LLVMTypeRef>()
        overloadedTypes.add(unsafe { LLVMTypeOf(dataSize) })
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dstBase, CGType.GetRefType(GetLLVMContext()), name: "array.copy.dst.base"))
        args.add(CreatePointerCast(dstData, CGType.GetRefType(GetLLVMContext()), name: "array.copy.dst"))
        args.add(CreatePointerCast(srcBase, CGType.GetRefType(GetLLVMContext()), name: "array.copy.src.base"))
        args.add(CreatePointerCast(srcData, CGType.GetRefType(GetLLVMContext()), name: "array.copy.src"))
        args.add(dataSize)
        return CreateIntrinsicCall(intrinsicName, overloadedTypes, args)
    }

    public func IsTypeContainsRef(llvmTy: LLVMTypeRef): Bool {
        if (llvmTy.isNull()) {
            return false
        }
        let cgCtx = GetCGContext()
        if (let Some(cached) <- cgCtx.GetTypeContainsRef(llvmTy)) {
            return cached
        }
        let kind = unsafe { LLVMGetTypeKind(llvmTy) }
        if (kind == LLVM_STRUCT_TYPE_KIND && unsafe { LLVMIsOpaqueStruct(llvmTy) } != 0) {
            return false
        }
        var result = false
        if (kind == LLVM_POINTER_TYPE_KIND) {
            result = unsafe { LLVMGetPointerAddressSpace(llvmTy) } == 1u32
        } else if (kind == LLVM_STRUCT_TYPE_KIND) {
            let elementCount = unsafe { LLVMCountStructElementTypes(llvmTy) }
            var idx: UInt32 = 0
            while (idx < elementCount) {
                if (IsTypeContainsRef(unsafe { LLVMStructGetTypeAtIndex(llvmTy, idx) })) {
                    result = true
                    break
                }
                idx++
            }
        } else if (kind == LLVM_ARRAY_TYPE_KIND) {
            result = unsafe { LLVMGetArrayLength(llvmTy) } != 0u32 &&
                IsTypeContainsRef(unsafe { LLVMGetElementType(llvmTy) })
        } else if (kind == LLVM_VECTOR_TYPE_KIND || kind == LLVM_SCALABLE_VECTOR_TYPE_KIND) {
            result = IsTypeContainsRef(unsafe { LLVMGetElementType(llvmTy) })
        }
        cgCtx.SetTypeContainsRef(llvmTy, result)
        return result
    }

    func LookupIntrinsicID(intrinsicName: String): UInt32 {
        return intrinsicIDs.Get(intrinsicName)
    }

    private func IsBasicBlockNamedAllocas(block: LLVMBasicBlockRef): Bool {
        if (block.isNull()) {
            return false
        }
        let blockName = unsafe { LLVMGetBasicBlockName(block) }
        if (blockName.isNull()) {
            return false
        }
        return unsafe { strcmp(blockName, ALLOCAS_CSTRING) } == 0
    }

    private func IsBasicBlockNamed(block: LLVMBasicBlockRef, name: String): Bool {
        if (block.isNull()) {
            return false
        }
        let blockName = unsafe { LLVMGetBasicBlockName(block) }
        if (blockName.isNull()) {
            return false
        }
        var result = false
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { strcmp(blockName, nameCString.value) } == 0
        }
        return result
    }

    private func FindOrCreatePrepTiAfterAllocas(parentFunction: LLVMValueRef,
        allocasBlock: LLVMBasicBlockRef): LLVMBasicBlockRef {
        let nextBlock = unsafe { LLVMGetNextBasicBlock(allocasBlock) }
        if (!nextBlock.isNull() && IsBasicBlockNamed(nextBlock, "prepTi")) {
            return nextBlock
        }
        let oldEntry = if (nextBlock.isNull()) {
            unsafe { LLVMGetEntryBasicBlock(parentFunction) }
        } else {
            nextBlock
        }
        let created = CreateEntryBasicBlock(parentFunction, "prepTi")
        unsafe { LLVMMoveBasicBlockAfter(created, allocasBlock) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(allocasBlock) }
        CJC_ASSERT(!terminator.isNull())
        unsafe { LLVMSetSuccessor(terminator, 0u32, created) }
        SetInsertPoint(created)
        if (!oldEntry.isNull()) {
            CreateBr(oldEntry)
        }
        return created
    }

    private func IsFloatOperand(ty: Option<Type>): Bool {
        if (let Some(valueType) <- ty) {
            return valueType.IsFloat()
        }
        return false
    }

    private func IsUnsignedOperand(ty: Option<Type>): Bool {
        if (let Some(valueType) <- ty) {
            return valueType.IsUnsignedInteger()
        }
        return false
    }

    private func SelectLessThanPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.ULT } else { LLVMIntPredicate.SLT }
    }

    private func SelectLessEqualPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.ULE } else { LLVMIntPredicate.SLE }
    }

    private func SelectGreaterThanPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.UGT } else { LLVMIntPredicate.SGT }
    }

    private func SelectGreaterEqualPredicate(ty: Option<Type>): LLVMIntPredicate {
        return if (IsUnsignedOperand(ty)) { LLVMIntPredicate.UGE } else { LLVMIntPredicate.SGE }
    }
}

public class TemporarilySetDebugLocInThisScope <: Resource {
    private let irBuilder: IRBuilder2
    private let oldLocation: LLVMMetadataRef
    private var closed: Bool = false

    public init(irBuilder: IRBuilder2, newLocation: LLVMMetadataRef) {
        this.irBuilder = irBuilder
        oldLocation = unsafe { LLVMGetCurrentDebugLocation2(irBuilder.GetBuilder().raw) }
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, newLocation) }
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        unsafe { LLVMSetCurrentDebugLocation2(irBuilder.GetBuilder().raw, oldLocation) }
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

private func GetTypeDefFromImplicitUsedFuncParam(cgModule: CGModule, funcName: String,
    paramIndex: Int64): Type {
    let functionValue = cgModule.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcName).getOrThrow()
    let functionType = (functionValue as Function).getOrThrow().GetFuncType().getOrThrow()
    let classBaseType = functionType.GetParamType(paramIndex).StripAllRefs()
    CJC_ASSERT(classBaseType.IsClass())
    return classBaseType
}

private func CreateImplicitUsedFuncCall(irBuilder: IRBuilder2, funcMangledName: String,
    args: ArrayList<LLVMValueRef>): LLVMValueRef {
    let implicitImportedFunc = irBuilder.GetCGModule().GetOrInsertCGFunction(
        irBuilder.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(funcMangledName).getOrThrow())
    return irBuilder.CreateCallOrInvoke(implicitImportedFunc.GetRawFunction(), args)
}

private func CreateExceptionAndThrow(irBuilder: IRBuilder2, _: String,
    exceptionInitFuncName: String): Unit {
    let exceptionClassType = GetTypeDefFromImplicitUsedFuncParam(
        irBuilder.GetCGModule(), exceptionInitFuncName, 0)
    let exceptionValue = irBuilder.CallClassIntrinsicAlloc(exceptionClassType)
    let initializedException = CreateImplicitUsedFuncCall(irBuilder, exceptionInitFuncName,
        ArrayList<LLVMValueRef>([exceptionValue, irBuilder.CreateTypeInfo(exceptionClassType)]))
    irBuilder.CallExceptionIntrinsicThrow(initializedException)
}
