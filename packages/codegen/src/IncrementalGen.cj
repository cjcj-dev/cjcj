package cjcj::codegen

import std.collection.*
import cjcj::basic.Errorln
@When[os == "Windows"]
import cjcj::basic.StringConvertor
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::utils.{CJC_ASSERT, FileUtil}

// Mirrors IncrementalGen.cpp:35-42.
private func AllowFunctionBodyBeReplaced(`func`: LLVMValueRef): Bool {
    return getName(`func`) != FOR_KEEPING_SOME_TYPES_FUNC_NAME
}

// Mirrors IncrementalGen.cpp:44-48.
private func IsFileInitFuncName(funcName: String): Bool {
    return funcName.startsWith(FILE_GV_INIT_PREFIX)
}

// Mirrors IncrementalGen.cpp:88-91.
private func IsGVForExtensionDefs(gv: LLVMValueRef): Bool {
    return hasAttribute(gv, "InnerTypeExtensions") ||
        hasAttribute(gv, "OuterTypeExtensions")
}

// Mirrors IncrementalGen.cpp:50-66.
private func CopyGlobalVariableTo(destModule: LLVMModuleHandle, name: String, gv: LLVMValueRef): LLVMValueRef {
    var newGV = getNamedGlobal(destModule, name)
    if (newGV.isNull()) {
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            newGV = unsafe { LLVMAddGlobal(destModule.raw, LLVMGlobalGetValueType(gv), nameCString.value) }
        }
    }
    unsafe {
        LLVMSetLinkage(newGV, LLVMGetLinkage(gv))
        LLVMSetAlignment(newGV, LLVMGetAlignment(gv))
        LLVMSetUnnamedAddress(newGV, LLVMGetUnnamedAddress(gv))
        LLVMSetGlobalConstant(newGV, LLVMIsGlobalConstant(gv))
        LLVMSetVisibility(newGV, LLVMGetVisibility(gv))
        LLVMSelfhostGlobalVariableCopyAttributes(newGV, gv)
        LLVMSetThreadLocalMode(newGV, LLVMGetThreadLocalMode(gv))
        LLVMSelfhostGlobalVariableCopyAttributesFrom(newGV, gv)
    }
    return newGV
}

// Mirrors IncrementalGen.cpp:68-74.
private func UpdateCompileUnitWith(function: LLVMValueRef, newCU: LLVMMetadataRef): Unit {
    let subprogram = unsafe { LLVMGetSubprogram(function) }
    if (!subprogram.isNull()) {
        unsafe { LLVMSelfhostDISubprogramReplaceUnit(subprogram, newCU) }
    }
}

// Mirrors IncrementalGen.cpp:76-86.
private func DeleteFuncBody(function: LLVMValueRef): Unit {
    CJC_ASSERT(!function.isNull())
    var block = unsafe { LLVMGetFirstBasicBlock(function) }
    while (!block.isNull()) {
        unsafe { LLVMSelfhostBasicBlockDropAllReferences(block) }
        block = unsafe { LLVMGetNextBasicBlock(block) }
    }
    block = unsafe { LLVMGetFirstBasicBlock(function) }
    while (!block.isNull()) {
        let next = unsafe { LLVMGetNextBasicBlock(block) }
        unsafe { LLVMDeleteBasicBlock(block) }
        block = next
    }
    unsafe { LLVMSelfhostGlobalObjectClearMetadata(function) }
}

// Adapts llvm::GlobalVariable::hasAttribute (IncrementalGen.cpp:90) to the shim ABI.
private func hasAttribute(gv: LLVMValueRef, name: String): Bool {
    var result = false
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe {
            LLVMSelfhostGlobalVariableHasAttribute(gv, nameCString.value, UInt32(name.size)) != 0
        }
    }
    return result
}

// Adapts llvm::Value::getName to LLVM-C.
private func getName(value: LLVMValueRef): String {
    return LLVMCStringToString(unsafe { LLVMGetValueName(value) }) ?? ""
}

// Adapts llvm::Value::setName to LLVM-C.
private func setName(value: LLVMValueRef, name: String): Unit {
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        unsafe { LLVMSetValueName2(value, nameCString.value, UIntNative(name.size)) }
    }
}

