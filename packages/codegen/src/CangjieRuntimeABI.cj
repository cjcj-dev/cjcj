package cjcj::codegen

import cjcj::chir.IntrinsicKind
import std.collection.ArrayList

// Pure-Cangjie runtime entry points used by `--runtime-abi=cangjie`.
//
// The names are the mangled definitions in cjcj-runtime packages rt_obj
// (object_header.cj) and rt_sync (sync_primitives.cj). Calls use the ordinary
// Cangjie convention without a cj2c transition. Sleep also avoids the
// CalleeSavedStub register saves in CJ_MRT_Sleep.
//
// These intrinsics stay on the legacy path:
// - IS_FUNCTION, IS_BOX and IS_SUBTYPE: rt_obj has no function with the same result.
//   typeKindIsFunc does not check the super type, and typeInfoIsClassSubTypeFast
//   only answers for classes.
// - Mutex, monitor, wait queue and future operations: the rt_sync functions take the object
//   address as UInt64 and contain safepoint polls. The GC cannot update an
//   integer address if it moves the object at one of those polls.

private let RT_SYNC_SLEEP_NANOS: String = "_CN7rt_sync14syncSleepNanosHl"

// rt_obj functions of type (Int8) -> Bool. The runtime query is true when any of them is true.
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
    // Returns None when the intrinsic must use its legacy CJ_MCC_* entry point.
    internal func TryCallCangjieRuntime(kind: IntrinsicKind, parameters: ArrayList<CGValue>): Option<LLVMValueRef> {
        if (!GetCGContext().GetCompileOptions().IsCangjieRuntimeABI() || parameters.size != 1) {
            return None
        }
        let argument = parameters[0].GetRawValue()
        if (kind == IntrinsicKind.SLEEP) {
            return Some(CallCangjieSleep(argument))
        }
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

    private func GetOrCreateCangjieRuntimeFunction(name: String, functionType: LLVMTypeRef, returnsUnit: Bool,
        isLeaf!: Bool): LLVMValueRef {
        let attributes = ArrayList<String>()
        if (isLeaf) { attributes.add(FAST_NATIVE_ATTR) }
        let callee = GetOrCreateIntrinsicFunction(name, functionType, ArenaCGType.GetUnitType(GetLLVMContext()),
            returnsUnit, attributes)
        SetCangjieGC(callee)
        return callee
    }
}
