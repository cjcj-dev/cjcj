package cjcj::codegen

import cjcj::basic.SourceManager
import cjcj::chir.*
import std.collection.*
import cjcj::mangle.MANGLE_NESTED_PREFIX
import cjcj::mangle.MANGLE_SUFFIX
import cjcj::utils.CJC_ABORT
import cjcj::utils.{CJC_ASSERT, CORE_PACKAGE_NAME, FileUtil, HashString64, REF_PACKAGE_NAME, STD_LIB_FUTURE, STD_LIB_WAIT_QUEUE, STD_LIB_WEAK_REF, SYNC_PACKAGE_NAME}
// Mirrors CodeGen/Utils/CGUtils.cpp:492-508.

public func ClearOldIRDumpFiles(output: String, pkgName: String): Unit {
    let dumpDir = if (FileUtil.IsDir(output)) {
        FileUtil.JoinPath(output, pkgName + "_IR")
    } else {
        FileUtil.GetFileBase(output) + "_IR"
    }
    if (!FileUtil.FileExist(dumpDir)) {
        return
    }
    let _ = FileUtil.RemoveDirectoryRecursively(dumpDir)
}

public func GetCodeGenGlobalName(value: ArenaSymbol): String {
    return value.GetIdentifierWithoutPrefix()
}

// LLVM parameter indices are zero-based; attribute indices start at one.
func FindParamIndex(fn: LLVMValueRef, value: LLVMValueRef): Option<UInt32> {
    let count = unsafe { LLVMCountParams(fn) }
    for (idx in 0u32..count) {
        if (unsafe { LLVMGetParam(fn, idx) }.toUIntNative() == value.toUIntNative()) { return Some(idx) }
    }
    None
}

// Mirrors CodeGen/Utils/CGUtils.cpp:510-522.
public func GenDumpPath(output: String, pkgName: String, subName: String,
    srcFileName: String, suffix: String): String {
    let dumpDir = if (FileUtil.IsDir(output)) {
        FileUtil.JoinPath(output, pkgName + "_IR")
    } else {
        FileUtil.GetFileBase(output) + "_IR"
    }
    let subDir = FileUtil.JoinPath(dumpDir, subName)
    return FileUtil.JoinPath(subDir, srcFileName + "." + suffix)
}

public func GetInstAbstractMethodTypes(interfaceTy: ArenaTypeRef,
    builder: ArenaCGDeclarations): ArrayList<(ArenaFunction, ArenaTypeRef)> {
    let result = ArrayList<(ArenaFunction, ArenaTypeRef)>()
    let typeArgs = interfaceTy.GetGenericArgs()
    let paramArgs = interfaceTy.GetClassDef().GetGenericTypeParams()
    let instMap = HashMap<ChirTypeId, ChirTypeId>()
    CJC_ASSERT(typeArgs.size == paramArgs.size)
    for ((idx, arg) in typeArgs.enumerate()) {
        instMap[paramArgs[idx].id] = arg.id
    }
    for (method in interfaceTy.GetClassDef().GetMethods()) {
        let instFuncType = (SubstituteArenaType(method.GetType().getOrThrow(), instMap, builder).AsFuncType()).
            getOrThrow()
        result.add((method, instFuncType))
    }
    return result
}

public func GenNameForBB(name: String, extraInfo!: UInt64 = 0u64): String {
    if (extraInfo != 0u64) {
        return name
    }
    return name
}

public func IsFPType(ty: LLVMTypeRef): Bool {
    let kind = unsafe { LLVMGetTypeKind(ty) }
    return kind == 1 || kind == 2 || kind == 3 || kind == 4 || kind == 5 || kind == 6
}

// GlobalDCE decodes one node per instantiation. Keep unknown arguments in
// position: a wildcard in one dimension must not shift its later siblings.
public func UnwindGenericRelateType(llvmCtx: LLVMContextHandle, ty: ArenaTypeRef): ArrayList<LLVMMetadataRef> {
    let base = ty.StripAllRefs()
    let operands = ArrayList<LLVMMetadataRef>()
    if (base.IsGeneric() || base.IsThis()) {
        operands.add(LLVMCreateMDString(llvmCtx, "$g"))
    } else if (base.GetTypeArgs().isEmpty()) {
        operands.add(LLVMCreateMDString(llvmCtx, ArenaCGType.GetNameOfTypeInfoGV(base)))
    } else {
        operands.add(LLVMCreateMDString(llvmCtx, ArenaCGType.GetNameOfTypeTemplateGV(base)))
        for (arg in base.GetTypeArgs()) {
            let child = arg.StripAllRefs()
            if (child.GetTypeArgs().isEmpty() && !child.IsGeneric() && !child.IsThis()) {
                operands.add(LLVMCreateMDString(llvmCtx, ArenaCGType.GetNameOfTypeInfoGV(child)))
            } else {
                operands.add(LLVMCreateMDTuple(llvmCtx, UnwindGenericRelateType(llvmCtx, child)))
            }
        }
    }
    return operands
}