// Adapts llvm::Module::getFunction to LLVM-C.
private func getFunction(module: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedFunction(module.raw, nameCString.value) }
    }
    return result
}

// Adapts llvm::Module::getNamedGlobal to LLVM-C.
private func getNamedGlobal(module: LLVMModuleHandle, name: String): LLVMValueRef {
    var result = LLVMNullValue()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedGlobal(module.raw, nameCString.value) }
    }
    return result
}

// Adapts llvm::GlobalObject::getMetadata to LLVM-C's metadata-entry API.
private func getMetadata(context: LLVMContextHandle, value: LLVMValueRef,
    name: String): LLVMMetadataRef {
    let kind = LLVMGetMDKindID(context, name)
    if (kind == 0u32) {
        return LLVMNullMetadata()
    }
    var result = LLVMNullMetadata()
    try (countPtr = LibC.malloc<UIntNative>().asResource()) {
        unsafe { countPtr.value.write(UIntNative(0)) }
        let entries = unsafe { LLVMGlobalCopyAllMetadata(value, countPtr.value) }
        let count = unsafe { countPtr.value.read() }
        if (!entries.isNull()) {
            var idx: UInt32 = 0u32
            while (idx < UInt32(count)) {
                if (unsafe { LLVMValueMetadataEntriesGetKind(entries, idx) } == kind) {
                    result = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, idx) }
                    break
                }
                idx++
            }
            unsafe { LLVMDisposeValueMetadataEntries(entries) }
        }
    }
    return result
}

public class IncrementalGen {
    private let cgParallelEnabled: Bool
    private var incrementalModule: Option<LLVMModuleHandle> = None
    private var injectedModule: Option<LLVMModuleHandle> = None
    private let codegenAddedCachedMap: HashMap<String, HashSet<String>> = HashMap<String, HashSet<String>>()
    private let uselessDefinitions: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let deferErase: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let llvmUsedGVNames: ArrayList<String> = ArrayList<String>()
    private let staticGINames: ArrayList<String> = ArrayList<String>()

    public init(cgParallelEnabled: Bool) {
        this.cgParallelEnabled = cgParallelEnabled
    }

    // Mirrors IncrementalGen.cpp:98-118, including the _WIN32 path conversion.
    public func Init(cachedIRPath: String, llvmContext: LLVMContextHandle): Bool {
        if (!FileUtil.FileExist(cachedIRPath)) {
            Errorln("the cached bitcode file is lost.")
            return false
        }
        @When[os == "Windows"]
        let tempPath = StringConvertor.NormalizeStringToUTF8(cachedIRPath)
        @When[os == "Windows"]
        let path = if (let Some(value) <- tempPath) {
            value
        } else {
            CJC_ASSERT(false)
            cachedIRPath
        }
        @When[os != "Windows"]
        let path = cachedIRPath
        let result = LLVMParseIRFile(llvmContext, path)
        if (!result.ok) {
            Errorln("Illegal bitcode cache detected during incremental compilation.")
            return false
        }
        injectedModule = result.module
        return true
    }

    // Mirrors IncrementalGen.cpp:120-131.
    private func InitCodeGenAddedCachedMap(): Unit {
        let module = injectedModule.getOrThrow()
        let metadata = LLVMGetNamedMetadataOperandValues(module, "CodeGenAddedForIncr")
        for (md in metadata) {
            let operands = LLVMGetMDNodeOperands(md)
            if (operands.isEmpty()) {
                continue
            }
            let key = LLVMGetMDStringValue(operands[0]).getOrThrow()
            if (!codegenAddedCachedMap.contains(key)) {
                codegenAddedCachedMap[key] = HashSet<String>()
            }
            var idx: Int64 = 1
            while (idx < operands.size) {
                codegenAddedCachedMap[key].add(LLVMGetMDStringValue(operands[idx]).getOrThrow())
                idx++
            }
        }
    }

    // Mirrors IncrementalGen.cpp:133-136.
    public func GetIncrLLVMUsedNames(): ArrayList<String> {
        return ArrayList<String>(llvmUsedGVNames)
    }

