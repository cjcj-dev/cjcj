package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, INVALID_LOCATION, IntrinsicKind}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OptimizationLevel, OSType, RuntimeABI, TripleInfo}
import std.collection.ArrayList
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private let RUNTIME_ABI_FIXTURE = "runtime_abi_codegen_test"

// Each row is (intrinsic, legacy function, direct function, parameters, result).
// P is a native pointer, R an object reference, I an Int32-sized index, B a Bool, U a UInt32 and V Unit.
private let METADATA_QUERIES: Array<(IntrinsicKind, String, String, String, String)> = [
    (IntrinsicKind.GET_OBJ_CLASS, "CJ_MCC_GetObjClass", "_CN6rt_obj16rtObjGetObjClassHPu", "R", "P"),
    (IntrinsicKind.GET_TYPE_FOR_ANY, "CJ_MCC_GetTypeForAny", "_CN6rt_obj18rtObjGetTypeForAnyHPu", "R", "P"),
    (IntrinsicKind.GET_TYPE_NAME, "CJ_MCC_GetTypeName", "_CN6rt_obj16rtObjGetTypeNameHPu", "P", "P"),
    (IntrinsicKind.IS_INTERFACE, "CJ_MCC_IsInterface", "_CN6rt_obj16rtObjIsInterfaceHPu", "P", "B"),
    (IntrinsicKind.IS_CLASS, "CJ_MCC_IsClass", "_CN6rt_obj12rtObjIsClassHPu", "P", "B"),
    (IntrinsicKind.IS_STRUCT, "CJ_MCC_IsStruct", "_CN6rt_obj13rtObjIsStructHPu", "P", "B"),
    (IntrinsicKind.IS_PRIMITIVE, "CJ_MCC_IsPrimitive", "_CN6rt_obj16rtObjIsPrimitiveHPu", "P", "B"),
    (IntrinsicKind.IS_GENERIC, "CJ_MCC_IsGeneric", "_CN6rt_obj14rtObjIsGenericHPu", "P", "B"),
    (IntrinsicKind.IS_ENUM, "CJ_MCC_IsEnum", "_CN6rt_obj11rtObjIsEnumHPu", "P", "B"),
    (IntrinsicKind.IS_FUNCTION, "CJ_MCC_IsFunction", "_CN6rt_obj15rtObjIsFunctionHPu", "P", "B"),
    (IntrinsicKind.IS_TUPLE, "CJ_MCC_IsTuple", "_CN6rt_obj12rtObjIsTupleHPu", "P", "B"),
    (IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE, "CJ_MCC_IsReflectUnsupportedType",
        "_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu", "P", "B"),
    (IntrinsicKind.GET_TYPE_ARGS, "CJ_MCC_GetTypeArgs", "_CN6rt_obj16rtObjGetTypeArgsHPu", "P", "P"),
    (IntrinsicKind.GET_SUPER_TYPE_INFO, "CJ_MCC_GetSuperTypeInfo", "_CN6rt_obj21rtObjGetSuperTypeInfoHPu", "P", "P"),
    (IntrinsicKind.GET_NUM_OF_FUNCTION_SIGNATURETYPES, "CJ_MCC_GetNumOfFunctionSignatureTypes",
        "_CN6rt_obj35rtObjGetNumOfFunctionSignatureTypesHPu", "P", "U"),
    (IntrinsicKind.GET_FUNCTION_SIGNATURE_TYPES, "CJ_MCC_GetFunctionSignatureTypes",
        "_CN6rt_obj30rtObjGetFunctionSignatureTypesHPu", "P", "P"),
    (IntrinsicKind.GET_TYPE_INFO_MODIFIER, "CJ_MCC_GetTypeInfoModifier",
        "_CN9rt_loader25loaderGetTypeInfoModifierHPu", "P", "U"),
    (IntrinsicKind.IS_BOX, "CJ_MCC_IsBox", "_CN9rt_loader11loaderIsBoxHPu", "P", "B"),
    (IntrinsicKind.GET_TYPE_QUALIFIED_NAME_LENGTH, "CJ_MCC_GetQualifiedNameLength",
        "_CN9rt_loader28loaderGetQualifiedNameLengthHPu", "P", "U"),
    (IntrinsicKind.GET_TYPE_QUALIFIED_NAME, "CJ_MCC_GetQualifiedName",
        "_CN9rt_loader22loaderGetQualifiedNameHPuPh", "PP", "V"),
    (IntrinsicKind.GET_NUM_OF_INSTANCE_METHOD_INFOS, "CJ_MCC_GetNumOfInstanceMethodInfos",
        "_CN9rt_loader33loaderGetNumOfInstanceMethodInfosHPu", "P", "U"),
    (IntrinsicKind.GET_INSTANCE_METHOD_INFO, "CJ_MCC_GetInstanceMethodInfo",
        "_CN9rt_loader27loaderGetInstanceMethodInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_NUM_OF_STATIC_METHOD_INFOS, "CJ_MCC_GetNumOfStaticMethodInfos",
        "_CN9rt_loader31loaderGetNumOfStaticMethodInfosHPu", "P", "U"),
    (IntrinsicKind.GET_STATIC_METHOD_INFO, "CJ_MCC_GetStaticMethodInfo",
        "_CN9rt_loader25loaderGetStaticMethodInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_METHOD_NAME, "CJ_MCC_GetMethodName", "_CN9rt_loader19loaderGetMethodNameHPu", "P", "P"),
    (IntrinsicKind.GET_METHOD_MODIFIER, "CJ_MCC_GetMethodModifier",
        "_CN9rt_loader23loaderGetMethodModifierHPu", "P", "U"),
    (IntrinsicKind.METHOD_ENTRYPOINT_IS_NULL, "CJ_MCC_MethodEntryPointIsNull",
        "_CN9rt_loader28loaderMethodEntryPointIsNullHPu", "P", "B"),
    (IntrinsicKind.GET_NUM_OF_ACTUAL_PARAMETERS, "CJ_MCC_GetNumOfActualParameters",
        "_CN9rt_loader30loaderGetNumOfActualParametersHPu", "P", "U"),
    (IntrinsicKind.GET_NUM_OF_GENERIC_PARAMETERS, "CJ_MCC_GetNumOfGenericParameters",
        "_CN9rt_loader31loaderGetNumOfGenericParametersHPu", "P", "U"),
    (IntrinsicKind.GET_GENERIC_PARAMETER_INFO, "CJ_MCC_GetGenericParameterInfo",
        "_CN9rt_loader29loaderGetGenericParameterInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_NUM_OF_INSTANCE_FIELD_INFOS, "CJ_MCC_GetNumOfInstanceFieldInfos",
        "_CN9rt_loader32loaderGetNumOfInstanceFieldInfosHPu", "P", "U"),
    (IntrinsicKind.GET_INSTANCE_FIELD_INFO, "CJ_MCC_GetInstanceFieldInfo",
        "_CN9rt_loader26loaderGetInstanceFieldInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_NUM_OF_STATIC_FIELD_INFOS, "CJ_MCC_GetNumOfStaticFieldInfos",
        "_CN9rt_loader30loaderGetNumOfStaticFieldInfosHPu", "P", "U"),
    (IntrinsicKind.GET_STATIC_FIELD_INFO, "CJ_MCC_GetStaticFieldInfo",
        "_CN9rt_loader24loaderGetStaticFieldInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_INSTANCE_FIELD_MODIFIER, "CJ_MCC_GetInstanceFieldModifier",
        "_CN9rt_loader30loaderGetInstanceFieldModifierHPu", "P", "U"),
    (IntrinsicKind.GET_INSTANCE_FIELD_NAME, "CJ_MCC_GetInstanceFieldName",
        "_CN9rt_loader26loaderGetInstanceFieldNameHPuPu", "PP", "P"),
    (IntrinsicKind.GET_INSTANCE_FIELD_TYPE, "CJ_MCC_GetInstanceFieldType",
        "_CN9rt_loader26loaderGetInstanceFieldTypeHPuPu", "PP", "P"),
    (IntrinsicKind.GET_STATIC_FIELD_MODIFIER, "CJ_MCC_GetStaticFieldModifier",
        "_CN9rt_loader28loaderGetStaticFieldModifierHPu", "P", "U"),
    (IntrinsicKind.GET_STATIC_FIELD_NAME, "CJ_MCC_GetStaticFieldName",
        "_CN9rt_loader24loaderGetStaticFieldNameHPu", "P", "P"),
    (IntrinsicKind.GET_STATIC_FIELD_TYPE, "CJ_MCC_GetStaticFieldType",
        "_CN9rt_loader24loaderGetStaticFieldTypeHPu", "P", "P"),
    (IntrinsicKind.GET_PARAMETER_NAME, "CJ_MCC_GetParameterName", "_CN9rt_loader22loaderGetParameterNameHPu", "P", "P"),
    (IntrinsicKind.GET_PARAMETER_INDEX, "CJ_MCC_GetParameterIndex",
        "_CN9rt_loader23loaderGetParameterIndexHPu", "P", "U"),
    (IntrinsicKind.GET_PARAMETER_TYPE, "CJ_MCC_GetParameterType", "_CN9rt_loader22loaderGetParameterTypeHPu", "P", "P"),
    (IntrinsicKind.GET_NUM_OF_ENUM_CONSTRUCTOR_INFOS, "CJ_MCC_GetNumOfEnumConstructorInfos",
        "_CN9rt_loader34loaderGetNumOfEnumConstructorInfosHPu", "P", "U"),
    (IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO, "CJ_MCC_GetEnumConstructorInfo",
        "_CN9rt_loader28loaderGetEnumConstructorInfoHPuj", "PI", "P"),
    (IntrinsicKind.GET_ENUM_CONSTRUCTOR_NAME, "CJ_MCC_GetEnumConstructorName",
        "_CN9rt_loader28loaderGetEnumConstructorNameHPu", "P", "P")
]

// The predicates that a 32-bit target calls with the kind it loaded from the TypeInfo.
private let TYPE_KIND_PREDICATES: Array<(String, Array<String>)> = [
    ("CJ_MCC_IsInterface", ["_CN6rt_obj19typeKindIsInterfaceHa"]),
    ("CJ_MCC_IsClass", ["_CN6rt_obj15typeKindIsClassHa"]),
    ("CJ_MCC_IsPrimitive", ["_CN6rt_obj23typeKindIsPrimitiveTypeHa"]),
    ("CJ_MCC_IsStruct", ["_CN6rt_obj16typeKindIsStructHa"]),
    ("CJ_MCC_IsGeneric", ["_CN6rt_obj17typeKindIsGenericHa"]),
    ("CJ_MCC_IsTuple", ["_CN6rt_obj15typeKindIsTupleHa"]),
    ("CJ_MCC_IsEnum", ["_CN6rt_obj14typeKindIsEnumHa", "_CN6rt_obj18typeKindIsTempEnumHa"]),
    ("CJ_MCC_IsReflectUnsupportedType", ["_CN6rt_obj32typeKindIsReflectUnsupportedTypeHa"])
]

// Intrinsic, legacy symbol, live symbol, source arguments, native result, effect.
// N is an Int64 duration. All R arguments become native i64 addresses.
private let LIVE_CALLS: Array<(IntrinsicKind, String, String, String, String, String)> = [
    (IntrinsicKind.FUTURE_INIT, "CJ_MCC_FutureInit", "_CN7rt_sync18syncLiveFutureInitHm", "R", "i64", "leaf"),
    (IntrinsicKind.FUTURE_IS_COMPLETE, "CJ_MCC_FutureIsComplete",
        "_CN7rt_sync24syncLiveFutureIsCompleteHm", "R", "i1", "leaf"),
    (IntrinsicKind.FUTURE_WAIT, "CJ_MCC_FutureWait", "_CN7rt_sync18syncLiveFutureWaitHml", "RN", "i64", "park"),
    (IntrinsicKind.FUTURE_NOTIFYALL, "CJ_MCC_FutureNotifyAll",
        "_CN7rt_sync23syncLiveFutureNotifyAllHm", "R", "i64", "hook"),
    (IntrinsicKind.MUTEX_INIT, "CJ_MCC_MutexInit", "_CN7rt_sync17syncLiveMutexInitHm", "R", "i32", "leaf"),
    (IntrinsicKind.CJ_MUTEX_LOCK, "CJ_MCC_MutexLock", "_CN7rt_sync17syncLiveMutexLockHm", "R", "i64", "park"),
    (IntrinsicKind.MUTEX_TRY_LOCK, "CJ_MCC_MutexTryLock", "_CN7rt_sync20syncLiveMutexTryLockHm", "R", "i1", "hook"),
    (IntrinsicKind.MUTEX_CHECK_STATUS, "CJ_MCC_MutexCheckStatus",
        "_CN7rt_sync24syncLiveMutexCheckStatusHm", "R", "i1", "hook"),
    (IntrinsicKind.MUTEX_UNLOCK, "CJ_MCC_MutexUnlock", "_CN7rt_sync19syncLiveMutexUnlockHm", "R", "i64", "hook"),
    (IntrinsicKind.WAITQUEUE_INIT, "CJ_MCC_WaitQueueInit", "_CN7rt_sync21syncLiveWaitQueueInitHm", "R", "i32", "hook"),
    (IntrinsicKind.MONITOR_INIT, "CJ_MCC_WaitQueueForMonitorInit",
        "_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm", "R", "i32", "leaf"),
    (IntrinsicKind.MOITIOR_WAIT, "CJ_MCC_MonitorWait", "_CN7rt_sync19syncLiveMonitorWaitHml", "RN", "i1", "park"),
    (IntrinsicKind.MOITIOR_NOTIFY, "CJ_MCC_MonitorNotify", "_CN7rt_sync21syncLiveMonitorNotifyHm", "R", "i64", "hook"),
    (IntrinsicKind.MOITIOR_NOTIFY_ALL, "CJ_MCC_MonitorNotifyAll",
        "_CN7rt_sync24syncLiveMonitorNotifyAllHm", "R", "i64", "hook"),
    (IntrinsicKind.MULTICONDITION_WAIT, "CJ_MCC_MultiConditionMonitorWait",
        "_CN7rt_sync24syncLiveMultiMonitorWaitHmml", "RRN", "i1", "park"),
    (IntrinsicKind.MULTICONDITION_NOTIFY, "CJ_MCC_MultiConditionMonitorNotify",
        "_CN7rt_sync26syncLiveMultiMonitorNotifyHmm", "RR", "i64", "hook"),
    (IntrinsicKind.MULTICONDITION_NOTIFY_ALL, "CJ_MCC_MultiConditionMonitorNotifyAll",
        "_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm", "RR", "i64", "hook"),
    (IntrinsicKind.SLEEP, "CJ_MRT_Sleep", "_CN7rt_sync13syncLiveSleepHl", "N", "i64", "park"),
    (IntrinsicKind.REFERENCE_NANO_TIME, "CJ_MCC_ReferenceNanoTime",
        "_CN8rt_sched19schedMonotonicNanosHv", "", "i64", "leaf")
]

// Original intrinsic, pre-lowering name, native entry and result type.
private let SCALAR_CALLS: Array<(IntrinsicKind, String, String, String)> = [
    (IntrinsicKind.GET_MAX_HEAP_SIZE, "llvm.cj.get.max.heap.size.i64", "_CN12rt_zgc_cycle18zMccGetMaxHeapSizeHv", "i64"),
    (IntrinsicKind.GET_ALLOCATE_HEAP_SIZE, "llvm.cj.get.allocated.heap.size.i64",
        "_CN12rt_zgc_cycle24zMccGetAllocatedHeapSizeHv", "i64"),
    (IntrinsicKind.GET_REAL_HEAP_SIZE, "llvm.cj.get.real.heap.size.i64", "_CN12rt_zgc_cycle19zMccGetRealHeapSizeHv", "i64"),
    (IntrinsicKind.GET_GC_COUNT, "llvm.cj.get.gc.count.i64", "_CN12rt_zgc_cycle14zMccGetGCCountHv", "i64"),
    (IntrinsicKind.GET_GC_TIME_US, "llvm.cj.get.gc.time.us", "_CN12rt_zgc_cycle15zMccGetGCTimeUsHv", "i64"),
    (IntrinsicKind.GET_GC_FREED_SIZE, "llvm.cj.get.gc.freed.size.i64", "_CN12rt_zgc_cycle18zMccGetGCFreedSizeHv", "i64"),
    (IntrinsicKind.GET_THREAD_NUMBER, "llvm.cj.get.thread.number.i64", "_CN8rt_sched29schedLiveMccGetCJThreadNumberHv", "i64"),
    (IntrinsicKind.GET_BLOCKING_THREAD_NUMBER, "llvm.cj.get.blocking.thread.number.i64",
        "_CN8rt_sched37schedLiveMccGetBlockingCJThreadNumberHv", "i64"),
    (IntrinsicKind.GET_NATIVE_THREAD_NUMBER, "llvm.cj.get.native.thread.number.i64",
        "_CN8rt_sched33schedLiveMccGetNativeThreadNumberHv", "i64"),
    (IntrinsicKind.IS_THREAD_OBJECT_INITED, "CJ_MCC_IsThreadObjectInited", "_CN7rt_sync28syncLiveIsThreadObjectInitedHv", "i1"),
    (IntrinsicKind.REFERENCE_RUNTIME_RUNNING, "CJ_MCC_ReferenceRuntimeRunning",
        "_CN12rt_zgc_cycle27zMccReferenceRuntimeRunningHv", "i1")
]

private func EmitRuntimeCallers(abi: Option<RuntimeABI>, arch!: ArchType = ArchType.X86_64,
    os!: OSType = OSType.LINUX, env!: EnvironmentType = EnvironmentType.NOT_AVAILABLE): String {
    let b = CGFixture(RUNTIME_ABI_FIXTURE)
    let boolTy = b.GetBoolTy()
    let unit = b.GetUnitTy()
    let i64 = b.GetInt64Ty()
    let typeInfoTy = b.GetCPointerTy(unit)
    let functions = ArrayList<ArenaFunction>()

    let lockDef = b.CreateClassDef(RUNTIME_ABI_FIXTURE, "Lock")
    b.pkg.definitions.add(lockDef.id)
    lockDef.AddField("state", i64)
    let lockTy = b.GetClassTy(lockDef, ArrayList<ArenaTypeRef>())
    lockDef.SetType(lockTy)
    let lockRef = b.GetRefTy(lockTy)

    for ((kind, legacyName, _, parameterCodes, resultCode) in METADATA_QUERIES) {
        let parameterTypes = ArrayList<ArenaTypeRef>()
        for (code in parameterCodes.runes()) {
            parameterTypes.add(match (code) {
                case r'R' => lockRef
                case r'I' => b.GetUInt32Ty()
                case _ => typeInfoTy
            })
        }
        let resultTy = match (resultCode) {
            case "B" => boolTy
            case "U" => b.GetUInt32Ty()
            case "V" => unit
            case _ => typeInfoTy
        }
        let fn = b.CreateFunction(b.GetFuncTy(parameterTypes, resultTy), "query_" + legacyName,
            packageName: RUNTIME_ABI_FIXTURE)
        let arguments = ArrayList<CGOperand>()
        for (ty in parameterTypes) { arguments.add(fn.Param(ty, INVALID_LOCATION)) }
        let entry = CGGroup(fn).Block()
        if (resultCode == "V") {
            entry.Intrinsic(unit, kind, args: arguments.toArray())
        } else {
            let slot = entry.Allocate(b.GetRefTy(resultTy), resultTy)
            slot.ReturnSlot()
            entry.Store(entry.Intrinsic(resultTy, kind, args: arguments.toArray()), slot)
        }
        entry.Exit()
        functions.add(fn)
    }

    for ((kind, source, _, result) in SCALAR_CALLS) {
        let ty = if (result == "i1") { boolTy } else { i64 }
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), ty), "scalar_" + source,
            packageName: RUNTIME_ABI_FIXTURE)
        let entry = CGGroup(fn).Block()
        let slot = entry.Allocate(b.GetRefTy(ty), ty)
        slot.ReturnSlot()
        entry.Store(entry.Intrinsic(ty, kind, args: []), slot)
        entry.Exit()
        functions.add(fn)
    }

    let setter = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([lockRef]), unit), "set_thread",
        packageName: RUNTIME_ABI_FIXTURE)
    let thread = setter.Param(lockRef, INVALID_LOCATION)
    let setEntry = CGGroup(setter).Block()
    setEntry.Intrinsic(unit, IntrinsicKind.SET_THREAD_OBJECT, args: [thread])
    setEntry.Exit()
    functions.add(setter)

    let subtype = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([typeInfoTy, typeInfoTy]), boolTy),
        "is_subtype", packageName: RUNTIME_ABI_FIXTURE)
    let ti = subtype.Param(typeInfoTy, INVALID_LOCATION)
    let target = subtype.Param(typeInfoTy, INVALID_LOCATION)
    let subEntry = CGGroup(subtype).Block()
    let subSlot = subEntry.Allocate(b.GetRefTy(boolTy), boolTy)
    subSlot.ReturnSlot()
    subEntry.Store(subEntry.Intrinsic(boolTy, IntrinsicKind.IS_SUBTYPE, args: [ti, target]), subSlot)
    subEntry.Exit()
    functions.add(subtype)

    let comparer = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([lockRef, lockRef]), boolTy), "refeq_caller",
        packageName: RUNTIME_ABI_FIXTURE)
    let left = comparer.Param(lockRef, INVALID_LOCATION)
    let right = comparer.Param(lockRef, INVALID_LOCATION)
    let refEqEntry = CGGroup(comparer).Block()
    let refEqSlot = refEqEntry.Allocate(b.GetRefTy(boolTy), boolTy)
    refEqSlot.ReturnSlot()
    refEqEntry.Store(refEqEntry.Intrinsic(boolTy, IntrinsicKind.FUNC_REFEQ, args: [left, right]), refEqSlot)
    refEqEntry.Exit()
    functions.add(comparer)

    // The reference stays live across the sleep, so the call needs a statepoint that relocates it.
    let sleeper = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([lockRef, i64]), lockRef), "sleep_caller",
        packageName: RUNTIME_ABI_FIXTURE)
    let live = sleeper.Param(lockRef, INVALID_LOCATION)
    let nanos = sleeper.Param(i64, INVALID_LOCATION)
    let sleepEntry = CGGroup(sleeper).Block()
    let sleepSlot = sleepEntry.Allocate(b.GetRefTy(lockRef), lockRef)
    sleepSlot.ReturnSlot()
    sleepEntry.Intrinsic(unit, IntrinsicKind.SLEEP, args: [nanos])
    sleepEntry.Store(live, sleepSlot)
    sleepEntry.Exit()
    functions.add(sleeper)

    for ((kind, legacy, _, codes, result, _) in LIVE_CALLS) {
        let types = ArrayList<ArenaTypeRef>()
        for (code in codes.runes()) { types.add(if (code == r'R') { lockRef } else { i64 }) }
        let clock = kind == IntrinsicKind.REFERENCE_NANO_TIME
        let returnsUnit = result == "i64" && !clock
        let ty = if (clock) { i64 } else if (returnsUnit) { unit } else { boolTy }
        let fn = b.CreateFunction(b.GetFuncTy(types, ty), "runtime_" + legacy, packageName: RUNTIME_ABI_FIXTURE)
        let args = ArrayList<CGOperand>()
        for (t in types) { args.add(fn.Param(t, INVALID_LOCATION)) }
        let entry = CGGroup(fn).Block()
        if (returnsUnit) {
            entry.Intrinsic(ty, kind, args: args.toArray())
        } else {
            let slot = entry.Allocate(b.GetRefTy(ty), ty)
            slot.ReturnSlot()
            entry.Store(entry.Intrinsic(ty, kind, args: args.toArray()), slot)
        }
        entry.Exit()
        functions.add(fn)
    }

    let foreignFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([i64]), i64, isCFunc: true), "c_work",
        packageName: RUNTIME_ABI_FIXTURE)
    foreignFn.EnableAttr(Attribute.FOREIGN)
    let foreignCaller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([i64]), i64), "foreign_caller",
        packageName: RUNTIME_ABI_FIXTURE)
    let input = foreignCaller.Param(i64, INVALID_LOCATION)
    let foreignEntry = CGGroup(foreignCaller).Block()
    let foreignSlot = foreignEntry.Allocate(b.GetRefTy(i64), i64)
    foreignSlot.ReturnSlot()
    foreignEntry.Store(foreignEntry.Apply(i64, foreignFn, args: [input]), foreignSlot)
    foreignEntry.Exit()
    functions.add(foreignCaller)

    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = arch
    options.target.os = os
    options.target.env = env
    options.optimizationLevel = OptimizationLevel.O2
    if (let Some(value) <- abi) { options.runtimeABI = value }
    let arena = FrozenPackage(b.pkg)
    let context = TestCodeGenContext(arena, options, false, DiagnosticEngine())
    let part = SubCHIRPackage(1)
    for (fn in functions) { part.AddFunction(fn) }
    let mod = CGModule(part, context)
    try {
        for (fn in functions) { EmitFunctionIR(mod, fn) }
        let llvm = mod.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(llvm)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return llvm.PrintToString()
    } finally {
        mod.Clear()
        context.Clear()
    }
}

