package cjcj::frontend

import std.collection.*
import std.env.getVariable
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.Apply as ChirApply
import cjcj::chir.TryApply as ChirTryApply
import cjcj::chir.{
    ArenaAST2CHIR, ArenaAnnotationChecker, ArenaCFFIFuncWrapper, ArenaClearMatchMetadata,
    ArenaClearUnreachableMarkBlock, ArenaClosureConversion, ArenaConstEval, ArenaDevirtualization,
    ArenaEraseDebugExpr, ArenaFunctionInline, ArenaInlinePolicy, ArenaLocalOptRunner, ArenaMarkClassHasInited,
    ArenaNoHeapAllocChecker, ArenaNoSideEffectMarker, ArenaNoWriteBarrierRecChecker, ArenaNothingTypeExprElimination,
    ArenaRangePropagation, ArenaReplaceSrcCodeImportedVal, ArenaRuleHeaders, ArenaRulesChecking,
    ArenaRunConstantPropagation, ArenaSanitizerCoverage, ArenaSetMemRegion, ArenaSmallOpts, ArenaUpdateMemberVarPath,
    ArenaVTable, ArenaBoxRecursionValueType, SyncArenaDeclarationsToColdPackage
}
import cjcj::chir.AnalysisWrapper
import cjcj::chir.AnnotationChecker
import cjcj::chir.ArrayListConstStartOpt
import cjcj::chir.ArrayLambdaOpt
import cjcj::chir.Attribute as ChirAttribute
import cjcj::chir.Block as ChirBlock
import cjcj::chir.CHIRBuilder as ChirBuilder
import cjcj::chir.CHIRPrinter as ChirCHIRPrinter
import cjcj::chir.CHIRSerializer
import cjcj::chir.CHIRType
import cjcj::chir.CHIRTypeCache
import cjcj::chir.ChirArenaMaterializer
import cjcj::chir.ChirArenaPackage
import cjcj::chir.CallGraphAnalysis
import cjcj::chir.BCHIR
import cjcj::chir.SetMemRegion
import cjcj::chir.BoxRecursionValueType
import cjcj::chir.ClosureConversion
import cjcj::chir.ConstAnalysisWrapper
import cjcj::chir.ConstEvalPass
import cjcj::chir.ConstPropagation
import cjcj::chir.CustomTypeDef as ChirCustomTypeDef
import cjcj::chir.DeadCodeElimination
import cjcj::chir.DebugLocation as ChirDebugLocation
import cjcj::chir.Devirtualization as ChirDevirtualization
import cjcj::chir.ReturnTypeMapCollector
import cjcj::chir.ConstMemberVarCollector
import cjcj::chir.DevirtualizationInfo
import cjcj::chir.ExprKind as ChirExprKind
import cjcj::chir.FaithfulAST2CHIR
import cjcj::chir.FuncCallContext as ChirFuncCallContext
import cjcj::chir.FuncKind as ChirFuncKind
import cjcj::chir.FuncSigInfo as ChirFuncSigInfo
import cjcj::chir.Function as ChirFunction
import cjcj::chir.FunctionInline
import cjcj::chir.GenerateVTable
import cjcj::chir.GlobalVar as ChirGlobalVar
import cjcj::chir.GlobalValue as ChirGlobalValue
import cjcj::chir.GetRefToArrayElem
import cjcj::chir.INVALID_LOCATION as CHIR_INVALID_LOCATION
import cjcj::chir.MergeBlocks
import cjcj::chir.MergeEffectMap
import cjcj::chir.NoHeapAllocChecker
import cjcj::chir.LocalLoweringTargetChecker
import cjcj::chir.LocalLoweringUnsupportedException
import cjcj::chir.LocalLoweringReport
import cjcj::chir.NoSideEffectMarker
import cjcj::chir.NoWriteBarrierRecChecker
import cjcj::chir.OptFuncRetType
import cjcj::chir.OptEffectCHIRMap as ChirOptEffectCHIRMap
import cjcj::chir.ParallelForFuncs
import cjcj::chir.ParallelForPropagation
import cjcj::chir.Package as RealCHIRPackage
import cjcj::chir.MarkClassHasInited
import cjcj::chir.MatchCaseId
import cjcj::chir.UnreachableBlockAnalysis
import cjcj::chir.UnreachableBranchCheck
import cjcj::chir.RedundantFutureRemoval
import cjcj::chir.RedundantGetOrThrowElimination
import cjcj::chir.RedundantLoadElimination
import cjcj::chir.RangeAnalysis
import cjcj::chir.RangeDomain
import cjcj::chir.RangePropagation
import cjcj::chir.ReplaceSrcCodeImportedVal
import cjcj::chir.IsTrackedGVForRangeAnalysis
import cjcj::chir.{ValueAnalysisGlobals, RangeValueDomain, RangeStatePool}
import cjcj::chir.ReplaceUsesWithWrapper
import cjcj::chir.SanitizerCoverage
import cjcj::chir.ShouldReportUnusedCodeWarnings
import cjcj::chir.Expression as ChirExpression
import cjcj::chir.TypeAnalysis
import cjcj::chir.TypeDomain
import cjcj::chir.{TypeValueDomain, FullStatePool}
import cjcj::chir.ToCHIRPhase
import cjcj::chir.UnitUnify
import cjcj::chir.UpdateMemberVarPath
import cjcj::chir.UselessAllocateElimination
import cjcj::chir.VarInitCheck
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
import cjcj::utils.CFFI_FUNC_SUFFIX
import cjcj::utils.CHIR_READABLE_FILE_EXTENSION
import cjcj::utils.CHIR_SERIALIZATION_FILE_EXTENSION
import cjcj::utils.CJC_ASSERT
import cjcj::utils.DEFAULT_PACKAGE_NAME
import cjcj::utils.FileUtil
import cjcj::utils.ProfileRecorder
import cjcj::utils.REFLECT_PACKAGE_NAME
import cjcj::utils.ReleasePhaseFreeHeap
import cjcj::utils.{TaskQueue, TaskResult}

// C++: CHIR/CHIR.cpp:55-92.
private func FlattenEffectMap(effectMap: ChirOptEffectCHIRMap): Unit {
    let newEffectMap = ChirOptEffectCHIRMap()
    for ((source, affected) in effectMap) {
        let flattened = HashSet<ChirValue>()
        let stack = ArrayList<ChirValue>()
        for (node in affected) {
            flattened.add(node)
            stack.add(node)
        }
        while (!stack.isEmpty()) {
            let current = stack.remove(at: stack.size - 1)
            if (let Some(patch) <- effectMap.get(current)) {
                for (node in patch) {
                    flattened.add(node)
                    stack.add(node)
                }
            }
        }
        newEffectMap[source] = flattened
    }
    effectMap.clear()
    for ((source, affected) in newEffectMap) {
        effectMap[source] = affected
    }
}

