package cjcj::frontend

import std.collection.*
import cjcj::chir.translate.ArenaAST2CHIR
import cjcj::chir.{ArenaPhase5BWirePackage, FuncId, ToCHIRPhaseIndex, ChirArenaPrinter,
    ChirArenaWirePackage, ARENA_INVALID_ID, AttributeIndex, DefId, FuncKindIndex}
import cjcj::chir.opt.{ArenaClosureConversion, ArenaDevirtualization, ArenaFunctionInline, ArenaInlinePolicy,
    ArenaLocalOptRunner, ArenaOptEffectMap, ArenaPruneUnusedStdInits, ArenaRangePropagation, ArenaSmallOpts,
    ArenaTailRecursion,
    ChirPassManager, RebindArenaPipelineMetadata}
import cjcj::chir.ser.ChirArenaSerializer
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.ChirArenaPackage
import cjcj::chir.FuncKind as ChirFuncKind
import cjcj::chir.LocalLoweringTargetChecker
import cjcj::chir.LocalLoweringUnsupportedException
import cjcj::chir.LocalLoweringReport
import cjcj::chir.ToCHIRPhase
import cjcj::ast.Package as RealASTPackage
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::incremental_compilation.{OptEffectStrMap, VirtualWrapperDepMap}
import cjcj::meta_transformation.TryRunCHIRMetaTransforms
import cjcj::option.OptimizationFlag
import cjcj::option.CandidateEmitCHIRPhase
import cjcj::option.OutputMode
import cjcj::option.TempFileInfo
import cjcj::option.{TempFileKind, TempFileManager}
import cjcj::utils.CHIR_READABLE_FILE_EXTENSION
import cjcj::utils.CHIR_SERIALIZATION_FILE_EXTENSION
import cjcj::utils.FileUtil
import cjcj::utils.ProfileRecorder
import cjcj::utils.ReleasePhaseFreeHeap

private func ArenaDeclAttr(low: UInt64, high: UInt64, attr: ChirAttribute): Bool {
    let index = AttributeIndex(attr)
    let word = if (index < 64) { low } else { high }
    return (word & (1u64 << UInt64(index % 64))) != 0
}

// C++: CHIR/CHIR.cpp:94-102.
private func IsDesugaredNoneStaticConstructor(arena: ChirArenaPackage, id: FuncId): Bool {
    let row = arena.typeArena.ReadFunction(id)
    return ArenaDeclAttr(row.attrBits, row.attrHigh, ChirAttribute.COMPILER_ADD) &&
        !ArenaDeclAttr(row.attrBits, row.attrHigh, ChirAttribute.STATIC) &&
        (row.kind == UInt8(FuncKindIndex(ChirFuncKind.CLASS_CONSTRUCTOR)) ||
        row.kind == UInt8(FuncKindIndex(ChirFuncKind.STRUCT_CONSTRUCTOR))) && arena.HasBody(id)
}

// C++: CHIR/CHIR.cpp:104-111.
private func GetNoneStaticMemberVars(arena: ChirArenaPackage, owner: DefId): HashSet<String> {
    let vars = HashSet<String>()
    if (owner == ARENA_INVALID_ID) { return vars }
    let types = arena.typeArena
    let members = types.ReadDefinition(owner).members
    for (i in 0..members.len) {
        let member = types.ReadMember(types.DeclarationIdAt(members, i))
        if (member.linkageName != ARENA_INVALID_ID &&
            !ArenaDeclAttr(member.attrBits, member.attrHigh, ChirAttribute.STATIC)) {
            vars.add(types.ReadString(member.linkageName))
        }
    }
    return vars
}

private func GetRawMangledName(arena: ChirArenaPackage, id: FuncId): String {
    let types = arena.typeArena
    let name = types.ReadFunction(id).linkageName
    return if (name == ARENA_INVALID_ID) { "" } else { types.ReadString(name) }
}

private func AddEffects(result: OptEffectStrMap, source: String, names: HashSet<String>): Unit {
    if (source.isEmpty() || names.isEmpty()) { return }
    if (!result.contains(source)) { result[source] = HashSet<String>() }
    result[source].add(all: names)
}

// C++: CHIR/CHIR.cpp:168-186.
private func DropOutIllegalString(newMap: OptEffectStrMap): Unit {
    let sources = ArrayList<String>()
    for ((source, _) in newMap) {
        sources.add(source)
    }
    for (source in sources) {
        let affected = newMap.get(source) ?? continue
        let affectedNames = ArrayList<String>()
        for (name in affected) {
            affectedNames.add(name)
        }
        for (name in affectedNames) {
            if (name.isEmpty() || name == source) {
                affected.remove(name)
            }
        }
        if (source.isEmpty() || affected.isEmpty()) {
            newMap.remove(source)
        }
    }
}