private func FunctionBody(ir: String, name: String): String {
    return ir.split("@" + name + "(")[1].split("\n}")[0]
}

// Returns the declaration line followed by its attribute group.
private func DeclarationWithAttributes(ir: String, name: String): String {
    for (line in ir.split("\n")) {
        if (line.startsWith("declare ") && line.contains("@" + name + "(")) {
            for (word in line.split(" ")) {
                if (word.startsWith("#")) {
                    return line + "\n" + ir.split("attributes " + word + " = {")[1].split("}")[0]
                }
            }
            return line
        }
    }
    throw IllegalStateException("missing declaration of " + name)
}

private func ExpectDirectLeaf(ir: String, name: String): Unit {
    let declaration = DeclarationWithAttributes(ir, name)
    @Expect(declaration.contains("gc \"cangjie\""))
    @Expect(declaration.contains("\"gc-leaf-function\""))
    @Expect(!declaration.contains("\"cj2c\""))
}

@Test
public class CangjieRuntimeABITest {
    @TestCase
    public func MetadataQueriesCallRtObjAndRtLoaderDirectlyAsLeaves(): Unit {
        for ((arch, os) in [
            (ArchType.X86_64, OSType.LINUX),
            (ArchType.AARCH64, OSType.LINUX),
            (ArchType.X86_64, OSType.DARWIN),
            (ArchType.AARCH64, OSType.DARWIN),
            (ArchType.AARCH64, OSType.IOS),
            (ArchType.ARM64, OSType.IOS),
            (ArchType.X86_64, OSType.WINDOWS)
        ]) {
            let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE, arch: arch, os: os)
            @Expect(ir.contains("CJ.CangjieRuntimeABI"))
            for ((_, legacyName, directName, parameterCodes, resultCode) in METADATA_QUERIES) {
                @Expect(!ir.contains("@" + legacyName + "("))
                let result = match (resultCode) {
                    case "B" => "i1"
                    case "U" => "i32"
                    case "V" => "void"
                    case _ => "ptr"
                }
                // Cangjie functions return Unit through an sret parameter.
                let parameters = if (resultCode == "V") {
                    "ptr noalias writable sret(%Unit.Type) "
                } else {
                    "ptr "
                }
                @Expect(FunctionBody(ir, "query_" + legacyName).contains(
                    "call " + result + " @" + directName + "(" + parameters))
                let args = match (parameterCodes) {
                    case "PP" => "ptr, ptr"
                    case "PI" => "ptr, i32"
                    case _ => "ptr"
                }
                let signature = if (resultCode == "V") { "ptr noalias writable sret(%Unit.Type), " + args } else { args }
                @Expect(DeclarationWithAttributes(ir, directName).contains("@" + directName + "(" + signature + ")"))
                ExpectDirectLeaf(ir, directName)
            }
        }
    }

    @TestCase
    public func ScalarLeavesAndSubtypeLoweringRespectTheRuntimeExports(): Unit {
        for ((abi, os, direct) in [(RuntimeABI.CANGJIE, OSType.LINUX, true),
            (RuntimeABI.CANGJIE, OSType.DARWIN, true), (RuntimeABI.CANGJIE, OSType.WINDOWS, false),
            (RuntimeABI.LEGACY_C, OSType.LINUX, false)]) {
            let ir = EmitRuntimeCallers(abi, os: os)
            for ((_, old, symbol, ret) in SCALAR_CALLS) {
                let body = FunctionBody(ir, "scalar_" + old)
                @Expect(body.contains("call " + ret + " @" + symbol + "()") == direct)
                @Expect(body.contains("@" + old + "()") != direct)
                if (direct) { ExpectDirectLeaf(ir, symbol) }
            }
            let setter = "_CN8rt_sched36schedLiveMccSetCurrentCJThreadObjectHm"
            let body = FunctionBody(ir, "set_thread")
            @Expect(body.contains("call i64 @" + setter + "(i64 ") == direct)
            @Expect(body.contains("@CJ_MCC_SetCurrentCJThreadObject(") != direct)
            if (direct) { ExpectDirectLeaf(ir, setter) }
            @Expect(FunctionBody(ir, "is_subtype").contains("@llvm.cj.is.subtype(") == direct)
        }
    }

    @TestCase
    public func ClosureComparisonCallsRtObjDirectly(): Unit {
        let name = "_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu"
        let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE)
        @Expect(!ir.contains("@CJ_MCC_IsWrapperClassForAutoEnv("))
        @Expect(FunctionBody(ir, "refeq_caller").contains("call i1 @" + name + "(ptr "))
        ExpectDirectLeaf(ir, name)
    }

    // The rt_obj and rt_loader queries use 64-bit TypeInfo offsets, so wasm32 may only call the kind predicates.
    @TestCase
    public func Wasm32CallsOnlyKindPredicates(): Unit {
        let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE, arch: ArchType.WASM32, os: OSType.WASI)
        for ((legacyName, predicates) in TYPE_KIND_PREDICATES) {
            let body = FunctionBody(ir, "query_" + legacyName)
            @Expect(!ir.contains("@" + legacyName + "("))
            for (name in predicates) {
                @Expect(body.contains("call i1 @" + name + "(i8 "))
                ExpectDirectLeaf(ir, name)
            }
        }
        @Expect(!ir.contains("@_CN9rt_loader"))
        @Expect(!ir.contains("syncLive"))
        @Expect(!ir.contains("CJ_GGetTlsFunc"))
        let sleep = "_CN7rt_sync14syncSleepNanosHl"
        @Expect(FunctionBody(ir, "sleep_caller").contains("@" + sleep + "(ptr noalias writable sret(%Unit.Type) "))
        @Expect(!DeclarationWithAttributes(ir, sleep).contains("gc-leaf-function"))
        for ((_, _, directName, _, _) in METADATA_QUERIES) { @Expect(!ir.contains("@" + directName + "(")) }
    }

    @TestCase
    public func LiveCallsUseNativeResultsAndParkThroughStubs(): Unit {
        for ((arch, os) in [
            (ArchType.X86_64, OSType.LINUX),
            (ArchType.AARCH64, OSType.LINUX),
            (ArchType.X86_64, OSType.DARWIN),
            (ArchType.AARCH64, OSType.DARWIN),
            (ArchType.AARCH64, OSType.IOS),
            (ArchType.ARM64, OSType.IOS),
            (ArchType.X86_64, OSType.WINDOWS)
        ]) {
            let ir = EmitRuntimeCallers(None, arch: arch, os: os)
            @Expect(ir.contains("CJ.NativeRuntimeABI"))
            // The stubs reload the TLS register, so no call site does.
            @Expect(!ir.contains("CJ_GGetTlsFunc"))
            for ((_, legacy, symbol, codes, ret, effect) in LIVE_CALLS) {
                let body = FunctionBody(ir, "runtime_" + legacy)
                if (effect == "park") {
                    // Only the stub's frame records the caller's callee-saved
                    // registers for a GC that scans the parked stack.
                    @Expect(body.contains("@" + legacy + "("))
                    @Expect(!ir.contains("@" + symbol + "("))
                    continue
                }
                let decl = DeclarationWithAttributes(ir, symbol)
                let args = ["", "i64", "i64, i64", "i64, i64, i64"][codes.size]
                @Expect(decl.contains("declare " + ret + " @" + symbol + "(" + args + ")"))
                @Expect(decl.contains("gc \"cangjie\""))
                @Expect(!decl.contains("cj2c"))
                @Expect(decl.contains("gc-leaf-function") == (effect == "leaf"))
                @Expect(!ir.contains("@" + legacy + "("))
                @Expect(body.contains("call " + ret + " @" + symbol + "("))
                if (ret == "i32") { @Expect(body.contains("icmp ne i32")) }
                if (codes.contains("R")) { @Expect(body.contains("=r,0")) }
            }
            @Expect(FunctionBody(ir, "sleep_caller").contains("@CJ_MRT_Sleep(i64 "))
        }
    }

    @TestCase
    public func MobileLinuxTargetsAndIosSimulatorsRespectTheAbiOverride(): Unit {
        for ((arch, os, env) in [
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.ANDROID),
            (ArchType.AARCH64, OSType.LINUX, EnvironmentType.OHOS),
            (ArchType.X86_64, OSType.LINUX, EnvironmentType.OHOS),
            (ArchType.AARCH64, OSType.IOS, EnvironmentType.SIMULATOR),
            (ArchType.X86_64, OSType.IOS, EnvironmentType.SIMULATOR)
        ]) {
            let ir = EmitRuntimeCallers(None, arch: arch, os: os, env: env)
            @Expect(ir.contains("CJ.NativeRuntimeABI") && ir.contains("CJ.CangjieRuntimeABI"))
            @Expect(ir.contains("@_CN7rt_sync17syncLiveMutexInitHm("))
            @Expect(ir.contains("@_CN6rt_obj16rtObjGetObjClassHPu("))
            let legacy = EmitRuntimeCallers(RuntimeABI.LEGACY_C, arch: arch, os: os, env: env)
            @Expect(!legacy.contains("CJ.NativeRuntimeABI") && !legacy.contains("CJ.CangjieRuntimeABI"))
            @Expect(legacy.contains("@CJ_MCC_GetObjClass("))
        }
    }

    @TestCase
    public func ForeignCallsKeepTheirTransition(): Unit {
        let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE)
        // A real C function still needs its C transition.
        @Expect(FunctionBody(ir, "foreign_caller").contains("@c_work("))
        @Expect(DeclarationWithAttributes(ir, "c_work").contains("\"cj2c\""))
    }

    @TestCase
    public func LegacyCallsOnlyLegacyEntryPoints(): Unit {
        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.WASM32, OSType.WASI)]) {
            let ir = EmitRuntimeCallers(RuntimeABI.LEGACY_C, arch: arch, os: os)
            @Expect(!ir.contains("@_CN6rt_obj"))
            @Expect(!ir.contains("@_CN9rt_loader"))
            @Expect(!ir.contains("@_CN7rt_sync"))
            @Expect(!ir.contains("@_CN8rt_sched"))
            @Expect(!ir.contains("CJ.NativeRuntimeABI"))
            @Expect(!ir.contains("CJ.CangjieRuntimeABI"))
            @Expect(!ir.contains("CJ_GGetTlsFunc"))
            for ((_, legacy, _, _, _, _) in LIVE_CALLS) {
                @Expect(FunctionBody(ir, "runtime_" + legacy).contains("@" + legacy + "("))
            }
            for ((_, legacyName, _, _, _) in METADATA_QUERIES) {
                @Expect(FunctionBody(ir, "query_" + legacyName).contains(" @" + legacyName + "(ptr "))
            }
            @Expect(FunctionBody(ir, "refeq_caller").contains("call i1 @CJ_MCC_IsWrapperClassForAutoEnv(ptr "))
            @Expect(FunctionBody(ir, "sleep_caller").contains("@CJ_MRT_Sleep(i64 "))
        }
    }

    @TestCase
    public func DefaultIsDirectOnlyOnNative64BitTargets(): Unit {
        for ((arch, os, expected) in [
            (ArchType.X86_64, OSType.LINUX, RuntimeABI.CANGJIE),
            (ArchType.AARCH64, OSType.LINUX, RuntimeABI.CANGJIE),
            (ArchType.X86_64, OSType.DARWIN, RuntimeABI.CANGJIE),
            (ArchType.AARCH64, OSType.DARWIN, RuntimeABI.CANGJIE),
            (ArchType.AARCH64, OSType.IOS, RuntimeABI.CANGJIE),
            (ArchType.ARM64, OSType.IOS, RuntimeABI.CANGJIE),
            (ArchType.X86_64, OSType.IOS, RuntimeABI.CANGJIE),
            (ArchType.X86_64, OSType.WINDOWS, RuntimeABI.CANGJIE),
            (ArchType.WASM32, OSType.WASI, RuntimeABI.LEGACY_C)
        ]) {
            @Expect(EmitRuntimeCallers(None, arch: arch, os: os) == EmitRuntimeCallers(expected, arch: arch, os: os))
        }
    }
}