// C++: CHIR/CHIR.cpp:94-102.
private func IsDesugaredNoneStaticConstructor(value: ChirValue): Bool {
    if (!value.IsFuncWithBody()) {
        return false
    }
    let function = (value as ChirFunction).getOrThrow()
    return function.TestAttr(ChirAttribute.COMPILER_ADD) && !function.TestAttr(ChirAttribute.STATIC) &&
        (function.GetFuncKind() == ChirFuncKind.CLASS_CONSTRUCTOR ||
            function.GetFuncKind() == ChirFuncKind.STRUCT_CONSTRUCTOR)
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
private func UpdateOptEffectMapBecauseOfInit(oldMap: ChirOptEffectCHIRMap, newMap: OptEffectStrMap): Unit {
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
            if (IsDesugaredNoneStaticConstructor(value)) {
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
        if (IsDesugaredNoneStaticConstructor(source)) {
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
private func UpdateEffectMapToString(oldMap: ChirOptEffectCHIRMap, newMap: OptEffectStrMap): Unit {
    try (recorder = ProfileRecorder("CHIR", "UpdateEffectMapToString")) {
        FlattenEffectMap(oldMap)
        UpdateOptEffectMapBecauseOfInit(oldMap, newMap)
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

func UseArenaCHIRPipeline(options: GlobalOptions): Bool {
    return getVariable("CJCJ_CHIR_ARENA_PIPELINE") != Some("0") &&
        !options.enIncrementalCompilation && options.pluginPaths.isEmpty() &&
        !options.NeedDumpCHIRToFile() && !options.NeedDumpCHIRToScreen() && !options.chirDebugOptimizer &&
        options.outputMode != OutputMode.CHIR && !options.IsEmitCHIREnable() &&
        !options.saveTemps
}

public func BuildRealCHIRForASTPackage(instance: CompilerInstance, pkg: RealASTPackage): Option<RealCHIRPackage> {
    let convertor = ToCHIR(instance, pkg)
    let result = if (UseArenaCHIRPipeline(instance.invocation.globalOptions)) {
        convertor.RunArenaPipeline()
    } else {
        convertor.Run()
    }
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
private func EmitCHIR(outputPath: String, pkg: RealCHIRPackage, phase: ToCHIRPhase, dump: Bool): Unit {
    let path = if (FileUtil.IsDir(outputPath)) {
        FileUtil.JoinPath(outputPath, pkg.GetName() + CHIR_SERIALIZATION_FILE_EXTENSION)
    } else {
        outputPath
    }
    CHIRSerializer.Serialize(pkg, path, phase)
    if (dump) {
        let dumpFileName = FileUtil.GetFileNameWithoutExtension(path) +
            "_Emit_Debug" + CHIR_READABLE_FILE_EXTENSION
        ChirCHIRPrinter.PrintCHIRSerializeInfo(phase, dumpFileName)
        ChirCHIRPrinter.PrintPackage(pkg, dumpFileName)
    }
}

private class ToCHIR {
    private static var clearDumpDir: Bool = false

    private let instance: CompilerInstance
    private var pkg: Option<RealASTPackage>
    private let outputPath: String
    private let builder: ChirBuilder
    private let effectMap: ChirOptEffectCHIRMap = ChirOptEffectCHIRMap()
    private let strEffectMap: OptEffectStrMap = OptEffectStrMap()
    private let curVirtFuncWrapDep: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let delVirtFuncWrapForIncr: VirtualWrapperDepMap = VirtualWrapperDepMap()
    private let ccOutFuncsRawMangle: HashSet<String> = HashSet<String>()
    private var maybeUnreachable: HashMap<ChirBlock, ChirExpression> = HashMap<ChirBlock, ChirExpression>()
    private var srcCodeImportedFuncs = ArrayList<ChirFunction>()
    private var srcCodeImportedVars = ArrayList<ChirGlobalVar>()
    private var initFuncsForConstVar = ArrayList<ChirFunction>()
    private var chirPkg: Option<RealCHIRPackage> = None
    private var debugFileIndex: UInt64 = 0u64
    private var isComputingAnnos: Bool = false

    public init(instance: CompilerInstance, pkg: RealASTPackage) {
        this.instance = instance
        this.pkg = Some(pkg)
        this.outputPath = instance.invocation.globalOptions.output
        this.builder = ChirBuilder(instance.chirData.getOrThrow().GetRealCHIRContext())
    }

    // CHIR.cpp:1318-1356: translation owns its phase recorder.
    private func TranslateToCHIR(): Bool {
        try (recorder = ProfileRecorder("CHIR", "AST to CHIR Translation")) {
            // CHIRType.cpp:271-297 @63bf237b translates every AST::ModalTy without consulting the local-mode
            // option. Deserialized std declarations built with --local-mode-api keep their modal slots even
            // when this package does not enable local mode; Sema still rejects user-written modes.
            let chirType = CHIRType(builder, CHIRTypeCache(), localSlots: true)
            let ast2chir = FaithfulAST2CHIR(builder, chirType, instance.GetSourceManager(),
                gim: instance.gim,
                importedPkgs: instance.importManager.getOrThrow().GetAllImportedPackages(),
                directImportedPkgs: instance.importManager.getOrThrow().GetCurImportedPackages(pkg.getOrThrow().fullPackageName),
                overrideSrcFuncResolver: Some({ funcDecl =>
                    match (instance.faithfulSemaInstance) {
                        case Some(semaInstance) => semaInstance.typeManager.GetTopOverriddenFuncDecl(Some(funcDecl))
                        case None => None
                    }
                }),
                opts: instance.invocation.globalOptions,
                kind: instance.kind,
                cachedInfo: instance.cachedInfo,
                chirWFC: instance.invocation.globalOptions.chirWFC,
                chirOptOverO2: instance.invocation.globalOptions.IsCHIROptimizationLevelOverO2(),
                diag: Some(instance.diag.AsBasicDiagnosticEngine()))
            if (!ast2chir.ToCHIRPackage(pkg.getOrThrow()) || instance.diag.GetErrorCount() != 0) {
                return false
            }
            let lowered = match (ast2chir.GetPackage()) {
                case Some(value) => value
                case None => return false
            }
            srcCodeImportedFuncs = ast2chir.GetSrcCodeImportedFuncs()
            srcCodeImportedVars = ast2chir.GetSrcCodeImportedVars()
            initFuncsForConstVar = ast2chir.GetInitFuncsForConstVar()
            maybeUnreachable = ast2chir.GetMaybeUnreachableBlocks()
            chirPkg = Some(lowered)
            DumpCHIRToFile("AST_CHIR")
        }
        return true
    }

    public func RunArenaPipeline(): Option<RealCHIRPackage> {
        let options = instance.invocation.globalOptions
        let jobs = Int64(options.GetJobs())
        let diag = instance.diag.AsBasicDiagnosticEngine()
        let (arena, cold) = TranslateToArena(options, jobs) ?? return None
        ClearASTResources()

        try (recorder = ProfileRecorder("CHIR", "Canonicalization")) {
            let definitions = cold.GetAllCustomTypeDef()
            GenerateVTable(cold, definitions, builder, options, "GenerateVTable").CreateVTable()
            let vtables = ArenaVTable(arena, builder)
            vtables.UpdateOperatorVirFunc(cold)
            vtables.CreateWrapperBodies(definitions, targetIsWin: options.target.os == OSType.WINDOWS)
            vtables.UpdateFuncCall(jobs: jobs)

            ArenaMarkClassHasInited().RunOnPackage(arena, jobs: jobs)
            ArenaUpdateMemberVarPath().RunOnPackage(arena, jobs: jobs)
            ArenaNoSideEffectMarker().RunOnPackage(arena, jobs: jobs)
            ArenaBoxRecursionValueType().RunOnPackage(arena, jobs: jobs)
            ArenaSetMemRegion().RunOnPackage(arena, jobs: jobs, declarations: Some(cold))
        }
        let mergeBlocks = !options.enableCompileDebug && !options.enableCoverage
        let optimize = options.IsCHIROptimizationLevelOverO2()
        let eliminateFunctions = optimize && !options.enableCoverage && cold.GetName() != REFLECT_PACKAGE_NAME
        let small = ArenaSmallOpts(arena)
        try (recorder = ProfileRecorder("CHIR", "RulesChecking")) {
            // Keep unreachable and match metadata live until diagnostics consume it.
            if (!ArenaRulesChecking(diag).RunOnPackage(arena, jobs,
                headers: Some(ArenaRuleHeaders.FromDeclarations(arena, cold)), options: options)) {
                return None
            }
            ArenaClearUnreachableMarkBlock(arena, jobs)
            if (mergeBlocks) { small.RunMergeBlocks() }
            ArenaNothingTypeExprElimination(arena, jobs)
            ArenaClearMatchMetadata(arena, jobs)
            let pointerBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
            small.RunRemoveUnreachableBlocks(pointerBits: pointerBits)
            if (mergeBlocks) { small.RunMergeBlocks() }
            if (eliminateFunctions) { small.RunUselessFuncElimination() }
            if (optimize) { small.RunDeadCodeElimination() }
            ArenaRunConstantPropagation(arena, jobs, opts: options)
        }
        try (recorder = ProfileRecorder("CHIR", "CHIR Opt")) {
            if (!RunArenaOptimization(arena, small, options, diag, jobs, mergeBlocks, eliminateFunctions)) {
                return None
            }
        }
        let recorder = ProfileRecorder("CHIR", "ClosureConversion")
        let closure = try {
            ArenaClosureConversion.RunOnPackage(arena, opts: options)
        } finally {
            recorder.close()
        }
        for (name in closure.changedRawMangles) { ccOutFuncsRawMangle.add(name) }
        if (options.IsConstEvalEnabled() && options.commonPartCjos.isEmpty()) {
            try (recorder = ProfileRecorder("CHIR", "ConstEval")) {
                // Lowering records the first-run order independently of the runtime init guard.
                ArenaConstEval(diag, opts: options, is32BitPointer: options.target.Is32BitPointer())
                    .RunOnPackage(arena, ArrayList<BCHIR>(), initFuncs: Some(arena.initFuncsForConstVar.toArray()))
            }
        }
        ArenaReplaceSrcCodeImportedVal().Run(arena, uselessClasses: closure.uselessClasses.toArray(),
            uselessLambda: closure.uselessLambdas.toArray())
        if (!ArenaAnnotationChecker(arena, diag).Run()) { return None }
        if (options.IsSancovOptionEnabled()) {
            try (recorder = ProfileRecorder("CHIR", "Sanitizer Coverage")) {
                if (!ArenaSanitizerCoverage(options).RunOnPackage(arena, diag)) { return None }
            }
        }
        ArenaEraseDebugExpr().RunOnPackage(arena, jobs: jobs)
        ArenaCFFIFuncWrapper().RunOnPackage(arena)
        SyncArenaDeclarationsToColdPackage(arena, cold, builder)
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
                gim: instance.gim,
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

    public func Run(): Option<RealCHIRPackage> {
        if (!TranslateToCHIR()) {
            return None
        }
        ClearASTResources()
        let lowered = chirPkg.getOrThrow()
        // C++: CHIR/CHIR.cpp:1133-1140 ToCHIR::Run.
        if (instance.invocation.globalOptions.outputMode == OutputMode.CHIR) {
            EmitCHIR(outputPath, lowered, ToCHIRPhase.RAW, instance.invocation.globalOptions.NeedDumpCHIR())
            return Some(lowered)
        }
        var pluginPackage = lowered
        if (!PerformPlugin(pluginPackage, srcCodeImportedFuncs, srcCodeImportedVars, initFuncsForConstVar)) {
            return None
        }
        // C++: CHIR/CHIR.cpp:1142-1147. Plugin first; Canonicalization is the next step.
        pluginPackage = chirPkg.getOrThrow()
        Canonicalization()
        if (instance.invocation.globalOptions.emitCHIRPhase == CandidateEmitCHIRPhase.RAW) {
            EmitCHIR(outputPath, pluginPackage, ToCHIRPhase.RAW,
                instance.invocation.globalOptions.NeedDumpCHIR())
            return Some(pluginPackage)
        }
        var rulesPassed = true
        try (recorder = ProfileRecorder("CHIR", "RulesChecking")) {
            rulesPassed = RulesChecking(pluginPackage, builder, instance.invocation.globalOptions,
                instance.diag.AsBasicDiagnosticEngine(), effectMap, maybeUnreachable)
        }
        if (!rulesPassed) {
            return None
        }
        RunOptimizationPass(pluginPackage)
        let closure = ClosureConversion(builder, opts: instance.invocation.globalOptions,
            srcCodeImportedFuncs: srcCodeImportedFuncs)
        try (recorder = ProfileRecorder("CHIR", "ClosureConversion")) {
            closure.RunOnPackage(pluginPackage)
        }
        // C++: CHIR/CHIR.cpp:253-255.
        ccOutFuncsRawMangle.clear()
        for (rawMangledName in closure.GetCCOutFuncsRawMangle()) {
            ccOutFuncsRawMangle.add(rawMangledName)
        }
        // C++: CHIR/CHIR.cpp:255 ToCHIR::DoClosureConversion.
        DumpCHIRToFile("ClosureConversion")
        var constEvalPassed = true
        try (recorder = ProfileRecorder("CHIR", "ConstEval")) {
            constEvalPassed = RunConstantEvaluation(pluginPackage, builder,
                instance.diag.AsBasicDiagnosticEngine(), instance.invocation.globalOptions, initFuncsForConstVar)
        }
        if (!constEvalPassed) {
            return None
        }
        ReplaceSrcCodeImportedVal(pluginPackage).Run(srcCodeImportedFuncs, srcCodeImportedVars,
            closure.GetUselessClassDef(), closure.GetUselessLambda())
        // C++: CHIR/CHIR.cpp:1178-1181.
        if (!AnnotationChecker(pluginPackage, instance.diag.AsBasicDiagnosticEngine()).Run()) {
            return None
        }
        // C++: CHIR/CHIR.cpp:1183.
        RunSanitizerCoverage()
        if (instance.invocation.globalOptions.enIncrementalCompilation) {
            UpdateEffectMapToString(effectMap, strEffectMap)
        }
        EraseDebugExpr()
        CFFIFuncWrapper()
        if (instance.invocation.globalOptions.NeedDumpCHIRToScreen()) {
            ChirCHIRPrinter.PrintPackage(pluginPackage)
        }
        if (instance.invocation.globalOptions.emitCHIRPhase == CandidateEmitCHIRPhase.OPT) {
            EmitCHIR(outputPath, pluginPackage, ToCHIRPhase.OPT,
                instance.invocation.globalOptions.NeedDumpCHIR())
        } else if (instance.invocation.globalOptions.saveTemps) {
            let tempFileInfo = TempFileManager.Instance().CreateNewFileInfo(
                TempFileInfo(fileName: pluginPackage.GetName()), TempFileKind.O_CHIR)
            CHIRSerializer.Serialize(pluginPackage, tempFileInfo.filePath, ToCHIRPhase.OPT)
        }
        builder.MergeAllocatedInstance()
        return Some(pluginPackage)
    }

    // C++: CHIR/CHIR.cpp:1254-1279 ToCHIR::PerformPlugin.
    private func PerformPlugin(
        currentPackage: RealCHIRPackage,
        srcCodeImportedFuncs: ArrayList<ChirFunction>,
        srcCodeImportedVars: ArrayList<ChirGlobalVar>,
        initFuncsForConstVar: ArrayList<ChirFunction>
    ): Bool {
        if (instance.invocation.globalOptions.pluginPaths.isEmpty()) {
            return true
        }
        // C++ declares `succeed` beside the recorder as two plain locals
        // (CHIR.cpp:1254-1279), so the recorder's lifetime is the function body and
        // the result outlives it. A try-with-resources expression is Unit-typed here,
        // so keeping the result inside the block leaves this Bool function with no
        // Bool to return. Same order as C++: declare, run the block, return after it.
        var succeed = true
        try (recorder = ProfileRecorder("CHIR", "PerformPlugin")) {
            try {
                if (instance.metaTransformPluginBuilder.IsCppPlugin()) {
                    succeed = TryRunCHIRMetaTransforms(instance.metaTransformPluginBuilder, builder, currentPackage)
                } else {
                    succeed = ExecuteCjPlugins(currentPackage, srcCodeImportedFuncs, srcCodeImportedVars,
                        initFuncsForConstVar)
                }
            } catch (e: Exception) {
                succeed = false
            }
            if (!succeed) {
                instance.diag.DiagnoseRefactor(DiagKindRefactor.plugin_throws_exception, DEFAULT_POSITION)
            } else {
                DumpCHIRToFile("PLUGIN")
            }
        }
        return succeed
    }

    // C++: CHIR/CHIR.cpp:1283-1316 ToCHIR::Canonicalization.
    private func Canonicalization(): Unit {
        try (recorder = ProfileRecorder("CHIR", "Canonicalization")) {
            try (tempRecorder = ProfileRecorder("Canonicalization", "GenerateVTable")) {
                let current = chirPkg.getOrThrow()
                let allDefs = current.GetAllCustomTypeDef()
                let generator = GenerateVTable(current, allDefs, builder,
                    instance.invocation.globalOptions, "GenerateVTable")
                generator.CreateVTable()
                generator.UpdateOperatorVirFunc()
                generator.CreateVirtualFuncWrapper(instance.kind, instance.cachedInfo,
                    curVirtFuncWrapDep, delVirtFuncWrapForIncr)
                generator.SetSrcFuncType()
                generator.CreateMutFuncWrapper()
                generator.UpdateFuncCall()
                DumpCHIRToFile("CreateVTable")
            }
            let current = chirPkg.getOrThrow()
            MarkClassHasInited(builder).RunOnPackage(current)
            UpdateMemberVarPath(builder).RunOnPackage(current)
            let _ = NoSideEffectMarker().RunOnPackage(current)
            let jobs = Int64(instance.invocation.globalOptions.GetJobs())
            BoxRecursionValueType(current, builder).Run(jobs: jobs)
            // Run region lowering whether or not --enable-local-mode is set, as upstream does
            // (src/CHIR/CHIR.cpp:1318 SetMemoryRegion @63bf237b): bodies deserialized from a std built with
            // --local-mode-api carry exclave/region constructs even when this package has none.
            SetMemRegion(builder).RunOnPackage(current, jobs: jobs)
            DumpCHIRToFile("SetMemoryRegion")
            builder.context.MergeTypes()
            DumpCHIRToFile("Canonicalization")
        }
    }

    // C++: CHIR/CHIR.cpp:1225-1251 ToCHIR::ExecuteCjPlugins.
    private func ExecuteCjPlugins(
        currentPackage: RealCHIRPackage,
        srcCodeImportedFuncs: ArrayList<ChirFunction>,
        srcCodeImportedVars: ArrayList<ChirGlobalVar>,
        initFuncsForConstVar: ArrayList<ChirFunction>
    ): Bool {
        var succeed = true
        // CHIR.cpp:1225-1251: the detached input outlives all four plugin steps.
        try (executePlugin = ExecutePlugin(builder)) {
            if (!executePlugin.SerializePackage(currentPackage)) {
                succeed = false
            }
            if (succeed && !executePlugin.Execute(instance.invocation.globalOptions.pluginPaths[0])) {
                succeed = false
            }
            if (succeed) {
                if (let Some(newPackage) <- executePlugin.DeserializePluginResult(
                    srcCodeImportedFuncs, srcCodeImportedVars, initFuncsForConstVar, maybeUnreachable)) {
                    chirPkg = Some(newPackage)
                } else {
                    succeed = false
                }
            }
            if (succeed && !executePlugin.FreeCachedData()) {
                succeed = false
            }
        }
        return succeed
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
        if (instance.realASTPkgs.size > 1) {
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

    // C++: CHIR/CHIR.cpp:589-598 ToCHIR::RunSanitizerCoverage.
    private func RunSanitizerCoverage(): Unit {
        let opts = instance.invocation.globalOptions
        if (!opts.IsSancovOptionEnabled()) {
            return
        }
        try (recorder = ProfileRecorder("CHIR", "Sanitizer Coverage")) {
            let sanCovOpt = SanitizerCoverage(opts, builder)
            let _ = sanCovOpt.RunOnPackage(chirPkg.getOrThrow(), instance.diag.AsBasicDiagnosticEngine(),
                opts.chirDebugOptimizer)
            DumpCHIRToFile("Sanitizer_Coverage")
        }
    }

    private func DumpCHIRToFile(suffix: String, needCheckFlag!: Bool = true): Unit {
        let opts = instance.invocation.globalOptions
        if (needCheckFlag && !opts.NeedDumpCHIRToFile()) {
            return
        }
        CJC_ASSERT(chirPkg.isSome())
        let currentPackage = chirPkg.getOrThrow()
        CJC_ASSERT(!CHIR_READABLE_FILE_EXTENSION.isEmpty())
        let extension = if (CHIR_READABLE_FILE_EXTENSION[0] == b'.') {
            CHIR_READABLE_FILE_EXTENSION[1..]
        } else {
            CHIR_READABLE_FILE_EXTENSION
        }
        if (!opts.computeAnnotationsDebug && isComputingAnnos) {
            return
        }
        var fileName = debugFileIndex.toString() + "_"
        debugFileIndex++
        if (isComputingAnnos) {
            fileName += "ComputeAnnotations_"
        }
        fileName += suffix + "." + extension
        let debugDir = if (FileUtil.IsDir(outputPath)) {
            FileUtil.JoinPath(outputPath, currentPackage.GetName() + "_CHIR")
        } else {
            FileUtil.GetFileBase(outputPath) + "_CHIR"
        }
        if (!ToCHIR.clearDumpDir) {
            if (FileUtil.FileExist(debugDir)) {
                FileUtil.RemoveDirectoryRecursively(debugDir)
            }
            ToCHIR.clearDumpDir = true
        }
        let fullPath = FileUtil.JoinPath(debugDir, fileName)
        if (!FileUtil.FileExist(fullPath)) {
            FileUtil.CreateDirs(fullPath)
        }
        ChirCHIRPrinter.PrintPackage(currentPackage, fullPath)
        if (suffix == "Broken_CHIR") {
            println("broken chir dump to file: " + fullPath)
        }
    }

    // C++ CHIR.cpp:416-427.
    private func RunArrayListConstStartOpt(currentPackage: RealCHIRPackage): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsCHIROptimizationLevelOverO2()) {
            return
        }
        try (recorder = ProfileRecorder("CHIR Opt", "ArrayListOpt")) {
            let functionInline = FunctionInline(builder, options.optimizationLevel, options.chirDebugOptimizer)
            let pass = ArrayListConstStartOpt(builder, functionInline)
            pass.RunOnPackage(currentPackage)
            MergeEffectMap(pass.GetEffectMap(), effectMap)
            DumpCHIRToFile("RunArrayListConstStartOpt")
        }
    }

    private func RunOptimizationPass(currentPackage: RealCHIRPackage): Unit {
        try (recorder = ProfileRecorder("CHIR", "CHIR Opt")) {
            let options = instance.invocation.globalOptions
            OptFuncRetType(currentPackage, builder).Unit2Void()
            RunArrayListConstStartOpt(currentPackage)
            if (options.IsCHIROptimizationLevelOverO2()) {
                UnitUnify(builder).RunOnPackage(currentPackage, isDebug: options.chirDebugOptimizer)
            }
            let devirtInfo = CollectDevirtualizationInfo(currentPackage)
            if (options.cjcjOptimization) {
                // The cjcj-only round runs after FaithfulAST2CHIR has materialized generic instances and before
                // FunctionInline can consume them. It reuses the official Devirtualization pipeline below.
                Devirtualization(currentPackage, devirtInfo, instantiatedOnly: true, inlineFrozen: false)
            }
            RunFunctionInline(currentPackage, devirtInfo)
            let arenaOpt = getVariable("CJCJ_CHIR_ARENA_OPT") == Some("1") && !options.chirDebugOptimizer
            let threadNum = Int64(options.GetJobs())
            let loads = options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_LOAD)
            // Upstream CHIR.cpp RedundantGetOrThrowElimination runs at CHIR O2 and above (cangjie_compiler
            // !2344); the historical opt-in flag still enables it at lower levels.
            let getOrThrow = options.enableChirRGetOrThrowE || options.IsCHIROptimizationLevelOverO2()
            if (arenaOpt) {
                let split = loads && getOrThrow && options.NeedDumpCHIRToFile()
                ChirArenaMaterializer.RunOnPackage(currentPackage, builder, threadNum,
                    loads: loads, getOrThrow: getOrThrow && !split)
                if (loads) { DumpCHIRToFile("RedundantLoadElimination") }
                if (split) {
                    ChirArenaMaterializer.RunOnPackage(currentPackage, builder, threadNum, getOrThrow: true)
                }
            } else {
                if (loads) {
                    try (timer = ProfileRecorder("CHIR Opt", "RedundantLoadElimination")) {
                        RedundantLoadElimination().RunOnPackage(currentPackage, isDebug: options.chirDebugOptimizer,
                            threadNum: threadNum)
                    }
                    DumpCHIRToFile("RedundantLoadElimination")
                }
                if (getOrThrow) {
                    try (timer = ProfileRecorder("CHIR Opt", "RedundantGetOrThrowElimination")) {
                        RedundantGetOrThrowElimination(builder).RunOnPackage(currentPackage,
                            isDebug: options.chirDebugOptimizer, threadNum: threadNum)
                    }
                }
            }
            RunRangePropagation(currentPackage)
            if (options.IsCHIROptimizationLevelOverO2()) {
                if (arenaOpt) {
                    ChirArenaMaterializer.RunOnPackage(currentPackage, builder, threadNum, allocates: true)
                } else {
                    try (timer = ProfileRecorder("CHIR Opt", "UselessAllocateElimination")) {
                        UselessAllocateElimination.RunOnPackage(currentPackage, isDebug: options.chirDebugOptimizer,
                            threadNum: threadNum, builder: Some(builder))
                    }
                }
            }
            Devirtualization(currentPackage, devirtInfo)
            RunArrayLambdaOpt(currentPackage)
            if (options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_FUTURE)) {
                RedundantFutureRemoval(builder, currentPackage, isDebug: options.chirDebugOptimizer).RunOnPackage(
                    threadNum: Int64(options.GetJobs()))
                DumpCHIRToFile("RedundantFutureOpt")
            }
            if (options.IsCHIROptimizationLevelOverO2() && !options.interpFullBchir) {
                GetRefToArrayElem.RunOnPackage(currentPackage, builder,
                    threadNum: if (options.chirDebugOptimizer) { 1 } else { Int64(options.GetJobs()) })
            }
        }
    }

    private func RunArrayLambdaOpt(currentPackage: RealCHIRPackage): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsOptimizationExisted(OptimizationFlag.ARRAY_LAMBDA_OPT)) {
            return
        }
        try (recorder = ProfileRecorder("CHIR Opt", "ArrayLambdaOpt")) {
            ArrayLambdaOpt(builder).RunOnPackage(currentPackage, options.chirDebugOptimizer)
            DumpCHIRToFile("ArrayLambdaOpt")
        }
    }

    // C++ CHIR.cpp:349-386.
    private func Devirtualization(currentPackage: RealCHIRPackage, devirtInfo: DevirtualizationInfo,
        instantiatedOnly!: Bool = false, inlineFrozen!: Bool = true): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsOptimizationExisted(OptimizationFlag.DEVIRTUALIZATION) ||
            options.enIncrementalCompilation) {
            return
        }
        try (recorder = ProfileRecorder("CHIR Opt", "Devirtualization")) {
            ReturnTypeMapCollector(currentPackage).Collect(devirtInfo.returnTypeMap)
            for ((key, value) in ConstMemberVarCollector(currentPackage).CollectConstMemberVarType()) {
                devirtInfo.constMemberTypeMap[key] = value
            }
            let funcs = ArrayList<ChirFunction>()
            for (fn in ChirDevirtualization.CollectContainInvokeExprFuncs(currentPackage)) {
                let parentInstantiated = if (let Some(parent) <- fn.GetParentCustomTypeDef()) {
                    parent.TestAttr(ChirAttribute.GENERIC_INSTANTIATED)
                } else {
                    false
                }
                if (!instantiatedOnly || fn.TestAttr(ChirAttribute.GENERIC_INSTANTIATED) || parentInstantiated) {
                    funcs.add(fn)
                }
            }
            if (funcs.isEmpty()) {
                return
            }
            let threadNum = if (options.chirDebugOptimizer) { 1 } else { Int64(options.GetJobs()) }
            let typeAnalysisGlobals = ValueAnalysisGlobals<TypeValueDomain, FullStatePool<TypeValueDomain>>()
            let typeAnalysisWrapper = AnalysisWrapper<TypeAnalysis, TypeDomain>(builder,
                { analysisPackage: RealCHIRPackage, analysisBuilder: ChirBuilder =>
                    TypeAnalysis.InitialiseLetGVState(analysisPackage, analysisBuilder, typeAnalysisGlobals,
                        { globalVar => TypeAnalysis.IsTrackedGV(globalVar) })
                })
            let devirt = ChirDevirtualization(typeAnalysisWrapper, devirtInfo, builder, currentPackage, options)
            if (instantiatedOnly) {
                TypeAnalysis.InitialiseLetGVState(currentPackage, builder, typeAnalysisGlobals,
                    { globalVar => TypeAnalysis.IsTrackedGV(globalVar) })
                devirt.AnalyzeInstantiated(funcs, threadNum, typeAnalysisGlobals)
            } else {
                typeAnalysisWrapper.RunOnPackage(currentPackage, options.chirDebugOptimizer, threadNum,
                    { fn: ChirFunction, analysisBuilder: ChirBuilder, isDebug: Bool =>
                        TypeAnalysis(fn, analysisBuilder, isDebug, devirtInfo, globalValues: typeAnalysisGlobals)
                    })
            }
            devirt.RunOnFuncs(funcs, jobs: threadNum)
            if (!devirt.GetFrozenInstFuns().isEmpty()) {
                let frozenFuncs = devirt.GetFrozenInstFuns()
                for (fn in frozenFuncs) {
                    let result = typeAnalysisWrapper.RunOnFunc(fn, options.chirDebugOptimizer,
                        { frozenFn: ChirFunction, analysisBuilder: ChirBuilder, isDebug: Bool =>
                            TypeAnalysis(frozenFn, analysisBuilder, isDebug, devirtInfo, globalValues: typeAnalysisGlobals)
                        })
                    devirt.AppendFrozenFuncState(fn, result)
                }
                devirt.RunOnFuncs(frozenFuncs)
                if (inlineFrozen) {
                    let pass = FunctionInline(builder, options.optimizationLevel, options.chirDebugOptimizer)
                    for (fn in frozenFuncs) {
                        pass.Run(fn)
                    }
                }
            }
            DumpCHIRToFile("Devirtualization")
        }
    }

    // C++ CHIR.cpp:525-570.
    private func RunRangePropagation(currentPackage: RealCHIRPackage): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsCHIROptimizationLevelOverO2()) {
            return
        }
        try (recorder = ProfileRecorder("CHIR Opt", "Range Propagation")) {
            let rangeStateGlobals = ValueAnalysisGlobals<RangeValueDomain, RangeStatePool>()
            let rangeAnalysisWrapper = AnalysisWrapper<RangeAnalysis, RangeDomain>(builder,
                { analysisPackage: RealCHIRPackage, analysisBuilder: ChirBuilder =>
                    RangeAnalysis.InitialiseLetGVState(analysisPackage, analysisBuilder, rangeStateGlobals,
                        { globalVar => IsTrackedGVForRangeAnalysis(globalVar) })
                })
            let threadNum = if (options.chirDebugOptimizer) { 1 } else { Int64(options.GetJobs()) }
            rangeAnalysisWrapper.RunOnPackage(currentPackage, options.chirDebugOptimizer, threadNum,
                { funcValue: ChirFunction, analysisBuilder: ChirBuilder, isDebug: Bool =>
                    RangeAnalysis(funcValue, analysisBuilder, instance.diag.AsBasicDiagnosticEngine(),
                        isDebug: isDebug, globalValues: rangeStateGlobals)
                })
            let dce = DeadCodeElimination(builder, instance.diag.AsBasicDiagnosticEngine(), currentPackage)
            if (threadNum == 1) {
                let rangePropagation = RangePropagation(builder, rangeAnalysisWrapper,
                    instance.diag.AsBasicDiagnosticEngine(), options.enIncrementalCompilation)
                rangePropagation.RunOnPackage(currentPackage, options.chirDebugOptimizer)
                MergeEffectMap(rangePropagation.GetEffectMap(), effectMap)
                dce.UnreachableBlockElimination(rangePropagation.GetFuncsNeedRemoveBlocks(),
                    isDebug: options.chirDebugOptimizer)
            } else {
                let globalFuncs = currentPackage.GetGlobalFuncsWithBody()
                let runs = ParallelForPropagation<RangePropagation>(globalFuncs, builder, threadNum,
                    { funcValue: ChirFunction, workerBuilder: ChirBuilder =>
                        let rangePropagation = RangePropagation(workerBuilder, rangeAnalysisWrapper,
                            instance.diag.AsBasicDiagnosticEngine(), options.enIncrementalCompilation,
                            deferredReports: true)
                        rangePropagation.RunOnFunc(funcValue, options.chirDebugOptimizer)
                        rangePropagation
                    })
                for (rangePropagation in runs) {
                    rangePropagation.FlushReports()
                    MergeEffectMap(rangePropagation.GetEffectMap(), effectMap)
                    dce.UnreachableBlockElimination(rangePropagation.GetFuncsNeedRemoveBlocks(),
                        isDebug: options.chirDebugOptimizer)
                }
                builder.context.MergeTypes()
            }
            DumpCHIRToFile("RangePropagation")
        }
        RunMergingBlocks(currentPackage, "CHIR Opt", "MergingBlockAfterRangeAnalysis")
    }

    private func CollectDevirtualizationInfo(currentPackage: RealCHIRPackage): DevirtualizationInfo {
        var result: Option<DevirtualizationInfo> = None
        try (recorder = ProfileRecorder("CHIR Opt", "Collect Devirt Info")) {
            let options = instance.invocation.globalOptions
            let devirtInfo = DevirtualizationInfo(currentPackage)
            if (options.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING) ||
                (options.IsOptimizationExisted(OptimizationFlag.DEVIRTUALIZATION) &&
                    !options.enIncrementalCompilation)) {
                devirtInfo.Collect()
            }
            result = devirtInfo
        }
        return result.getOrThrow()
    }

    private func RunFunctionInline(currentPackage: RealCHIRPackage, _: DevirtualizationInfo): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            return
        }
        try (recorder = ProfileRecorder("CHIR Opt", "FunctionInline")) {
            let callGraphAnalysis = CallGraphAnalysis(currentPackage)
            callGraphAnalysis.DoCallGraphAnalysis(options.chirDebugOptimizer)
            let pass = FunctionInline(builder, options.optimizationLevel, options.chirDebugOptimizer)
            for (functionOption in callGraphAnalysis.postOrderSCCFunctionlist) {
                if (let Some(fn) <- functionOption) {
                    if (fn.GetSrcCodeIdentifier() == "$toAny" ||
                        fn.GetFuncKind() == ChirFuncKind.ANNOFACTORY_FUNC) {
                        continue
                    }
                    pass.Run(fn)
                }
            }
            MergeEffectMap(pass.GetEffectMap(), effectMap)
            builder.context.MergeTypes()
            DumpCHIRToFile("FunctionInline")
        }
        RunMergingBlocks(currentPackage, "CHIR Opt", "MergingBlockAfterInline")
        UselessFuncElimination(currentPackage, "CHIR Opt")
    }

    private func RunMergingBlocks(currentPackage: RealCHIRPackage, firstName: String, secondName: String): Unit {
        try (recorder = ProfileRecorder(firstName, secondName)) {
            let options = instance.invocation.globalOptions
            MergeBlocks().RunOnPackage(currentPackage, builder, enableCompileDebug: options.enableCompileDebug,
                enableCoverage: options.enableCoverage, threadNum: Int64(options.GetJobs()))
            DumpCHIRToFile(secondName)
        }
    }

    private func UselessFuncElimination(currentPackage: RealCHIRPackage, passName: String): Unit {
        let options = instance.invocation.globalOptions
        if (!options.IsCHIROptimizationLevelOverO2() || options.enableCoverage ||
            options.enIncrementalCompilation || currentPackage.GetName() == REFLECT_PACKAGE_NAME) {
            return
        }
        try (recorder = ProfileRecorder(passName, "UselessFuncElimination")) {
            DeadCodeElimination(builder, instance.diag.AsBasicDiagnosticEngine(), currentPackage)
                .UselessFuncElimination(currentPackage, options)
            DumpCHIRToFile("UselessFuncElimination")
        }
    }

    private func EraseDebugExpr(): Unit {
        try (recorder = ProfileRecorder("CHIR", "EraseUselessDebugExpr")) {
            for (`func` in chirPkg.getOrThrow().GetGlobalFuncsWithBody()) {
                for (block in `func`.GetBody().getOrThrow().GetBlocks()) {
                    for (expr in block.GetExpressions()) {
                        if (expr.GetExprKind() == ChirExprKind.DEBUGEXPR &&
                            (expr.GetOperand(0).IsGlobal() || expr.GetOperand(0).IsCompileTimeValue())) {
                            expr.RemoveSelfFromBlock()
                        }
                    }
                }
            }
            DumpCHIRToFile("EraseUselessDebugExpr")
        }
    }

    private func CFFIFuncWrapper(): Unit {
        try (recorder = ProfileRecorder("CHIR", "CFFIFuncWrapper")) {
            let currentPackage = chirPkg.getOrThrow()
            let cfuncs = ArrayList<ChirFunction>()
            let foreignFuncs = ArrayList<ChirFunction>()
            for (curFunc in currentPackage.GetGlobalFuncsWithBody()) {
                if (curFunc.GetType().getOrThrow().IsCFunc()) {
                    cfuncs.add(curFunc)
                }
            }
            for (foreignFunc in currentPackage.GetGlobalFuncsWithoutBody()) {
                if (foreignFunc.GetType().getOrThrow().IsCFunc()) {
                    CJC_ASSERT(foreignFunc.IsImportedFunc())
                    foreignFuncs.add(foreignFunc)
                }
            }
            for (curFunc in cfuncs) {
                if (curFunc.GetLinkTypeInfo() != BasicLinkage.EXTERNAL) {
                    if (!IsAllApply(curFunc)) {
                        let (wrapperFunc, res) = DoCFFIFuncWrapper(curFunc, false, isExternal: false)
                        ReplaceUsesWithWrapper(curFunc, res, wrapperFunc)
                    }
                    continue
                }
                let (wrapperFunc, res) = DoCFFIFuncWrapper(curFunc, false)
                if (!IsAllApply(curFunc)) {
                    ReplaceUsesWithWrapper(curFunc, res, wrapperFunc)
                }
            }
            for (curFunc in foreignFuncs) {
                if (curFunc.GetLinkTypeInfo() != BasicLinkage.EXTERNAL) {
                    continue
                }
                let isForeign = curFunc.TestAttr(ChirAttribute.FOREIGN)
                let (wrapperFunc, res) = DoCFFIFuncWrapper(curFunc, isForeign)
                let funcPkgName = if (curFunc.GetPackageName().isEmpty()) {
                    currentPackage.GetName()
                } else {
                    curFunc.GetPackageName()
                }
                if (funcPkgName != currentPackage.GetName()) {
                    ReplaceUsesWithWrapper(curFunc, res, wrapperFunc, isForeign: true)
                }
            }
            DumpCHIRToFile("CFFIFuncWrapper")
        }
    }
    private func DoCFFIFuncWrapper(curFunc: ChirFunction, isForeign: Bool,
        isExternal!: Bool = true): (ChirValue, Option<ChirApply>) {
        let currentPackage = chirPkg.getOrThrow()
        var ident = curFunc.GetSrcCodeIdentifier()
        if (curFunc.IsLambda()) {
            ident = curFunc.GetIdentifierWithoutPrefix()
            if (let Some(pos) <- ident.indexOf(CFFI_FUNC_SUFFIX)) {
                ident = ident[0..pos] + ident[pos + CFFI_FUNC_SUFFIX.size..]
            }
        }
        let funcPkgName = if (curFunc.GetPackageName().isEmpty()) {
            currentPackage.GetName()
        } else {
            curFunc.GetPackageName()
        }
        if (isForeign || (curFunc.TestAttr(ChirAttribute.PRIVATE) && isExternal)) {
            ident = funcPkgName + ":" + ident
        }
        if (funcPkgName != currentPackage.GetName()) {
            let wrapperFunc = builder.CreateFunction(curFunc.GetFuncType().getOrThrow(), ident,
                srcCodeIdentifier: ident, rawMangledName: "", packageName: funcPkgName,
                genericTypeParams: curFunc.GetGenericTypeParams())
            wrapperFunc.EnableAttr(ChirAttribute.IMPORTED)
            wrapperFunc.SetCFFIWrapper(true)
            return (wrapperFunc, None)
        }
        let wrapperFunc = builder.CreateFunction(curFunc.GetFuncType().getOrThrow(), ident,
            srcCodeIdentifier: ident, rawMangledName: "", packageName: funcPkgName)
        wrapperFunc.SetDebugLocation(curFunc.GetDebugLocation())
        wrapperFunc.SetFuncKind(curFunc.GetFuncKind())
        if (wrapperFunc.IsLambda()) {
            let originalLambdaInfo = ChirFuncSigInfo(curFunc.GetOriginalLambdaType().getOrThrow(),
                funcName: curFunc.GetSrcCodeIdentifier(), genericTypeParams: curFunc.GetGenericTypeParams())
            wrapperFunc.SetOriginalLambdaInfo(originalLambdaInfo)
        }
        let body = builder.CreateBlockGroup(wrapperFunc)
        wrapperFunc.SetCFFIWrapper(true)
        curFunc.EnableAttr(ChirAttribute.NO_INLINE)
        curFunc.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        wrapperFunc.InitBody(body)
        wrapperFunc.EnableAttr(ChirAttribute.COMPILER_ADD)
        let linkage = if (isExternal) { BasicLinkage.EXTERNAL } else { BasicLinkage.INTERNAL }
        wrapperFunc.SetLinkTypeInfo(linkage)
        let args = ArrayList<ChirValue>()
        let curFuncType = curFunc.GetFuncType().getOrThrow()
        for (paramTy in curFuncType.GetParamTypes()) {
            builder.CreateParameter(paramTy, CHIR_INVALID_LOCATION, wrapperFunc)
        }
        for (item in wrapperFunc.GetParams()) {
            args.add(item)
        }
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let retType = curFunc.GetReturnType().getOrThrow()
        let res = builder.CreateApply(retType, curFunc, ChirFuncCallContext(args: args), entry)
        entry.AppendExpression(res)
        res.SetDebugLocation(curFunc.GetDebugLocation())
        let retAlloc = builder.CreateAllocate(builder.context.GetRefTy(retType), retType, entry)
        entry.AppendExpression(retAlloc)
        retAlloc.SetDebugLocation(ChirDebugLocation())
        wrapperFunc.SetReturnValue(retAlloc.GetResult().getOrThrow())
        let createdStore962 = builder.CreateStore(res.GetResult().getOrThrow(), retAlloc.GetResult().getOrThrow(), entry)
        entry.AppendExpression(createdStore962)
        let createdExit963 = builder.CreateExit(None, entry)
        entry.AppendExpression(createdExit963)
        return (wrapperFunc, Some(res))
    }

    private func IsAllApply(curFunc: ChirFunction): Bool {
        let users = curFunc.GetUsers()
        var index: Int64 = 0
        while (index < users.size) {
            if (users[index].GetExprKind() != ChirExprKind.APPLY &&
                users[index].GetExprKind() != ChirExprKind.TRY_APPLY) {
                return false
            }
            if (users[index].GetExprKind() == ChirExprKind.APPLY) {
                let applyNode = (users[index] as ChirApply).getOrThrow()
                if (!refEq(applyNode.GetCallee(), curFunc)) {
                    return false
                }
            }
            if (users[index].GetExprKind() == ChirExprKind.TRY_APPLY) {
                let applyNode = (users[index] as ChirTryApply).getOrThrow()
                if (!refEq(applyNode.GetCallee(), curFunc)) {
                    return false
                }
            }
            index++
        }
        return true
    }
}