// C++: CHIR/CHIR.cpp:130-166, 188-200.
func UpdateEffectMapToString(arena: ChirArenaPackage, effects: ArenaOptEffectMap, result: OptEffectStrMap): Unit {
    try (recorder = ProfileRecorder("CHIR", "UpdateEffectMapToString")) {
        for (id in 0..arena.FunctionCount()) {
            let affected = effects.AffectedBy(id)
            if (affected.isEmpty()) { continue }
            let source = GetRawMangledName(arena, id)
            let constructor = IsDesugaredNoneStaticConstructor(arena, id)
            let names = HashSet<String>()
            for (target in affected) {
                if (IsDesugaredNoneStaticConstructor(arena, target)) {
                    let members = GetNoneStaticMemberVars(arena, arena.typeArena.ReadFunction(target).owner)
                    // Constructor-to-constructor edges also patch the original source key.
                    if (constructor) { AddEffects(result, source, members) }
                    names.add(all: members)
                } else {
                    let name = GetRawMangledName(arena, target)
                    if (!name.isEmpty()) { names.add(name) }
                }
            }
            if (constructor) {
                for (member in GetNoneStaticMemberVars(arena, arena.typeArena.ReadFunction(id).owner)) {
                    AddEffects(result, member, names)
                }
            } else {
                AddEffects(result, source, names)
            }
        }
        DropOutIllegalString(result)
    }
}

public func BuildArenaCHIRForASTPackage(instance: CompilerInstance, pkg: RealASTPackage): Option<ChirArenaPackage> {
    let convertor = ToCHIR(instance, pkg)
    let result = convertor.RunArenaPipeline()
    if (result.isSome()) {
        instance.chirInfo.optEffectMap.clear()
        for ((source, affected) in convertor.GetOptEffectMap()) {
            instance.chirInfo.optEffectMap[source] = affected
        }
        instance.chirInfo.curVirtFuncWrapDep.clear()
        for ((rawMangledName, wrapper) in convertor.GetCurVirtualFuncWrapperDepForIncr()) {
            instance.chirInfo.curVirtFuncWrapDep[rawMangledName] = wrapper
        }
        instance.chirInfo.delVirtFuncWrapForIncr.clear()
        for ((rawMangledName, wrapper) in convertor.GetDeleteVirtualFuncWrapperForIncr()) {
            instance.chirInfo.delVirtFuncWrapForIncr[rawMangledName] = wrapper
        }
        instance.chirInfo.ccOutFuncsRawMangle.clear()
        for (rawMangledName in convertor.GetCCOutFuncsRawMangle()) {
            instance.chirInfo.ccOutFuncsRawMangle.add(rawMangledName)
        }
    }
    return result
}

// C++: CHIR/CHIR.cpp:1037-1054.
private func EmitCHIR(outputPath: String, pkg: ChirArenaWirePackage, dump: Bool): Unit {
    let path = if (FileUtil.IsDir(outputPath)) {
        FileUtil.JoinPath(outputPath, pkg.name + CHIR_SERIALIZATION_FILE_EXTENSION)
    } else {
        outputPath
    }
    ChirArenaSerializer.Serialize(pkg, path)
    if (dump) {
        let dumpFileName = FileUtil.GetFileNameWithoutExtension(path) +
            "_Emit_Debug" + CHIR_READABLE_FILE_EXTENSION
        WriteArenaCHIRDump(dumpFileName, pkg)
    }
}

private func WriteArenaCHIRDump(path: String, pkg: ChirArenaWirePackage): Unit {
    if (!FileUtil.WriteToFile(path, ChirArenaPrinter.PrintPackage(pkg) + "\n")) {
        throw IllegalStateException("failed to write CHIR dump: " + path)
    }
}

class ToCHIR {
    private static var clearDumpDir: Bool = false

    private let instance: CompilerInstance
    private var pkg: Option<RealASTPackage>
    private let outputPath: String
    private let strEffectMap: OptEffectStrMap = OptEffectStrMap()
    private let curVirtFuncWrapDep: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let delVirtFuncWrapForIncr: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let ccOutFuncsRawMangle: HashSet<String> = HashSet<String>()
    private var debugFileIndex: UInt64 = 0u64

