package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::mangle.MANGLE_FUNC_PARAM_TYPE_PREFIX
import cjcj::mangle.MANGLE_VOID_TY_SUFFIX
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
import cjcj::mangle.SPECIAL_NAME_FOR_INIT_RESET_FUNCTION
import cjcj::utils.CJC_ASSERT

private let PKG_INIT_FUNC_METADATA: String = "pkg_init_func"
let HAS_INVOKED_PKG_INIT_LITERAL: String = "has_invoked_pkg_init_literal"

// Reset generation follows declarations into other split modules. It must finish
// before any module starts finalization: that phase mutates ValueNames and can
// erase the functions/instructions being traversed by CollectDependentPackages.
func GenPackageEntryIR(cgMod: CGModule): Unit {
    EmitModuleInlineAsms(cgMod)
    if (cgMod.GetCGContext().GetCGPkgContext().GetGlobalOptions().freestanding) {
        EmitFreestandingMain(cgMod)
        return
    }
    // Mirror C++ EmitPackageIR.cpp:359: the main-module block runs for every output type,
    // including libraries. Emitting the SDK version and the package-init-reset function is
    // required for a shared/static library to be loadable by the runtime (the runtime reads
    // the SDK version at dlopen time via CheckPackageCompatibility). Only the executable
    // entry (main/cj_entry$) is output-type-specific, so its guard lives inside
    // EmitMain (mirroring C++ EmitMain's internal CompileExecutable() early-return).
    EmitCJSDKVersion(cgMod)
    EmitMain(cgMod)
    RegisterExceptionRaiser(cgMod)
    CreatePackageInitResetFunction(cgMod)
    SpecifyPackageInitFunc(cgMod)
}

internal func EmitModuleInlineAsms(cgMod: CGModule): Unit {
    let moduleAsms = cgMod.GetCGContext().GetCGPkgContext().arenaDeclarations.pkg.moduleInlineAsms
    if (moduleAsms.isEmpty()) { return }
    let llvmMod = RequirePackageModule(cgMod).raw
    for (asmText in moduleAsms) {
        try (asmCStr = unsafe { LibC.mallocCString(asmText) }.asResource()) {
            unsafe { LLVMSelfhostAppendModuleInlineAsm(llvmMod, asmCStr.value, UIntNative(asmText.size)) }
        }
    }
}

private func SpecifyPackageInitFunc(cgMod: CGModule): Unit {
    if (let Some(initFn) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        let initFuncName = GetCodeGenGlobalName(initFn)
        if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            LLVMAddNamedMetadataStringOperand(moduleHandle, PKG_INIT_FUNC_METADATA, initFuncName)
            if (cgMod.GetCGContext().GetCompileOptions().target.IsWasm()) {
                EmitWasmPackageInitSlot(cgMod, cgMod.GetOrInsertCGFunction(initFn).GetRawFunction())
            }
        }
        cgMod.GetCGContext().AddLLVMUsedVars(initFuncName)
    }
}

// CjWasmReactor calls each table entry through a C void(void) function pointer.
private func EmitWasmPackageInitSlot(cgMod: CGModule, initializer: LLVMValueRef): Unit {
    let context = cgMod.GetLLVMContext()
    let abi = ArenaCGType.GetCodeGenFunctionType(context, unsafe { LLVMVoidTypeInContext(context.raw) })
    let callback = cgMod.GetOrInsertFunction(".cj.wasm.package_init", abi)
    unsafe { LLVMSetLinkage(callback, LLVMLinkageValue(LLVMLinkage.Private)) }
    try (ir = IRBuilder2(cgMod)) {
        ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(callback, "entry"))
        let args = ArrayList<LLVMValueRef>()
        if (unsafe { LLVMCountParams(initializer) } != 0u32) {
            args.add(ir.CreateEntryAlloca(ArenaCGType.GetUnitType(context)))
        }
        let _ = ir.CreateCallOrInvoke(initializer, args)
        ir.CreateRetVoid()
    }
    let name = ".cj.wasm.package_init_slot"
    let slot = GetOrInsertCodeGenGlobal(cgMod, name, unsafe { LLVMTypeOf(callback) })
    unsafe {
        LLVMSetInitializer(slot, callback)
        LLVMSetLinkage(slot, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(slot, 1)
        LLVMSetAlignment(slot, 4u32)
    }
    SetWasmMetadataSection(slot, "globalinitfunc")
    cgMod.GetCGContext().AddLLVMUsedVars(name)
}