private func RunArenaOptimization(arena: ChirArenaPackage, small: ArenaSmallOpts, options: GlobalOptions,
    diag: BasicDiagnosticEngine, jobs: Int64, mergeBlocks: Bool, eliminateFunctions: Bool): Bool {
    let optimize = options.IsCHIROptimizationLevelOverO2()
    let devirtualize = options.IsOptimizationExisted(OptimizationFlag.DEVIRTUALIZATION)
    small.RunUnit2Void()
    if (optimize) {
        small.RunArrayListOpt()
        small.RunUnitUnify()
    }
    if (devirtualize && options.cjcjOptimization) { ArenaDevirtualization.RunOnPackage(arena) }
    if (options.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
        ArenaFunctionInline(arena, policy: ArenaInlinePolicy(optimizationLevel: options.optimizationLevel)).RunOnPackage()
        if (mergeBlocks) { small.RunMergeBlocks() }
        if (eliminateFunctions) { small.RunUselessFuncElimination() }
    }
    let loads = options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_LOAD)
    let getOrThrow = options.enableChirRGetOrThrowE || optimize
    if (loads || getOrThrow) {
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: loads, getOrThrow: getOrThrow, allocates: false)
    }
    if (optimize) {
        let targetPtrBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
        ArenaRangePropagation.RunOnPackage(arena, jobs, targetPtrBits: targetPtrBits, diag: Some(diag))
        if (diag.GetErrorCount() != 0) { return false }
        if (mergeBlocks) { small.RunMergeBlocks() }
        ArenaLocalOptRunner.RunOnPackage(arena, jobs, loads: false, getOrThrow: false, allocates: true)
    }
    if (devirtualize) { ArenaDevirtualization.RunOnPackage(arena) }
    if (options.IsOptimizationExisted(OptimizationFlag.ARRAY_LAMBDA_OPT)) { small.RunArrayLambdaOpt() }
    if (options.IsOptimizationExisted(OptimizationFlag.REDUNDANT_FUTURE)) { small.RunRedundantFutureOpt() }
    if (optimize && !options.interpFullBchir) { small.RunGetRefToArrayElem() }
    return true
}

