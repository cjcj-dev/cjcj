package cjcj::conditional_compilation

import cjcj::basic.CANGJIE_VERSION
import cjcj::basic.DEFAULT_POSITION
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::option.BackendType
import cjcj::option.GlobalOptions
import cjcj::option.LoadConditionalCompilationCfgFromFile
import cjcj::option.TripleInfo
import cjcj::utils.FileUtil
import std.collection.*

public class ConditionalCompilationConfig {
    public var backendType: BackendType = BackendType.CJNATIVE
    public var target: TripleInfo = TripleInfo()
    public var cjcVersion: String = CANGJIE_VERSION
    public var debug: Bool = false
    public var test: Bool = false
    public var wasmStackSwitching: Bool = false
    public let passedCondition: HashMap<String, String> = HashMap<String, String>()
    public let expectedConditionNames: HashSet<String> = HashSet<String>()
    public var checkUnexpectedCfgNames: Bool = false
    public var diag: BasicDiagnosticEngine = BasicDiagnosticEngine()

    public init() {}

    public init(options: GlobalOptions) {
        LoadFromOptions(options)
    }

    public init(options: GlobalOptions, diag: BasicDiagnosticEngine) {
        this.diag = diag
        LoadFromOptions(options)
    }

    public func LoadFromOptions(options: GlobalOptions): Unit {
        backendType = options.backend
        target = CopyTripleInfo(options.target)
        debug = options.enableCompileDebug
        test = options.enableCompileTest
        wasmStackSwitching = options.wasmStackSwitching
        passedCondition.clear()
        for ((key, value) in options.passedWhenKeyValue) {
            passedCondition.add(key, value)
        }
        expectedConditionNames.clear()
        for (name in options.expectedWhenNames) {
            expectedConditionNames.add(name)
        }
        checkUnexpectedCfgNames = options.checkUnexpectedCfgNames
        LoadLSPConfigIfNeeded(options)
    }

    private func LoadLSPConfigIfNeeded(options: GlobalOptions): Unit {
        if (!options.enableMacroInLSP) {
            return
        }
        if (!passedCondition.isEmpty()) {
            for ((key, _) in passedCondition) {
                if (IsTargetCondition(key)) {
                    diag.DiagnoseRefactor(BasicDiagKindRefactor.dirver_cfg_same_with_builtin, DEFAULT_POSITION).Emit()
                }
            }
            if (!options.passedWhenCfgPaths.isEmpty()) {
                diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_path_ignored, DEFAULT_POSITION).Emit()
            }
            LoadLSPExpectedCfgNamesForKeyValueMode(options)
            return
        }

        let cfgFileName = "cfg.toml"
        for (path in options.passedWhenCfgPaths) {
            let filePath = FileUtil.JoinPath(path, cfgFileName)
            if (!FileUtil.FileExist(filePath)) {
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.driver_warning_no_such_file, DEFAULT_POSITION, arguments: [filePath]).Emit()
                continue
            }
            let (_, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
                filePath, passedCondition, expectedConditionNames, true, diag: diag)
            checkUnexpectedCfgNames = foundExpectedNames
            return
        }

        let defaultCfgFilePath = if (options.packagePaths.isEmpty()) {
            cfgFileName
        } else {
            FileUtil.JoinPath(options.packagePaths[0], cfgFileName)
        }
        if (FileUtil.FileExist(defaultCfgFilePath)) {
            let (_, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
                defaultCfgFilePath, passedCondition, expectedConditionNames, true, diag: diag)
            checkUnexpectedCfgNames = foundExpectedNames
        }
    }

    private func LoadLSPExpectedCfgNamesForKeyValueMode(options: GlobalOptions): Unit {
        for (path in options.passedWhenCfgPaths) {
            let filePath = FileUtil.JoinPath(path, "cfg.toml")
            if (FileUtil.FileExist(filePath)) {
                let (_, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
                    filePath, passedCondition, expectedConditionNames, false, diag: diag)
                checkUnexpectedCfgNames = foundExpectedNames
                return
            }
        }
        if (options.packagePaths.isEmpty()) { return }
        let filePath = FileUtil.JoinPath(options.packagePaths[0], "cfg.toml")
        if (!FileUtil.FileExist(filePath)) { return }
        let (_, foundExpectedNames) = LoadConditionalCompilationCfgFromFile(
            filePath, passedCondition, expectedConditionNames, false, diag: diag)
        checkUnexpectedCfgNames = foundExpectedNames
    }
}

public func CopyTripleInfo(src: TripleInfo): TripleInfo {
    let out = TripleInfo()
    out.arch = src.arch
    out.vendor = src.vendor
    out.os = src.os
    out.env = src.env
    out.apiLevel = src.apiLevel
    return out
}
