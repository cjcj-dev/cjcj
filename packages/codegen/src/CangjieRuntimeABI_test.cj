package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, INVALID_LOCATION, IntrinsicKind}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, RuntimeABI, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private let RUNTIME_ABI_FIXTURE = "runtime_abi_codegen_test"

private let TYPE_KIND_QUERIES: Array<(IntrinsicKind, String, Array<String>)> = [
    (IntrinsicKind.IS_INTERFACE, "CJ_MCC_IsInterface", ["_CN6rt_obj19typeKindIsInterfaceHa"]),
    (IntrinsicKind.IS_CLASS, "CJ_MCC_IsClass", ["_CN6rt_obj15typeKindIsClassHa"]),
    (IntrinsicKind.IS_PRIMITIVE, "CJ_MCC_IsPrimitive", ["_CN6rt_obj23typeKindIsPrimitiveTypeHa"]),
    (IntrinsicKind.IS_STRUCT, "CJ_MCC_IsStruct", ["_CN6rt_obj16typeKindIsStructHa"]),
    (IntrinsicKind.IS_GENERIC, "CJ_MCC_IsGeneric", ["_CN6rt_obj17typeKindIsGenericHa"]),
    (IntrinsicKind.IS_TUPLE, "CJ_MCC_IsTuple", ["_CN6rt_obj15typeKindIsTupleHa"]),
    (IntrinsicKind.IS_ENUM, "CJ_MCC_IsEnum", ["_CN6rt_obj14typeKindIsEnumHa", "_CN6rt_obj18typeKindIsTempEnumHa"]),
    (IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE, "CJ_MCC_IsReflectUnsupportedType",
        ["_CN6rt_obj32typeKindIsReflectUnsupportedTypeHa"])
]

// Emits one caller per runtime query, plus callers for sleep, a mutex operation and a foreign function.
private func EmitRuntimeCallers(abi: Option<RuntimeABI>, arch!: ArchType = ArchType.X86_64,
    os!: OSType = OSType.LINUX): String {
    let b = CGFixture(RUNTIME_ABI_FIXTURE)
    let boolTy = b.GetBoolTy()
    let unit = b.GetUnitTy()
    let i64 = b.GetInt64Ty()
    let typeInfoTy = b.GetCPointerTy(unit)
    let functions = ArrayList<ArenaFunction>()

    let queries = ArrayList<(String, IntrinsicKind)>(TYPE_KIND_QUERIES.map({ query => ("query_" + query[1], query[0]) }))
    queries.add(("query_function", IntrinsicKind.IS_FUNCTION))
    queries.add(("query_box", IntrinsicKind.IS_BOX))
    for ((name, kind) in queries) {
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([typeInfoTy]), boolTy), name,
            packageName: RUNTIME_ABI_FIXTURE)
        let typeInfo = fn.Param(typeInfoTy, INVALID_LOCATION)
        let entry = CGGroup(fn).Block()
        let slot = entry.Allocate(b.GetRefTy(boolTy), boolTy)
        slot.ReturnSlot()
        entry.Store(entry.Intrinsic(boolTy, kind, args: [typeInfo]), slot)
        entry.Exit()
        functions.add(fn)
    }

    let lockDef = b.CreateClassDef(RUNTIME_ABI_FIXTURE, "Lock")
    b.pkg.definitions.add(lockDef.id)
    lockDef.AddField("state", i64)
    let lockTy = b.GetClassTy(lockDef, ArrayList<ArenaTypeRef>())
    lockDef.SetType(lockTy)
    let lockRef = b.GetRefTy(lockTy)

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

@Test
public class CangjieRuntimeABITest {
    @TestCase
    public func TypeKindQueriesCallRtObjDirectlyAsLeaves(): Unit {
        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.WASM32, OSType.WASI)]) {
            let ir = EmitRuntimeCallers(RuntimeABI.CANGJIE, arch: arch, os: os)
            for ((_, legacyName, directNames) in TYPE_KIND_QUERIES) {
                let body = FunctionBody(ir, "query_" + legacyName)
                @Expect(!ir.contains("@" + legacyName + "("))
                for (name in directNames) {
                    @Expect(body.contains("call i1 @" + name + "(i8 "))
                    let declaration = DeclarationWithAttributes(ir, name)
                    @Expect(declaration.contains("gc \"cangjie\""))
                    @Expect(declaration.contains("\"gc-leaf-function\""))
                    @Expect(!declaration.contains("\"cj2c\""))
                }
            }
        }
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
        @Expect(FunctionBody(ir, "query_function").contains("@CJ_MCC_IsFunction("))
        @Expect(FunctionBody(ir, "query_box").contains("@CJ_MCC_IsBox("))
        // rt_sync takes the mutex as an integer address and polls for safepoints.
        @Expect(FunctionBody(ir, "unlock_caller").contains("@CJ_MCC_MutexUnlock("))
        // A real C function still needs its C transition.
        @Expect(FunctionBody(ir, "foreign_caller").contains("@c_work("))
        @Expect(DeclarationWithAttributes(ir, "c_work").contains("\"cj2c\""))
    }

    @TestCase
    public func LegacyIsTheDefaultAndCallsOnlyLegacyEntryPoints(): Unit {
        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.WASM32, OSType.WASI)]) {
            let ir = EmitRuntimeCallers(None, arch: arch, os: os)
            @Expect(ir == EmitRuntimeCallers(RuntimeABI.LEGACY_C, arch: arch, os: os))
            @Expect(!ir.contains("@_CN6rt_obj"))
            @Expect(!ir.contains("@_CN7rt_sync"))
            for ((_, legacyName, _) in TYPE_KIND_QUERIES) {
                @Expect(FunctionBody(ir, "query_" + legacyName).contains("call i1 @" + legacyName + "(ptr "))
            }
            @Expect(FunctionBody(ir, "sleep_caller").contains("@CJ_MRT_Sleep(i64 "))
        }
    }
}
