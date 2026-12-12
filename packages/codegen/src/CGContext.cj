package cjcj::codegen

import std.collection.*
import cjcj::chir.Attribute
import cjcj::chir.CHIRBuilder
import cjcj::chir.ClassDef
import cjcj::chir.ClassType
import cjcj::chir.CustomTypeDef
import cjcj::chir.CustomType
import cjcj::chir.DebugLocation
import cjcj::chir.ExprKind
import cjcj::chir.Expression
import cjcj::chir.Function
import cjcj::chir.GlobalVar
import cjcj::chir.Package
import cjcj::chir.Type
import cjcj::chir.Value
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.GlobalOptions
import cjcj::utils.CJC_ASSERT

public class CallBaseToReplaceInfo {
    public let callWithoutTI: LLVMValueRef
    public let cgFuncCaller: CGFunction
    public let cgFuncCallee: CGFunction
    public let thisParamType: Type
    public let isCalleeMutOrCtor: Bool

    public init(callWithoutTI: LLVMValueRef, cgFuncCaller: CGFunction, cgFuncCallee: CGFunction, thisParamType: Type,
        isCalleeMutOrCtor: Bool) {
        this.callWithoutTI = callWithoutTI
        this.cgFuncCaller = cgFuncCaller
        this.cgFuncCallee = cgFuncCallee
        this.thisParamType = thisParamType
        this.isCalleeMutOrCtor = isCalleeMutOrCtor
    }
}

public class VirtualCallInfo4LICM {
    public let prepForVirtualCallBB: LLVMBasicBlockRef
    public var lookupVirtualInst: LLVMValueRef
    public var getOuterTypeInst: LLVMValueRef = LLVMNullValue()
    public let thisType: Type
    public let outerType: ClassType
    public let virtualMethodOffset: UInt64

    public init(prepForVirtualCallBB: LLVMBasicBlockRef, lookupVirtualInst: LLVMValueRef, thisType: Type,
        outerType: ClassType, virtualMethodOffset: UInt64) {
        this.prepForVirtualCallBB = prepForVirtualCallBB
        this.lookupVirtualInst = lookupVirtualInst
        this.thisType = thisType
        this.outerType = outerType
        this.virtualMethodOffset = virtualMethodOffset
    }

    public func SetLookupVirtualInst(inst: LLVMValueRef): Unit {
        lookupVirtualInst = inst
    }

    public func SetGetOuterTypeInst(inst: LLVMValueRef): Unit {
        getOuterTypeInst = inst
    }
}

public class PartialOrderPair {
    public let smaller: LLVMValueRef
    public let bigger: LLVMValueRef
    public init(smaller: LLVMValueRef, bigger: LLVMValueRef) {
        this.smaller = smaller
        this.bigger = bigger
    }
}

