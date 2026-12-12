package cjcj::frontend

import std.collection.*
import std.sync.{Condition, Mutex}
import cjcj::chir.{
    ArenaAST2CHIR, ArenaAnnotationChecker, ArenaPhase5BWirePackage, BuildArenaPhase5BPackage, ArenaCFFIFuncWrapper, ArenaClearMatchMetadata,
    ArenaClearUnreachableMarkBlock, ArenaClosureConversion, ArenaConstEval, ArenaDevirtualization,
    ArenaEraseDebugExpr, ArenaFunctionInline, ArenaInlinePolicy, ArenaLocalOptRunner, ArenaMarkClassHasInited,
    ArenaNoHeapAllocChecker, ArenaNoSideEffectMarker, ArenaNoWriteBarrierRecChecker, ArenaNothingTypeExprElimination,
    ArenaRangePropagation, ArenaReplaceSrcCodeImportedVal, ArenaRulesChecking,
    ArenaRunConstantPropagation, ArenaSanitizerCoverage, ArenaSetMemRegion, ArenaSmallOpts, ArenaUpdateMemberVarPath,
    ArenaVTable, ArenaBoxRecursionValueType, PrepareArenaCodeGenHandles, FuncId, ToCHIRPhaseIndex,
    ChirArenaDeserializer, ChirArenaPrinter, ChirArenaSerializer, ChirArenaWirePackage, RebindArenaPipelineMetadata
}
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.CHIRBuilder as ChirBuilder
import cjcj::chir.CHIRType
import cjcj::chir.CHIRTypeCache
import cjcj::chir.ChirArenaPackage
import cjcj::chir.BCHIR
import cjcj::chir.CustomTypeDef as ChirCustomTypeDef
import cjcj::chir.FuncKind as ChirFuncKind
import cjcj::chir.Function as ChirFunction
import cjcj::chir.GlobalValue as ChirGlobalValue
import cjcj::chir.LocalLoweringTargetChecker
import cjcj::chir.LocalLoweringUnsupportedException
import cjcj::chir.LocalLoweringReport
import cjcj::chir.OptEffectCHIRMap as ChirOptEffectCHIRMap
import cjcj::chir.Package as RealCHIRPackage
import cjcj::chir.ToCHIRPhase
import cjcj::chir.Value as ChirValue
import cjcj::ast.Package as RealASTPackage
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::codegen.CHIRData as CodegenCHIRData
import cjcj::incremental_compilation.{CachedMangleMap, OptEffectStrMap, VirtualWrapperDepMap}
import cjcj::codegen.ClearPackageModules
import cjcj::codegen.GenPackageModules as CodegenGenPackageModules
import cjcj::codegen.LLVMModuleHandle as LLVMModuleHandle
import cjcj::codegen.SavePackageModule
import cjcj::meta_transformation.TryRunCHIRMetaTransforms
import cjcj::option.{OptimizationFlag, OSType}
import cjcj::option.CandidateEmitCHIRPhase
import cjcj::option.OutputMode
import cjcj::option.TempFileInfo
import cjcj::option.{TempFileKind, TempFileManager}
import cjcj::utils.CHIR_READABLE_FILE_EXTENSION
import cjcj::utils.CHIR_SERIALIZATION_FILE_EXTENSION
import cjcj::utils.CJC_ASSERT
import cjcj::utils.DEFAULT_PACKAGE_NAME
import cjcj::utils.FileUtil
import cjcj::utils.ProfileRecorder
import cjcj::utils.REFLECT_PACKAGE_NAME
import cjcj::utils.ReleasePhaseFreeHeap
import cjcj::utils.{TaskQueue, TaskResult}

// C++: CHIR/CHIR.cpp:94-102.
private func IsDesugaredNoneStaticConstructor(arena: ChirArenaPackage, value: ChirValue): Bool {
    let function = (value as ChirFunction) ?? return false
    if (!function.TestAttr(ChirAttribute.COMPILER_ADD) || function.TestAttr(ChirAttribute.STATIC)) { return false }
    let kind = function.GetFuncKind()
    if (kind != ChirFuncKind.CLASS_CONSTRUCTOR && kind != ChirFuncKind.STRUCT_CONSTRUCTOR) { return false }
    let id = arena.FindFunctionId(function) ?? return false
    return arena.HasBody(id)
}

// C++: CHIR/CHIR.cpp:104-111.
private func GetNoneStaticMemberVars(def: ChirCustomTypeDef): HashSet<String> {
    let vars = HashSet<String>()
    for (info in def.GetDirectInstanceVars()) {
        vars.add(info.rawMangledName)
    }
    return vars
}