    // Mirrors IncrementalGen.cpp:138-141.
    public func GetIncrCachedStaticGINames(): ArrayList<String> {
        return ArrayList<String>(staticGINames)
    }

    // Mirrors IncrementalGen.cpp:143-176.
    public func LinkModules(incremental: LLVMModuleHandle,
        cachedMangles!: CachedMangleMap): LLVMModuleHandle {
        CJC_ASSERT(!incremental.raw.isNull() && injectedModule.isSome())
        incrementalModule = incremental
        InitCodeGenAddedCachedMap()
        var function = unsafe { LLVMGetFirstFunction(incremental.raw) }
        while (!function.isNull()) {
            let subprogram = unsafe { LLVMGetSubprogram(function) }
            if (!subprogram.isNull()) {
                unsafe { LLVMSelfhostDISubprogramReplaceUnit(subprogram, LLVMNullMetadata()) }
            }
            function = unsafe { LLVMGetNextFunction(function) }
        }

        UpdateCachedDeclsFromInjectedModule(cachedMangles)
        CopyDeclarationsToInjectedModule()
        let valueMap = unsafe { LLVMSelfhostCreateValueToValueMap() }
        FillValueMap(valueMap)
        UpdateInitializationsOfGlobalVariables(valueMap)
        UpdateDefinitionsOfFunction(valueMap)
        UpdateBodyOfKeepTypesFunction(valueMap)
        CollectUselessFunctions()
        EraseUselessFunctions()
        UpdateReflectionMetadata()
        UpdateCodeGenAddedMetadata()
        UpdateIncrLLVMUsedNames()
        unsafe { LLVMSelfhostDisposeValueToValueMap(valueMap) }

        let result = injectedModule.getOrThrow()
        injectedModule = None
        return result
    }

    // Mirrors IncrementalGen.cpp:178-226.
    private func UpdateCachedDeclsFromInjectedModule(cachedMangles: CachedMangleMap): Unit {
        let module = injectedModule.getOrThrow()
        for (name in cachedMangles.incrRemovedDecls) {
            let oldF = getFunction(module, name)
            if (!oldF.isNull()) {
                setName(oldF, name + "$useless$")
                CollectUselessDefinitions(oldF)
                if (name.startsWith("macroCall_c_") || name.startsWith("macroCall_a_")) {
                    let nameWrapper = name + "$real"
                    let oldFWrapper = getFunction(module, nameWrapper)
                    setName(oldFWrapper, nameWrapper + "$useless$")
                    CollectUselessDefinitions(oldFWrapper)
                }
            } else {
                let oldV = getNamedGlobal(module, name)
                if (!oldV.isNull()) {
                    setName(oldV, name + "$useless$")
                    CollectUselessDefinitions(oldV)
                }
            }

            if (codegenAddedCachedMap.contains(name)) {
                for (codegenAddedName in codegenAddedCachedMap[name]) {
                    let old = getNamedGlobal(module, codegenAddedName)
                    if (!old.isNull()) {
                        setName(old, name + "$useless$")
                        CollectUselessDefinitions(old)
                    }
                }
                codegenAddedCachedMap.remove(name)
            }
        }

        for (name in cachedMangles.newExternalDecls) {
            let oldF = getFunction(module, name)
            if (!oldF.isNull()) {
                AddLinkageTypeMetadata(oldF, LLVMLinkage.External, cgParallelEnabled)
            } else {
                let oldV = getNamedGlobal(module, name)
                if (!oldV.isNull()) {
                    AddLinkageTypeMetadata(oldV, LLVMLinkage.External, cgParallelEnabled)
                }
            }
        }

        for (name in cachedMangles.importedInlineDecls) {
            let oldF = getFunction(module, name)
            if (!oldF.isNull()) {
                DeleteFuncBody(oldF)
                AddLinkageTypeMetadata(oldF, LLVMLinkage.External, cgParallelEnabled)
                unsafe {
                    LLVMSelfhostGlobalValueSetDSOLocal(oldF, 0)
                    LLVMSetPersonalityFn(oldF, LLVMNullValue())
                }
            } else {
                let oldV = getNamedGlobal(module, name)
                if (!oldV.isNull()) {
                    AddLinkageTypeMetadata(oldV, LLVMLinkage.External, cgParallelEnabled)
                    unsafe {
                        LLVMSetInitializer(oldV, LLVMNullValue())
                        LLVMSelfhostGlobalValueSetDSOLocal(oldV, 0)
                    }
                }
            }
        }
    }

