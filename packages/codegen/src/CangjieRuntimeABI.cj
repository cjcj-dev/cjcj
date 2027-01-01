package cjcj::codegen

import cjcj::chir.IntrinsicKind
import cjcj::option.{GlobalOptions, OSType}
import std.collection.{ArrayList, HashMap}

private func HasNativeRuntimeABI(options: GlobalOptions): Bool {
    return options.IsCangjieRuntimeABI() && options.SupportsNativeRuntimeABI()
}

// Every supported native 64-bit runtime supplies the sync_live scheduler hooks.
internal func HasLiveRuntimeABI(options: GlobalOptions): Bool {
    return HasNativeRuntimeABI(options)
}

// Direct metadata entry points use the native 64-bit TypeInfo layout. Keep a
// module marker for the LLVM lowering pass so it can distinguish these calls
// from legacy-C modules without guessing from symbol names alone.
internal func HasDirectRuntimeABI(options: GlobalOptions): Bool {
    return HasNativeRuntimeABI(options)
}

// The ELF runtime exports _CN* and Mach-O links the package definitions.
// The Windows import library only exposes a subset of the native functions.
private func HasExtendedRuntimeABI(options: GlobalOptions): Bool {
    return HasDirectRuntimeABI(options) && options.target.os != OSType.WINDOWS
}

// These zero-argument intrinsics all return a 64-bit counter on native targets.
// Leave dispatch and barrier intrinsics visible until LLVM has optimized them.
// Their address arguments are converted only after statepoint rewriting.
private func RuntimeCounter(kind: IntrinsicKind): Option<String> {
    return match (kind) {
        case IntrinsicKind.GET_MAX_HEAP_SIZE => Some("_CN12rt_zgc_cycle18zMccGetMaxHeapSizeHv")
        case IntrinsicKind.GET_ALLOCATE_HEAP_SIZE => Some("_CN12rt_zgc_cycle24zMccGetAllocatedHeapSizeHv")
        case IntrinsicKind.GET_REAL_HEAP_SIZE => Some("_CN12rt_zgc_cycle19zMccGetRealHeapSizeHv")
        case IntrinsicKind.GET_GC_COUNT => Some("_CN12rt_zgc_cycle14zMccGetGCCountHv")
        case IntrinsicKind.GET_GC_TIME_US => Some("_CN12rt_zgc_cycle15zMccGetGCTimeUsHv")
        case IntrinsicKind.GET_GC_FREED_SIZE => Some("_CN12rt_zgc_cycle18zMccGetGCFreedSizeHv")
        case IntrinsicKind.GET_THREAD_NUMBER => Some("_CN8rt_sched29schedLiveMccGetCJThreadNumberHv")
        case IntrinsicKind.GET_BLOCKING_THREAD_NUMBER => Some("_CN8rt_sched37schedLiveMccGetBlockingCJThreadNumberHv")
        case IntrinsicKind.GET_NATIVE_THREAD_NUMBER => Some("_CN8rt_sched33schedLiveMccGetNativeThreadNumberHv")
        case _ => None
    }
}

// sync_live.cj uses i64 object addresses. The fast entries below have no
// hooks, polls, allocation or stack growth. Even wakeups go through hooks,
// so keep those conservative.
private enum SyncEffect { Leaf | Hook }
private enum SyncResult { Predicate | Status | Ignored }

// Sleep, mutex lock and the future/monitor waits are absent on purpose: they
// can park the cjthread, and must enter through ParksCallerFrame's stubs.
private func LiveSyncEntry(kind: IntrinsicKind): Option<(String, SyncResult, SyncEffect)> {
    return match (kind) {
        case IntrinsicKind.FUTURE_INIT => Some(("_CN7rt_sync18syncLiveFutureInitHm", Ignored, Leaf))
        case IntrinsicKind.FUTURE_IS_COMPLETE => Some(("_CN7rt_sync24syncLiveFutureIsCompleteHm", Predicate, Leaf))
        case IntrinsicKind.FUTURE_NOTIFYALL => Some(("_CN7rt_sync23syncLiveFutureNotifyAllHm", Ignored, Hook))
        case IntrinsicKind.MUTEX_INIT => Some(("_CN7rt_sync17syncLiveMutexInitHm", Status, Leaf))
        case IntrinsicKind.MUTEX_TRY_LOCK => Some(("_CN7rt_sync20syncLiveMutexTryLockHm", Predicate, Hook))
        case IntrinsicKind.MUTEX_CHECK_STATUS => Some(("_CN7rt_sync24syncLiveMutexCheckStatusHm", Predicate, Hook))
        case IntrinsicKind.MUTEX_UNLOCK => Some(("_CN7rt_sync19syncLiveMutexUnlockHm", Ignored, Hook))
        case IntrinsicKind.WAITQUEUE_INIT => Some(("_CN7rt_sync21syncLiveWaitQueueInitHm", Status, Hook))
        case IntrinsicKind.MONITOR_INIT => Some(("_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm", Status, Leaf))
        case IntrinsicKind.MOITIOR_NOTIFY => Some(("_CN7rt_sync21syncLiveMonitorNotifyHm", Ignored, Hook))
        case IntrinsicKind.MOITIOR_NOTIFY_ALL => Some(("_CN7rt_sync24syncLiveMonitorNotifyAllHm", Ignored, Hook))
        case IntrinsicKind.MULTICONDITION_NOTIFY => Some(("_CN7rt_sync26syncLiveMultiMonitorNotifyHmm", Ignored, Hook))
        case IntrinsicKind.MULTICONDITION_NOTIFY_ALL =>
            Some(("_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm", Ignored, Hook))
        case _ => None
    }
}

