package cjcj::codegen
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.ReplaceRawGenericArgType

import std.collection.*
import cjcj::basic.Linkage
import cjcj::chir.Attribute
import cjcj::chir.BlockId
import cjcj::chir.CustomTypeDef
import cjcj::chir.EnumType
import cjcj::chir.ExtendDef
import cjcj::chir.ExprKind
import cjcj::chir.FuncType
import cjcj::chir.Function
import cjcj::chir.{ARENA_INVALID_ID, ArenaLocalInternPool, ChirTypeArena}
import cjcj::chir.FuncId
import cjcj::chir.GenericType
import cjcj::chir.ChirTypeId
import cjcj::chir.ChirFuncArena
import cjcj::chir.GlobalVar
import cjcj::chir.Type
import cjcj::chir.Value
import cjcj::chir.GetTypeArgsQualifiedName
import cjcj::chir.GetCustomTypeDefIdentifier
import cjcj::option.GlobalOptions
import cjcj::option.ArchType
import cjcj::option.EnvironmentType
import cjcj::option.OSType
import cjcj::option.TripleInfo
import cjcj::utils.{CJC_ASSERT, InternalError}

private let CJ_PERSONALITY_FUNC_NAME: String = "__cj_personality_v0$"

public func SetCangjieGC(rawFunction: LLVMValueRef): Unit {
    if (rawFunction.isNull()) {
        return
    }
    unsafe { LLVMSetGC(rawFunction, CANGJIE_GC_CSTRING) }
}

/**
 * A CHIR function that returns Nothing cannot return normally. When it is also
 * NO_INLINE it is a throw boundary, unless it is foreign and keeps its declared
 * C contract. Such functions receive the cold/noreturn recipe used by callers
 * to model their exceptional exits.
 */
public func IsColdNoReturnSignature(noInline: Bool, isForeign: Bool, returnType: Option<Type>): Bool {
    if (!noInline || isForeign) {
        return false
    }
    if (let Some(ty) <- returnType) {
        return ty.IsNothing()
    }
    return false
}

func SetCFFIStub(wrapper: Bool, identifier: String, rawFunction: LLVMValueRef): Unit {
    CJC_ASSERT(!rawFunction.isNull())
    if (!wrapper) {
        AddFnAttr(rawFunction, C2CJ_ATTR)
    } else if (identifier.contains(":")) {
        AddFnAttr(rawFunction, "pkg_c_wrapper")
    } else {
        AddFnAttr(rawFunction, CJSTUB_ATTR)
    }
}

private func StripBitCastValue(value: LLVMValueRef): LLVMValueRef {
    var current = value
    while (!current.isNull() && !unsafe { LLVMIsABitCastInst(current) }.isNull()) {
        current = unsafe { LLVMGetOperand(current, 0u32) }
    }
    return current
}

private func CalleeNameOfCall(value: LLVMValueRef): String {
    if (value.isNull()) {
        return ""
    }
    let isCall = unsafe { LLVMSelfhostIsCallInst(value) } != 0
    let isInvoke = unsafe { LLVMSelfhostIsInvokeInst(value) } != 0
    if (!isCall && !isInvoke) {
        return ""
    }
    let callee = StripBitCastValue(unsafe { LLVMGetCalledValue(value) })
    if (callee.isNull()) {
        return ""
    }
    return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
}

// True for the direct result of the object/array allocation intrinsics: a fresh,
// non-null managed object whose allocation covers at least one object header.
func IsFreshHeapAllocation(value: LLVMValueRef): Bool {
    if (value.isNull() || unsafe { LLVMIsAInstruction(value) }.isNull()) {
        return false
    }
    let calleeName = CalleeNameOfCall(StripBitCastValue(value))
    return calleeName.startsWith("llvm.cj.malloc.object") || calleeName.startsWith("llvm.cj.malloc.array")
}

public func CGValueFromProducer(rawVal: LLVMValueRef, cgType: CGType, isSRetArg!: Bool = false): CGValue {
    return cgType.GetCGModule().ValueFromProducer(rawVal, cgType, isSRetArg)
}

// EmitPackageIR still calls this package-finalization hook.
public class CGValueRepresentationCensus {
    public static func Dump(): Unit {}
}

public open class CGValue {
    private var rawVal: LLVMValueRef
    private var cgType: Option<CGType>
    private var sRetArg: Bool

    public init() {
        rawVal = LLVMNullValue()
        cgType = None
        sRetArg = false
    }

    public init(rawVal: LLVMValueRef, cgType: CGType, isSRetArg!: Bool = false) {
        this.rawVal = rawVal
        this.cgType = cgType
        sRetArg = isSRetArg
    }

    public open func GetRawValue(): LLVMValueRef { return rawVal }
    public func GetCGType(): Option<CGType> { return cgType }
    public func GetLLVMType(): LLVMTypeRef {
        if (let Some(valueType) <- cgType) {
            return valueType.GetLLVMType()
        }
        return LLVMNullType()
    }
    public func IsSRetArg(): Bool { return sRetArg }
}

public class MTableInterfaceInfo {
    public let interfaceTy: Type
    public let candidateTy: Option<Type>

    public init(interfaceTy: Type, candidateTy: Option<Type>) {
        this.interfaceTy = interfaceTy
        this.candidateTy = candidateTy
    }
}

public class CGModule {
    private let cgCtx: CGContext
    private var module: Option<LLVMModuleHandle> = None
    var useArenaDeclarations = true
    var arenaFunctionCount = 0i64
    var arenaGlobalCount = 0i64
    var arenaTypeInfoCount = 0i64
    var arenaLayoutCount = 0i64
    var legacyLayoutCount = 0i64
    var legacyDeclCount = 0i64
    prop declarationTypes: ChirTypeArena { get() { cgCtx.GetCGPkgContext().arenaDeclarations.pkg.typeArena } }

    func ArenaTypeId(ty: Type): ChirTypeId {
        if (let Some(id) <- declarationTypes.BoundType(ty)) { return id }
        if (let Some(pool) <- GetArenaTypeLayouts().declarations.localTypes) { return pool.ImportType(ty) }
        return declarationTypes.ImportType(ty)
    }

    private var arenaLLVMDecls: Option<ArenaCGModuleDeclarations> = None
    private var arenaTypeLayouts: Option<ArenaCGTypeLayouts> = None
    private var cachedTargetData: Option<LLVMTargetDataHandle> = None
    private var cachedUnitTypeValue: LLVMValueRef = LLVMNullValue()
    private let functions: HashMap<UIntNative, CGFunction> = HashMap<UIntNative, CGFunction>()
    private let globalVariables: HashMap<String, CGValue> = HashMap<String, CGValue>()
    private var arenaBody: Option<ArenaEmitState> = None
    private let importedArenaBodies = HashMap<FuncId, ChirFuncArena>()
    private let localValueMapping: HashMap<Value, CGValue> = HashMap<Value, CGValue>()
    // Mirrors CodeGen/CGModule.h:309-310.
    private let linkNameUsedInMeta: HashSet<String> = HashSet<String>()
    // Some entry of linkNameUsedInMeta has an embedded NUL byte. Reset with every clear of the set.
    private var linkNameUsedInMetaHasNul: Bool = false
    private let externalExtensionDefs: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let nonExternalExtensionDefs: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let extensionDefStartIndices: HashMap<String, Int64> = HashMap<String, Int64>()
    private let extensionMatches = HashMap<String, Array<Bool>>()
    private let extensionDefInterfaces: HashMap<String, ArrayList<MTableInterfaceInfo>> =
        HashMap<String, ArrayList<MTableInterfaceInfo>>()
    private var cffi: Option<CGCFFI> = None
    private let ghostCFuncArgValues: ArrayList<CGValue> = ArrayList<CGValue>()
    // Keyed on the SPECIFIC instantiated enum type (ToString), not the shared generic EnumDef
    // nodeId: all Option<X> instantiations share one EnumDef, so a nodeId key falsely blocks
    // classifying Option<Int> while Option<String> is mid-classification, leaving cgEnumTypeKind
    // UNKNOWN -> GenLLVMType bakes the i32 (else-branch) selector. Per-instantiated-type keying
    // only blocks genuine self-recursion, matching C++'s per-type cache (CGType.cpp:165-173).
    private let enumClassificationStack: HashSet<String> = HashSet<String>()
    private var diBuilder: Option<DIBuilder> = None
    private var incrementalGen: Option<IncrementalGen> = None
    // Faithful to C++ CGModule::delayGenTypeInfo (CGModule.h:316): concrete TypeInfo definitions are
    // queued here and drained iteratively by GenTypeInfo() rather than defined recursively inline, so a
    // recursive type (a field/type-arg referencing the type being defined) does not infinitely recurse.
    private let delayGenTypeInfo: ArrayList<CGType> = ArrayList<CGType>()
    // Faithful to C++ CGModule::delayGenTypeTemplate (CGModule.h:317): TypeTemplate definitions are
    // queued when their globals are first declared and drained before TypeInfo generation.
    private let delayGenTypeTemplate: ArrayList<CGType> = ArrayList<CGType>()

    public init(subCHIRPackage: SubCHIRPackage, cgPkgCtx: CGPkgContext,
        llvmContext!: LLVMContextHandle = LLVMContextHandle.Create()) {
        cgCtx = CGContext(subCHIRPackage, cgPkgCtx, llvmContext: llvmContext)
        try {
        let moduleName = "${subCHIRPackage.subCHIRPackageIdx}-" + cgPkgCtx.GetCurrentPkgName()
        let moduleHandle = LLVMModuleHandle.Create(moduleName, cgCtx.GetLLVMContext())
        module = moduleHandle
        InitModuleFlags(moduleHandle)
        moduleHandle.SetDataLayout(CGModule.GetDataLayoutString(
            cgCtx.GetCompileOptions().target, isLTO: cgCtx.GetCompileOptions().IsLTOEnabled()))
        moduleHandle.SetTargetTriple(CGModule.GetTargetTripleString(cgCtx.GetCompileOptions().target))
        InitDebugInfo()
        cffi = CreateCGCFFI()
        let arena = cgPkgCtx.arenaSymbols.pkg
        for (fn in subCHIRPackage.chirImportedInlineFuncs) {
            let owner = arena.FindFunctionId(fn).getOrThrow()
            importedArenaBodies[owner] = GetExecutableArenaBody(arena, fn).getOrThrow()
        }
        } catch (e: Exception) {
            try { Clear() } catch (_: Exception) { () }
            throw e
        }
    }

