package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*
import cjcj::basic.CANGJIE_VERSION
import cjcj::option.OSType
import cjcj::utils.{CJC_ASSERT, CORE_PACKAGE_NAME}

// Mirror EmitPackageIR.cpp:48-52: the SDK global is sourced from the compiler build-version
// configuration. Version.cj is the selfhost compile-time configuration carrier for the same
// CANGJIE_VERSION value used by all compiler packages.
private let CANGJIE_SDK_VERSION: String = CANGJIE_VERSION

private let RUNTIME_CONFIG_GLOBAL_PREFIX: String = ".cjcj.runtime.config."

func EmitCJSDKVersion(cgMod: CGModule): Unit {
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        try (globalName = unsafe { LibC.mallocCString("cj.sdk.version") }.asResource(),
            versionCString = unsafe { LibC.mallocCString(CANGJIE_SDK_VERSION) }.asResource()) {
            let initializer = unsafe {
                LLVMConstStringInContext(cgMod.GetLLVMContext().raw, versionCString.value,
                    UInt32(CANGJIE_SDK_VERSION.size), 0)
            }
            let globalType = unsafe { LLVMTypeOf(initializer) }
            var versionGlobal = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, globalName.value) }
            if (versionGlobal.isNull()) {
                versionGlobal = unsafe { LLVMAddGlobal(moduleHandle.raw, globalType, globalName.value) }
            }
            unsafe {
                LLVMSetInitializer(versionGlobal, initializer)
                LLVMSetAlignment(versionGlobal, 1u32)
                LLVMSetLinkage(versionGlobal, LLVMLinkageValue(LLVMLinkage.Private))
            }
            cgMod.GetCGContext().AddLLVMUsedVars("cj.sdk.version")
        }
    }
}