// CJ_MRT_Sleep, CJ_MCC_MutexLock and the CJ_MCC_*Wait entries are callee-saved
// stubs. While the cjthread is parked, the GC walks its stack from a native
// frame, which has no register map. The stub's frame publishes the caller's
// callee-saved registers, and a statepoint may name them: a stack pointer such
// as sret stays in rbx across the call. Calling the syncLive* body directly
// removes that frame ("register rbx is not recorded"). The stub also reloads
// the reserved TLS register after the cjthread resumes on another carrier.
private func ParksCallerFrame(kind: IntrinsicKind): Bool {
    return match (kind) {
        case IntrinsicKind.SLEEP | IntrinsicKind.CJ_MUTEX_LOCK | IntrinsicKind.FUTURE_WAIT |
            IntrinsicKind.MOITIOR_WAIT | IntrinsicKind.MULTICONDITION_WAIT => true
        case _ => false
    }
}

private let RT_SYNC_SLEEP_NANOS: String = "_CN7rt_sync14syncSleepNanosHl"

// Maps a CJ_MCC_* metadata query to the rt_obj or rt_loader function with the same parameters and
// result. These functions only read metadata: they do not allocate, throw or poll for safepoints.
private let DIRECT_METADATA_QUERIES: HashMap<String, String> = HashMap<String, String>([
    ("CJ_MCC_GetObjClass", "_CN6rt_obj16rtObjGetObjClassHPu"),
    ("CJ_MCC_GetTypeForAny", "_CN6rt_obj18rtObjGetTypeForAnyHPu"),
    ("CJ_MCC_GetTypeName", "_CN6rt_obj16rtObjGetTypeNameHPu"),
    ("CJ_MCC_IsInterface", "_CN6rt_obj16rtObjIsInterfaceHPu"),
    ("CJ_MCC_IsClass", "_CN6rt_obj12rtObjIsClassHPu"),
    ("CJ_MCC_IsStruct", "_CN6rt_obj13rtObjIsStructHPu"),
    ("CJ_MCC_IsPrimitive", "_CN6rt_obj16rtObjIsPrimitiveHPu"),
    ("CJ_MCC_IsGeneric", "_CN6rt_obj14rtObjIsGenericHPu"),
    ("CJ_MCC_IsEnum", "_CN6rt_obj11rtObjIsEnumHPu"),
    ("CJ_MCC_IsFunction", "_CN6rt_obj15rtObjIsFunctionHPu"),
    ("CJ_MCC_IsTuple", "_CN6rt_obj12rtObjIsTupleHPu"),
    ("CJ_MCC_IsReflectUnsupportedType", "_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu"),
    ("CJ_MCC_GetTypeArgs", "_CN6rt_obj16rtObjGetTypeArgsHPu"),
    ("CJ_MCC_GetSuperTypeInfo", "_CN6rt_obj21rtObjGetSuperTypeInfoHPu"),
    ("CJ_MCC_IsWrapperClassForAutoEnv", "_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu"),
    ("CJ_MCC_GetNumOfFunctionSignatureTypes", "_CN6rt_obj35rtObjGetNumOfFunctionSignatureTypesHPu"),
    ("CJ_MCC_GetFunctionSignatureTypes", "_CN6rt_obj30rtObjGetFunctionSignatureTypesHPu"),
    ("CJ_MCC_GetTypeInfoModifier", "_CN9rt_loader25loaderGetTypeInfoModifierHPu"),
    ("CJ_MCC_IsBox", "_CN9rt_loader11loaderIsBoxHPu"),
    ("CJ_MCC_GetQualifiedNameLength", "_CN9rt_loader28loaderGetQualifiedNameLengthHPu"),
    ("CJ_MCC_GetQualifiedName", "_CN9rt_loader22loaderGetQualifiedNameHPuPh"),
    ("CJ_MCC_GetNumOfInstanceMethodInfos", "_CN9rt_loader33loaderGetNumOfInstanceMethodInfosHPu"),
    ("CJ_MCC_GetInstanceMethodInfo", "_CN9rt_loader27loaderGetInstanceMethodInfoHPuj"),
    ("CJ_MCC_GetNumOfStaticMethodInfos", "_CN9rt_loader31loaderGetNumOfStaticMethodInfosHPu"),
    ("CJ_MCC_GetStaticMethodInfo", "_CN9rt_loader25loaderGetStaticMethodInfoHPuj"),
    ("CJ_MCC_GetMethodName", "_CN9rt_loader19loaderGetMethodNameHPu"),
    ("CJ_MCC_GetMethodModifier", "_CN9rt_loader23loaderGetMethodModifierHPu"),
    ("CJ_MCC_MethodEntryPointIsNull", "_CN9rt_loader28loaderMethodEntryPointIsNullHPu"),
    ("CJ_MCC_GetNumOfActualParameters", "_CN9rt_loader30loaderGetNumOfActualParametersHPu"),
    ("CJ_MCC_GetNumOfGenericParameters", "_CN9rt_loader31loaderGetNumOfGenericParametersHPu"),
    ("CJ_MCC_GetGenericParameterInfo", "_CN9rt_loader29loaderGetGenericParameterInfoHPuj"),
    ("CJ_MCC_GetNumOfInstanceFieldInfos", "_CN9rt_loader32loaderGetNumOfInstanceFieldInfosHPu"),
    ("CJ_MCC_GetInstanceFieldInfo", "_CN9rt_loader26loaderGetInstanceFieldInfoHPuj"),
    ("CJ_MCC_GetNumOfStaticFieldInfos", "_CN9rt_loader30loaderGetNumOfStaticFieldInfosHPu"),
    ("CJ_MCC_GetStaticFieldInfo", "_CN9rt_loader24loaderGetStaticFieldInfoHPuj"),
    ("CJ_MCC_GetInstanceFieldModifier", "_CN9rt_loader30loaderGetInstanceFieldModifierHPu"),
    ("CJ_MCC_GetInstanceFieldName", "_CN9rt_loader26loaderGetInstanceFieldNameHPuPu"),
    ("CJ_MCC_GetInstanceFieldType", "_CN9rt_loader26loaderGetInstanceFieldTypeHPuPu"),
    ("CJ_MCC_GetStaticFieldModifier", "_CN9rt_loader28loaderGetStaticFieldModifierHPu"),
    ("CJ_MCC_GetStaticFieldName", "_CN9rt_loader24loaderGetStaticFieldNameHPu"),
    ("CJ_MCC_GetStaticFieldType", "_CN9rt_loader24loaderGetStaticFieldTypeHPu"),
    ("CJ_MCC_GetParameterName", "_CN9rt_loader22loaderGetParameterNameHPu"),
    ("CJ_MCC_GetParameterIndex", "_CN9rt_loader23loaderGetParameterIndexHPu"),
    ("CJ_MCC_GetParameterType", "_CN9rt_loader22loaderGetParameterTypeHPu"),
    ("CJ_MCC_GetNumOfEnumConstructorInfos", "_CN9rt_loader34loaderGetNumOfEnumConstructorInfosHPu"),
    ("CJ_MCC_GetEnumConstructorInfo", "_CN9rt_loader28loaderGetEnumConstructorInfoHPuj"),
    ("CJ_MCC_GetEnumConstructorName", "_CN9rt_loader28loaderGetEnumConstructorNameHPu")
])

