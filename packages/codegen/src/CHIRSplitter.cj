package cjcj::codegen

import cjcj::chir.*
import std.collection.*
@When[os != "JS"]
import std.fs.{File, removeIfExists}
@When[os == "JS"]
import cjcj::basic.{VfsFile as File, VfsRemoveIfExists as removeIfExists}
import std.sort.*
import cjcj::basic.Errorln
import cjcj::option.{CGUOptTierWeight, OSType, OptimizationLevel, OutputMode, enumIndex}
internal import cjcj::incremental_compilation.SplitCacheFile
@When[test]
internal import cjcj::incremental_compilation.ReadCodeGenSplitCounts
import cjcj::option.GlobalOptions
@When[os == "Windows"]
import cjcj::basic.StringConvertor
@When[os == "Windows"]
import cjcj::utils.CJC_ASSERT
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, FileUtil, ProfileRecorder, REFLECT_PACKAGE_NAME}

@When[os != "Windows" && os != "JS"]
foreign func rename(source: CString, destination: CString): Int32

@When[os == "Windows"]
foreign {
    func MultiByteToWideChar(codePage: UInt32, flags: UInt32, input: CString, inputSize: Int32,
        output: CPointer<UInt16>, outputSize: Int32): Int32
    func MoveFileExW(source: CPointer<UInt16>, destination: CPointer<UInt16>, flags: UInt32): Int32
}

// std.fs.rename(overwrite: true) can unlink the destination before renaming.
@When[os != "Windows" && os != "JS"]
private unsafe func ReplaceSplitCache(source: String, destination: String): Bool {
    var replaced = false
    try (src = LibC.mallocCString(source).asResource(), dst = LibC.mallocCString(destination).asResource()) {
        replaced = rename(src.value, dst.value) == 0
    }
    return replaced
}

@When[os == "JS"]
private unsafe func ReplaceSplitCache(source: String, destination: String): Bool {
    try {
        File.writeTo(destination, File.readFrom(source))
        let _ = removeIfExists(source)
        return true
    } catch (_: Exception) {
        return false
    }
}