public class CGContext {
    private let subCHIRPackage: SubCHIRPackage
    private let cgPkgContext: CGPkgContext
    private let llvmContext: LLVMContextHandle
    // Each CGU owns the detached CHIR node used to report arena expression locations.
    internal let localDiagnosticPosition = Expression(ExprKind.DEBUGEXPR, None)
    private let defaultChirType2CGTypeMap: HashMap<Type, CGType> = HashMap<Type, CGType>()
    private let chirType2CGTypeMap:
        HashMap<Int64, ArrayList<(CGTypeCacheKey, HashMap<Type, CGType>)>> =
        HashMap<Int64, ArrayList<(CGTypeCacheKey, HashMap<Type, CGType>)>>()
    private let valueAndBasePtrMap: HashMap<UIntNative, LLVMValueRef> = HashMap<UIntNative, LLVMValueRef>()
    private let provenHeapSlotAddrs: HashSet<UIntNative> = HashSet<UIntNative>()
    private let isTypeContainsRefCache: HashMap<UIntNative, Bool> = HashMap<UIntNative, Bool>()
    private let llvmTypeAlignments: HashMap<UIntNative, UInt32> = HashMap<UIntNative, UInt32>()
    private let unwindBlockStack: ArrayList<LLVMBasicBlockRef> = ArrayList<LLVMBasicBlockRef>()
    private let generatedStructType: TreeSet<String> = TreeSet<String>()
    private let globalsOfCompileUnit: HashSet<String> = HashSet<String>()
    private let staticGINames: HashSet<String> = HashSet<String>()
    private let reflectGeneratedStaticGINames: ArrayList<String> = ArrayList<String>()
    // Mirrors CodeGen/CGContext.h:468-470 genericTypeWithUpperBoundsMap.
    private let genericTypeWithUpperBoundsMap: HashMap<String, ArrayList<ArrayList<String>>> =
        HashMap<String, ArrayList<ArrayList<String>>>()
    private let cjStrings: HashMap<String, String> = HashMap<String, String>()
    private let privateCjStrings = HashSet<String>()
    private let codegenAddedFuncsOrVars: HashMap<String, HashSet<String>> = HashMap<String, HashSet<String>>()
    private let llvmUsedGVs: HashSet<String> = HashSet<String>()
    private let callBasesToInline: ArrayList<(LLVMValueRef, LLVMValueRef)> = ArrayList<(LLVMValueRef, LLVMValueRef)>()
    private let callBasesToReplace: ArrayList<CallBaseToReplaceInfo> = ArrayList<CallBaseToReplaceInfo>()
    private let virtualCallInfo4LICMMap: HashMap<UIntNative, ArrayList<VirtualCallInfo4LICM>> =
        HashMap<UIntNative, ArrayList<VirtualCallInfo4LICM>>()
    private let dependentPartialOrderOfTypes: ArrayList<PartialOrderPair> = ArrayList<PartialOrderPair>()
    private let debugLocOfRetExpr: HashMap<UIntNative, ArrayList<DebugLocation>> =
        HashMap<UIntNative, ArrayList<DebugLocation>>()
    private let nonRefBox2RefMap: HashMap<UIntNative, LLVMValueRef> = HashMap<UIntNative, LLVMValueRef>()
    private let vtableSizeMap: HashMap<CustomTypeDef, UInt16> = HashMap<CustomTypeDef, UInt16>()
    private var cjStringType: LLVMTypeRef = LLVMNullType()
    private var cjStringBacking: LLVMValueRef = LLVMNullValue()
    private var emptyMDTuple: LLVMMetadataRef = LLVMNullMetadata()
    private var arrayLengthRange: LLVMMetadataRef = LLVMNullMetadata()
    private var coldTrueBranchWeightsMD: LLVMMetadataRef = LLVMNullMetadata()
    private var coldFalseBranchWeightsMD: LLVMMetadataRef = LLVMNullMetadata()

    public var debugValue: LLVMValueRef = LLVMNullValue()
    public let genericParamsCacheMap: HashMap<UIntNative, HashMap<Int64, LLVMValueRef>> =
        HashMap<UIntNative, HashMap<Int64, LLVMValueRef>>()
    public let genericParamsSizeBlockLevelCacheMap: HashMap<UIntNative, HashMap<UIntNative, LLVMValueRef>> =
        HashMap<UIntNative, HashMap<UIntNative, LLVMValueRef>>()

    public init(subCHIRPackage: SubCHIRPackage, cgPkgContext: CGPkgContext,
        llvmContext!: LLVMContextHandle = LLVMContextHandle.Create()) {
        this.subCHIRPackage = subCHIRPackage
        this.cgPkgContext = cgPkgContext
        this.llvmContext = llvmContext
    }

    public func Clear(): Unit {
        defaultChirType2CGTypeMap.clear()
        chirType2CGTypeMap.clear()
        valueAndBasePtrMap.clear()
        provenHeapSlotAddrs.clear()
        isTypeContainsRefCache.clear()
        llvmTypeAlignments.clear()
        unwindBlockStack.clear()
        generatedStructType.clear()
        globalsOfCompileUnit.clear()
        staticGINames.clear()
        reflectGeneratedStaticGINames.clear()
        genericTypeWithUpperBoundsMap.clear()
        cjStrings.clear()
        privateCjStrings.clear()
        codegenAddedFuncsOrVars.clear()
        llvmUsedGVs.clear()
        callBasesToInline.clear()
        callBasesToReplace.clear()
        virtualCallInfo4LICMMap.clear()
        dependentPartialOrderOfTypes.clear()
        debugLocOfRetExpr.clear()
        nonRefBox2RefMap.clear()
        vtableSizeMap.clear()
        cjStringType = LLVMNullType()
        cjStringBacking = LLVMNullValue()
        emptyMDTuple = LLVMNullMetadata()
        arrayLengthRange = LLVMNullMetadata()
        coldTrueBranchWeightsMD = LLVMNullMetadata()
        coldFalseBranchWeightsMD = LLVMNullMetadata()
        genericParamsCacheMap.clear()
        genericParamsSizeBlockLevelCacheMap.clear()
        subCHIRPackage.Clear()
    }