// Returns None for runtime functions that have no direct replacement.
internal func DirectMetadataQuery(legacyName: String): Option<String> {
    return DIRECT_METADATA_QUERIES.get(legacyName)
}

// rt_obj functions of type (Int8) -> Bool. The runtime query is true when any of them is true.
// 32-bit targets use these with a kind loaded by generated code, because rt_obj and rt_loader
// read TypeInfo at its 64-bit field offsets.
internal func CangjieRuntimeTypeKindPredicates(kind: IntrinsicKind): Array<String> {
    return match (kind) {
        case IntrinsicKind.IS_INTERFACE => ["_CN6rt_obj19typeKindIsInterfaceHa"]
        case IntrinsicKind.IS_CLASS => ["_CN6rt_obj15typeKindIsClassHa"]
        case IntrinsicKind.IS_PRIMITIVE => ["_CN6rt_obj23typeKindIsPrimitiveTypeHa"]
        case IntrinsicKind.IS_STRUCT => ["_CN6rt_obj16typeKindIsStructHa"]
        case IntrinsicKind.IS_GENERIC => ["_CN6rt_obj17typeKindIsGenericHa"]
        case IntrinsicKind.IS_TUPLE => ["_CN6rt_obj15typeKindIsTupleHa"]
        // CJ_MCC_IsEnum also accepts the temporary enum kind.
        case IntrinsicKind.IS_ENUM => ["_CN6rt_obj14typeKindIsEnumHa", "_CN6rt_obj18typeKindIsTempEnumHa"]
        case IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE => ["_CN6rt_obj32typeKindIsReflectUnsupportedTypeHa"]
        case _ => []
    }
}