    public init(instance: CompilerInstance, pkg: RealASTPackage) {
        this.instance = instance
        this.pkg = Some(pkg)
        this.outputPath = instance.invocation.globalOptions.output
    }

    public func RunArenaPipeline(): Option<ChirArenaPackage> {
        let options = instance.invocation.globalOptions
        let jobs = if (options.chirDebugOptimizer) { 1i64 } else { Int64(options.GetJobs()) }
        let arena = LowerPackage(options, jobs) ?? return None
        ClearASTResources()
        return RunLoweredArenaPipeline(arena, jobs)
    }

    func RunLoweredArenaPipeline(lowered: ChirArenaPackage, jobs: Int64): Option<ChirArenaPackage> {
        let options = instance.invocation.globalOptions
        let diag = instance.diag.AsBasicDiagnosticEngine()
        DumpCHIRToFile(lowered, "AST_CHIR")
        if (options.outputMode == OutputMode.CHIR) {
            EmitCHIR(outputPath, ArenaPhase5BWirePackage(lowered), options.NeedDumpCHIR())
            return Some(lowered)
        }
        let arena = if (!options.pluginPaths.isEmpty()) {
            let result = PerformPlugin(lowered) ?? return None
            DumpCHIRToFile(result, "PLUGIN")
            result
        } else { lowered }

        let dump = { stage: String => DumpCHIRToFile(arena, stage) }
        let passes = ChirPassManager(arena, options, diag, jobs, dump)
        passes.Canonicalize(instance.kind, instance.cachedInfo, curVirtFuncWrapDep, delVirtFuncWrapForIncr)
        if (options.emitCHIRPhase == CandidateEmitCHIRPhase.RAW) {
            EmitCHIR(outputPath, ArenaPhase5BWirePackage(arena), options.NeedDumpCHIR())
            return Some(arena)
        }

        let effects = passes.Run(ccOutFuncsRawMangle, { small, mergeBlocks, eliminateFunctions =>
            RunArenaOptimization(arena, small, options, diag, jobs, mergeBlocks, eliminateFunctions, dump)
        }) ?? return None
        let _ = ArenaPruneUnusedStdInits.RunOnPackage(arena)
        if (options.NeedDumpCHIRToScreen() || options.emitCHIRPhase == CandidateEmitCHIRPhase.OPT || options.saveTemps) {
            let wire = ArenaPhase5BWirePackage(arena, phase: Some(ToCHIRPhaseIndex(ToCHIRPhase.OPT)))
            if (options.NeedDumpCHIRToScreen()) { println(ChirArenaPrinter.PrintPackage(wire)) }
            if (options.emitCHIRPhase == CandidateEmitCHIRPhase.OPT) {
                EmitCHIR(outputPath, wire, options.NeedDumpCHIR())
            } else if (options.saveTemps) {
                let temp = TempFileManager.Instance().CreateNewFileInfo(
                    TempFileInfo(fileName: wire.name), TempFileKind.O_CHIR)
                ChirArenaSerializer.Serialize(wire, temp.filePath)
            }
        }
        if (options.enIncrementalCompilation) {
            UpdateEffectMapToString(arena, effects, strEffectMap)
        }
        let debug = options.enableCompileDebug || options.enableCoverage
        arena.ReleaseWireMetadataForCodeGen(keepFuncLocations: options.displayLineInfo, keepLocations: debug,
            keepDebugOriginals: debug, keepReflection: !options.disableReflection,
            keepWarnings: !options.SupportsLocalModeLowering())
        arena.FreezeCodeGenBodies()
        ReleasePhaseFreeHeap(phase: "post-chir-sync")
        return Some(arena)
    }

