package cjcj::codegen

import std.collection.*
import std.sort.*
import cjcj::basic.Errorln
import cjcj::chir.Attribute
import cjcj::chir.CustomTypeDef
import cjcj::chir.Function
import cjcj::chir.GlobalVar
import cjcj::chir.Package
import cjcj::option.GlobalOptions
@When[os == "Windows"]
import cjcj::basic.StringConvertor
import cjcj::utils.{CJC_ASSERT, FileUtil, REFLECT_PACKAGE_NAME}

private var counter: Int64 = 0

private func GetSubCHIRPackageIdx(splitNum: Int64): Int64 {
    let idx = counter % splitNum
    counter++
    return idx
}

public func DumpIR(llvmModule: LLVMModuleHandle, filePath: String): Unit {
    if (filePath.isEmpty()) {
        print(llvmModule.PrintToString())
        return
    }
    @When[os == "Windows"]
    let tempPath = StringConvertor.NormalizeStringToUTF8(filePath)
    @When[os == "Windows"]
    let normalizedPath = if (let Some(value) <- tempPath) {
        value
    } else {
        CJC_ASSERT(false)
        filePath
    }
    @When[os != "Windows"]
    let normalizedPath = filePath
    let _ = FileUtil.WriteToFile(normalizedPath, llvmModule.PrintToString())
}

public func SaveToBitcodeFile(module: LLVMModuleHandle, bcFilePath: String): Bool {
    @When[os == "Windows"]
    let tempPath = StringConvertor.NormalizeStringToUTF8(bcFilePath)
    @When[os == "Windows"]
    let path = if (let Some(value) <- tempPath) {
        value
    } else {
        CJC_ASSERT(false)
        bcFilePath
    }
    @When[os != "Windows"]
    let path = bcFilePath
    let result = LLVMWriteBitcodeToFileChecked(module, path)
    if (!result.ok) {
        Errorln("Failed to write bitcode to file:" + result.message)
        return false
    }
    return true
}

public class SubCHIRPackage {
    public var mainModule: Bool = false
    public var subCHIRPackageIdx: Int64 = 0
    public var exprNumInChirFuncs: Int64 = 0
    public var splitNum: Int64
    public let chirCustomDefs: ArrayList<CustomTypeDef> = ArrayList<CustomTypeDef>()
    public let chirGVs: ArrayList<GlobalVar> = ArrayList<GlobalVar>()
    public let chirFuncs: ArrayList<Function> = ArrayList<Function>()
    public let chirForeigns: ArrayList<Function> = ArrayList<Function>()
    public let chirImportedCFuncs: ArrayList<Function> = ArrayList<Function>()
    private let ownedCustomDefNames: HashSet<String> = HashSet<String>()
    private let ownedGlobalVarNames: HashSet<String> = HashSet<String>()
    private let ownedFuncNames: HashSet<String> = HashSet<String>()
    private let ownedForeignNames: HashSet<String> = HashSet<String>()
    private let ownedImportedCFuncNames: HashSet<String> = HashSet<String>()
    private let ownedTypeTemplateNames: HashSet<String> = HashSet<String>()

    public init(splitNum: Int64) {
        this.splitNum = splitNum
        subCHIRPackageIdx = GetSubCHIRPackageIdx(splitNum)
    }

    public func Clear(): Unit {
        chirCustomDefs.clear()
        chirGVs.clear()
        chirFuncs.clear()
        chirForeigns.clear()
        chirImportedCFuncs.clear()
        ownedCustomDefNames.clear()
        ownedGlobalVarNames.clear()
        ownedFuncNames.clear()
        ownedForeignNames.clear()
        ownedImportedCFuncNames.clear()
        ownedTypeTemplateNames.clear()
    }

