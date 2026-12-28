package cjcj::codegen

import cjcj::chir.*
import std.collection.*
@When[os != "JS"]
import std.fs.{File, removeIfExists}
@When[os == "JS"]
import cjcj::basic.{VfsFile as File, VfsRemoveIfExists as removeIfExists}
import std.sort.*
import cjcj::basic.Linkage as CHIRLinkage
import cjcj::basic.Errorln
import cjcj::option.{OSType, OptimizationLevel, OutputMode, enumIndex}
internal import cjcj::incremental_compilation.SplitCacheFile
@When[test]
internal import cjcj::incremental_compilation.ReadCodeGenSplitCounts
import cjcj::option.GlobalOptions
@When[os == "Windows"]
import cjcj::basic.StringConvertor
@When[os == "Windows"]
import cjcj::utils.CJC_ASSERT
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, FileUtil, ProfileRecorder, REFLECT_PACKAGE_NAME, TaskQueue, TaskResult}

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

public class SubCHIRPackage {
    public var mainModule: Bool = false
    public var subCHIRPackageIdx: Int64 = 0
    public var exprNumInChirFuncs: Int64 = 0
    internal var importedExprNum: Int64 = 0
    public var splitNum: Int64
    public let chirCustomDefs: ArrayList<ArenaDefinition> = ArrayList<ArenaDefinition>()
    public let chirGVs: ArrayList<ArenaGlobal> = ArrayList<ArenaGlobal>()
    public let chirFuncs: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
    public let chirImportedInlineFuncs = ArrayList<ArenaFunction>()
    private let importedInlineFuncNames = HashSet<String>()
    public let chirForeigns: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
    public let chirImportedCFuncs: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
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

    public func OwnsCustomDef(def: ArenaDefinition): Bool {
        return OwnsCustomDefName(def.GetIdentifierWithoutPrefix())
    }

    func OwnsCustomDefName(name: String): Bool {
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

    public func OwnsGlobalVar(globalVar: ArenaGlobal): Bool {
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

    public func AddGlobalVar(globalVar: ArenaGlobal): Bool {
        let name = globalVar.GetIdentifierWithoutPrefix()
        if (ownedGlobalVarNames.contains(name)) {
            return false
        }
        ownedGlobalVarNames.add(name)
        chirGVs.add(globalVar)
        return true
    }

    public func AddCustomDef(def: ArenaDefinition): Bool {
        let name = def.GetIdentifierWithoutPrefix()
        if (ownedCustomDefNames.contains(name)) {
            return false
        }
        ownedCustomDefNames.add(name)
        chirCustomDefs.add(def)
        return true
    }

    public func OwnsFunction(fn: ArenaFunction): Bool {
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

    public func AddFunction(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirFuncs, ownedFuncNames, fn)
    }

    private func AddFunctionTo(functions: ArrayList<ArenaFunction>, names: HashSet<String>, fn: ArenaFunction): Bool {
        let name = fn.GetIdentifierWithoutPrefix()
        if (names.contains(name)) {
            return false
        }
        names.add(name)
        functions.add(fn)
        return true
    }

    internal func AddImportedInlineFunc(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirImportedInlineFuncs, importedInlineFuncNames, fn)
    }

    public func AddForeign(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirForeigns, ownedForeignNames, fn)
    }