    public func GetSubCHIRPackage(): SubCHIRPackage { return subCHIRPackage }
    public func GetCGPkgContext(): CGPkgContext { return cgPkgContext }
    public func GetCHIRBuilder(): CHIRBuilder { return cgPkgContext.GetCHIRBuilder() }
    public func GetCHIRPackage(): Package { return cgPkgContext.GetCHIRPackage() }
    public func GetCurrentPkgName(): String { return cgPkgContext.GetCurrentPkgName() }
    public func GetCompileOptions(): GlobalOptions { return cgPkgContext.GetGlobalOptions() }
    public func GetLLVMContext(): LLVMContextHandle { return llvmContext }
    public func GetCachedMangleMap(): CachedMangleMap { return cgPkgContext.GetCachedMangleMap() }
    public func IsCGParallelEnabled(): Bool { return cgPkgContext.IsCGParallelEnabled() }
    public func IsLineInfoEnabled(): Bool { return cgPkgContext.IsLineInfoEnabled() }
    public func AddLocalizedSymbol(symName: String): Unit { cgPkgContext.AddLocalizedSymbol(symName) }

    public func GetVTableSizeOf(introType: ClassType): UInt16 {
        let classDef = introType.GetClassDef()
        if (classDef.IsInterface()) {
            return 0u16
        }
        if (let Some(cached) <- vtableSizeMap.get(classDef)) {
            return cached
        }
        var count = 0u16
        var current: Option<ClassDef> = Some(classDef)
        while (let Some(def) <- current) {
            count++
            current = def.GetSuperClassDef()
        }
        vtableSizeMap.add(classDef, count)
        return count
    }

    public func IsCustomTypeOfOtherLLVMModule(chirType: Type): Bool {
        if (let Some(customType) <- (chirType as CustomType)) {
            let customDef = customType.GetCustomTypeDef()
            if (customDef.TestAttr(Attribute.IMPORTED)) {
                return true
            }
            return !subCHIRPackage.OwnsCustomDef(customDef)
        }
        return false
    }

    public func IsValueOfOtherLLVMModule(chirValue: Value): Bool {
        if (chirValue.TestAttr(Attribute.IMPORTED)) {
            return true
        }
        if (let Some(chirFunc) <- (chirValue as Function)) {
            // A cross-module reference to a generic struct method may be represented by a
            // body-less Function in selfhost.  The C++ model keeps the owning Function (and
            // therefore its body) here, so its IsFuncWithBody guard still reaches the split
            // ownership lookup.  Use the split's mangled-name ownership directly to preserve
            // the same single-emitter rule for the selfhost representation.
            return !subCHIRPackage.OwnsFunction(chirFunc)
        } else if (let Some(chirGV) <- (chirValue as GlobalVar)) {
            if (chirGV.IsGlobalVarWithInitializer()) {
                return !subCHIRPackage.OwnsGlobalVar(chirGV)
            }
        }
        return false
    }

    public func AddCallBaseToInline(callBase: LLVMValueRef, retInst: LLVMValueRef): Unit {
        callBasesToInline.add((callBase, retInst))
    }

    public func GetCallBasesToInline(): ArrayList<(LLVMValueRef, LLVMValueRef)> {
        let out = ArrayList<(LLVMValueRef, LLVMValueRef)>()
        for (item in callBasesToInline) {
            out.add(item)
        }
        return out
    }

    public func AddCallBaseToReplace(callBaseToReplaceInfo: CallBaseToReplaceInfo): Unit {
        callBasesToReplace.add(callBaseToReplaceInfo)
    }