func EmitRuntimeConfigString(moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    content: String, globalName: String, i8PtrType: LLVMTypeRef): LLVMValueRef {
    var initializer = LLVMNullValue()
    try (contentCString = unsafe { LibC.mallocCString(content) }.asResource()) {
        initializer = unsafe {
            LLVMConstStringInContext(llvmContext, contentCString.value, UInt32(content.size), 0)
        }
    }
    var global = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(globalName) }.asResource()) {
        global = unsafe { LLVMAddGlobal(moduleHandle.raw, LLVMTypeOf(initializer), nameCString.value) }
    }
    unsafe {
        LLVMSetInitializer(global, initializer)
        LLVMSetGlobalConstant(global, 1)
        LLVMSetLinkage(global, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetUnnamedAddress(global, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
        LLVMSetAlignment(global, 1u32)
    }
    return unsafe { LLVMConstBitCast(global, i8PtrType) }
}

private func RuntimeConfigEntryType(llvmContext: LLVMContextRef, i8PtrType: LLVMTypeRef): LLVMTypeRef {
    var entryType = LLVMNullType()
    try (fieldTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
        unsafe {
            (fieldTypes.value + 0).write(i8PtrType)
            (fieldTypes.value + 1).write(i8PtrType)
            entryType = LLVMStructTypeInContext(llvmContext, fieldTypes.value, 2u32, 0)
        }
    }
    return entryType
}

private func RuntimeConfigEntryValue(llvmContext: LLVMContextRef, name: LLVMValueRef,
    value: LLVMValueRef): LLVMValueRef {
    var entry = LLVMNullValue()
    try (fields = LibC.malloc<LLVMValueRef>(count: 2).asResource()) {
        unsafe {
            (fields.value + 0).write(name)
            (fields.value + 1).write(value)
            entry = LLVMConstStructInContext(llvmContext, fields.value, 2u32, 0)
        }
    }
    return entry
}

private func EmitRuntimeConfigInit(cgMod: CGModule, moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    builder: LLVMBuilderRef, voidType: LLVMTypeRef, i8PtrType: LLVMTypeRef): Unit {
    let options = cgMod.GetCGContext().GetCompileOptions()
    let orderedNames = ArrayList<String>()
    for ((name, _) in options.runtimeConfigs) { orderedNames.add(name) }
    sort(orderedNames, by: { left: String, right: String => CompareString(left, right) })

    let entryType = RuntimeConfigEntryType(llvmContext, i8PtrType)
    let entries = ArrayList<LLVMValueRef>()
    var index: Int64 = 0
    for (name in orderedNames) {
        let namePtr = EmitRuntimeConfigString(moduleHandle, llvmContext, name,
            RUNTIME_CONFIG_GLOBAL_PREFIX + "name." + index.toString(), i8PtrType)
        let valuePtr = EmitRuntimeConfigString(moduleHandle, llvmContext, options.runtimeConfigs[name],
            RUNTIME_CONFIG_GLOBAL_PREFIX + "value." + index.toString(), i8PtrType)
        entries.add(RuntimeConfigEntryValue(llvmContext, namePtr, valuePtr))
        index++
    }

    let arrayInitializer = ConstLLVMArray(entryType, entries)
    var arrayGlobal = LLVMNullValue()
    try (arrayName = unsafe { LibC.mallocCString(RUNTIME_CONFIG_GLOBAL_PREFIX + "entries") }.asResource()) {
        arrayGlobal = unsafe { LLVMAddGlobal(moduleHandle.raw, LLVMTypeOf(arrayInitializer), arrayName.value) }
    }
    unsafe {
        LLVMSetInitializer(arrayGlobal, arrayInitializer)
        LLVMSetGlobalConstant(arrayGlobal, 1)
        LLVMSetLinkage(arrayGlobal, LLVMLinkageValue(LLVMLinkage.Private))
    }

    let entryPtrType = unsafe { LLVMPointerType(entryType, 0u32) }
    let sizeType = if (options.target.Is32BitPointer()) {
        unsafe { LLVMInt32TypeInContext(llvmContext) }
    } else {
        unsafe { LLVMInt64TypeInContext(llvmContext) }
    }
    let initParamTypes = ArrayList<LLVMTypeRef>()
    initParamTypes.add(entryPtrType)
    initParamTypes.add(sizeType)
    let initType = BuildPackageFunctionType(voidType, initParamTypes)
    let initFunc = GetOrInsertLLVMFunction(moduleHandle,
        PREFIX_OF_RUNTIME_SYMS + "CjRuntimeInitWithConfigV1", initType)
    let initArgs = ArrayList<LLVMValueRef>()
    initArgs.add(unsafe { LLVMConstBitCast(arrayGlobal, entryPtrType) })
    initArgs.add(unsafe { LLVMConstInt(sizeType, UInt64(entries.size), 0) })
    BuildVoidCall(builder, initType, initFunc, initArgs)
}

func EmitFreestandingMain(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().CompileExecutable()) {
        return
    }
    let chirUserMain = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(USER_MAIN_MANGLED_NAME) ?? return
    let userMainFunc = cgMod.GetOrInsertCGFunction(chirUserMain)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        try (mainName = unsafe { LibC.mallocCString("main") }.asResource()) {
            let existing = unsafe { LLVMGetNamedFunction(moduleHandle.raw, mainName.value) }
            if (!existing.isNull()) {
                return
            }
            let llvmContext = cgMod.GetLLVMContext().raw
            let i32Type = unsafe { LLVMInt32TypeInContext(llvmContext) }
            let i8Type = unsafe { LLVMInt8TypeInContext(llvmContext) }
            let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
            let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
            var mainFunc = LLVMNullValue()
            try (paramTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                unsafe {
                    (paramTypes.value + 0).write(i32Type)
                    (paramTypes.value + 1).write(i8PtrPtrType)
                }
                let mainType = unsafe { LLVMFunctionType(i32Type, paramTypes.value, 2u32, 0) }
                mainFunc = unsafe { LLVMAddFunction(moduleHandle.raw, mainName.value, mainType) }
            }
            try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, mainFunc, blockName.value) }
                try (irBuilder = IRBuilder2(cgMod, entryBlock)) {
                    let rawUserMain = userMainFunc.GetRawFunction()
                    if (unsafe { LLVMCountParams(rawUserMain) } == 0u32) {
                        let retVal = irBuilder.CreateCallOrInvoke(rawUserMain, ArrayList<LLVMValueRef>())
                        let _ = irBuilder.CreateRet(GenerateMainRetVal(irBuilder, retVal, i32Type))
                    } else {
                        let _ = irBuilder.CreateIntrinsicCallNoInvoke(
                            "llvm.trap", ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>())
                        let _ = irBuilder.CreateUnreachable()
                    }
                }
            }
        }
    }
}