// Type id of the class vtable slot table introduced by `introType`
// (docs/design/thinlto_wpd_devirtualization.md 3.1). The name part is the same
// ArenaQualifiedName that names the `.ft` global and the call site's `!IntroType`.
public func WPDClassVTableTypeId(introType: ArenaTypeRef): String {
    return "_CJT.vt." + ArenaQualifiedName(introType)
}

// Attaches `!type !{i64 0, !"<typeId>"}` to a `.ft` function table. The offset
// is 0 because the slot index is applied to the `.ft` base pointer itself.
public func AttachWPDTypeMetadata(context: LLVMContextHandle, table: LLVMValueRef, typeId: String): Unit {
    let i64Ty = unsafe { LLVMInt64TypeInContext(context.raw) }
    let operands = ArrayList<LLVMMetadataRef>()
    operands.add(LLVMValueToMetadata(unsafe { LLVMConstInt(i64Ty, 0u64, 0) }))
    operands.add(LLVMCreateMDString(context, typeId))
    LLVMSetGlobalMetadata(context, table, "type", LLVMCreateMDTuple(context, operands))
}

// WPD uses the vcall visibility on a vtable to decide whether a slot can have
// callers outside the LTO unit.  Keep the value public in frontend IR.  The
// linker upgrades it to linkage-unit visibility only when the closed-input
// whole-program-visibility contract has been established.  Emitting a
// non-zero value here would require llvm.type.checked.load at every call site,
// which Cangjie's runtime lookup lowering does not use.
public func AttachWPDVCallVisibilityMetadata(context: LLVMContextHandle, table: LLVMValueRef): Unit {
    let i64Ty = unsafe { LLVMInt64TypeInContext(context.raw) }
    let operands = ArrayList<LLVMMetadataRef>()
    operands.add(LLVMValueToMetadata(unsafe { LLVMConstInt(i64Ty, 0u64, 0) }))
    LLVMSetGlobalMetadata(context, table, "vcall_visibility", LLVMCreateMDTuple(context, operands))
}

public func IsWPDVCallVisibilitySafe(table: LLVMValueRef): Bool {
    if (table.isNull()) {
        return false
    }
    let linkage = unsafe { LLVMGetLinkage(table) }
    let privateLinkage = LLVMLinkageValue(LLVMLinkage.Private)
    let internalLinkage = LLVMLinkageValue(LLVMLinkage.Internal)
    return linkage == privateLinkage || linkage == internalLinkage || unsafe { LLVMGetVisibility(table) } == 1
}

public func GetClassObjLayoutName(className: String): String {
    return "ObjLayout." + className
}

public func IsExternalDefinedType(chirTy: ArenaTypeRef): Bool {
    if (!chirTy.IsNominal()) {
        return true
    }
    return chirTy.GetCustomTypeDef().TestAttr(Attribute.IMPORTED)
}

public func GetOrCreateNamedStructType(context: LLVMContextHandle, name: String): LLVMTypeRef {
    var result = LLVMNullType()
    try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
        if (result.isNull()) {
            result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
        }
    }
    return result
}

public func SetStructTypeBody(structType: LLVMTypeRef, body: ArrayList<LLVMTypeRef>, packed!: Bool = false): Unit {
    if (structType.isNull()) {
        return
    }
    if (body.isEmpty()) {
        unsafe { LLVMSelfhostSetStructBodyForCJ(structType, CPointer<LLVMTypeRef>(), 0u32, if (packed) { 1 } else { 0 }) }
        return
    }
    try (bodyPtr = LibC.malloc<LLVMTypeRef>(count: body.size).asResource()) {
        for ((idx, ty) in body.enumerate()) {
            unsafe { (bodyPtr.value + idx).write(ty) }
        }
        unsafe { LLVMSelfhostSetStructBodyForCJ(structType, bodyPtr.value, UInt32(body.size), if (packed) { 1 } else { 0 }) }
    }
}