    public func GetCallBasesToReplace(): ArrayList<CallBaseToReplaceInfo> {
        let out = ArrayList<CallBaseToReplaceInfo>()
        for (item in callBasesToReplace) {
            out.add(item)
        }
        return out
    }

    public func AddVirtualCallInfo4LICM(cgfunc: CGFunction, info: VirtualCallInfo4LICM): Unit {
        let key = cgfunc.GetRawFunction().toUIntNative()
        if (let Some(vec) <- virtualCallInfo4LICMMap.get(key)) {
            var idx = vec.size - 1
            while (idx >= 0) {
                if (vec[idx].prepForVirtualCallBB.toUIntNative() == info.prepForVirtualCallBB.toUIntNative()) {
                    return
                }
                idx--
            }
            vec.add(info)
            return
        }
        let vec = ArrayList<VirtualCallInfo4LICM>()
        vec.add(info)
        virtualCallInfo4LICMMap[key] = vec
    }

    public func SetGetOuterTypeInst(cgfunc: CGFunction, prepForVirtualCallBB: LLVMBasicBlockRef,
        getOuterTypeInst: LLVMValueRef): Unit {
        let vec = virtualCallInfo4LICMMap.get(cgfunc.GetRawFunction().toUIntNative()) ?? return
        var idx = vec.size - 1
        while (idx >= 0) {
            if (vec[idx].prepForVirtualCallBB.toUIntNative() == prepForVirtualCallBB.toUIntNative()) {
                vec[idx].SetGetOuterTypeInst(getOuterTypeInst)
                return
            }
            idx--
        }
    }

    public func GetVirtualCallInfo4LICM(cgfunc: CGFunction): ArrayList<VirtualCallInfo4LICM> {
        return virtualCallInfo4LICMMap.get(cgfunc.GetRawFunction().toUIntNative()) ?? ArrayList<VirtualCallInfo4LICM>()
    }

    public func AddDebugLocOfRetExpr(funcValue: LLVMValueRef, debugLoc: DebugLocation): Unit {
        let key = funcValue.toUIntNative()
        if (!debugLocOfRetExpr.contains(key)) {
            debugLocOfRetExpr[key] = ArrayList<DebugLocation>()
        }
        debugLocOfRetExpr[key].add(debugLoc)
    }

    public func GetDebugLocOfRetExpr(funcValue: LLVMValueRef): ArrayList<DebugLocation> {
        let key = funcValue.toUIntNative()
        if (!debugLocOfRetExpr.contains(key)) {
            debugLocOfRetExpr[key] = ArrayList<DebugLocation>()
        }
        return debugLocOfRetExpr[key]
    }

    public func SetBoxedValueMap(boxedRefVal: LLVMValueRef, originalNonRefVal: LLVMValueRef): Unit {
        if (!nonRefBox2RefMap.contains(boxedRefVal.toUIntNative())) {
            nonRefBox2RefMap[boxedRefVal.toUIntNative()] = originalNonRefVal
        }
    }

    public func GetOriginalNonRefValOfBoxedValue(boxedRefVal: LLVMValueRef): Option<LLVMValueRef> {
        return nonRefBox2RefMap.get(boxedRefVal.toUIntNative())
    }

    public func SetBasePtr(value: LLVMValueRef, basePtr: LLVMValueRef): Unit {
        valueAndBasePtrMap[value.toUIntNative()] = basePtr
    }

    public func GetBasePtrOf(value: LLVMValueRef): Option<LLVMValueRef> {
        return valueAndBasePtrMap.get(value.toUIntNative())
    }