func EmitMain(cgMod: CGModule): Unit {
    if (!cgMod.GetCGContext().GetCompileOptions().CompileExecutable()) {
        return
    }
    let chirUserMain = RequireEntrySymbol(cgMod, USER_MAIN_MANGLED_NAME)
    let userMainFunc = cgMod.GetOrInsertCGFunction(chirUserMain)
    if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
        var mainFunc = LLVMNullValue()
        try (mainName = unsafe { LibC.mallocCString("main") }.asResource()) {
            mainFunc = unsafe { LLVMGetNamedFunction(moduleHandle.raw, mainName.value) }
            if (!mainFunc.isNull()) {
                return
            }
            let llvmContext = cgMod.GetLLVMContext().raw
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let i32Type = unsafe { LLVMInt32TypeInContext(llvmContext) }
            let i8Type = unsafe { LLVMInt8TypeInContext(llvmContext) }
            let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
            let i8PtrPtrType = unsafe { LLVMPointerType(i8PtrType, 0u32) }
            try (paramTypes = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                unsafe {
                    (paramTypes.value + 0).write(i32Type)
                    (paramTypes.value + 1).write(i8PtrPtrType)
                }
                let mainType = unsafe { LLVMFunctionType(voidType, paramTypes.value, 2u32, 0) }
                mainFunc = unsafe { LLVMAddFunction(moduleHandle.raw, mainName.value, mainType) }
            }
            try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
                let builder = unsafe { LLVMCreateBuilderInContext(llvmContext) }
                let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, mainFunc, blockName.value) }
                unsafe {
                    LLVMPositionBuilderAtEnd(builder, entryBlock)
                }
                let cpuGateRequirements = GetCpuGateRequirements(cgMod.GetCGContext().GetCompileOptions())
                if (cpuGateRequirements != 0u64) {
                    let i64Type = unsafe { LLVMInt64TypeInContext(llvmContext) }
                    let gateParamTypes = ArrayList<LLVMTypeRef>()
                    gateParamTypes.add(i64Type)
                    let gateType = BuildPackageFunctionType(voidType, gateParamTypes)
                    let gateFunc = GetOrInsertLLVMFunction(moduleHandle, "_CGP_cjcj_cpu_gate", gateType)
                    let gateArgs = ArrayList<LLVMValueRef>()
                    gateArgs.add(unsafe { LLVMConstInt(i64Type, cpuGateRequirements, 0) })
                    BuildVoidCall(builder, gateType, gateFunc, gateArgs)
                }
                let cjEntryFunc = CreateCJEntryFunction(cgMod, moduleHandle, llvmContext, i32Type,
                    userMainFunc.GetRawFunction())
                let voidFnType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
                let i32FnType = unsafe { LLVMFunctionType(i32Type, CPointer<LLVMTypeRef>(), 0u32, 0) }
                if (cgMod.GetCGContext().GetCompileOptions().target.os == OSType.JS) {
                    // The adapter calls _start() once. libc reads the host arguments and enters
                    // this main through the Wasm runtime's __main_argc_argv, just as it does for a WASI command.
                    let start = GetOrInsertLLVMFunction(moduleHandle, "_start", i32FnType)
                    let startBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, start, blockName.value) }
                    unsafe { LLVMPositionBuilderAtEnd(builder, startBlock) }
                    let ctors = GetOrInsertLLVMFunction(moduleHandle, "__wasm_call_ctors", voidFnType)
                    BuildVoidCall(builder, voidFnType, ctors, ArrayList<LLVMValueRef>())
                    let invokeMain = GetOrInsertLLVMFunction(moduleHandle, "__main_void", i32FnType)
                    unsafe {
                        let result = LLVMBuildCall2(builder, i32FnType, invokeMain, CPointer<LLVMValueRef>(),
                            0u32, blockName.value)
                        LLVMBuildRet(builder, result)
                        LLVMPositionBuilderAtEnd(builder, entryBlock)
                    }
                }
                if (cgMod.GetCGContext().GetCompileOptions().runtimeConfigs.isEmpty()) {
                    let runtimeInit = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "CjRuntimeInit",
                        voidFnType)
                    BuildVoidCall(builder, voidFnType, runtimeInit, ArrayList<LLVMValueRef>())
                } else {
                    EmitRuntimeConfigInit(cgMod, moduleHandle, llvmContext, builder, voidType, i8PtrType)
                }

                let setArgsParamTypes = ArrayList<LLVMTypeRef>()
                setArgsParamTypes.add(i32Type)
                setArgsParamTypes.add(i8PtrPtrType)
                let setArgsType = BuildPackageFunctionType(voidType, setArgsParamTypes)
                let setArgsFunc = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "SetCommandLineArgs",
                    setArgsType)
                let setArgsValues = ArrayList<LLVMValueRef>()
                setArgsValues.add(unsafe { LLVMGetParam(mainFunc, 0u32) })
                setArgsValues.add(unsafe { LLVMGetParam(mainFunc, 1u32) })
                BuildVoidCall(builder, setArgsType, setArgsFunc, setArgsValues)

                let startParamTypes = ArrayList<LLVMTypeRef>()
                startParamTypes.add(unsafe { LLVMPointerType(i32FnType, 0u32) })
                let runtimeStartType = BuildPackageFunctionType(voidType, startParamTypes)
                let runtimeStart = GetOrInsertLLVMFunction(moduleHandle, PREFIX_OF_RUNTIME_SYMS + "CjRuntimeStart",
                    runtimeStartType)
                let startArgs = ArrayList<LLVMValueRef>()
                startArgs.add(cjEntryFunc)
                BuildVoidCall(builder, runtimeStartType, runtimeStart, startArgs)

                unsafe {
                    LLVMBuildRetVoid(builder)
                    LLVMDisposeBuilder(builder)
                }
            }
        }
    }
}

