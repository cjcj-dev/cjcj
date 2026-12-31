package cjcj::codegen

import std.collection.*
import std.env.getVariable
import std.fs.{Directory, File, FileInfo, exists, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, Attribute, ChirArenaPackage, ExprKind, FuncKind, INVALID_LOCATION}
import cjcj::incremental_compilation.{CGUObjectCachePath, CGUObjectManifest, CGUObjectManifestPath, SplitCacheFile}
import cjcj::option.{GlobalOptions, INCREMENTAL_MICRO_CGU_LIMIT, InProcessBackendConfig, MaybeUInt64, OptimizationLevel, OutputMode, ParseTargetTriple}

private class CGUIncrementalStreamOptions <: GlobalOptions & FinalizedModuleStream {
    let outDir: String
    var backendConfig: Option<InProcessBackendConfig> = None
    let publishedPaths = ArrayList<String>()
    let publishedOk = ArrayList<Bool>()

    init(cacheDir: String, outDir: String, optLevel!: OptimizationLevel = OptimizationLevel.O0,
        splitNum!: UInt64 = 2u64) {
        super()
        this.outDir = outDir
        @Assert(ParseTargetTriple(this, "x86_64-unknown-linux-gnu"))
        host = target
        enIncrementalCompilation = true
        compilationCachedPath = cacheDir
        outputMode = OutputMode.STATIC_LIB
        optimizationLevel = optLevel
        jobs = MaybeUInt64(splitNum)
        aggressiveParallelCompile = MaybeUInt64(splitNum)
        aggressiveParallelCompileSplitNum = MaybeUInt64(splitNum)
        displayLineInfo = false
        backendConfig = Some(InProcessBackendConfig(this, ""))
    }

    public func PrepareFinalizedBitcode(_: Int64): Unit {
        let (ok, message) = InitInProcessLLVMBackend(["backend"])
        if (!ok) {
            throw IllegalStateException("failed to initialize in-process LLVM backend: " + message)
        }
    }

    public func GetInProcessBackendConfig(): Option<InProcessBackendConfig> {
        return backendConfig
    }

    public func PlanFinalizedBitcode(packageName: String, total: Int64): Option<ArrayList<String>> {
        publishedPaths.clear()
        publishedOk.clear()
        let paths = ArrayList<String>(total)
        for (i in 0..total) {
            let p = "${outDir}/${i}-${packageName}.o"
            paths.add(p)
            publishedPaths.add(p)
        }
        return Some(paths)
    }

    public func PublishFinalizedBitcode(_: Int64, saved: Bool): Unit {
        publishedOk.add(saved)
    }
}

