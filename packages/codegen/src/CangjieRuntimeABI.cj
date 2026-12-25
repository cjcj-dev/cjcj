package cjcj::codegen

import cjcj::chir.IntrinsicKind
import cjcj::option.ArchType
import std.collection.{ArrayList, HashMap}

// Pure-Cangjie runtime entry points used by `--runtime-abi=cangjie`.
//
// The names are the mangled definitions in cjcj-runtime packages rt_obj
// (object_header.cj), rt_loader (reflect_meta.cj) and rt_sync
// (sync_primitives.cj). Calls use the ordinary Cangjie convention without a
// cj2c transition. Sleep also avoids the CalleeSavedStub register saves in
// CJ_MRT_Sleep.
//
// These calls stay on the legacy path:
// - IS_SUBTYPE: typeInfoIsClassSubTypeFast only answers for classes.
// - Mutex, monitor, wait queue and future operations: the rt_sync functions take the object
//   address as UInt64 and contain safepoint polls. The GC cannot update an
//   integer address if it moves the object at one of those polls.
//
// rt_eh also defines ehEndCatch and ehPersonalityV0. Generated code calls
// neither CJ_MCC_EndCatch nor __ccc_personality_v0: each module defines its own
// __cj_personality_v0$, so there is no call to replace.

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
        if (!GetCGContext().GetCompileOptions().IsCangjieRuntimeABI() || !HasDirectMetadataLayout()) {
            return None
        }
        return DirectMetadataQuery(legacyName)
    }

    private func HasDirectMetadataLayout(): Bool {
        let arch = GetCGContext().GetCompileOptions().target.arch
        return arch == ArchType.X86_64 || arch == ArchType.AARCH64 || arch == ArchType.ARM64
    }

    // Returns None when CallIntrinsicFunction handles the intrinsic.
    internal func TryCallCangjieRuntime(kind: IntrinsicKind, parameters: ArrayList<CGValue>): Option<LLVMValueRef> {
        if (!GetCGContext().GetCompileOptions().IsCangjieRuntimeABI() || parameters.size != 1) {
            return None
        }
        let argument = parameters[0].GetRawValue()
        if (kind == IntrinsicKind.SLEEP) {
            return Some(CallCangjieSleep(argument))
        }
        // CallIntrinsicFunction selects the direct metadata query.
        if (HasDirectMetadataLayout()) { return None }
        let predicates = CangjieRuntimeTypeKindPredicates(kind)
        if (predicates.isEmpty() ||
            unsafe { LLVMGetTypeKind(LLVMTypeOf(argument)) } != BUILDER_LLVM_POINTER_TYPE_KIND) {
            return None
        }
        return Some(CallTypeKindPredicates(predicates, GetTypeKindFromTypeInfo(argument)))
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

    // syncSleepNanos contains safepoint polls, so this call must keep its statepoint.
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
