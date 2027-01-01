package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::basic.SourceManager
import cjcj::option.OSType
import cjcj::utils.CJC_ASSERT

// GAP_TODO(C07-debug-location-parity):
// - EmitExpressionIR.cpp:64-66 enableCompileDebug parameter loads
//   call IRBuilder2::CreateLoadInstForParameter before dispatch; this is not ported.
// - Dispatcher-level EmitLocation sites still not ported from C++:
//   ApplyImpl.cpp:346; ArithmeticOpImpl.cpp:342,370; TupleExprImpl.cpp:199,236;
//   MemoryExprDispatcher.cpp:73,108,185,264,285, especially line 108 removable=true;
//   OtherExprDispatcher.cpp has multiple dispatcher-level sites; IRBuilder.cpp:217,264.
let LLVM_MODULE_FLAG_WARNING: Int32 = 1

private let LLVM_DWARF_LANG_CPP14: Int32 = 32
private let LLVM_DWARF_EMISSION_FULL: Int32 = 1
let DWARF_VERSION: UInt64 = 4u64
private let INST_VIRTUAL_FUNC: String = "$InstVirtualFunc"
private let GENERIC_VIRTUAL_FUNC: String = "$GenericVirtualFunc"

public class DIBuilder {
    // Shared by modules with no debug consumers. Every entry point returns before
    // mutating builder state when raw is null, so it owns no module or context.
    internal static let disabled = DIBuilder()

    private let owner: Option<CGModule>

    prop cgMod: CGModule { get() { owner.getOrThrow() } }

    let raw: LLVMDIBuilderRef
    let enabled: Bool
    let enableLineInfo: Bool
    var finalized: Bool = false
    var defaultFile: LLVMMetadataRef = LLVMNullMetadata()
    var compileUnit: LLVMMetadataRef = LLVMNullMetadata()
    var namespaceScope: LLVMMetadataRef = LLVMNullMetadata()
    var defaultFunctionType = LLVMNullMetadata()
    var refDIType: LLVMMetadataRef = LLVMNullMetadata()
    var objDIType: LLVMMetadataRef = LLVMNullMetadata()
    var curScope: LLVMMetadataRef = LLVMNullMetadata()
    var curLocation: Position = Position()
    var needSubprogram: Bool = false
    var paramNo: UIntNative = 0
    var genericID: UInt64 = 0
    let lexicalBlocks = HashMap<LexicalBlockKey, LLVMMetadataRef>()
    let typeCache: HashMap<ChirTypeId, LLVMMetadataRef> = HashMap<ChirTypeId, LLVMMetadataRef>()
    let enumCtorCache: HashMap<ChirTypeId, LLVMMetadataRef> = HashMap<ChirTypeId, LLVMMetadataRef>()

    init() {
        owner = None
        raw = LLVMNullDIBuilder()
        enabled = false
        enableLineInfo = false
    }

    public init(cgMod: CGModule) {
        owner = cgMod
        let options = cgMod.GetCGContext().GetCompileOptions()
        enabled = options.enableCompileDebug || options.enableCoverage
        enableLineInfo = options.displayLineInfo
        raw = if (let Some(moduleHandle) <- cgMod.GetLLVMModule()) {
            unsafe { LLVMCreateDIBuilder(moduleHandle.raw) }
        } else {
            LLVMNullDIBuilder()
        }
    }
}