private func BuildSplitTestPackage(
    pkgName: String,
    valA!: UInt64 = 10u64,
    valB!: UInt64 = 20u64,
    includeDeadInB!: Bool = false,
    includeUnrelatedC!: Bool = false,
    aCallsB!: Bool = false,
    bTakesArg!: Bool = false,
    inlineVal!: Option<UInt64> = None
): ChirArenaPackage {
    let b = CGFixture(pkgName)
    let pkg = b.pkg
    let i64 = b.GetInt64Ty()

    // Package init declaration required by InitializeCjStringLiteral.
    let initFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()),
        "_CGP_cgu_incr_init", srcCodeIdentifier: "pkg_init", packageName: pkgName)
    initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
    pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

    // Optional imported inline helper (in codegenSourceImports so CHIRSplitter.AddSourceImports attaches it).
    let inlineHelper: Option<ArenaFunction> = if (let Some(iv) <- inlineVal) {
        let helper = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), i64),
            "cgu_inline_helper", srcCodeIdentifier: "cgu_inline_helper", packageName: "ext_pkg")
        helper.EnableAttr(Attribute.IMPORTED)
        let hb = CGGroup(helper)
        hb.Block()
        let he = hb.Entry()
        let hRet = he.Allocate(b.GetRefTy(i64), i64)
        hRet.ReturnSlot()
        let hConst = he.Constant(i64, iv)
        he.Store(hConst, hRet)
        he.Exit()
        pkg.codegenSourceImports.add(helper.id)
        Some(helper)
    } else {
        None
    }

    // func_b: either () -> Int64 or (Int64) -> Int64.
    let bParams = if (bTakesArg) { ArrayList<ArenaTypeRef>([i64]) } else { ArrayList<ArenaTypeRef>() }
    let funcB = b.CreateFunction(b.GetFuncTy(bParams, i64), "cgu_func_b",
        srcCodeIdentifier: "cgu_func_b", packageName: pkgName)
    let bParamVal: Option<CGOperand> = if (bTakesArg) { Some(funcB.Param(i64, INVALID_LOCATION)) } else { None }
    let bodyB = CGGroup(funcB)
    bodyB.Block()
    let entryB = bodyB.Entry()
    let retB = entryB.Allocate(b.GetRefTy(i64), i64)
    retB.ReturnSlot()
    let cB = entryB.Constant(i64, valB)
    if (let Some(p) <- bParamVal) {
        let sum = entryB.Binary(ExprKind.ADD, i64, p, cB)
        entryB.Store(sum, retB)
    } else {
        entryB.Store(cB, retB)
    }
    entryB.Exit()

    // func_a: placed in the other CGU partition.
    let funcA = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), i64), "cgu_func_a",
        srcCodeIdentifier: "cgu_func_a", packageName: pkgName)
    let bodyA = CGGroup(funcA)
    bodyA.Block()
    let entryA = bodyA.Entry()
    let retA = entryA.Allocate(b.GetRefTy(i64), i64)
    retA.ReturnSlot()
    let cA = entryA.Constant(i64, valA)
    if (aCallsB) {
        let callB = if (bTakesArg) {
            entryA.Apply(i64, funcB, args: [cA])
        } else {
            entryA.Apply(i64, funcB)
        }
        entryA.Store(callB, retA)
    } else if (let Some(helper) <- inlineHelper) {
        let callH = entryA.Apply(i64, helper)
        entryA.Store(callH, retA)
    } else {
        entryA.Store(cA, retA)
    }
    entryA.Exit()

    if (includeDeadInB) {
        let deadFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), i64), "cgu_dead_fn",
            srcCodeIdentifier: "cgu_dead_fn", packageName: pkgName)
        let bodyD = CGGroup(deadFn)
        bodyD.Block()
        let entryD = bodyD.Entry()
        let retD = entryD.Allocate(b.GetRefTy(i64), i64)
        retD.ReturnSlot()
        let cD = entryD.Constant(i64, 777u64)
        entryD.Store(cD, retD)
        entryD.Exit()
    }

    if (includeUnrelatedC) {
        let funcC = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), i64), "cgu_func_c",
            srcCodeIdentifier: "cgu_func_c", packageName: pkgName)
        let bodyC = CGGroup(funcC)
        bodyC.Block()
        let entryC = bodyC.Entry()
        let retC = entryC.Allocate(b.GetRefTy(i64), i64)
        retC.ReturnSlot()
        let cC = entryC.Constant(i64, 303u64)
        entryC.Store(cC, retC)
        entryC.Exit()
    }

    return FrozenPackage(pkg)
}

// One `micro_fn_<i>` per index, each returning its own constant; `edited` returns `editedVal` instead.
private func BuildManyFuncPackage(pkgName: String, count: Int64, edited!: Int64 = -1, editedVal!: UInt64 = 0): ChirArenaPackage {
    let b = CGFixture(pkgName)
    let pkg = b.pkg
    let i64 = b.GetInt64Ty()
    let initFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()),
        "_CGP_micro_init", srcCodeIdentifier: "pkg_init", packageName: pkgName)
    initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
    pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
    for (i in 0..count) {
        let name = "micro_fn_${i}"
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), i64), name, srcCodeIdentifier: name, packageName: pkgName)
        let body = CGGroup(fn)
        body.Block()
        let entry = body.Entry()
        let ret = entry.Allocate(b.GetRefTy(i64), i64)
        ret.ReturnSlot()
        let value = if (i == edited) { editedVal } else { 1000u64 + UInt64(i) }
        entry.Store(entry.Constant(i64, value), ret)
        entry.Exit()
    }
    return FrozenPackage(pkg)
}