private func GetResetNotifyType(cgMod: CGModule): LLVMTypeRef {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    return BuildPackageFunctionType(i32, ArrayList<LLVMTypeRef>([pointer, i32, pointer, sizeTy, pointer, sizeTy]))
}

private func GetResetNotifyArguments(cgMod: CGModule, irBuilder: IRBuilder2,
    resetFunc: LLVMValueRef): (LLVMValueRef, LLVMValueRef) {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let paramType = GetOrCreateNamedStructType(cgMod.GetLLVMContext(), "struct.macro.reset.v2")
    let fields = ArrayList<LLVMTypeRef>([pointer, pointer])
    SetStructTypeBody(paramType, fields)
    let param = irBuilder.CreateBitCast(unsafe { LLVMGetParam(resetFunc, 0u32) },
        unsafe { LLVMPointerType(paramType, 0u32) })
    return (irBuilder.CreateLoad(pointer, irBuilder.CreateStructGEP(paramType, param, 0u32)),
        irBuilder.CreateLoad(pointer, irBuilder.CreateStructGEP(paramType, param, 1u32)))
}

// The wrapper is the existing CJ-to-C transition mechanism. Its parameters and
// result are native values; no managed exception crosses into the host runtime.
private func EmitResetNotification(cgMod: CGModule, irBuilder: IRBuilder2, resetFunc: LLVMValueRef,
    kind: Int64, detail!: String = ""): LLVMValueRef {
    let (notify, context) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    let nullPointer = unsafe { LLVMConstNull(pointer) }
    var detailPointer = nullPointer
    if (!detail.isEmpty()) {
        detailPointer = EmitRuntimeConfigString(RequirePackageModule(cgMod), ctx, detail,
            ".macro.reset.v2.failure", pointer)
    }
    let args = ArrayList<LLVMValueRef>([notify, context, irBuilder.GetInt32(kind), nullPointer,
        unsafe { LLVMConstInt(sizeTy, 0u64, 0) }, detailPointer,
        unsafe { LLVMConstInt(sizeTy, UInt64(detail.size), 0) }])
    return irBuilder.CreateCallOrInvoke(GetGVResetCallBack(cgMod, GetResetNotifyType(cgMod)), args)
}

private func EmitResetExportFailure(cgMod: CGModule, irBuilder: IRBuilder2, resetFunc: LLVMValueRef,
    originalRoot: LLVMValueRef, kind: Int64, detail: String): Unit {
    // A notification failure is not an acknowledgement of the original error.
    // Even when H cannot record it, rethrow the original in R for its executor's
    // existing diagnostic path. H also rejects a missing completion notification.
    let _ = EmitResetNotification(cgMod, irBuilder, resetFunc, kind, detail: detail)
    irBuilder.CallExceptionIntrinsicThrow(irBuilder.CreateLoad(ArenaCGType.GetRefType(cgMod.GetLLVMContext()), originalRoot))
}