    private func LowerPackage(options: GlobalOptions, jobs: Int64): Option<ChirArenaPackage> {
        let recorder = ProfileRecorder("CHIR", "AST to CHIR Translation")
        try {
            let source = pkg.getOrThrow()
            let translator = ArenaAST2CHIR(instance.GetSourceManager(), localSlots: true,
                monoTypeManager: instance.faithfulSemaInstance.map({ sema => sema.typeManager }),
                importedPkgs: instance.importManager.getOrThrow().GetAllImportedPackages(),
                directImportedPkgs: instance.importManager.getOrThrow().GetCurImportedPackages(source.fullPackageName),
                overrideSrcFuncResolver: Some({ funcDecl =>
                    match (instance.faithfulSemaInstance) {
                        case Some(sema) => sema.typeManager.GetTopOverriddenFuncDecl(Some(funcDecl))
                        case None => None
                    }
                }),
                captureWire: options.outputMode == OutputMode.CHIR || options.emitCHIRPhase != CandidateEmitCHIRPhase.NA ||
                    options.saveTemps || options.NeedDumpCHIR() || !options.pluginPaths.isEmpty(),
                opts: options, kind: instance.kind, cachedInfo: instance.cachedInfo,
                chirWFC: options.chirWFC, chirOptOverO2: options.IsCHIROptimizationLevelOverO2(),
                diag: Some(instance.diag.AsBasicDiagnosticEngine()))
            let result = try {
                translator.BuildArenaPackage(source, workers: jobs)
            } catch (e: IllegalStateException) {
                if (translator.HasFailed() || instance.diag.GetErrorCount() != 0) { return None }
                throw e
            }
            if (instance.diag.GetErrorCount() != 0) { return None }
            return Some(result)
        } finally {
            recorder.close()
        }
    }

    private func PerformPlugin(arena: ChirArenaPackage): Option<ChirArenaPackage> {
        let recorder = ProfileRecorder("CHIR", "PerformPlugin")
        try {
            let updated = if (instance.metaTransformPluginBuilder.IsCppPlugin()) {
                RunMetaTransforms(arena)
            } else {
                RunExternalPlugin(ArenaPhase5BWirePackage(arena))
            }
            RebindArenaPipelineMetadata(arena, updated)
            return Some(updated)
        } catch (_: Exception) {
            instance.diag.DiagnoseRefactor(DiagKindRefactor.plugin_throws_exception, DEFAULT_POSITION)
            return None
        } finally {
            recorder.close()
        }
    }

    private func RunMetaTransforms(source: ChirArenaPackage): ChirArenaPackage {
        // Keep edits private until every transformed body passes verification.
        let arena = source.Clone()
        if (!TryRunCHIRMetaTransforms(instance.metaTransformPluginBuilder, arena)) {
            throw IllegalStateException("CHIR plugin failed")
        }
        // Package transforms may add, replace or detach bodies.
        for (id in 0..arena.FunctionCount()) {
            let body = arena.GetBody(id)
            if (let Some(live) <- body) { live.Freeze(verify: true) }
            var row = arena.typeArena.ReadFunction(id)
            if (row.defined != body.isSome()) {
                row.defined = body.isSome()
                arena.typeArena.SetFunction(id, row)
            }
        }
        if (arena.literalInit == ARENA_INVALID_ID) {
            throw IllegalStateException("missing CHIR literal initializer")
        }
        return arena
    }

    private func RunExternalPlugin(wire: ChirArenaWirePackage): ChirArenaPackage {
        let plugin = ExecutePlugin()
        try {
            if (!plugin.SerializePackage(wire) || !plugin.Execute(instance.invocation.globalOptions.pluginPaths[0])) {
                throw IllegalStateException("CHIR plugin failed")
            }
            let result = plugin.DeserializePluginResult()
            if (!plugin.FreeCachedData()) { throw IllegalStateException("failed to release CHIR plugin result") }
            let arena = result ?? throw IllegalStateException("invalid CHIR plugin result")
            if (arena.literalInit == ARENA_INVALID_ID) { throw IllegalStateException("missing CHIR literal initializer") }
            return arena
        } finally {
            plugin.close()
        }
    }

    private func DumpCHIRToFile(arena: ChirArenaPackage, suffix: String): Unit {
        if (!instance.invocation.globalOptions.NeedDumpCHIRToFile()) { return }
        let directory = if (FileUtil.IsDir(outputPath)) {
            FileUtil.JoinPath(outputPath, arena.name + "_CHIR")
        } else {
            FileUtil.GetFileBase(outputPath) + "_CHIR"
        }
        if (!ToCHIR.clearDumpDir) {
            if (FileUtil.FileExist(directory)) { FileUtil.RemoveDirectoryRecursively(directory) }
            ToCHIR.clearDumpDir = true
        }
        let path = FileUtil.JoinPath(directory, debugFileIndex.toString() + "_" + suffix + CHIR_READABLE_FILE_EXTENSION)
        debugFileIndex++
        WriteArenaCHIRDump(path, ArenaPhase5BWirePackage(arena))
    }