private func RunIncrementalCGUBuild(
    pkg: ChirArenaPackage,
    cacheDir: String,
    outDir: String,
    enableIncrement: Bool,
    optLevel!: OptimizationLevel = OptimizationLevel.O0,
    splitNum!: UInt64 = 2u64,
    shared!: Bool = false,
    microCGU!: Bool = false
): (CGUObjectCacheStats, ArrayList<String>, GlobalOptions) {
    ResetLastCGUObjectCacheStats()
    let opts = CGUIncrementalStreamOptions(cacheDir, outDir, optLevel: optLevel, splitNum: splitNum)
    if (shared) {
        opts.enIncrementalCompilation = false
        opts.objCacheDir = cacheDir
    }
    if (microCGU) {
        opts.aggressiveParallelCompile = MaybeUInt64(INCREMENTAL_MICRO_CGU_LIMIT)
        opts.adaptiveIncrementalAPC = true
    }
    let diag = DiagnosticEngine()
    let cgPkgCtx = TestCodeGenContext(pkg, opts, enableIncrement, diag)
    try {
        let splitter = CHIRSplitter(cgPkgCtx)
        let subPackages = splitter.SplitCHIRPackage()
        for (sub in subPackages) {
            sub.mainModule = false
            let ctx = LLVMContextHandle.Create()
            cgPkgCtx.AddCGModule(CGModule(sub, cgPkgCtx, llvmContext: ctx))
        }
        GenSubCHIRPackages(cgPkgCtx)
        @Assert(cgPkgCtx.ReleaseLLVMModules().isEmpty())
    } finally {
        cgPkgCtx.Clear()
    }
    @Assert(opts.publishedPaths.size, Int64(splitNum))
    for (ok in opts.publishedOk) { @Assert(ok) }
    let stats = GetLastCGUObjectCacheStats().getOrThrow()
    return (stats, opts.publishedPaths, opts)
}

private func ReadFuncCGUIndex(opts: GlobalOptions, pkgName: String, funcName: String): Int64 {
    let cgCachePath = opts.GenerateCachedPathNameForCodeGen(pkgName, ".cgCache")
    let splitCache = SplitCacheFile.Read(cgCachePath).getOrThrow()
    // section 5 is funcsCache in CHIRSplitter.CacheSections().
    return splitCache.sections[5][funcName]
}

private func RunLLVMNm(objPath: String): String {
    let sdkNm = (getVariable("CANGJIE_HOME") ?? "") + "/third_party/llvm/bin/llvm-nm"
    let tool = if (exists(sdkNm)) { sdkNm } else { "llvm-nm" }
    let (rc, output, error) = executeWithOutput(tool, ["-a", objPath])
    if (rc != 0) { throw Exception("llvm-nm failed: " + String.fromUtf8(error)) }
    return String.fromUtf8(output)
}

@When[os == "Linux"]
@Test
public class CGUObjectIncrementalTest {
    @TestCase
    public func sharedObjectsSurviveBodyEditsAndOptimizationChanges(): Unit {
        let root = Directory.createTemp(".").toString()
        let cache = root + "/new/cache"
        let build = { value: UInt64, level: OptimizationLevel =>
            let pkg = BuildSplitTestPackage("shared", valB: value)
            RunIncrementalCGUBuild(pkg, cache, root, false, optLevel: level, shared: true)
        }
        try {
            let (cold, paths, _) = build(20u64, OptimizationLevel.O0)
            @Assert(cold.misses, 2)
            let bytes = File.readFrom(paths[0])
            let _ = removeIfExists(paths[0])
            let (warm, _, _) = build(20u64, OptimizationLevel.O0)
            @Expect(warm.hits, 2)
            @Expect(File.readFrom(paths[0]) == bytes)
            let (edit, _, _) = build(99u64, OptimizationLevel.O0)
            @Expect(edit.hits, 1)
            @Expect(edit.misses, 1)
            let (optimized, _, _) = build(20u64, OptimizationLevel.O2)
            @Expect(optimized.misses, 2)
            let (revert, _, _) = build(20u64, OptimizationLevel.O0)
            @Expect(revert.hits, 2)
            // No manifest or staging files in the shared directory.
            @Expect(Directory.readFrom(cache).size, 5)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func sharedHashIncludesCompilerAndTargetButIgnoresSplitIndex(): Unit {
        let ctx = LLVMContextHandle.Create()
        let mod = LLVMModuleHandle.Create("shared_hash", ctx)
        try {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, "x86_64-unknown-linux-gnu"))
            let cfg = InProcessBackendConfig(opts, "")
            let key = { identity: String, index: Int64 =>
                ComputeCGUContentHash(mod, opts, Some(cfg), "demo", index, 2,
                    compilerIdentity: identity).getOrThrow()
            }
            let original = key("build-a", 0)
            @Expect(original == key("build-a", 1))
            @Expect(original != key("build-b", 0))
            cfg.triple = "aarch64-unknown-linux-gnu"
            @Expect(original != key("build-a", 0))
        } finally {
            mod.close()
            ctx.close()
        }
    }