private func RulesChecking(pkg: RealCHIRPackage, builder: ChirBuilder, options: GlobalOptions,
    diag: BasicDiagnosticEngine, effectMap: ChirOptEffectCHIRMap,
    maybeUnreachable: HashMap<ChirBlock, ChirExpression>): Bool {
    DeadCodeElimination(builder, diag, pkg).UnreachableBlockWarningReporter(pkg,
        Int64(options.GetJobs()), maybeUnreachable)
    UnreachableBlockAnalysis(diag, pkg).RunOnPackage(Int64(options.GetJobs()))
    DeadCodeElimination(builder).ClearUnreachableMarkBlock(pkg)
    MergeBlocks().RunOnPackage(pkg, builder, enableCompileDebug: options.enableCompileDebug,
        enableCoverage: options.enableCoverage, threadNum: Int64(options.GetJobs()))
    DeadCodeElimination(builder).NothingTypeExprElimination(pkg, isDebug: options.chirDebugOptimizer,
        jobs: Int64(options.GetJobs()))
    let wrapper = ConstAnalysisWrapper(builder,
        deferredReports: options.GetJobs() > 1 && !options.chirDebugOptimizer)
    // C++ CHIR.cpp:475-480 ToCHIR::RunConstantAnalysis.
    wrapper.RunOnPackage(pkg, diag, Int64(options.GetJobs()), isDebug: options.chirDebugOptimizer)
    if (!RunVarInitChecking(pkg, diag, options.GetJobs())) {
        return false
    }
    UnreachableBranchCheck(wrapper, diag, pkg.GetName()).RunOnPackage(pkg,
        if (options.chirDebugOptimizer) { 1 } else { Int64(options.GetJobs()) })
    wrapper.FlushReports()
    ClearMatchMetadata(pkg, builder, Int64(options.GetJobs()))
    DeadCodeElimination(builder).UnreachableBlockEliminationForPackage(pkg, isDebug: options.chirDebugOptimizer,
        jobs: Int64(options.GetJobs()))
    MergeBlocks().RunOnPackage(pkg, builder, enableCompileDebug: options.enableCompileDebug,
        enableCoverage: options.enableCoverage, threadNum: Int64(options.GetJobs()))
    if (ShouldReportUnusedCodeWarnings()) {
        DeadCodeElimination(builder, diag, pkg).ReportUnusedCode(pkg, options)
    }
    if (options.IsCHIROptimizationLevelOverO2() && !options.enableCoverage &&
        !options.enIncrementalCompilation && pkg.GetName() != REFLECT_PACKAGE_NAME) {
        DeadCodeElimination(builder, diag, pkg).UselessFuncElimination(pkg, options)
    }
    if (options.IsCHIROptimizationLevelOverO2()) {
        DeadCodeElimination(builder).RunOnPackage(pkg, jobs: Int64(options.GetJobs()))
    }
    RunConstantPropagation(pkg, builder, options, wrapper, effectMap)
    return diag.GetErrorCount() == 0
}