    func ValueFromProducer(rawVal: LLVMValueRef, cgType: CGType, isSRetArg: Bool): CGValue {
        return CGValue(rawVal, cgType, isSRetArg: isSRetArg)
    }

    public func TryGetArenaTypeLayout(id: ChirTypeId): Option<ArenaCGTypeLayout> {
        return GetArenaTypeLayouts().TryGetLayout(id)
    }

    public func GetArenaLLVMDeclarations(): ArenaCGModuleDeclarations {
        if (arenaLLVMDecls.isNone()) {
            let emitter = ArenaCGModuleDeclarations(GetArenaTypeLayouts(), module.getOrThrow(), cgCtx.GetCompileOptions(),
                parallel: cgCtx.IsCGParallelEnabled())
            emitter.extensionStarts = extensionDefStartIndices
            emitter.extensionMatches = extensionMatches
            arenaLLVMDecls = emitter
        }
        return arenaLLVMDecls.getOrThrow()
    }

    private func GetArenaTypeLayouts(): ArenaCGTypeLayouts {
        if (arenaTypeLayouts.isNone()) {
            let pkg = cgCtx.GetCGPkgContext()
            let declarations = if (pkg.handles.isSome()) {
                ArenaCGDeclarations(pkg.arenaDeclarations.pkg, localTypes: ArenaLocalInternPool(declarationTypes))
            } else { pkg.arenaDeclarations }
            arenaTypeLayouts = ArenaCGTypeLayouts(declarations, GetLLVMContext(),
                GetModuleTargetData(), cgCtx.GetCompileOptions().target, owner: cgCtx)
        }
        return arenaTypeLayouts.getOrThrow()
    }

    public func GetCGContext(): CGContext { return cgCtx }
    public func GetLLVMContext(): LLVMContextHandle { return cgCtx.GetLLVMContext() }
    public func GetCGCFFI(): CGCFFI { return cffi.getOrThrow() }
    public func CreateGhostCFuncArgValue(llvmValue: LLVMValueRef, ty: CGType): CGValue {
        let value = CGValue(llvmValue, ty)
        ghostCFuncArgValues.add(value)
        return value
    }

    // Mirror C++ CGModule::DelayGenTypeInfo (CGModule.h:287): queue a CGType whose TypeInfo global has
    // been declared but not yet defined.
    public func DelayGenTypeInfo(cgType: CGType): Unit {
        delayGenTypeInfo.add(cgType)
    }

    // Mirror C++ CGModule::DelayGenTypeTemplate (CGModule.h:291-293): queue a CGType whose
    // TypeTemplate global has been declared but not yet defined.
    public func DelayGenTypeTemplate(cgType: CGType): Unit {
        delayGenTypeTemplate.add(cgType)
    }

    // Mirror C++ CGModule::GenTypeInfo (CGModule.cpp:124-130): drain the delayed-TypeInfo stack,
    // defining each queued type. Draining a type may enqueue further types (its fields/type args); the
    // loop runs until the stack is empty. LIFO to match C++ std::stack ordering.
    public func GenTypeInfo(): Unit {
        arenaLLVMDecls?.DrainTypeInfos()
        while (!delayGenTypeInfo.isEmpty()) {
            let cgType = delayGenTypeInfo.remove(at: delayGenTypeInfo.size - 1)
            cgType.GenTypeInfo()
        }
    }

    // Mirror C++ CGModule::GenTypeTemplate (CGModule.cpp:132-138): drain the delayed-TypeTemplate
    // stack. Defining a TypeTemplate can enqueue TypeInfos via field/super callback generation; those
    // are intentionally drained by the following GenTypeInfo stage.
    public func GenTypeTemplate(): Unit {
        while (!delayGenTypeTemplate.isEmpty()) {
            let cgType = delayGenTypeTemplate.remove(at: delayGenTypeTemplate.size - 1)
            cgType.GenTypeTemplate()
        }
    }

    // Mirrors CGModule.cpp:141-152.
    public func InitIncrementalGen(): Bool {
        CJC_ASSERT(cgCtx.GetCGPkgContext().IsIncrementEnabled())
        let generator = IncrementalGen(cgCtx.IsCGParallelEnabled())
        incrementalGen = generator
        let moduleHandle = module.getOrThrow()
        let cachePath = cgCtx.GetCompileOptions().GenerateCachedPathNameForCodeGen(
            moduleHandle.GetSourceFileName(), "_cache.bc")
        return generator.Init(cachePath, cgCtx.GetLLVMContext())
    }

    // Mirrors CGModule.cpp:154-190.
    public func GenIncremental(): Unit {
        let option = cgCtx.GetCompileOptions()
        let incrementEnabled = cgCtx.GetCGPkgContext().IsIncrementEnabled()
        if (!incrementEnabled && !option.enIncrementalCompilation) {
            return
        }
        GenCodeGenAddedMetadata()
        if (incrementEnabled) {
            let generator = incrementalGen.getOrThrow()
            if (!Verify()) {
                InternalError("Incremental part failed to be compiled")
            }
            let moduleHandle = module.getOrThrow()
            if (option.NeedDumpIRToFile()) {
                let dumpPath = GenDumpPath(option.output, cgCtx.GetCurrentPkgName(), "Incre",
                    moduleHandle.GetSourceFileName(), "incre.ll")
                DumpIR(moduleHandle, dumpPath)
            }
            let releasedModule = ReleaseLLVMModule().getOrThrow()
            let newModule = generator.LinkModules(releasedModule,
                cachedMangles: cgCtx.GetCachedMangleMap())
            for (name in generator.GetIncrLLVMUsedNames()) {
                GetCGContext().AddLLVMUsedVars(name)
            }
            for (name in generator.GetIncrCachedStaticGINames()) {
                GetCGContext().RegisterStaticGIName(name)
            }
            ResetLLVMModule(newModule)
        }

        let moduleHandle = module.getOrThrow()
        if (option.enIncrementalCompilation) {
            let cachePath = option.GenerateCachedPathNameForCodeGen(
                moduleHandle.GetSourceFileName(), "_cache.bc")
            let _ = SaveToBitcodeFile(moduleHandle, cachePath)
        }
        EraseNamedMetadata(moduleHandle, "CodeGenAddedForIncr")
        EraseNamedMetadata(moduleHandle, "StaticGenericTIsForIncr")
    }

    // Mirrors CGModule.cpp:192-214.
    public func GenCodeGenAddedMetadata(): Unit {
        let moduleHandle = module.getOrThrow()
        let context = GetLLVMContext()
        let codegenAddedFuncsOrVars = GetCGContext().GetCodeGenAddedFuncsOrVars()
        let _ = LLVMGetOrInsertNamedMetadata(moduleHandle, "CodeGenAddedForIncr")
        for ((key, names) in codegenAddedFuncsOrVars) {
            let operands = ArrayList<String>()
            operands.add(key)
            for (name in names) {
                operands.add(name)
            }
            LLVMAddNamedMetadataOperand(moduleHandle, "CodeGenAddedForIncr",
                LLVMCreateMDTupleFromStrings(context, operands))
        }
        let _ = LLVMGetOrInsertNamedMetadata(moduleHandle, "StaticGenericTIsForIncr")
        for (name in GetCGContext().GetStaticGINames()) {
            LLVMAddNamedMetadataOperand(moduleHandle, "StaticGenericTIsForIncr",
                LLVMCreateMDTupleFromString(context, name))
        }
    }