    // C++: CHIR/CHIR.cpp:1376-1391 ToCHIR::ClearASTResources.
    private func ClearASTResources(): Unit {
        if (instance.invocation.globalOptions.outputMode == OutputMode.CHIR) {
            return
        }
        if (instance.isCJLint) {
            return
        }
        // C++ CHIR.cpp:1381-1384 delays clearing when multiple packages share the compiler instance.
        // Selfhost supports that mode directly, so clear after the final package conversion instead.
        if (instance.srcPkgs.size > 1) {
            return
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "ClearASTResources")) {
            pkg = None
            instance.DestroyASTResources()
        }
    }

    public func GetOptEffectMap(): OptEffectStrMap {
        return strEffectMap
    }

    public func GetCurVirtualFuncWrapperDepForIncr(): VirtualWrapperDepMap {
        return curVirtFuncWrapDep
    }

    public func GetDeleteVirtualFuncWrapperForIncr(): VirtualWrapperDepMap {
        return delVirtFuncWrapForIncr
    }

    public func GetCCOutFuncsRawMangle(): HashSet<String> {
        return ccOutFuncsRawMangle
    }
}

private func RunArenaOptimization(arena: ChirArenaPackage, small: ArenaSmallOpts, options: GlobalOptions,
    diag: BasicDiagnosticEngine, jobs: Int64, mergeBlocks: Bool, eliminateFunctions: Bool, dump: (String) -> Unit): Bool {
    let optimize = options.IsCHIROptimizationLevelOverO2()
    // Incremental effect maps do not track dependencies on subtype hierarchies.
    let devirtualize = !options.enIncrementalCompilation &&
        options.IsOptimizationExisted(OptimizationFlag.DEVIRTUALIZATION)
    let inline = options.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)
    let arrayLambdaOpt = options.IsOptimizationExisted(OptimizationFlag.ARRAY_LAMBDA_OPT)
    let closedWorld = options.outputMode == OutputMode.EXECUTABLE
    small.RunUnit2Void()
    if (optimize) {
        let tailRecursion = ArenaTailRecursion.RunOnPackage(arena, jobs)
        if (tailRecursion != 0) { dump("TailRecursionToLoop") }
        small.RunArrayListOpt()
        dump("RunArrayListConstStartOpt")
        small.RunUnitUnify()
    }
    if (devirtualize && optimize) {
        let (_, hadCandidates) = ArenaDevirtualization.RunOnPackageWithCandidates(arena, instantiatedOnly: false,
            closedWorld: closedWorld, jobs: jobs)
        if (hadCandidates) { dump("PreInlineDevirtualization") }
    }
    if (inline) {
        let policy = ArenaInlinePolicy(optimizationLevel: options.optimizationLevel,
            arrayLambdaOpt: arrayLambdaOpt, dedupThrowHelpers: !options.enIncrementalCompilation)
        let inliner = ArenaFunctionInline(arena, policy: policy, jobs: jobs)
        inliner.RunOnPackage()
        small.GetEffectMap().Merge(inliner.GetEffectMap())
        dump("FunctionInline")
        if (optimize && !options.enableCompileDebug && !options.enIncrementalCompilation) {
            ArenaClosureConversion.InlineEarly(arena, options, jobs)
            dump("LambdaInline")
        }
        if (mergeBlocks) { small.RunMergeBlocks() }
        dump("MergingBlockAfterInline")
        if (eliminateFunctions) {
            small.RunUselessFuncElimination(compileExecutable: options.CompileExecutable(),
                hostTargets: options.wasmJsInterop?.TargetNames() ?? HashSet<String>())
            dump("UselessFuncElimination")
        }
    }
    if (inline && optimize) { arena.CompactBodies(jobs) }
    let loads = options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_LOAD)
    let getOrThrow = options.enableChirRGetOrThrowE || optimize
    let splitLoads = loads && getOrThrow && options.NeedDumpCHIRToFile()
    // Incremental effect maps do not track which bodies relied on a subtype relation.
    let hierarchy = !options.enIncrementalCompilation
    if (loads || getOrThrow) {
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: loads, getOrThrow: getOrThrow && !splitLoads,
            allocates: false, debugLoads: options.chirDebugOptimizer,
            typeFacts: optimize && !splitLoads, hierarchy: hierarchy)
        if (loads) { dump("RedundantLoadElimination") }
    }
    if (splitLoads) {
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: false, getOrThrow: true, allocates: false,
            typeFacts: optimize, hierarchy: hierarchy)
    }
    if (optimize) {
        small.RunBoxOpt()
        let targetPtrBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
        ArenaRangePropagation.RunOnPackage(arena, jobs, targetPtrBits: targetPtrBits, diag: Some(diag))
        if (mergeBlocks && options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_RETURNS)) {
            small.RunRedundantReturnRemoval()
        }
        small.RunRemoveUnreachableBlocks(pointerBits: targetPtrBits)
        dump("RangePropagation")
        if (diag.GetErrorCount() != 0) { return false }
        if (mergeBlocks) { small.RunMergeBlocks() }
        dump("MergingBlockAfterRangeAnalysis")
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: false, getOrThrow: false, allocates: true,
            hoistTypeInfo: true)
    }
    if (devirtualize) {
        let changed = HashSet<FuncId>()
        let (_, hadCandidates) = ArenaDevirtualization.RunOnPackageWithCandidates(arena,
            closedWorld: closedWorld, jobs: jobs, inlineFrozen: inline, inlineDirect: optimize && inline,
            optimizationLevel: options.optimizationLevel, changedBodies: changed)
        if (hadCandidates) { dump("Devirtualization") }
        // Inlining after the main cleanup leaves argument slots and jumps behind.
        if (optimize && !changed.isEmpty()) {
            let selected = { id: FuncId => changed.contains(id) }
            if (mergeBlocks) { small.RunMergeBlocks(selected: selected) }
            ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: loads, getOrThrow: getOrThrow, allocates: true,
                debugLoads: options.chirDebugOptimizer, typeFacts: true, hoistTypeInfo: true, selected: selected)
            dump("DevirtualizationCleanup")
        }
    }
    if (arrayLambdaOpt) {
        small.RunArrayLambdaOpt()
        dump("ArrayLambdaOpt")
    }
    if (options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_FUTURE)) {
        small.RunRedundantFutureOpt()
        dump("RedundantFutureOpt")
    }
    if (optimize && !options.interpFullBchir) { small.RunGetRefToArrayElem() }
    return true
}

