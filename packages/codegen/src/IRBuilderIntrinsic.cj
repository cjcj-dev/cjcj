package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{CJC_ASSERT, InternalError}

private let SET_LOCATION_INTRINSIC_NAME: String = "llvm.cj.set.location"
private let PTR_ANNOTATION_INTRINSIC_NAME: String = "llvm.ptr.annotation"
private let PLAIN_SAFE_REPRESENTATION_MARKER: String = "cj.repr.plain_safe.v1"
private let PLAIN_SAFE_REPRESENTATION_GLOBAL: String = ".cj.repr.plain_safe"
private let FILL_IN_STACK_TRACE_INTRINSIC_NAME: String = "llvm.cj.fill.in.stack.trace"
private let STRING_DEDUP_CANONICAL_INTRINSIC_NAME: String = "llvm.cj.string.dedup.canonical"
private let NEW_CJ_THREAD_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "NewCJThread"
private let NEW_CJ_THREAD_NO_RETURN_FUNC_NAME: String = PREFIX_OF_BACKEND_SYMS + "NewCJThreadNoReturn"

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

let intrinsicIDs = LLVMNameIDCache({ name, size => unsafe { LLVMLookupIntrinsicID(name, size) } })

extend IRBuilder2 {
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
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallInteropIntrinsics(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallSyncIntrinsics(kind: IntrinsicKind, args: ArenaOperands, typeArgs: ArrayList<ArenaTypeRef>,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        if (IsAtomicIntrinsicKind(kind)) {
            return CallAtomicIntrinsics(kind, MapIntrinsicArguments(args), typeArgs, resultType)
        }
        return CallMappedIntrinsic(kind, args, resultType)
    }

    public func CallStackTraceIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        let parameters = MapIntrinsicArguments(args)
        if (kind == IntrinsicKind.FILL_IN_STACK_TRACE) {
            CJC_ASSERT(!parameters.isEmpty())
            let retTy = resultType.getOrThrow()
            let uint64ArrayTy = (DeRef(retTy))
            let funcArgs = RawValuesOfCGValues(parameters)
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            funcArgs[0] = CreateBitCast(CreateTypeInfo(uint64ArrayTy), i8PtrTy)
            return CreateIntrinsicCallNoInvoke(FILL_IN_STACK_TRACE_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                funcArgs)
        }
        if (kind == IntrinsicKind.CANONICALIZE_STRING_BACKING) {
            CJC_ASSERT(!parameters.isEmpty())
            let retTy = resultType.getOrThrow()
            let uint8ArrayTy = (DeRef(retTy))
            let funcArgs = RawValuesOfCGValues(parameters)
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            funcArgs.add(CreateBitCast(CreateTypeInfo(uint8ArrayTy), i8PtrTy), at: 0)
            return CreateIntrinsicCallNoInvoke(STRING_DEDUP_CANONICAL_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                funcArgs)
        }
        if (kind == IntrinsicKind.DECODE_STACK_TRACE) {
            let retTy = resultType.getOrThrow()
            let retCGType = cgMod.GetArenaCGType(retTy)
            let resultStructTy = retTy
            let uint8ArrayTy = (DeRef(resultStructTy.GetStructDef().GetInstanceVar(0).ty).AsRawArrayType())
                .getOrThrow()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(uint8ArrayTy))
            return CallIntrinsicFunction(retCGType.GetLLVMType(), "CJ_MCC_DecodeStackTrace", parameters,
                ArrayList<String>())
        }
        throw IllegalStateException("unsupported stack trace intrinsic")
    }

    public func CallThreadInfoIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        let parameters = MapIntrinsicArguments(args)
        let retTy = resultType.getOrThrow()
        let retCGType = cgMod.GetArenaCGType(retTy)
        if (kind == IntrinsicKind.DUMP_CURRENT_THREAD_INFO) {
            let snapshotInfoDef = retTy.GetStructDef()
            let stackTraceArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(2).ty))
            parameters.add(CreateTypeInfoAsInt8RefCGValue(stackTraceArrayTy))
            let charArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(0).ty))
            parameters.add(CreateTypeInfoAsInt8RefCGValue(charArrayTy))
            return CallIntrinsicFunction(retCGType.GetLLVMType(), "CJ_MCC_GetCurrentThreadSnapshot", parameters,
                ArrayList<String>())
        }
        if (kind == IntrinsicKind.DUMP_ALL_THREADS_INFO) {
            let snapshotArrayTy = (DeRef(retTy))
            let snapshotInfoDef = snapshotArrayTy.GetElementType().GetStructDef()
            parameters.add(CreateTypeInfoAsInt8RefCGValue(snapshotArrayTy))
            let stackTraceArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(2).ty))
            parameters.add(CreateTypeInfoAsInt8RefCGValue(stackTraceArrayTy))
            let charArrayTy = (DeRef(snapshotInfoDef.GetInstanceVar(0).ty))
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

    public func CallIntrinsicForUninitialized(ty: ArenaTypeRef): LLVMValueRef {
        if (ty.IsGeneric()) {
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>([
                GenNameForBB("handle_ref"), GenNameForBB("handle_non_ref"), GenNameForBB("handle_nothing"),
                GenNameForBB("get_uninitialized_value")]))
            let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
            let ti = CreateBitCast(CreateTypeInfo(ty), i8PtrTy)
            let nothingTi = CreateBitCast(ArenaCGType.GetNothingCGType(cgMod).GetTypeInfo(), i8PtrTy)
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
        let directSymbol = DirectRuntimeSymbol(name)
        // A Cangjie function returns Unit through an sret parameter. A C function returns void.
        let returnsUnit = directSymbol.isSome() &&
            retType.toUIntNative() == ArenaCGType.GetUnitType(GetLLVMContext()).toUIntNative()
        let hasSRet = returnsUnit || IntrinsicFunctionNeedsSRet(retType)
        let callArgs = BuildIntrinsicFunctionCallArgs(name, retType, hasSRet, parameters)
        let functionValue = if (let Some(symbol) <- directSymbol) {
            callArgs[0] = RuntimeObjectArgument(name, callArgs[0])
            let result = if (hasSRet) { unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) } } else { retType }
            GetOrCreateCangjieRuntimeFunction(symbol, MakeFunctionTypeFromArgs(result, callArgs), hasSRet, isLeaf: true)
        } else {
            let parameterTypes = BuildIntrinsicFunctionParamTypes(name, parameters)
            let functionType = BuildIntrinsicFunctionType(retType, parameterTypes, hasSRet)
            GetOrCreateIntrinsicFunction(name, functionType, retType, hasSRet, attributes)
        }
        let callInst = CreateCallOrInvoke(functionValue, callArgs)
        if (returnsUnit) {
            return unsafe { LLVMConstNull(retType) }
        }
        if (hasSRet) {
            return callArgs[0]
        }
        return callInst
    }

    public func CallIntrinsicFuncRefEq(parameters: ArrayList<CGValue>): LLVMValueRef {
        CJC_ASSERT(parameters.size == 2)
        let realUUID0 = GetRealUUIDForAutoEnvClass(parameters[0].GetRawValue())
        let realUUID1 = GetRealUUIDForAutoEnvClass(parameters[1].GetRawValue())
        return CreateICmp(LLVMIntPredicate.EQ, realUUID0, realUUID1, name: "refeq")
    }

    private func CallMappedIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        return CallMappedIntrinsicWithCGValues(kind, MapIntrinsicArguments(args), resultType)
    }

    private func CallMappedIntrinsicWithCGValues(kind: IntrinsicKind, parameters: ArrayList<CGValue>,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        if (let Some(result) <- TryCallCangjieRuntime(kind, parameters)) {
            return result
        }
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

    internal func CreatePlainSafeRepresentationMarker(value: LLVMValueRef): LLVMValueRef {
        if (value.isNull()) {
            return value
        }
        let valueType = unsafe { LLVMTypeOf(value) }
        if (valueType.isNull() || unsafe { LLVMGetTypeKind(valueType) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
            return value
        }
        if (unsafe { LLVMGetPointerAddressSpace(valueType) } == 1u32) {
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
            ArrayList<LLVMTypeRef>([valueType, i8PtrType]), args, name: "repr.plain_safe")
        if (!annotation.isNull()) {
            // This marker describes a value for the ABI verifier. It has no
            // runtime effect and can disappear when the value becomes dead.
            AddMemoryAttribute(annotation, MEMORY_NONE)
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

    internal func CallMappedLLVMIntrinsic(kind: IntrinsicKind, args: ArrayList<LLVMValueRef>,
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
                if (argType.isNull() || unsafe { LLVMGetTypeKind(argType) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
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

    internal func MapIntrinsicArguments(args: ArenaOperands): ArrayList<CGValue> {
        let parameters = ArrayList<CGValue>()
        for (operandIndex in 0..args.size) {
            let arg = args[operandIndex]
            parameters.add(cgMod.GetMappedCGValue(arg))
        }
        return parameters
    }

    internal func RawValuesOfCGValues(parameters: ArrayList<CGValue>): ArrayList<LLVMValueRef> {
        let rawValues = ArrayList<LLVMValueRef>()
        for (parameter in parameters) {
            rawValues.add(parameter.GetRawValue())
        }
        return rawValues
    }

    private func ResultLLVMType(resultType: Option<ArenaTypeRef>): LLVMTypeRef {
        if (let Some(retTy) <- resultType) {
            return cgMod.GetArenaCGType(retTy).GetLLVMType()
        }
        return ArenaCGType.GetUnitType(GetLLVMContext())
    }

    private func CreateTypeInfoAsInt8RefCGValue(chirTy: ArenaTypeRef): CGValue {
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 0u32) }
        return CGValue(CreateBitCast(CreateTypeInfo(chirTy), i8PtrTy),
            cgMod.GetArenaCGType(ArenaCGType.GetRefTypeOfCHIRInt8(GetCGContext().declarations)))
    }

    private func IntrinsicFunctionNeedsSRet(retType: LLVMTypeRef): Bool {
        return retType.toUIntNative() != ArenaCGType.GetUnitType(GetLLVMContext()).toUIntNative() &&
            unsafe { LLVMGetTypeKind(retType) } == BUILDER_LLVM_STRUCT_TYPE_KIND
    }

    private func BuildIntrinsicFunctionParamTypes(name: String,
        parameters: ArrayList<CGValue>): ArrayList<LLVMTypeRef> {
        let parameterTypes = ArrayList<LLVMTypeRef>()
        for (parameter in parameters) {
            let valueCGType = parameter.GetCGType().getOrThrow()
            var paramType = unsafe { LLVMTypeOf(parameter.GetRawValue()) }
            if (valueCGType.IsStructPtrType()) {
                if (!IsReflectIntrinsicFunctionName(name)) {
                    parameterTypes.add(ArenaCGType.GetRefType(GetLLVMContext()))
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

    internal func GetOrCreateIntrinsicFunction(name: String, functionType: LLVMTypeRef, retType: LLVMTypeRef,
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
            if (valueCGType.IsStructPtrType()) {
                if (!IsReflectIntrinsicFunctionName(name)) {
                    callArgs.add(GetTrackedBasePtr(llvmVal) ??
                        unsafe { LLVMConstNull(ArenaCGType.GetRefType(GetLLVMContext())) })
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
            case IntrinsicKind.ATOMIC_SWAP | IntrinsicKind.PTR_ATOMIC_SWAP => Some(0u32)
            case IntrinsicKind.ATOMIC_FETCH_ADD | IntrinsicKind.PTR_ATOMIC_FETCH_ADD => Some(1u32)
            case IntrinsicKind.ATOMIC_FETCH_SUB | IntrinsicKind.PTR_ATOMIC_FETCH_SUB => Some(2u32)
            case IntrinsicKind.ATOMIC_FETCH_AND | IntrinsicKind.PTR_ATOMIC_FETCH_AND => Some(3u32)
            case IntrinsicKind.ATOMIC_FETCH_OR | IntrinsicKind.PTR_ATOMIC_FETCH_OR => Some(5u32)
            case IntrinsicKind.ATOMIC_FETCH_XOR | IntrinsicKind.PTR_ATOMIC_FETCH_XOR => Some(6u32)
            case _ => None
        }
    }

    internal func AtomicAlignBytes(valueType: LLVMTypeRef): UInt32 {
        let storeBytes = UInt32(cgMod.GetTypeStoreSize(valueType))
        if (storeBytes > 0u32) {
            return storeBytes
        }
        let bits = UInt32(unsafe { LLVMSelfhostGetPrimitiveSizeInBits(valueType) })
        let bytes = (bits + 7u32) / 8u32
        return if (bytes > 0u32) { bytes } else { 1u32 }
    }

    internal func NaturalAlignBytes(valueType: LLVMTypeRef, cgType!: Option<ArenaCGType> = None): UInt32 {
        if (let Some(ty) <- cgType) {
            if (let Some(align) <- ty.GetAlign()) {
                if (align > 0) {
                    return UInt32(align)
                }
            }
        }
        let abiAlign = cgMod.GetABITypeAlignment(valueType)
        if (abiAlign > 0u32) {
            return abiAlign
        }
        return AtomicAlignBytes(valueType)
    }

    private func DecodeAtomicOrderingArg(args: ArrayList<CGValue>, index: Int64): UInt32 {
        if (index >= 0 && index < args.size) {
            let raw = args[index].GetRawValue()
            if (!raw.isNull() && unsafe { LLVMSelfhostIsConstantInt(raw) } != 0) {
                return UInt32(unsafe { LLVMConstIntGetZExtValue(raw) })
            }
        }
        return UInt32(SEQ_CST_AS_INT32)
    }

    private func IsBoolLLVMType(ty: LLVMTypeRef): Bool {
        return !ty.isNull() &&
            unsafe { LLVMGetTypeKind(ty) } == BUILDER_LLVM_INTEGER_TYPE_KIND &&
            unsafe { LLVMGetIntTypeWidth(ty) } == 1u32
    }

    private func CallAtomicIntrinsics(kind: IntrinsicKind, args: ArrayList<CGValue>, typeArgs: ArrayList<ArenaTypeRef>,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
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
            unsafe { LLVMGetTypeKind(fieldPtrType) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
            unsafe { LLVMGetPointerAddressSpace(fieldPtrType) }
        } else {
            0u32
        }
        let fixedFieldPtrType = unsafe { LLVMPointerType(ArenaCGType.GetRefType(GetLLVMContext()), fieldPtrAddrSpace) }
        parameters.add(CreateBitCast(fieldPtr, fixedFieldPtrType))
        if (isCompareAndSwap) {
            let succOrder = if (args.size >= 5) {
                GetInt32(Int64(DecodeAtomicOrderingArg(args, 3)))
            } else {
                GetInt32(SEQ_CST_AS_INT32)
            }
            let failOrder = if (args.size >= 5) {
                GetInt32(Int64(DecodeAtomicOrderingArg(args, 4)))
            } else {
                GetInt32(SEQ_CST_AS_INT32)
            }
            parameters.add(succOrder)
            parameters.add(failOrder)
        } else {
            let order = if (args.size >= 2) {
                GetInt32(Int64(DecodeAtomicOrderingArg(args, args.size - 1)))
            } else {
                GetInt32(SEQ_CST_AS_INT32)
            }
            parameters.add(order)
        }
        if (kind == IntrinsicKind.ATOMIC_STORE || kind == IntrinsicKind.ATOMIC_SWAP) {
            // Function parameters can carry RefType(Option<T>) as their ABI
            // representation. Classify the intrinsic's logical value type:
            // testing the mapped pointer size would publish the box itself.
            let valueType = typeArgs[1]
            let valueCGType = cgMod.GetArenaCGType(valueType)
            if (valueCGType.GetSize().isNone() && !valueType.IsGeneric()) {
                let payloadPtr = GetPayloadFromObject(args[1].GetRawValue())
                parameters[0] = CallGCRead(ArrayList<LLVMValueRef>([args[1].GetRawValue(), payloadPtr]))
            }
        }
        let result = CallMappedLLVMIntrinsic(kind, parameters, ArrayList<LLVMTypeRef>())
        if (let Some(retTy) <- resultType) {
            if (!retTy.IsGeneric()) {
                let retCGType = cgMod.GetArenaCGType(retTy)
                if (retCGType.GetSize().isNone()) {
                    CJC_ASSERT(kind == IntrinsicKind.ATOMIC_LOAD || kind == IntrinsicKind.ATOMIC_SWAP)
                    let boxVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([CreateTypeInfo(retTy),
                        GetInt32(Int64(GetPtrSize()))]))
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
        let align = AtomicAlignBytes(fieldType)
        if (kind == IntrinsicKind.ATOMIC_COMPARE_AND_SWAP) {
            let succOrder = DecodeAtomicOrderingArg(args, 3)
            let failOrder = DecodeAtomicOrderingArg(args, 4)
            let cas = unsafe {
                LLVMSelfhostCreateAtomicCmpXchg(builder.raw, plainFieldPtr, args[1].GetRawValue(),
                    args[2].GetRawValue(), align, succOrder, failOrder, 0i32)
            }
            return CreateExtractValue(cas, 1u32)
        }
        if (let Some(op) <- AtomicRMWOp(kind)) {
            let order = DecodeAtomicOrderingArg(args, 2)
            return unsafe {
                LLVMSelfhostCreateAtomicRMW(builder.raw, op, plainFieldPtr, args[1].GetRawValue(), align, order)
            }
        }
        if (kind == IntrinsicKind.ATOMIC_STORE) {
            let order = DecodeAtomicOrderingArg(args, 2)
            let _ = unsafe {
                LLVMSelfhostCreateAtomicStore(builder.raw, args[1].GetRawValue(), plainFieldPtr, align, order)
            }
            return LLVMNullValue()
        }
        if (kind == IntrinsicKind.ATOMIC_LOAD) {
            let order = DecodeAtomicOrderingArg(args, 1)
            return unsafe {
                LLVMSelfhostCreateAtomicLoad(builder.raw, fieldType, plainFieldPtr, align, order, EMPTY_CSTRING)
            }
        }
        return LLVMNullValue()
    }

    public func CallPtrAtomicIntrinsics(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        let params = MapIntrinsicArguments(args)
        CJC_ASSERT(!params.isEmpty())
        let ptr = params[0].GetRawValue()
        let i8Ty = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }

        if (kind == IntrinsicKind.PTR_ATOMIC_LOAD) {
            let elemTy = ResultLLVMType(resultType)
            let order = DecodeAtomicOrderingArg(params, 1)
            if (IsBoolLLVMType(elemTy)) {
                let loaded = unsafe {
                    LLVMSelfhostCreateAtomicLoad(builder.raw, i8Ty, ptr, 1u32, order, EMPTY_CSTRING)
                }
                return CreateTrunc(loaded, elemTy, name: "ptr.atomic.bool")
            }
            let align = AtomicAlignBytes(elemTy)
            return unsafe {
                LLVMSelfhostCreateAtomicLoad(builder.raw, elemTy, ptr, align, order, EMPTY_CSTRING)
            }
        }

        if (kind == IntrinsicKind.PTR_ATOMIC_STORE) {
            CJC_ASSERT(params.size >= 2)
            let val = params[1].GetRawValue()
            let valTy = unsafe { LLVMTypeOf(val) }
            let order = DecodeAtomicOrderingArg(params, 2)
            if (IsBoolLLVMType(valTy)) {
                let val8 = CreateZExt(val, i8Ty, name: "ptr.atomic.bool.zext")
                let _ = unsafe {
                    LLVMSelfhostCreateAtomicStore(builder.raw, val8, ptr, 1u32, order)
                }
                return LLVMNullValue()
            }
            let align = AtomicAlignBytes(valTy)
            let _ = unsafe {
                LLVMSelfhostCreateAtomicStore(builder.raw, val, ptr, align, order)
            }
            return LLVMNullValue()
        }

        if (let Some(op) <- AtomicRMWOp(kind)) {
            CJC_ASSERT(params.size >= 2)
            let val = params[1].GetRawValue()
            let valTy = unsafe { LLVMTypeOf(val) }
            let order = DecodeAtomicOrderingArg(params, 2)
            if (IsBoolLLVMType(valTy)) {
                let val8 = CreateZExt(val, i8Ty, name: "ptr.atomic.bool.zext")
                let prev = unsafe {
                    LLVMSelfhostCreateAtomicRMW(builder.raw, op, ptr, val8, 1u32, order)
                }
                return CreateTrunc(prev, valTy, name: "ptr.atomic.bool")
            }
            let align = AtomicAlignBytes(valTy)
            return unsafe {
                LLVMSelfhostCreateAtomicRMW(builder.raw, op, ptr, val, align, order)
            }
        }

        if (kind == IntrinsicKind.PTR_ATOMIC_CAS || kind == IntrinsicKind.PTR_ATOMIC_CAS_VAL ||
            kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK || kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL) {
            CJC_ASSERT(params.size >= 3)
            let expected = params[1].GetRawValue()
            let desired = params[2].GetRawValue()
            let valTy = unsafe { LLVMTypeOf(expected) }
            let succOrder = DecodeAtomicOrderingArg(params, 3)
            let failOrder = DecodeAtomicOrderingArg(params, 4)
            let isWeak: Int32 = if (kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK ||
                kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL) { 1i32 } else { 0i32 }
            let returnsPair = kind == IntrinsicKind.PTR_ATOMIC_CAS_VAL ||
                kind == IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL

            var oldVal = LLVMNullValue()
            var okVal = LLVMNullValue()
            if (IsBoolLLVMType(valTy)) {
                let exp8 = CreateZExt(expected, i8Ty, name: "ptr.cas.exp.zext")
                let des8 = CreateZExt(desired, i8Ty, name: "ptr.cas.des.zext")
                let cas = unsafe {
                    LLVMSelfhostCreateAtomicCmpXchg(builder.raw, ptr, exp8, des8, 1u32, succOrder, failOrder, isWeak)
                }
                oldVal = CreateTrunc(CreateExtractValue(cas, 0u32), valTy, name: "ptr.cas.old")
                okVal = CreateExtractValue(cas, 1u32, name: "ptr.cas.ok")
            } else {
                let align = AtomicAlignBytes(valTy)
                let cas = unsafe {
                    LLVMSelfhostCreateAtomicCmpXchg(builder.raw, ptr, expected, desired, align, succOrder, failOrder,
                        isWeak)
                }
                oldVal = CreateExtractValue(cas, 0u32, name: "ptr.cas.old")
                okVal = CreateExtractValue(cas, 1u32, name: "ptr.cas.ok")
            }
            if (!returnsPair) {
                return okVal
            }
            let retTy = resultType.getOrThrow()
            let retCGType = cgMod.GetArenaCGType(retTy)
            let tupleTy = retCGType.GetLLVMType()
            var agg = unsafe { LLVMGetUndef(tupleTy) }
            let idx0 = retCGType.layout.PhysicalFieldIndex(0u32)
            let idx1 = retCGType.layout.PhysicalFieldIndex(1u32)
            agg = unsafe { LLVMBuildInsertValue(builder.raw, agg, oldVal, idx0, EMPTY_CSTRING) }
            agg = unsafe { LLVMBuildInsertValue(builder.raw, agg, okVal, idx1, EMPTY_CSTRING) }
            return agg
        }

        return LLVMNullValue()
    }

    public func CallFenceIntrinsic(kind: IntrinsicKind, args: ArenaOperands): LLVMValueRef {
        let params = MapIntrinsicArguments(args)
        let order = DecodeAtomicOrderingArg(params, 0)
        let singleThread: Int32 = if (kind == IntrinsicKind.COMPILER_FENCE) { 1i32 } else { 0i32 }
        let _ = unsafe { LLVMSelfhostCreateFence(builder.raw, order, singleThread) }
        return LLVMNullValue()
    }

    public func CallPtrVolatileIntrinsic(kind: IntrinsicKind, args: ArenaOperands,
        resultType: Option<ArenaTypeRef>): LLVMValueRef {
        let params = MapIntrinsicArguments(args)
        CJC_ASSERT(!params.isEmpty())
        let ptr = params[0].GetRawValue()
        if (kind == IntrinsicKind.PTR_VOLATILE_READ) {
            let retTy = resultType.getOrThrow()
            let retCGType = cgMod.GetArenaCGType(retTy)
            let elemTy = retCGType.GetLLVMType()
            let align = NaturalAlignBytes(elemTy, cgType: Some(retCGType))
            try (nameCString = InstructionName("ptr.vread")) {
                return unsafe {
                    LLVMSelfhostCreateVolatileLoad(builder.raw, elemTy, ptr, align, nameCString.value)
                }
            }
        }
        if (kind == IntrinsicKind.PTR_VOLATILE_WRITE) {
            CJC_ASSERT(params.size >= 2)
            let val = params[1].GetRawValue()
            let valTy = unsafe { LLVMTypeOf(val) }
            let align = NaturalAlignBytes(valTy, cgType: params[1].GetCGType())
            let _ = unsafe {
                LLVMSelfhostCreateVolatileStore(builder.raw, val, ptr, align)
            }
            return LLVMNullValue()
        }
        return LLVMNullValue()
    }

    public func GenerateCallExpectFunction(val: LLVMValueRef, expectVal: LLVMValueRef): LLVMValueRef {
        let valueType = unsafe { LLVMTypeOf(val) }
        let bitWidth = unsafe { LLVMGetIntTypeWidth(valueType) }
        let (expectFunction, functionType) = if (let Some(cached) <- cgMod.GetCachedExpectIntrinsic(bitWidth)) {
            cached
        } else {
            let paramPtr = operands.Copy2(valueType, valueType)
            let fnTy = unsafe { LLVMFunctionType(valueType, paramPtr, 2u32, 0) }
            let fn = cgMod.GetOrInsertFunction("llvm.expect." + IntegerTypeName(bitWidth), fnTy)
            cgMod.CacheExpectIntrinsic(bitWidth, (fn, fnTy))
            (fn, fnTy)
        }
        return CreateCall2(expectFunction, functionType, val, expectVal)
    }

    public func CallIntrinsicNull(): LLVMValueRef {
        return unsafe { LLVMConstNull(ArenaCGType.GetRefType(GetLLVMContext())) }
    }

    public func CallIntrinsicIsNull(value: LLVMValueRef): LLVMValueRef {
        return CreateICmp(LLVMIntPredicate.EQ, value, CallIntrinsicNull())
    }

    public func CallIntrinsicIsNonNull(value: LLVMValueRef): LLVMValueRef {
        return CreateICmp(LLVMIntPredicate.NE, value, CallIntrinsicNull())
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
        args.add(CreateEntryAlloca(ArenaCGType.GetUnitType(GetLLVMContext())))
        if (let Some(helperNode) <- GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(helperName)) {
            let helperFunc = cgMod.GetOrInsertCGFunction(helperNode)
            return CreateCallOrInvoke(helperFunc.GetRawFunction(), args)
        }
        return CreateImplicitUsedFunctionCall(helperName, args)
    }

    public func CreateGetCommandLineArgsCall(args: ArrayList<LLVMValueRef>): LLVMValueRef {
        return CreateImplicitUsedFunctionCall("_CNat18getCommandLineArgsHv", args)
    }

    func LookupIntrinsicID(intrinsicName: String): UInt32 {
        return intrinsicIDs.Get(intrinsicName)
    }
}