private func CreateCJEntryFunction(cgMod: CGModule, moduleHandle: LLVMModuleHandle, llvmContext: LLVMContextRef,
    i32Type: LLVMTypeRef, userMain: LLVMValueRef): LLVMValueRef {
    let entryType = unsafe { LLVMFunctionType(i32Type, CPointer<LLVMTypeRef>(), 0u32, 0) }
    let entryFunc = GetOrInsertLLVMFunction(moduleHandle, CJ_ENTRY_FUNC_NAME, entryType)
    SetCangjieGC(entryFunc)
    cgMod.SetExceptionIntrinsicPersonality(entryFunc)
    try (blockName = unsafe { LibC.mallocCString("entry") }.asResource()) {
        let entryBlock = unsafe { LLVMAppendBasicBlockInContext(llvmContext, entryFunc, blockName.value) }
        try (irBuilder = IRBuilder2(cgMod, entryBlock)) {
            let voidType = unsafe { LLVMVoidTypeInContext(llvmContext) }
            let voidFnType = unsafe { LLVMFunctionType(voidType, CPointer<LLVMTypeRef>(), 0u32, 0) }
            let checkThreadLocal = GetOrInsertLLVMFunction(moduleHandle,
                PREFIX_OF_BACKEND_SYMS + "CheckThreadLocalDataOffset", voidFnType)
            let _ = irBuilder.CreateCallOrInvoke(checkThreadLocal, ArrayList<LLVMValueRef>())

            let unwindBlock = irBuilder.CreateAndInsertBasicBlock("unwindDest")
            try (unwindScope = CodeGenUnwindBlockScope(cgMod, unwindBlock)) {
                CreateCJEntryTryScope(cgMod, irBuilder, userMain, i32Type)
            }
            irBuilder.SetInsertPoint(unwindBlock)
            CreateUnwindBlockForTryCatchWrapper(cgMod, irBuilder, i32Type)
        }
    }
    // The synthetic entry is not a CHIR CGFunction in CGModule.Opt(). Its
    // literal loads now create managed aggregate temporaries too.
    CGFunction.AddZeroInitForStructWithRefField(cgMod, entryFunc)
    return entryFunc
}

