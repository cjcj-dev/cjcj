package cjcj::frontend

public enum CompileStage {
    | LOAD_PLUGINS
    | PARSE
    | CONDITION_COMPILE
    | IMPORT_PACKAGE
    | MACRO_EXPAND
    | AST_DIFF
    | SEMA
    | DESUGAR_AFTER_SEMA
    | GENERIC_INSTANTIATION
    | OVERFLOW_STRATEGY
    | MANGLING
    | SAVE_CJO
    | CHIR
    | CODEGEN
    | SAVE_RESULTS
    | COMPILE_STAGE_NUMBER
}

public func CompileStageIndex(stage: CompileStage): Int64 {
    return match (stage) {
        case CompileStage.LOAD_PLUGINS => 0
        case CompileStage.PARSE => 1
        case CompileStage.CONDITION_COMPILE => 2
        case CompileStage.IMPORT_PACKAGE => 3
        case CompileStage.MACRO_EXPAND => 4
        case CompileStage.AST_DIFF => 5
        case CompileStage.SEMA => 6
        case CompileStage.DESUGAR_AFTER_SEMA => 7
        case CompileStage.GENERIC_INSTANTIATION => 8
        case CompileStage.OVERFLOW_STRATEGY => 9
        case CompileStage.MANGLING => 10
        case CompileStage.SAVE_CJO => 11
        case CompileStage.CHIR => 12
        case CompileStage.CODEGEN => 13
        case CompileStage.SAVE_RESULTS => 14
        case CompileStage.COMPILE_STAGE_NUMBER => 15
    }
}

extend CompileStage <: Equatable<CompileStage> {
    public operator func ==(rhs: CompileStage): Bool {
        return CompileStageIndex(this) == CompileStageIndex(rhs)
    }

    public operator func !=(rhs: CompileStage): Bool {
        return !(this == rhs)
    }
}

// The tool supplies profiled, incremental and CJD overrides for the same stage sequence.
public interface CompilerStages {
    func InitCompilerInstance(): Bool
    func PerformPluginLoad(): Bool
    func PerformParse(): Bool
    func PerformConditionCompile(): Bool
    func PerformImportPackage(): Bool
    func PerformMacroExpand(): Bool
    func PerformIncrementalScopeAnalysis(): Bool
    func PerformSema(): Bool
    func PerformDesugarAfterSema(): Bool
    func PerformGenericInstantiation(): Bool
    func PerformOverflowStrategy(): Bool
    func PerformMangling(): Bool
    func PerformCjoSaving(): Bool
    func PerformCHIRCompilation(): Bool
    func PerformCodeGen(): Bool
    func PerformResultsSaving(): Bool
}

public func RunCompileStages(core: CompilerInstance, stages: CompilerStages, stage: CompileStage): Bool {
    try {
        return RunPipeline(core, stages, stage)
    } finally {
        core.plugins.close()
    }
}

private func RunPipeline(core: CompilerInstance, stages: CompilerStages, stage: CompileStage): Bool {
    if (!stages.InitCompilerInstance()) {
        core.diag.ReportErrorAndWarningCount()
        return false
    }
    let pipeline = [
        CompileStage.LOAD_PLUGINS, CompileStage.PARSE, CompileStage.CONDITION_COMPILE,
        CompileStage.IMPORT_PACKAGE, CompileStage.MACRO_EXPAND, CompileStage.AST_DIFF, CompileStage.SEMA,
        CompileStage.DESUGAR_AFTER_SEMA, CompileStage.GENERIC_INSTANTIATION, CompileStage.OVERFLOW_STRATEGY,
        CompileStage.MANGLING, CompileStage.SAVE_CJO, CompileStage.CHIR, CompileStage.CODEGEN,
        CompileStage.SAVE_RESULTS
    ]
    // COMPILE_STAGE_NUMBER is past the last real stage, so it runs the whole pipeline.
    let endStageNum = if (stage == CompileStage.COMPILE_STAGE_NUMBER) { pipeline.size - 1 } else { CompileStageIndex(stage) }
    var idx: Int64 = 0
    var success = true
    while (idx <= endStageNum) {
        // Publish the interface only once, after v2 lowering has attached the
        // hidden ABI and symbol metadata. Preserve the early save for other builds.
        if (pipeline[idx] == CompileStage.SAVE_CJO && core.plugins.lowering) {
            success = stages.PerformCHIRCompilation() && stages.PerformCjoSaving()
            if (!success) { break }
            idx += 2
            continue
        }
        if (!PerformStage(stages, pipeline[idx])) {
            success = false
            break
        }
        idx++
    }
    if (core.invocation.globalOptions.NeedDumpASTToScreen() && idx < CompileStageIndex(CompileStage.MANGLING)) {
        DumpASTToScreen(core.GetSourcePackages())
    }
    core.diag.ReportErrorAndWarningCount()
    return success
}

private func PerformStage(stages: CompilerStages, stage: CompileStage): Bool {
    return match (stage) {
        case CompileStage.LOAD_PLUGINS => stages.PerformPluginLoad()
        case CompileStage.PARSE => stages.PerformParse()
        case CompileStage.CONDITION_COMPILE => stages.PerformConditionCompile()
        case CompileStage.IMPORT_PACKAGE => stages.PerformImportPackage()
        case CompileStage.MACRO_EXPAND => stages.PerformMacroExpand()
        case CompileStage.AST_DIFF => stages.PerformIncrementalScopeAnalysis()
        case CompileStage.SEMA => stages.PerformSema()
        case CompileStage.DESUGAR_AFTER_SEMA => stages.PerformDesugarAfterSema()
        case CompileStage.GENERIC_INSTANTIATION => stages.PerformGenericInstantiation()
        case CompileStage.OVERFLOW_STRATEGY => stages.PerformOverflowStrategy()
        case CompileStage.MANGLING => stages.PerformMangling()
        case CompileStage.SAVE_CJO => stages.PerformCjoSaving()
        case CompileStage.CHIR => stages.PerformCHIRCompilation()
        case CompileStage.CODEGEN => stages.PerformCodeGen()
        case CompileStage.SAVE_RESULTS => stages.PerformResultsSaving()
        case CompileStage.COMPILE_STAGE_NUMBER => true
    }
}