    @TestCase
    public func firstBuildCompilesAllCGUsAndBodyEditReusesUnchangedCGUVerbatim(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let out1 = root + "/out1"
        let out2 = root + "/out2"
        Directory.create(cacheDir)
        Directory.create(out1)
        Directory.create(out2)
        try {
            let pkgName = "cgu_incr_body"
            // Build 1: cold cache compiles all 2 CGUs and populates the content-hashed .cgu.o cache.
            let pkg1 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64)
            let (stats1, paths1, opts1) = RunIncrementalCGUBuild(pkg1, cacheDir, out1, false)
            @Assert(stats1.total, 2)
            @Expect(stats1.hits, 0)
            @Expect(stats1.misses, 2)

            let cguA = ReadFuncCGUIndex(opts1, pkgName, "cgu_func_a")
            let cguB = ReadFuncCGUIndex(opts1, pkgName, "cgu_func_b")
            @Assert(cguA != cguB)

            let manifest1 = CGUObjectManifest.Read(CGUObjectManifestPath(opts1, pkgName)).getOrThrow()
            @Assert(manifest1.splitNum, 2)
            let hashA1 = manifest1.Get(cguA).getOrThrow()
            let hashB1 = manifest1.Get(cguB).getOrThrow()
            let cachePathA = CGUObjectCachePath(opts1, pkgName, cguA, hashA1)
            let cachePathB1 = CGUObjectCachePath(opts1, pkgName, cguB, hashB1)
            @Assert(exists(cachePathA))
            @Assert(exists(cachePathB1))

            let bytesA1 = File.readFrom(paths1[cguA])
            let bytesB1 = File.readFrom(paths1[cguB])
            @Assert(bytesA1[0..4] == [0x7fu8, 0x45u8, 0x4cu8, 0x46u8])
            @Assert(bytesB1[0..4] == [0x7fu8, 0x45u8, 0x4cu8, 0x46u8])
            let mtimeA1 = FileInfo(cachePathA).lastModificationTime

            // Build 2: edit ONLY cgu_func_b's body (20 -> 99). cguA must be reused verbatim (0 backend compiles).
            let pkg2 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 99u64)
            let (stats2, paths2, opts2) = RunIncrementalCGUBuild(pkg2, cacheDir, out2, true)
            @Assert(stats2.total, 2)
            @Expect(stats2.hits, 1)
            @Expect(stats2.misses, 1)
            @Expect(stats2.reusedIndices, [cguA])
            @Expect(stats2.compiledIndices, [cguB])