private func CreateCJEntryTryScope(cgMod: CGModule, irBuilder: IRBuilder2, userMain: LLVMValueRef,
    i32Type: LLVMTypeRef): Unit {
    let initFn = RequirePackageInitializer(cgMod)
    let cgInit = cgMod.GetOrInsertCGFunction(initFn)
    let _ = irBuilder.CreateCallOrInvoke(cgInit.GetRawFunction(), ArrayList<LLVMValueRef>())

    let userMainArgs = ArrayList<LLVMValueRef>()
    if (unsafe { LLVMCountParams(userMain) } > 0u32) {
        let argsType = GetImplicitFunctionType(cgMod, "_CNat18getCommandLineArgsHv").GetReturnType()
        let retCGType = cgMod.GetArenaCGType(argsType)
        let commandLineArgs = irBuilder.CreateEntryAlloca(retCGType.GetLLVMType())
        let _ = irBuilder.CreateCJMemSetStructWith0(commandLineArgs)
        let commandLineArgsCallArgs = ArrayList<LLVMValueRef>()
        commandLineArgsCallArgs.add(commandLineArgs)
        let _ = irBuilder.CreateGetCommandLineArgsCall(commandLineArgsCallArgs)
        userMainArgs.add(irBuilder.CreatePointerCast(commandLineArgs,
            unsafe { LLVMTypeOf(LLVMGetParam(userMain, 0u32)) }))
    }
    let userMainRetVal = irBuilder.CreateCallOrInvoke(userMain, userMainArgs)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(GenerateMainRetVal(irBuilder, userMainRetVal, i32Type))
}

private func CreateUnwindBlockForTryCatchWrapper(cgMod: CGModule, irBuilder: IRBuilder2, i32Type: LLVMTypeRef): Unit {
    let landingPad = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
    irBuilder.AddLandingPadCatchAllClause(landingPad)
    let exceptionWrapper = irBuilder.CallExceptionIntrinsicGetExceptionValue()
    let exceptionValue = irBuilder.CallPostThrowExceptionIntrinsic(exceptionWrapper)
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>([
        "is.OOM", "judge.Error", "is.Error", "judge.Exception", "is.Exception", "judge.end", "rethrow"
    ]))
    if (blocks.size < 7) {
        let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })
        return
    }
    let isOOMBb = blocks[0]
    let judgeErrorBb = blocks[1]
    let isErrorBb = blocks[2]
    let judgeExceptionBb = blocks[3]
    let isExceptionBb = blocks[4]
    let judgeEndBb = blocks[5]
    let rethrowBb = blocks[6]

    try (unwindScope = CodeGenUnwindBlockScope(cgMod, rethrowBb)) {
        let isOOM = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat16OutOfMemoryError6<init>Hv", 0))
        irBuilder.CreateCondBr(isOOM, isOOMBb, judgeErrorBb)

        irBuilder.SetInsertPoint(isOOMBb)
        irBuilder.CreateEPrintlnCall("An exception has occurred:")
        irBuilder.CreateEPrintlnCall("    Out of memory")
        irBuilder.CreateBr(judgeEndBb)

        irBuilder.SetInsertPoint(judgeErrorBb)
        let isError = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat5Error15printStackTraceHv", 0))
        irBuilder.CreateCondBr(isError, isErrorBb, judgeExceptionBb)

        irBuilder.SetInsertPoint(isErrorBb)
        CreatePrintStackTraceCall(cgMod, irBuilder, exceptionValue)
        irBuilder.CreateBr(judgeEndBb)

        irBuilder.SetInsertPoint(judgeExceptionBb)
        let isException = irBuilder.CallClassIntrinsicInstanceOf(exceptionValue,
            GetTypeFromImplicitUsedFuncParam(cgMod, "_CNat9Exception15printStackTraceHv", 0))
        irBuilder.CreateCondBr(isException, isExceptionBb, judgeEndBb)

        irBuilder.SetInsertPoint(isExceptionBb)
        irBuilder.CreateHandleExceptionCall(exceptionValue)
        irBuilder.CreateBr(judgeEndBb)
    }

    irBuilder.SetInsertPoint(judgeEndBb)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })

    irBuilder.SetInsertPoint(rethrowBb)
    let landingPad1 = irBuilder.CreateLandingPad(ArenaCGType.GetLandingPadType(cgMod.GetLLVMContext()), 0u32)
    irBuilder.AddLandingPadCatchAllClause(landingPad1)
    let rethrowWrapper = irBuilder.CallExceptionIntrinsicGetExceptionValue()
    let _ = irBuilder.CallPostThrowExceptionIntrinsic(rethrowWrapper)
    irBuilder.CreateExecAtExitCallbacksCall()
    let _ = irBuilder.CreateRet(unsafe { LLVMConstInt(i32Type, 1u64, 0) })
}