    private func EraseNamedMetadata(moduleHandle: LLVMModuleHandle, name: String): Unit {
        if (LLVMGetNamedMetadata(moduleHandle, name).isNull()) {
            return
        }
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            unsafe { LLVMSelfhostNamedMetadataEraseFromParent(moduleHandle.raw,
                nameCString.value, UInt32(name.size)) }
        }
    }

    public func OwnsCustomTypeDef(def: CustomTypeDef): Bool {
        return cgCtx.GetSubCHIRPackage().OwnsCustomDef(def)
    }

    public func OwnsTypeTemplateName(name: String): Bool {
        return cgCtx.GetSubCHIRPackage().OwnsTypeTemplateName(name)
    }

    public func GetLLVMModule(): Option<LLVMModuleHandle> {
        return module
    }

    public func GenerateTypeNameConstantString(typeMangledName: String, isWeakODR: Bool,
        qualifiedName!: String = ""): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 0u32) }
        let moduleHandle = module ?? return unsafe { LLVMConstNull(i8PtrType) }
        return LLVMTypeNameString(moduleHandle, GetLLVMContext(), typeMangledName, isWeakODR, qualifiedName)
    }

    private func GeneratePrivateUnnamedAddrConstant(name: String, constVal: LLVMValueRef): LLVMValueRef {
        let moduleHandle = module ?? return LLVMNullValue()
        let constantType = unsafe { LLVMTypeOf(constVal) }
        var result = LLVMNullValue()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            if (result.isNull()) {
                result = unsafe { LLVMAddGlobal(moduleHandle.raw, constantType, nameCString.value) }
            }
        }
        if (!unsafe { LLVMGetInitializer(result) }.isNull()) { return result }
        unsafe {
            LLVMSetGlobalConstant(result, 1)
            LLVMSetUnnamedAddress(result, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
            LLVMSetAlignment(result, GetPrefTypeAlignment(constantType))
            LLVMSetInitializer(result, constVal)
        }
        AddLinkageTypeMetadata(result, LLVMLinkage.Private, false)
        return result
    }

    public func GetOrCreateGlobalVariable(constVal: LLVMValueRef, gvContent: String, isTuple: Bool): LLVMValueRef {
        let baseName = if (isTuple) { GetConstantTupleName(gvContent) } else { GetConstantArrayName(gvContent) }
        var name = baseName
        var collisionId: UIntNative = 1
        while (true) {
            let moduleHandle = module ?? return LLVMNullValue()
            var namedValue = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                namedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (namedValue.isNull()) {
                    namedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                }
                if (namedValue.isNull()) {
                    namedValue = unsafe {
                        LLVMGetNamedGlobalAlias(moduleHandle.raw, nameCString.value, UIntNative(name.size))
                    }
                }
                if (namedValue.isNull()) {
                    namedValue = unsafe {
                        LLVMGetNamedGlobalIFunc(moduleHandle.raw, nameCString.value, UIntNative(name.size))
                    }
                }
            }
            if (namedValue.isNull()) {
                return GeneratePrivateUnnamedAddrConstant(name, constVal)
            }
            if (!unsafe { LLVMIsAGlobalVariable(namedValue) }.isNull()) {
                let initializer = unsafe { LLVMGetInitializer(namedValue) }
                if (!initializer.isNull() && initializer.toUIntNative() == constVal.toUIntNative()) {
                    return namedValue
                }
            }
            name = baseName + "." + collisionId.toString()
            collisionId++
        }
        return LLVMNullValue()
    }

    func EnumConstructorParams(ty: EnumType, index: Int64): ArrayList<Type> {
        let pkg = cgCtx.GetCGPkgContext()
        if (useArenaDeclarations && pkg.handles.isSome()) {
            let decls = GetArenaTypeLayouts().declarations
            let def = decls.DefinitionOf(ArenaTypeId(ty))
            let ctor = decls.ConstructorAt(def.constructors, UInt32(index))
            let source = (pkg.arenaSymbols.TypeAt(ctor.signature) as FuncType).getOrThrow()
            if (def.genericParams.len == 0) { return source.GetParamTypes() }
            let args = ty.GetTypeArgsRef()
            let substitutions = HashMap<GenericType, Type>()
            for (i in 0..def.genericParams.len) {
                let id = decls.types.DeclarationIdAt(def.genericParams, i)
                substitutions[(pkg.arenaSymbols.TypeAt(id) as GenericType).getOrThrow()] = args[Int64(i)]
            }
            let signature = ReplaceRawGenericArgType(source, substitutions, cgCtx.GetCHIRBuilder())
            return (signature as FuncType).getOrThrow().GetParamTypes()
        }
        return ty.GetConstructorInfos(cgCtx.GetCHIRBuilder())[index].funcType.getOrThrow().GetParamTypes()
    }

    func EnumConstructorFactory(ty: EnumType, index: Int64): String {
        let pkg = cgCtx.GetCGPkgContext()
        if (useArenaDeclarations && pkg.handles.isSome()) {
            let decls = GetArenaTypeLayouts().declarations
            let def = decls.DefinitionOf(ArenaTypeId(ty))
            let id = decls.types.DeclarationIdAt(def.constructors, UInt32(index))
            return decls.pkg.ConstructorAnnotationFactory(id)
        }
        return ty.GetEnumDef().GetCtors()[index].annoInfo.GetAnnoFactoryFuncMangledName()
    }

    public func GetEnumCaseClassName(chirEnumType: EnumType, ctorIndex: Int64): String {
        if (useArenaDeclarations) {
            return ArenaCGTypeUse(GetArenaTypeLayouts().declarations, ArenaTypeId(chirEnumType)).EnumCaseName(ctorIndex)
        }
        let enumDef = chirEnumType.GetEnumDef()
        var name = enumDef.GetPackageName() + ":" + GetCustomTypeDefIdentifier(enumDef) + ":" + ctorIndex.toString()
        if (!CGType.GetOrCreate(this, chirEnumType).IsDynamicGI() && !chirEnumType.GetTypeArgs().isEmpty()) {
            name += "<" + GetTypeArgsQualifiedName(chirEnumType.GetTypeArgs()) + ">"
        }
        return name
    }

    public func GetOrCreateEnumCtorTIOrTT(chirEnumType: EnumType, ctorIndex: Int64): LLVMValueRef {
        let isTT = CGType.GetOrCreate(this, chirEnumType).IsDynamicGI()
        let className = GetEnumCaseClassName(chirEnumType, ctorIndex) + if (isTT) { ".tt" } else { ".ti" }
        let globalType = if (isTT) {
            CGType.GetOrCreateTypeTemplateType(cgCtx.GetLLVMContext())
        } else {
            CGType.GetOrCreateTypeInfoType(cgCtx.GetLLVMContext())
        }
        if (let Some(moduleHandle) <- module) {
            var global = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(className) }.asResource()) {
                global = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (global.isNull()) {
                    global = unsafe { LLVMAddGlobal(moduleHandle.raw, globalType, nameCString.value) }
                    EnumCtorTIOrTTGenerator(this, chirEnumType, ctorIndex).Emit()
                }
            }
            return global
        }
        return LLVMNullValue()
    }

    public func ReleaseLLVMModule(): Option<LLVMModuleHandle> {
        FinalizeDebugInfo()
        let released = module
        module = None
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
        if (let Some(moduleHandle) <- released) {
            moduleHandle.EnableContextDisposalOnClose()
        }
        return released
    }

    public func ResetLLVMModule(newModule: LLVMModuleHandle): Unit {
        if (let Some(oldModule) <- module) {
            oldModule.close()
        }
        module = newModule
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
    }

    public func Clear(): Unit {
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
        var failure: Option<Exception> = None
        try {
            FinalizeDebugInfo()
        } catch (e: Exception) {
            failure = Some(e)
        }
        try {
        if (let Some(moduleHandle) <- module) {
            moduleHandle.close()
            module = None
        }
        functions.clear()
        globalVariables.clear()
        localValueMapping.clear()
        importedArenaBodies.clear()
        linkNameUsedInMeta.clear()
        linkNameUsedInMetaHasNul = false
        externalExtensionDefs.clear()
        nonExternalExtensionDefs.clear()
        extensionDefStartIndices.clear()
        extensionMatches.clear()
        extensionDefInterfaces.clear()
        cffi = None
        ghostCFuncArgValues.clear()
        enumClassificationStack.clear()
        cgCtx.Clear()
        } catch (e: Exception) {
            if (failure.isNone()) { failure = Some(e) }
        } finally {
            try {
                cgCtx.GetLLVMContext().close()
            } catch (e: Exception) {
                if (failure.isNone()) { failure = Some(e) }
            }
        }
        if (let Some(e) <- failure) { throw e }
    }

    public func GetOrInsertCGFunction(chirValue: Value, forWrapper!: Bool = false,
        forWithTIWrapper!: Bool = false): CGFunction {
        if (let Some(mapped) <- localValueMapping.get(chirValue)) {
            return (mapped as CGFunction).getOrThrow()
        }
        if (useArenaDeclarations && let Some(fn) <- (chirValue as Function) &&
            let Some(id) <- declarationTypes.BoundFunction(fn)) {
            var row = declarationTypes.ReadFunction(id)
            let name = declarationTypes.strings.Lookup(fn.GetIdentifier()) ?? ARENA_INVALID_ID
            if (name != row.name) {
                // Coalesced imports retain the operand's specialized ABI.
                row.signature = ArenaTypeId(fn.GetType().getOrThrow())
                row.sourceSignature = fn.GetOverrideSrcFuncType().map({ ty => ArenaTypeId(ty) }) ?? ARENA_INVALID_ID
                let (low, high) = fn.GetAttributeWords()
                row.attrBits = low
                row.attrHigh = high
                row.defined = false
            }
            // Legacy package importers can supply a declaration directory without a wire sidecar.
            let fromShell = cgCtx.GetCGPkgContext().handles.isNone() || name != row.name
            let linkage: Option<BasicLinkage> = if (fromShell) { Some(fn.GetLinkTypeInfo()) } else { None }
            let wrapped: Option<Bool> = if (fromShell) { Some(fn.GetWrappedRawMethod().isSome()) } else { None }
            let (raw, sig) = GetArenaLLVMDeclarations().DeclareFunction(id, row, name, forWrapper, forWithTIWrapper,
                referenceLinkage: linkage, referenceWrapped: wrapped) ??
                throw IllegalStateException("missing arena function signature for " + fn.GetIdentifier())
            let extra = TypeExtraInfo()
            extra.forWrapper = forWrapper
            extra.forWithTIWrapper = forWithTIWrapper
            let ty = CGFunctionType(this, cgCtx, fn, extra)
            let llvmSignature = unsafe { LLVMGlobalGetValueType(raw) }
            ty.BindDeclaredSignature(sig, llvmSignature)
            if (let Some(abi) <- sig.cABI && let Some(adapter) <- (GetCGCFFI() as LinuxCJNativeCGCFFI)) {
                adapter.RememberArenaSignature(fn.GetFuncType().getOrThrow(), abi, llvmSignature)
            }
            let function = CGFunction(raw, ty, fn, this, declared: true)
            AddGenericParamMappings(raw, function, fn, ty)
            functions[raw.toUIntNative()] = function
            localValueMapping[fn] = function
            arenaFunctionCount++
            return function
        }
        legacyDeclCount++
        let name = GetCodeGenGlobalName(chirValue)
        let cgFuncType = CGType.GetOrCreateWithNode(this, chirValue, allowBasePtr: true,
            forWrapper: forWrapper, forWithTIWrapper: forWithTIWrapper)
        let functionType = if (let Some(chirType) <- chirValue.GetType()) {
            if (let Some(funcTy) <- (chirType as FuncType)) {
                if (funcTy.IsCFunc()) {
                    GetCGCFFI().GetCFuncType(funcTy)
                } else if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
                    functionCGType.GetLLVMFunctionType()
                } else {
                    cgFuncType.GetLLVMType()
                }
            } else if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
                functionCGType.GetLLVMFunctionType()
            } else {
                cgFuncType.GetLLVMType()
            }
        } else if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
            functionCGType.GetLLVMFunctionType()
        } else {
            cgFuncType.GetLLVMType()
        }
        let rawFunction = if (let Some(moduleHandle) <- module) {
            GetOrInsertFunctionDeclaration(moduleHandle, name, functionType)
        } else {
            LLVMNullValue()
        }
        if (forWrapper) {
            AddFnAttr(rawFunction, "wrapper")
        }
        if (forWithTIWrapper) {
            AddFnAttr(rawFunction, THIS_PARAM_HAS_TI_ATTR)
        }
        if (chirValue.TestAttr(Attribute.NO_INLINE)) {
            AddFnAttr(rawFunction, "noinline")
        }
        // Declarations too: a split module may only call another module's copy.
        if (let Some(throwBoundary) <- (chirValue as Function)) {
            if (IsColdNoReturnSignature(throwBoundary.TestAttr(Attribute.NO_INLINE),
                throwBoundary.TestAttr(Attribute.FOREIGN), throwBoundary.GetReturnType())) {
                AddFnAttr(rawFunction, "noreturn")
                AddFnAttr(rawFunction, "cold")
            }
        }
        if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
            if (functionCGType.ReceiverHasBasePtr()) {
                AddFnStringAttr(rawFunction, STRUCT_MUT_FUNC_ATTR)
                AddFnStringAttr(rawFunction, THIS_PARAM_HAS_BP)
            }
        }
        let chirFunc = (chirValue as Function).getOrThrow()
        let chirLinkage = chirFunc.GetLinkTypeInfo()
        let hasBody = HasFunctionBody(chirFunc)
        if (hasBody) {
            let markByMD = cgCtx.IsCGParallelEnabled() && !IsCHIRWrapper(chirValue.GetIdentifierWithoutPrefix())
            AddLinkageTypeMetadata(rawFunction, CHIRLinkage2LLVMLinkage(chirLinkage), markByMD)
        } else if (chirLinkage == Linkage.EXTERNAL_WEAK) {
            unsafe { LLVMSetLinkage(rawFunction, LLVMLinkageValue(LLVMLinkage.ExternalWeak)) }
        }
        let cgFunc = CGFunction(rawFunction, cgFuncType, chirValue, this)
        AddGenericParamMappings(rawFunction, cgFunc, chirValue, cgFuncType)
        if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
            if (let Some(thisTypeInfoIndex) <- functionCGType.GetThisTypeInfoIndex()) {
                let thisTypeInfoArg = unsafe { LLVMGetParam(rawFunction, UInt32(thisTypeInfoIndex)) }
                try (nameCString = unsafe { LibC.mallocCString("thisTI") }.asResource()) {
                    unsafe { LLVMSetValueName2(thisTypeInfoArg, nameCString.value, UIntNative("thisTI".size)) }
                }
            }
        }
        if (hasBody && chirFunc.IsCFunc()) {
            SetCFFIStub(chirFunc.IsCFFIWrapper(), chirFunc.GetIdentifier(), rawFunction)
        }
        ApplyFunctionABIAttributes(rawFunction, chirValue, cgFuncType)
        MaybeSetCangjieGC(rawFunction, chirFunc, hasBody)
        if (let Some(chirType) <- chirValue.GetType()) {
            if (let Some(funcType) <- (chirType as FuncType)) {
                if (!funcType.IsCFunc()) {
                    if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
                        functionCGType.SetAggregateParamAttributes(rawFunction)
                        let realArgIndices = functionCGType.GetRealArgIndices()
                        let chirParamTypes = funcType.GetParamTypes()
                        var idx: Int64 = 0
                        while (idx < chirParamTypes.size) {
                            if (chirParamTypes[idx].IsStruct()) {
                                AddParamAttr(rawFunction, UInt32(realArgIndices[idx]), "readonly")
                                AddParamAttr(rawFunction, UInt32(realArgIndices[idx]), "nocapture")
                            }
                            idx++
                        }
                    }
                }
            }
        }
        if (chirValue.TestAttr(Attribute.NO_SIDE_EFFECT)) {
            AddFnAttr(rawFunction, "nounwind")
            AddFnAttr(rawFunction, "readonly")
            AddFnAttr(rawFunction, "willreturn")
        }
        functions[rawFunction.toUIntNative()] = cgFunc
        localValueMapping[chirValue] = cgFunc
        return cgFunc
    }

    private func AddGenericParamMappings(rawFunction: LLVMValueRef, cgFunc: CGFunction, chirValue: Value,
        cgType: CGType): Unit {
        let fn = (chirValue as Function) ?? return
        let functionType = (cgType as CGFunctionType) ?? return
        let _ = functionType.GetLLVMFunctionType()
        for ((genericTy, paramIdx) in functionType.GetGenericParamIndicesMap()) {
            let typeInfoParam = unsafe { LLVMGetParam(rawFunction, UInt32(paramIdx)) }
            let typeInfoName = "ti." + genericTy.GetSrcCodeIdentifier()
            try (nameCString = unsafe { LibC.mallocCString(typeInfoName) }.asResource()) {
                unsafe { LLVMSetValueName2(typeInfoParam, nameCString.value, UIntNative(typeInfoName.size)) }
            }
            AddGenericParamMapping(cgFunc, genericTy, { _: IRBuilder2 => typeInfoParam })
        }
        if (let Some(outerInfoIndex) <- functionType.GetOuterTypeInfoIndex()) {
            if (fn.IsInExtend()) {
                let extendDef = (fn.GetParentCustomTypeDef().getOrThrow() as ExtendDef).getOrThrow()
                let outerTypeInfo = unsafe { LLVMGetParam(rawFunction, UInt32(outerInfoIndex)) }
                AddExtendGenericParamMappings(cgFunc, extendDef, outerTypeInfo)
            }
            AddOuterGenericParamMappings(rawFunction, cgFunc, fn, outerInfoIndex)
        }
    }

    private func AddGenericParamMapping(cgFunc: CGFunction, genericTy: GenericType,
        provider: (IRBuilder2) -> LLVMValueRef): Unit {
        if (cgFunc.genericParamsMap.contains(genericTy.objectId)) {
            return
        }
        cgFunc.genericParamsMap[genericTy.objectId] = provider
        cgFunc.genericParamsNameMap[genericTy.ToString()] = provider
        cgFunc.genericParamsNameMap[genericTy.GetIdentifier()] = provider
        cgFunc.genericParamsNameMap[genericTy.GetSrcCodeIdentifier()] = provider
    }

    private func AddOuterGenericParamMappings(rawFunction: LLVMValueRef, cgFunc: CGFunction, fn: Function,
        outerInfoIndex: Int64): Unit {
        let parentDef = fn.GetParentCustomTypeDef() ?? return
        let outerTypeInfo = unsafe { LLVMGetParam(rawFunction, UInt32(outerInfoIndex)) }
        try (nameCString = unsafe { LibC.mallocCString("outerTI") }.asResource()) {
            unsafe { LLVMSetValueName2(outerTypeInfo, nameCString.value, UIntNative("outerTI".size)) }
        }
        let extendDefOpt = parentDef as ExtendDef
        if (!parentDef.GetGenericTypeParams().isEmpty()) {
            let parentTy = if (let Some(extendDef) <- extendDefOpt) {
                extendDef.GetExtendedType()
            } else {
                parentDef.GetType()
            }
            if (let Some(parentTyValue) <- parentTy) {
                if (!cgFunc.genericParamsMap.contains(parentTyValue.objectId)) {
                    cgFunc.genericParamsMap[parentTyValue.objectId] = { _: IRBuilder2 => outerTypeInfo }
                    cgFunc.genericParamsNameMap[parentTyValue.ToString()] = { _: IRBuilder2 => outerTypeInfo }
                }
            }
        }
        var idx: Int64 = 0
        for (genericTy in parentDef.GetGenericTypeParams()) {
            let capturedIdx = idx
            if (!cgFunc.genericParamsMap.contains(genericTy.objectId)) {
                AddGenericParamMapping(cgFunc, genericTy, {
                    irBuilder: IRBuilder2 => irBuilder.GetTypeInfoFromTypeInfoArgs(outerTypeInfo, capturedIdx)
                })
            }
            idx++
        }
    }

    private func AddExtendGenericParamMappings(cgFunc: CGFunction, extendDef: ExtendDef,
        outerTypeInfo: LLVMValueRef): Unit {
        let extendedTy = extendDef.GetExtendedType() ??
            throw IllegalStateException("extend function has no extended type: " + extendDef.GetIdentifier())
        for (genericTy in extendDef.GetGenericTypeParams()) {
            let path = ArrayList<Int64>()
            if (!CollectGenericTypeInfoPath(extendedTy, genericTy, path)) {
                throw IllegalStateException("extend generic type is not reachable from extended type: " +
                    genericTy.ToString())
            }
            let capturedPath = CopyTypeInfoPath(path)
            AddGenericParamMapping(cgFunc, genericTy, {
                irBuilder: IRBuilder2 =>
                if (capturedPath.isEmpty()) {
                    outerTypeInfo
                } else {
                    LoadTypeInfoWithPath(irBuilder, outerTypeInfo, capturedPath)
                }
            })
        }
    }

    private func CollectGenericTypeInfoPath(srcTy: Type, genericTy: GenericType, path: ArrayList<Int64>): Bool {
        let baseTy = srcTy.StripAllRefs()
        if (baseTy == genericTy) {
            return true
        }
        let typeArgs = baseTy.GetTypeArgs()
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            path.add(idx)
            if (CollectGenericTypeInfoPath(typeArgs[idx], genericTy, path)) {
                return true
            }
            path.remove(at: path.size - 1)
            idx++
        }
        return false
    }

    private func CopyTypeInfoPath(path: ArrayList<Int64>): ArrayList<Int64> {
        let out = ArrayList<Int64>()
        for (idx in path) {
            out.add(idx)
        }
        return out
    }

    private func LoadTypeInfoWithPath(irBuilder: IRBuilder2, rootTypeInfo: LLVMValueRef,
        path: ArrayList<Int64>): LLVMValueRef {
        var currentTypeInfo = rootTypeInfo
        for (idx in path) {
            currentTypeInfo = irBuilder.GetTypeInfoFromTypeInfoArgs(currentTypeInfo, idx)
        }
        return currentTypeInfo
    }

    public func GetOrInsertFunction(funcName: String, functionType: LLVMTypeRef): LLVMValueRef {
        if (let Some(moduleHandle) <- module) {
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(funcName) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                }
            }
            return result
        }
        return LLVMNullValue()
    }

    public func GetExceptionIntrinsicPersonality(): LLVMValueRef {
        let returnType = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let functionType = unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 1) }
        if (cgCtx.GetCompileOptions().target.IsMacOS()) {
            return GetOrInsertFunction(CJ_PERSONALITY_FUNC_NAME, functionType)
        }
        if (let Some(moduleHandle) <- module) {
            var result = LLVMNullValue()
            var created = false
            try (nameCString = unsafe { LibC.mallocCString(CJ_PERSONALITY_FUNC_NAME) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                    created = true
                }
            }
            if (created && !result.isNull()) {
                AddLinkageTypeMetadata(result, LLVMLinkage.Private, false)
                try (entryBuilder = IRBuilder2(this)) {
                    let entryBlock = entryBuilder.CreateEntryBasicBlock(result, "entry")
                    try (personalityBuilder = IRBuilder2(this, entryBlock)) {
                        _ = personalityBuilder.CreateRet(unsafe { LLVMConstInt(returnType, 0u64, 0) })
                    }
                }
            }
            return result
        }
        return LLVMNullValue()
    }

    public func SetExceptionIntrinsicPersonality(rawFunction: LLVMValueRef): Unit {
        if (rawFunction.isNull()) {
            return
        }
        let personality = GetExceptionIntrinsicPersonality()
        if (!personality.isNull()) {
            unsafe { LLVMSetPersonalityFn(rawFunction, personality) }
        }
    }

    public func HasPersonalityFunction(rawFunction: LLVMValueRef): Bool {
        return !rawFunction.isNull() && unsafe { LLVMHasPersonalityFn(rawFunction) } != 0
    }

    public func GetPersonalityFunction(rawFunction: LLVMValueRef): LLVMValueRef {
        if (rawFunction.isNull() || !HasPersonalityFunction(rawFunction)) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetPersonalityFn(rawFunction) }
    }

    private func HasFunctionBody(fn: Function): Bool {
        let context = cgCtx.GetCGPkgContext()
        // A split module can declare a definition after its owner releases the body.
        let id = context.arenaSymbols.pkg.FindFunctionId(fn) ?? return false
        return context.IsArenaDefinition(id) || GetFrozenBody(fn).isSome()
    }

    private func MaybeAttachExceptionPersonality(rawFunction: LLVMValueRef, fn: Function): Unit {
        if (rawFunction.isNull() || fn.TestAttr(Attribute.FOREIGN) || fn.TestAttr(Attribute.IMPORTED) ||
            fn.IsCFFIWrapper()) { return }
        if (let Some(body) <- ActiveArenaBody(fn)) {
            // Landing pads require the personality. Keep the legacy personality
            // on ordinary definitions too, even when they have no handlers.
            let reader = body.reader
            if (!reader.Types().ReadFunction(reader.FunctionId()).defined && !body.hasLandingPad) { return }
        } else if (!HasFunctionBody(fn)) { return }
        SetExceptionIntrinsicPersonality(rawFunction)
    }

    private func MaybeSetCangjieGC(rawFunction: LLVMValueRef, fn: Function, hasBody: Bool): Unit {
        if (rawFunction.isNull()) { return }
        if (hasBody && !fn.IsCFFIWrapper()) {
            SetCangjieGC(rawFunction)
        } else if (let Some(ty) <- fn.GetFuncType() && !ty.IsCFunc()) {
            SetCangjieGC(rawFunction)
        }
    }

    private func ApplyFunctionABIAttributes(rawFunction: LLVMValueRef, chirValue: Value, cgFuncType: CGType): Unit {
        if (rawFunction.isNull()) {
            return
        }
        if (let Some(functionCGType) <- (cgFuncType as CGFunctionType)) {
            if (functionCGType.ReceiverHasBasePtr()) {
                AddFnStringAttr(rawFunction, STRUCT_MUT_FUNC_ATTR)
                AddFnStringAttr(rawFunction, THIS_PARAM_HAS_BP)
            }
            if (let Some(chirType) <- chirValue.GetType()) {
                if (let Some(funcType) <- (chirType as FuncType)) {
                    if (funcType.IsCFunc()) {
                        GetCGCFFI().AddFunctionAttr(funcType, rawFunction)
                    }
                }
            }
        }
    }

    public func GetOrInsertGlobalVariable(chirGV: GlobalVar): CGValue {
        if (let Some(mappedValue) <- localValueMapping.get(chirGV)) {
            return mappedValue
        }
        let name = GetCodeGenGlobalName(chirGV)
        let chirType = if (let Some(valueType) <- chirGV.GetType()) {
            valueType
        } else {
            throw IllegalArgumentException("global variable has no CHIR type: " + name)
        }
        let cgType = CGType.GetOrCreate(this, chirType)
        if (useArenaDeclarations && let Some(id) <- declarationTypes.BoundGlobal(chirGV)) {
            var row = declarationTypes.ReadGlobal(id)
            let reference = declarationTypes.strings.Lookup(chirGV.GetIdentifier()) ?? ARENA_INVALID_ID
            if (reference != row.name) {
                row.typeId = ArenaTypeId(chirType)
                let (low, high) = chirGV.GetAttributeWords()
                row.attrBits = low
                row.attrHigh = high
            }
            let linkage: Option<BasicLinkage> = if (cgCtx.GetCGPkgContext().handles.isNone() || reference != row.name) {
                Some(chirGV.GetLinkTypeInfo())
            } else { None }
            let raw = GetArenaLLVMDeclarations().DeclareGlobal(id, row, reference, referenceLinkage: linkage) ??
                throw IllegalStateException("missing arena global layout for " + name)
            let value = CGValue(raw, cgType)
            globalVariables[name] = value
            localValueMapping[chirGV] = value
            arenaGlobalCount++
            return value
        }
        legacyDeclCount++
        let globalType = if (let Some(elementType) <- cgType.GetPointeeCGType()) {
            elementType.GetLLVMType()
        } else {
            cgType.GetLLVMType()
        }
        let rawGlobal = if (let Some(moduleHandle) <- module) {
            GetOrInsertLLVMGlobal(moduleHandle, name, globalType)
        } else {
            LLVMNullValue()
        }
        SetGlobalDeclAttributes(rawGlobal, chirGV.GetLinkTypeInfo(), !chirGV.TestAttr(Attribute.IMPORTED) ||
            chirGV.IsLocalConst(), cgCtx.IsCGParallelEnabled(), cgCtx.GetCompileOptions(), chirGV.TestAttr(Attribute.NON_RECOMPILE))
        let cgValue = CGValue(rawGlobal, cgType)
        globalVariables[name] = cgValue
        localValueMapping[chirGV] = cgValue
        return cgValue
    }

    func GetFrozenBody(fn: Function): Option<ChirFuncArena> {
        let symbols = cgCtx.GetCGPkgContext().arenaSymbols
        let id = symbols.pkg.FindFunctionId(fn) ?? return None
        if (let Some(body) <- importedArenaBodies.get(id)) { return body }
        return GetExecutableArenaBody(symbols.pkg, fn)
    }

    func ReleaseBorrowedArenaBody(owner: FuncId): Unit { importedArenaBodies.remove(owner) }

    func WithArenaBody<T>(fn: Function, reader: ChirFuncArena, emit: (ArenaEmitState) -> T): T {
        let previous = arenaBody
        if (let Some(active) <- previous && active.function.nodeId == fn.nodeId) { return emit(active) }
        let body = ArenaEmitState(reader, fn, cgCtx.GetCGPkgContext().arenaSymbols)
        arenaBody = Some(body)
        try {
            return emit(body)
        } finally {
            arenaBody = previous
        }
    }

    private func ActiveArenaBody(fn: Function): Option<ArenaEmitState> {
        if (let Some(body) <- arenaBody && body.function.nodeId == fn.nodeId) { return body }
        return None
    }

    func GetCodeGenBody(fn: Function): ArenaEmitState { ActiveArenaBody(fn).getOrThrow() }
    func GetCodeGenReturnValue(fn: Function): Option<ArenaVal> { GetCodeGenBody(fn).ReturnValue() }
    func GetCodeGenParameter(fn: Function, index: Int64): ArenaVal { GetCodeGenBody(fn).ParameterAt(index) }
    func GetCodeGenParamCount(fn: Function): Int64 {
        if (let Some(body) <- ActiveArenaBody(fn)) { return Int64(body.Root().paramLen) }
        if (let Some(id) <- declarationTypes.BoundFunction(fn)) {
            let signature = declarationTypes.ReadFunction(id).signature
            if (signature != ARENA_INVALID_ID) { return Int64(declarationTypes.ReadType(signature).argLen) - 1 }
        }
        return fn.GetNumOfParams()
    }

    func GetMappedValue(value: ArenaVal): Option<CGValue> { value.state.mappedValues[value.Index()] }
    func SetValuesToLoad(value: ArenaVal, ty: LLVMTypeRef, raw: LLVMValueRef): Unit {
        value.state.SetValueToLoad(value.Index(), (ty, raw))
    }
    func GetValuesToLoad(value: ArenaVal): Option<(LLVMTypeRef, LLVMValueRef)> {
        value.state.ValueToLoad(value.Index())
    }
    func SetBoxedValuesToLoad(value: ArenaVal, ty: LLVMTypeRef, raw: LLVMValueRef): Unit {
        value.state.SetBoxedValueToLoad(value.Index(), (ty, raw))
    }
    func GetBoxedValuesToLoad(value: ArenaVal): Option<(LLVMTypeRef, LLVMValueRef)> {
        value.state.BoxedValueToLoad(value.Index())
    }
    func SetOrUpdateMappedCGValue(value: ArenaVal, mapped: CGValue): Unit {
        value.state.mappedValues[value.Index()] = Some(mapped)
    }
    func GetMappedCGValue(value: ArenaVal): CGValue {
        if (let Some(mapped) <- GetMappedValue(value)) { return mapped }
        let mapped: CGValue = if (let Some(fn) <- value.AsFunction()) { GetOrInsertCGFunction(fn) }
            else if (let Some(global) <- value.AsGlobal()) { GetOrInsertGlobalVariable(global) }
            else { throw IllegalStateException("CHIR value does not dominate all uses") }
        SetOrUpdateMappedCGValue(value, mapped)
        return mapped
    }

    public func GetCGTypeForExpressionResult(valueType: Type, ownerExpr: ArenaExpr): CGType {
        if (ownerExpr.Kind() != ExprKind.TUPLE) {
            return CGType.GetOrCreate(this, valueType)
        }
        if (ShouldUseRefCGTypeForTupleExpressionResult(valueType)) {
            return CGType.GetOrCreate(this, cgCtx.GetCGPkgContext().GetCHIRBuilder().context.GetRefTy(valueType))
        }
        return CGType.GetOrCreate(this, valueType)
    }

    func SetOrUpdateMappedBB(block: BlockId, raw: LLVMBasicBlockRef): Unit {
        arenaBody.getOrThrow().mappedBlocks[Int64(block)] = if (raw.isNull()) { None } else { Some(raw) }
    }

    func GetMappedBB(block: BlockId): Option<LLVMBasicBlockRef> { arenaBody.getOrThrow().mappedBlocks[Int64(block)] }

    func CreateOrGetMappedBB(irBuilder: IRBuilder2, functionValue: LLVMValueRef, block: BlockId): LLVMBasicBlockRef {
        if (let Some(mapped) <- GetMappedBB(block)) { return mapped }
        let body = arenaBody.getOrThrow()
        let name = body.ValueAt(body.reader.ReadBlock(block).value).GetIdentifierWithoutPrefix()
        let raw = irBuilder.CreateBasicBlockAtEnd(functionValue, PREFIX_FOR_BB_NAME + name)
        SetOrUpdateMappedBB(block, raw)
        return raw
    }

    public func MapFunctionParameters(chirFunc: Function, cgFunc: CGFunction): Unit {
        let rawFunction = cgFunc.GetRawFunction()
        MaybeAttachExceptionPersonality(rawFunction, chirFunc)
        if (let Some(chirTy) <- chirFunc.GetType()) {
            if (let Some(funcTy) <- (chirTy as FuncType)) {
                if (funcTy.IsCFunc()) {
                    MapCFuncParameters(chirFunc, cgFunc, funcTy)
                    return
                }
            }
        }
        var idx: Int64 = 0
        while (idx < GetCodeGenParamCount(chirFunc)) {
            let param = GetCodeGenParameter(chirFunc, idx)
            let rawArg = cgFunc.GetArgByIndexFromCHIR(idx)
            var mappedArg = rawArg
            if (idx == 0) {
                if (let Some(fnType) <- cgFunc.GetCGFunctionType()) {
                    let withTIBody = HasAttributeAtIndex(cgFunc.GetRawFunction(), UInt32.Max,
                        THIS_PARAM_HAS_TI_ATTR)
                    if (fnType.ReceiverNeedsValueCopy() || (withTIBody && fnType.HasHeaderedValueReceiver())) {
                        let entry = GetCodeGenBody(chirFunc).Root().entry
                        try (builder = IRBuilder2(this)) {
                            builder.SetInsertCGFunction(cgFunc)
                            let block = CreateOrGetMappedBB(builder, cgFunc.GetRawFunction(), entry)
                            builder.SetInsertPoint(block)
                            if (withTIBody) {
                                // Preserve the copying entry's value semantics, including
                                // escaped methods. Keep the TI so this copy is a GC root.
                                mappedArg = builder.CreateReceiverCopyFromHeader(rawArg,
                                    DeRef(fnType.GetParamType(0).GetOriginal()))
                            } else {
                                let payload = builder.GetPayloadFromObject(rawArg)
                                let payloadType = fnType.GetParamType(0).GetLLVMType()
                                mappedArg = builder.CreateBitCast(payload, payloadType, name: "this.copy.payload")
                            }
                        }
                    }
                }
            }
            let paramCGType = FixedCGTypeOfFuncArg(this, param, mappedArg)
            let rawArgIdx = if (let Some(functionType) <- cgFunc.GetCGFunctionType()) {
                let realArgIndices = functionType.GetRealArgIndices()
                if (idx >= 0 && idx < realArgIndices.size) { realArgIndices[idx] } else if (cgFunc.IsSRet()) { idx + 1 } else { idx }
            } else if (cgFunc.IsSRet()) {
                idx + 1
            } else {
                idx
            }
            if (chirFunc.IsConstructor() && idx == 0) {
                AddParamAttr(cgFunc.GetRawFunction(), UInt32(rawArgIdx), "noalias")
            }
            if (paramCGType.IsStructPtrType() || paramCGType.IsVArrayPtrType()) {
                AddParamAttr(cgFunc.GetRawFunction(), UInt32(rawArgIdx), "noalias")
            }
            idx++
        }
    }

    private func MapCFuncParameters(chirFunc: Function, cgFunc: CGFunction, chirFuncTy: FuncType): Unit {
        if (GetCodeGenParamCount(chirFunc) == 0) {
            return
        }
        var builder: Option<IRBuilder2> = None
        var llvmArgIdx: UInt32 = 0u32
        if (HasAttributeAtIndex(cgFunc.GetRawFunction(), 1u32, "sret")) {
            llvmArgIdx++
        }
        var chirArgIdx: Int64 = 0
        while (chirArgIdx < GetCodeGenParamCount(chirFunc)) {
            let chirFuncArg = GetCodeGenParameter(chirFunc, chirArgIdx)
            let chirFuncArgTy = chirFuncArg.GetType().getOrThrow()
            var llvmValue = LLVMNullValue()
            if (IsZeroSizedTypeInC(this, chirFuncArgTy)) {
                let localBuilder = InitCFuncParamBuilder(builder, chirFunc, cgFunc)
                builder = localBuilder
                llvmValue = localBuilder.CreateEntryAlloca(CGType.GetOrCreate(this, chirFuncArgTy))
            } else {
                llvmValue = unsafe { LLVMGetParam(cgFunc.GetRawFunction(), llvmArgIdx) }
                let argIt = LLVMFuncArgIt(cgFunc.GetRawFunction(), llvmArgIdx)
                if (GetCGCFFI().NeedProcessParam(chirFuncTy, chirArgIdx)) {
                    let localBuilder = InitCFuncParamBuilder(builder, chirFunc, cgFunc)
                    builder = localBuilder
                    llvmValue = ProcessParamOnDemand(chirFuncArgTy, argIt, localBuilder)
                    llvmArgIdx = argIt.idx
                }
                llvmArgIdx++
            }
            FixedCGTypeOfFuncArg(this, chirFuncArg, llvmValue)
            chirArgIdx++
        }
        if (let Some(localBuilder) <- builder) {
            localBuilder.close()
        }
    }

    private func InitCFuncParamBuilder(builder: Option<IRBuilder2>, chirFunc: Function,
        cgFunc: CGFunction): IRBuilder2 {
        if (let Some(existing) <- builder) {
            return existing
        }
        let created = IRBuilder2(this)
        created.SetInsertCGFunction(cgFunc)
        let body = GetCodeGenBody(chirFunc)
        let chirEntryBB = body.Root().entry
        let name = body.ValueAt(body.reader.ReadBlock(chirEntryBB).value).GetIdentifierWithoutPrefix()
        let entryBB = created.CreateBasicBlockAtEnd(cgFunc.GetRawFunction(), "entry:" + name)
        created.SetInsertPoint(entryBB)
        SetOrUpdateMappedBB(chirEntryBB, entryBB)
        return created
    }

    private func ProcessParamOnDemand(chirParamTy: Type, arg: LLVMFuncArgIt,
        builder: IRBuilder2): LLVMValueRef {
        let cgType = CGType.GetOrCreate(this, chirParamTy)
        if (chirParamTy.IsVArray()) {
            return builder.CreateBitCast(arg.GetValue(), unsafe { LLVMPointerType(cgType.GetLLVMType(), 0u32) })
        }
        let place = builder.CreateEntryAlloca(cgType)
        GetCGCFFI().ProcessParam(chirParamTy, arg, place, builder)
        return place
    }

    public func EraseUselessInstsAndDeclarations(): Unit {
        EraseUselessInstsAndDeclarationsImpl(this)
    }

    public func EraseUselessGVAndFunctions(): Unit {
        EraseUselessGVAndFunctionsImpl(this)
    }

    public func Opt(): Unit {
        for ((_, cgFunction) in functions) {
            cgFunction.Opt()
        }
    }

    public func Verify(): Bool {
        if (let Some(moduleHandle) <- module) {
            let verifyResult = VerifyModule(moduleHandle)
            if (!verifyResult.message.isEmpty()) {
                eprintln(verifyResult.message)
            }
            return verifyResult.ok
        }
        return false
    }

    private func InitModuleFlags(moduleHandle: LLVMModuleHandle): Unit {
        AddUInt32ModuleFlag(moduleHandle.raw, "CJBC", 1u64)
        AddUInt32ModuleFlag(moduleHandle.raw, "Cangjie_OPT", 0u64)
        if (cgCtx.GetCompileOptions().target.IsMacOS()) {
            AddStringModuleFlag(moduleHandle.raw, "Cangjie_PACKAGE_ID",
                CGModule.NormalizePackageIdentifier(cgCtx.GetCurrentPkgName()))
        }
    }

    public func InitDebugInfo(): Unit {
        if (!cgCtx.IsLineInfoEnabled() && !cgCtx.GetCGPkgContext().IsIncrementEnabled() &&
            !cgCtx.GetCompileOptions().enIncrementalCompilation) {
            // GlobalVariableGenerator calls CreateGlobalVar unconditionally. Keep its
            // no-op receiver, without constructing any native LLVM debug state.
            diBuilder = DIBuilder.disabled
            return
        }
        if (let Some(moduleHandle) <- module) {
            AddUInt32ModuleFlag(moduleHandle.raw, "Debug Info Version",
                UInt64(unsafe { LLVMDebugMetadataVersion() }))
            AddUInt32ModuleFlag(moduleHandle.raw, "Dwarf Version", DWARF_VERSION)
            let builder = DIBuilder(this)
            builder.CreateCompileUnit(moduleHandle.name)
            builder.CreateNameSpace(cgCtx.GetCurrentPkgName())
            diBuilder = builder
        }
    }

    public func GetDIBuilder(): Option<DIBuilder> { return diBuilder }

    public func FinalizeDebugInfo(): Unit {
        if (let Some(builder) <- diBuilder) {
            builder.Finalize()
            diBuilder = None
        }
    }

    private func AddStringModuleFlag(moduleRef: LLVMModuleRef, key: String, value: String): Unit {
        try (keyCString = unsafe { LibC.mallocCString(key) }.asResource(),
            valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
            let metadata = unsafe {
                LLVMMDStringInContext2(GetLLVMContext().raw, valueCString.value, UIntNative(value.size))
            }
            unsafe {
                LLVMAddModuleFlag(moduleRef, LLVM_MODULE_FLAG_WARNING, keyCString.value,
                    UIntNative(key.size), metadata)
            }
        }
    }

    private func AddUInt32ModuleFlag(moduleRef: LLVMModuleRef, key: String, value: UInt64): Unit {
        let metadata = CreateUInt32Metadata(GetLLVMContext(), value)
        try (keyCString = unsafe { LibC.mallocCString(key) }.asResource()) {
            unsafe {
                LLVMAddModuleFlag(moduleRef, LLVM_MODULE_FLAG_WARNING, keyCString.value,
                    UIntNative(key.size), metadata)
            }
        }
    }

    public func GenerateUnitTypeValue(): LLVMValueRef {
        if (!cachedUnitTypeValue.isNull()) {
            return cachedUnitTypeValue
        }
        let unitType = CGType.GetUnitType(GetLLVMContext())
        if (let Some(moduleHandle) <- module) {
            var unitValue = LLVMNullValue()
            try (unitName = unsafe { LibC.mallocCString(UNIT_VAL_STR) }.asResource()) {
                unitValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, unitName.value) }
                if (unitValue.isNull()) {
                    unitValue = unsafe { LLVMAddGlobal(moduleHandle.raw, unitType, unitName.value) }
                    addAttribute(unitValue, CJGLOBAL_VALUE_ATTR)
                    unsafe { LLVMSetInitializer(unitValue, LLVMGetUndef(unitType)) }
                    // Local linkage must keep default visibility, otherwise the MinGW debug verifier asserts; only
                    // the WeakODR definition is hidden (upstream CGModule.cpp, cangjie_compiler !2301).
                    if (cgCtx.GetCompileOptions().target.IsMinGW()) {
                        AddLinkageTypeMetadata(unitValue, LLVMLinkage.Private, false)
                    } else {
                        AddLinkageTypeMetadata(unitValue, LLVMLinkage.WeakODR, false)
                        unsafe { LLVMSetVisibility(unitValue, 1) } // LLVMHiddenVisibility
                    }
                }
            }
            cachedUnitTypeValue = unitValue
            return unitValue
        }
        return unsafe { LLVMConstNull(unitType) }
    }

    public func GetModuleTargetData(): LLVMTargetDataHandle {
        if (let Some(cached) <- cachedTargetData) {
            return cached
        }
        if (let Some(moduleHandle) <- module) {
            let td = LLVMTargetDataHandle.FromModule(moduleHandle)
            cachedTargetData = Some(td)
            return td
        }
        return LLVMTargetDataHandle(LLVMNullTargetData(), owned: false)
    }

    public func CopyDataLayoutString(): String {
        return GetModuleTargetData().CopyStringRep()
    }

    public func GetPointerSize(addressSpace!: UInt32 = 0u32): UInt32 {
        return GetModuleTargetData().GetPointerSize(addressSpace: addressSpace)
    }

    public func GetIntPtrType(addressSpace!: UInt32 = 0u32): LLVMTypeRef {
        return GetModuleTargetData().GetIntPtrType(GetLLVMContext(), addressSpace: addressSpace)
    }

    public func GetTypeSize(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeAllocSize(codeGenType)
    }

    public func GetTypeSizeInBits(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeSizeInBits(codeGenType)
    }

    public func GetTypeStoreSize(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeStoreSize(codeGenType)
    }

    public func GetABITypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetABITypeAlignment(codeGenType)
    }

    public func GetCallFrameTypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetCallFrameTypeAlignment(codeGenType)
    }

    public func GetPrefTypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetPrefTypeAlignment(codeGenType)
    }

    public func GetPreferredAlignmentOfGlobal(globalVar: LLVMValueRef): UInt32 {
        return GetModuleTargetData().GetPreferredAlignmentOfGlobal(globalVar)
    }

    public func GetElementContainingOffset(structTy: LLVMTypeRef, offset: UInt64): UInt32 {
        return GetModuleTargetData().GetElementContainingOffset(structTy, offset)
    }

    public func GetOffsetOfElement(structTy: LLVMTypeRef, element: UInt32): UInt64 {
        return GetModuleTargetData().GetOffsetOfElement(structTy, element)
    }

    public func ClearLinkNameUsedInMeta(): Unit {
        linkNameUsedInMeta.clear()
        linkNameUsedInMetaHasNul = false
    }
    public func IsLinkNameUsedInMeta(linkageName: String): Bool {
        if (linkNameUsedInMeta.isEmpty()) {
            CollectLinkNameUsedInMeta()
        }
        return linkNameUsedInMeta.contains(linkageName)
    }
    public func GetLinkNamesUsedInMeta(): HashSet<String> {
        if (linkNameUsedInMeta.isEmpty()) {
            CollectLinkNameUsedInMeta()
        }
        return linkNameUsedInMeta
    }

    // Same result as strcmp of the NUL-terminated `linkageName` against every entry
    // (an entry compares up to its first NUL byte). Every entry is valid UTF-8, since
    // LLVMGetMDStringValue builds it with String.fromUtf8. Without NUL entries, a
    // match therefore means byte equality with a valid UTF-8 name, which is one hash
    // lookup. Names that are not valid UTF-8, or NUL entries, use the strcmp scan.
    public func IsLinkNameUsedInMetaCString(linkageName: CString): Bool {
        let names = GetLinkNamesUsedInMeta()
        if (linkageName.isNull()) {
            return false
        }
        let converted: Option<String> = if (linkNameUsedInMetaHasNul) {
            None
        } else {
            CGContext.CheckedString(linkageName)
        }
        return CGContext.ContainsCString(names, linkNameUsedInMetaHasNul, linkageName, converted)
    }

    // The collected link names and whether one of them has a NUL byte, for a caller that keeps
    // the result while it adds no module metadata. GetLinkNamesUsedInMeta collects again on
    // every query while the set is empty; holding this result collects an empty set once.
    public func GetLinkNamesUsedInMetaWithNulState(): (HashSet<String>, Bool) {
        let names = GetLinkNamesUsedInMeta()
        return (names, linkNameUsedInMetaHasNul)
    }

    private func CollectLinkNameUsedInMeta(): Unit {
        let moduleHandle = GetLLVMModule() ?? return
        let metaTypes: Array<String> = [
            METADATA_PKG,
            METADATA_TYPES,
            METADATA_TYPETEMPLATES,
            METADATA_PRIMITIVE_TYPES,
            METADATA_PRIMITIVE_TYPETEMPLATES,
            METADATA_GLOBAL_VAR,
            METADATA_FUNCTIONS]
        for (metaType in metaTypes) {
            CollectLinkNameUsedInMeta(LLVMGetNamedMetadataOperandValues(moduleHandle, metaType))
        }
    }

    private func CollectLinkNameUsedInMeta(operands: ArrayList<LLVMValueRef>): Unit {
        let visited = HashSet<UIntNative>()
        let queue = ArrayList<LLVMValueRef>()
        for (operand in operands) {
            if (!operand.isNull()) {
                visited.add(operand.toUIntNative())
                queue.add(operand)
            }
        }
        var idx: Int64 = 0
        while (idx < queue.size) {
            let front = queue[idx]
            idx++
            if (let Some(metaString) <- LLVMGetMDStringValue(front)) {
                linkNameUsedInMeta.add(metaString)
                if (metaString.indexOf(0u8).isSome()) {
                    linkNameUsedInMetaHasNul = true
                }
                continue
            }
            for (operand in LLVMGetMDNodeOperands(front)) {
                if (!operand.isNull() && !visited.contains(operand.toUIntNative())) {
                    visited.add(operand.toUIntNative())
                    queue.add(operand)
                }
            }
        }
    }
    public func AddNonExternalExtensionDef(extensionDef: LLVMValueRef): Unit { nonExternalExtensionDefs.add(extensionDef) }
    public func AddExternalExtensionDef(extensionDef: LLVMValueRef): Unit { externalExtensionDefs.add(extensionDef) }
    public func GetNonExternalExtensionDefs(): ArrayList<LLVMValueRef> { return nonExternalExtensionDefs }
    public func GetExternalExtensionDefs(): ArrayList<LLVMValueRef> { return externalExtensionDefs }
    public func GetNonExternalExtensionDefsNum(): Int64 { return nonExternalExtensionDefs.size }

    public func RegisterExtensionDefStart(chirTy: Type, startIdx: Int64): Unit {
        extensionDefStartIndices[CGType.GetRuntimeTypeName(chirTy.StripAllRefs())] = startIdx
    }

    public func GetExtensionDefStart(chirTy: Type): Option<Int64> {
        return extensionDefStartIndices.get(CGType.GetRuntimeTypeName(chirTy.StripAllRefs()))
    }

    public func RegisterExtensionDefInterfaces(chirTy: Type, interfaces: ArrayList<MTableInterfaceInfo>): Unit {
        let copied = ArrayList<MTableInterfaceInfo>()
        for (interfaceInfo in interfaces) {
            copied.add(interfaceInfo)
        }
        let key = CGType.GetRuntimeTypeName(chirTy.StripAllRefs())
        extensionDefInterfaces[key] = copied
        extensionMatches[key] = Array<Bool>(interfaces.size, { i =>
            chirTy.GetTypeArgs().isEmpty() || (interfaces[i].candidateTy.map({ ty => IsEqualOrInstantiatedTypeOf(chirTy, ty) }) ?? true)
        })
    }

    public func GetExtensionDefInterfaces(chirTy: Type): ArrayList<MTableInterfaceInfo> {
        let out = ArrayList<MTableInterfaceInfo>()
        if (let Some(interfaces) <- extensionDefInterfaces.get(CGType.GetRuntimeTypeName(chirTy.StripAllRefs()))) {
            for (interfaceInfo in interfaces) {
                out.add(interfaceInfo)
            }
        }
        return out
    }

    public func EnterEnumClassification(typeKey: String): Bool {
        if (enumClassificationStack.contains(typeKey)) {
            return false
        }
        enumClassificationStack.add(typeKey)
        return true
    }

    public func ExitEnumClassification(typeKey: String): Unit {
        enumClassificationStack.remove(typeKey)
    }

    public func IsEnumClassificationActive(typeKey: String): Bool {
        return enumClassificationStack.contains(typeKey)
    }

    private func CreateCGCFFI(): CGCFFI {
        let target = cgCtx.GetCompileOptions().target
        if (target.os == OSType.WINDOWS && target.arch == ArchType.X86_64) {
            return WindowsAmd64CJNativeCGCFFI(this)
        } else if ((target.os == OSType.LINUX || target.os == OSType.DARWIN) && target.arch == ArchType.X86_64) {
            return LinuxAmd64CJNativeCGCFFI(this)
        } else if (target.arch == ArchType.AARCH64 && target.os == OSType.LINUX) {
            return LinuxAarch64CJNativeCGCFFI(this)
        } else if (target.arch == ArchType.AARCH64 && target.os == OSType.DARWIN) {
            return CreateAppleAArch64CGCFFI()
        } else if (target.arch == ArchType.AARCH64 && target.os == OSType.IOS) {
            return CreateAppleAArch64CGCFFI()
        } else if (target.arch == ArchType.WASM32) {
            return Wasm32CJNativeCGCFFI(this)
        } else if (target.arch == ArchType.ARM32) {
            return LinuxOhosArm32CJNativeCGCFFI(this)
        }
        return LinuxAmd64CJNativeCGCFFI(this)
    }

    private func CreateAppleAArch64CGCFFI(): CGCFFI {
        return MacAArch64CJNativeCGCFFI(this)
    }

    public static func GetDataLayoutString(target: TripleInfo, isLTO!: Bool = false): String {
        if (target.IsMacOS() && target.arch == ArchType.AARCH64) {
            return "e-m:o-i64:64-i128:128-n32:64-S128"
        }
        if (isLTO && target.IsMacOS() && target.arch == ArchType.X86_64) {
            return "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128"
        }
        if (target.arch == ArchType.ARM32) {
            return "e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64"
        }
        if (target.IsWasm()) {
            // WebAssemblyTargetMachine.cpp computeDataLayout (wasm32, ELF-style mangling).
            return "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-n32:64-S128-ni:1:10:20"
        }
        if (target.IsMinGW()) {
            return "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-f80:128-n8:16:32:64-S128"
        }
        return "e-m:e-i64:64-f80:128-n8:16:32:64-S128"
    }

    public static func GetTargetTripleString(target: TripleInfo): String {
        if (target.IsMacOS()) {
            if (target.arch == ArchType.AARCH64) {
                return "arm64-apple-macosx12.0.0"
            }
            return target.ArchToString() + "-apple-macosx12.0.0"
        }
        if (target.arch == ArchType.AARCH64 && target.env == EnvironmentType.OHOS) {
            return target.ArchToString() + "-unknown-linux-ohos"
        }
        if (target.env == EnvironmentType.ANDROID) {
            return target.GetEffectiveTripleString()
        }
        if (target.arch == ArchType.ARM32) {
            return "armv7a-linux-gnu"
        }
        if (target.IsWasm()) {
            return target.ToTripleString()
        }
        // Preserve LLVM's native vendor spelling only for the host target.
        if (target.Equal(TripleInfo())) {
            let defaultTriple = LLVMGetDefaultTargetTripleString()
            if (!defaultTriple.isEmpty()) { return defaultTriple }
        }
        return target.GetEffectiveTripleString()
    }

    private static func NormalizePackageIdentifier(pkgName: String): String {
        let out = ArrayList<UInt8>()
        for (byte in pkgName.toArray()) {
            if (byte == b'/') {
                out.add(b'.')
            } else {
                out.add(byte)
            }
        }
        return String.fromUtf8(out.toArray())
    }

    private func ShouldUseRefCGTypeForTupleExpressionResult(valueType: Type): Bool {
        let stripped = valueType.StripAllRefs()
        if (stripped.IsStruct() || stripped.IsTuple()) {
            return true
        }
        if (let Some(enumTy) <- (stripped as EnumType)) {
            if (let Some(enumCGType) <- (CGType.GetOrCreate(this, enumTy) as CGEnumType)) {
                return enumCGType.IsOptionLikeNonRef() || enumCGType.IsAllAssociatedValuesAreNonRef() ||
                    enumCGType.IsZeroSizeEnum()
            }
        }
        return false
    }
}