extend IRBuilder2 {
    // Returns the function to call instead of legacyName, or None when the call keeps legacyName.
    internal func DirectRuntimeSymbol(legacyName: String): Option<String> {
        if (!HasDirectRuntimeABI(GetCGContext().GetCompileOptions())) {
            return None
        }
        if (legacyName == "CJ_MCC_ReferenceNanoTime" && HasLiveRuntimeABI(GetCGContext().GetCompileOptions())) {
            // Both read CLOCK_MONOTONIC in nanoseconds. The scheduler uses a stack timespec.
            return Some("_CN8rt_sched19schedMonotonicNanosHv")
        }
        if (legacyName == "CJ_MCC_ReferenceRuntimeRunning" && HasExtendedRuntimeABI(GetCGContext().GetCompileOptions())) {
            return Some("_CN12rt_zgc_cycle27zMccReferenceRuntimeRunningHv")
        }
        return DirectMetadataQuery(legacyName)
    }

    // Returns None when CallIntrinsicFunction handles the intrinsic.
    internal func TryCallCangjieRuntime(kind: IntrinsicKind, parameters: ArrayList<CGValue>): Option<LLVMValueRef> {
        let options = GetCGContext().GetCompileOptions()
        if (!options.IsCangjieRuntimeABI()) { return None }
        if (HasExtendedRuntimeABI(options)) {
            if (kind == IntrinsicKind.IS_SUBTYPE && parameters.size == 2) {
                // Use the same leaf lowering and exact-match fast path as an "is" expression.
                return Some(CallIntrinsicIsSubtype(RawValuesOfCGValues(parameters)))
            }
            if (kind == IntrinsicKind.SET_THREAD_OBJECT && parameters.size == 1) {
                return Some(CallLiveSync("_CN8rt_sched36schedLiveMccSetCurrentCJThreadObjectHm", Ignored, Leaf, parameters))
            }
            if (parameters.isEmpty()) {
                if (kind == IntrinsicKind.IS_THREAD_OBJECT_INITED) {
                    return Some(CallLiveSync("_CN7rt_sync28syncLiveIsThreadObjectInitedHv", Predicate, Leaf, parameters))
                }
                if (let Some(symbol) <- RuntimeCounter(kind)) {
                    let args = ArrayList<LLVMValueRef>()
                    let ty = MakeFunctionTypeFromArgs(unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }, args)
                    return Some(CreateCallOrInvoke(GetOrCreateCangjieRuntimeFunction(symbol, ty, false, isLeaf: true), args))
                }
            }
        }
        if (HasLiveRuntimeABI(options)) {
            if (ParksCallerFrame(kind)) { return None }
            if (let Some((name, result, effect)) <- LiveSyncEntry(kind)) {
                return Some(CallLiveSync(name, result, effect, parameters))
            }
        }
        if (parameters.size != 1) { return None }
        let argument = parameters[0].GetRawValue()
        if (kind == IntrinsicKind.SLEEP) {
            return Some(CallCangjieSleep(argument))
        }
        // CallIntrinsicFunction selects the direct metadata query.
        if (HasDirectRuntimeABI(options)) { return None }
        let predicates = CangjieRuntimeTypeKindPredicates(kind)
        if (predicates.isEmpty() ||
            unsafe { LLVMGetTypeKind(LLVMTypeOf(argument)) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
            return None
        }
        return Some(CallTypeKindPredicates(predicates, GetTypeKindFromTypeInfo(argument)))
    }

    private func CallLiveSync(name: String, result: SyncResult, effect: SyncEffect,
        parameters: ArrayList<CGValue>): LLVMValueRef {
        let ctx = GetLLVMContext().raw
        let i64 = unsafe { LLVMInt64TypeInContext(ctx) }
        let retTy = match (result) {
            case Predicate => unsafe { LLVMInt1TypeInContext(ctx) }
            case Status => unsafe { LLVMInt32TypeInContext(ctx) }
            case Ignored => i64
        }
        let args = ArrayList<LLVMValueRef>()
        for (parameter in parameters) {
            let value = parameter.GetRawValue()
            args.add(if (unsafe { LLVMGetTypeKind(LLVMTypeOf(value)) } == BUILDER_LLVM_POINTER_TYPE_KIND) {
                RuntimeAddress(value, i64)
            } else {
                value // Int64 timeout or sleep duration
            })
        }
        let leaf = match (effect) { case Leaf => true; case _ => false }
        let callee = GetOrCreateCangjieRuntimeFunction(name, MakeFunctionTypeFromArgs(retTy, args), false, isLeaf: leaf)
        let call = CreateCallOrInvoke(callee, args)
        return match (result) {
            case Predicate => call
            // The intrinsic returns true on initialization failure.
            case Status => CreateICmp(LLVMIntPredicate.NE, call, GetInt32(0))
            // C-compatible live entries return UInt64 zero, never Unit sret.
            case Ignored => unsafe { LLVMConstNull(ArenaCGType.GetUnitType(GetLLVMContext())) }
        }
    }

    // A naked ptrtoint can be hoisted or shared across a moving collection
    // before statepoint rewriting. A tied, side-effecting register identity
    // consumes the managed operand at this exact use and emits no instruction.
    internal func RuntimeAddress(value: LLVMValueRef, ty: LLVMTypeRef): LLVMValueRef {
        return RuntimeRegister(value, ty, "=r,0")
    }

    private func RuntimeRegister(value: LLVMValueRef, ty: LLVMTypeRef, constraints: String,
        instruction!: String = ""): LLVMValueRef {
        let args = ArrayList<LLVMValueRef>([value])
        let fnTy = MakeFunctionTypeFromArgs(ty, args)
        var identity = LLVMNullValue()
        try (con = unsafe { LibC.mallocCString(constraints) }.asResource(),
             asmText = unsafe { LibC.mallocCString(instruction) }.asResource()) {
            identity = unsafe {
                LLVMSelfhostGetInlineAsm(fnTy, asmText.value, UIntNative(instruction.size),
                    con.value, UIntNative(constraints.size), 1, 0, 0, 0)
            }
        }
        let call = CreateCall(identity, fnTy, args)
        AddAttributeAtIndex(call, UInt32.Max, FAST_NATIVE_ATTR)
        return call
    }

    private func CallTypeKindPredicates(names: Array<String>, typeKind: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext().raw
        let boolType = unsafe { LLVMInt1TypeInContext(context) }
        let functionType = MakeFunctionType(boolType,
            ArrayList<LLVMTypeRef>([unsafe { LLVMInt8TypeInContext(context) }]))
        var result = LLVMNullValue()
        for (name in names) {
            // The rt_obj bodies only compare the kind: they make no calls and have no safepoint poll.
            let callee = GetOrCreateCangjieRuntimeFunction(name, functionType, false, isLeaf: true)
            let matched = CreateCallOrInvoke(callee, ArrayList<LLVMValueRef>([typeKind]))
            result = if (result.isNull()) { matched } else { CreateOr(result, matched) }
        }
        return result
    }

    // Portable sleep can block and must keep its statepoint.
    private func CallCangjieSleep(nanos: LLVMValueRef): LLVMValueRef {
        let context = GetLLVMContext()
        let unitType = ArenaCGType.GetUnitType(context)
        let functionType = MakeFunctionType(unsafe { LLVMVoidTypeInContext(context.raw) },
            ArrayList<LLVMTypeRef>([unsafe { LLVMPointerType(unitType, 0u32) }, unsafe { LLVMTypeOf(nanos) }]))
        let callee = GetOrCreateCangjieRuntimeFunction(RT_SYNC_SLEEP_NANOS, functionType, true, isLeaf: false)
        CreateCallOrInvoke(callee, ArrayList<LLVMValueRef>([CreateEntryAlloca(unitType), nanos]))
        return unsafe { LLVMConstNull(unitType) }
    }

    internal func GetOrCreateCangjieRuntimeFunction(name: String, functionType: LLVMTypeRef, returnsUnit: Bool,
        isLeaf!: Bool): LLVMValueRef {
        let attributes = ArrayList<String>()
        if (isLeaf) { attributes.add(FAST_NATIVE_ATTR) }
        let callee = GetOrCreateIntrinsicFunction(name, functionType, ArenaCGType.GetUnitType(GetLLVMContext()),
            returnsUnit, attributes)
        SetCangjieGC(callee)
        return callee
    }
}