    // Mirrors IncrementalGen.cpp:228-273.
    private func CopyDeclarationsToInjectedModule(): Unit {
        let incremental = incrementalModule.getOrThrow()
        let injected = injectedModule.getOrThrow()
        var gv = unsafe { LLVMGetFirstGlobal(incremental.raw) }
        while (!gv.isNull()) {
            let nextGV = unsafe { LLVMGetNextGlobal(gv) }
            let gvName = getName(gv)
            if (IsGVForExtensionDefs(gv)) {
                var idx: Int64 = 0
                var found = getNamedGlobal(injected, gvName + idx.toString())
                while (!found.isNull()) {
                    idx++
                    found = getNamedGlobal(injected, gvName + idx.toString())
                }
                try (nameCString = unsafe { LibC.mallocCString(gvName + idx.toString()) }.asResource()) {
                    found = unsafe { LLVMAddGlobal(injected.raw, LLVMGlobalGetValueType(gv), nameCString.value) }
                }
                setName(gv, getName(found))
                let _ = CopyGlobalVariableTo(injected, getName(found), gv)
                gv = nextGV
                continue
            }
            var injectedGv = getNamedGlobal(injected, gvName)
            if (!injectedGv.isNull() &&
                (unsafe { LLVMGlobalGetValueType(injectedGv) }.toUIntNative() !=
                    unsafe { LLVMGlobalGetValueType(gv) }.toUIntNative() ||
                unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(injectedGv)) != LLVMGetPointerAddressSpace(LLVMTypeOf(gv)) } ||
                (unsafe { LLVMIsGlobalConstant(injectedGv) } != unsafe { LLVMIsGlobalConstant(gv) } &&
                unsafe { LLVMIsDeclaration(gv) } == 0))) {
                setName(injectedGv, gvName + "$useless$")
                injectedGv = LLVMNullValue()
            }
            if (injectedGv.isNull()) {
                let _ = CopyGlobalVariableTo(injected, gvName, gv)
            }
            gv = nextGV
        }

        var function = unsafe { LLVMGetFirstFunction(incremental.raw) }
        while (!function.isNull()) {
            let funcName = getName(function)
            var injectedFunc = getFunction(injected, funcName)
            if (!injectedFunc.isNull() &&
                unsafe { LLVMGlobalGetValueType(injectedFunc) }.toUIntNative() !=
                    unsafe { LLVMGlobalGetValueType(function) }.toUIntNative()) {
                setName(injectedFunc, funcName + "$useless$")
                CollectUselessDefinitions(injectedFunc)
                injectedFunc = LLVMNullValue()
            }
            if (injectedFunc.isNull()) {
                try (nameCString = unsafe { LibC.mallocCString(funcName) }.asResource()) {
                    injectedFunc = unsafe {
                        LLVMSelfhostFunctionCreateWithAddressSpace(LLVMGlobalGetValueType(function),
                            UInt32(LLVMGetLinkage(function)), LLVMSelfhostFunctionGetAddressSpace(function),
                            nameCString.value, UInt32(funcName.size), injected.raw)
                    }
                }
                unsafe { LLVMSelfhostFunctionCopyAttributesFrom(injectedFunc, function) }
            }
            function = unsafe { LLVMGetNextFunction(function) }
        }
    }

    // Mirrors IncrementalGen.cpp:275-296.
    private func FillValueMap(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
        let incremental = incrementalModule.getOrThrow()
        let injected = injectedModule.getOrThrow()
        var function = unsafe { LLVMGetFirstFunction(incremental.raw) }
        while (!function.isNull()) {
            let oldFunction = getFunction(injected, getName(function))
            if (!oldFunction.isNull()) {
                unsafe { LLVMSelfhostValueToValueMapSet(valueMap, function, oldFunction) }
                let paramCount = unsafe { LLVMCountParams(function) }
                if (unsafe { LLVMCountParams(oldFunction) } == paramCount) {
                    var idx: UInt32 = 0u32
                    while (idx < paramCount) {
                        let source = unsafe { LLVMGetParam(function, idx) }
                        let dest = unsafe { LLVMGetParam(oldFunction, idx) }
                        setName(dest, getName(source))
                        unsafe { LLVMSelfhostValueToValueMapSet(valueMap, source, dest) }
                        idx++
                    }
                }
            }
            function = unsafe { LLVMGetNextFunction(function) }
        }
        var gv = unsafe { LLVMGetFirstGlobal(incremental.raw) }
        while (!gv.isNull()) {
            let existed = getNamedGlobal(injected, getName(gv))
            if (!existed.isNull()) {
                unsafe { LLVMSelfhostValueToValueMapSet(valueMap, gv, existed) }
            }
            gv = unsafe { LLVMGetNextGlobal(gv) }
        }
    }

    // Mirrors IncrementalGen.cpp:298-335.
    private func UpdateInitializationsOfGlobalVariables(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
        let incremental = incrementalModule.getOrThrow()
        let injected = injectedModule.getOrThrow()
        let compileUnit = unsafe { LLVMSelfhostModuleGetFirstDICompileUnit(injected.raw) }
        let currentGlobalVars = unsafe { LLVMSelfhostDICompileUnitGetGlobalVariables(compileUnit) }
        let newGlobalVars = unsafe { LLVMSelfhostCreateTempGlobalsTuple(injected.raw, currentGlobalVars) }
        let context = LLVMContextHandle(unsafe { LLVMGetModuleContext(injected.raw) }, owned: false)
        let debugKind = LLVMGetMDKindID(context, "dbg")
        var gv = unsafe { LLVMGetFirstGlobal(incremental.raw) }
        while (!gv.isNull()) {
            let nextGV = unsafe { LLVMGetNextGlobal(gv) }
            if (hasAttribute(gv, "nonRecompile")) {
                try (nameCString = unsafe { LibC.mallocCString("nonRecompile") }.asResource()) {
                    unsafe { LLVMSelfhostGlobalVariableRemoveAttribute(gv, nameCString.value,
                        UInt32("nonRecompile".size)) }
                }
                gv = nextGV
                continue
            }
            let gvToBeUpdated = getNamedGlobal(injected, getName(gv))
            CJC_ASSERT(!gvToBeUpdated.isNull())
            if (IsGVForExtensionDefs(gv)) {
                unsafe { LLVMSetInitializer(gvToBeUpdated,
                    LLVMSelfhostMapValue(LLVMGetInitializer(gv), valueMap)) }
                gv = nextGV
                continue
            }
            unsafe { LLVMSelfhostGlobalObjectClearMetadata(gvToBeUpdated) }
            try (countPtr = LibC.malloc<UIntNative>().asResource()) {
                unsafe { countPtr.value.write(UIntNative(0)) }
                let entries = unsafe { LLVMGlobalCopyAllMetadata(gv, countPtr.value) }
                let count = unsafe { countPtr.value.read() }
                if (!entries.isNull()) {
                    var idx: UInt32 = 0u32
                    while (idx < UInt32(count)) {
                        let kind = unsafe { LLVMValueMetadataEntriesGetKind(entries, idx) }
                        let sourceMetadata = unsafe { LLVMValueMetadataEntriesGetMetadata(entries, idx) }
                        let mappedMetadata = unsafe { LLVMSelfhostMapMetadata(sourceMetadata, valueMap) }
                        unsafe { LLVMGlobalSetMetadata(gvToBeUpdated, kind, mappedMetadata) }
                        if (kind == debugKind) {
                            unsafe { LLVMSelfhostTempTuplePushBack(newGlobalVars, mappedMetadata) }
                        }
                        idx++
                    }
                    unsafe { LLVMDisposeValueMetadataEntries(entries) }
                }
            }
            if (unsafe { LLVMIsDeclaration(gv) } == 0) {
                unsafe {
                    LLVMSetInitializer(gvToBeUpdated, LLVMSelfhostMapValue(LLVMGetInitializer(gv), valueMap))
                    LLVMSetLinkage(gvToBeUpdated, LLVMGetLinkage(gv))
                }
            }
            gv = nextGV
        }
        let permanentNode = unsafe { LLVMSelfhostTempTupleReplaceWithPermanent(newGlobalVars) }
        unsafe { LLVMSelfhostDICompileUnitReplaceGlobalVariables(compileUnit, permanentNode) }
    }

    // Mirrors IncrementalGen.cpp:337-358.
    private func UpdateDefinitionsOfFunction(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
        let incremental = incrementalModule.getOrThrow()
        let injected = injectedModule.getOrThrow()
        var function = unsafe { LLVMGetFirstFunction(incremental.raw) }
        while (!function.isNull()) {
            if (unsafe { LLVMIsDeclaration(function) } != 0 || !AllowFunctionBodyBeReplaced(function)) {
                function = unsafe { LLVMGetNextFunction(function) }
                continue
            }
            let funcToBeUpdated = getFunction(injected, getName(function))
            DeleteFuncBody(funcToBeUpdated)
            unsafe {
                LLVMSelfhostCloneFunctionInto(funcToBeUpdated, function, valueMap)
                LLVMSetLinkage(funcToBeUpdated, LLVMGetLinkage(function))
            }
            UpdateCompileUnitWith(funcToBeUpdated,
                unsafe { LLVMSelfhostModuleGetFirstDICompileUnit(injected.raw) })
            function = unsafe { LLVMGetNextFunction(function) }
        }
    }

    // Mirrors IncrementalGen.cpp:360-366.
    private func UpdateBodyOfKeepTypesFunction(valueMap: LLVMSelfhostValueToValueMapRef): Unit {
        let incremental = incrementalModule.getOrThrow()
        let injected = injectedModule.getOrThrow()
        let sourceFunction = getFunction(incremental, FOR_KEEPING_SOME_TYPES_FUNC_NAME)
        let targetFunction = getFunction(injected, FOR_KEEPING_SOME_TYPES_FUNC_NAME)
        var block = unsafe { LLVMGetFirstBasicBlock(sourceFunction) }
        while (!block.isNull()) {
            unsafe { let _ = LLVMSelfhostCloneBasicBlock(block, valueMap, targetFunction) }
            block = unsafe { LLVMGetNextBasicBlock(block) }
        }
    }

    // Mirrors IncrementalGen.cpp:368-374.
    private func CollectUselessDefinitions(uselessDefinition: LLVMValueRef): Unit {
        if (uselessDefinition.isNull()) {
            return
        }
        for (existing in uselessDefinitions) {
            if (existing.toUIntNative() == uselessDefinition.toUIntNative()) {
                return
            }
        }
        uselessDefinitions.add(uselessDefinition)
    }

    // Mirrors IncrementalGen.cpp:376-431.
    private func CollectUselessFunctions(): Unit {
        let removed = ArrayList<LLVMValueRef>()
        for (item in uselessDefinitions) {
            let queue = ArrayList<LLVMValueRef>()
            let willBeRemoved = ArrayList<LLVMValueRef>()
            queue.add(item)
            var queueIdx: Int64 = 0
            while (queueIdx < queue.size) {
                let current = queue[queueIdx]
                queueIdx++
                var seen = false
                for (value in removed) {
                    if (value.toUIntNative() == current.toUIntNative()) {
                        seen = true
                        break
                    }
                }
                if (seen) {
                    continue
                }
                removed.add(current)
                willBeRemoved.add(current)
                var useRef = unsafe { LLVMGetFirstUse(current) }
                while (!useRef.isNull()) {
                    let nextUse = unsafe { LLVMSelfhostGetNextUse(useRef) }
                    let user = unsafe { LLVMSelfhostGetUser(useRef) }
                    if (!unsafe { LLVMIsAInstruction(user) }.isNull()) {
                        if (unsafe { LLVMSelfhostIsCallInst(user) } != 0) {
                            let parent = unsafe { LLVMGetBasicBlockParent(LLVMGetInstructionParent(user)) }
                            if (IsFileInitFuncName(getName(parent))) {
                                unsafe { LLVMInstructionEraseFromParent(user) }
                                break
                            }
                        }
                        queue.add(unsafe { LLVMGetBasicBlockParent(LLVMGetInstructionParent(user)) })
                    } else {
                        queue.add(user)
                    }
                    useRef = nextUse
                }
            }
            var removeIdx = willBeRemoved.size - 1
            while (removeIdx >= 0) {
                let object = willBeRemoved[removeIdx]
                let isFunction = !unsafe { LLVMIsAFunction(object) }.isNull()
                let isGlobalVariable = !unsafe { LLVMIsAGlobalVariable(object) }.isNull()
                if (isFunction || isGlobalVariable) {
                    deferErase.add(object)
                    unsafe { LLVMSelfhostGlobalObjectClearMetadata(object) }
                    if (isFunction) {
                        DeleteFuncBody(object)
                    } else {
                        unsafe { LLVMSetInitializer(object, LLVMNullValue()) }
                    }
                }
                removeIdx--
            }
        }
        uselessDefinitions.clear()
    }

    // Mirrors IncrementalGen.cpp:433-460.
    private func EraseUselessFunctions(): Unit {
        for (item in deferErase) {
            if (!unsafe { LLVMIsAFunction(item) }.isNull()) {
                unsafe { LLVMDeleteFunction(item) }
            } else if (!unsafe { LLVMIsAGlobalVariable(item) }.isNull()) {
                unsafe { LLVMDeleteGlobal(item) }
            }
        }

        let module = injectedModule.getOrThrow()
        var erased = false
        do {
            erased = false
            var function = unsafe { LLVMGetFirstFunction(module.raw) }
            while (!function.isNull()) {
                let nextFunction = unsafe { LLVMGetNextFunction(function) }
                let isFromCFFI = HasAttributeAtIndex(function, UInt32.Max, C2CJ_ATTR) ||
                    HasAttributeAtIndex(function, UInt32.Max, CJSTUB_ATTR)
                if (HasAttributeAtIndex(function, UInt32.Max, FUNC_USED_BY_CLOSURE)) {
                    unsafe { LLVMSelfhostGlobalValueRemoveDeadConstantUsers(function) }
                    let noUsers = unsafe { LLVMGetFirstUse(function) }.isNull()
                    let linkage = unsafe { LLVMGetLinkage(function) }
                    let isLocal = linkage == LLVMLinkageValue(LLVMLinkage.Internal) ||
                        linkage == LLVMLinkageValue(LLVMLinkage.Private)
                    if (noUsers && (isLocal || isFromCFFI)) {
                        unsafe { LLVMDeleteFunction(function) }
                        erased = true
                    }
                }
                function = nextFunction
            }
        } while (erased)
    }

    // Mirrors IncrementalGen.cpp:462-526.
    private func UpdateReflectionMetadata(): Unit {
        let module = injectedModule.getOrThrow()
        let context = LLVMContextHandle(unsafe { LLVMGetModuleContext(module.raw) }, owned: false)
        let metaBoundByTI = ArrayList<LLVMMetadataRef>()
        let metaBoundByTT = ArrayList<LLVMMetadataRef>()
        let metaBoundByGV = ArrayList<LLVMMetadataRef>()
        var gv = unsafe { LLVMGetFirstGlobal(module.raw) }
        while (!gv.isNull()) {
            if (unsafe { LLVMIsDeclaration(gv) } == 0) {
                let reflection = getMetadata(context, gv, "Reflection")
                if (!reflection.isNull()) {
                    if (hasAttribute(gv, TYPE_TEMPLATE_ATTR)) {
                        metaBoundByTT.add(reflection)
                    } else {
                        metaBoundByTI.add(reflection)
                    }
                }
                let reflectionGV = getMetadata(context, gv, "ReflectionGV")
                if (!reflectionGV.isNull()) {
                    metaBoundByGV.add(reflectionGV)
                }
            }
            gv = unsafe { LLVMGetNextGlobal(gv) }
        }

        let _ = LLVMGetOrInsertNamedMetadata(module, METADATA_TYPES)
        clearOperands(module, METADATA_TYPES)
        for (metadata in metaBoundByTI) {
            if (LLVMGetMDNodeOperands(LLVMMetadataToValue(context, metadata)).size != 1) {
                LLVMAddNamedMetadataOperand(module, METADATA_TYPES, metadata)
            }
        }
        let _ = LLVMGetOrInsertNamedMetadata(module, METADATA_TYPETEMPLATES)
        clearOperands(module, METADATA_TYPETEMPLATES)
        for (metadata in metaBoundByTT) {
            if (LLVMGetMDNodeOperands(LLVMMetadataToValue(context, metadata)).size != 1) {
                LLVMAddNamedMetadataOperand(module, METADATA_TYPETEMPLATES, metadata)
            }
        }
        if (!LLVMGetNamedMetadata(module, METADATA_GLOBAL_VAR).isNull()) {
            clearOperands(module, METADATA_GLOBAL_VAR)
            for (metadata in metaBoundByGV) {
                LLVMAddNamedMetadataOperand(module, METADATA_GLOBAL_VAR, metadata)
            }
        }

        let metaBoundByF = ArrayList<LLVMMetadataRef>()
        var function = unsafe { LLVMGetFirstFunction(module.raw) }
        while (!function.isNull()) {
            if (unsafe { LLVMIsDeclaration(function) } == 0) {
                let reflectionFunction = getMetadata(context, function, "ReflectionFunc")
                if (!reflectionFunction.isNull()) {
                    metaBoundByF.add(reflectionFunction)
                }
            }
            function = unsafe { LLVMGetNextFunction(function) }
        }
        if (!LLVMGetNamedMetadata(module, METADATA_FUNCTIONS).isNull()) {
            clearOperands(module, METADATA_FUNCTIONS)
            for (metadata in metaBoundByF) {
                LLVMAddNamedMetadataOperand(module, METADATA_FUNCTIONS, metadata)
            }
        }
    }

    // Mirrors IncrementalGen.cpp:528-548.
    private func UpdateCodeGenAddedMetadata(): Unit {
        let injected = injectedModule.getOrThrow()
        let incremental = incrementalModule.getOrThrow()
        if (!LLVMGetNamedMetadata(injected, "CodeGenAddedForIncr").isNull() &&
            !LLVMGetNamedMetadata(incremental, "CodeGenAddedForIncr").isNull()) {
            for (metadata in LLVMGetNamedMetadataOperandValues(incremental, "CodeGenAddedForIncr")) {
                LLVMAddNamedMetadataOperand(injected, "CodeGenAddedForIncr", LLVMValueToMetadata(metadata))
            }
        }
        if (!LLVMGetNamedMetadata(injected, "StaticGenericTIsForIncr").isNull()) {
            if (!LLVMGetNamedMetadata(incremental, "StaticGenericTIsForIncr").isNull()) {
                for (metadata in LLVMGetNamedMetadataOperandValues(incremental, "StaticGenericTIsForIncr")) {
                    LLVMAddNamedMetadataOperand(injected, "StaticGenericTIsForIncr", LLVMValueToMetadata(metadata))
                }
            }
            for (metadata in LLVMGetNamedMetadataOperandValues(injected, "StaticGenericTIsForIncr")) {
                let operands = LLVMGetMDNodeOperands(metadata)
                staticGINames.add(LLVMGetMDStringValue(operands[0]).getOrThrow())
            }
        }
    }

    // Adapts llvm::NamedMDNode::clearOperands to the shim ABI.
    private func clearOperands(module: LLVMModuleHandle, name: String): Unit {
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            unsafe { LLVMSelfhostNamedMetadataClearOperands(module.raw, nameCString.value, UInt32(name.size)) }
        }
    }

    // Mirrors IncrementalGen.cpp:550-558.
    private func UpdateIncrLLVMUsedNames(): Unit {
        let module = injectedModule.getOrThrow()
        for (name in ["ExternalExtensionDefs", "NonExternalExtensionDefs"]) {
            if (!getNamedGlobal(module, name).isNull()) {
                llvmUsedGVNames.add(name)
            }
        }
    }
}