func GetOrInsertFunctionDeclaration(moduleHandle: LLVMModuleHandle, name: String, ty: LLVMTypeRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, symbol.value) }
        if (result.isNull()) { result = unsafe { LLVMAddFunction(moduleHandle.raw, symbol.value, ty) } }
    }
    return result
}

func GetOrInsertLLVMGlobal(moduleHandle: LLVMModuleHandle, name: String, ty: LLVMTypeRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, symbol.value) }
        if (result.isNull()) { result = unsafe { LLVMAddGlobal(moduleHandle.raw, ty, symbol.value) } }
    }
    return result
}

func SetGlobalDeclAttributes(raw: LLVMValueRef, linkage: Linkage, local: Bool, parallel: Bool,
    options: GlobalOptions, nonRecompile: Bool): Unit {
    if (local) { AddLinkageTypeMetadata(raw, CHIRLinkage2LLVMLinkage(linkage), parallel) }
    addAttribute(raw, CJGLOBAL_VALUE_ATTR)
    if (options.EnableAsan() || options.EnableHwAsan()) { addAttribute(raw, "address_sanitize_global") }
    if (nonRecompile) { addAttribute(raw, "nonRecompile") }
}

func LLVMTypeNameString(moduleHandle: LLVMModuleHandle, ctx: LLVMContextHandle, typeMangledName: String,
    isWeakODR: Bool, qualifiedName: String): LLVMValueRef {
    let context = ctx.raw
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 0u32) }
    let value = if (!qualifiedName.isEmpty()) { qualifiedName } else { typeMangledName }
    var strConstant = LLVMNullValue()
    try (valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
        strConstant = unsafe { LLVMConstStringInContext(context, valueCString.value, UInt32(value.size), 0) }
    }
    let globalName = typeMangledName + ".name"
    let klassName = GetOrInsertLLVMGlobal(moduleHandle, globalName, unsafe { LLVMTypeOf(strConstant) })
    unsafe {
        LLVMSetInitializer(klassName, strConstant)
        LLVMSetAlignment(klassName, 1u32)
        LLVMSetGlobalConstant(klassName, 1)
        LLVMSetUnnamedAddress(klassName, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
    }
    addAttribute(klassName, CJTYPE_NAME_ATTR)
    AddLinkageTypeMetadata(klassName, if (isWeakODR) { LLVMLinkage.WeakODR } else { LLVMLinkage.Private }, false)
    return unsafe { LLVMConstBitCast(klassName, i8PtrType) }
}