private func CreatePackageInitResetFunction(cgMod: CGModule): Unit {
    let pkgInitFuncName = GetPackageInitFuncName(cgMod) ?? return
    let funcName = ReplaceLastMangleSpecialName(pkgInitFuncName, SPECIAL_NAME_FOR_INIT_RESET_FUNCTION)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        if (!GetNamedFunction(moduleHandle, funcName).isNull()) { return }
    }
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    // RunCJTask's result is native void*. null means notification acknowledged;
    // the still-owned context pointer reports a failed normal notification.
    let resetFunc = cgMod.GetOrInsertFunction(funcName, BuildPackageFunctionType(pointer, SingleTypeList(pointer)))
    SetLLVMValueName(resetFunc, 0u32, "param")
    AddFnAttr(resetFunc, "noinline")
    cgMod.SetExceptionIntrinsicPersonality(resetFunc)
    AddLinkageTypeMetadata(resetFunc, LLVMLinkage.External, cgMod.GetCGContext().IsCGParallelEnabled())
    SetCangjieGC(resetFunc)

    try (irBuilder = IRBuilder2(cgMod)) {
        let entry = irBuilder.CreateEntryBasicBlock(resetFunc, "entry")
        irBuilder.SetInsertPoint(entry)
        let originalRoot = irBuilder.CreateEntryAlloca(ArenaCGType.GetRefType(cgMod.GetLLVMContext()),
            name: "macro.reset.original.exception")
        let unwind = irBuilder.CreateAndInsertBasicBlock("reset.catch")
        try (scope = CodeGenUnwindBlockScope(cgMod, unwind)) {
            EmitCjStringCacheCalls(cgMod, irBuilder)
            let _ = irBuilder.CreateCallOrInvoke(CreatePackageInitFlagResetFunction(cgMod), ArrayList<LLVMValueRef>())
            if (let Some(literalInit) <- GetPackageInitSiblingFunction(cgMod, pkgInitFuncName,
                SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION)) {
                let _ = irBuilder.CreateCallOrInvoke(literalInit, ArrayList<LLVMValueRef>())
            }
            if (let Some(globalInit) <- GetNamedFunctionOpt(cgMod, pkgInitFuncName)) {
                let _ = irBuilder.CreateCallOrInvoke(globalInit, ArrayList<LLVMValueRef>())
            }
        }
        let notified = EmitResetNotification(cgMod, irBuilder, resetFunc, 0)
        let (_, context) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
        let acknowledged = irBuilder.CreateICmp(LLVMIntPredicate.EQ, notified, irBuilder.GetInt32(0))
        let _ = irBuilder.CreateRet(irBuilder.CreateSelect(acknowledged,
            unsafe { LLVMConstNull(pointer) }, context))

        irBuilder.SetInsertPoint(unwind)
        let landingPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
        irBuilder.AddLandingPadCatchAllClause(landingPad)
        let original = irBuilder.CallPostThrowExceptionIntrinsic(irBuilder.CallExceptionIntrinsicGetExceptionValue())
        let _ = irBuilder.CreateStore(original, originalRoot)
        let exportUnwind = irBuilder.CreateAndInsertBasicBlock("reset.export.catch")
        var report = LLVMNullValue()
        try (scope = CodeGenUnwindBlockScope(cgMod, exportUnwind)) {
            let (callback, callbackContext) = GetResetNotifyArguments(cgMod, irBuilder, resetFunc)
            report = irBuilder.CreateResetFailureReportCall(originalRoot, callbackContext, callback)
        }
        let reported = irBuilder.CreateAndInsertBasicBlock("reset.error.reported")
        let failed = irBuilder.CreateAndInsertBasicBlock("reset.error.not.reported")
        irBuilder.CreateCondBr(irBuilder.CreateICmp(LLVMIntPredicate.EQ, report, irBuilder.GetInt32(0)), reported, failed)
        irBuilder.SetInsertPoint(reported)
        let _ = irBuilder.CreateRet(unsafe { LLVMConstNull(pointer) })
        irBuilder.SetInsertPoint(failed)
        let unknownStatus = irBuilder.CreateAndInsertBasicBlock("reset.export.unknown.status")
        let statusSwitch = irBuilder.CreateSwitch(report, unknownStatus, 5u32)
        for (code in 1..6) {
            let block = irBuilder.CreateAndInsertBasicBlock("reset.export.status." + code.toString())
            irBuilder.AddSwitchCase(statusSwitch, irBuilder.GetInt32(-code), block)
            irBuilder.SetInsertPoint(block)
            EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, if (code == 4) { 3 } else { 4 },
                "reportResetFailureV1 status=" + (-code).toString() + "; original details unavailable")
        }
        irBuilder.SetInsertPoint(unknownStatus)
        EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, 4,
            "reportResetFailureV1 returned a status outside its declared contract; original details unavailable")
        irBuilder.SetInsertPoint(exportUnwind)
        let secondaryPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
        irBuilder.AddLandingPadCatchAllClause(secondaryPad)
        let _ = irBuilder.CallPostThrowExceptionIntrinsic(irBuilder.CallExceptionIntrinsicGetExceptionValue())
        EmitResetExportFailure(cgMod, irBuilder, resetFunc, originalRoot, 4,
            "reportResetFailureV1 threw before returning; original details unavailable")
    }
    CGFunction.AddZeroInitForStructWithRefField(cgMod, resetFunc)
}