public func IsCommonStruct(chirTy: ArenaTypeRef): Bool {
    return chirTy.IsStruct() && !chirTy.IsCPointer() && !chirTy.IsCString()
}

public func IsStructOrExtendMethod(value: ArenaSymbol): Bool {
    let functionValue = (value as ArenaFunction) ?? return false
    let declaredParent = functionValue.GetParentCustomTypeDef() ?? return false
    if (declaredParent.IsStruct()) {
        return true
    } else if (let Some(extendDef) <- (declaredParent.AsExtendDef())) {
        if (let Some(extendedTy) <- extendDef.GetExtendedType()) {
            return extendedTy.IsStruct()
        }
    }
    return false
}

public func AlignedUpTo(offset: UInt64, align: UInt64): UInt64 {
    CJC_ASSERT(align != 0u64)
    return ((offset + align - 1u64) / align) * align
}

public func AlignedUpTo(cgMod: CGModule, offset: UInt64, llvmType: LLVMTypeRef): UInt64 {
    return AlignedUpTo(offset, UInt64(cgMod.GetABITypeAlignment(llvmType)))
}

public func GetTypeSize(cgMod: CGModule, llvmType: LLVMTypeRef): UInt64 {
    return cgMod.GetTypeSize(llvmType)
}

public func GetTypeSize(cgMod: CGModule, chirTy: ArenaTypeRef): UInt64 {
    if (chirTy.IsUnit() || chirTy.IsNothing()) {
        return 0u64
    }
    let cgType = cgMod.GetArenaCGType(chirTy)
    return if (let Some(size) <- cgType.GetSize()) { UInt64(size) } else { GetTypeSize(cgMod, cgType.GetLLVMType()) }
}

public func GetTypeAlignment(cgMod: CGModule, llvmType: LLVMTypeRef): UInt64 {
    return UInt64(cgMod.GetABITypeAlignment(llvmType))
}

public func GetTypeAlignment(cgMod: CGModule, chirTy: ArenaTypeRef): UInt64 {
    if (chirTy.IsUnit() || chirTy.IsNothing()) {
        return 1u64
    }
    let cgType = cgMod.GetArenaCGType(chirTy)
    return if (let Some(align) <- cgType.GetAlign()) { UInt64(align) } else {
        GetTypeAlignment(cgMod, cgType.GetLLVMType())
    }
}

public func IsNonPublicCFunc(funcTy: ArenaTypeRef, `func`: ArenaSymbol): Bool {
    // When incremental compile is enabled, foreign function is regarded as
    // imported variable, it should not be wrapped.
    if (`func`.TestAttr(Attribute.FOREIGN)) {
        return false
    }
    return funcTy.IsCFunc() && `func`.TestAttr(Attribute.PRIVATE)
}

public func FixedCGTypeOfFuncArg(cgMod: CGModule, chirFuncArg: ArenaVal, llvmValue: LLVMValueRef): ArenaCGType {
    let chirFuncArgType = chirFuncArg.GetType().getOrThrow()
    var cgType = cgMod.ResolveType(chirFuncArg.TypeId())
    let byRef = chirFuncArgType.IsStruct() || chirFuncArgType.IsTuple() || chirFuncArgType.IsVArray() ||
        chirFuncArgType.IsUnit() || chirFuncArgType.IsNothing() ||
        cgType.PassByReference()
    if (byRef) {
        let rawType = unsafe { LLVMTypeOf(llvmValue) }
        let addrspace = if (!rawType.isNull() && unsafe { LLVMGetTypeKind(rawType) } == 12) {
            unsafe { LLVMGetPointerAddressSpace(rawType) }
        } else {
            0u32
        }
        let refType = cgMod.GetCGContext().declarations.GetRefTy(chirFuncArgType)
        cgType = cgMod.GetArenaCGType(refType, addrSpace: addrspace)
    }
    cgMod.SetOrUpdateMappedCGValue(chirFuncArg, CGValue(llvmValue, cgType))
    return cgType
}

public func MangleName(value: String): String {
    return value.size.toString() + value
}

public func GetMangledNameOfCompilerAddedClass(className: String): String {
    return MANGLE_NESTED_PREFIX + MangleName(className) + MANGLE_SUFFIX
}

public func GetCjStringDataLiteralName(cjStr: String): String {
    return CJSTRING_DATA_PREFIX + HashString64(cjStr)
}

public func GetCjStringLiteralName(cjStr: String): String {
    return CJSTRING_LITERAL_PREFIX + HashString64(cjStr)
}