private func CreatePrintStackTraceCall(cgMod: CGModule, irBuilder: IRBuilder2, exceptionValue: LLVMValueRef): Unit {
    let printStackTraceName = "_CNat5Error15printStackTraceHv"
    let symbol = cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(printStackTraceName) ?? return ()
    let printStackTraceFunc = (symbol as ArenaFunction) ?? return ()
    let printStackTraceType = printStackTraceFunc.GetFuncType() ?? return ()
    let exceptionTypeInfo = irBuilder.GetTypeInfoFromObject(exceptionValue)
    let parentDef = printStackTraceFunc.GetParentCustomTypeDef() ?? return
    let ownerTy = parentDef.GetType() ?? return
    let funcPtrRaw = irBuilder.CallIntrinsicGetVTableFunc(exceptionTypeInfo, irBuilder.GetInt64(1),
        irBuilder.GetInt64(2), irBuilder.CreateTypeInfo(ownerTy))
    let cgFuncType = cgMod.BuildCallSignature(printStackTraceType)
    let callee = irBuilder.CreateBitCast(funcPtrRaw,
        unsafe { LLVMPointerType(cgFuncType.LLVMType(), 0u32) })
    let paramRefTy =
        cgMod.GetCGContext().declarations.GetRefTy(printStackTraceType.GetParamType(0))
    let args = ArrayList<CGValue>()
    args.add(CGValue(exceptionValue, cgMod.GetArenaCGType(paramRefTy)))
    let _ = irBuilder.CreateCallOrInvoke(cgFuncType, callee, args)
}