private func CreatePackageInitFlagResetFunction(cgMod: CGModule): LLVMValueRef {
    let pkgInitFuncName = GetPackageInitFuncName(cgMod) ?? return LLVMNullValue()
    let funcName = ReplaceLastMangleSpecialName(pkgInitFuncName, SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION)
    if (let Some(existing) <- GetNamedFunctionOpt(cgMod, funcName)) {
        return existing
    }

    let llvmContext = cgMod.GetLLVMContext().raw
    let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
    let functionType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    let flagResetFunc = cgMod.GetOrInsertFunction(funcName, functionType)
    AddFnAttr(flagResetFunc, "noinline")
    cgMod.SetExceptionIntrinsicPersonality(flagResetFunc)
    AddLinkageTypeMetadata(flagResetFunc, LLVMLinkage.External, cgMod.GetCGContext().IsCGParallelEnabled())
    SetCangjieGC(flagResetFunc)

    try (irBuilder = IRBuilder2(cgMod)) {
        let entry = irBuilder.CreateEntryBasicBlock(flagResetFunc, "entry")
        unsafe { LLVMPositionBuilderAtEnd(irBuilder.GetBuilder().raw, entry) }
        CallDependentPackageGlobalResetCall(irBuilder)
        StoreFalseIfGlobalExists(cgMod, irBuilder, HAS_INVOKED_PKG_INIT_LITERAL)
        StoreFalseIfGlobalExists(cgMod, irBuilder, GV_PKG_INIT_ONCE_FLAG)
        let _ = unsafe { LLVMBuildRetVoid(irBuilder.GetBuilder().raw) }
    }
    return flagResetFunc
}

private func GetGVResetCallBack(cgMod: CGModule, callBackFuncType: LLVMTypeRef): LLVMValueRef {
    let ctx = cgMod.GetLLVMContext().raw
    let pointer = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx), 0u32) }
    let i32 = unsafe { LLVMInt32TypeInContext(ctx) }
    let sizeTy = unsafe { LLVMIntTypeInContext(ctx, cgMod.GetPointerSize() * 8u32) }
    let params = ArrayList<LLVMTypeRef>([pointer, pointer, i32, pointer, sizeTy, pointer, sizeTy])
    let wrapper = cgMod.GetOrInsertFunction("wrapper.reset.notify.v2", BuildPackageFunctionType(i32, params))
    if (unsafe { LLVMGetFirstBasicBlock(wrapper) }.isNull()) {
        try (irBuilder = IRBuilder2(cgMod)) {
            irBuilder.SetInsertPoint(irBuilder.CreateEntryBasicBlock(wrapper, "entry"))
            let args = ArrayList<LLVMValueRef>()
            for (i in 1u32..7u32) { args.add(unsafe { LLVMGetParam(wrapper, i) }) }
            let callback = irBuilder.CreateBitCast(unsafe { LLVMGetParam(wrapper, 0u32) },
                unsafe { LLVMPointerType(callBackFuncType, 0u32) })
            let _ = irBuilder.CreateRet(irBuilder.CreateCall(callback, callBackFuncType, args))
        }
    }
    unsafe { LLVMSetLinkage(wrapper, LLVMLinkageValue(LLVMLinkage.Private)) }
    AddFnAttr(wrapper, "noinline")
    AddFnAttr(wrapper, CJ2C_ATTR)
    return wrapper
}