extend DIBuilder {
    public func CreateCompileUnit(pkgName: String): Unit {
        if (raw.isNull()) {
            return
        }
        var compileUnitName = pkgName
        let options = cgMod.GetCGContext().GetCompileOptions()
        if (options.enableCoverage) {
            if (options.parseTest && !options.compileTestsOnly) {
                compileUnitName += SourceManager.testPkgSuffix
            }
            if (pkgName.contains(".")) {
                compileUnitName += ".pkg"
            }
        }
        defaultFile = CreateFile(pkgName, ".")
        let unitFile = CreateFile(compileUnitName, ".")
        let emissionKind = LLVM_DWARF_EMISSION_FULL
        try (producer = unsafe { LibC.mallocCString("Cangjie Compiler") }.asResource(),
            empty = unsafe { LibC.mallocCString("") }.asResource()) {
            compileUnit = unsafe {
                LLVMDIBuilderCreateCompileUnit(raw, LLVM_DWARF_LANG_CPP14, unitFile, producer.value,
                    UIntNative("Cangjie Compiler".size), 0, empty.value, 0, 0u32, empty.value, 0,
                    emissionKind, 0u32, 0, 0, empty.value, 0, empty.value, 0)
            }
        }
    }

    public func CreateNameSpace(pkgName: String): Unit {
        if (raw.isNull() || compileUnit.isNull()) {
            return
        }
        try (pkgCString = unsafe { LibC.mallocCString(pkgName) }.asResource()) {
            namespaceScope = unsafe {
                LLVMDIBuilderCreateNameSpace(raw, compileUnit, pkgCString.value, UIntNative(pkgName.size), 0)
            }
        }
    }

    public func SetSubprogram(chirFunc: ArenaFunction, function: LLVMValueRef, isDefinition!: Bool = true): Unit {
        if (raw.isNull() || (!enabled && !enableLineInfo)) {
            return
        }
        // Reset the parameter number when generating a brand new one.
        paramNo = 1
        let funcTy = DeRef(chirFunc.GetType().getOrThrow())
        let lineInfoOnly = !enabled && enableLineInfo
        let funcName = if (lineInfoOnly) { "" } else { chirFunc.GetIdentifierWithoutPrefix() }
        let funcIdentifier = if (lineInfoOnly || IsParaInitFunc(chirFunc)) {
            ""
        } else {
            GenerateGenericFuncName(chirFunc.GetSrcCodeIdentifier(), chirFunc.GetOriginalGenericTypeParams())
        }
        let position = if (let Some(rawMethod) <- chirFunc.GetWrappedRawMethod()) {
            rawMethod.GetDebugLocation()
        } else {
            chirFunc.GetDebugLocation()
        }
        let diFile = GetOrCreateFile(position)
        let isGV = chirFunc.GetFuncKind() == FuncKind.GLOBALVAR_INIT
        let isCompilerAddInit = chirFunc.GetSrcCodeIdentifier() == "init" && chirFunc.TestAttr(Attribute.NO_DEBUG_INFO)
        var scopeLine = if (isGV) { 0u32 } else { position.GetBeginPos().line }
        scopeLine = if (isCompilerAddInit) { position.GetEndPos().line } else { scopeLine }
        let (scope, declaration) = SubprogramScopeAndDeclaration(chirFunc, funcName)
        let funcType = if (lineInfoOnly || chirFunc.TestAttr(Attribute.NO_DEBUG_INFO)) {
            CreateDefaultFunctionType()
        } else {
            CreateFuncType((funcTy))
        }
        var flags = FlagPrototyped
        flags |= if (isGV) { FlagArtificial } else { FlagZero }
        if ((chirFunc.GetSrcCodeIdentifier() == INST_VIRTUAL_FUNC ||
            chirFunc.GetSrcCodeIdentifier() == GENERIC_VIRTUAL_FUNC) && scopeLine == 0u32) {
            // To properly step in to the closure function body, need to set a valid value for scopeLine.
            scopeLine = 1u32
        }
        // With debug-type ODR uniquing, a definition scoped in an identified composite
        // type must reference an in-type declaration. Synthesize one when the type has
        // no matching member subprogram.
        let memberDecl = if (isDefinition && declaration.isNull() &&
            scope.toUIntNative() != namespaceScope.toUIntNative()) {
            let decl = CreateFunction(scope, funcIdentifier, funcName, diFile, scopeLine, funcType, scopeLine,
                flags, 0u32, LLVMNullMetadata(), LLVMNullMetadata())
            unsafe { LLVMDIBuilderFinalizeSubprogram(raw, decl) }
            decl
        } else {
            declaration
        }
        let subprogram = CreateFunction(scope, funcIdentifier, funcName, diFile, scopeLine, funcType, scopeLine,
            flags, if (isDefinition) { SPFlagDefinition } else { 0u32 }, LLVMNullMetadata(), memberDecl)
        unsafe { LLVMSetSubprogram(function, subprogram) }
        if (isDefinition) {
            curScope = subprogram
        } else {
            // DIBuilder tracks definition nodes for finalization. Resolve the
            // declaration's temporary retained-nodes tuple while it is attached.
            unsafe { LLVMDIBuilderFinalizeSubprogram(raw, subprogram) }
        }
    }

    private func SubprogramScopeAndDeclaration(chirFunc: ArenaFunction, funcName: String): (LLVMMetadataRef, LLVMMetadataRef) {
        let options = cgMod.GetCGContext().GetCompileOptions()
        // Apple targets describe member definitions directly in the package namespace.
        if (options.target.os == OSType.DARWIN || options.target.os == OSType.IOS ||
            !options.enableCompileDebug || chirFunc.GetParentCustomTypeDef().isNone()) {
            return (namespaceScope, LLVMNullMetadata())
        }
        let parentTy = GetOuterTypeOfMemberFunc(chirFunc)
        if (parentTy.IsPrimitive()) {
            return (namespaceScope, LLVMNullMetadata())
        }
        if (let Some(classTy) <- (parentTy.AsClassType()) && classTy.IsAutoEnv()) {
            return (namespaceScope, LLVMNullMetadata())
        }

        let scope = GetOrCreateType(parentTy)
        let realScope = if (unsafe { LLVMSelfhostDINodeGetTag(scope) } == DW_TAG_typedef) {
            unsafe { LLVMSelfhostDIDerivedTypeGetBaseType(scope) }
        } else {
            scope
        }
        for (element in getElements(realScope)) {
            if (unsafe { LLVMSelfhostDINodeGetTag(element) } != DW_TAG_subprogram) {
                continue
            }
            try (length = LibC.malloc<UIntNative>().asResource()) {
                let rawName = unsafe { LLVMSelfhostDISubprogramGetLinkageName(element, length.value) }
                let linkageName = LLVMCStringToString(rawName, unsafe { length.value.read() }) ?? ""
                if (linkageName == funcName) {
                    return (scope, element)
                }
            }
        }
        return (scope, LLVMNullMetadata())
    }

    // Mirrors CodeGen/DIBuilder.cpp:154-185 DIBuilder::CreateGlobalVar.
    public func CreateGlobalVar(variable: ArenaGlobal): Unit {
        if (raw.isNull() || !cgMod.GetCGContext().GetCompileOptions().enableCompileDebug ||
            variable.TestAttr(Attribute.NO_DEBUG_INFO)) {
            return
        }
        CJC_ASSERT(!variable.TestAttr(Attribute.IMPORTED))
        let position = variable.GetDebugLocation()
        let ty = DeRef(variable.GetType().getOrThrow())
        let diFile = GetOrCreateFile(position)
        let isReadOnly = variable.TestAttr(Attribute.READONLY)
        var diType = GetOrCreateType(ty, isReadOnly: isReadOnly)
        let llvmValue = cgMod.GetOrInsertGlobalVariable(variable).GetRawValue()
        let expr = ArrayList<UInt64>()
        if (IsReferenceType(ty, cgMod)) {
            if (IsOptionOrOptionLike(ty)) {
                if (!IsOption(ty)) {
                    diType = CreatePointerType(diType)
                }
            } else {
                expr.add(DW_OP_deref)
            }
        }
        let linkageName = GenerateLinkageName(variable)
        let isMemberVar = variable.GetParentCustomTypeDef().isSome()
        let variableName = variable.GetSrcCodeIdentifier()
        let begin = position.GetBeginPos()
        var globalVar = LLVMNullMetadata()
        try (
            nameCString = unsafe { LibC.mallocCString(variableName) }.asResource(),
            linkageCString = unsafe { LibC.mallocCString(linkageName) }.asResource()
        ) {
            globalVar = unsafe {
                LLVMDIBuilderCreateGlobalVariableExpression(raw, namespaceScope, nameCString.value,
                    UIntNative(variableName.size), linkageCString.value, UIntNative(linkageName.size), diFile,
                    begin.line, diType, if (isMemberVar) { 1 } else { 0 }, createExpression(expr),
                    LLVMNullMetadata(), 0u32)
            }
        }
        unsafe {
            LLVMSelfhostGlobalVariableAddDebugInfo(llvmValue, globalVar)
        }
        cgMod.GetCGContext().AddGlobalsOfCompileUnit(variable.GetIdentifierWithoutPrefix())
    }

    public func CreateAnonymousTypeForGenericType(typeTemplate: LLVMValueRef, ty: ArenaTypeRef): Unit {
        if (raw.isNull() || !cgMod.GetCGContext().GetCompileOptions().enableCompileDebug) {
            return
        }
        let isInterface = ty.IsClass() && ty.GetClassDef().IsInterface()
        if (!ty.IsEnum() && !isInterface) {
            return
        }
        genericID++
        let diType = GetOrCreateType(ty)
        let genericName = "$" + genericID.toString()
        var globalVar = LLVMNullMetadata()
        try (
            nameCString = unsafe { LibC.mallocCString(genericName) }.asResource(),
            linkageCString = unsafe { LibC.mallocCString(genericName) }.asResource()
        ) {
            globalVar = unsafe {
                LLVMDIBuilderCreateGlobalVariableExpression(raw, namespaceScope, nameCString.value,
                    UIntNative(genericName.size), linkageCString.value, UIntNative(genericName.size), defaultFile, 0u32,
                    diType, 0, createExpression(ArrayList<UInt64>()), LLVMNullMetadata(), 0u32)
            }
        }
        unsafe { LLVMSelfhostGlobalVariableAddDebugInfo(typeTemplate, globalVar) }
    }

    // Artificial, line-only subprogram for a compiler-outlined cold helper.
    // It lives in the parent's file and, like every
    // line-info-only subprogram, carries no name and the default function type.
    public func CreateColdHelperSubprogram(helper: LLVMValueRef, parentSubprogram: LLVMMetadataRef,
        line: UInt32): LLVMMetadataRef {
        if (raw.isNull() || parentSubprogram.isNull()) {
            return LLVMNullMetadata()
        }
        let file = unsafe { LLVMDIScopeGetFile(parentSubprogram) }
        if (file.isNull()) {
            return LLVMNullMetadata()
        }
        var subprogram = LLVMNullMetadata()
        try (empty = unsafe { LibC.mallocCString("") }.asResource()) {
            subprogram = unsafe {
                LLVMDIBuilderCreateFunction(raw, file, empty.value, 0, empty.value, 0, file, line,
                    CreateDefaultFunctionType(), 1, 1, line, FlagPrototyped | FlagArtificial, 1)
            }
        }
        if (subprogram.isNull()) {
            return subprogram
        }
        unsafe { LLVMSetSubprogram(helper, subprogram) }
        unsafe { LLVMDIBuilderFinalizeSubprogram(raw, subprogram) }
        return subprogram
    }

    public func FinalizeSubProgram(function: LLVMValueRef): Unit {
        if (raw.isNull()) { return }
        let subprogram = unsafe { LLVMGetSubprogram(function) }
        if (subprogram.isNull()) {
            return
        }
        lexicalBlocks.clear()
        curLocation = Position()
        curScope = LLVMNullMetadata()
        unsafe { LLVMDIBuilderFinalizeSubprogram(raw, subprogram) }
        if (!needSubprogram) {
            // N implements setSubprogram(nullptr) as removing MD_dbg; its C setter requires a nonnull DISubprogram.
            LLVMEraseGlobalMetadata(cgMod.GetLLVMContext(), function, "dbg")
        }
        needSubprogram = false
    }

    public func Finalize(): Unit {
        if (finalized || raw.isNull()) {
            return
        }
        if (enabled || enableLineInfo) {
            unsafe { LLVMDIBuilderFinalize(raw) }
        }
        unsafe { LLVMDisposeDIBuilder(raw) }
        finalized = true
    }

    public func GetDefaultFile(): LLVMMetadataRef { return defaultFile }

    public func GetCompileUnit(): LLVMMetadataRef { return compileUnit }

    public func GetNameSpace(): LLVMMetadataRef { return namespaceScope }

    private func CreateFunction(scope: LLVMMetadataRef, name: String, linkageName: String, file: LLVMMetadataRef,
        lineNo: UInt32, ty: LLVMMetadataRef, scopeLine: UInt32, flags: UInt32, spFlags: UInt32,
        templateParams: LLVMMetadataRef, declaration: LLVMMetadataRef): LLVMMetadataRef {
        var result = LLVMNullMetadata()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource(),
            linkageNameCString = unsafe { LibC.mallocCString(linkageName) }.asResource()) {
            result = unsafe {
                LLVMSelfhostDIBuilderCreateFunction(raw, scope, nameCString.value, UIntNative(name.size),
                    linkageNameCString.value, UIntNative(linkageName.size), file, lineNo, ty, scopeLine, flags,
                    spFlags, templateParams, declaration)
            }
        }
        return result
    }

    private func CreateDefaultFunctionType(): LLVMMetadataRef {
        if (defaultFunctionType.isNull()) {
            defaultFunctionType = unsafe {
                LLVMSelfhostDIBuilderCreateSubroutineType(raw, CPointer<LLVMMetadataRef>(), 0, FlagZero)
            }
        }
        return defaultFunctionType
    }

    func GetOrCreateFile(position: DebugLocation): LLVMMetadataRef {
        var dirPath = position.GetAbsPath()
        var fileName = ""
        var index = dirPath.size - 1
        while (index >= 0) {
            if (dirPath[index] == b'/' || dirPath[index] == b'\\') {
                fileName = dirPath[index + 1..]
                dirPath = dirPath[0..index]
                break
            }
            index--
        }
        if (!cgMod.GetCGContext().GetCompileOptions().removedPathPrefix.isEmpty()) {
            dirPath = RemovePathPrefix(dirPath, cgMod.GetCGContext().GetCompileOptions().removedPathPrefix)
        }
        return CreateFile(fileName, dirPath)
    }
}