public func GetConstantTupleName(value: String): String {
    return CONST_TUPLE_PREFIX + HashString64(value)
}

public func GetConstantArrayName(value: String): String {
    return CONST_ARRAY_PREFIX + HashString64(value)
}

public class ArrayCopyToInfo {
    public let srcBP: LLVMValueRef
    public let dstBP: LLVMValueRef
    public let srcArrPtr: LLVMValueRef
    public let dstArrPtr: LLVMValueRef
    public let dataSize: LLVMValueRef
    public let elemType: ArenaCGType

    public init(srcBP: LLVMValueRef, dstBP: LLVMValueRef, srcArrPtr: LLVMValueRef, dstArrPtr: LLVMValueRef,
        dataSize: LLVMValueRef, elemType: ArenaCGType) {
        this.srcBP = srcBP
        this.dstBP = dstBP
        this.srcArrPtr = srcArrPtr
        this.dstArrPtr = dstArrPtr
        this.dataSize = dataSize
        this.elemType = elemType
    }
}

public func ConstantValueToString(expr: ArenaExpr): String {
    if (expr.IsBoolLit()) {
        return if (expr.GetBoolLitVal()) { "1" } else { "0" }
    } else if (expr.IsFloatLit()) {
        return expr.GetFloatLitVal().toString()
    } else if (expr.IsSignedIntLit()) {
        return expr.GetSignedIntLitVal().toString()
    } else if (expr.IsUnSignedIntLit()) {
        return expr.GetUnsignedIntLitVal().toString()
    } else if (expr.IsRuneLit()) {
        return UInt32(expr.GetRuneLitVal()).toString()
    } else {
        CJC_ABORT()
        return ""
    }
}

private func AppendConstantNodeSerialized(args: ArenaOperands, sb: StringBuilder): Bool {
    if (args.isEmpty()) {
        return false
    }
    for (operandIndex in 0..args.size) {
        let node = args[operandIndex]
        if (!node.IsLocalVar()) {
            return false
        }
        let localVar = node.AsLocalVar().getOrThrow()
        let maybeExpr = localVar.DefExpr()
        if (let Some(localExpr) <- maybeExpr) {
            if (let Some(constant) <- localExpr.OfKind(ExprKind.CONSTANT)) {
                if (constant.IsBoolLit() || constant.IsIntLit() || constant.IsFloatLit() || constant.IsRuneLit()) {
                    sb.append("{")
                    sb.append(ConstantValueToString(constant))
                    sb.append(localVar.GetType().getOrThrow().ToString())
                    sb.append("}")
                    continue
                }
            }
        }
        let localExpr = maybeExpr.getOrThrow()
        if (localExpr.Kind() == ExprKind.TUPLE && localVar.GetType().getOrThrow().IsTuple()) {
            sb.append("{")
            if (!AppendConstantNodeSerialized(localExpr.Operands(0), sb)) {
                return false
            }
            sb.append("Tuple}")
            continue
        } else if (localExpr.Kind() == ExprKind.VARRAY) {
            sb.append("{")
            if (!AppendConstantNodeSerialized(localExpr.Operands(0), sb)) {
                return false
            }
            sb.append("VArray}")
            continue
        } else {
            return false
        }
    }
    return true
}

private func IsAllConstantNode(args: ArenaOperands): (Bool, String) {
    if (args.isEmpty()) {
        return (false, "")
    }
    let sb = StringBuilder()
    if (!AppendConstantNodeSerialized(args, sb)) {
        return (false, "")
    }
    return (true, sb.toString())
}

public func IsConstantArrayElements(elements: ArenaOperands): (Bool, String) {
    return IsAllConstantNode(elements)
}

public func IsConstantArray(arrayLiteralInit: ArenaExpr): (Bool, String) {
    return IsAllConstantNode(arrayLiteralInit.Operands(1))
}

public func IsConstantVArray(varray: ArenaExpr): (Bool, String) {
    return IsAllConstantNode(varray.Operands(0))
}

public func IsConstantTuple(tuple: ArenaExpr): (Bool, String) {
    return IsAllConstantNode(tuple.Operands(0))
}

public func IsAllConstantValue(args: ArrayList<CGValue>): Bool {
    if (args.isEmpty()) {
        return false
    }
    for (arg in args) {
        if (unsafe { LLVMSelfhostIsConstant(arg.GetRawValue()) } == 0) {
            return false
        }
    }
    return true
}

