package cjcj::incremental_compilation

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::mangle.ASTMangler
import cjcj::option.GetHardwareConcurrency
import cjcj::parse.{ASTHasher, GetTrimmedPath}
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, SipHash, TaskQueue, TaskResult}

// Assembly is emitted in file/declaration order and has no unique source
// mangle. Keep the file boundary and the number of declarations in the hash.
private func GlobalAsmFingerprint(file: File): Option<UInt64> {
    var hash = 0u64
    var count = 0u64
    for (decl in file.decls) {
        if (let Some(assembly) <- (decl as GlobalAsmDecl)) {
            hash = ASTHasher.CombineHash(hash, UInt64(assembly.templates.size))
            for (line in assembly.templates) {
                hash = ASTHasher.CombineHash(hash, SipHash.GetHashValue(line))
            }
            hash = ASTHasher.CombineHash(hash, UInt64(assembly.optionsMask))
            for (operand in assembly.operands) {
                hash = ASTHasher.CombineHash(hash, SipHash.GetHashValue(operand.ToString()))
            }
            count++
        }
    }
    if (count == 0) { return None }
    hash = ASTHasher.CombineHash(hash, SipHash.GetHashValue(GetTrimmedPath(Some(file))))
    return Some(ASTHasher.CombineHash(hash, count))
}

func PackageInputHash(pkg: Package): UInt64 {
    // Invalidate caches built before global assembly tracking or before AST
    // function types encoded their arity in declaration keys.
    var hash = ASTHasher.CombineHash(ASTHasher.HashSpecs(pkg), SipHash.GetHashValue("globalAsm-v1/func-arity-v1"))
    for (file in pkg.files) {
        if (let Some(assembly) <- GlobalAsmFingerprint(file)) {
            hash = ASTHasher.CombineHash(hash, assembly)
        }
    }
    return hash
}

private struct OrderEvent {
    let decl: Decl
    let isDirectExtend: Bool
    let gvid: Int64

    init(decl: Decl, isDirectExtend: Bool, gvid: Int64) {
        this.decl = decl
        this.isDirectExtend = isDirectExtend
        this.gvid = gvid
    }
}

private class FileASTCacheResult {
    let path: String
    let fileDecls: ArrayList<Decl> = ArrayList<Decl>()
    let orderEvents: ArrayList<OrderEvent> = ArrayList<OrderEvent>()
    let retEntries: ArrayList<(RawMangledName, TopLevelDeclCache)> = ArrayList<(RawMangledName, TopLevelDeclCache)>()
    let collectedDecls: ArrayList<Decl> = ArrayList<Decl>()

    init(path: String) {
        this.path = path
    }
}

private class FileASTCacheWorker {
    private let mangler: ASTMangler
    private let srcInfo: (Bool, Bool)
    private var gid: Int64 = 0
    private var invp: Bool = false
    private var curResult: Option<FileASTCacheResult> = None

    init(mangler: ASTMangler, srcInfo: (Bool, Bool)) {
        this.mangler = mangler
        this.srcInfo = srcInfo
    }

    func WalkFile(file: File): FileASTCacheResult {
        gid = 0
        invp = false
        let result = FileASTCacheResult(GetTrimmedPath(Some(file)))
        curResult = Some(result)
        var idx: Int64 = 0
        while (idx < file.decls.size) {
            let decl = file.decls[idx]
            if (idx == 0 && (decl as VarDeclAbstract).isSome()) {
                gid--
            }
            WalkDecl(decl)
            idx++
        }
        curResult = None
        return result
    }