// C++: CHIR/CHIR.cpp:113-116.
private func GetRawMangledName(value: ChirValue): String {
    return (value as ChirGlobalValue).getOrThrow().GetRawMangledName()
}

// C++: CHIR/CHIR.cpp:118-128.
private func GetRawMangledNameSet(values: HashSet<ChirValue>): HashSet<String> {
    let result = HashSet<String>()
    for (value in values) {
        let name = GetRawMangledName(value)
        if (!name.isEmpty()) {
            result.add(name)
        }
    }
    return result
}

// C++: CHIR/CHIR.cpp:130-166.
private func UpdateOptEffectMapBecauseOfInit(arena: ChirArenaPackage, oldMap: ChirOptEffectCHIRMap,
    newMap: OptEffectStrMap): Unit {
    let sources = ArrayList<ChirValue>()
    for ((source, _) in oldMap) {
        sources.add(source)
    }
    for (source in sources) {
        let affected = oldMap.get(source) ?? continue
        let effectedNodePatch = HashSet<String>()
        let affectedValues = ArrayList<ChirValue>()
        for (value in affected) {
            affectedValues.add(value)
        }
        for (value in affectedValues) {
            if (IsDesugaredNoneStaticConstructor(arena, value)) {
                let parentClass = (value as ChirFunction).getOrThrow().GetParentCustomTypeDef().getOrThrow()
                for (member in GetNoneStaticMemberVars(parentClass)) {
                    effectedNodePatch.add(member)
                }
                affected.remove(value)
            }
        }
        if (!effectedNodePatch.isEmpty()) {
            let keyName = GetRawMangledName(source)
            if (!keyName.isEmpty()) {
                if (!newMap.contains(keyName)) {
                    newMap[keyName] = HashSet<String>()
                }
                for (member in effectedNodePatch) {
                    newMap[keyName].add(member)
                }
            }
        }
        if (IsDesugaredNoneStaticConstructor(arena, source)) {
            let parentClass = (source as ChirFunction).getOrThrow().GetParentCustomTypeDef().getOrThrow()
            let effectedSet = GetRawMangledNameSet(affected)
            for (member in effectedNodePatch) {
                effectedSet.add(member)
            }
            for (member in GetNoneStaticMemberVars(parentClass)) {
                if (!newMap.contains(member)) {
                    newMap[member] = HashSet<String>()
                }
                for (effected in effectedSet) {
                    newMap[member].add(effected)
                }
            }
            oldMap.remove(source)
        }
    }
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
            if (name.isEmpty() || name == source || name == "$BOX") {
                affected.remove(name)
            }
        }
        if (source.isEmpty() || source == "$BOX" || affected.isEmpty()) {
            newMap.remove(source)
        }
    }
}

// C++: CHIR/CHIR.cpp:188-200.
private func UpdateEffectMapToString(arena: ChirArenaPackage, oldMap: ChirOptEffectCHIRMap, newMap: OptEffectStrMap): Unit {
    try (recorder = ProfileRecorder("CHIR", "UpdateEffectMapToString")) {
        UpdateOptEffectMapBecauseOfInit(arena, oldMap, newMap)
        for ((source, affected) in oldMap) {
            let keyName = GetRawMangledName(source)
            if (!keyName.isEmpty()) {
                if (!newMap.contains(keyName)) {
                    newMap[keyName] = HashSet<String>()
                }
                for (name in GetRawMangledNameSet(affected)) {
                    newMap[keyName].add(name)
                }
            }
        }
        DropOutIllegalString(newMap)
    }
}