// C++ CHIR.cpp:481-519 ToCHIR::RunConstantPropagation.
private func RunConstantPropagation(pkg: RealCHIRPackage, builder: ChirBuilder, options: GlobalOptions,
    wrapper: ConstAnalysisWrapper, effectMap: ChirOptEffectCHIRMap): Unit {
    let threadNum = if (options.chirDebugOptimizer) { 1 } else { Int64(options.GetJobs()) }
    let dce = DeadCodeElimination(builder)
    if (threadNum == 1) {
        let cp = ConstPropagation(builder: Some(builder), wrapper: wrapper, opts: options)
        cp.RunOnPackage(pkg, isDebug: options.chirDebugOptimizer, isCJLint: false)
        wrapper.FlushReports()
        MergeEffectMap(cp.GetEffectMap(), effectMap)
        dce.UnreachableBlockElimination(cp.GetFuncsNeedRemoveBlocks(),
            isDebug: options.chirDebugOptimizer)
    } else {
        let globalFuncs = pkg.GetGlobalFuncsWithBody()
        let runs = ParallelForPropagation<ConstPropagation>(globalFuncs, builder, threadNum,
            { funcValue: ChirFunction, workerBuilder: ChirBuilder =>
                let cp = ConstPropagation(builder: Some(workerBuilder), wrapper: wrapper, opts: options)
                cp.RunOnFunc(funcValue, isDebug: options.chirDebugOptimizer, isCJLint: false)
                cp
            })
        wrapper.FlushReports()
        for (cp in runs) {
            MergeEffectMap(cp.GetEffectMap(), effectMap)
            dce.UnreachableBlockElimination(cp.GetFuncsNeedRemoveBlocks(),
                isDebug: options.chirDebugOptimizer)
        }
        builder.context.MergeTypes()
    }
}