func RegisterExceptionRaiser(cgMod: CGModule): Unit {
    if (cgMod.GetCGContext().GetCurrentPkgName() == CORE_PACKAGE_NAME) {
        let moduleHandle = RequirePackageModule(cgMod)
        let chirPkgInitFunc = RequirePackageInitializer(cgMod)
        let pkgInitFuncName = chirPkgInitFunc.GetIdentifierWithoutPrefix()
        let llvmPkgInitFunc = GetNamedFunction(moduleHandle, pkgInitFuncName)
        let entryBlock = unsafe { LLVMGetEntryBasicBlock(llvmPkgInitFunc) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        let registerBlock = unsafe { LLVMGetSuccessor(terminator, 1u32) }
        CJC_ASSERT(!registerBlock.isNull())
        let registerTerminator = unsafe { LLVMGetBasicBlockTerminator(registerBlock) }
        try (irBuilder = IRBuilder2(cgMod)) {
            irBuilder.SetInsertPointBefore(registerTerminator)
            let int8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
            let chirFunc = RequireEntrySymbol(cgMod, "rt$ThrowImplicitException")
            let rawFunc = cgMod.GetOrInsertCGFunction(chirFunc).GetRawFunction()
            let param = irBuilder.CreateBitCast(rawFunc, int8PtrType)
            let args = ArrayList<LLVMValueRef>()
            args.add(param)
            let _ = irBuilder.CreateIntrinsicCallNoInvoke("llvm.cj.register.implicit.exception.raisers",
                ArrayList<LLVMTypeRef>(), args)
            let referenceMethods = ArrayList<LLVMValueRef>()
            for (name in ["rt$RegisterReferenceFinalizer", "rt$RunReferenceHandler", "rt$RunReferenceFinalizers"]) {
                let method = RequireEntrySymbol(cgMod, name)
                let entry = cgMod.GetOrInsertCGFunction(method).GetRawFunction()
                referenceMethods.add(irBuilder.CreateBitCast(entry, int8PtrType))
            }
            irBuilder.PublishReferenceMethods(referenceMethods)
        }
    }
}

private func RequirePackageInitializer(cgMod: CGModule): ArenaFunction {
    return cgMod.GetCGContext().GetDeclarations().GetPackageInitFunc() ??
        throw IllegalStateException("Missing package initializer for " + cgMod.GetCGContext().GetCurrentPkgName())
}

private func RequireEntrySymbol(cgMod: CGModule, name: String): ArenaSymbol {
    return cgMod.GetCGContext().GetCGPkgContext().FindCHIRGlobalValue(name) ??
        throw IllegalStateException("Missing entry point dependency " + name)
}

private func GetImplicitFunctionType(cgMod: CGModule, name: String): ArenaTypeRef {
    let helper = (RequireEntrySymbol(cgMod, name) as ArenaFunction) ??
        throw IllegalStateException("Expected function for " + name)
    return helper.GetFuncType() ?? throw IllegalStateException("Missing function type for " + name)
}

private func GetTypeFromImplicitUsedFuncParam(cgMod: CGModule, funcName: String, paramIndex: Int64): ArenaTypeRef {
    return GetImplicitFunctionType(cgMod, funcName).GetParamType(paramIndex).StripAllRefs()
}

private func GenerateMainRetVal(irBuilder: IRBuilder2, userMainRetVal: LLVMValueRef, i32Type: LLVMTypeRef): LLVMValueRef {
    if (userMainRetVal.isNull()) {
        return unsafe { LLVMConstInt(i32Type, 0u64, 0) }
    }
    let retType = unsafe { LLVMTypeOf(userMainRetVal) }
    if (retType.isNull() || unsafe { LLVMGetTypeKind(retType) } == 0) {
        return unsafe { LLVMConstInt(i32Type, 0u64, 0) }
    }
    let i64Type = unsafe { LLVMInt64TypeInContext(irBuilder.GetLLVMContext().raw) }
    let minValue = irBuilder.GetInt64(-2147483648)
    let maxValue = irBuilder.GetInt64(2147483647)
    let saturated = SaturatingIntegerValue(irBuilder, userMainRetVal, minValue, maxValue, i64Type)
    return irBuilder.CreateTrunc(saturated, i32Type)
}

private func SaturatingIntegerValue(irBuilder: IRBuilder2, sourceValue: LLVMValueRef, minValue: LLVMValueRef,
    maxValue: LLVMValueRef, valueType: LLVMTypeRef): LLVMValueRef {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(["min.bb", "max.bb", "check.over"]))
    if (blocks.size < 3) {
        return sourceValue
    }
    let previousBB = irBuilder.GetInsertBlock()
    let downOverflow = irBuilder.CreateICmp(LLVMIntPredicate.SLT, sourceValue, minValue)
    let upOverflow = irBuilder.CreateICmp(LLVMIntPredicate.SGT, sourceValue, maxValue)
    let overflow = irBuilder.CreateBinary(ExprKind.OR, downOverflow, upOverflow)
    irBuilder.CreateCondBr(overflow, blocks[0], blocks[2])
    irBuilder.SetInsertPoint(blocks[0])
    irBuilder.CreateCondBr(downOverflow, blocks[2], blocks[1])
    irBuilder.SetInsertPoint(blocks[1])
    irBuilder.CreateBr(blocks[2])
    irBuilder.SetInsertPoint(blocks[2])
    let result = irBuilder.CreatePHI(valueType, name: "result")
    let values = ArrayList<LLVMValueRef>()
    values.add(sourceValue)
    values.add(minValue)
    values.add(maxValue)
    let incomingBlocks = ArrayList<LLVMBasicBlockRef>()
    incomingBlocks.add(previousBB)
    incomingBlocks.add(blocks[0])
    incomingBlocks.add(blocks[1])
    irBuilder.AddIncoming(result, values, incomingBlocks)
    return result
}

private func GetOrInsertLLVMFunction(moduleHandle: LLVMModuleHandle, name: String, functionType: LLVMTypeRef): LLVMValueRef {
    var functionValue = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        functionValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
        if (functionValue.isNull()) {
            functionValue = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
        }
    }
    return functionValue
}

private func BuildVoidCall(builder: LLVMBuilderRef, functionType: LLVMTypeRef, callee: LLVMValueRef,
    args: ArrayList<LLVMValueRef>): Unit {
    try (callName = unsafe { LibC.mallocCString("") }.asResource()) {
        if (args.isEmpty()) {
            let _ = unsafe { LLVMBuildCall2(builder, functionType, callee, CPointer<LLVMValueRef>(), 0u32,
                callName.value) }
            return
        }
        try (argPtr = LibC.malloc<LLVMValueRef>(count: args.size).asResource()) {
            var idx: Int64 = 0
            while (idx < args.size) {
                unsafe { (argPtr.value + idx).write(args[idx]) }
                idx++
            }
            let _ = unsafe { LLVMBuildCall2(builder, functionType, callee, argPtr.value, UInt32(args.size),
                callName.value) }
        }
    }
}