private func GetOuterTypeOfMemberFunc(chirFunc: ArenaFunction): ArenaTypeRef {
    let parent = chirFunc.GetParentCustomTypeDef().getOrThrow()
    if (parent.GetCustomKind() != CustomDefKind.TYPE_EXTEND) {
        return parent.GetType().getOrThrow()
    }
    return parent.GetExtendedType().getOrThrow()
}

func IsParaInitFunc(chirFunc: ArenaFunction): Bool {
    return chirFunc.GetFuncKind() == FuncKind.DEFAULT_PARAMETER_FUNC
}

// Mirrors CodeGen/DIBuilder.cpp:58-75 GenerateLinkageName.
private func GenerateLinkageName(variable: ArenaGlobal): String {
    var linkageName = variable.GetPackageName() + "::"
    if (variable.TestAttr(Attribute.STATIC)) {
        let parent = variable.GetParentCustomTypeDef().getOrThrow()
        linkageName += parent.GetSrcCodeIdentifier()
        let genericTypeParams = parent.GetGenericTypeParams()
        if (!genericTypeParams.isEmpty()) {
            linkageName += "<"
            for (genericTy in genericTypeParams) {
                linkageName += genericTy.GetSrcCodeIdentifier() + ","
            }
            linkageName = linkageName[0..linkageName.size - 1]
            linkageName += ">"
        }
        linkageName += "::"
    }
    return linkageName + variable.GetSrcCodeIdentifier()
}

func GenerateGenericFuncName(funcName: String, genericTypeParams: ArrayList<ArenaTypeRef>): String {
    var typeName = funcName
    if (!genericTypeParams.isEmpty()) {
        typeName += "<"
        for (ty in genericTypeParams) {
            typeName += ty.GetSrcCodeIdentifier()
            typeName += ","
        }
        typeName = typeName[0..typeName.size - 1]
        typeName += ">"
    }
    return typeName
}

public func CreateUInt32Metadata(context: LLVMContextHandle, value: UInt64): LLVMMetadataRef {
    let constantValue = unsafe { LLVMConstInt(LLVMInt32TypeInContext(context.raw), value, 0) }
    return unsafe { LLVMValueAsMetadata(constantValue) }
}
