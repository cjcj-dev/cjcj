package cjcj::incremental_compilation

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::modules.{HashTypePackages, SemaImportManager}
import cjcj::option.GlobalOptions
import cjcj::parse.{ASTHasher, GetTrimmedPath}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, FileUtil, IncrementalCompilationLogger, NotIn, SipHash, TO_ANY}

private struct DumpInfo {
    public let identifier: String
    public let fileName: String
    public let lineNum: Int64
    public let columnNum: Int64

    public init(identifier: String, fileName: String, lineNum: Int64, columnNum: Int64) {
        this.identifier = identifier
        this.fileName = fileName
        this.lineNum = lineNum
        this.columnNum = columnNum
    }
}

public func DumpDeclsToRecompile(declsToRecompile: HashSet<Decl>): Unit {
    let logger = IncrementalCompilationLogger.GetInstance()
    if (!logger.IsEnable()) { return }
    if (!declsToRecompile.isEmpty()) {
        logger.LogLn("changed decls to recompile: " + declsToRecompile.size.toString())
        let infos = ArrayList<DumpInfo>()
        for (decl in declsToRecompile) {
            if (decl.identifier.Empty()) {
                if (decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                    infos.add(DumpInfo("VarWithPatternDecl", GetTrimmedPath(decl.curFile), decl.begin.line,
                        decl.begin.column))
                } else if (decl.astKind == ASTKind.EXTEND_DECL) {
                    infos.add(DumpInfo("ExtendDecl", GetTrimmedPath(decl.curFile), decl.begin.line,
                        decl.begin.column))
                } else {
                    CJC_ABORT()
                }
            } else {
                infos.add(DumpInfo(decl.identifier.Val(), GetTrimmedPath(decl.curFile),
                    decl.identifier.Begin().line, decl.identifier.Begin().column))
            }
        }
        sort(infos, by: { left: DumpInfo, right: DumpInfo =>
            if (left.fileName != right.fileName) {
                if (left.fileName < right.fileName) { Ordering.LT } else { Ordering.GT }
            } else if (left.lineNum != right.lineNum) {
                if (left.lineNum < right.lineNum) { Ordering.LT } else { Ordering.GT }
            } else if (left.columnNum != right.columnNum) {
                if (left.columnNum < right.columnNum) { Ordering.LT } else { Ordering.GT }
            } else if (left.identifier < right.identifier) {
                Ordering.LT
            } else if (left.identifier > right.identifier) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        for (info in infos) {
            logger.LogLn("the changed decl after Spreading is:" + info.identifier + " in file " + info.fileName +
                " in line " + info.lineNum.toString() + " in column " + info.columnNum.toString())
        }
    }
}

public func DumpDeleted(deleted: ArrayList<RawMangledName>): Unit {
    let logger = IncrementalCompilationLogger.GetInstance()
    if (!logger.IsEnable()) { return }
    if (!deleted.isEmpty()) {
        logger.LogLn("deleted decls: " + deleted.size.toString())
        for (mangle in deleted) { logger.LogLn("the deleted decl is:" + mangle) }
    }
}

public class IncreResult {
    public var kind: IncreKind = IncreKind.INVALID
    public let declsToRecompile: HashSet<Decl> = HashSet<Decl>()
    public let deleted: ArrayList<RawMangledName> = ArrayList<RawMangledName>()
    public let deletedMangleNames: ArrayList<String> = ArrayList<String>()
    public var cacheInfo: CompilationCache = CompilationCache()
    public var mangle2decl: RawMangled2DeclMap = RawMangled2DeclMap()
    public let reBoxedTypes: ArrayList<RawMangledName> = ArrayList<RawMangledName>()

    public init() {}

    public func Dump(): Unit {
        let logger = IncrementalCompilationLogger.GetInstance()
        if (!logger.IsEnable()) { return }
        if (kind != IncreKind.INCR) {
            if (kind == IncreKind.ROLLBACK) {
                logger.LogLn("incremental compile result kind: rollback")
                return
            }
            if (kind == IncreKind.EMPTY_PKG) {
                logger.LogLn("incremental compile result kind: empty package")
                return
            }
            if (kind == IncreKind.NO_CHANGE) {
                logger.LogLn("incremental compile result kind: no change")
                return
            }
            CJC_ABORT()
            return
        }
        let delimiterBuilder = StringBuilder()
        for (_ in 0..DELIMITER_NUM) { delimiterBuilder.append("=") }
        let delimiter = delimiterBuilder.toString()
        logger.LogLn(delimiter)
        logger.LogLn("incremental compilation triggered")
        logger.LogLn("begin dump incremental compile result:")
        DumpDeclsToRecompile(declsToRecompile)
        logger.LogLn(delimiter)
        DumpDeleted(deleted)
        logger.LogLn(delimiter)
    }
}

public class IncrementalScopeAnalysisArgs {
    public var rawMangleName2DeclMap: RawMangled2DeclMap
    public var astCacheInfo: ASTCache
    public var srcPackage: Package
    public var op: GlobalOptions
    public var importer: SemaImportManager
    public var cachedInfo: CompilationCache
    public var fileMap: FileMap
    public var directExtends: HashMap<RawMangledName, ArrayList<(ExtendDecl, Int64)>>

    public init(rawMangleName2DeclMap: RawMangled2DeclMap, astCacheInfo: ASTCache, srcPackage: Package,
        op: GlobalOptions, importer: SemaImportManager, cachedInfo: CompilationCache, fileMap: FileMap,
        directExtends: HashMap<RawMangledName, ArrayList<(ExtendDecl, Int64)>>) {
        this.rawMangleName2DeclMap = rawMangleName2DeclMap
        this.astCacheInfo = astCacheInfo
        this.srcPackage = srcPackage
        this.op = op
        this.importer = importer
        this.cachedInfo = cachedInfo
        this.fileMap = fileMap
        this.directExtends = directExtends
    }
}

private func GetName(decl: Decl): String {
    return if (decl.astKind == ASTKind.EXTEND_DECL) { "extend" } else { decl.identifier.Val() }
}

private func OutputDeclInfo(rawMangled2Decl: RawMangled2DeclMap, rawMangledName: String): String {
    let decl = rawMangled2Decl.get(rawMangledName) ?? return rawMangledName
    return GetName(decl) + "(l:" + decl.begin.line.toString() + ", c:" + decl.begin.column.toString() + ")"
}

private func PrintCHIROptEffectMap(effectMap: OptEffectStrMap, rawMangled2Decl: RawMangled2DeclMap): Unit {
    let logger = IncrementalCompilationLogger.GetInstance()
    if (!logger.IsEnable()) { return }
    logger.LogLn("[CHIR Effect Map] START")
    let keys = ArrayList<String>()
    for ((key, _) in effectMap) { keys.add(key) }
    sort(keys)
    for (key in keys) {
        let values = ArrayList<String>()
        for (value in effectMap[key]) { values.add(value) }
        sort(values)
        var msg = OutputDeclInfo(rawMangled2Decl, key) + " -> "
        for (value in values) { msg += OutputDeclInfo(rawMangled2Decl, value) + "," }
        logger.LogLn(msg)
    }
    logger.LogLn("[CHIR Effect Map] END")
}

public func MergeCHIROptEffectMap(newMap: OptEffectStrMap, lastCachedMap: OptEffectStrMap,
    rawMangled2Decl: RawMangled2DeclMap): Unit {
    for ((src, affected) in newMap) {
        CJC_ASSERT(!src.isEmpty())
        CJC_ASSERT(!affected.contains(src))
        if (affected.isEmpty()) { continue }
        if (!lastCachedMap.contains(src)) { lastCachedMap[src] = HashSet<RawMangledName>() }
        for (mangle in affected) {
            CJC_ASSERT(!mangle.isEmpty())
            lastCachedMap[src].add(mangle)
        }
    }
    PrintCHIROptEffectMap(lastCachedMap, rawMangled2Decl)
}

public func DeleteRemovedNodesInCHIROptEffectMap(removedDecls: ArrayList<String>, effectMap: OptEffectStrMap): Unit {
    let keysToRemove = ArrayList<String>()
    for ((src, affected) in effectMap) {
        if (removedDecls.contains(src)) {
            keysToRemove.add(src)
            continue
        }
        let valuesToRemove = ArrayList<String>()
        for (mangle in affected) {
            if (removedDecls.contains(mangle)) { valuesToRemove.add(mangle) }
        }
        for (mangle in valuesToRemove) { affected.remove(mangle) }
    }
    for (src in keysToRemove) { effectMap.remove(src) }
}

public func DeleteRecompiledNodesInCHIROptEffectMap(recompiledNodes: HashSet<Decl>,
    effectMap: OptEffectStrMap): Unit {
    let recompiledMangledName = HashSet<String>()
    for (decl in recompiledNodes) {
        if (let Some(mainDecl) <- (decl as MainDecl)) {
            recompiledMangledName.add(mainDecl.desugarDecl.getOrThrow().rawMangleName)
        } else {
            recompiledMangledName.add(decl.rawMangleName)
        }
    }
    let keysToRemove = ArrayList<String>()
    for ((src, affected) in effectMap) {
        let valuesToRemove = ArrayList<String>()
        for (mangle in affected) {
            if (recompiledMangledName.contains(mangle)) { valuesToRemove.add(mangle) }
        }
        for (mangle in valuesToRemove) { affected.remove(mangle) }
        if (affected.isEmpty()) { keysToRemove.add(src) }
    }
    for (src in keysToRemove) { effectMap.remove(src) }
}

private func LoadCacheInfo(path: String, mangledName2DeclMap: RawMangled2DeclMap): Option<CompilationCache> {
    let (success, data, _) = FileUtil.ReadBinaryFileToBuffer(path)
    if (!success) { return None }
    return HashedASTLoader(data).TryDeserializeData(mangledName2DeclMap)
}

// Keep the package identity paired with each digest. Old CJOs stay on the
// declaration diff path, including in a build mixing old and new producers.
func ImportHashes(packages: ArrayList<PackageDecl>, source: Package): CjoExportHashes {
    let sorted = TreeMap<String, CjoExportHashes>()
    for (item in packages) {
        let pkg = item.srcPackage
        if (refEq(pkg, source)) { continue }
        if (let Some(hashes) <- pkg.cjoExportHashes) { sorted[pkg.fullPackageName] = hashes }
    }
    var signature = 0u64
    var body = 0u64
    for ((name, hashes) in sorted) {
        let key = SipHash.GetHashValue(name)
        signature = ASTHasher.CombineHash(ASTHasher.CombineHash(signature, key), hashes.signatureHash)
        body = ASTHasher.CombineHash(ASTHasher.CombineHash(body, key), hashes.exportBodyHash)
    }
    return CjoExportHashes(signature, body)
}

private type ImportedDeclarations = (ASTCache, RawMangled2DeclMap, SrcImportedDepMap, TypeMap, Bool)

private class ImportPackageWalker {
    private let map: RawMangled2DeclMap
    private let srcImportedDeps: SrcImportedDepMap
    private var canonical = true

    private init(map: RawMangled2DeclMap, srcImportedDeps: SrcImportedDepMap) {
        this.map = map
        this.srcImportedDeps = srcImportedDeps
    }

    public static func Get(sourcePackage: Package, importManager: SemaImportManager): ImportedDeclarations {
        let ret = ASTCache()
        let retMap = RawMangled2DeclMap()
        let srcImportedDeclDeps = SrcImportedDepMap()
        let relations = TypeMap()
        let collectedDecls = ArrayList<Decl>()
        let walker = ImportPackageWalker(retMap, srcImportedDeclDeps)
        for (packageDecl in importManager.GetAllImportedPackages(false)) {
            if (refEq(packageDecl.srcPackage, sourcePackage) || packageDecl.srcPackage.cjoExportHashes.isSome()) {
                continue
            }
            for (decl in GetAllDecls(packageDecl)) {
                if (decl.rawMangleName.isEmpty()) { continue }
                walker.UpdateMangleNameAndCollectDep(decl)
                collectedDecls.add(decl)
            }
        }
        for (decl in collectedDecls) {
            let declCache = walker.VisitTopLevel(decl)
            if (let Some(previous) <- ret.get(decl.rawMangleName)) {
                // Direct extensions of the same type share a raw mangle name.
                if ((let Some(ext) <- (decl as ExtendDecl)) && ext.inheritedTypes.isEmpty() &&
                    retMap[decl.rawMangleName].fullPackageName == decl.fullPackageName) {
                    previous.members.add(all: declCache.members)
                }
            } else {
                ret[decl.rawMangleName] = declCache
            }
            relations.CollectImportedDeclExtraRelation(decl)
        }
        return (ret, retMap, srcImportedDeclDeps, relations, walker.canonical)
    }

    // Only needed for a local rebuild. A clean consumer need not visit any
    // declarations or re-hash materialized bodies of fingerprinted imports.
    static func CollectHashedDependencies(args: IncrementalScopeAnalysisArgs, imported: ImportedDeclarations): Bool {
        let walker = ImportPackageWalker(imported[1], imported[2])
        for (item in args.importer.GetAllImportedPackages(false)) {
            if (refEq(item.srcPackage, args.srcPackage) || item.srcPackage.cjoExportHashes.isNone()) { continue }
            for (decl in GetAllDecls(item)) {
                if (decl.rawMangleName.isEmpty()) { continue }
                walker.UpdateMangleNameAndCollectDep(decl)
                imported[3].CollectImportedDeclExtraRelation(decl)
            }
        }
        return walker.canonical
    }

    private static func GetAllDecls(packageDecl: PackageDecl): ArrayList<Decl> {
        let result = ArrayList<Decl>()
        for (file in packageDecl.srcPackage.files) {
            for (decl in file.decls) { result.add(decl) }
            for (decl in file.exportedInternalDecls) { result.add(decl) }
        }
        return result
    }

    private func ReplaceTypeWithTyInMangleName(decl: Decl): Unit {
        if (NotIn(decl.astKind, [ASTKind.FUNC_DECL, ASTKind.VAR_DECL]) ||
            decl.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.MACRO_FUNC) ||
            decl.rawMangleName == TO_ANY) {
            return
        }
        // Runtime declarations can lack a source signature. Never truncate
        // the name before both the delimiter and replacement type are known.
        if (let Some(ty) <- decl.GetTy() && Ty.IsTyCorrect(ty) &&
            let Some(pos) <- decl.rawMangleName.lastIndexOf("$$")) {
            if (decl.astKind == ASTKind.VAR_DECL) {
                decl.rawMangleName = decl.rawMangleName[0..pos + 2] + ty.String()
                return
            }
            if (let Some(fn) <- (ty as FuncTy)) {
                decl.rawMangleName = decl.rawMangleName[0..pos + 2] + fn.retTy.String()
                return
            }
        }
        canonical = false
    }

    private func VisitTopLevel(decl: Decl): TopLevelDeclCache {
        let result = TopLevelDeclCache()
        var layout = decl.hash.instVar
        if (let Some(en) <- (decl as EnumDecl)) {
            for (ctor in en.constructors) {
                let fn = ctor.GetTy().flatMap({ ty => ty as FuncTy }) ?? continue
                for (param in fn.paramTys) {
                    layout = HashTypePackages(ASTHasher.CombineHash(layout, SipHash.GetHashValue(param.String())), param)
                }
            }
        }
        for (member in GetMembers(decl)) {
            if (member.rawMangleName.isEmpty()) { continue }
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC) &&
                let Some(ty) <- member.GetTy()) {
                layout = HashTypePackages(ASTHasher.CombineHash(layout, SipHash.GetHashValue(member.rawMangleName)), ty)
            }
            result.members.add(VisitMember(member))
        }
        result.instVarHash = layout
        result.virtHash = decl.hash.virt
        result.sigHash = decl.hash.sig
        result.srcUse = decl.hash.srcUse
        result.bodyHash = ASTHasher.ImportedDeclBodyHash(decl)
        return result
    }

    private func VisitMember(decl: Decl): MemberDeclCache {
        let result = MemberDeclCache()
        for (member in GetMembers(decl)) {
            if (member.rawMangleName.isEmpty()) { continue }
            result.members.add(VisitMember(member))
        }
        result.rawMangle = decl.rawMangleName
        result.sigHash = decl.hash.sig
        result.srcUse = decl.hash.srcUse
        result.bodyHash = ASTHasher.ImportedDeclBodyHash(decl)
        return result
    }

    private func UpdateMangleNameAndCollectDep(decl: Decl): Unit {
        ReplaceTypeWithTyInMangleName(decl)
        if (!map.contains(decl.rawMangleName)) { map[decl.rawMangleName] = decl }
        match (decl) {
            case fn: FuncDecl =>
                if (let Some(body) <- fn.funcBody && let Some(block) <- body.body) {
                    CollectSrcImportedDep(decl, block)
                }
            case variable: VarDecl =>
                if (let Some(initializer) <- variable.initializer) { CollectSrcImportedDep(decl, initializer) }
            case _ => ()
        }
        for (member in GetMembers(decl)) {
            if (member.rawMangleName.isEmpty()) { continue }
            UpdateMangleNameAndCollectDep(member)
        }
    }

    private func CollectSrcImportedDep(decl: Decl, bodyExpr: Expr): Unit {
        Walker(bodyExpr, visitPre: { node: Node =>
            if (let Some(usedDecl) <- node.GetTarget()) {
                if (!srcImportedDeps.contains(usedDecl)) { srcImportedDeps[usedDecl] = HashSet<Decl>() }
                srcImportedDeps[usedDecl].add(decl)
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func TerminateAnalysisAndRollback(cache: CompilationCache, args: IncrementalScopeAnalysisArgs,
    msg: String, collected!: Option<ImportedDeclarations> = None): IncreResult {
    let imported = collected ?? ImportPackageWalker.Get(args.srcPackage, args.importer)
    cache.importHashes = ImportHashes(args.importer.GetAllImportedPackages(false), args.srcPackage)
    ImportPackageWalker.CollectHashedDependencies(args, imported)
    cache.curPkgASTCache.clear()
    for ((mangle, declCache) in args.astCacheInfo) { cache.curPkgASTCache[mangle] = declCache }
    cache.importedASTCache.clear()
    for ((mangle, declCache) in imported[0]) { cache.importedASTCache[mangle] = declCache }
    for ((mangle, decl) in args.rawMangleName2DeclMap) { imported[1][mangle] = decl }
    IncrementalCompilationLogger.GetInstance().LogLn(msg)
    let result = IncreResult()
    result.kind = IncreKind.ROLLBACK
    result.cacheInfo = cache
    result.mangle2decl = imported[1]
    return result
}

private func IsCCOutFuncNeedToRecompileOrDelete(preCache: CompilationCache,
    pollutionRes: PollutionResult): Bool {
    if (preCache.ccOutFuncs.isEmpty()) { return false }
    for (rawMangle in pollutionRes.deleted) {
        if (preCache.ccOutFuncs.contains(rawMangle)) {
            IncrementalCompilationLogger.GetInstance().LogLn("closure convert out func recompile: " + rawMangle)
            return true
        }
    }
    for (decl in pollutionRes.declsToRecompile) {
        if (preCache.ccOutFuncs.contains(decl.rawMangleName)) {
            IncrementalCompilationLogger.GetInstance().LogLn(
                "closure convert out func recompile: " + decl.rawMangleName)
            return true
        }
    }
    return false
}

private func BuildMangleMapForCachedInfo(memCache: MemberDeclCache,
    mangleMap: HashMap<RawMangledName, String>): Unit {
    mangleMap[memCache.rawMangle] = memCache.cgMangle
    for (member in memCache.members) { BuildMangleMapForCachedInfo(member, mangleMap) }
}

private func BuildMangleMapForCachedInfo(rawMangle: String, topCache: TopLevelDeclCache,
    mangleMap: HashMap<RawMangledName, String>): Unit {
    mangleMap[rawMangle] = topCache.cgMangle
    for (member in topCache.members) { BuildMangleMapForCachedInfo(member, mangleMap) }
}

private func GetCgManglesForDelete(cachedInfo: CompilationCache,
    deleted: ArrayList<RawMangledName>): ArrayList<String> {
    if (deleted.isEmpty()) { return ArrayList<String>() }
    let mangleMap = HashMap<RawMangledName, String>()
    for ((rawMangle, cache) in cachedInfo.curPkgASTCache) {
        BuildMangleMapForCachedInfo(rawMangle, cache, mangleMap)
    }
    for ((rawMangle, cache) in cachedInfo.importedASTCache) {
        BuildMangleMapForCachedInfo(rawMangle, cache, mangleMap)
    }
    let deletedMangleNames = ArrayList<String>()
    for (mangle in deleted) {
        if (let Some(cgMangle) <- mangleMap.get(mangle)) {
            deletedMangleNames.add(cgMangle)
        } else {
            CJC_ABORT()
        }
    }
    return deletedMangleNames
}

private func SameCompileArgs(current: Array<String>, cached: ArrayList<String>): Bool {
    if (current.size != cached.size) { return false }
    for ((index, arg) in current.enumerate()) {
        if (arg != cached[index]) { return false }
    }
    return true
}

public func IncrementalScopeAnalysis(args: IncrementalScopeAnalysisArgs): IncreResult {
    let cachePath = args.op.GenerateCachedPathName(args.srcPackage.fullPackageName, CACHED_AST_EXTENSION)
    let loadingResult = LoadCacheInfo(cachePath, args.rawMangleName2DeclMap)
    let cjoPath = args.op.GenerateCachedPathName(args.srcPackage.fullPackageName, SERIALIZED_FILE_EXTENSION)
    let previousCache = if (let Some(cache) <- loadingResult && FileUtil.FileExist(cjoPath)) {
        cache
    } else {
        return TerminateAnalysisAndRollback(CompilationCache(), args,
            "load cached info failed, roll back to full compilation")
    }
    if (!SameCompileArgs(args.op.ToSerialized(), previousCache.compileArgs)) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "compile args changed, roll back to full compilation")
    }
    if (PackageInputHash(args.srcPackage) != previousCache.specs) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "package, import specs or global assembly changed, roll back to full compilation")
    }
    let hashes = ImportHashes(args.importer.GetAllImportedPackages(false), args.srcPackage)
    if (hashes.signatureHash != previousCache.importHashes.signatureHash ||
        hashes.exportBodyHash != previousCache.importHashes.exportBodyHash) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "imported signature or exported body changed, roll back to full compilation")
    }
    let imported = ImportPackageWalker.Get(args.srcPackage, args.importer)
    if (!imported[4]) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "noncanonical imported signature, roll back to full compilation", collected: Some(imported))
    }
    let diffResult = ASTDiff(ASTDiffArgs(previousCache, imported[0], imported[1], args.rawMangleName2DeclMap,
        args.astCacheInfo, args.fileMap, args.op))
    diffResult.changedDecls.Dump()
    if (!diffResult.changedDecls.HasChange()) {
        let result = IncreResult()
        result.kind = IncreKind.NO_CHANGE
        result.cacheInfo = previousCache
        result.mangle2decl = diffResult.mangled2Decl
        return result
    }
    if (!diffResult.changedDecls.aliases.isEmpty()) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "type alias changed, roll back to full compilation")
    }
    if (!ImportPackageWalker.CollectHashedDependencies(args, imported)) {
        return TerminateAnalysisAndRollback(previousCache, args,
            "noncanonical imported signature, roll back to full compilation", collected: Some(imported))
    }
    let srcPkgDecl = args.importer.GetPackageDecl(args.srcPackage.fullPackageName)
    CJC_NULLPTR_CHECK(srcPkgDecl)
    let pollutionRes = PollutionAnalyzer.Get(PollutionAnalyseArgs(diffResult.changedDecls,
        srcPkgDecl.getOrThrow(), imported[2], previousCache.semaInfo, previousCache.chirOptInfo,
        previousCache.fileMap, args.importer, diffResult.mangled2Decl, args.directExtends, imported[3]))
    if (IsCCOutFuncNeedToRecompileOrDelete(previousCache, pollutionRes)) {
        DumpDeclsToRecompile(pollutionRes.declsToRecompile)
        DumpDeleted(pollutionRes.deleted)
        return TerminateAnalysisAndRollback(previousCache, args,
            "closure convert out func recompile, roll back to full compilation")
    }
    if (pollutionRes.kind == IncreKind.INCR) {
        for (decl in pollutionRes.declsToRecompile) { decl.toBeCompiled = true }
    }
    let deletedMangleNames = GetCgManglesForDelete(previousCache, pollutionRes.deleted)
    previousCache.curPkgASTCache.clear()
    for ((mangle, declCache) in args.astCacheInfo) { previousCache.curPkgASTCache[mangle] = declCache }
    previousCache.importedASTCache.clear()
    for ((mangle, declCache) in imported[0]) { previousCache.importedASTCache[mangle] = declCache }
    let result = IncreResult()
    result.kind = pollutionRes.kind
    for (decl in pollutionRes.declsToRecompile) { result.declsToRecompile.add(decl) }
    for (mangle in pollutionRes.deleted) { result.deleted.add(mangle) }
    for (mangle in deletedMangleNames) { result.deletedMangleNames.add(mangle) }
    result.cacheInfo = previousCache
    result.mangle2decl = diffResult.mangled2Decl
    for (mangle in pollutionRes.reBoxedTypes) { result.reBoxedTypes.add(mangle) }
    return result
}