private func RunVarInitChecking(pkg: RealCHIRPackage, diag: BasicDiagnosticEngine, jobs: UInt64): Bool {
    let vic = VarInitCheck(diag)
    let _ = vic.RunOnPackage(pkg, threadNum: Int64(jobs))
    return diag.GetErrorCount() == 0
}

private func RunConstantEvaluation(pkg: RealCHIRPackage, builder: ChirBuilder, diag: BasicDiagnosticEngine,
    options: GlobalOptions, initFuncsForConstVar: ArrayList<ChirFunction>): Bool {
    if (!options.IsConstEvalEnabled() || options.enIncrementalCompilation || !options.commonPartCjos.isEmpty()) {
        return true
    }
    let bchirPackages = ArrayList<BCHIR>()
    ConstEvalPass(builder, diag, opts: options).RunOnPackage(pkg, initFuncsForConstVar, bchirPackages)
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
    let codegenData = CodegenCHIRData(data.GetRealCHIRContext(), realPackage)
    let diag = instance.diag.AsBasicDiagnosticEngine()
    let noHeapAllocChecker = NoHeapAllocChecker(diag)
    let noWriteBarrierRecChecker = NoWriteBarrierRecChecker(diag)
    let arenaPackage = data.GetArenaPackage()
    let checks: (Option<ArenaNoHeapAllocChecker>, Option<ArenaNoWriteBarrierRecChecker>) =
        if (let Some(arena) <- arenaPackage) {
            let heap = ArenaNoHeapAllocChecker(diag)
            let barrier = ArenaNoWriteBarrierRecChecker(diag)
            heap.RunOnPackage(arena)
            barrier.RunOnPackage(arena)
            (Some(heap), Some(barrier))
        } else {
            noHeapAllocChecker.RunOnPackage(realPackage)
            noWriteBarrierRecChecker.RunOnPackage(realPackage)
            (None, None)
        }
    let (arenaNoHeapAllocChecker, arenaNoWriteBarrierRecChecker) = checks
    // CodeGen checks the target at the operation that needs local mode support.
    let localLoweringChecker = LocalLoweringTargetChecker(instance.invocation.globalOptions.SupportsLocalModeLowering())
    let generated = GenWithLocalLoweringDiagnostics(instance.diag, localLoweringChecker, { =>
        let codegenArena: Option<ChirArenaPackage> = if (arenaPackage.isSome()) {
            arenaPackage
        } else if (getVariable("CJCJ_CHIR_ARENA_CODEGEN") == Some("1")) {
            Some(ChirArenaPackage.BuildFromLegacyPackage(realPackage))
        } else { None }
        CodegenGenPackageModules(codegenData, codegenOptions, enableIncrement,
            noHeapAllocChecker, noWriteBarrierRecChecker, cachedMangleMap: cachedMangleMap,
            localLoweringChecker: localLoweringChecker, arenaPackage: codegenArena,
            arenaNoHeapAllocChecker: arenaNoHeapAllocChecker, arenaNoWriteBarrierRecChecker: arenaNoWriteBarrierRecChecker)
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
        if (instance.diag.GetErrorCount() != 0) {
            return false
        }
        let recorder = ProfileRecorder("CodeGen", "Save bc file")
        try {
            if (!compilingMultiplePackages && llvmModules.size > 1 && let Some(ready) <- options.bitcodeReady) {
                // Start each backend job as soon as its bitcode is written.
                // Generation has already returned and released its CHIR roots.
                for (index in 0..llvmModules.size) {
                    let path = GenerateBCFilePathAndUpdateToInvocation(
                        options, TempFileKind.T_BC, fullPackageName, index.toString())
                    if (path.isEmpty()) { return false }
                    if (!SavePackageModule(llvmModules[index], path)) {
                        eprintln("error: failed to write LLVM bitcode file: " + path)
                        return false
                    }
                    if (!ready(options.frontendOutputFiles[options.frontendOutputFiles.size - 1])) { return false }
                }
                return true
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
            let saved = SaveGeneratedBitcode(llvmModules, allBCFilePath)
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

// Consume every native writer result before publishing successful codegen/cache state.
// The worker queue joins execution; its join alone does not consume TaskResult failures.
func SaveGeneratedBitcode(modules: ArrayList<LLVMModuleHandle>, paths: ArrayList<String>): Bool {
    CJC_ASSERT(modules.size == paths.size)
    let writeModule = { module: LLVMModuleHandle, path: String =>
        let saved = SavePackageModule(module, path)
        if (!saved) {
            eprintln("error: failed to write LLVM bitcode file: " + path)
        }
        saved
    }
    if (modules.size == 1) {
        return writeModule(modules[0], paths[0])
    }
    let queue = TaskQueue(modules.size)
    let results = ArrayList<TaskResult<Bool>>()
    for (index in 0..modules.size) {
        let module = modules[index]
        let path = paths[index]
        results.add(queue.AddTask<Bool>({ => writeModule(module, path) }))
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

private func ClearMatchMetadata(pkg: RealCHIRPackage, builder: ChirBuilder, jobs: Int64): Unit {
    let _ = ParallelForFuncs<Unit>(pkg.GetGlobalFuncsWithBody(), builder, jobs, { fn, _ =>
        for (block in fn.GetBody().getOrThrow().GetAllBlocks()) {
            block.DisableAttr(ChirAttribute.MATCH_PATTERN)
            block.Remove<MatchCaseId>()
            for (expr in block.GetExpressions()) { expr.DisableAttr(ChirAttribute.MATCH_PATTERN) }
        }
    })
}