@When[os == "Windows"]
private unsafe func ReplaceSplitCache(source: String, destination: String): Bool {
    var replaced = false
    try (src = LibC.mallocCString(source).asResource(), dst = LibC.mallocCString(destination).asResource(),
        wideSrc = LibC.malloc<UInt16>(count: source.size + 1).asResource(),
        wideDst = LibC.malloc<UInt16>(count: destination.size + 1).asResource()) {
        let cpUtf8 = 65001u32
        let replaceExisting = 1u32
        replaced = MultiByteToWideChar(cpUtf8, 0, src.value, -1, wideSrc.value, Int32(source.size + 1)) != 0 &&
            MultiByteToWideChar(cpUtf8, 0, dst.value, -1, wideDst.value, Int32(destination.size + 1)) != 0 &&
            MoveFileExW(wideSrc.value, wideDst.value, replaceExisting) != 0
    }
    return replaced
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

struct DefinedFuncInfo {
    let fn: ArenaFunction
    let body: ChirFuncArena
    let exprNum: Int64

    init(fn: ArenaFunction, body: ChirFuncArena, exprNum: Int64) {
        this.fn = fn
        this.body = body
        this.exprNum = exprNum
    }
}

private func BodyExprNum(body: ChirFuncArena): Int64 {
    var count: Int64 = 0
    for (block in 0..body.BlockCount()) {
        count += Int64(body.ReadBlock(block).exprCount)
    }
    return count
}

// Keep only IDs across module initialization. Holding ChirFuncArena references
// through emission would prevent workers from releasing finished bodies.
class ArenaOwnerIndex {
    let definitions = HashSet<FuncId>()
    let duplicateNames = HashSet<StrId>()

    // Classify each declaration once, preserving order in the splitter lists.
    // A bodyless declaration can still make a register-ABI name ambiguous.
    func Collect(decls: ArenaCGDeclarations, registerABI: Bool, split!: Option<SplitFunctions> = None): Unit {
        let pkg = decls.pkg
        let names = HashSet<StrId>()
        for (id in 0..pkg.FunctionCount()) {
            let name = decls.types.ReadFunction(id).name
            if (name == ARENA_INVALID_ID) { continue }
            if (registerABI && !names.add(name)) { duplicateNames.add(name) }
            let fn = decls.FunctionReference(id, name)
            if (let Some(body) <- GetExecutableArenaBody(pkg, fn)) {
                if (!pkg.codegenSourceImports.contains(id)) {
                    definitions.add(id)
                    if (let Some(items) <- split) { items.defined.add(DefinedFuncInfo(fn, body, BodyExprNum(body))) }
                }
            } else if (let Some(items) <- split && !fn.IsPureAbstract()) {
                let isForeign = fn.TestAttr(Attribute.FOREIGN)
                if (isForeign && fn.GetPackageName() == pkg.name) { items.foreigns.add(fn) }
                if ((isForeign || fn.TestAttr(Attribute.PRIVATE)) && fn.IsCFunc()) { items.importedC.add(fn) }
            }
        }
    }
}

class SplitFunctions {
    let defined = ArrayList<DefinedFuncInfo>()
    let foreigns = ArrayList<ArenaFunction>()
    let importedC = ArrayList<ArenaFunction>()
}

private func HasExecutableBody(fn: ArenaFunction, arenaPackage: ChirArenaPackage): Bool {
    return GetExecutableArenaBody(arenaPackage, fn).isSome()
}

private let SMALL_PACKAGE_BODY_LIMIT: Int64 = 64
// Below this many bodies per micro-CGU, module setup costs more than the reuse saves.
private let MICRO_CGU_MIN_BODIES: Int64 = 16
// Bounds shared by the adaptive split policy and call graph placement.
let CGU_MAX_WEIGHTED_OPS: Int64 = 6144
let CGU_ADAPTIVE_MAX_SHARDS: Int64 = 32

public class CHIRSplitter {
    private let cgPkgCtx: CGPkgContext
    private var splitNum: Int64 = 0
    private var index: Int64 = 0
    private let subCHIRPackagesCache: SubCHIRPackagesCache = SubCHIRPackagesCache()

    public init(cgPkgCtx: CGPkgContext) {
        this.cgPkgCtx = cgPkgCtx
    }

    public func SplitCHIRPackage(): ArrayList<SubCHIRPackage> {
        return SplitCHIRPackage(ArenaOwnerIndex())
    }

    func SplitCHIRPackage(owners: ArenaOwnerIndex): ArrayList<SubCHIRPackage> {
        LoadSubCHIRPackagesInfo()
        let functions = SplitFunctions()
        owners.Collect(cgPkgCtx.arenaDeclarations, cgPkgCtx.CanUseRegisterABI(), split: Some(functions))
        CalcSplitsNum(functions.defined)
        // A freestanding package can define all its functions through globalAsm.
        if (splitNum == 0 && !cgPkgCtx.arenaDeclarations.pkg.moduleInlineAsms.isEmpty()) {
            splitNum = 1
        }
        index = 0
        let packages = ArrayList<SubCHIRPackage>()
        var idx: Int64 = 0
        while (idx < splitNum) {
            let subPackage = SubCHIRPackage(splitNum, index: idx)
            packages.add(subPackage)
            idx++
        }
        SplitCHIRFuncs(packages, functions.defined)
        SplitForeigns(packages, functions.foreigns)
        AddSourceImports(packages)
        SplitCHIRClasses(packages)
        SplitCHIREnums(packages)
        SplitCHIRStructs(packages)
        SplitCHIRExtends(packages)
        SplitCHIRGlobalVars(packages)
        SplitCHIRImportedCFuncs(packages, functions.importedC)
        for (subPackage in packages) {
            subPackage.SortOwnedLists()
            subPackage.optTier = ClassifySubCHIRPackageOptTier(cgPkgCtx.arenaDeclarations, subPackage)
        }
        SaveSubCHIRPackagesInfo()
        RegisterOwnedTypeTemplates(packages)
        // An initial incremental build may write a cache even without an old one.
        // Keep its indices stable. mainModule stays with the package initializer.
        if (packages.size > 1 && !cgPkgCtx.IsIncrementEnabled() && !cgPkgCtx.GetGlobalOptions().enIncrementalCompilation) {
            let level = cgPkgCtx.GetGlobalOptions().optimizationLevel
            sort(packages, by: { a: SubCHIRPackage, b: SubCHIRPackage =>
                let loadA = a.backendCost * CGUOptTierWeight(a.optTier, level)
                let loadB = b.backendCost * CGUOptTierWeight(b.optTier, level)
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

    private func AddSourceImports(packages: ArrayList<SubCHIRPackage>): Unit {
        let arena = cgPkgCtx.arenaDeclarations.pkg
        let types = arena.typeArena
        let sourceImports = arena.codegenSourceImports
        if (sourceImports.isEmpty()) { return }
        for (part in packages) {
            let callers = part.chirFuncs.clone()
            callers.add(all: part.chirImportedInlineFuncs)
            for (caller in callers) {
                let body = GetExecutableArenaBody(arena, caller) ?? continue
                for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
                    let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                    if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { continue }
                    let value = body.Operand(expr, 0)
                    if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                    let id = body.ReadValue(value).meta
                    if (!sourceImports.contains(id) || arena.GetBody(id).isNone()) { continue }
                    let fn = cgPkgCtx.arenaDeclarations.FunctionReference(id)
                    let (name, _) = body.ValueNames(value)
                    if (name != ARENA_INVALID_ID && name != types.ReadFunction(id).name) { continue }
                    if (part.AddImportedInlineFunc(fn)) {
                        ChargeFunction(part, fn, imported: true)
                    }
                }
            }
        }
    }

    private static func ComputeAdaptiveSplitNumFromStats(options: GlobalOptions, bodyFuncCount: Int64,
        totalExprs: Int64, maxFuncExprs: Int64, restWeightedOps!: Int64 = 0): Int64 {
        if (!options.adaptiveOptimizedAPC && !options.adaptiveUnoptimizedAPC) {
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
        if (options.enableTimer) { ProfileRecorder.RecordCodeInfo("CHIR split bodies", bodyFuncCount) }
        if (bodyFuncCount < SMALL_PACKAGE_BODY_LIMIT) {
            if (options.enableTimer) { ProfileRecorder.RecordCodeInfo("CHIR split modules", 1) }
            return 1
        }
        // Discount the largest body: its work cannot be split across modules.
        let rest = totalExprs - maxFuncExprs
        var target = if (rest < 2000 || rest * 100 < totalExprs * 15) {
            1
        } else if (options.adaptiveOptimizedAPC) {
            // In-process zero-ld-r emission keeps per-module overhead small; scale smoothly from
            // ~1,000 remaining expressions per partition so medium -O2 packages stay parallel.
            if (bodyFuncCount >= 1024 && rest >= 50000) {
                24
            } else if (bodyFuncCount >= 512 && rest >= 24000) {
                16
            } else if (bodyFuncCount >= 384 && rest >= 12000) {
                12
            } else if (bodyFuncCount >= 256 && rest >= 8000) {
                8
            } else if (bodyFuncCount >= 192 && rest >= 6000) {
                6
            } else if (bodyFuncCount >= 128 && rest >= 4000) {
                4
            } else if (bodyFuncCount >= 96 && rest >= 3000) {
                3
            } else {
                2
            }
        } else {
            // Unoptimized/low-opt builds (-O0/-O1) spend less LLVM time per expression and skip
            // cross-module inline imports; avoid over-splitting tiny packages and scale large ones past 4.
            if (bodyFuncCount >= 1024 && rest >= 48000) {
                16
            } else if (bodyFuncCount >= 512 && rest >= 24000) {
                12
            } else if (bodyFuncCount >= 256 && rest >= 12000) {
                8
            } else if (bodyFuncCount >= 128 && rest >= 6000) {
                4
            } else if (bodyFuncCount >= 96 && rest >= 4000) {
                3
            } else {
                2
            }
        }
        // Bounded per-CGU weighted-op ceiling (Blood-inspired): when heavy calls/invokes/try-blocks
        // drive weighted backend ops above CGU_MAX_WEIGHTED_OPS per shard, expand shard count up to
        // CGU_ADAPTIVE_MAX_SHARDS (still capped by availJobs) to prevent parallel straggler tails.
        if (options.adaptiveOptimizedAPC && restWeightedOps > CGU_MAX_WEIGHTED_OPS) {
            let wopTarget = (restWeightedOps + CGU_MAX_WEIGHTED_OPS - 1) / CGU_MAX_WEIGHTED_OPS
            target = SplitMin(CGU_ADAPTIVE_MAX_SHARDS, SplitMax(target, wopTarget))
        }
        let count = SplitMin(target, availJobs)
        if (options.enableTimer) {
            ProfileRecorder.RecordCodeInfo("CHIR split total expressions", totalExprs)
            ProfileRecorder.RecordCodeInfo("CHIR split remaining expressions", rest)
            ProfileRecorder.RecordCodeInfo("CHIR split modules", count)
        }
        return count
    }

    // Independent of the job count: the partition count is part of the cache identity.
    static func ComputeIncrementalMicroCGUNum(options: GlobalOptions, bodyFuncCount: Int64): Int64 {
        let limit = Int64(options.aggressiveParallelCompile.ToOption() ?? 1u64)
        let wanted = (bodyFuncCount + MICRO_CGU_MIN_BODIES - 1) / MICRO_CGU_MIN_BODIES
        return SplitMax(1, SplitMin(wanted, limit))
    }

    public static func ComputeAdaptiveSplitNum(options: GlobalOptions, chirPkg: ArenaCGDeclarations,
        arenaPackage: ChirArenaPackage): Int64 {
        if (!options.adaptiveOptimizedAPC && !options.adaptiveUnoptimizedAPC) {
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
        var bodyCount: Int64 = 0
        var totalExprs: Int64 = 0
        var maxFuncExprs: Int64 = 0
        for (fn in chirPkg.GetGlobalFunctions() where !arenaPackage.codegenSourceImports.contains(fn.id)) {
            let body = GetExecutableArenaBody(arenaPackage, fn) ?? continue
            let count = BodyExprNum(body)
            bodyCount++
            totalExprs += count
            maxFuncExprs = SplitMax(maxFuncExprs, count)
        }
        return ComputeAdaptiveSplitNumFromStats(options, bodyCount, totalExprs, maxFuncExprs)
    }

    private func CalcSplitsNum(definedFuncs: ArrayList<DefinedFuncInfo>): Unit {
        if (let Some(cachedSplitNum) <- subCHIRPackagesCache.splitNum) {
            splitNum = cachedSplitNum
            return
        }
        let options = cgPkgCtx.GetGlobalOptions()
        let bodyFuncCount = definedFuncs.size
        // LLVM 23 ld64.lld still lacks `-r` and Apple's /usr/bin/ld -r hits internal
        // errors (`atom is missing a symbolIndex`) when merging/localizing multi-partition
        // Mach-O objects. Emit a single object module for non-incremental Mach-O
        // `--output-type=obj` so no partial link is ever required.
        let singleObjForDarwin = (options.target.os == OSType.DARWIN || options.target.os == OSType.IOS) &&
            options.outputMode == OutputMode.OBJ && !options.enIncrementalCompilation
        // JSPI owners are threaded through cloned functions, which cannot cross modules.
        let threadsJspiOwner = options.target.os == OSType.JS && options.wasmStackSwitching
        splitNum = if (singleObjForDarwin || threadsJspiOwner || (options.limitDefaultAPCForSmallPackages && bodyFuncCount < SMALL_PACKAGE_BODY_LIMIT)) {
            1
        } else if (options.adaptiveOptimizedAPC || options.adaptiveUnoptimizedAPC) {
            var totalExprs: Int64 = 0
            var maxFuncExprs: Int64 = 0
            var totalWeightedOps: Int64 = 0
            var maxWeightedOps: Int64 = 0
            let computeWeighted = options.adaptiveOptimizedAPC && bodyFuncCount >= SMALL_PACKAGE_BODY_LIMIT
            for (info in definedFuncs) {
                totalExprs += info.exprNum
                if (info.exprNum > maxFuncExprs) {
                    maxFuncExprs = info.exprNum
                }
                if (computeWeighted) {
                    let wops = BodyBackendCost(info.body, info.exprNum)
                    totalWeightedOps += wops
                    if (wops > maxWeightedOps) { maxWeightedOps = wops }
                }
            }
            CHIRSplitter.ComputeAdaptiveSplitNumFromStats(options, bodyFuncCount, totalExprs, maxFuncExprs,
                restWeightedOps: totalWeightedOps - maxWeightedOps)
        } else if (options.adaptiveIncrementalAPC) {
            CHIRSplitter.ComputeIncrementalMicroCGUNum(options, bodyFuncCount)
        } else if (options.aggressiveParallelCompile.hasValue) {
            Int64(options.aggressiveParallelCompile.value)
        } else {
            1
        }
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
            if (packages[idx].backendCost < packages[best].backendCost ||
                (packages[idx].backendCost == packages[best].backendCost &&
                packages[idx].subCHIRPackageIdx < packages[best].subCHIRPackageIdx)) {
                best = idx
            }
            idx++
        }
        return best
    }

    private func ChargeFunction(part: SubCHIRPackage, fn: ArenaFunction, imported!: Bool = false): Unit {
        let body = GetExecutableArenaBody(cgPkgCtx.arenaDeclarations.pkg, fn) ?? return
        let count = BodyExprNum(body)
        let cost = if (splitNum > 1) { BodyBackendCost(body, count) } else { count + FUNCTION_COST }
        part.ChargeBody(count, cost, imported: imported)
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

    private func SplitCHIRFuncs(packages: ArrayList<SubCHIRPackage>, definedFuncs: ArrayList<DefinedFuncInfo>): Unit {
        if (packages.isEmpty()) {
            return
        }
        let chirPkg = cgPkgCtx.GetDeclarations()
        let packageInitFunc = chirPkg.GetPackageInitFunc()
        let literalInitFunc = chirPkg.GetPackageLiteralInitFunc()
        let toAnyFuncs = ArrayList<ArenaFunction>()
        let normalFuncs = ArrayList<FunctionSplitItem>()
        let normalBodies = ArrayList<ChirFuncArena>()
        for (info in definedFuncs) {
            let fn = info.fn
            let count = info.exprNum
            if (chirPkg.GetName() == REFLECT_PACKAGE_NAME && fn.GetSrcCodeIdentifier() == "toAny") {
                toAnyFuncs.add(fn)
            } else if (!SameFunction(fn, packageInitFunc) && !SameFunction(fn, literalInitFunc)) {
                let item = FunctionSplitItem(count, fn)
                if (packages.size > 1 && cgPkgCtx.IsIncrementEnabled()) {
                    item.backendCost = BodyBackendCost(info.body, count)
                }
                normalFuncs.add(item)
                normalBodies.add(info.body)
            }
        }
        SplitSpecialFuncs(packages, packageInitFunc, literalInitFunc, toAnyFuncs)
        if (packages.size > 1 && !cgPkgCtx.IsIncrementEnabled()) {
            let nodes = ArrayList<SplitGraphNode>(normalFuncs.size)
            for (i in 0..normalFuncs.size) {
                let item = normalFuncs[i]
                nodes.add(SplitGraphNode(item.exprNum, item.fn, normalBodies[i], cgPkgCtx))
            }
            sort(nodes, by: { a: SplitGraphNode, b: SplitGraphNode => CompareIdentifiers(a.name, b.name) })
            let graph = SplitCallGraph(nodes, cgPkgCtx.arenaDeclarations, cgPkgCtx.GetGlobalOptions())
            let options = cgPkgCtx.GetGlobalOptions()
            let importsEnabled = MayImport(options)
            let adaptive = !options.enIncrementalCompilation && (options.adaptiveOptimizedAPC || options.adaptiveUnoptimizedAPC)
            let refs = graph.Assign(packages, subCHIRPackagesCache.funcsCache, importsEnabled, adaptive)
            splitNum = packages.size
            for (part in packages) { part.splitNum = splitNum }
            if (importsEnabled) { graph.SelectImports(packages, cgPkgCtx, refs) }
        } else {
            SplitNormalFuncs(packages, normalFuncs)
        }
    }

    private func MayImport(options: GlobalOptions): Bool {
        return enumIndex(options.optimizationLevel) >= enumIndex(OptimizationLevel.O2) &&
            !options.disableBackendOpt && !options.IsLTOEnabled() && !options.enIncrementalCompilation &&
            !options.enableCompileDebug && !options.enableCoverage && !options.IsObfuscationEnabled() &&
            !options.target.IsWasm()
    }

    private func SameFunction(fn: ArenaFunction, other: Option<ArenaFunction>): Bool {
        if (let Some(otherFn) <- other) {
            return fn.GetIdentifier() == otherFn.GetIdentifier()
        }
        return false
    }

    private func SplitSpecialFuncs(packages: ArrayList<SubCHIRPackage>, packageInitFunc: Option<ArenaFunction>,
        literalInitFunc: Option<ArenaFunction>, toAnyFuncs: ArrayList<ArenaFunction>): Unit {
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
            if (HasExecutableBody(initFn, cgPkgCtx.arenaDeclarations.pkg) && packages[targetIndex].AddFunction(initFn)) {
                ChargeFunction(packages[targetIndex], initFn)
            }
            if (let Some(literalFn) <- literalInitFunc) {
                let literalName = literalFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(literalName)) {
                    subCHIRPackagesCache.funcsCache[literalName] = targetIndex
                }
                if (HasExecutableBody(literalFn, cgPkgCtx.arenaDeclarations.pkg) &&
                    packages[targetIndex].AddFunction(literalFn)) {
                    ChargeFunction(packages[targetIndex], literalFn)
                }
            }
            for (toAnyFn in toAnyFuncs) {
                let toAnyName = toAnyFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(toAnyName)) {
                    subCHIRPackagesCache.funcsCache[toAnyName] = targetIndex
                }
                if (packages[targetIndex].AddFunction(toAnyFn)) {
                    ChargeFunction(packages[targetIndex], toAnyFn)
                }
            }
        } else if (!packages.isEmpty()) {
            packages[0].mainModule = true
        }
    }

    private func SplitNormalFuncs(packages: ArrayList<SubCHIRPackage>,
        normalFuncs: ArrayList<FunctionSplitItem>): Unit {
        sort(normalFuncs, by: { left: FunctionSplitItem, right: FunctionSplitItem =>
            if (left.backendCost < right.backendCost) {
                Ordering.LT
            } else if (left.backendCost > right.backendCost) {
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
                packages[targetIndex].ChargeBody(item.exprNum, item.backendCost)
            }
            if (!subCHIRPackagesCache.funcsCache.contains(name)) {
                subCHIRPackagesCache.funcsCache[name] = targetIndex
            }
            idx--
        }
    }

    private func SplitForeigns(packages: ArrayList<SubCHIRPackage>, foreigns: ArrayList<ArenaFunction>): Unit {
        if (packages.isEmpty()) { return }
        for (fn in foreigns) {
            let name = fn.GetIdentifierWithoutPrefix()
            let targetIndex = if (subCHIRPackagesCache.foreignsCache.contains(name)) {
                subCHIRPackagesCache.foreignsCache[name]
            } else {
                FindLightestPackage(packages)
            }
            if (packages[targetIndex].AddForeign(fn)) {
                packages[targetIndex].ChargeBody(1, 1)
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
        var mainIdx: Int64 = 0
        for (i in 0..packages.size) {
            if (packages[i].mainModule) {
                mainIdx = i
                break
            }
        }
        let freestanding = cgPkgCtx.GetGlobalOptions().freestanding
        for (globalVar in cgPkgCtx.GetDeclarations().GetGlobalVarsWithInit()) {
            let name = globalVar.GetIdentifierWithoutPrefix()
            if (freestanding && (name == GV_PKG_INIT_ONCE_FLAG || name == "has_invoked_pkg_init_literal")) {
                continue
            }
            // Package-init once flags carry unqualified names shared by every package and are
            // only touched by packageInit / literalInit / reset in mainModule; pin them there
            // so they remain module-local (`internal`) without cross-partition promotion.
            let targetIndex = if (name == GV_PKG_INIT_ONCE_FLAG || name == "has_invoked_pkg_init_literal") {
                mainIdx
            } else if (name.contains(ANNOTATION_VAR_POSTFIX) && (let Some(initFn) <- globalVar.GetInitFunc()) &&
                (let Some(owner) <- subCHIRPackagesCache.funcsCache.get(initFn.GetIdentifierWithoutPrefix()))) {
                // The initializer is the only user of an annotation target. Keep both internal
                // to its partition so the ELF linker never sees '@' as a version delimiter.
                owner
            } else if (subCHIRPackagesCache.gvsCache.contains(name)) {
                subCHIRPackagesCache.gvsCache[name]
            } else {
                NextRoundRobinIndex(packages)
            }
            let _ = packages[targetIndex].AddGlobalVar(globalVar)
            subCHIRPackagesCache.gvsCache[name] = targetIndex
        }
    }

    private func SplitCHIRClasses(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (customDef in cgPkgCtx.GetDeclarations().GetClasses()) {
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
        for (customDef in cgPkgCtx.GetDeclarations().GetEnums()) {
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
        for (customDef in cgPkgCtx.GetDeclarations().GetImportedEnums()) {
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
        for (customDef in cgPkgCtx.GetDeclarations().GetStructs()) {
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
        for (customDef in cgPkgCtx.GetDeclarations().GetExtends()) {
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

    private func SplitCHIRImportedCFuncs(packages: ArrayList<SubCHIRPackage>, importedC: ArrayList<ArenaFunction>): Unit {
        if (packages.isEmpty()) { return }
        for (fn in importedC) {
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

    private func CacheSections(): Array<HashMap<String, Int64>> {
        let cache = subCHIRPackagesCache
        return [cache.classesCache, cache.enumsCache, cache.structsCache, cache.extendDefCache,
            cache.gvsCache, cache.funcsCache, cache.foreignsCache, cache.importedCFuncsCache]
    }

    private func CachePath(): String {
        return cgPkgCtx.GetGlobalOptions().GenerateCachedPathNameForCodeGen(cgPkgCtx.GetCurrentPkgName(), ".cgCache")
    }

    private func LoadSubCHIRPackagesInfo(): Unit {
        if (!cgPkgCtx.IsIncrementEnabled()) { return }
        let path = CachePath()
        if (!FileUtil.FileExist(path)) { return }
        let cache = SplitCacheFile.Read(path) ?? throw IllegalStateException("Invalid codegen split cache: " + path)
        let tables = CacheSections()
        for (i in 0..tables.size) { tables[i].add(all: cache.sections[i]) }
        subCHIRPackagesCache.splitNum = cache.splitNum
    }

    private func SaveSubCHIRPackagesInfo(): Unit {
        let options = cgPkgCtx.GetGlobalOptions()
        if (!options.enIncrementalCompilation) { return }
        let apc = options.aggressiveParallelCompileSplitNum
        let cache = SplitCacheFile(splitNum, if (apc.hasValue) { Some(apc.value) } else { None },
            sections: CacheSections())
        let path = CachePath()
        let dir = FileUtil.GetDirPath(path)
        var tmpPath = ""
        try {
            if (!FileUtil.FileExist(dir) && FileUtil.CreateDirs(dir + "/") != 0) {
                throw IllegalStateException("cannot create cache directory")
            }
            try (tmp = File.createTemp(dir)) {
                tmpPath = tmp.info.path.toString()
                tmp.write(cache.Encode())
            }
            if (!unsafe { ReplaceSplitCache(tmpPath, path) }) {
                throw IllegalStateException("cannot replace cache file")
            }
        } catch (e: Exception) {
            Errorln("Failed to write codegen split cache: " + path + ": " + e.message)
            if (!tmpPath.isEmpty()) {
                try { let _ = removeIfExists(tmpPath) } catch (_: Exception) {}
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
                    let typeTemplateName = ArenaCGType.GetNameOfTypeTemplateGV(customTy)
                    if (!seen.contains(typeTemplateName)) {
                        seen.add(typeTemplateName)
                        subPackage.AddOwnedTypeTemplateName(typeTemplateName)
                    }
                }
            }
        }
    }
}
