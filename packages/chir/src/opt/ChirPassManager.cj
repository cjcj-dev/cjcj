package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.BCHIR
import std.collection.*
import cjcj::basic.DiagnosticEngine
import cjcj::incremental_compilation.{CompilationCache, IncreKind, VirtualWrapperDepMap}
import cjcj::option.{GlobalOptions, OptimizationFlag, OSType}
import cjcj::utils.{ProfileRecorder, REFLECT_PACKAGE_NAME}

public class ChirPassManager {
    private let arena: ChirArenaPackage
    private let options: GlobalOptions
    private let diag: DiagnosticEngine
    private let jobs: Int64
    private let dump: (String) -> Unit

    public init(arena: ChirArenaPackage, options: GlobalOptions, diag: DiagnosticEngine,
        jobs: Int64, dump: (String) -> Unit) {
        this.arena = arena
        this.options = options
        this.diag = diag
        this.jobs = jobs
        arena.passJobs = max(1, jobs)
        this.dump = dump
    }

    public func Canonicalize(kind: IncreKind, cache: CompilationCache, currentWrappers: VirtualWrapperDepMap,
        deletedWrappers: VirtualWrapperDepMap): Unit {
        try (recorder = ProfileRecorder("CHIR", "Canonicalization")) {
            let definitions = arena.definitions
            let vtables = ArenaVTable(arena)
            vtables.CreateDeclarationTables(definitions, jobs)
            vtables.UpdateOperatorVirFunc()
            vtables.CreateWrapperBodiesForDefs(definitions, targetIsWin: options.target.os == OSType.WINDOWS,
                incrementalKind: kind, cache: cache, currentWrappers: currentWrappers,
                deletedWrappers: deletedWrappers, jobs: jobs)
            vtables.UpdateFuncCall(jobs: jobs)
            dump("CreateVTable")

            ArenaMarkClassHasInited().RunOnPackage(arena, jobs: jobs)
            ArenaUpdateMemberVarPath().RunOnPackage(arena, jobs: jobs)
            ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: jobs)
            ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: jobs)
            ArenaSetMemRegion().RunOnPackage(arena, jobs: jobs)
            dump("SetMemoryRegion")
        }
        dump("Canonicalization")
    }

    public func Run(changedRawMangles: HashSet<String>,
        optimizeBody: (ArenaSmallOpts, Bool, Bool) -> Bool): Option<ArenaOptEffectMap> {
        let mergeBlocks = !options.disableChirMergeBlocks && !options.enableCompileDebug && !options.enableCoverage
        let optimize = options.IsCHIROptimizationLevelOverO2()
        let eliminateFunctions = optimize && !options.enableCoverage && !options.enIncrementalCompilation &&
            arena.name != REFLECT_PACKAGE_NAME
        let small = ArenaSmallOpts(arena, jobs: jobs)
        try (recorder = ProfileRecorder("CHIR", "RulesChecking")) {
            // Keep unreachable and match metadata live until diagnostics consume it.
            if (!ArenaRulesChecking(diag).RunOnPackage(arena, jobs, options: options)) {
                return None
            }
            arena.maybeUnreachable.clear()
            ArenaClearUnreachableMarkBlock(arena, jobs)
            if (mergeBlocks) { small.RunMergeBlocks() }
            ArenaNothingTypeExprElimination(arena, jobs)
            ArenaClearMatchMetadata(arena, jobs)
            let pointerBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
            small.RunRemoveUnreachableBlocks(pointerBits: pointerBits)
            if (mergeBlocks) { small.RunMergeBlocks() }
            if (eliminateFunctions) {
                small.RunUselessFuncElimination(options)
            }
            if (optimize) {
                small.RunDeadCodeElimination()
                arena.CompactBodies(jobs)
            }
            ArenaRunConstantPropagation(arena, jobs, opts: options)
        }
        dump("RulesChecking")
        try (recorder = ProfileRecorder("CHIR", "CHIR Opt")) {
            if (!optimizeBody(small, mergeBlocks, eliminateFunctions)) { return None }
        }
        dump("Optimization")
        let closure = ConvertClosures()
        for (name in closure.changedRawMangles) { changedRawMangles.add(name) }
        dump("ClosureConversion")
        if (options.IsOptimizationExisted(OptimizationFlag.SROA_OPT)) {
            try (recorder = ProfileRecorder("CHIR", "ScalarReplacement")) {
                ArenaScalarReplacement.RunOnPackage(arena, jobs: jobs)
            }
        }
        if (!Finish(closure, optimize)) { return None }
        return Some(small.GetEffectMap())
    }

    private func ConvertClosures(): ArenaClosureConversionResult {
        let recorder = ProfileRecorder("CHIR", "ClosureConversion")
        try {
            return ArenaClosureConversion.RunOnPackage(arena, opts: options)
        } finally {
            recorder.close()
        }
    }

    private func Finish(closure: ArenaClosureConversionResult, optimize: Bool): Bool {
        if (options.IsConstEvalEnabled() && !options.enIncrementalCompilation && options.commonPartCjos.isEmpty()) {
            try (recorder = ProfileRecorder("CHIR", "ConstEval")) {
                // Lowering records the first-run order independently of the runtime init guard.
                ArenaConstEval(diag, opts: options, is32BitPointer: options.target.Is32BitPointer())
                    .RunOnPackage(arena, ArrayList<BCHIR>(), initFuncs: Some(arena.initFuncsForConstVar.toArray()),
                        skipWhenEmpty: true, jobs: jobs)
            }
        }
        ArenaReplaceSrcCodeImportedVal().Run(arena, uselessClasses: closure.uselessClasses.toArray(),
            uselessLambda: closure.uselessLambdas.toArray(), jobs: jobs,
            keepForCodegen: optimize && !options.enIncrementalCompilation && !options.enableCompileDebug &&
                !options.enableCoverage && !options.IsSancovOptionEnabled() && !options.IsLTOEnabled() &&
                !options.IsObfuscationEnabled() && !options.disableBackendOpt && !options.target.IsWasm())
        if (!ArenaAnnotationChecker(arena, diag).Run(jobs: jobs)) { return false }
        if (options.IsSancovOptionEnabled()) {
            try (recorder = ProfileRecorder("CHIR", "Sanitizer Coverage")) {
                if (!ArenaSanitizerCoverage(options).RunOnPackage(arena, diag)) { return false }
                dump("Sanitizer_Coverage")
            }
        }
        ArenaEraseDebugExpr().RunOnPackage(arena, jobs: jobs)
        dump("EraseUselessDebugExpr")
        if (options.freestanding) {
            ChirPassManager.PruneFreestandingPackageInits(arena)
        } else {
            ArenaCFFIFuncWrapper().RunOnPackage(arena, jobs: jobs)
        }
        if (optimize) { arena.CompactBodies(jobs) }
        dump("CFFIFuncWrapper")
        return true
    }

    public static func PruneFreestandingPackageInits(pkg: ChirArenaPackage): Unit {
        let types = pkg.typeArena
        let pkgInitId = pkg.initFunc
        let litInitId = pkg.literalInit
        let impInitId = pkg.importsInitFunc
        let litImpInitId = pkg.literalImportsInitFunc
        types.SetPackageInitFuncIds(ARENA_INVALID_ID, ARENA_INVALID_ID)
        pkg.importsInitFunc = ARENA_INVALID_ID
        pkg.literalImportsInitFunc = ARENA_INVALID_ID
        pkg.dependentInitPackages.clear()
        for (id in 0..types.FunctionCount()) {
            var row = types.ReadFunction(id)
            let isPkgInit = id == pkgInitId || id == litInitId || id == impInitId || id == litImpInitId
            let isGvInit = row.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
            let isCompilerInitializer = (row.attrBits & ArenaAttr(Attribute.COMPILER_ADD)) != 0 &&
                (row.attrBits & ArenaAttr(Attribute.INITIALIZER)) != 0
            let hasGenericOwner = if (row.owner != ARENA_INVALID_ID) {
                let def = types.ReadDefinition(row.owner)
                ((def.attrBits & ArenaAttr(Attribute.GENERIC)) != 0 || def.genericParams.len > 0) &&
                    (def.attrBits & ArenaAttr(Attribute.GENERIC_INSTANTIATED)) == 0
            } else {
                false
            }
            let isGenericTemplate = ((row.attrBits & ArenaAttr(Attribute.GENERIC)) != 0 ||
                row.genericParams.len > 0 || hasGenericOwner) &&
                (row.attrBits & ArenaAttr(Attribute.GENERIC_INSTANTIATED)) == 0
            if (isPkgInit || isGvInit || isCompilerInitializer || isGenericTemplate) {
                pkg.DetachBody(id)
                if (row.defined) {
                    row.defined = false
                    types.SetFunction(id, row)
                }
            }
        }
    }
}