    public func AddImportedCFunc(fn: ArenaFunction): Bool {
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

private func SortCustomDefsByIdentifier(items: ArrayList<ArenaDefinition>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaDefinition, right: ArenaDefinition =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortGlobalVarsByIdentifier(items: ArrayList<ArenaGlobal>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaGlobal, right: ArenaGlobal =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortFunctionsByIdentifier(items: ArrayList<ArenaFunction>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaFunction, right: ArenaFunction =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private open class FunctionSplitItem {
    let exprNum: Int64
    let fn: ArenaFunction

    init(exprNum: Int64, fn: ArenaFunction) {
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

private struct DefinedFuncInfo {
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

private func CollectDefinedFuncInfos(pkg: ArenaCGDeclarations, arenaPackage: ChirArenaPackage): ArrayList<DefinedFuncInfo> {
    let result = ArrayList<DefinedFuncInfo>()
    let imported = arenaPackage.codegenSourceImports
    for (fn in pkg.GetGlobalFunctions()) {
        if ((let Some(body) <- GetExecutableArenaBody(arenaPackage, fn)) && !imported.contains(body.FunctionId())) {
            result.add(DefinedFuncInfo(fn, body, BodyExprNum(body)))
        }
    }
    return result
}

private func HasExecutableBody(fn: ArenaFunction, arenaPackage: ChirArenaPackage): Bool {
    return GetExecutableArenaBody(arenaPackage, fn).isSome()
}

func CodeGenDefinedFunctions(pkg: ArenaCGDeclarations, arenaPackage: ChirArenaPackage): ArrayList<ArenaFunction> {
    let imported = arenaPackage.codegenSourceImports
    let result = ArrayList<ArenaFunction>()
    for (fn in pkg.GetGlobalFunctions()) {
        if ((let Some(body) <- GetExecutableArenaBody(arenaPackage, fn)) && !imported.contains(body.FunctionId())) {
            result.add(fn)
        }
    }
    return result
}

private let SMALL_PACKAGE_BODY_LIMIT: Int64 = 64
// Below this many bodies per micro-CGU, module setup costs more than the reuse saves.
private let MICRO_CGU_MIN_BODIES: Int64 = 16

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
        let definedFuncs = CollectDefinedFuncInfos(cgPkgCtx.GetDeclarations(), cgPkgCtx.arenaDeclarations.pkg)
        CalcSplitsNum(definedFuncs)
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
        SplitCHIRFuncs(packages, definedFuncs)
        AddSourceImports(packages)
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
                        part.importedExprNum += FunctionExprNum(fn)
                    }
                }
            }
        }
    }

    private static func ComputeAdaptiveSplitNumFromStats(options: GlobalOptions, bodyFuncCount: Int64,
        totalExprs: Int64, maxFuncExprs: Int64): Int64 {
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
        let target = if (rest < 2000 || rest * 100 < totalExprs * 15) {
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
        let definedFuncs = CollectDefinedFuncInfos(chirPkg, arenaPackage)
        var totalExprs: Int64 = 0
        var maxFuncExprs: Int64 = 0
        for (info in definedFuncs) {
            totalExprs += info.exprNum
            if (info.exprNum > maxFuncExprs) {
                maxFuncExprs = info.exprNum
            }
        }
        return ComputeAdaptiveSplitNumFromStats(options, definedFuncs.size, totalExprs, maxFuncExprs)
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
            for (info in definedFuncs) {
                totalExprs += info.exprNum
                if (info.exprNum > maxFuncExprs) {
                    maxFuncExprs = info.exprNum
                }
            }
            CHIRSplitter.ComputeAdaptiveSplitNumFromStats(options, bodyFuncCount, totalExprs, maxFuncExprs)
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
            if (packages[idx].exprNumInChirFuncs < packages[best].exprNumInChirFuncs ||
                (packages[idx].exprNumInChirFuncs == packages[best].exprNumInChirFuncs &&
                packages[idx].subCHIRPackageIdx < packages[best].subCHIRPackageIdx)) {
                best = idx
            }
            idx++
        }
        return best
    }

    private func FunctionExprNum(fn: ArenaFunction): Int64 {
        return SplitFunctionExprNum(fn, cgPkgCtx.arenaDeclarations.pkg)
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
        var total: Int64 = 0
        var largest: Int64 = 0
        for (info in definedFuncs) {
            let fn = info.fn
            let count = info.exprNum
            total += count
            largest = SplitMax(largest, count)
            if (chirPkg.GetName() == REFLECT_PACKAGE_NAME && fn.GetSrcCodeIdentifier() == "toAny") {
                toAnyFuncs.add(fn)
            } else if (!SameFunction(fn, packageInitFunc) && !SameFunction(fn, literalInitFunc)) {
                normalFuncs.add(FunctionSplitItem(count, fn))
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
            let graph = SplitCallGraph(nodes, total - largest, cgPkgCtx.arenaDeclarations, cgPkgCtx.GetGlobalOptions())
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
                packages[targetIndex].exprNumInChirFuncs += FunctionExprNum(initFn)
            }
            if (let Some(literalFn) <- literalInitFunc) {
                let literalName = literalFn.GetIdentifierWithoutPrefix()
                if (!subCHIRPackagesCache.funcsCache.contains(literalName)) {
                    subCHIRPackagesCache.funcsCache[literalName] = targetIndex
                }
                if (HasExecutableBody(literalFn, cgPkgCtx.arenaDeclarations.pkg) &&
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
        } else if (!packages.isEmpty()) {
            packages[0].mainModule = true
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
        let chirPkg = cgPkgCtx.GetDeclarations()
        for (fn in chirPkg.GetGlobalFunctions() where !fn.IsPureAbstract() &&
            !HasExecutableBody(fn, cgPkgCtx.arenaDeclarations.pkg)) {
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

    private func SplitCHIRImportedCFuncs(packages: ArrayList<SubCHIRPackage>): Unit {
        if (packages.isEmpty()) {
            return
        }
        for (fn in cgPkgCtx.GetDeclarations().GetGlobalFunctions() where !fn.IsPureAbstract() &&
            !HasExecutableBody(fn, cgPkgCtx.arenaDeclarations.pkg)) {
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

private class SplitGraphNode <: FunctionSplitItem {
    let body: ChirFuncArena
    let name: String
    let symbol: StrId
    let parentDef: Option<Int64>
    let calls = HashMap<Int64, Int64>()
    let affinity = HashMap<Int64, Int64>()
    var eligible: Bool
    var loopCalled: Bool = false
    var owner: Int64 = -1

    init(exprNum: Int64, fn: ArenaFunction, body: ChirFuncArena, pkg: CGPkgContext) {
        super(exprNum, fn)
        this.body = body
        let decls = pkg.arenaDeclarations
        let id = body.FunctionId()
        let row = decls.types.ReadFunction(id)
        name = fn.GetIdentifierWithoutPrefix()
        symbol = decls.pkg.typeArena.strings.Lookup(fn.GetIdentifier()) ?? row.name
        parentDef = if (row.owner == ARENA_INVALID_ID) { None } else { Some(Int64(row.owner)) }
        let linkage = decls.pkg.FunctionLinkTypeInfo(id)
        let wrapped = decls.pkg.WrappedRawMethod(id).isSome()
        eligible = exprNum >= 1 && exprNum <= 96 && InlineCandidate(decls, row, linkage, wrapped)
    }
}

private func InlineCandidate(decls: ArenaCGDeclarations, row: FuncSlot, linkage: CHIRLinkage, wrapped: Bool): Bool {
    let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
    let kind = { k: FuncKind => row.kind == UInt8(FuncKindIndex(k)) }
    if (attr(Attribute.IMPORTED) && !attr(Attribute.GENERIC_INSTANTIATED) &&
        linkage != CHIRLinkage.INTERNAL && linkage != CHIRLinkage.LINKONCE_ODR && linkage != CHIRLinkage.WEAK_ODR) {
        return false
    }
    let ctor = kind(FuncKind.CLASS_CONSTRUCTOR) || kind(FuncKind.STRUCT_CONSTRUCTOR)
    let primal = kind(FuncKind.PRIMAL_CLASS_CONSTRUCTOR) || kind(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)
    if (kind(FuncKind.GLOBALVAR_INIT) || kind(FuncKind.INSTANCEVAR_INIT) ||
        (ctor && decls.Name(row.sourceName) == "static.init") || attr(Attribute.INITIALIZER) ||
        kind(FuncKind.MAIN_ENTRY) || kind(FuncKind.MACRO_FUNC) || kind(FuncKind.ANNOFACTORY_FUNC) ||
        attr(Attribute.NO_INLINE) || attr(Attribute.FOREIGN) || attr(Attribute.NON_RECOMPILE) ||
        attr(Attribute.GENERIC) || (decls.TypeRow(row.signature).flags & 2) != 0 ||
        row.isCFFIWrapper || row.genericParams.len != 0 || wrapped) {
        return false
    }
    let canCopy = !primal && !(ctor && !attr(Attribute.STATIC))
    if (row.owner == ARENA_INVALID_ID) { return canCopy }
    let def = decls.types.ReadDefinition(row.owner)
    let outer = if (def.extendedType == ARENA_INVALID_ID) { def.typeId } else { def.extendedType }
    if (outer != ARENA_INVALID_ID) {
        let ty = ArenaCGTypeUse(decls, outer)
        if (ty.kind == TypeKind.TYPE_STRUCT && ty.IsDynamic()) { return false }
    }
    if (def.genericParams.len == 0) { return true }
    return canCopy && attr(Attribute.GENERIC_INSTANTIATED) && def.typeId != ARENA_INVALID_ID &&
        !ArenaCGTypeUse(decls, def.typeId).ContainsGeneric() && !ArenaCGTypeUse(decls, row.signature).ContainsGeneric()
}

private func SplitFunctionExprNum(fn: ArenaFunction, arenaPackage: ChirArenaPackage): Int64 {
    let body = GetExecutableArenaBody(arenaPackage, fn) ?? return 0
    var count: Int64 = 0
    for (block in 0..body.BlockCount()) {
        count += Int64(body.ReadBlock(block).exprCount)
    }
    return count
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
    private let ids: HashMap<FuncId, Int64>
    private let symbols: HashMap<StrId, Int64>

    init(items: ArrayList<SplitGraphNode>, rest: Int64, declarations: ArenaCGDeclarations, options: GlobalOptions) {
        this.items = items
        roots = Array<Int64>(items.size, { i => i })
        sizes = Array<Int64>(items.size, { i => items[i].exprNum })
        this.rest = rest
        ids = HashMap<FuncId, Int64>(items.size)
        symbols = HashMap<StrId, Int64>(items.size)
        // A locally emitted specialization can retain the source package
        // name of its generic declaration.
        for (i in 0..items.size) {
            let item = items[i]
            ids[item.body.FunctionId()] = i
            if (item.symbol != ARENA_INVALID_ID) {
                // An explicit arena ID can still distinguish duplicate definitions.
                symbols[item.symbol] = if (symbols.contains(item.symbol)) { -1 } else { i }
            }
        }
        let jobs = Int64(options.GetJobs())
        if (items.size < 64 || jobs <= 1 || options.disableCodegenConcurrency || options.codegenDebugMode) {
            for (i in 0..items.size) {
                ScanArena(i, items[i].body, declarations)
            }
        } else {
            ScanArenasParallel(declarations, jobs)
        }
        for (item in items where item.exprNum > 80 && !item.loopCalled && !item.fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            item.eligible = false
        }
    }

    private func ResolveTarget(reader: ChirFuncArena, callee: ValId, declarations: ArenaCGDeclarations): Option<Int64> {
        let id = reader.ReadValue(callee).meta
        let (name, _) = reader.ValueNames(callee)
        let symbol = if (name == ARENA_INVALID_ID) { declarations.types.ReadFunction(id).name } else { name }
        if (let Some(v) <- ids.get(id) && items[v].symbol == symbol) { return Some(v) }
        // A coalesced reference can name a different linker symbol. Only a
        // unique local body for that symbol can satisfy the call.
        if (let Some(v) <- symbols.get(symbol) && v >= 0) { return Some(v) }
        return None
    }

    private func ScanArenasParallel(declarations: ArenaCGDeclarations, jobs: Int64): Unit {
        let count = items.size
        let maxWorkers = SplitMin(jobs, (count + 15) / 16)
        let width = if (maxWorkers > 0) { maxWorkers } else { 1 }
        let outAffinity = Array<Option<HashMap<Int64, Int64>>>(count, repeat: None)
        let outLoopCalled = Array<Option<ArrayList<Int64>>>(count, repeat: None)
        let targetChunks = SplitMin(count, width * 4)
        let chunkSize = (count + targetChunks - 1) / targetChunks
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        var start: Int64 = 0
        while (start < count) {
            let chunkStart = start
            let chunkEnd = SplitMin(start + chunkSize, count)
            var chunkExprs: Int64 = 0
            for (u in chunkStart..chunkEnd) { chunkExprs += items[u].exprNum }
            results.add(queue.AddTask<Unit>({ =>
                for (u in chunkStart..chunkEnd) {
                    let (aff, loopTargets) = ScanArenaDetached(u, items[u].body, declarations)
                    if (!aff.isEmpty()) { outAffinity[u] = Some(aff) }
                    if (!loopTargets.isEmpty()) { outLoopCalled[u] = Some(loopTargets) }
                }
            }, priority: UInt64(chunkExprs)))
            start = chunkEnd
        }
        queue.RunAndWaitForAllTasksCompleted()
        var firstFailure: Option<Exception> = None
        for (result in results) {
            try {
                result.get()
            } catch (e: Exception) {
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
        // Deterministic merge in node-index order so symmetric affinity and loopCalled
        // match the serial scan identically.
        for (u in 0..count) {
            if (let Some(aff) <- outAffinity[u]) {
                let item = items[u]
                for ((v, w) in aff) {
                    item.affinity[v] = (item.affinity.get(v) ?? 0) + w
                    items[v].affinity[u] = (items[v].affinity.get(u) ?? 0) + w
                }
            }
            if (let Some(targets) <- outLoopCalled[u]) {
                for (v in targets) {
                    items[v].loopCalled = true
                }
            }
        }
    }

    private func ScanArenaDetached(u: Int64, reader: ChirFuncArena,
        declarations: ArenaCGDeclarations): (HashMap<Int64, Int64>, ArrayList<Int64>) {
        let localAffinity = HashMap<Int64, Int64>()
        let loopTargets = ArrayList<Int64>()
        let item = items[u]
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
                    if (ArenaValueTag(callee) == ARENA_FUNCTION && let Some(v) <- ResolveTarget(reader, callee, declarations)) {
                        if (u == v) {
                            if (kind != ExprKind.GET_INSTANTIATE_VALUE) { item.eligible = false }
                        } else {
                            let w = if (direct) { weight } else { BASE_CALL_WEIGHT }
                            if (direct) {
                                item.calls[v] = (item.calls.get(v) ?? 0) + w
                                if (weight == LOOP_CALL_WEIGHT) { loopTargets.add(v) }
                            }
                            localAffinity[v] = (localAffinity.get(v) ?? 0) + w
                        }
                    }
                } else if (kind == ExprKind.LAMBDA || kind == ExprKind.SPAWN ||
                    kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
                    item.eligible = false
                }
                expr = reader.ReadLink(expr).next
            }
        }
        return (localAffinity, loopTargets)
    }

    private func ScanArena(u: Int64, reader: ChirFuncArena, declarations: ArenaCGDeclarations): Unit {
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
                    if (ArenaValueTag(callee) == ARENA_FUNCTION && let Some(v) <- ResolveTarget(reader, callee, declarations)) {
                        RecordEdge(u, v, kind, direct, weight)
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
