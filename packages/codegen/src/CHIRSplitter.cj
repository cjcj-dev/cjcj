package cjcj::codegen

import std.collection.*
import std.sort.*
import cjcj::basic.Linkage as CHIRLinkage
import cjcj::basic.Errorln
import cjcj::chir.{ARENA_FUNCTION, ARENA_INVALID_ID, ArenaExprKind, ArenaValueTag, ArenaSpan, BlockId, ChirArenaPackage, ChirFuncArena}
import cjcj::chir.{ApplyBase, Block, BlockGroup, DynamicDispatch, DynamicDispatchWithException, ExprKind, FuncKind, GetInstantiateValue}
import cjcj::option.{OptimizationLevel, enumIndex}
import cjcj::chir.Attribute
import cjcj::chir.CustomTypeDef
import cjcj::chir.Function
import cjcj::chir.GlobalVar
import cjcj::chir.Package
import cjcj::option.GlobalOptions
@When[os == "Windows"]
import cjcj::basic.StringConvertor
import cjcj::utils.{CJC_ASSERT, FileUtil, ProfileRecorder, REFLECT_PACKAGE_NAME}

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
    internal var importedExprNum: Int64 = 0
    public var splitNum: Int64
    public let chirCustomDefs: ArrayList<CustomTypeDef> = ArrayList<CustomTypeDef>()
    public let chirGVs: ArrayList<GlobalVar> = ArrayList<GlobalVar>()
    public let chirFuncs: ArrayList<Function> = ArrayList<Function>()
    public let chirImportedInlineFuncs = ArrayList<Function>()
    private let importedInlineFuncNames = HashSet<String>()
    public let chirForeigns: ArrayList<Function> = ArrayList<Function>()
    public let chirImportedCFuncs: ArrayList<Function> = ArrayList<Function>()
    private let ownedCustomDefNames: HashSet<String> = HashSet<String>()
    private let ownedGlobalVarNames: HashSet<String> = HashSet<String>()
    private let ownedFuncNames: HashSet<String> = HashSet<String>()
    private let ownedForeignNames: HashSet<String> = HashSet<String>()
    private let ownedImportedCFuncNames: HashSet<String> = HashSet<String>()
    private let ownedTypeTemplateNames: HashSet<String> = HashSet<String>()

    public init(splitNum: Int64, index!: Int64 = 0) {
        this.splitNum = splitNum
        subCHIRPackageIdx = index
    }

    public func Clear(): Unit {
        chirCustomDefs.clear()
        chirGVs.clear()
        chirFuncs.clear()
        importedExprNum = 0
        chirImportedInlineFuncs.clear()
        importedInlineFuncNames.clear()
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

    internal func AddImportedInlineFunc(fn: Function): Bool {
        return AddFunctionTo(chirImportedInlineFuncs, importedInlineFuncNames, fn)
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
        SortFunctionsByIdentifier(chirImportedInlineFuncs)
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

private open class FunctionSplitItem {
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

private func HasExecutableBody(fn: Function, arenaPackage: Option<ChirArenaPackage>): Bool {
    if (let Some(pkg) <- arenaPackage) { return GetExecutableArenaBody(pkg, fn).isSome() }
    return fn.IsFuncWithBody()
}

func CodeGenDefinedFunctions(pkg: Package, arenaPackage: Option<ChirArenaPackage>): ArrayList<Function> {
    if (arenaPackage.isNone()) { return pkg.GetGlobalFuncsWithBody() }
    let result = ArrayList<Function>()
    for (fn in pkg.GetGlobalFunctionsRef() where HasExecutableBody(fn, arenaPackage)) {
        result.add(fn)
    }
    return result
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
            let subPackage = SubCHIRPackage(splitNum, index: idx)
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
        // An initial incremental build may write a cache even without an old one.
        // Keep its indices stable. mainModule stays with the package initializer.
        if (packages.size > 1 && !cgPkgCtx.IsIncrementEnabled() && !cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
            sort(packages, by: { a: SubCHIRPackage, b: SubCHIRPackage =>
                let loadA = a.exprNumInChirFuncs + a.importedExprNum
                let loadB = b.exprNumInChirFuncs + b.importedExprNum
                if (loadA != loadB) { loadB.compare(loadA) }
                else if (!a.chirFuncs.isEmpty() && !b.chirFuncs.isEmpty()) {
                    CompareIdentifiers(a.chirFuncs[0].GetIdentifierWithoutPrefix(), b.chirFuncs[0].GetIdentifierWithoutPrefix())
                } else if (a.chirFuncs.isEmpty() != b.chirFuncs.isEmpty()) { b.chirFuncs.size.compare(a.chirFuncs.size) }
                else { a.subCHIRPackageIdx.compare(b.subCHIRPackageIdx) }
            })
            for (i in 0..packages.size) { packages[i].subCHIRPackageIdx = i }
        }
        return packages
    }

    public static func ComputeAdaptiveSplitNum(options: GlobalOptions, chirPkg: Package,
        arenaPackage!: Option<ChirArenaPackage> = None): Int64 {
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
        let funcs = CodeGenDefinedFunctions(chirPkg, arenaPackage)
        let bodyFuncCount = funcs.size
        if (options.enableTimer) { ProfileRecorder.RecordCodeInfo("CHIR split bodies", bodyFuncCount) }
        if (bodyFuncCount < 32) {
            if (options.enableTimer) { ProfileRecorder.RecordCodeInfo("CHIR split modules", 1) }
            return 1
        }
        var totalExprs: Int64 = 0
        var maxFuncExprs: Int64 = 0
        for (fn in funcs) {
            let exprCount = SplitFunctionExprNum(fn, arenaPackage)
            totalExprs += exprCount
            if (exprCount > maxFuncExprs) {
                maxFuncExprs = exprCount
            }
        }
        // Discount the largest body: its work cannot be split across modules.
        let rest = totalExprs - maxFuncExprs
        let target = if (rest < 1500 || (rest < 2500 && rest * 100 < totalExprs * 15)) {
            1
        } else if (bodyFuncCount >= 1024 && rest >= 50000) {
            24
        } else if (bodyFuncCount >= 384 && rest >= 12000) {
            12
        } else if (bodyFuncCount >= 256 && rest >= 16000) {
            8
        } else if (bodyFuncCount >= 128 && rest >= 4500) {
            4
        } else if (bodyFuncCount >= 96 && rest >= 2500) {
            3
        } else {
            2
        }
        // When one indivisible function holds over 85% of the work, additional
        // modules mostly separate the much smaller callers from their callees.
        let width = if (rest * 100 < totalExprs * 15) { SplitMin(target, 2) } else { target }
        let count = SplitMin(width, availJobs)
        if (options.enableTimer) {
            ProfileRecorder.RecordCodeInfo("CHIR split total expressions", totalExprs)
            ProfileRecorder.RecordCodeInfo("CHIR split remaining expressions", rest)
            ProfileRecorder.RecordCodeInfo("CHIR split modules", count)
        }
        return count
    }

    private func CalcSplitsNum(): Unit {
        if (let Some(cachedSplitNum) <- subCHIRPackagesCache.splitNum) {
            splitNum = cachedSplitNum
            return
        }
        let options = cgPkgCtx.GetGlobalOptions()
        let chirPkg = cgPkgCtx.GetCHIRPackage()
        splitNum = if (options.adaptiveOptimizedAPC) {
            CHIRSplitter.ComputeAdaptiveSplitNum(options, chirPkg, arenaPackage: cgPkgCtx.arenaSymbols?.pkg)
        } else if (options.aggressiveParallelCompile.hasValue) {
            Int64(options.aggressiveParallelCompile.value)
        } else {
            1
        }
        let bodyFuncCount = CodeGenDefinedFunctions(chirPkg, cgPkgCtx.arenaSymbols?.pkg).size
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
        return SplitFunctionExprNum(fn, cgPkgCtx.arenaSymbols?.pkg)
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
        var total: Int64 = 0
        var largest: Int64 = 0
        for (fn in CodeGenDefinedFunctions(chirPkg, cgPkgCtx.arenaSymbols?.pkg)) {
            let count = FunctionExprNum(fn)
            total += count
            largest = SplitMax(largest, count)
            if (chirPkg.GetName() == REFLECT_PACKAGE_NAME && fn.GetSrcCodeIdentifier() == "toAny") {
                toAnyFuncs.add(fn)
            } else if (!SameFunction(fn, packageInitFunc) && !SameFunction(fn, literalInitFunc)) {
                normalFuncs.add(FunctionSplitItem(count, fn))
            }
        }
        SplitSpecialFuncs(packages, packageInitFunc, literalInitFunc, toAnyFuncs)
        if (packages.size > 1 && !cgPkgCtx.IsIncrementEnabled()) {
            let nodes = ArrayList<SplitGraphNode>(normalFuncs.size)
            for (item in normalFuncs) { nodes.add(SplitGraphNode(item.exprNum, item.fn)) }
            sort(nodes, by: { a: SplitGraphNode, b: SplitGraphNode => CompareIdentifiers(a.name, b.name) })
            let graph = SplitCallGraph(nodes, total - largest, cgPkgCtx.arenaSymbols)
            let importsEnabled = MayImport(cgPkgCtx.GetGlobalOptions())
            let refs = graph.Assign(packages, subCHIRPackagesCache.funcsCache, importsEnabled)
            if (importsEnabled) { graph.SelectImports(packages, cgPkgCtx, refs) }
        } else {
            SplitNormalFuncs(packages, normalFuncs)
        }
        SplitForeigns(packages)
    }

    private func MayImport(options: GlobalOptions): Bool {
        return enumIndex(options.optimizationLevel) >= enumIndex(OptimizationLevel.O2) &&
            !options.disableBackendOpt && !options.IsLTOEnabled() && !options.enIncrementalCompilation &&
            !options.enableCompileDebug && !options.enableCoverage && !options.IsObfuscationEnabled() &&
            !options.target.IsWasm()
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
            if (HasExecutableBody(initFn, cgPkgCtx.arenaSymbols?.pkg) && packages[targetIndex].AddFunction(initFn)) {
                packages[targetIndex].exprNumInChirFuncs += FunctionExprNum(initFn)
            }
            if (let Some(literalFn) <- literalInitFunc) {
                let literalName = literalFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(literalName)) {
                    subCHIRPackagesCache.funcsCache[literalName] = targetIndex
                }
                if (HasExecutableBody(literalFn, cgPkgCtx.arenaSymbols?.pkg) &&
                    packages[targetIndex].AddFunction(literalFn)) {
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
        for (fn in chirPkg.GetGlobalFunctionsRef() where !fn.IsPureAbstract() &&
            !HasExecutableBody(fn, cgPkgCtx.arenaSymbols?.pkg)) {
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
        for (fn in cgPkgCtx.GetCHIRPackage().GetGlobalFunctionsRef() where !fn.IsPureAbstract() &&
            !HasExecutableBody(fn, cgPkgCtx.arenaSymbols?.pkg)) {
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

private class SplitGraphNode <: FunctionSplitItem {
    let name: String
    let parentDef: Option<Int64>
    let calls = HashMap<Int64, Int64>()
    let affinity = HashMap<Int64, Int64>()
    var eligible: Bool
    var loopCalled: Bool = false
    var owner: Int64 = -1

    init(exprNum: Int64, fn: Function) {
        super(exprNum, fn)
        name = fn.GetIdentifierWithoutPrefix()
        parentDef = fn.GetParentCustomTypeDef()?.nodeId
        eligible = exprNum >= 1 && exprNum <= 96 && InlineCandidate(fn)
    }
}

private func InlineCandidate(fn: Function): Bool {
    let kind = fn.GetFuncKind()
    // A source-imported body may be a private specialization made by CHIR
    // devirtualization, even without GENERIC_INSTANTIATED on the function.
    // Local and ODR definitions are safe to copy; an interposable body is not.
    if (fn.TestAttr(Attribute.IMPORTED) && !fn.TestAttr(Attribute.GENERIC_INSTANTIATED) &&
        fn.GetLinkTypeInfo() != CHIRLinkage.INTERNAL && fn.GetLinkTypeInfo() != CHIRLinkage.LINKONCE_ODR &&
        fn.GetLinkTypeInfo() != CHIRLinkage.WEAK_ODR) {
        return false
    }
    if (fn.IsGVInit() || fn.IsInstanceVarInit() || fn.IsStaticInit() || fn.TestAttr(Attribute.INITIALIZER) ||
        kind == FuncKind.MAIN_ENTRY || kind == FuncKind.MACRO_FUNC || kind == FuncKind.ANNOFACTORY_FUNC ||
        fn.TestAttr(Attribute.NO_INLINE) || fn.TestAttr(Attribute.FOREIGN) ||
        fn.TestAttr(Attribute.NON_RECOMPILE) || fn.TestAttr(Attribute.GENERIC) || fn.IsCFunc() ||
        fn.IsCFFIWrapper() || IsCHIRWrapper(fn.GetIdentifierWithoutPrefix()) ||
        !fn.GetGenericTypeParamsRef().isEmpty() || fn.GetWrappedRawMethod().isSome()) {
        return false
    }
    if (let Some(outer) <- fn.GetParentCustomTypeOrExtendedType() && IsDynamicStruct(outer)) { return false }
    if (let Some(def) <- fn.GetParentCustomTypeDef()) { return def.GetGenericTypeParamsRef().isEmpty() }
    return !fn.IsConstructor() && !fn.IsPrimalConstructor()
}

private func SplitFunctionExprNum(fn: Function, arenaPackage: Option<ChirArenaPackage>): Int64 {
    if (let Some(pkg) <- arenaPackage) {
        return Int64(GetExecutableArenaBody(pkg, fn)?.ExprCount() ?? 0)
    }
    return fn.GetBody()?.GetExpressionsNum() ?? 0
}

private class BlockVisit<T> {
    let block: T
    let successors: ArrayList<T>
    var next: Int64 = 0

    init(block: T, successors: ArrayList<T>) {
        this.block = block
        this.successors = successors
    }
}

// Process outer headers first. Reverse walks stop at the header or an already
// marked loop block, so nested loops do not require rescanning their bodies.
private func ComputeLoopBlockIds<T>(entry: T, key: (T) -> Int64, successors: (T) -> ArrayList<T>,
    predecessors: (T) -> ArrayList<T>): HashSet<Int64> {
    let hot = HashSet<Int64>()
    let order = ArrayList<T>([entry])
    let first = HashMap<Int64, Int64>()
    let past = HashMap<Int64, Int64>()
    first[key(entry)] = 0
    let active = HashSet<Int64>([key(entry)])
    let stack = ArrayList<BlockVisit<T>>([BlockVisit<T>(entry, successors(entry))])
    let latches = HashMap<Int64, ArrayList<T>>()
    while (!stack.isEmpty()) {
        let top = stack[stack.size - 1]
        if (top.next == top.successors.size) {
            past[key(top.block)] = order.size
            active.remove(key(top.block))
            stack.remove(at: stack.size - 1)
            continue
        }
        let succ = top.successors[top.next]
        top.next++
        let id = key(succ)
        if (!first.contains(id)) {
            first[id] = order.size
            active.add(id)
            order.add(succ)
            stack.add(BlockVisit<T>(succ, successors(succ)))
        } else if (active.contains(id)) {
            if (!latches.contains(id)) { latches[id] = ArrayList<T>() }
            latches[id].add(top.block)
        }
    }
    for (header in order) {
        let id = key(header)
        if (let Some(tails) <- latches.get(id)) {
            hot.add(id)
            var cursor: Int64 = 0
            while (cursor < tails.size) {
                let block = tails[cursor]
                let blockId = key(block)
                cursor++
                // An extra entry into an irreducible cycle can lead outside
                // the DFS subtree. Its preheader must stay cold.
                let pos = first.get(blockId) ?? -1
                if (pos >= first[id] && pos < past[id] && hot.add(blockId)) {
                    tails.add(all: predecessors(block))
                }
            }
        }
    }
    return hot
}

private func SplitMin(a: Int64, b: Int64): Int64 { return if (a < b) { a } else { b } }
private func SplitMax(a: Int64, b: Int64): Int64 { return if (a > b) { a } else { b } }

private let LOOP_CALL_WEIGHT: Int64 = 8
private let BASE_CALL_WEIGHT: Int64 = 1
private type SplitEdge = (Int64, Int64, Int64) // score, caller index, callee index

private class SplitCallGraph {
    let items: ArrayList<SplitGraphNode>
    let roots: Array<Int64>
    let sizes: Array<Int64>
    let rest: Int64

    init(items: ArrayList<SplitGraphNode>, rest: Int64, arenaSymbols: Option<ArenaCodeGenSymbols>) {
        this.items = items
        roots = Array<Int64>(items.size, { i => i })
        sizes = Array<Int64>(items.size, { i => items[i].exprNum })
        this.rest = rest
        let ids = HashMap<Int64, Int64>()
        // A locally emitted specialization can retain the source package
        // name of its generic declaration.
        for (i in 0..items.size) { ids[items[i].fn.nodeId] = i }
        if (let Some(symbols) <- arenaSymbols) {
            for (i in 0..items.size) {
                ScanArena(i, GetExecutableArenaBody(symbols.pkg, items[i].fn).getOrThrow(), ids, symbols)
            }
        } else {
            for (i in 0..items.size) { Scan(i, ids) }
        }
        for (item in items where item.exprNum > 80 && !item.loopCalled && !item.fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            item.eligible = false
        }
    }

    private func Scan(u: Int64, ids: HashMap<Int64, Int64>): Unit {
        let item = items[u]
        let body = item.fn.GetBody() ?? return
        let loops = if (let Some(entry) <- body.GetEntryBlock()) {
            ComputeLoopBlockIds<Block>(entry, { block => block.nodeId },
                { block => block.GetSuccessors() }, { block => block.GetPredecessorsRef() })
        } else { HashSet<Int64>() }
        for (block in body.GetBlocksRef()) {
            let weight = if (loops.contains(block.nodeId)) { LOOP_CALL_WEIGHT } else { BASE_CALL_WEIGHT }
            for (expr in block.GetExpressionsRef()) {
                let kind = expr.GetExprKind()
                var direct = false
                let callee: Option<Function> = match (kind) {
                    case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                        direct = true
                        ApplyBase(expr).GetCallee().AsFunction()
                    case ExprKind.GET_INSTANTIATE_VALUE =>
                        (expr as GetInstantiateValue).getOrThrow().GetGenericResult().AsFunction()
                    case ExprKind.INVOKE | ExprKind.INVOKESTATIC =>
                        (expr as DynamicDispatch).getOrThrow().GetCallee()
                    case ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
                        (expr as DynamicDispatchWithException).getOrThrow().GetCallee()
                    case ExprKind.LAMBDA | ExprKind.SPAWN | ExprKind.START_REGION | ExprKind.END_REGION =>
                        item.eligible = false
                        None
                    case _ => None
                }
                if (let Some(fn) <- callee && let Some(v) <- ids.get(fn.nodeId)) {
                    RecordEdge(u, v, kind, direct, weight)
                }
            }
        }
    }

    private func ScanArena(u: Int64, reader: ChirFuncArena, ids: HashMap<Int64, Int64>,
        symbols: ArenaCodeGenSymbols): Unit {
        let root = reader.ReadGroup(reader.RootGroup())
        let blocks = ArenaSpan(start: root.blockStart, len: root.blockLen)
        let loops = if (root.entry != ARENA_INVALID_ID) {
            ComputeLoopBlockIds<BlockId>(root.entry, { block => Int64(block) },
                { block => ArenaBlockSuccessors(reader, block) }, { block =>
                    let count = Int64(reader.ReadBlock(block).predLen)
                    let predecessors = ArrayList<BlockId>(count)
                    for (i in 0..count) { predecessors.add(reader.Predecessor(block, UInt32(i))) }
                    predecessors
                })
        } else { HashSet<Int64>() }
        for (i in 0..Int64(blocks.len)) {
            let block = reader.IdAt(blocks, UInt32(i))
            let weight = if (loops.contains(Int64(block))) { LOOP_CALL_WEIGHT } else { BASE_CALL_WEIGHT }
            var expr = reader.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(reader.ReadExpr(expr).kind)
                let direct = kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY
                if (direct || kind == ExprKind.GET_INSTANTIATE_VALUE || kind == ExprKind.INVOKE ||
                    kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC) {
                    let callee = reader.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                        let (name, _) = reader.ValueNames(callee)
                        let fn = symbols.FunctionReference(reader.ReadValue(callee).meta, name)
                        if (let Some(v) <- ids.get(fn.nodeId)) { RecordEdge(u, v, kind, direct, weight) }
                    }
                } else if (kind == ExprKind.LAMBDA || kind == ExprKind.SPAWN ||
                    kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
                    items[u].eligible = false
                }
                expr = reader.ReadLink(expr).next
            }
        }
    }

    private func RecordEdge(u: Int64, v: Int64, kind: ExprKind, direct: Bool, weight: Int64): Unit {
        let item = items[u]
        if (u == v) {
            // A virtual call can dispatch back to this method too.
            if (kind != ExprKind.GET_INSTANTIATE_VALUE) { item.eligible = false }
            return
        }
        let w = if (direct) { weight } else { BASE_CALL_WEIGHT }
        if (direct) {
            item.calls[v] = (item.calls.get(v) ?? 0) + w
            if (weight == LOOP_CALL_WEIGHT) { items[v].loopCalled = true }
        }
        item.affinity[v] = (item.affinity.get(v) ?? 0) + w
        items[v].affinity[u] = (items[v].affinity.get(u) ?? 0) + w
    }

    private func Root(i: Int64): Int64 {
        var r = i
        while (r != roots[r]) {
            roots[r] = roots[roots[r]]
            r = roots[r]
        }
        return r
    }

    private func Coalesce(cap: Int64): Unit {
        let edges = ArrayList<SplitEdge>()
        for (u in 0..items.size) {
            for ((v, weight) in items[u].affinity where u < v) {
                var score = weight
                if (SplitMin(sizes[u], sizes[v]) <= 80) { score += 10 }
                if (items[u].parentDef.isSome() && items[u].parentDef == items[v].parentDef) { score += 2 }
                edges.add((score, u, v))
            }
        }
        sort(edges, by: { a: SplitEdge, b: SplitEdge =>
            if (a[0] != b[0]) { b[0].compare(a[0]) } else if (a[1] != b[1]) { a[1].compare(b[1]) }
            else { a[2].compare(b[2]) }
        })
        for ((_, u, v) in edges) {
            let a = Root(u)
            let b = Root(v)
            if (a != b && sizes[a] + sizes[b] <= cap) {
                roots[SplitMax(a, b)] = SplitMin(a, b)
                sizes[SplitMin(a, b)] += sizes[SplitMax(a, b)]
            }
        }
    }

    // Each owned root contributes once per reachable callee, using its strongest
    // path. Limit the path, not a global visited set: a shorter second path
    // can reach a descendant that would exceed the first path's size bound.
    private func CollectRefs(u: Int64, parentWeight: Int64, remaining: Int64, depth: Int64,
        path: HashSet<Int64>, best: HashMap<Int64, Int64>): Unit {
        for ((v, edge) in items[u].calls where items[v].eligible && !path.contains(v)) {
            let cost = items[v].exprNum
            if (cost > remaining) { continue }
            let weight = if (depth == 1) { edge * 4 } else { SplitMin(parentWeight / 2, edge * 4) }
            best[v] = SplitMax(best.get(v) ?? 0, weight)
            if (depth < 3 && remaining > cost) {
                path.add(v)
                CollectRefs(v, weight, remaining - cost, depth + 1, path, best)
                path.remove(v)
            }
        }
    }

    func Assign(parts: ArrayList<SubCHIRPackage>, cache: HashMap<String, Int64>,
        importsEnabled: Bool): Array<HashMap<Int64, Int64>> {
        // Wide splits need several movable clusters per module to balance
        // expensive LLVM work after accounting for shared inline bodies.
        let clustersPerPart = if (parts.size >= 16) { 4 } else { 2 }
        Coalesce(SplitMax(256, rest / (parts.size * clustersPerPart)))
        let members = HashMap<Int64, ArrayList<Int64>>()
        let clusters = ArrayList<Int64>()
        for (u in 0..items.size) {
            let r = Root(u)
            if (u == r) {
                members[r] = ArrayList<Int64>()
                clusters.add(r)
            }
            members[r].add(u)
        }
        sort(clusters, by: { a: Int64, b: Int64 =>
            if (sizes[a] != sizes[b]) { sizes[b].compare(sizes[a]) } else { a.compare(b) }
        })
        let slack = SplitMax(128, rest / (parts.size * 10))
        let partRefs = Array<HashMap<Int64, Int64>>(parts.size, { _ => HashMap<Int64, Int64>() })
        for (r in clusters) {
            let clusterRefs = HashMap<Int64, Int64>()
            let weights = Array<Int64>(parts.size, repeat: 0)
            for (u in members[r]) {
                if (importsEnabled && !items[u].calls.isEmpty()) {
                    let refs = HashMap<Int64, Int64>()
                    CollectRefs(u, 0, 160, 1, HashSet<Int64>([u]), refs)
                    for ((v, weight) in refs) { clusterRefs[v] = (clusterRefs.get(v) ?? 0) + weight }
                }
                for ((v, weight) in items[u].affinity where items[v].owner >= 0) {
                    weights[items[v].owner] += weight
                }
            }
            var best: Int64 = 0
            for (p in 1..parts.size where parts[p].exprNumInChirFuncs < parts[best].exprNumInChirFuncs) { best = p }
            let limit = parts[best].exprNumInChirFuncs + slack
            for (p in 0..parts.size where parts[p].exprNumInChirFuncs <= limit) {
                for (v in clusterRefs.keys() where partRefs[p].contains(v)) { weights[p] += items[v].exprNum }
            }
            for (p in 0..parts.size where parts[p].exprNumInChirFuncs <= limit) {
                if (weights[p] > weights[best] || (weights[p] == weights[best] &&
                    (parts[p].exprNumInChirFuncs < parts[best].exprNumInChirFuncs ||
                    (parts[p].exprNumInChirFuncs == parts[best].exprNumInChirFuncs && p < best)))) { best = p }
            }
            for ((v, weight) in clusterRefs) { partRefs[best][v] = (partRefs[best].get(v) ?? 0) + weight }
            for (u in members[r]) {
                let item = items[u]
                if (let Some(owner) <- cache.get(item.name)) {
                    // This symbol already has a body; don't emit or import the discarded node.
                    item.owner = owner
                    item.eligible = false
                    continue
                }
                item.owner = best
                cache[item.name] = best
                if (parts[best].AddFunction(item.fn)) { parts[best].exprNumInChirFuncs += item.exprNum }
            }
        }
        return partRefs
    }

    func SelectImports(parts: ArrayList<SubCHIRPackage>, ctx: CGPkgContext, refs: Array<HashMap<Int64, Int64>>): Unit {
        var genericCopies: Int64 = 0
        var ordinaryCopies: Int64 = 0
        for (part in parts) {
            let p = part.subCHIRPackageIdx
            let weights = refs[p]
            let candidates = ArrayList<Int64>()
            for (v in weights.keys() where items[v].eligible && items[v].owner != p) { candidates.add(v) }
            sort(candidates, by: { a: Int64, b: Int64 =>
                if (weights[a] != weights[b]) { weights[b].compare(weights[a]) }
                else if (items[a].exprNum != items[b].exprNum) { items[a].exprNum.compare(items[b].exprNum) }
                else { a.compare(b) }
            })
            var budget = SplitMin(1500, SplitMax(400, part.exprNumInChirFuncs / 4))
            if (parts.size >= 16) { budget = SplitMin(budget, SplitMax(192, part.exprNumInChirFuncs / 12)) }
            for (v in candidates where items[v].exprNum <= budget) {
                if (part.AddImportedInlineFunc(items[v].fn)) {
                    ctx.RegisterSharedForImport(items[v].fn)
                    if (items[v].fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) { genericCopies++ } else { ordinaryCopies++ }
                    part.importedExprNum += items[v].exprNum
                    budget -= items[v].exprNum
                }
            }
        }
        if (ctx.GetGlobalOptions().enableTimer) {
            ProfileRecorder.RecordCodeInfo("CHIR imported generic instances", genericCopies)
            ProfileRecorder.RecordCodeInfo("CHIR imported ordinary bodies", ordinaryCopies)
        }
    }
}