    private func WalkDecl(decl: Decl): Unit {
        if (decl is GlobalAsmDecl) { return }
        let out = curResult.getOrThrow()
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (extendDecl.inheritedTypes.isEmpty()) {
                extendDecl.rawMangleName = mangler.Mangle(extendDecl)
                out.orderEvents.add(OrderEvent(decl, true, gid))
                for (member in extendDecl.GetMemberDeclPtrs()) {
                    PrevisitDirectExtendMember(member)
                }
                return
            }
        }
        out.orderEvents.add(OrderEvent(decl, false, gid))
        let declCache = VisitTopLevel(decl)
        out.retEntries.add((decl.rawMangleName, declCache))
        out.collectedDecls.add(decl)
    }

    private static func CombineDeclHash(acc: UInt64, decl: Decl): UInt64 {
        var result = ASTHasher.CombineHash(acc, SipHash.GetHashValue(decl.rawMangleName))
        result = ASTHasher.CombineHash(result, ASTHasher.SigHash(decl))
        result = ASTHasher.CombineHash(result, ASTHasher.SrcUseHash(decl))
        return result
    }

    private func VisitMemberVariables(decl: Decl): UInt64 {
        var hashed: UInt64 = 0u64
        var primaryCtor: Option<PrimaryCtorDecl> = None
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.VAR_DECL) {
                if (IsInstance(member)) {
                    hashed = CombineDeclHash(hashed, member)
                    let memberVar = (member as VarDecl).getOrThrow()
                    if (let None <- memberVar.typeNode) {
                        hashed = ASTHasher.CombineHash(hashed, ASTHasher.BodyHash(memberVar, srcInfo: (true, true)))
                    }
                }
            } else if (member.astKind == ASTKind.PRIMARY_CTOR_DECL) {
                primaryCtor = member as PrimaryCtorDecl
            }
        }
        if (let Some(pc) <- primaryCtor) {
            if (let Some(funcBody) <- pc.funcBody) {
                for (paramList in funcBody.paramLists) {
                    for (param in paramList.params) {
                        if (param.isMemberParam) {
                            hashed = CombineDeclHash(hashed, param)
                        }
                    }
                }
            }
        }
        return hashed
    }

    private func VisitEnumConstructors(decl: EnumDecl): UInt64 {
        var hashed = SipHash.GetHashValue(decl.hasEllipsis)
        for (constructor in decl.constructors) {
            hashed = CombineDeclHash(hashed, constructor)
        }
        return hashed
    }

    private func VirtualHashOfInterface(decl: Decl): UInt64 {
        var hashed: UInt64 = 0u64
        let allMemberFuncs = ArrayList<Decl>()
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.FUNC_DECL) {
                allMemberFuncs.add(member)
            } else if (let Some(propDecl) <- (member as PropDecl)) {
                allMemberFuncs.add(propDecl)
                for (getter in propDecl.getters) {
                    allMemberFuncs.add(getter)
                }
                for (setter in propDecl.setters) {
                    allMemberFuncs.add(setter)
                }
            }
        }
        sort(allMemberFuncs, by: { left: Decl, right: Decl =>
            if (left.rawMangleName < right.rawMangleName) {
                Ordering.LT
            } else if (left.rawMangleName > right.rawMangleName) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        for (member in allMemberFuncs) {
            hashed = CombineDeclHash(hashed, member)
            if (IsUntyped(member)) {
                hashed = ASTHasher.CombineHash(hashed, ASTHasher.BodyHash(member, srcInfo: (false, false)))
            }
        }
        return hashed
    }

    private func VisitVarWithPattern(decl: VarWithPatternDecl): Unit {
        CJC_NULLPTR_CHECK(decl.irrefutablePattern)
        Walker(decl.irrefutablePattern.getOrThrow(), visitPre: { node: Node =>
            if (let Some(varDecl) <- (node as VarDecl)) {
                WalkDecl(varDecl)
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    }

    private func VisitTopLevelDeclMembers(decl: Decl, result: TopLevelDeclCache): Unit {
        for (member in decl.GetMemberDeclPtrs()) {
            if (IsStaticVar(member)) {
                result.members.add(VisitMember(member))
            }
        }
        for (member in decl.GetMemberDeclPtrs()) {
            if (!IsStaticVar(member)) {
                result.members.add(VisitMember(member))
                if (let Some(primaryCtor) <- (member as PrimaryCtorDecl)) {
                    if (let Some(funcBody) <- primaryCtor.funcBody) {
                        if (!funcBody.paramLists.isEmpty()) {
                            for (param in funcBody.paramLists[0].params) {
                                if (param.isMemberParam) {
                                    result.members.add(VisitMember(param))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func PrevisitDirectExtendMember(decl: Decl): Unit {
        for (member in GetMembers(decl)) {
            PrevisitDirectExtendMember(member)
        }
        let out = curResult.getOrThrow()
        decl.rawMangleName = mangler.Mangle(decl)
        out.collectedDecls.add(decl)
        decl.hash.srcUse = ASTHasher.SrcUseHash(decl)
        HashLocalBody(decl)
        decl.hash.sig = ASTHasher.SigHash(decl)
        decl.hash.gvid = gid
        if (IsOOEAffectedDecl(decl)) {
            out.fileDecls.add(decl)
        }
    }

    private func HashLocalBody(decl: Decl): Unit {
        decl.hash.bodyHash = ASTHasher.BodyHash(decl, srcInfo: srcInfo)
        // Source positions can move when an unrelated function changes length.
        // A const or generic initializer may be exported along with functions.
        if (decl is FuncDecl || decl.astKind == ASTKind.VAR_DECL) {
            decl.hash.exportBodyHash = if (srcInfo[0] || srcInfo[1]) { Some(ASTHasher.BodyHash(decl)) } else { None }
        }
    }

    private func VisitTopLevelImpl1(decl: Decl, result: TopLevelDeclCache): Unit {
        let out = curResult.getOrThrow()
        if (decl.astKind == ASTKind.ENUM_DECL) {
            result.instVarHash = VisitEnumConstructors((decl as EnumDecl).getOrThrow())
        } else if (decl.astKind == ASTKind.INTERFACE_DECL) {
            result.virtHash = VirtualHashOfInterface(decl)
        } else if (decl.astKind == ASTKind.CLASS_DECL) {
            result.virtHash = ASTHasher.VirtualHash((decl as ClassDecl).getOrThrow())
            result.instVarHash = VisitMemberVariables(decl)
        } else if (decl.astKind == ASTKind.STRUCT_DECL) {
            result.instVarHash = VisitMemberVariables(decl)
        } else if (decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
            gid++
            invp = true
            VisitVarWithPattern((decl as VarWithPatternDecl).getOrThrow())
            invp = false
            result.isGV = true
            CJC_ASSERT(IsOOEAffectedDecl(decl))
            out.fileDecls.add(decl)
        } else if (decl.astKind == ASTKind.VAR_DECL) {
            result.isGV = !invp
            if (!invp) {
                gid++
                if (IsOOEAffectedDecl(decl)) {
                    out.fileDecls.add(decl)
                }
            }
        } else if (decl.astKind == ASTKind.FUNC_DECL) {
            if (IsOOEAffectedDecl(decl)) {
                out.fileDecls.add(decl)
            }
        } else if (decl.astKind == ASTKind.MAIN_DECL || decl.astKind == ASTKind.MACRO_DECL) {
            out.fileDecls.add(decl)
        }
    }

    private func VisitTopLevel(decl: Decl): TopLevelDeclCache {
        let result = TopLevelDeclCache()
        VisitTopLevelDeclMembers(decl, result)
        decl.rawMangleName = mangler.Mangle(decl)
        decl.hash.srcUse = ASTHasher.SrcUseHash(decl)
        result.srcUse = decl.hash.srcUse
        HashLocalBody(decl)
        result.bodyHash = decl.hash.bodyHash
        decl.hash.sig = ASTHasher.SigHash(decl)
        result.sigHash = decl.hash.sig
        VisitTopLevelImpl1(decl, result)
        decl.hash.instVar = result.instVarHash
        decl.hash.virt = result.virtHash
        result.gvid = GlobalVarIndex(GetTrimmedPath(decl.curFile), gid)
        decl.hash.gvid = gid
        result.astKind = UInt8(ASTKindIndex(decl.astKind))
        return result
    }

    private func VisitMember(decl: Decl): MemberDeclCache {
        let result = MemberDeclCache()
        for (member in GetMembers(decl)) {
            result.members.add(VisitMember(member))
        }
        let out = curResult.getOrThrow()
        decl.rawMangleName = mangler.Mangle(decl)
        result.rawMangle = decl.rawMangleName
        out.collectedDecls.add(decl)
        decl.hash.srcUse = ASTHasher.SrcUseHash(decl)
        result.srcUse = decl.hash.srcUse
        HashLocalBody(decl)
        result.bodyHash = decl.hash.bodyHash
        decl.hash.sig = ASTHasher.SigHash(decl)
        result.sigHash = decl.hash.sig
        if (IsStaticVar(decl)) {
            gid++
        }
        result.gvid = GlobalVarIndex(GetTrimmedPath(decl.curFile), gid)
        decl.hash.gvid = gid
        if (IsOOEAffectedDecl(decl)) {
            out.fileDecls.add(decl)
        }
        if (IsMemberParam(decl)) {
            result.astKind = UInt8(ASTKindIndex(ASTKind.VAR_DECL))
            result.isGV = false
        } else {
            result.astKind = UInt8(ASTKindIndex(decl.astKind))
            result.isGV = decl.astKind == ASTKind.VAR_DECL && decl.TestAttr(Attribute.STATIC)
        }
        return result
    }
}

private func HasUniqueFileNames(files: ArrayList<File>): Bool {
    let seen = HashSet<String>()
    for (file in files) {
        if (!seen.add(file.fileName)) {
            return false
        }
    }
    return true
}

public class ASTCacheCalculator {
    public let mangled2Decl: RawMangled2DeclMap = RawMangled2DeclMap()
    public let ret: ASTCache = ASTCache()
    public let duplicatedMangleNames: HashSet<Decl> = HashSet<Decl>()
    public let directExtends: HashMap<RawMangledName, ArrayList<(ExtendDecl, Int64)>> =
        HashMap<RawMangledName, ArrayList<(ExtendDecl, Int64)>>()
    public let order: ArrayList<Decl> = ArrayList<Decl>()
    public let fileMap: FileMap = FileMap()

    private let pkg: Package
    private let mangler: ASTMangler
    private let srcInfo: (Bool, Bool)
    private let jobs: Int64
    // File walks are pure with respect to the package revision. Keep their
    // result behind a revision table so repeated incremental queries can reuse
    // unchanged files and avoid rebuilding the declaration pointer graph.
    private let fileQueries: RevisionQueryEngine = RevisionQueryEngine()
    private let memoizedFiles: HashMap<String, FileASTCacheResult> = HashMap<String, FileASTCacheResult>()

    public init(pkg: Package, srcInfo: (Bool, Bool), jobs!: Int64 = 0) {
        this.pkg = pkg
        this.mangler = ASTMangler(pkg.fullPackageName)
        this.srcInfo = srcInfo
        this.jobs = jobs
    }

    public func Walk(): Unit {
        // Walk is restartable. This is required for the memoized path because
        // unchanged file results are merged again on a later revision.
        mangled2Decl.clear()
        ret.clear()
        duplicatedMangleNames.clear()
        directExtends.clear()
        order.clear()
        fileMap.clear()
        fileQueries.BeginRevision()
        let effectiveJobs = if (jobs > 0) { jobs } else { Int64(GetHardwareConcurrency()) }
        let paths = HashSet<String>()
        var uniquePaths = true
        for (file in pkg.files) {
            if (!paths.add(file.filePath)) {
                uniquePaths = false
                break
            }
        }
        if (!uniquePaths) {
            // Synthetic files can share a path. A path-keyed memo cannot distinguish them.
            let worker = FileASTCacheWorker(mangler, srcInfo)
            for (file in pkg.files) { MergeFileResult(worker.WalkFile(file)) }
        } else if (pkg.files.size > 1 && effectiveJobs > 1 && HasUniqueFileNames(pkg.files)) {
            let width = if (pkg.files.size < effectiveJobs) { pkg.files.size } else { effectiveJobs }
            let queue = TaskQueue(width)
            let cached = Array<Option<FileASTCacheResult>>(pkg.files.size, repeat: None)
            let misses = ArrayList<(String, String, UInt64, File)>()
            let pkgName = pkg.fullPackageName
            let info = srcInfo
            for (i in 0..pkg.files.size) {
                let targetFile = pkg.files[i]
                let path = targetFile.filePath
                let inputKey = "file-input:" + path
                let queryKey = "file-walk:" + path
                let fingerprint = FileRevisionFingerprint(targetFile)
                fileQueries.SetInput(inputKey, fingerprint)
                fileQueries.Define(queryKey, { reads =>
                    let _ = reads.Get(inputKey)
                    let result = FileASTCacheWorker(ASTMangler(pkgName), info).WalkFile(targetFile)
                    memoizedFiles[path] = result
                    return fingerprint
                })
                if (fileQueries.CanReuse(queryKey) && memoizedFiles.contains(path)) {
                    cached[i] = Some(memoizedFiles[path])
                } else {
                    misses.add((path, queryKey, fingerprint, targetFile))
                }
            }
            let results = ArrayList<TaskResult<FileASTCacheResult>>(misses.size)
            for (miss in misses) {
                let targetFile = miss[3]
                results.add(queue.AddTask<FileASTCacheResult>({ =>
                    FileASTCacheWorker(ASTMangler(pkgName), info).WalkFile(targetFile)
                }, priority: UInt64(targetFile.decls.size)))
            }
            queue.RunAndWaitForAllTasksCompleted()
            var missIndex = 0
            for (i in 0..pkg.files.size) {
                let file = pkg.files[i]
                let path = file.filePath
                let result = if (let Some(hit) <- cached[i]) {
                    hit
                } else {
                    let miss = misses[missIndex]
                    let computed = results[missIndex].get()
                    memoizedFiles[path] = computed
                    fileQueries.Publish(miss[1], miss[2],
                        ArrayList<String>(["file-input:" + miss[0]]))
                    missIndex++
                    computed
                }
                MergeFileResult(result)
            }
        } else {
            let worker = FileASTCacheWorker(mangler, srcInfo)
            for (file in pkg.files) {
                MergeFileResult(WalkFileWithMemo(worker, file))
            }
        }

        for ((mangle, extends) in directExtends) {
            mangled2Decl[mangle] = extends[0][0]
            ret[mangle] = ComputeDirectExtend(extends)
        }
    }

    private func WalkFileWithMemo(worker: FileASTCacheWorker, file: File): FileASTCacheResult {
        let path = file.filePath
        let inputKey = "file-input:" + path
        let queryKey = "file-walk:" + path
        let fingerprint = FileRevisionFingerprint(file)
        fileQueries.SetInput(inputKey, fingerprint)
        let _ = fileQueries.Query(queryKey, { reads =>
            let _ = reads.Get(inputKey)
            let result = worker.WalkFile(file)
            memoizedFiles[path] = result
            return fingerprint
        })
        return memoizedFiles[path]
    }

    private func HashDeclForRevision(acc: UInt64, decl: Decl): UInt64 {
        var result = ASTHasher.CombineHash(acc, UInt64(decl.hashCode()))
        result = ASTHasher.CombineHash(result, ASTHasher.BodyHash(decl, srcInfo: srcInfo))
        result = ASTHasher.CombineHash(result, ASTHasher.SigHash(decl))
        result = ASTHasher.CombineHash(result, ASTHasher.SrcUseHash(decl))
        let members = decl.GetMemberDeclPtrs()
        result = ASTHasher.CombineHash(result, UInt64(members.size))
        for (member in members) {
            result = HashDeclForRevision(result, member)
            for (nested in GetMembers(member)) {
                result = HashDeclForRevision(result, nested)
            }
        }
        return result
    }

    private func FileRevisionFingerprint(file: File): UInt64 {
        var result = ASTHasher.HashSpecs(file)
        result = ASTHasher.CombineHash(result, UInt64(file.hashCode()))
        if (let Some(assembly) <- GlobalAsmFingerprint(file)) {
            result = ASTHasher.CombineHash(result, assembly)
        }
        for (decl in file.decls) {
            if (decl is GlobalAsmDecl) { continue }
            result = HashDeclForRevision(result, decl)
        }
        return ASTHasher.CombineHash(result, UInt64(file.decls.size))
    }

    private func MergeFileResult(fileRes: FileASTCacheResult): Unit {
        if (!fileMap.contains(fileRes.path)) {
            fileMap[fileRes.path] = ArrayList<Decl>()
        }
        let targetFileDecls = fileMap[fileRes.path]
        for (decl in fileRes.fileDecls) {
            targetFileDecls.add(decl)
        }
        for (ev in fileRes.orderEvents) {
            if (ev.isDirectExtend) {
                let extendDecl = (ev.decl as ExtendDecl).getOrThrow()
                if (!directExtends.contains(extendDecl.rawMangleName)) {
                    directExtends[extendDecl.rawMangleName] = ArrayList<(ExtendDecl, Int64)>()
                    order.add(ev.decl)
                }
                directExtends[extendDecl.rawMangleName].add((extendDecl, ev.gvid))
            } else {
                order.add(ev.decl)
            }
        }
        for ((mangle, cache) in fileRes.retEntries) {
            ret[mangle] = cache
        }
        for (decl in fileRes.collectedDecls) {
            CollectDecl(decl)
        }
    }

    private func ComputeDirectExtend(extends: ArrayList<(ExtendDecl, Int64)>): TopLevelDeclCache {
        let result = TopLevelDeclCache()
        let members = ArrayList<Decl>()
        for (extendEntry in extends) {
            for (member in extendEntry[0].members) {
                result.members.add(RevisitDirectExtendMember(member, extendEntry[1]))
                if (member.TestAttr(Attribute.PUBLIC)) {
                    members.add(member)
                }
            }
        }
        let decl = extends[0][0]
        decl.hash.srcUse = ASTHasher.SrcUseHash(decl)
        result.srcUse = decl.hash.srcUse
        decl.hash.sig = ASTHasher.SigHash(decl)
        result.sigHash = decl.hash.sig
        decl.hash.bodyHash = ASTHasher.HashMemberAPIs(members)
        result.bodyHash = decl.hash.bodyHash
        result.gvid = GlobalVarIndex(GetTrimmedPath(decl.curFile), extends[0][1])
        decl.hash.gvid = result.gvid.id
        result.astKind = UInt8(ASTKindIndex(decl.astKind))
        result.isGV = false
        return result
    }

    private func RevisitDirectExtendMember(decl: Decl, gvid: Int64): MemberDeclCache {
        let result = MemberDeclCache()
        for (member in GetMembers(decl)) {
            result.members.add(RevisitDirectExtendMember(member, gvid))
        }
        result.rawMangle = decl.rawMangleName
        result.srcUse = decl.hash.srcUse
        result.bodyHash = decl.hash.bodyHash
        result.sigHash = decl.hash.sig
        result.astKind = UInt8(ASTKindIndex(decl.astKind))
        result.gvid.file = GetTrimmedPath(decl.curFile)
        decl.hash.gvid = gvid
        result.gvid.id = gvid
        for (member in decl.GetMemberDeclPtrs()) {
            member.hash.gvid = gvid
        }
        for (member in result.members) {
            member.gvid.id = gvid
        }
        return result
    }

    private func CollectDecl(decl: Decl): Unit {
        let mangled = decl.rawMangleName
        if (let Some(oldDecl) <- mangled2Decl.get(mangled)) {
            duplicatedMangleNames.add(decl)
            duplicatedMangleNames.add(oldDecl)
        }
        mangled2Decl[mangled] = decl
    }
}