    public func OwnsCustomDef(def: CustomTypeDef): Bool {
        let name = def.GetIdentifierWithoutPrefix()
        if (ownedCustomDefNames.size == chirCustomDefs.size) {
            return ownedCustomDefNames.contains(name)
        }
        for (ownedDef in chirCustomDefs) {
            if (ownedDef.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func OwnsGlobalVar(globalVar: GlobalVar): Bool {
        let name = globalVar.GetIdentifierWithoutPrefix()
        if (ownedGlobalVarNames.size == chirGVs.size) {
            return ownedGlobalVarNames.contains(name)
        }
        for (ownedGV in chirGVs) {
            if (ownedGV.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func AddGlobalVar(globalVar: GlobalVar): Bool {
        let name = globalVar.GetIdentifierWithoutPrefix()
        if (ownedGlobalVarNames.contains(name)) {
            return false
        }
        ownedGlobalVarNames.add(name)
        chirGVs.add(globalVar)
        return true
    }

    public func AddCustomDef(def: CustomTypeDef): Bool {
        let name = def.GetIdentifierWithoutPrefix()
        if (ownedCustomDefNames.contains(name)) {
            return false
        }
        ownedCustomDefNames.add(name)
        chirCustomDefs.add(def)
        return true
    }

    public func OwnsFunction(fn: Function): Bool {
        let name = fn.GetIdentifierWithoutPrefix()
        if (ownedFuncNames.size == chirFuncs.size) {
            return ownedFuncNames.contains(name)
        }
        for (ownedFn in chirFuncs) {
            if (ownedFn.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func AddFunction(fn: Function): Bool {
        return AddFunctionTo(chirFuncs, ownedFuncNames, fn)
    }

    private func AddFunctionTo(functions: ArrayList<Function>, names: HashSet<String>, fn: Function): Bool {
        let name = fn.GetIdentifierWithoutPrefix()
        if (names.contains(name)) {
            return false
        }
        names.add(name)
        functions.add(fn)
        return true
    }

    public func AddForeign(fn: Function): Bool {
        return AddFunctionTo(chirForeigns, ownedForeignNames, fn)
    }

    public func AddImportedCFunc(fn: Function): Bool {
        return AddFunctionTo(chirImportedCFuncs, ownedImportedCFuncNames, fn)
    }

    public func SortOwnedLists(): Unit {
        SortCustomDefsByIdentifier(chirCustomDefs)
        SortGlobalVarsByIdentifier(chirGVs)
        SortFunctionsByIdentifier(chirFuncs)
        SortFunctionsByIdentifier(chirForeigns)
        SortFunctionsByIdentifier(chirImportedCFuncs)
    }

    public func AddOwnedTypeTemplateName(name: String): Unit {
        ownedTypeTemplateNames.add(name)
    }

    public func OwnsTypeTemplateName(name: String): Bool {
        return ownedTypeTemplateNames.contains(name)
    }
}

private func CompareIdentifiers(left: String, right: String): Ordering {
    if (left < right) {
        return Ordering.LT
    } else if (left > right) {
        return Ordering.GT
    }
    return Ordering.EQ
}

private func SortCustomDefsByIdentifier(items: ArrayList<CustomTypeDef>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: CustomTypeDef, right: CustomTypeDef =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortGlobalVarsByIdentifier(items: ArrayList<GlobalVar>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: GlobalVar, right: GlobalVar =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortFunctionsByIdentifier(items: ArrayList<Function>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: Function, right: Function =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private class FunctionSplitItem {
    let exprNum: Int64
    let fn: Function

    init(exprNum: Int64, fn: Function) {
        this.exprNum = exprNum
        this.fn = fn
    }
}

private class SubCHIRPackagesCache {
    var splitNum: Option<Int64> = None
    let classesCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let enumsCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let structsCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let extendDefCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let gvsCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let funcsCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let foreignsCache: HashMap<String, Int64> = HashMap<String, Int64>()
    let importedCFuncsCache: HashMap<String, Int64> = HashMap<String, Int64>()
}

public class CHIRSplitter {
    private let cgPkgCtx: CGPkgContext
    private var splitNum: Int64 = 0
    private var index: Int64 = 0
    private let subCHIRPackagesCache: SubCHIRPackagesCache = SubCHIRPackagesCache()

    public init(cgPkgCtx: CGPkgContext) {
        this.cgPkgCtx = cgPkgCtx
    }

    public func SplitCHIRPackage(): ArrayList<SubCHIRPackage> {
        LoadSubCHIRPackagesInfo()
        CalcSplitsNum()
        index = 0
        let packages = ArrayList<SubCHIRPackage>()
        var idx: Int64 = 0
        while (idx < splitNum) {
            let subPackage = SubCHIRPackage(splitNum)
            packages.add(subPackage)
            idx++
        }
        SplitCHIRFuncs(packages)
        SplitCHIRClasses(packages)
        SplitCHIREnums(packages)
        SplitCHIRStructs(packages)
        SplitCHIRExtends(packages)
        SplitCHIRGlobalVars(packages)
        SplitCHIRImportedCFuncs(packages)
        for (subPackage in packages) {
            subPackage.SortOwnedLists()
        }
        SaveSubCHIRPackagesInfo()
        RegisterOwnedTypeTemplates(packages)
        return packages
    }

    public static func ComputeAdaptiveSplitNum(options: GlobalOptions, chirPkg: Package): Int64 {
        if (!options.adaptiveOptimizedAPC) {
            return 1
        }
        let availJobs = if (options.jobs.hasValue && options.jobs.value > 0u64) {
            Int64(options.jobs.value)
        } else {
            1
        }
        if (availJobs <= 1) {
            return 1
        }
        let funcs = chirPkg.GetGlobalFuncsWithBody()
        let bodyFuncCount = funcs.size
        if (bodyFuncCount < 64) {
            return 1
        }
        var totalExprs: Int64 = 0
        var maxFuncExprs: Int64 = 0
        for (fn in funcs) {
            let exprCount = if (let Some(body) <- fn.GetBody()) { body.GetExpressionsNum() } else { 0 }
            totalExprs += exprCount
            if (exprCount > maxFuncExprs) {
                maxFuncExprs = exprCount
            }
        }
        // Amdahl-aware: exclude the single largest function because a single function cannot be split across modules,
        // and require remaining parallelizable expressions to be at least 15% of total expressions so a giant
        // monolithic function plus tiny helpers avoids partial-link overhead.
        let parallelizableExprs = totalExprs - maxFuncExprs
        if (parallelizableExprs < 6000 || parallelizableExprs * 100 < totalExprs * 15) {
            return 1
        }
        var target: Int64 = if (bodyFuncCount >= 256 && parallelizableExprs >= 30000) {
            8
        } else if (bodyFuncCount >= 128 && parallelizableExprs >= 12000) {
            4
        } else {
            2
        }
        if (target > availJobs) {
            target = availJobs
        }
        if (target > bodyFuncCount) {
            target = bodyFuncCount
        }
        return if (target < 1) { 1 } else { target }
    }

    private func CalcSplitsNum(): Unit {
        if (let Some(cachedSplitNum) <- subCHIRPackagesCache.splitNum) {
            splitNum = cachedSplitNum
            return
        }
        let options = cgPkgCtx.GetGlobalOptions()
        let chirPkg = cgPkgCtx.GetCHIRPackage()
        splitNum = if (options.adaptiveOptimizedAPC) {
            CHIRSplitter.ComputeAdaptiveSplitNum(options, chirPkg)
        } else if (options.aggressiveParallelCompile.hasValue) {
            Int64(options.aggressiveParallelCompile.value)
        } else {
            1
        }
        let bodyFuncCount = chirPkg.GetGlobalFuncsWithBody().size
        if (splitNum > bodyFuncCount) {
            splitNum = bodyFuncCount
        }
    }

    private func NextRoundRobinIndex(packages: ArrayList<SubCHIRPackage>): Int64 {
        let idx = index % packages.size
        index++
        return idx
    }

    private func FindLightestPackage(packages: ArrayList<SubCHIRPackage>): Int64 {
        var best: Int64 = 0
        var idx: Int64 = 1
        while (idx < packages.size) {
            if (packages[idx].exprNumInChirFuncs < packages[best].exprNumInChirFuncs ||
                (packages[idx].exprNumInChirFuncs == packages[best].exprNumInChirFuncs &&
                packages[idx].subCHIRPackageIdx < packages[best].subCHIRPackageIdx)) {
                best = idx
            }
            idx++
        }
        return best
    }

    private func FunctionExprNum(fn: Function): Int64 {
        if (let Some(body) <- fn.GetBody()) {
            return body.GetExpressionsNum()
        }
        return 0
    }

    private func FindIdxInCache(key: String): Int64 {
        if (subCHIRPackagesCache.classesCache.contains(key)) {
            return subCHIRPackagesCache.classesCache[key]
        }
        if (subCHIRPackagesCache.structsCache.contains(key)) {
            return subCHIRPackagesCache.structsCache[key]
        }
        if (subCHIRPackagesCache.enumsCache.contains(key)) {
            return subCHIRPackagesCache.enumsCache[key]
        }
        let idx = index % splitNum
        index++
        return idx
    }

    private func SplitCHIRFuncs(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        let chirPkg = cgPkgCtx.GetCHIRPackage()
        let packageInitFunc = chirPkg.GetPackageInitFunc()
        let literalInitFunc = chirPkg.GetPackageLiteralInitFunc()
        let toAnyFuncs = ArrayList<Function>()
        let normalFuncs = ArrayList<FunctionSplitItem>()
        for (fn in chirPkg.GetGlobalFuncsWithBody()) {
            if (chirPkg.GetName() == REFLECT_PACKAGE_NAME && fn.GetSrcCodeIdentifier() == "toAny") {
                toAnyFuncs.add(fn)
            } else if (!SameFunction(fn, packageInitFunc) && !SameFunction(fn, literalInitFunc)) {
                normalFuncs.add(FunctionSplitItem(FunctionExprNum(fn), fn))
            }
        }
        SplitSpecialFuncs(packages, packageInitFunc, literalInitFunc, toAnyFuncs)
        SplitNormalFuncs(packages, normalFuncs)
        SplitForeigns(packages)
        let orderedPackages = ArrayList<SubCHIRPackage>()
        for (subPackage in packages) {
            orderedPackages.add(subPackage)
        }
        for (subPackage in packages) {
            orderedPackages[subPackage.subCHIRPackageIdx] = subPackage
        }
        var packageIdx: Int64 = 0
        while (packageIdx < packages.size) {
            packages[packageIdx] = orderedPackages[packageIdx]
            packageIdx++
        }
    }

    private func SameFunction(fn: Function, other: Option<Function>): Bool {
        if (let Some(otherFn) <- other) {
            return fn.GetIdentifier() == otherFn.GetIdentifier()
        }
        return false
    }

    private func SplitSpecialFuncs(packages: ArrayList<SubCHIRPackage>, packageInitFunc: Option<Function>,
        literalInitFunc: Option<Function>, toAnyFuncs: ArrayList<Function>): Unit {
        if (let Some(initFn) <- packageInitFunc) {
            let initName = initFn.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.funcsCache.contains(initName)) {
                subCHIRPackagesCache.funcsCache[initName]
            } else {
                FindLightestPackage(packages)
            }
            packages[targetIndex].mainModule = true
            if (!subCHIRPackagesCache.funcsCache.contains(initName)) {
                subCHIRPackagesCache.funcsCache[initName] = targetIndex
            }
            if (packages[targetIndex].AddFunction(initFn)) {
                packages[targetIndex].exprNumInChirFuncs += FunctionExprNum(initFn)
            }
            if (let Some(literalFn) <- literalInitFunc) {
                let literalName = literalFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(literalName)) {
                    subCHIRPackagesCache.funcsCache[literalName] = targetIndex
                }
                if (packages[targetIndex].AddFunction(literalFn)) {
                    packages[targetIndex].exprNumInChirFuncs += FunctionExprNum(literalFn)
                }
            }
            for (toAnyFn in toAnyFuncs) {
                let toAnyName = toAnyFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(toAnyName)) {
                    subCHIRPackagesCache.funcsCache[toAnyName] = targetIndex
                }
                if (packages[targetIndex].AddFunction(toAnyFn)) {
                    packages[targetIndex].exprNumInChirFuncs += FunctionExprNum(toAnyFn)
                }
            }
        }
    }

    private func SplitNormalFuncs(packages: ArrayList<SubCHIRPackage>,
        normalFuncs: ArrayList<FunctionSplitItem>): Unit {
        sort(normalFuncs, by: { left: FunctionSplitItem, right: FunctionSplitItem =>
            if (left.exprNum < right.exprNum) {
                Ordering.LT
            } else if (left.exprNum > right.exprNum) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        var idx = normalFuncs.size - 1
        while (idx >= 0) {
            let item = normalFuncs[idx]
            let name = item.fn.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.funcsCache.contains(name)) {
                subCHIRPackagesCache.funcsCache[name]
            } else {
                FindLightestPackage(packages)
            }
            if (packages[targetIndex].AddFunction(item.fn)) {
                packages[targetIndex].exprNumInChirFuncs += item.exprNum
            }
            if (!subCHIRPackagesCache.funcsCache.contains(name)) {
                subCHIRPackagesCache.funcsCache[name] = targetIndex
            }
            idx--
        }
    }

    private func SplitForeigns(packages: ArrayList<SubCHIRPackage>): Unit {
        let chirPkg = cgPkgCtx.GetCHIRPackage()
        for (fn in chirPkg.GetGlobalFuncsWithoutBody()) {
            if (!fn.TestAttr(Attribute.FOREIGN) || fn.GetPackageName() != chirPkg.GetName()) {
                continue
            }
            let name = fn.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.foreignsCache.contains(name)) {
                subCHIRPackagesCache.foreignsCache[name]
            } else {
                FindLightestPackage(packages)
            }
            if (packages[targetIndex].AddForeign(fn)) {
                packages[targetIndex].exprNumInChirFuncs += 1
            }
            if (!subCHIRPackagesCache.foreignsCache.contains(name)) {
                subCHIRPackagesCache.foreignsCache[name] = targetIndex
            }
        }
    }

    private func SplitCHIRGlobalVars(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (globalVar in cgPkgCtx.GetCHIRPackage().GetGlobalVarsWithInit()) {
            let name = globalVar.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.gvsCache.contains(name)) {
                subCHIRPackagesCache.gvsCache[name]
            } else {
                NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddGlobalVar(globalVar)
            if (!subCHIRPackagesCache.gvsCache.contains(name)) {
                subCHIRPackagesCache.gvsCache[name] = targetIndex
            }
        }
    }

    private func SplitCHIRClasses(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (customDef in cgPkgCtx.GetCHIRPackage().GetClasses()) {
            var targetIndex: Int64 = 0
            if (cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
                let key = customDef.GetPackageName() + ":" + customDef.GetSrcCodeIdentifier()
                targetIndex = FindIdxInCache(key)
                if (!subCHIRPackagesCache.classesCache.contains(key)) {
                    subCHIRPackagesCache.classesCache[key] = targetIndex
                }
            } else {
                targetIndex = NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddCustomDef(customDef)
        }
    }

    private func SplitCHIREnums(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (customDef in cgPkgCtx.GetCHIRPackage().GetEnums()) {
            var targetIndex: Int64 = 0
            if (cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
                let key = customDef.GetPackageName() + ":" + customDef.GetSrcCodeIdentifier()
                targetIndex = FindIdxInCache(key)
                if (!subCHIRPackagesCache.enumsCache.contains(key)) {
                    subCHIRPackagesCache.enumsCache[key] = targetIndex
                }
            } else {
                targetIndex = NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddCustomDef(customDef)
        }
        for (customDef in cgPkgCtx.GetCHIRPackage().GetImportedEnums()) {
            var targetIndex: Int64 = 0
            if (cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
                let key = customDef.GetPackageName() + ":" + customDef.GetSrcCodeIdentifier()
                targetIndex = FindIdxInCache(key)
                if (!subCHIRPackagesCache.enumsCache.contains(key)) {
                    subCHIRPackagesCache.enumsCache[key] = targetIndex
                }
            } else {
                targetIndex = NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddCustomDef(customDef)
        }
    }

    private func SplitCHIRStructs(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (customDef in cgPkgCtx.GetCHIRPackage().GetStructs()) {
            var targetIndex: Int64 = 0
            if (cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
                let key = customDef.GetPackageName() + ":" + customDef.GetSrcCodeIdentifier()
                targetIndex = FindIdxInCache(key)
                if (!subCHIRPackagesCache.structsCache.contains(key)) {
                    subCHIRPackagesCache.structsCache[key] = targetIndex
                }
            } else {
                targetIndex = NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddCustomDef(customDef)
        }
    }

    private func SplitCHIRExtends(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (customDef in cgPkgCtx.GetCHIRPackage().GetExtends()) {
            let key = customDef.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.extendDefCache.contains(key)) {
                subCHIRPackagesCache.extendDefCache[key]
            } else {
                NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddCustomDef(customDef)
            if (!subCHIRPackagesCache.extendDefCache.contains(key)) {
                subCHIRPackagesCache.extendDefCache[key] = targetIndex
            }
        }
    }

    private func SplitCHIRImportedCFuncs(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (fn in cgPkgCtx.GetCHIRPackage().GetGlobalFuncsWithoutBody()) {
            let isCFunc = if (let Some(funcTy) <- fn.GetFuncType()) {
                funcTy.IsCFunc()
            } else {
                false
            }
            if (!isCFunc || (!fn.TestAttr(Attribute.PRIVATE) && !fn.TestAttr(Attribute.FOREIGN))) {
                continue
            }
            let name = fn.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.importedCFuncsCache.contains(name)) {
                subCHIRPackagesCache.importedCFuncsCache[name]
            } else {
                NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddImportedCFunc(fn)
            if (!subCHIRPackagesCache.importedCFuncsCache.contains(name)) {
                subCHIRPackagesCache.importedCFuncsCache[name] = targetIndex
            }
        }
    }

    private func LoadSubCHIRPackagesInfo(): Unit {
        if (!cgPkgCtx.IsIncrementEnabled()) {
            return
        }

        let rawPath = cgPkgCtx.GetGlobalOptions().GenerateCachedPathNameForCodeGen(cgPkgCtx.GetCurrentPkgName(), ".cgCache")
        if (!FileUtil.FileExist(rawPath)) {
            return
        }
        @When[os == "Windows"]
        let tempPath = StringConvertor.NormalizeStringToUTF8(rawPath)
        @When[os == "Windows"]
        let path = if (let Some(value) <- tempPath) {
            value
        } else {
            CJC_ASSERT(false)
            rawPath
        }
        @When[os != "Windows"]
        let path = rawPath

        try (context = LLVMContextHandle.Create()) {
            var parseResult = LLVMParseIRFile(context, path, name: path)
            if (!parseResult.ok) {
                parseResult = LLVMParseBitcodeFile(context, path, name: path)
            }
            if (!parseResult.ok) {
                throw IllegalStateException(parseResult.message)
            }
            let module = parseResult.module

            CJC_ASSERT(!LLVMGetNamedMetadata(module, "splitNum").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "splitNum")) {
                let operands = LLVMGetMDNodeOperands(mdNode)
                subCHIRPackagesCache.splitNum = Int64(unsafe { LLVMConstIntGetZExtValue(operands[0]) })
            }

            let parseEntries = { mdNode: LLVMValueRef =>
                let operands = LLVMGetMDNodeOperands(mdNode)
                let name = if (let Some(value) <- LLVMGetMDStringValue(operands[0])) {
                    value
                } else {
                    CJC_ASSERT(false)
                    ""
                }
                let idx = Int64(unsafe { LLVMConstIntGetZExtValue(operands[1]) })
                (name, idx)
            }

            CJC_ASSERT(!LLVMGetNamedMetadata(module, "classes").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "classes")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.classesCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "enums").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "enums")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.enumsCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "structs").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "structs")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.structsCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "extends").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "extends")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.extendDefCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "gvs").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "gvs")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.gvsCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "funcs").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "funcs")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.funcsCache[name] = idx
            }
            CJC_ASSERT(!LLVMGetNamedMetadata(module, "foreigns").isNull())
            for (mdNode in LLVMGetNamedMetadataOperandValues(module, "foreigns")) {
                let (name, idx) = parseEntries(mdNode)
                subCHIRPackagesCache.foreignsCache[name] = idx
            }
            module.close()
        }
    }

    private func SaveSubCHIRPackagesInfo(): Unit {
        if (!cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
            return
        }

        try (context = LLVMContextHandle.Create(), module = LLVMModuleHandle.Create(cgPkgCtx.GetCurrentPkgName(), context)) {
            LLVMGetOrInsertNamedMetadata(module, "splitNum")
            LLVMAddNamedMetadataOperand(module, "splitNum",
                LLVMCreateMDTuple(context, CreateUInt32Metadata(context, UInt64(splitNum))))
            let options = cgPkgCtx.GetGlobalOptions()
            if (options.aggressiveParallelCompileSplitNum.hasValue) {
                LLVMGetOrInsertNamedMetadata(module, "apcSplitNum")
                LLVMAddNamedMetadataOperand(module, "apcSplitNum", LLVMCreateMDTuple(context,
                    CreateUInt32Metadata(context, options.aggressiveParallelCompileSplitNum.value)))
            }

            LLVMGetOrInsertNamedMetadata(module, "classes")
            let classEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.classesCache) {
                classEntries.add((name, idx))
            }
            sort(classEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (klass in classEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, klass[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(klass[1])))
                LLVMAddNamedMetadataOperand(module, "classes", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "enums")
            let enumEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.enumsCache) {
                enumEntries.add((name, idx))
            }
            sort(enumEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (en in enumEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, en[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(en[1])))
                LLVMAddNamedMetadataOperand(module, "enums", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "structs")
            let structEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.structsCache) {
                structEntries.add((name, idx))
            }
            sort(structEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (st in structEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, st[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(st[1])))
                LLVMAddNamedMetadataOperand(module, "structs", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "extends")
            let extendEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.extendDefCache) {
                extendEntries.add((name, idx))
            }
            sort(extendEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (extendEntry in extendEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, extendEntry[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(extendEntry[1])))
                LLVMAddNamedMetadataOperand(module, "extends", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "gvs")
            let gvEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.gvsCache) {
                gvEntries.add((name, idx))
            }
            sort(gvEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (gv in gvEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, gv[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(gv[1])))
                LLVMAddNamedMetadataOperand(module, "gvs", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "funcs")
            let funcEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.funcsCache) {
                funcEntries.add((name, idx))
            }
            sort(funcEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (funcEntry in funcEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, funcEntry[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(funcEntry[1])))
                LLVMAddNamedMetadataOperand(module, "funcs", LLVMCreateMDTuple(context, operands))
            }

            LLVMGetOrInsertNamedMetadata(module, "foreigns")
            let foreignEntries = ArrayList<(String, Int64)>()
            for ((name, idx) in subCHIRPackagesCache.foreignsCache) {
                foreignEntries.add((name, idx))
            }
            sort(foreignEntries, by: { left: (String, Int64), right: (String, Int64) =>
                if (left[0] < right[0]) { Ordering.LT } else if (left[0] > right[0]) { Ordering.GT } else { Ordering.EQ }
            }, stable: true)
            for (foreignEntry in foreignEntries) {
                let operands = ArrayList<LLVMMetadataRef>()
                operands.add(LLVMCreateMDString(context, foreignEntry[0]))
                operands.add(CreateUInt32Metadata(context, UInt64(foreignEntry[1])))
                LLVMAddNamedMetadataOperand(module, "foreigns", LLVMCreateMDTuple(context, operands))
            }

            let rawPath = cgPkgCtx.GetGlobalOptions().GenerateCachedPathNameForCodeGen(cgPkgCtx.GetCurrentPkgName(), ".cgCache")
            @When[os == "Windows"]
            let tempPath = StringConvertor.NormalizeStringToUTF8(rawPath)
            @When[os == "Windows"]
            let path = if (let Some(value) <- tempPath) {
                value
            } else {
                CJC_ASSERT(false)
                rawPath
            }
            @When[os != "Windows"]
            let path = rawPath
            if (cgPkgCtx.GetGlobalOptions().NeedDumpIRToFile()) {
                DumpIR(module, path)
            } else {
                let _ = SaveToBitcodeFile(module, path)
            }
        }
    }

    private func RegisterOwnedTypeTemplates(packages: ArrayList<SubCHIRPackage>): Unit {
        let seen = HashSet<String>()
        for (subPackage in packages) {
            for (customDef in subPackage.chirCustomDefs) {
                if (customDef.IsExtend() || !customDef.IsGenericDef()) {
                    continue
                }
                if (let Some(customTy) <- customDef.GetType()) {
                    let typeTemplateName = CGType.GetNameOfTypeTemplateGV(customTy)
                    if (!seen.contains(typeTemplateName)) {
                        seen.add(typeTemplateName)
                        subPackage.AddOwnedTypeTemplateName(typeTemplateName)
                    }
                }
            }
        }
    }
}