private func CallDependentPackageGlobalResetCall(irBuilder: IRBuilder2): Unit {
    let decls = irBuilder.GetCGModule().GetCGContext().GetDeclarations()
    let pkg = decls.pkg
    let giFuncType = unsafe {
        LLVMFunctionType(LLVMVoidTypeInContext(irBuilder.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0)
    }
    let emitted = HashSet<String>()
    for ((_, depInitId) in pkg.dependentInitPackages) {
        let depInitName = decls.FunctionReference(depInitId).GetIdentifierWithoutPrefix()
        let resetName = ReplaceLastMangleSpecialName(depInitName, SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION)
        if (!emitted.add(resetName)) { continue }
        let flagResetFunc = irBuilder.GetCGModule().GetOrInsertFunction(resetName, giFuncType)
        AddFnAttr(flagResetFunc, "noinline")
        let _ = irBuilder.CreateCall(flagResetFunc, giFuncType, ArrayList<LLVMValueRef>())
    }
}

func GenerateBinarySectionInfo(cgMod: CGModule): Unit {
    if (cgMod.GetCGContext().GetCompileOptions().freestanding) { return }
    if (cgMod.GetCGContext().GetCGPkgContext().IsCGParallelEnabled()) { return }
    if (let Some(pkgInitDecl) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        let moduleHandle = RequirePackageModule(cgMod)
        let globalInitFuncName = pkgInitDecl.GetIdentifierWithoutPrefix()
        let pkgInit = GetNamedFunction(moduleHandle, globalInitFuncName)
        CJC_ASSERT(!pkgInit.isNull())
        unsafe { LLVMSelfhostMarkPackageInitFunctions(pkgInit) }
        for (name in [CJ_ENTRY_FUNC_NAME, "main", USER_MAIN_MANGLED_NAME]) {
            let fn = GetNamedFunction(moduleHandle, name)
            if (!fn.isNull() && unsafe { LLVMIsDeclaration(fn) } == 0 &&
                unsafe { LLVMSelfhostGlobalObjectHasEmptySection(fn) } != 0) {
                AddFnAttr(fn, "cjinit")
            }
        }
    }
}

private func StoreFalseIfGlobalExists(cgMod: CGModule, irBuilder: IRBuilder2, globalName: String): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let global = GetPackageGlobal(moduleHandle, globalName)
        if (!global.isNull()) {
            let _ = irBuilder.CreateStore(irBuilder.GetFalse(), global)
        }
    }
}

private func GetPackageInitSiblingFunction(cgMod: CGModule, pkgInitFuncName: String,
    specialName: String): Option<LLVMValueRef> {
    return GetNamedFunctionOpt(cgMod, ReplaceLastMangleSpecialName(pkgInitFuncName, specialName))
}

private func ReplaceLastMangleSpecialName(pkgInitFuncName: String, specialName: String): String {
    let sourceSuffix = SPECIAL_NAME_FOR_INIT_FUNCTION + MANGLE_FUNC_PARAM_TYPE_PREFIX + MANGLE_VOID_TY_SUFFIX
    let targetSuffix = specialName + MANGLE_FUNC_PARAM_TYPE_PREFIX + MANGLE_VOID_TY_SUFFIX
    CJC_ASSERT(pkgInitFuncName.endsWith(sourceSuffix))
    return pkgInitFuncName[0..(pkgInitFuncName.size - sourceSuffix.size)] + targetSuffix
}

private func GetPackageInitFuncName(cgMod: CGModule): Option<String> {
    if (let Some(initFn) <- cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc()) {
        return Some(GetCodeGenGlobalName(initFn))
    }
    return None
}

private func GetNamedFunctionOpt(cgMod: CGModule, name: String): Option<LLVMValueRef> {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        let function = GetNamedFunction(moduleHandle, name)
        if (!function.isNull()) {
            return Some(function)
        }
    }
    return None
}

func GetNamedFunction(moduleHandle: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
    }
    return result
}

func GetPackageGlobal(moduleHandle: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
    }
    return result
}

private func SingleTypeList(ty: LLVMTypeRef): ArrayList<LLVMTypeRef> {
    let out = ArrayList<LLVMTypeRef>()
    out.add(ty)
    return out
}

internal func SetLLVMValueName(parent: LLVMValueRef, paramIndex: UInt32, name: String): Unit {
    let value = unsafe { LLVMGetParam(parent, paramIndex) }
    if (value.isNull()) {
        return
    }
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe { LLVMSetValueName2(value, nameCString.value, UIntNative(name.size)) }
    }
}

func BuildPackageFunctionType(returnType: LLVMTypeRef, paramTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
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