public func DeRef(chirTy: ArenaTypeRef): ArenaTypeRef {
    return chirTy.StripAllRefs()
}

public func GetIntMaxOrMin(irBuilder: IRBuilder2, ty: ArenaTypeRef, isMax: Bool): Int64 {
    let minMax = match (irBuilder.GetTypeKindFromType(ty)) {
        case TypeKind.TYPE_INT8 => (Int64(Int8.Min), Int64(Int8.Max))
        case TypeKind.TYPE_INT16 => (Int64(Int16.Min), Int64(Int16.Max))
        case TypeKind.TYPE_INT32 => (Int64(Int32.Min), Int64(Int32.Max))
        case TypeKind.TYPE_INT64 => (Int64.Min, Int64.Max)
        case _ => throw IllegalArgumentException("not a signed integer type")
    }
    return if (isMax) { minMax[1] } else { minMax[0] }
}

public func GetUIntMax(irBuilder: IRBuilder2, ty: ArenaTypeRef): UInt64 {
    return match (irBuilder.GetTypeKindFromType(ty)) {
        case TypeKind.TYPE_UINT8 => UInt64(UInt8.Max)
        case TypeKind.TYPE_UINT16 => UInt64(UInt16.Max)
        case TypeKind.TYPE_UINT32 => UInt64(UInt32.Max)
        case TypeKind.TYPE_UINT64 => UInt64.Max
        case _ => throw IllegalArgumentException("not an unsigned integer type")
    }
}

private func GetGenericArgsFromCHIRTypeHelper(chirTy: ArenaTypeRef, path: ArrayList<Int64>,
    result: ArrayList<GenericTypeAndPath>): Unit {
    let baseType = DeRef(chirTy)
    if (let Some(genericType) <- (baseType.AsGenericType())) {
        result.add(GenericTypeAndPath(genericType, path))
    }
    for ((index, arg) in baseType.GetTypeArgs().enumerate()) {
        let newPath = path.clone()
        newPath.add(index)
        GetGenericArgsFromCHIRTypeHelper(arg, newPath, result)
    }
}

public func GetGenericArgsFromCHIRType(chirTy: ArenaTypeRef): ArrayList<GenericTypeAndPath> {
    let result = ArrayList<GenericTypeAndPath>()
    GetGenericArgsFromCHIRTypeHelper(chirTy, ArrayList<Int64>(), result)
    return result
}

public func GetTypeInnerType(chirTy: ArenaTypeRef, gtAndPath: GenericTypeAndPath): ArenaTypeRef {
    var result = DeRef(chirTy)
    for (path in gtAndPath.GetPath()) {
        result = DeRef(result.GetTypeArgs()[path])
    }
    return result
}

public func IsThisArgOfStructMethod(chirValue: ArenaVal): Bool {
    if (!chirValue.IsParameter()) {
        return false
    }
    let state = chirValue.state
    return state.Root().paramLen > 0 && state.ParameterAt(0) == chirValue &&
        !state.function.TestAttr(Attribute.STATIC) && state.function.IsStructMethod()
}

// Type.cpp:66 IsAutoEnv = kind == CLASS && classDef.decls.pkg.IsAutoEnvClass(classDef.id).
public func IsAutoEnvType(chirTy: ArenaTypeRef): Bool {
    return chirTy.StripAllRefs().IsAutoEnv()
}

// Type.cpp:71 IsAutoEnvBase = classDef.decls.pkg.IsAutoEnvClass(classDef.id) && classDef->TestAttr(ABSTRACT).
public func IsAutoEnvBaseType(chirTy: ArenaTypeRef): Bool {
    return chirTy.StripAllRefs().IsAutoEnvBase()
}

// Type.cpp:80 IsAutoEnvInstBase = IsAutoEnvBase && argTys.empty().
public func IsAutoEnvInstBaseType(chirTy: ArenaTypeRef): Bool {
    return chirTy.StripAllRefs().IsAutoEnvInstBase()
}

public func IsGenericRef(chirTy: ArenaTypeRef): Bool {
    let typeArgs = chirTy.GetTypeArgs()
    return chirTy.IsRef() && !typeArgs.isEmpty() && typeArgs[0].IsGeneric()
}

public func IsTrivialEnum(chirTy: ArenaTypeRef): Bool {
    if (let Some(enumTy) <- (chirTy.AsEnumType())) {
        return enumTy.GetEnumDef().IsAllCtorsTrivial()
    }
    return false
}