public func BuildRealCHIRForASTPackage(instance: CompilerInstance, pkg: RealASTPackage): Option<RealCHIRPackage> {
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
    private let builder: ChirBuilder
    private let strEffectMap: OptEffectStrMap = OptEffectStrMap()
    private let curVirtFuncWrapDep: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let delVirtFuncWrapForIncr: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let ccOutFuncsRawMangle: HashSet<String> = HashSet<String>()
    private var debugFileIndex: UInt64 = 0u64

    public init(instance: CompilerInstance, pkg: RealASTPackage) {
        this.instance = instance
        this.pkg = Some(pkg)
        this.outputPath = instance.invocation.globalOptions.output
        this.builder = ChirBuilder(instance.chirData.getOrThrow().GetRealCHIRContext())
    }

    public func RunArenaPipeline(): Option<RealCHIRPackage> {
        let options = instance.invocation.globalOptions
        let jobs = if (options.chirDebugOptimizer) { 1i64 } else { Int64(options.GetJobs()) }
        let (arena, cold) = TranslateToArena(options, jobs) ?? return None
        ClearASTResources()
        return RunLoweredArenaPipeline(arena, cold, jobs)
    }

    func RunLoweredArenaPipeline(lowered: ChirArenaPackage, declarations: RealCHIRPackage,
        jobs: Int64): Option<RealCHIRPackage> {
        let options = instance.invocation.globalOptions
        let diag = instance.diag.AsBasicDiagnosticEngine()
        DumpCHIRToFile(lowered, "AST_CHIR")
        if (options.outputMode == OutputMode.CHIR) {
            EmitCHIR(outputPath, ArenaPhase5BWirePackage(lowered), options.NeedDumpCHIR())
            instance.chirData.getOrThrow().SetArenaPackage(declarations.GetName(), lowered)
            return Some(declarations)
        }
        let (arena, cold) = if (!options.pluginPaths.isEmpty()) {
            let result = PerformPlugin(lowered, declarations, jobs) ?? return None
            DumpCHIRToFile(result[0], "PLUGIN")
            result
        } else { (lowered, declarations) }

        try (recorder = ProfileRecorder("CHIR", "Canonicalization")) {
            let definitions = cold.GetAllCustomTypeDef()
            let vtables = ArenaVTable(arena, builder)
            vtables.CreateDeclarationTables(definitions, UInt64(jobs))
            vtables.UpdateOperatorVirFunc(cold)
            vtables.CreateWrapperBodies(definitions, targetIsWin: options.target.os == OSType.WINDOWS,
                incrementalKind: instance.kind, cache: instance.cachedInfo, currentWrappers: curVirtFuncWrapDep,
                deletedWrappers: delVirtFuncWrapForIncr, jobs: jobs)
            vtables.UpdateFuncCall(jobs: jobs)
            DumpCHIRToFile(arena, "CreateVTable")

            ArenaMarkClassHasInited().RunOnPackage(arena, jobs: jobs)
            ArenaUpdateMemberVarPath().RunOnPackage(arena, jobs: jobs)
            ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: jobs)
            ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: jobs)
            ArenaSetMemRegion().RunOnPackage(arena, jobs: jobs)
            DumpCHIRToFile(arena, "SetMemoryRegion")
        }
        DumpCHIRToFile(arena, "Canonicalization")
        if (options.emitCHIRPhase == CandidateEmitCHIRPhase.RAW) {
            EmitCHIR(outputPath, ArenaPhase5BWirePackage(arena), options.NeedDumpCHIR())
            instance.chirData.getOrThrow().SetArenaPackage(cold.GetName(), arena)
            return Some(cold)
        }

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
            ArenaClearUnreachableMarkBlock(arena, jobs)
            if (mergeBlocks) { small.RunMergeBlocks() }
            ArenaNothingTypeExprElimination(arena, jobs)
            ArenaClearMatchMetadata(arena, jobs)
            let pointerBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
            small.RunRemoveUnreachableBlocks(pointerBits: pointerBits)
            if (mergeBlocks) { small.RunMergeBlocks() }
            if (eliminateFunctions) { small.RunUselessFuncElimination(compileExecutable: options.CompileExecutable()) }
            if (optimize) { small.RunDeadCodeElimination() }
            ArenaRunConstantPropagation(arena, jobs, opts: options)
        }
        DumpCHIRToFile(arena, "RulesChecking")
        try (recorder = ProfileRecorder("CHIR", "CHIR Opt")) {
            if (!RunArenaOptimization(arena, small, options, diag, jobs, mergeBlocks, eliminateFunctions,
                { stage => DumpCHIRToFile(arena, stage) })) {
                return None
            }
        }
        DumpCHIRToFile(arena, "Optimization")
        let recorder = ProfileRecorder("CHIR", "ClosureConversion")
        let closure = try {
            ArenaClosureConversion.RunOnPackage(arena, opts: options)
        } finally {
            recorder.close()
        }
        for (name in closure.changedRawMangles) { ccOutFuncsRawMangle.add(name) }
        DumpCHIRToFile(arena, "ClosureConversion")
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
        if (!ArenaAnnotationChecker(arena, diag).Run(jobs: jobs)) { return None }
        if (options.IsSancovOptionEnabled()) {
            try (recorder = ProfileRecorder("CHIR", "Sanitizer Coverage")) {
                if (!ArenaSanitizerCoverage(options).RunOnPackage(arena, diag)) { return None }
                DumpCHIRToFile(arena, "Sanitizer_Coverage")
            }
        }
        ArenaEraseDebugExpr().RunOnPackage(arena, jobs: jobs)
        DumpCHIRToFile(arena, "EraseUselessDebugExpr")
        ArenaCFFIFuncWrapper().RunOnPackage(arena, jobs: jobs)
        DumpCHIRToFile(arena, "CFFIFuncWrapper")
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
        try (recorder = ProfileRecorder("CHIR", "DeclarationSync")) {
            instance.chirData.getOrThrow().SetCodeGenHandles(cold.GetName(), PrepareArenaCodeGenHandles(arena, cold, builder))
        }
        if (options.enIncrementalCompilation) {
            let effects = small.GetEffectMap()
            let effectMap = ChirOptEffectCHIRMap()
            let shells = HashMap<FuncId, ChirFunction>()
            for (fn in cold.GetGlobalFunctionsRef()) {
                if (let Some(id) <- arena.FindFunctionId(fn)) { shells[id] = fn }
            }
            for ((id, source) in shells) {
                let affected = HashSet<ChirValue>()
                for (target in effects.AffectedBy(id)) {
                    if (let Some(fn) <- shells.get(target)) { affected.add(fn) }
                }
                if (!affected.isEmpty()) { effectMap[source] = affected }
            }
            UpdateEffectMapToString(arena, effectMap, strEffectMap)
        }
        instance.chirData.getOrThrow().SetArenaPackage(cold.GetName(), arena)
        ReleasePhaseFreeHeap(phase: "post-chir-sync")
        return Some(cold)
    }

    private func TranslateToArena(options: GlobalOptions, jobs: Int64): Option<(ChirArenaPackage, RealCHIRPackage)> {
        let recorder = ProfileRecorder("CHIR", "AST to CHIR Translation")
        try {
            let source = pkg.getOrThrow()
            let translator = ArenaAST2CHIR(builder, CHIRType(builder, CHIRTypeCache(), localSlots: true),
                instance.GetSourceManager(),
                monoTypeManager: instance.faithfulSemaInstance.map({ sema => sema.typeManager }),
                importedPkgs: instance.importManager.getOrThrow().GetAllImportedPackages(),
                directImportedPkgs: instance.importManager.getOrThrow().GetCurImportedPackages(source.fullPackageName),
                overrideSrcFuncResolver: Some({ funcDecl =>
                    match (instance.faithfulSemaInstance) {
                        case Some(sema) => sema.typeManager.GetTopOverriddenFuncDecl(Some(funcDecl))
                        case None => None
                    }
                }),
                opts: options, kind: instance.kind, cachedInfo: instance.cachedInfo,
                chirWFC: options.chirWFC, chirOptOverO2: options.IsCHIROptimizationLevelOverO2(),
                diag: Some(instance.diag.AsBasicDiagnosticEngine()))
            let result = try {
                translator.BuildArenaPackageWithStats(source, workers: jobs)
            } catch (e: IllegalStateException) {
                if (translator.HasFailed() || instance.diag.GetErrorCount() != 0) { return None }
                throw e
            }
            if (instance.diag.GetErrorCount() != 0) { return None }
            return Some((result.arena, translator.GetPackage().getOrThrow()))
        } finally {
            recorder.close()
        }
    }

    private func PerformPlugin(arena: ChirArenaPackage, declarations: RealCHIRPackage,
        jobs: Int64): Option<(ChirArenaPackage, RealCHIRPackage)> {
        let recorder = ProfileRecorder("CHIR", "PerformPlugin")
        try {
            let wire = ArenaPhase5BWirePackage(arena)
            if (instance.metaTransformPluginBuilder.IsCppPlugin()) {
                // Registered native transforms operate on mutable Package and Function objects.
                if (!ChirArenaDeserializer.RestoreLegacyPackage(wire, builder, rebind: PrepareRestoredPluginPackage) ||
                    !TryRunCHIRMetaTransforms(instance.metaTransformPluginBuilder, builder,
                        builder.context.GetCurPackage().getOrThrow())) {
                    throw IllegalStateException("CHIR plugin failed")
                }
                let cold = builder.context.GetCurPackage().getOrThrow()
                let updated = BuildArenaPhase5BPackage(cold, jobs: jobs, detachLegacy: true,
                    context: Some(builder.context))
                RebindArenaPipelineMetadata(arena, updated, declarations)
                return Some((updated, cold))
            }
            var transformed: Option<ChirArenaPackage> = None
            try (plugin = ExecutePlugin()) {
                if (!plugin.SerializePackage(wire) || !plugin.Execute(instance.invocation.globalOptions.pluginPaths[0])) {
                    throw IllegalStateException("CHIR plugin failed")
                }
                transformed = plugin.DeserializePluginResult()
                if (!plugin.FreeCachedData()) { throw IllegalStateException("failed to release CHIR plugin result") }
            }
            let updated = transformed ?? throw IllegalStateException("invalid CHIR plugin result")
            RebindArenaPipelineMetadata(arena, updated, declarations)
            let cold = ChirArenaDeserializer.ProjectPluginDeclarations(updated, builder)
            return Some((updated, cold))
        } catch (_: Exception) {
            instance.diag.DiagnoseRefactor(DiagKindRefactor.plugin_throws_exception, DEFAULT_POSITION)
            return None
        } finally {
            recorder.close()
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
        small.RunArrayListOpt()
        dump("RunArrayListConstStartOpt")
        small.RunUnitUnify()
    }
    if (devirtualize && (optimize || options.cjcjOptimization)) {
        let (_, hadCandidates) = ArenaDevirtualization.RunOnPackageWithCandidates(arena, instantiatedOnly: !optimize,
            closedWorld: closedWorld, jobs: jobs)
        if (hadCandidates) { dump("PreInlineDevirtualization") }
    }
    if (inline) {
        let policy = ArenaInlinePolicy(optimizationLevel: options.optimizationLevel, arrayLambdaOpt: arrayLambdaOpt)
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
            small.RunUselessFuncElimination(compileExecutable: options.CompileExecutable())
            dump("UselessFuncElimination")
        }
    }
    let loads = options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_LOAD)
    let getOrThrow = options.enableChirRGetOrThrowE || optimize
    let splitLoads = loads && getOrThrow && options.NeedDumpCHIRToFile()
    if (loads || getOrThrow) {
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: loads, getOrThrow: getOrThrow && !splitLoads,
            allocates: false, debugLoads: options.chirDebugOptimizer)
        if (loads) { dump("RedundantLoadElimination") }
    }
    if (splitLoads) {
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: false, getOrThrow: true, allocates: false)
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
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: false, getOrThrow: false, allocates: true)
    }
    if (devirtualize) {
        let (_, hadCandidates) = ArenaDevirtualization.RunOnPackageWithCandidates(arena,
            closedWorld: closedWorld, jobs: jobs, inlineFrozen: inline, inlineDirect: optimize && inline)
        if (hadCandidates) { dump("Devirtualization") }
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

public func GenPackageModules(instance: CompilerInstance, enableIncrement: Bool,
    cachedMangleMap: CachedMangleMap): ArrayList<LLVMModuleHandle> {
    let llvmModules = ArrayList<LLVMModuleHandle>()
    if (instance.diag.GetErrorCount() != 0) {
        return llvmModules
    }
    let data = instance.chirData.getOrThrow()
    let currentRealPackage = data.GetCurrentRealCHIRPackage()
    if (let None <- currentRealPackage) {
        return llvmModules
    }
    let realPackage = currentRealPackage.getOrThrow()
    let codegenOptions = ConvertFrontendOptionsToCodegenOptions(instance.invocation.globalOptions)
    instance.invocation.globalOptions.UpdateCachedDirName(realPackage.GetName())
    let codegenData = CodegenCHIRData(data.GetRealCHIRContext(), realPackage, handles: data.GetCodeGenHandles(realPackage.GetName()))
    let diag = instance.diag.AsBasicDiagnosticEngine()
    let arena = data.GetArenaPackage().getOrThrow()
    let heap = ArenaNoHeapAllocChecker(diag)
    let barrier = ArenaNoWriteBarrierRecChecker(diag)
    heap.RunOnPackage(arena)
    barrier.RunOnPackage(arena)
    // CodeGen checks the target at the operation that needs local mode support.
    let localLoweringChecker = LocalLoweringTargetChecker(instance.invocation.globalOptions.SupportsLocalModeLowering())
    let generated = GenWithLocalLoweringDiagnostics(instance.diag, localLoweringChecker, { =>
        CodegenGenPackageModules(codegenData, codegenOptions, enableIncrement, arena, heap, barrier,
            cachedMangleMap: cachedMangleMap, localLoweringChecker: localLoweringChecker)
    })
    let packageModules = match (generated) {
        case Some(modules) => modules
        case None => return llvmModules
    }
    var transferred = false
    var failed = false
    try {
        if (instance.diag.GetErrorCount() != 0) {
            instance.diag.EmitCategoryDiagnostics(DiagCategory.CHIR)
            return llvmModules
        }
        transferred = true
        return packageModules
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        // Until return transfers the array to Emit, this scope owns it even
        // when diagnostic emission throws. Never mask that first exception.
        if (!transferred) {
            try {
                ClearPackageModules(packageModules)
            } catch (e: Exception) {
                if (!failed) { throw e }
            }
        }
    }
}

// The Local Mode target rejection boundary of GenPackageModules: runs CodeGen and, when its emission point
// rejects a Local Mode symbol, reports every recorded rejection and returns None so the caller emits nothing.
// Other exceptions propagate unchanged.
func GenWithLocalLoweringDiagnostics<T>(diag: DiagnosticEngine, localLoweringChecker: LocalLoweringTargetChecker,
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
func DiagnoseLocalLoweringReports(diag: DiagnosticEngine, reports: ArrayList<LocalLoweringReport>,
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

// C++: FrontendTool/DefaultCompilerInstance.cpp:252-299.
public func EmitLLVMSimilarBytecode(instance: CompilerInstance, enableIncrement: Bool,
    cachedMangleMap: CachedMangleMap, multiPackage!: Bool = false): Bool {
    let fullPackageName = instance.chirData.getOrThrow().GetCurrentRealCHIRPackage()
        .map({ pkg => pkg.GetName() }) ?? return true
    let options = instance.invocation.globalOptions
    let compilingMultiplePackages = multiPackage || instance.GetAllCHIRPackages().size > 1
    let llvmModules = GenPackageModules(instance, enableIncrement, cachedMangleMap)
    var failed = false
    // This scope owns every generated module, including diagnostic, path and
    // native-writer exception exits. The recorder is closed during unwinding
    // before module disposal, so either cleanup is independent of the other.
    try {
        instance.ReleaseGeneratedCHIR(fullPackageName)
        if (instance.diag.GetErrorCount() != 0 || options.FinalizedStreamFailed()) {
            return false
        }
        let recorder = ProfileRecorder("CodeGen", "Save bc file")
        try {
            if (!compilingMultiplePackages && llvmModules.size > 1 && let Some(ready) <- options.bitcodeReady) {
                // Pre-allocate bitcode paths in deterministic split order on the frontend thread
                // so frontendOutputFiles and linker input order never depend on worker completion order.
                let paths = ArrayList<String>(llvmModules.size)
                let fileInfos = ArrayList<TempFileInfo>(llvmModules.size)
                for (index in 0..llvmModules.size) {
                    let path = GenerateBCFilePathAndUpdateToInvocation(
                        options, TempFileKind.T_BC, fullPackageName, index.toString())
                    if (path.isEmpty()) { return false }
                    paths.add(path)
                    fileInfos.add(options.frontendOutputFiles[options.frontendOutputFiles.size - 1])
                }
                return StreamGeneratedBitcode(llvmModules, paths, fileInfos, ready,
                    maxWorkers: Int64(options.GetJobs()), disposeAfterWrite: true)
            }
            instance.invocation.globalOptions.UpdateCachedDirName(fullPackageName)
            let allBCFilePath = ArrayList<String>()
            for (index in 0..llvmModules.size) {
                let suffix = if (llvmModules.size == 1) { "" } else { index.toString() }
                let filePath = GenerateBCFilePathAndUpdateToInvocation(
                    instance.invocation.globalOptions, TempFileKind.T_BC, fullPackageName, suffix)
                if (filePath.isEmpty()) {
                    return false
                }
                allBCFilePath.add(filePath)
            }
            let saved = SaveGeneratedBitcode(llvmModules, allBCFilePath,
                maxWorkers: Int64(options.GetJobs()), disposeAfterWrite: true)
            if (!saved) {
                return false
            }

            if (instance.invocation.globalOptions.enIncrementalCompilation) {
                let fileName = GenerateFileName(instance.invocation.globalOptions, fullPackageName, "")
                if (compilingMultiplePackages) {
                    instance.cachedInfo.bitcodeFilesName.add(fileName)
                } else {
                    instance.cachedInfo.bitcodeFilesName.clear()
                    instance.cachedInfo.bitcodeFilesName.add(fileName)
                }
            }
            return true
        } finally {
            recorder.close()
        }
    } catch (e: Exception) {
        failed = true
        throw e
    } finally {
        try {
            ClearPackageModules(llvmModules)
            ReleasePhaseFreeHeap(phase: "post-emit-bc")
        } catch (e: Exception) {
            if (!failed) { throw e }
        }
    }
}

// Write and optionally dispose each module in parallel, notifying `ready` on the
// calling thread as soon as each bitcode file is flushed and its native module/context
// memory has been released.
func StreamGeneratedBitcode(modules: ArrayList<LLVMModuleHandle>, paths: ArrayList<String>,
    fileInfos: ArrayList<TempFileInfo>, ready: (TempFileInfo) -> Bool,
    maxWorkers!: Int64 = 0, disposeAfterWrite!: Bool = false): Bool {
    CJC_ASSERT(modules.size == paths.size)
    CJC_ASSERT(modules.size == fileInfos.size)
    if (modules.isEmpty()) {
        return true
    }
    if (modules.size == 1) {
        var writeFailed = false
        let saved = try {
            let ok = SavePackageModule(modules[0], paths[0])
            if (!ok) {
                eprintln("error: failed to write LLVM bitcode file: " + paths[0])
            }
            ok
        } catch (e: Exception) {
            writeFailed = true
            throw e
        } finally {
            if (disposeAfterWrite) {
                try { modules[0].close() } catch (e: Exception) {
                    if (!writeFailed) { throw e }
                }
            }
        }
        if (!saved) { return false }
        return ready(fileInfos[0])
    }
    let width = if (maxWorkers > 0 && maxWorkers < modules.size) { maxWorkers } else { modules.size }
    let lock = Mutex()
    let readyCond = synchronized(lock) { lock.condition() }
    let completed = ArrayList<(Int64, Bool, Option<Exception>)>()
    let queue = TaskQueue(width)
    for (index in 0..modules.size) {
        let module = modules[index]
        let path = paths[index]
        let idx = index
        let _ = queue.AddTask<Unit>({ =>
            var saved = false
            var workerErr: Option<Exception> = None
            try {
                saved = SavePackageModule(module, path)
                if (!saved) {
                    eprintln("error: failed to write LLVM bitcode file: " + path)
                }
            } catch (e: Exception) {
                workerErr = Some(e)
            } finally {
                try {
                    if (disposeAfterWrite) {
                        try {
                            module.close()
                        } catch (closeErr: Exception) {
                            if (workerErr.isNone()) { workerErr = Some(closeErr) }
                        }
                    }
                } finally {
                    // Always publish completion (even if an Error unwinds) so the
                    // calling thread never waits forever on readyCond.
                    synchronized(lock) {
                        completed.add((idx, saved, workerErr))
                        readyCond.notifyAll()
                    }
                }
            }
        }, priority: UInt64(modules.size - index))
    }
    queue.RunInBackground()
    var allSaved = true
    var firstFailure: Option<Exception> = None
    var readyFailure: Option<Exception> = None
    try {
        var received: Int64 = 0
        let batch = ArrayList<(Int64, Bool, Option<Exception>)>()
        while (received < modules.size) {
            batch.clear()
            synchronized(lock) {
                while (completed.isEmpty()) {
                    readyCond.wait()
                }
                for (item in completed) { batch.add(item) }
                completed.clear()
            }
            for ((idx, saved, err) in batch) {
                received++
                if (let Some(e) <- err) {
                    if (firstFailure.isNone()) { firstFailure = Some(e) }
                    allSaved = false
                } else if (!saved) {
                    allSaved = false
                } else if (allSaved && firstFailure.isNone() && readyFailure.isNone()) {
                    try {
                        if (!ready(fileInfos[idx])) {
                            allSaved = false
                        }
                    } catch (e: Exception) {
                        readyFailure = Some(e)
                        allSaved = false
                    }
                }
            }
        }
    } finally {
        queue.WaitForAllTasksCompleted()
    }
    if (let Some(failure) <- firstFailure) {
        throw failure
    }
    if (let Some(failure) <- readyFailure) {
        throw failure
    }
    return allSaved
}

// Consume every native writer result before publishing successful codegen/cache state.
// The worker queue joins execution; its join alone does not consume TaskResult failures.
func SaveGeneratedBitcode(modules: ArrayList<LLVMModuleHandle>, paths: ArrayList<String>,
    maxWorkers!: Int64 = 0, disposeAfterWrite!: Bool = false): Bool {
    CJC_ASSERT(modules.size == paths.size)
    if (modules.isEmpty()) {
        return true
    }
    let writeModule = { module: LLVMModuleHandle, path: String =>
        var writeFailed = false
        try {
            let saved = SavePackageModule(module, path)
            if (!saved) {
                eprintln("error: failed to write LLVM bitcode file: " + path)
            }
            saved
        } catch (e: Exception) {
            writeFailed = true
            throw e
        } finally {
            if (disposeAfterWrite) {
                try { module.close() } catch (e: Exception) {
                    if (!writeFailed) { throw e }
                }
            }
        }
    }
    if (modules.size == 1) {
        return writeModule(modules[0], paths[0])
    }
    let width = if (maxWorkers > 0 && maxWorkers < modules.size) { maxWorkers } else { modules.size }
    let queue = TaskQueue(width)
    let results = ArrayList<TaskResult<Bool>>()
    for (index in 0..modules.size) {
        let module = modules[index]
        let path = paths[index]
        results.add(queue.AddTask<Bool>({ => writeModule(module, path) }, priority: UInt64(modules.size - index)))
    }
    queue.RunAndWaitForAllTasksCompleted()
    return CollectBitcodeWriteResults(results)
}

// All workers have joined before result consumption. Retain the first exception
// while draining every result, then propagate it with its original type/message.
func CollectBitcodeWriteResults(results: ArrayList<TaskResult<Bool>>): Bool {
    var saved = true
    var firstFailure: Option<Exception> = None
    for (result in results) {
        try {
            let moduleSaved = result.get()
            saved = moduleSaved && saved
        } catch (e: Exception) {
            if (let None <- firstFailure) {
                firstFailure = Some(e)
            }
        }
    }
    if (let Some(failure) <- firstFailure) {
        throw failure
    }
    return saved
}

public func ConvertFrontendOptionsToCodegenOptions(options: GlobalOptions): GlobalOptions {
    return options
}

public func GetVarInitDepMap(chirPkg: RealCHIRPackage): HashMap<String, String> {
    let dep = HashMap<String, String>()
    for (globalVar in chirPkg.GetGlobalVarsWithInit()) {
        if (globalVar.GetRawMangledName().isEmpty()) {
            continue
        }
        if (let Some(initFunc) <- globalVar.GetInitFunc()) {
            dep[globalVar.GetRawMangledName()] = initFunc.GetIdentifierWithoutPrefix()
        }
    }
    return dep
}

// C++: FrontendTool/DefaultCompilerInstance.cpp:128-143.
private func GenerateFileName(options: GlobalOptions, fullPackageName: String, idx: String): String {
    let pkgNameSuffix = FileUtil.ToCjoFileName(fullPackageName)
    let prefix = if (idx.isEmpty()) { "" } else { idx + "-" }
    if (options.compilePackage) {
        return prefix + pkgNameSuffix
    }
    if (fullPackageName != DEFAULT_PACKAGE_NAME) {
        return prefix + pkgNameSuffix
    }
    CJC_ASSERT(!options.srcFiles.isEmpty())
    return prefix + FileUtil.GetFileNameWithoutExtension(options.srcFiles[0])
}

// C++: FrontendTool/DefaultCompilerInstance.cpp:145-164.
private func GenerateBCFilePathAndUpdateToInvocation(options: GlobalOptions, kind: TempFileKind,
    pkgName: String, idx: String): String {
    let fileName = GenerateFileName(options, pkgName, idx)
    let bcFileInfo = TempFileManager.Instance().CreateNewFileInfo(
        TempFileInfo(fileName: fileName, isFrontendOutput: true), kind)
    options.frontendOutputFiles.add(bcFileInfo)
    let bcFilePath = bcFileInfo.filePath
    if (FileUtil.FileExist(bcFilePath) && !FileUtil.Remove(bcFilePath)) {
        eprintln("error: The file " + bcFilePath +
            " already exists, but it fails to be removed before being updated.")
        return ""
    }
    let dir = FileUtil.GetDirPath(bcFilePath)
    if (!FileUtil.FileExist(dir) && FileUtil.CreateDirs(dir + "/") != 0) {
        eprintln("error: The directory " + dir + " fails to be created before creating " + bcFilePath)
        return ""
    }
    if (TempFileManager.Instance().IsDeleted()) {
        return ""
    }
    return bcFilePath
}