    public func GetCjStringType(): LLVMTypeRef {
        if (!cjStringType.isNull()) {
            return cjStringType
        }
        let fields = ArrayList<LLVMTypeRef>()
        fields.add(unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmContext.raw), 1u32) })
        fields.add(unsafe { LLVMInt32TypeInContext(llvmContext.raw) })
        fields.add(unsafe { LLVMInt32TypeInContext(llvmContext.raw) })
        var result = LLVMNullType()
        try (nameCString = unsafe { LibC.mallocCString("record.std.core:String") }.asResource()) {
            result = unsafe { LLVMGetTypeByName2(llvmContext.raw, nameCString.value) }
            if (result.isNull()) {
                result = unsafe { LLVMStructCreateNamed(llvmContext.raw, nameCString.value) }
                SetStructTypeBody(result, fields)
            }
        }
        cjStringType = result
        return cjStringType
    }

    public func AddCJString(cjStringName: String, cjStringContent: String, privateLiteral!: Bool = false): Unit {
        cjStrings[cjStringName] = cjStringContent
        if (privateLiteral) { privateCjStrings.add(cjStringName) }
    }

    func IsPrivateCjString(name: String): Bool { return privateCjStrings.contains(name) }

    public func GetCJString(cjStringName: String): Option<String> {
        return cjStrings.get(cjStringName)
    }

    public func GetCJStringsRef(): HashMap<String, String> {
        return cjStrings
    }

    func GetCjStringBacking(): LLVMValueRef { return cjStringBacking }

    func GetOrCreateCjStringBacking(moduleHandle: LLVMModuleHandle): LLVMValueRef {
        if (!cjStringBacking.isNull()) { return cjStringBacking }
        let refType = CGType.GetRefType(llvmContext)
        try (name = unsafe { LibC.mallocCString(".cjstring.backing") }.asResource()) {
            unsafe {
                cjStringBacking = LLVMAddGlobal(moduleHandle.raw, refType, name.value)
                LLVMSetInitializer(cjStringBacking, LLVMConstNull(refType))
                LLVMSetLinkage(cjStringBacking, LLVMLinkageValue(LLVMLinkage.Private))
            }
        }
        addAttribute(cjStringBacking, CJGLOBAL_VALUE_ATTR)
        return cjStringBacking
    }

    public func GetCJStrings(): HashMap<String, String> {
        let out = HashMap<String, String>()
        for ((key, value) in cjStrings) { out[key] = value }
        return out
    }

    public func MarkProvenHeapSlot(addr: LLVMValueRef): Unit {
        if (!addr.isNull()) {
            provenHeapSlotAddrs.add(addr.toUIntNative())
        }
    }

    public func IsProvenHeapSlot(addr: LLVMValueRef): Bool {
        if (addr.isNull()) {
            return false
        }
        return provenHeapSlotAddrs.contains(addr.toUIntNative())
    }

    public func GetTypeContainsRef(llvmTy: LLVMTypeRef): Option<Bool> {
        return isTypeContainsRefCache.get(llvmTy.toUIntNative())
    }

    public func SetTypeContainsRef(llvmTy: LLVMTypeRef, containsRef: Bool): Unit {
        isTypeContainsRefCache[llvmTy.toUIntNative()] = containsRef
    }

    public func GetEmptyMDTuple(): LLVMMetadataRef {
        if (emptyMDTuple.isNull()) {
            emptyMDTuple = LLVMCreateMDTuple(llvmContext, ArrayList<LLVMMetadataRef>(0))
        }
        return emptyMDTuple
    }

    func GetArrayLengthRange(): LLVMMetadataRef {
        if (arrayLengthRange.isNull()) {
            let i64 = unsafe { LLVMInt64TypeInContext(llvmContext.raw) }
            let low = LLVMValueToMetadata(unsafe { LLVMConstInt(i64, 0u64, 0) })
            let high = LLVMValueToMetadata(unsafe { LLVMConstInt(i64, 1u64 << 63, 0) })
            arrayLengthRange = LLVMCreateMDTuple(llvmContext, ArrayList<LLVMMetadataRef>([low, high]))
        }
        return arrayLengthRange
    }

    private func BuildBranchWeightsMD(trueWeight: UInt64, falseWeight: UInt64): LLVMMetadataRef {
        let i32Ty = unsafe { LLVMInt32TypeInContext(llvmContext.raw) }
        let operands = ArrayList<LLVMMetadataRef>(3)
        operands.add(LLVMCreateMDString(llvmContext, "branch_weights"))
        operands.add(LLVMValueToMetadata(unsafe { LLVMConstInt(i32Ty, trueWeight, 0) }))
        operands.add(LLVMValueToMetadata(unsafe { LLVMConstInt(i32Ty, falseWeight, 0) }))
        return LLVMCreateMDTuple(llvmContext, operands)
    }

    public func GetColdTrueBranchWeightsMD(): LLVMMetadataRef {
        if (coldTrueBranchWeightsMD.isNull()) {
            coldTrueBranchWeightsMD = BuildBranchWeightsMD(1u64, 2000u64)
        }
        return coldTrueBranchWeightsMD
    }

    public func GetColdFalseBranchWeightsMD(): LLVMMetadataRef {
        if (coldFalseBranchWeightsMD.isNull()) {
            coldFalseBranchWeightsMD = BuildBranchWeightsMD(2000u64, 1u64)
        }
        return coldFalseBranchWeightsMD
    }

    public func AddCodeGenAddedFuncsOrVars(ty: Type, codegenAddedName: String): Unit {
        if (!cgPkgContext.GetGlobalOptions().enIncrementalCompilation) {
            return
        }
        if (let Some(customTy) <- (ty as CustomType)) {
            AddCodeGenAddedFuncsOrVars(customTy.GetCustomTypeDef().GetIdentifierWithoutPrefix(), codegenAddedName)
        }
    }

    func AddCodeGenAddedFuncsOrVars(declMangledName: String, codegenAddedName: String): Unit {
        if (!cgPkgContext.GetGlobalOptions().enIncrementalCompilation) { return }
        if (!codegenAddedFuncsOrVars.contains(declMangledName)) {
            codegenAddedFuncsOrVars[declMangledName] = HashSet<String>()
        }
        codegenAddedFuncsOrVars[declMangledName].add(codegenAddedName)
    }

    public func GetCodeGenAddedFuncsOrVars(): HashMap<String, HashSet<String>> {
        return codegenAddedFuncsOrVars
    }

    public func PushUnwindBlockStack(unwindBlock: LLVMBasicBlockRef): Unit {
        unwindBlockStack.add(unwindBlock)
    }

    public func TopUnwindBlockStack(): Option<LLVMBasicBlockRef> {
        if (unwindBlockStack.isEmpty()) {
            return None
        }
        let top = unwindBlockStack[unwindBlockStack.size - 1]
        if (top.isNull()) {
            return None
        }
        return top
    }

    public func PopUnwindBlockStack(): Unit {
        if (!unwindBlockStack.isEmpty()) {
            unwindBlockStack.remove(at: unwindBlockStack.size - 1)
        }
    }

    public func AddGeneratedStructType(structTypeName: String): Unit {
        CJC_ASSERT(!structTypeName.isEmpty())
        generatedStructType.add(structTypeName)
    }

    public func GetGeneratedStructType(): TreeSet<String> {
        return generatedStructType
    }

    public func IsGeneratedStructType(structTypeName: String): Bool {
        return generatedStructType.contains(structTypeName)
    }

    public func AddGlobalsOfCompileUnit(globalsName: String): Unit {
        globalsOfCompileUnit.add(globalsName)
    }

    public func IsGlobalsOfCompileUnit(globalsName: String): Bool {
        return globalsOfCompileUnit.contains(globalsName)
    }

    public func GlobalsOfCompileUnitHaveNul(): Bool {
        return CGContext.HasNulEntry(globalsOfCompileUnit)
    }

    // `haveNul` is GlobalsOfCompileUnitHaveNul() for the current content of the set and
    // `converted` is CGContext.CheckedString(globalsName).
    public func IsGlobalsOfCompileUnitCString(globalsName: CString, haveNul: Bool, converted: Option<String>): Bool {
        return CGContext.ContainsCString(globalsOfCompileUnit, haveNul, globalsName, converted)
    }

    public func RegisterStaticGIName(staticGIName: String): Unit {
        staticGINames.add(staticGIName)
    }

    public func GetStaticGINames(): HashSet<String> {
        return staticGINames
    }

    public func RegisterReflectGeneratedStaticGIName(staticGIName: String): Unit {
        reflectGeneratedStaticGINames.add(staticGIName)
    }

    public func GetReflectGeneratedStaticGINames(): ArrayList<String> {
        return reflectGeneratedStaticGINames
    }

    // Mirrors CodeGen/CGContext.h:329-336 CGContext::GetTINameArrayForUpperBounds.
    public static func GetTINameArrayForUpperBounds(upperBounds: ArrayList<Type>): ArrayList<String> {
        let result = ArrayList<String>()
        for (upperBound in upperBounds) {
            result.add(CGType.GetNameOfTypeInfoGV(DeRef(upperBound)))
        }
        return result
    }

    // Mirrors CodeGen/CGContext.h:338-356 CGContext::GetGenericTypeUniqueName.
    public func GetGenericTypeUniqueName(genericTypeName: String, upperBounds: ArrayList<Type>): String {
        return GetGenericTypeUniqueName(genericTypeName, CGContext.GetTINameArrayForUpperBounds(upperBounds))
    }

    func GetGenericTypeUniqueName(genericTypeName: String, expectedNames: ArrayList<String>): String {
        return GenericTypeUniqueName(genericTypeWithUpperBoundsMap, genericTypeName, expectedNames)
    }
    public func AddDependentPartialOrderOfTypes(smaller: LLVMValueRef, bigger: LLVMValueRef): Unit {
        for (pair in dependentPartialOrderOfTypes) {
            if (pair.smaller.toUIntNative() == smaller.toUIntNative() &&
                pair.bigger.toUIntNative() == bigger.toUIntNative()) {
                return
            }
        }
        dependentPartialOrderOfTypes.add(PartialOrderPair(smaller, bigger))
    }

    public func GetDependentPartialOrderOfTypes(): ArrayList<PartialOrderPair> {
        return dependentPartialOrderOfTypes
    }

    public func AddLLVMUsedVars(mangledNameOfGV: String): Unit {
        llvmUsedGVs.add(mangledNameOfGV)
    }

    public func GetLLVMUsedVars(): HashSet<String> {
        return llvmUsedGVs
    }

    public static func ContainsCString(values: HashSet<String>, name: CString): Bool {
        if (name.isNull()) {
            return false
        }
        for (value in values) {
            try (valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
                if (unsafe { strcmp(name, valueCString.value) } == 0) {
                    return true
                }
            }
        }
        return false
    }

    // Some entry has an embedded NUL byte. ContainsCString compares such an entry only up to that byte.
    public static func HasNulEntry(values: HashSet<String>): Bool {
        for (value in values) {
            if (value.indexOf(0u8).isSome()) {
                return true
            }
        }
        return false
    }

    // The NUL-terminated `name` as a String, None if it is null or not valid UTF-8.
    public static func CheckedString(name: CString): Option<String> {
        let converted: Option<String> = try {
            LLVMCStringToString(name)
        } catch (_: IllegalArgumentException) {
            None
        }
        return converted
    }

    // Same result as ContainsCString(values, name). `valuesHaveNul` is HasNulEntry(values) for the
    // current content of `values`, `converted` is CheckedString(name). Without NUL entries strcmp
    // equality is byte equality of the whole entry, so a valid UTF-8 name is one hash lookup.
    // NUL entries and names without a checked String use the strcmp scan.
    public static func ContainsCString(values: HashSet<String>, valuesHaveNul: Bool, name: CString,
        converted: Option<String>): Bool {
        if (name.isNull()) {
            return false
        }
        if (!valuesHaveNul) {
            if (let Some(text) <- converted) {
                return values.contains(text)
            }
        }
        return ContainsCString(values, name)
    }

    public func SetLLVMTypeAlignment(llvmType: LLVMTypeRef, alignment: UInt32): Unit {
        if (!llvmType.isNull()) { llvmTypeAlignments[llvmType.toUIntNative()] = alignment }
    }

    public func GetLLVMTypeAlignment(llvmType: LLVMTypeRef): Option<UInt32> {
        if (llvmType.isNull()) { return None }
        return llvmTypeAlignments.get(llvmType.toUIntNative())
    }

    private func FindCGType(extraInfo: TypeExtraInfo, chirTy: Type): Option<CGType> {
        let hashValue = CGTypeCacheHash(extraInfo)
        if (let Some(bucket) <- chirType2CGTypeMap.get(hashValue)) {
            for ((key, cache) in bucket) {
                if (key == extraInfo) {
                    return cache.get(chirTy)
                }
            }
        }
        return None
    }

    private func SetCGType(extraInfo: TypeExtraInfo, chirTy: Type, cgType: CGType): Unit {
        let hashValue = CGTypeCacheHash(extraInfo)
        if (let Some(bucket) <- chirType2CGTypeMap.get(hashValue)) {
            for ((key, cache) in bucket) {
                if (key == extraInfo) {
                    cache[chirTy] = cgType
                    return
                }
            }
            let cache = HashMap<Type, CGType>()
            cache[chirTy] = cgType
            bucket.add((CGTypeCacheKey(extraInfo), cache))
            return
        }
        let cache = HashMap<Type, CGType>()
        cache[chirTy] = cgType
        let bucket = ArrayList<(CGTypeCacheKey, HashMap<Type, CGType>)>()
        bucket.add((CGTypeCacheKey(extraInfo), cache))
        chirType2CGTypeMap[hashValue] = bucket
    }

    private func NormalizeCGType(ty: Type): Type {
        if (let Some(classTy) <- (ty as ClassType) && IsAutoEnvInstBaseType(ty)) {
            let base = classTy.GetSuperClassTy(builder: Some(GetCHIRBuilder())).getOrThrow()
            CJC_ASSERT(IsAutoEnvBaseType(base) && !base.GetTypeArgs().isEmpty())
            return base
        }
        return ty
    }

    public func GetOrCreateDefaultCGType(cgMod: CGModule, chirTy: Type): CGType {
        let normalizedTy = NormalizeCGType(chirTy)
        if (let Some(cached) <- defaultChirType2CGTypeMap.get(normalizedTy)) {
            if (!cached.HasIncompleteCFuncType()) {
                return cached
            }
        }
        let defaultExtraInfo = TypeExtraInfo()
        if (let Some(cached) <- FindCGType(defaultExtraInfo, normalizedTy)) {
            if (!cached.HasIncompleteCFuncType()) {
                defaultChirType2CGTypeMap[normalizedTy] = cached
                return cached
            }
        }
        let created = CGTypeMgr.GetConcreteCGTypeFor(cgMod, normalizedTy, extraInfo: defaultExtraInfo)
        SetCGType(defaultExtraInfo, normalizedTy, created)
        defaultChirType2CGTypeMap[normalizedTy] = created
        created.Complete()
        return created
    }

    public func GetOrCreateCGType(cgMod: CGModule, chirTy: Type, extraInfo: TypeExtraInfo): CGType {
        let normalizedTy = NormalizeCGType(chirTy)
        if (let Some(cached) <- FindCGType(extraInfo, normalizedTy)) {
            if (!cached.HasIncompleteCFuncType()) {
                return cached
            }
        }
        let created = CGTypeMgr.GetConcreteCGTypeFor(cgMod, normalizedTy, extraInfo: extraInfo)
        SetCGType(extraInfo, normalizedTy, created)
        created.Complete()
        return created
    }
}

func GenericTypeUniqueName(registry: HashMap<String, ArrayList<ArrayList<String>>>, genericTypeName: String,
    expectedNames: ArrayList<String>): String {
    if (let Some(upperBoundsVec) <- registry.get(genericTypeName)) {
        var idx: Int64 = 0
        while (idx < upperBoundsVec.size) {
            let currentNames = upperBoundsVec[idx]
            var same = currentNames.size == expectedNames.size
            var nameIdx: Int64 = 0
            while (same && nameIdx < currentNames.size) {
                if (currentNames[nameIdx] != expectedNames[nameIdx]) {
                    same = false
                }
                nameIdx++
            }
            if (same) {
                return genericTypeName + "." + idx.toString()
            }
            idx++
        }
        let newIndex = upperBoundsVec.size
        upperBoundsVec.add(expectedNames)
        return genericTypeName + "." + newIndex.toString()
    } else {
        let upperBoundsVec = ArrayList<ArrayList<String>>()
        upperBoundsVec.add(expectedNames)
        registry[genericTypeName] = upperBoundsVec
        return genericTypeName + ".0"
    }
}