public func IsStructRef(chirTy: ArenaTypeRef): Bool {
    let typeArgs = chirTy.GetTypeArgs()
    return chirTy.IsRef() && !typeArgs.isEmpty() && typeArgs[0].IsStruct()
}

public func IsClassRef(chirTy: ArenaTypeRef): Bool {
    let typeArgs = chirTy.GetTypeArgs()
    return chirTy.IsRef() && !typeArgs.isEmpty() && typeArgs[0].IsClass()
}

public func IsModifiableClass(chirTy: ArenaTypeRef): Bool {
    if (!chirTy.IsClass()) {
        return false
    }
    let classDef = chirTy.GetClassDef()
    return classDef.IsClass() && !classDef.TestAttr(Attribute.COMPILER_ADD) && !classDef.TestAttr(Attribute.VIRTUAL)
}

public func IsCoreFutureClass(classDef: ArenaDefinition): Bool {
    return ArenaDefinitionMatches(classDef, CORE_PACKAGE_NAME, STD_LIB_FUTURE)
}

public func IsSyncRelatedClass(classDef: ArenaDefinition): Bool {
    return ArenaDefinitionMatches(classDef, CORE_PACKAGE_NAME, "ReferenceMonitor") ||
        ArenaDefinitionMatches(classDef, CORE_PACKAGE_NAME, "ReferenceMutex") ||
        ArenaDefinitionMatches(classDef, SYNC_PACKAGE_NAME, STD_LIB_WAIT_QUEUE)
}

public func IsFinalReferenceClass(classTy: ArenaTypeRef): Bool {
    var current: Option<ArenaTypeRef> = Some(classTy)
    while (let Some(ty) <- current) {
        if (ArenaDefinitionMatches(ty.GetClassDef(), CORE_PACKAGE_NAME, "FinalReference")) {
            return true
        }
        current = ty.GetClassDef().GetSuperClassTy()
    }
    return false
}

public func IsWeakRefClass(classDef: ArenaDefinition): Bool {
    return ArenaDefinitionMatches(classDef, REF_PACKAGE_NAME, STD_LIB_WEAK_REF)
}

public func IsSizeTrustedInCompileUnit(cgMod: CGModule, chirTy: ArenaTypeRef): Bool {
    let context = cgMod.GetCGContext()
    // An incremental build can keep an allocation site whose class layout has changed since.
    if (context.GetCompileOptions().enIncrementalCompilation || !IsModifiableClass(chirTy) ||
        IsExternalDefinedType(chirTy)) {
        return false
    }
    // A generic instantiated here is not marked IMPORTED, so compare the defining package as well.
    if (chirTy.GetClassDef().GetPackageName() != context.GetDeclarations().GetName()) {
        return false
    }
    return cgMod.GetArenaCGType(chirTy).GetSize().isSome()
}

func IsSameRootPackage(left: String, right: String): Bool {
    let root = RootPackage(left)
    return !root.isEmpty() && root == RootPackage(right)
}

private func RootPackage(name: String): String {
    // The test suffix belongs to the full package name. Keep any org:: prefix in the root.
    let suffix = SourceManager.testPkgSuffix
    let end = if (name.endsWith(suffix)) { name.size - suffix.size } else { name.size }
    var rootEnd = end
    var quoted = false
    for (i in 0..end) {
        let ch = name[i]
        if (ch == b'`') {
            quoted = !quoted
        } else if (ch == b'.' && !quoted && rootEnd == end) {
            rootEnd = i
        }
    }
    return if (quoted) { "" } else { name[0..rootEnd] }
}

public func IsVArrayRef(chirTy: ArenaTypeRef): Bool {
    let typeArgs = chirTy.GetTypeArgs()
    return chirTy.IsRef() && !typeArgs.isEmpty() && typeArgs[0].IsVArray()
}

public func IsUnitOrNothing(chirTy: ArenaTypeRef): Bool {
    return chirTy.IsUnit() || chirTy.IsNothing()
}

public func IsReferenceType(ty: ArenaTypeRef, cgMod: CGModule): Bool {
    if (let Some(refTy) <- (ty.AsRefType())) {
        return IsReferenceType(refTy.GetBaseType(), cgMod)
    }
    if (let Some(enumTy) <- (ty.AsEnumType())) {
        let enumCGType = cgMod.GetArenaCGType(enumTy)
        return enumCGType.IsCommonEnum() || enumCGType.IsOptionLikeRef() || enumCGType.IsOptionLikeT()
    }
    return ty.IsClass() || ty.IsBox() || ty.IsRawArray()
}