// Exercise the final call shapes emitted by CJRuntimeLowering and CJBarrierLowering.
// Include the real generic and subtype intrinsics so that their lowering order is tested.
private let LOWERED_CALLS: Array<(String, String, String, String, String)> = [
    ("GetMTable", "_CN9rt_loader15loaderGetMTableHmm",
        "ptr", "ptr, ptr", "i64, i64"),
    ("GetMTableAndOuterTI", "_CN9rt_loader25loaderGetMTableAndOuterTIHmmmm",
        "ptr", "ptr, ptr, i64, ptr", "i64, i64, i64, i64"),
    ("GetMethodOuterTI", "_CN9rt_loader22loaderGetMethodOuterTIHmmm",
        "ptr", "ptr, ptr, i64", "i64, i64, i64"),
    ("UpdateVMT", "_CN9rt_loader15loaderUpdateVMTHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("IsSubType", "_CN9rt_loader15loaderIsSubTypeHmm",
        "i1", "ptr, ptr", "i64, i64"),
    ("IsTupleTypeOf", "_CN9rt_loader19loaderIsTupleTypeOfHmmm",
        "i1", "ptr, ptr, ptr", "i64, i64, i64"),
    ("GetOrCreateTypeInfo", "_CN9rt_loader25loaderGetOrCreateTypeInfoHmjm",
        "ptr", "ptr, i32, ptr", "i64, i32, i64"),
    ("GetCurrentCJThreadObject", "_CN8rt_sched36schedLiveMccGetCurrentCJThreadObjectHv",
        "ptr addrspace(1)", "", ""),
    ("ReadRefField", "_CN12rt_zgc_cycle16zMccReadRefFieldHmm",
        "ptr addrspace(1)", "ptr, ptr", "i64, i64"),
    ("ReadWeakRef", "_CN12rt_zgc_cycle15zMccReadWeakRefHmm",
        "ptr addrspace(1)", "ptr, ptr", "i64, i64"),
    ("ReadStaticRef", "_CN12rt_zgc_cycle17zMccReadStaticRefHm",
        "ptr addrspace(1)", "ptr", "i64"),
    ("WriteRefField", "_CN12rt_zgc_cycle17zMccWriteRefFieldHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("WriteRefField_Strong", "_CN12rt_zgc_cycle23zMccWriteRefFieldStrongHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("WriteRefField_Weak", "_CN12rt_zgc_cycle21zMccWriteRefFieldWeakHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("WriteStaticRef", "_CN12rt_zgc_cycle18zMccWriteStaticRefHmm",
        "void", "ptr, ptr", "i64, i64"),
    ("LoadBarrierOnOopFieldPreloaded", "_CN12rt_zgc_cycle34zMccLoadBarrierOnOopFieldPreloadedHmm",
        "ptr addrspace(1)", "ptr, ptr", "i64, i64"),
    ("LoadBarrierOnWeakOopFieldPreloaded", "_CN12rt_zgc_cycle38zMccLoadBarrierOnWeakOopFieldPreloadedHmm",
        "ptr addrspace(1)", "ptr, ptr", "i64, i64"),
    ("StoreBarrierOnHeapField", "_CN12rt_zgc_cycle27zMccStoreBarrierOnHeapFieldHm",
        "void", "ptr", "i64"),
    ("StoreBarrierOnHeapFieldNoKeepAlive", "_CN12rt_zgc_cycle38zMccStoreBarrierOnHeapFieldNoKeepAliveHm",
        "void", "ptr", "i64"),
    ("ReadGeneric", "_CN12rt_zgc_cycle15zMccReadGenericHmmmm",
        "void", "ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32", "i64, i64, i64, i64"),
    ("WriteGeneric", "_CN12rt_zgc_cycle16zMccWriteGenericHmmmm",
        "void", "ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32", "i64, i64, i64, i64"),
    ("AssignGeneric", "_CN12rt_zgc_cycle17zMccAssignGenericHmmm",
        "void", "ptr addrspace(1), ptr addrspace(1), ptr", "i64, i64, i64"),
    ("AssignLocalGeneric", "_CN12rt_zgc_cycle22zMccAssignLocalGenericHmmm",
        "void", "ptr addrspace(1), ptr addrspace(1), ptr", "i64, i64, i64"),
    ("ReadGenericPayload", "_CN12rt_zgc_cycle22zMccReadGenericPayloadHmmm",
        "void", "ptr, ptr addrspace(1), i32", "i64, i64, i64"),
    ("WriteGenericPayload", "_CN12rt_zgc_cycle23zMccWriteGenericPayloadHmmm",
        "void", "ptr addrspace(1), ptr, i32", "i64, i64, i64"),
    ("ReadStructField", "_CN12rt_zgc_cycle19zMccReadStructFieldHmmmmm",
        "void", "ptr, ptr, ptr, i64, ptr", "i64, i64, i64, i64, i64"),
    ("WriteStructField", "_CN12rt_zgc_cycle20zMccWriteStructFieldHmmmmmm",
        "void", "ptr, ptr, i64, ptr, i64, ptr", "i64, i64, i64, i64, i64, i64"),
    ("ReadStaticStruct", "_CN12rt_zgc_cycle20zMccReadStaticStructHmmmmm",
        "void", "ptr, i64, ptr, i64, ptr", "i64, i64, i64, i64, i64"),
    ("WriteStaticStruct", "_CN12rt_zgc_cycle21zMccWriteStaticStructHmmmmm",
        "void", "ptr, i64, ptr, i64, ptr", "i64, i64, i64, i64, i64"),
    ("ArrayCopyRef", "_CN12rt_zgc_cycle16zMccArrayCopyRefHmmmmmm",
        "void", "ptr, ptr, i64, ptr, ptr, i64", "i64, i64, i64, i64, i64, i64"),
    ("ArrayCopyStruct", "_CN12rt_zgc_cycle19zMccArrayCopyStructHmmmmmm",
        "void", "ptr, ptr, i64, ptr, ptr, i64", "i64, i64, i64, i64, i64, i64"),
    ("ArrayCopyGeneric", "_CN12rt_zgc_cycle20zMccArrayCopyGenericHmmmmmm",
        "void", "ptr, ptr, i64, ptr, ptr, i64", "i64, i64, i64, i64, i64, i64"),
    ("AtomicReadReference", "_CN12rt_zgc_cycle23zMccAtomicReadReferenceHmmi",
        "ptr addrspace(1)", "ptr, ptr, i32", "i64, i64, i32"),
    ("AtomicWriteReference", "_CN12rt_zgc_cycle24zMccAtomicWriteReferenceHmmmi",
        "void", "ptr, ptr, ptr, i32", "i64, i64, i64, i32"),
    ("AtomicSwapReference", "_CN12rt_zgc_cycle23zMccAtomicSwapReferenceHmmmi",
        "ptr addrspace(1)", "ptr, ptr, ptr, i32", "i64, i64, i64, i32"),
    ("AtomicCompareAndSwapReference", "_CN12rt_zgc_cycle30zMccAtomicCompareSwapReferenceHmmmmii",
        "i1", "ptr, ptr, ptr, ptr, i32, i32", "i64, i64, i64, i64, i32, i32"),
    ("MaybeLocalWriteRef", "_CN12rt_zgc_cycle22zMccMaybeLocalWriteRefHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("DemodeWriteRef", "_CN12rt_zgc_cycle18zMccDemodeWriteRefHmmm",
        "void", "ptr, ptr, ptr", "i64, i64, i64"),
    ("MaybeLocalWriteStruct", "_CN12rt_zgc_cycle25zMccMaybeLocalWriteStructHmmmmmm",
        "void", "ptr, ptr, i64, ptr, i64, ptr", "i64, i64, i64, i64, i64, i64"),
    ("MaybeLocalWriteGeneric", "_CN12rt_zgc_cycle26zMccMaybeLocalWriteGenericHmmmj",
        "void", "ptr, ptr, ptr, i32", "i64, i64, i64, i32")
]

private func LateRuntimeIR(direct: Bool): String {
    var declarations = "target triple = \"x86_64-unknown-linux-gnu\"\n"
    var body = "define void @probe(ptr %p, ptr addrspace(1) %obj, i32 %size) gc \"cangjie\" {\n"
    for ((name, _, ret, inputs, _) in LOWERED_CALLS) {
        let source = match (name) {
            case "IsSubType" => "llvm.cj.is.subtype"
            case "GetOrCreateTypeInfo" => "llvm.cj.get.type.info"
            case "ReadGenericPayload" => "llvm.cj.gcread.generic.payload"
            case "WriteGenericPayload" => "llvm.cj.gcwrite.generic.payload"
            case "ReadGeneric" => "llvm.cj.gcread.generic"
            case "WriteGeneric" => "llvm.cj.gcwrite.generic"
            case "AssignGeneric" => "llvm.cj.assign.generic"
            case "AssignLocalGeneric" => "llvm.cj.assign.local.generic"
            case _ => "CJ_MCC_" + name
        }
        let signature = ret + " @" + source + "("
        declarations += "declare " + signature + inputs + ") \"gc-leaf-function\"\n"
        let args = ArrayList<String>()
        if (!inputs.isEmpty()) {
            for (ty in inputs.split(", ")) {
                args.add(ty + match (ty) {
                    case "ptr" => " %p"
                    case "ptr addrspace(1)" => " %obj"
                    case "i32" => " %size"
                    case _ => " 1"
                })
            }
        }
        body += "  call " + signature + String.join(args.toArray(), delimiter: ", ") + ")\n"
    }
    // Type initializers have no GC personality. Their canonical loader calls
    // still use the module ABI. Keep a mismatched user declaration untouched.
    declarations += """
        define ptr @initializer(ptr %tt, ptr %args) {
          %ti = call ptr @llvm.cj.get.type.info(ptr %tt, i32 1, ptr %args)
          ret ptr %ti
        }
        declare void @CJ_MCC_CopyStructField(ptr, ptr, ptr, ptr, i64) "gc-leaf-function"
        """
    body += "  call void @CJ_MCC_CopyStructField(ptr %p, ptr %p, ptr %p, ptr %p, i64 8)\n"
    let flags = if (direct) {
        "!llvm.module.flags = !{!0}\n!0 = !{i32 1, !\"CJ.CangjieRuntimeABI\", i32 1}\n"
    } else { "" }
    let root = Directory.createTemp(".").toString()
    var output = ""
    try (ctx = LLVMContextHandle.Create(),
        buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(declarations + "\n" + body + "  ret void\n}\n" + flags).getOrThrow()) {
        let parsed = LLVMParseIRModule(ctx, buffer)
        if (!parsed.ok) { throw Exception(parsed.message) }
        try (mod = parsed.module) {
            let cfg = InProcessBackendConfig()
            cfg.passes = "cangjie-o0"
            cfg.triple = "x86_64-unknown-linux-gnu"
            cfg.verifyOut = true
            let (ok, err) = CompileModuleToObjectInProcess(mod, cfg, root + "/runtime.o")
            if (!ok) { throw Exception(err) }
            output = mod.PrintToString()
        }
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
    return output
}

@When[os == "Linux"]
@Test
class LateRuntimeABITest {
    @TestCase
    func ResidualCallsUseScalarAddressesOnlyAfterLowering(): Unit {
        let (ok, err) = InitInProcessLLVMBackend(["backend"])
        if (!ok) { throw Exception(err) }
        let direct = LateRuntimeIR(true)
        let legacy = LateRuntimeIR(false)
        for ((name, symbol, ret, _, inputs) in LOWERED_CALLS) {
            let result = if (ret == "i1") { "i1" } else { "i64" }
            let old = "@CJ_MCC_" + name + "("
            @Expect(legacy.contains(old))
            @Expect(!legacy.contains("@" + symbol + "("))
            @Expect(!direct.contains(old))
            @Expect(direct.contains("call " + result + " @" + symbol + "("))
            let decl = DeclarationWithAttributes(direct, symbol)
            @Expect(decl.contains("@" + symbol + "(" + inputs + ")"))
            @Expect(!decl.contains("sret"))
            ExpectDirectLeaf(direct, symbol)
        }
        @Expect(direct.contains("call void @CJ_MCC_CopyStructField("))
        @Expect(FunctionBody(direct, "initializer").contains("@_CN9rt_loader25loaderGetOrCreateTypeInfoHmjm("))
        @Expect(direct.contains("zext i32 %size to i64"))
        @Expect(direct.contains("ptrtoint ptr addrspace(1)"))
    }
}