            // Unchanged CGU object is byte-for-byte identical and its cached .cgu.o mtime is untouched.
            @Expect(File.readFrom(paths2[cguA]) == bytesA1, true)
            @Expect(FileInfo(cachePathA).lastModificationTime == mtimeA1, true)
            // Dirty CGU object changed and its superseded old cached .cgu.o was cleaned up.
            @Expect(File.readFrom(paths2[cguB]) != bytesB1, true)
            let manifest2 = CGUObjectManifest.Read(CGUObjectManifestPath(opts2, pkgName)).getOrThrow()
            let hashB2 = manifest2.Get(cguB).getOrThrow()
            @Expect(hashB2 != hashB1, true)
            @Expect(exists(cachePathB1), false)
            @Expect(exists(CGUObjectCachePath(opts2, pkgName, cguB, hashB2)), true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func microCGUCountScalesWithBodiesAndIsCapped(): Unit {
        let opts = GlobalOptions()
        opts.aggressiveParallelCompile = MaybeUInt64(INCREMENTAL_MICRO_CGU_LIMIT)
        for ((bodies, expected) in [(0, 1), (1, 1), (16, 1), (17, 2), (100, 7), (384, 24), (385, 24), (4000, 24)]) {
            @Expect(CHIRSplitter.ComputeIncrementalMicroCGUNum(opts, bodies), expected)
        }
    }

    @TestCase
    public func singleFunctionEditAtO2RecompilesOnlyItsMicroCGU(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        for (dir in ["/cache", "/out1", "/out2", "/clean", "/cleanCache"]) { Directory.create(root + dir) }
        try {
            let pkgName = "cgu_micro_edit"
            let (stats1, paths1, opts1) = RunIncrementalCGUBuild(BuildManyFuncPackage(pkgName, 40), cacheDir, root + "/out1",
                false, optLevel: OptimizationLevel.O2, splitNum: 3u64, microCGU: true)
            @Assert(stats1.total, 3)
            @Expect(stats1.misses, 3)
            let editedCGU = ReadFuncCGUIndex(opts1, pkgName, "micro_fn_7")
            let bytes1 = Array<Array<Byte>>(3, { i => File.readFrom(paths1[i]) })

            let (stats2, paths2, opts2) = RunIncrementalCGUBuild(BuildManyFuncPackage(pkgName, 40, edited: 7, editedVal: 424242u64),
                cacheDir, root + "/out2", true, optLevel: OptimizationLevel.O2, splitNum: 3u64, microCGU: true)
            @Assert(stats2.total, 3)
            @Expect(stats2.hits, 2)
            @Expect(stats2.misses, 1)
            @Expect(stats2.compiledIndices, [editedCGU])
            for (i in 0..40) {
                @Expect(ReadFuncCGUIndex(opts2, pkgName, "micro_fn_${i}"), ReadFuncCGUIndex(opts1, pkgName, "micro_fn_${i}"))
            }

            // The incremental objects must equal those of a build that never saw the old body.
            let (_, cleanPaths, _) = RunIncrementalCGUBuild(BuildManyFuncPackage(pkgName, 40, edited: 7, editedVal: 424242u64),
                root + "/cleanCache", root + "/clean", false, optLevel: OptimizationLevel.O2, splitNum: 3u64, microCGU: true)
            for (i in 0..3) {
                @Expect(File.readFrom(paths2[i]) == File.readFrom(cleanPaths[i]), true)
                @Expect(File.readFrom(paths2[i]) == bytes1[i], i != editedCGU)
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func signatureChangeInCalleeInvalidatesCallerCGUFailClosed(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let out1 = root + "/out1"
        let out2 = root + "/out2"
        Directory.create(cacheDir)
        Directory.create(out1)
        Directory.create(out2)
        try {
            let pkgName = "cgu_incr_sig"
            // Pin caller (cgu_func_a -> CGU 0), callee (cgu_func_b -> CGU 1), and unrelated (cgu_func_c -> CGU 2)
            // in separate CGUs via SplitCacheFile so cross-CGU call invalidation is directly exercised.
            let seedOpts = GlobalOptions()
            seedOpts.compilationCachedPath = cacheDir
            let sections = Array<HashMap<String, Int64>>(8, { _ => HashMap<String, Int64>() })
            sections[5]["cgu_func_a"] = 0
            sections[5]["cgu_func_b"] = 1
            sections[5]["cgu_func_c"] = 2
            let cgCachePath = seedOpts.GenerateCachedPathNameForCodeGen(pkgName, ".cgCache")
            File.writeTo(cgCachePath, SplitCacheFile(3, Some(3u64), sections: sections).Encode())

            let pkg1 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64,
                includeUnrelatedC: true, aCallsB: true, bTakesArg: false)
            let (stats1, paths1, opts1) = RunIncrementalCGUBuild(pkg1, cacheDir, out1, true, splitNum: 3u64)
            @Expect(stats1.hits, 0)
            @Expect(stats1.misses, 3)
            @Assert(ReadFuncCGUIndex(opts1, pkgName, "cgu_func_a"), 0)
            @Assert(ReadFuncCGUIndex(opts1, pkgName, "cgu_func_b"), 1)
            @Assert(ReadFuncCGUIndex(opts1, pkgName, "cgu_func_c"), 2)
            let bytesC1 = File.readFrom(paths1[2])

            // Change cgu_func_b's signature from () -> Int64 to (Int64) -> Int64.
            // Both callee CGU 1 and caller CGU 0 MUST invalidate (fail-closed),
            // while unrelated CGU 2 MUST still be reused verbatim.
            let pkg2 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64,
                includeUnrelatedC: true, aCallsB: true, bTakesArg: true)
            let (stats2, paths2, _) = RunIncrementalCGUBuild(pkg2, cacheDir, out2, true, splitNum: 3u64)
            @Expect(stats2.hits, 1)
            @Expect(stats2.misses, 2)
            @Expect(stats2.reusedIndices, [2])
            @Expect(stats2.compiledIndices, [0, 1])
            @Expect(File.readFrom(paths2[2]) == bytesC1, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func importedInlineBodyChangeInvalidatesImporterCGUOnly(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let out1 = root + "/out1"
        let out2 = root + "/out2"
        Directory.create(cacheDir)
        Directory.create(out1)
        Directory.create(out2)
        try {
            let pkgName = "cgu_incr_inline"
            let pkg1 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64, inlineVal: Some(42u64))
            let (stats1, _, opts1) = RunIncrementalCGUBuild(pkg1, cacheDir, out1, false)
            @Expect(stats1.hits, 0)
            @Expect(stats1.misses, 2)
            let cguA = ReadFuncCGUIndex(opts1, pkgName, "cgu_func_a")
            let cguB = ReadFuncCGUIndex(opts1, pkgName, "cgu_func_b")
            @Assert(cguA != cguB)

            // Edit ONLY the imported inline helper body (42 -> 123).
            // cguA imports cgu_inline_helper so it MUST invalidate; cguB does not so it MUST be reused.
            let pkg2 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64, inlineVal: Some(123u64))
            let (stats2, _, _) = RunIncrementalCGUBuild(pkg2, cacheDir, out2, true)
            @Expect(stats2.hits, 1)
            @Expect(stats2.misses, 1)
            @Expect(stats2.reusedIndices, [cguB])
            @Expect(stats2.compiledIndices, [cguA])
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func deletedFunctionRemovedCleanlyWithoutUselessIRSurgery(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let out1 = root + "/out1"
        let out2 = root + "/out2"
        Directory.create(cacheDir)
        Directory.create(out1)
        Directory.create(out2)
        try {
            let pkgName = "cgu_incr_delete"
            let pkg1 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64, includeDeadInB: true)
            let (stats1, paths1, opts1) = RunIncrementalCGUBuild(pkg1, cacheDir, out1, false)
            @Expect(stats1.hits, 0)
            @Expect(stats1.misses, 2)
            let cguDead = ReadFuncCGUIndex(opts1, pkgName, "cgu_dead_fn")
            let cguOther = 1 - cguDead
            @Assert(RunLLVMNm(paths1[cguDead]).contains("cgu_dead_fn"))

            // Delete cgu_dead_fn: its owning CGU recompiles cleanly without cgu_dead_fn or $useless$,
            // while the unrelated CGU is reused verbatim.
            let pkg2 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64, includeDeadInB: false)
            let (stats2, paths2, _) = RunIncrementalCGUBuild(pkg2, cacheDir, out2, true)
            @Expect(stats2.hits, 1)
            @Expect(stats2.misses, 1)
            @Expect(stats2.reusedIndices, [cguOther])
            @Expect(stats2.compiledIndices, [cguDead])

            let nmAfter = RunLLVMNm(paths2[cguDead])
            @Expect(nmAfter.contains("cgu_dead_fn"), false)
            @Expect(nmAfter.contains("$useless$"), false)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func backendOptLevelChangeInvalidatesAllCGUsFailClosed(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        let out1 = root + "/out1"
        let out2 = root + "/out2"
        Directory.create(cacheDir)
        Directory.create(out1)
        Directory.create(out2)
        try {
            let pkgName = "cgu_incr_flags"
            let pkg1 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64)
            let (stats1, _, _) = RunIncrementalCGUBuild(pkg1, cacheDir, out1, false, optLevel: OptimizationLevel.O0)
            @Expect(stats1.hits, 0)
            @Expect(stats1.misses, 2)

            // Identical CHIR compiled with O2 instead of O0 must invalidate all CGUs fail-closed.
            let pkg2 = BuildSplitTestPackage(pkgName, valA: 10u64, valB: 20u64)
            let (stats2, _, _) = RunIncrementalCGUBuild(pkg2, cacheDir, out2, true, optLevel: OptimizationLevel.O2)
            @Expect(stats2.hits, 0)
            @Expect(stats2.misses, 2)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func backendTargetCPUFlagsAndObfuscationInvalidateExternalCGUHash(): Unit {
        let ctx = LLVMContextHandle(unsafe { LLVMContextCreate() })
        let mod = LLVMModuleHandle.Create("cgu_hash_opts", ctx)
        try {
            let baseOpts = { =>
                let o = GlobalOptions()
                @Assert(ParseTargetTriple(o, "x86_64-unknown-linux-gnu"))
                o.host = o.target
                o.enIncrementalCompilation = true
                o
            }

            // External opt+llc path passes cfg = None: targetCPU, optArg, llcArg, and obfuscation
            // sub-options MUST still participate in ComputeCGUContentHash.
            let oDefault = baseOpts()
            let hDefault = ComputeCGUContentHash(mod, oDefault, None, "demo", 0, 2).getOrThrow()

            let oCpuA = baseOpts()
            oCpuA.targetCPU = Some("x86-64")
            let hCpuA = ComputeCGUContentHash(mod, oCpuA, None, "demo", 0, 2).getOrThrow()
            @Expect(hCpuA != hDefault, true)

            let oCpuB = baseOpts()
            oCpuB.targetCPU = Some("skylake")
            let hCpuB = ComputeCGUContentHash(mod, oCpuB, None, "demo", 0, 2).getOrThrow()
            @Expect(hCpuB != hCpuA, true)

            let oFeatA = baseOpts()
            oFeatA.targetFeatures = Some("+avx2")
            let hFeatA = ComputeCGUContentHash(mod, oFeatA, None, "demo", 0, 2).getOrThrow()
            @Expect(hFeatA != hDefault, true)

            let oFeatB = baseOpts()
            oFeatB.targetFeatures = Some("-avx2")
            let hFeatB = ComputeCGUContentHash(mod, oFeatB, None, "demo", 0, 2).getOrThrow()
            @Expect(hFeatB != hFeatA, true)

            let oOptArg = baseOpts()
            oOptArg.optArg = "-unroll-threshold=150"
            let hOptArg = ComputeCGUContentHash(mod, oOptArg, None, "demo", 0, 2).getOrThrow()
            @Expect(hOptArg != hDefault, true)

            let oLlcArg = baseOpts()
            oLlcArg.llcArg = "-tailcallopt"
            let hLlcArg = ComputeCGUContentHash(mod, oLlcArg, None, "demo", 0, 2).getOrThrow()
            @Expect(hLlcArg != hDefault, true)
            @Expect(hLlcArg != hOptArg, true)

            let oObfSeed1 = baseOpts()
            oObfSeed1.backendCacheExtraArgs.add("obfLevel=5")
            oObfSeed1.backendCacheExtraArgs.add("obfSeed=1")
            let hObfSeed1 = ComputeCGUContentHash(mod, oObfSeed1, None, "demo", 0, 2).getOrThrow()

            let oObfSeed2 = baseOpts()
            oObfSeed2.backendCacheExtraArgs.add("obfLevel=5")
            oObfSeed2.backendCacheExtraArgs.add("obfSeed=2")
            let hObfSeed2 = ComputeCGUContentHash(mod, oObfSeed2, None, "demo", 0, 2).getOrThrow()
            @Expect(hObfSeed1 != hDefault, true)
            @Expect(hObfSeed1 != hObfSeed2, true)
        } finally {
            mod.close()
            ctx.close()
        }
    }

    @TestCase
    public func pgoProfileFileContentChangeInvalidatesHashAndUnreadableFailsClosed(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        Directory.create(cacheDir)
        let profPath = root + "/default.profdata"
        let ctx = LLVMContextHandle(unsafe { LLVMContextCreate() })
        let mod = LLVMModuleHandle.Create("cgu_hash_pgo", ctx)
        try {
            let makeOpts = { path: String =>
                let o = GlobalOptions()
                @Assert(ParseTargetTriple(o, "x86_64-unknown-linux-gnu"))
                o.host = o.target
                o.enIncrementalCompilation = true
                o.compilationCachedPath = cacheDir
                o.enablePgoInstrUse = true
                o.pgoProfileFile = path
                o
            }

            // Write initial profile bytes and compute hash.
            File.writeTo(profPath, [0x50u8, 0x47u8, 0x4fu8, 0x01u8, 0x10u8])
            let opts1 = makeOpts(profPath)
            let h1 = ComputeCGUContentHash(mod, opts1, None, "demo_pgo", 0, 1).getOrThrow()

            // Modifying default.profdata in place (same path!) MUST invalidate the CGU hash.
            File.writeTo(profPath, [0x50u8, 0x47u8, 0x4fu8, 0x01u8, 0x20u8])
            let h2 = ComputeCGUContentHash(mod, opts1, None, "demo_pgo", 0, 1).getOrThrow()
            @Expect(h1 != h2, true)

            // Seed a cached manifest entry for CGU 0.
            let dummyObj = root + "/cgu0.o"
            File.writeTo(dummyObj, [0x7fu8, 0x45u8, 0x4cu8, 0x46u8, 0x01u8])
            let session1 = CGUObjectCacheSession(opts1, "demo_pgo", 1)
            session1.StoreCompiledObject(0, h2, dummyObj)
            let _ = session1.Commit(true)
            let manifestPath = CGUObjectManifestPath(opts1, "demo_pgo")
            @Expect(CGUObjectManifest.Read(manifestPath).getOrThrow().Get(0), Some(h2))

            // Unreadable / missing pgoProfileFile MUST fail closed returning None,
            // and committing an uncached compile MUST evict the stale manifest entry.
            let missingOpts = makeOpts(root + "/missing.profdata")
            @Expect(ComputeCGUContentHash(mod, missingOpts, None, "demo_pgo", 0, 1).isNone(), true)
            let session2 = CGUObjectCacheSession(missingOpts, "demo_pgo", 1)
            session2.RecordCompiledUncached(0)
            let _ = session2.Commit(true)
            @Expect(exists(manifestPath), false)
        } finally {
            mod.close()
            ctx.close()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func pgoGenerationOutputPathDoesNotNeedToExistOrAffectHashByBytes(): Unit {
        let root = Directory.createTemp(".").toString()
        let cacheDir = root + "/cache"
        Directory.create(cacheDir)
        let profrawPath = root + "/generated.profraw"
        let ctx = LLVMContextHandle(unsafe { LLVMContextCreate() })
        let mod = LLVMModuleHandle.Create("cgu_hash_pgo_gen", ctx)
        try {
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts, "x86_64-unknown-linux-gnu"))
            opts.host = opts.target
            opts.enIncrementalCompilation = true
            opts.compilationCachedPath = cacheDir
            opts.enablePgoInstrGen = true
            opts.pgoProfileFile = profrawPath

            // Generation treats the profile path as an output spelling, so a missing file is valid.
            let h1 = ComputeCGUContentHash(mod, opts, None, "demo_pgo_gen", 0, 1).getOrThrow()
            File.writeTo(profrawPath, [0x01u8, 0x02u8, 0x03u8])
            let h2 = ComputeCGUContentHash(mod, opts, None, "demo_pgo_gen", 0, 1).getOrThrow()
            @Expect(h1 == h2, true)
        } finally {
            mod.close()
            ctx.close()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
