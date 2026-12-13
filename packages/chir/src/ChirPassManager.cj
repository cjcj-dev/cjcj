package cjcj::chir

import std.collection.*
import cjcj::basic.DiagnosticEngine
import cjcj::incremental_compilation.{CompilationCache, IncreKind, VirtualWrapperDepMap}
import cjcj::option.{GlobalOptions, OSType}
import cjcj::utils.{ProfileRecorder, REFLECT_PACKAGE_NAME}

extend ChirArenaPackage {
    public func PassManager(cold: Package, options: GlobalOptions, diag: DiagnosticEngine, jobs: Int64,
        dump: (String) -> Unit): ChirPassManager {
        ChirPassManager(this, cold, options, diag, jobs, dump)
    }
}

// A plugin may replace both the arena and its declarations. Bind a manager
// to that pair only after replay, and expose the raw emission boundary.
public class ChirPassManager {
    private let arena: ChirArenaPackage
    private let cold: Package
    private let options: GlobalOptions
    private let diag: DiagnosticEngine
    private let jobs: Int64
    private let dump: (String) -> Unit

    init(arena: ChirArenaPackage, cold: Package, options: GlobalOptions, diag: DiagnosticEngine,
        jobs: Int64, dump: (String) -> Unit) {
        this.arena = arena
        this.cold = cold
        this.options = options
        this.diag = diag
        this.jobs = jobs
        this.dump = dump
    }

    public func Canonicalize(kind: IncreKind, cache: CompilationCache, currentWrappers: VirtualWrapperDepMap,
        deletedWrappers: VirtualWrapperDepMap): Unit {
        try (recorder = ProfileRecorder("CHIR", "Canonicalization")) {
            let definitions = cold.GetAllCustomTypeDef()
            let vtables = ArenaVTable(arena)
            vtables.CreateDeclarationTables(definitions, UInt64(jobs))
            vtables.UpdateOperatorVirFunc(cold)
            vtables.CreateWrapperBodies(definitions, targetIsWin: options.target.os == OSType.WINDOWS,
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
            cold.GetName() != REFLECT_PACKAGE_NAME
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
            if (eliminateFunctions) { small.RunUselessFuncElimination(compileExecutable: options.CompileExecutable()) }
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
        ArenaCFFIFuncWrapper().RunOnPackage(arena, jobs: jobs)
        if (optimize) { arena.CompactBodies(jobs) }
        dump("CFFIFuncWrapper")
        return true
    }
}