// The Local Mode target rejection boundary of GenPackageModules: runs CodeGen and, when its emission point
// rejects a Local Mode symbol, reports every recorded rejection and returns None so the caller emits nothing.
// Other exceptions propagate unchanged.
public func GenWithLocalLoweringDiagnostics<T>(diag: DiagnosticEngine, localLoweringChecker: LocalLoweringTargetChecker,
    gen: () -> T): Option<T> {
    try {
        return Some(gen())
    } catch (e: LocalLoweringUnsupportedException) {
        DiagnoseLocalLoweringReports(diag, localLoweringChecker.GetReports(), e.message)
        return None
    }
}

func HasLocalLoweringSourcePosition(report: LocalLoweringReport): Bool {
    let begin = report.position[1].begin
    return report.position[0] && begin != DEFAULT_POSITION && !begin.IsZero()
}

// Reports every Local Mode target rejection through the registered diagnostic handler, all as CHIR so
// they share one sorted flush and one error-count category (GetErrorCount counts only the first error
// category). A report without a source position (module-level or generated code with no debug location)
// goes through DiagnoseWithoutLocation, because a CHIR diagnostic at DEFAULT_POSITION is counted but never
// printed. If the exception arrives without any recorded report, its own message is reported.
public func DiagnoseLocalLoweringReports(diag: DiagnosticEngine, reports: ArrayList<LocalLoweringReport>,
    fallback: String): Unit {
    for (report in reports) {
        if (HasLocalLoweringSourcePosition(report)) {
            diag.Diagnose(DiagCategory.CHIR, report.position[1].begin, report.Message())
        } else {
            diag.DiagnoseWithoutLocation(DiagCategory.CHIR, report.Message())
        }
    }
    if (reports.isEmpty()) {
        diag.DiagnoseWithoutLocation(DiagCategory.CHIR, fallback)
    }
    diag.EmitCategoryDiagnostics(DiagCategory.CHIR)
}

public func GetVarInitDepMap(arena: ChirArenaPackage): HashMap<String, String> {
    let dep = HashMap<String, String>()
    let types = arena.typeArena
    for (id in arena.globals) {
        let row = types.ReadGlobal(id)
        if (row.initializerKind != 2 || row.initializer == ARENA_INVALID_ID || row.linkageName == ARENA_INVALID_ID) {
            continue
        }
        let name = types.ReadString(row.linkageName)
        if (name.isEmpty()) { continue }
        let initName = types.ReadFunction(row.initializer).name
        let identifier = if (initName == ARENA_INVALID_ID) { "" } else { types.ReadString(initName) }
        dep[name] = if (identifier.isEmpty()) { "" } else { identifier[1..] }
    }
    return dep
}
