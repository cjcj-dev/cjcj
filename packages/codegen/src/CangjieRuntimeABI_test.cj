package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, INVALID_LOCATION, IntrinsicKind}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, RuntimeABI, TripleInfo}
import std.collection.ArrayList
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

// Emits one caller per runtime query, plus callers for a closure comparison, sleep, a mutex operation and a
// foreign function.
private func EmitRuntimeCallers(abi: Option<RuntimeABI>, arch!: ArchType = ArchType.X86_64,
    os!: OSType = OSType.LINUX): String {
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

    let unlocker = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([lockRef]), unit), "unlock_caller",
        packageName: RUNTIME_ABI_FIXTURE)
    let lock = unlocker.Param(lockRef, INVALID_LOCATION)
    let unlockEntry = CGGroup(unlocker).Block()
    unlockEntry.Intrinsic(unit, IntrinsicKind.MUTEX_UNLOCK, args: [lock])
    unlockEntry.Exit()
    functions.add(unlocker)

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
        for (arch in [ArchType.X86_64, ArchType.AARCH64]) {
            let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE, arch: arch)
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
                } else if (parameterCodes == "R") {
                    "ptr addrspace(1) "
                } else {
                    "ptr "
                }
                @Expect(FunctionBody(ir, "query_" + legacyName).contains(
                    "call " + result + " @" + directName + "(" + parameters))
                ExpectDirectLeaf(ir, directName)
            }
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
        for ((_, _, directName, _, _) in METADATA_QUERIES) { @Expect(!ir.contains("@" + directName + "(")) }
    }

    @TestCase
    public func SleepIsDirectButNotALeaf(): Unit {
        let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE)
        let name = "_CN7rt_sync14syncSleepNanosHl"
        @Expect(!ir.contains("CJ_MRT_Sleep"))
        @Expect(FunctionBody(ir, "sleep_caller").contains("call void @" + name + "(ptr noalias writable sret(%Unit.Type) "))
        let declaration = DeclarationWithAttributes(ir, name)
        @Expect(declaration.contains("gc \"cangjie\""))
        @Expect(!declaration.contains("\"gc-leaf-function\""))
        @Expect(!declaration.contains("\"cj2c\""))
    }

    @TestCase
    public func CallsWithoutAnEquivalentOrSafeSignatureStayLegacy(): Unit {
        let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE)
        // rt_sync takes the mutex as an integer address and polls for safepoints.
        @Expect(FunctionBody(ir, "unlock_caller").contains("@CJ_MCC_MutexUnlock("))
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
            for ((_, legacyName, _, _, _) in METADATA_QUERIES) {
                @Expect(FunctionBody(ir, "query_" + legacyName).contains(" @" + legacyName + "(ptr "))
            }
            @Expect(FunctionBody(ir, "refeq_caller").contains("call i1 @CJ_MCC_IsWrapperClassForAutoEnv(ptr "))
            @Expect(FunctionBody(ir, "sleep_caller").contains("@CJ_MRT_Sleep(i64 "))
        }
    }

    @TestCase
    public func DefaultIsDirectOnlyOnLinux64(): Unit {
        for ((arch, os, expected) in [
            (ArchType.X86_64, OSType.LINUX, RuntimeABI.CANGJIE),
            (ArchType.AARCH64, OSType.LINUX, RuntimeABI.CANGJIE),
            (ArchType.WASM32, OSType.WASI, RuntimeABI.LEGACY_C)
        ]) {
            @Expect(EmitRuntimeCallers(None, arch: arch, os: os) == EmitRuntimeCallers(expected, arch: arch, os: os))
        }
    }
}
