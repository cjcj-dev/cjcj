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

private func StageFromIndex(idx: Int64): CompileStage {
    if (idx == 0) { return CompileStage.LOAD_PLUGINS }
    if (idx == 1) { return CompileStage.PARSE }
    if (idx == 2) { return CompileStage.CONDITION_COMPILE }
    if (idx == 3) { return CompileStage.IMPORT_PACKAGE }
    if (idx == 4) { return CompileStage.MACRO_EXPAND }
    if (idx == 5) { return CompileStage.AST_DIFF }
    if (idx == 6) { return CompileStage.SEMA }
    if (idx == 7) { return CompileStage.DESUGAR_AFTER_SEMA }
    if (idx == 8) { return CompileStage.GENERIC_INSTANTIATION }
    if (idx == 9) { return CompileStage.OVERFLOW_STRATEGY }
    if (idx == 10) { return CompileStage.MANGLING }
    if (idx == 11) { return CompileStage.SAVE_CJO }
    if (idx == 12) { return CompileStage.CHIR }
    if (idx == 13) { return CompileStage.CODEGEN }
    return CompileStage.SAVE_RESULTS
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
    if (!stages.InitCompilerInstance()) {
        core.diag.ReportErrorAndWarningCount()
        return false
    }
    let endStageNum = CompileStageIndex(stage)
    var idx: Int64 = 0
    var success = true
    while (idx <= endStageNum) {
        if (!PerformStage(stages, StageFromIndex(idx))) {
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
    if (stage == CompileStage.LOAD_PLUGINS) { return stages.PerformPluginLoad() }
    if (stage == CompileStage.PARSE) { return stages.PerformParse() }
    if (stage == CompileStage.CONDITION_COMPILE) { return stages.PerformConditionCompile() }
    if (stage == CompileStage.IMPORT_PACKAGE) { return stages.PerformImportPackage() }
    if (stage == CompileStage.MACRO_EXPAND) { return stages.PerformMacroExpand() }
    if (stage == CompileStage.AST_DIFF) { return stages.PerformIncrementalScopeAnalysis() }
    if (stage == CompileStage.SEMA) { return stages.PerformSema() }
    if (stage == CompileStage.DESUGAR_AFTER_SEMA) { return stages.PerformDesugarAfterSema() }
    if (stage == CompileStage.GENERIC_INSTANTIATION) { return stages.PerformGenericInstantiation() }
    if (stage == CompileStage.OVERFLOW_STRATEGY) { return stages.PerformOverflowStrategy() }
    if (stage == CompileStage.MANGLING) { return stages.PerformMangling() }
    if (stage == CompileStage.SAVE_CJO) { return stages.PerformCjoSaving() }
    if (stage == CompileStage.CHIR) { return stages.PerformCHIRCompilation() }
    if (stage == CompileStage.CODEGEN) { return stages.PerformCodeGen() }
    if (stage == CompileStage.SAVE_RESULTS) { return stages.PerformResultsSaving() }
    return true
}
