package cjcj::conditional_compilation

import cjcj::basic.CANGJIE_VERSION
import cjcj::basic.DEFAULT_POSITION
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.SplitLines
import cjcj::basic.SplitString
import cjcj::option.BackendType
import cjcj::option.GlobalOptions
import cjcj::option.TripleInfo
import cjcj::utils.FileUtil
import cjcj::utils.NFC as UtilsNFC
import std.collection.*

public class ConditionalCompilationConfig {
    public var backendType: BackendType = BackendType.CJNATIVE
    public var target: TripleInfo = TripleInfo()
    public var cjcVersion: String = CANGJIE_VERSION
    public var debug: Bool = false
    public var test: Bool = false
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
            let (_, foundExpectedNames) = SetupLSPConditionalCompilationCfgFromFile(
                filePath, passedCondition, expectedConditionNames, true, diag)
            checkUnexpectedCfgNames = foundExpectedNames
            return
        }

        let defaultCfgFilePath = if (options.packagePaths.isEmpty()) {
            cfgFileName
        } else {
            FileUtil.JoinPath(options.packagePaths[0], cfgFileName)
        }
        if (FileUtil.FileExist(defaultCfgFilePath)) {
            let (_, foundExpectedNames) = SetupLSPConditionalCompilationCfgFromFile(
                defaultCfgFilePath, passedCondition, expectedConditionNames, true, diag)
            checkUnexpectedCfgNames = foundExpectedNames
        }
    }

    private func LoadLSPExpectedCfgNamesForKeyValueMode(options: GlobalOptions): Unit {
        for (path in options.passedWhenCfgPaths) {
            let filePath = FileUtil.JoinPath(path, "cfg.toml")
            if (FileUtil.FileExist(filePath)) {
                let (_, foundExpectedNames) = SetupLSPConditionalCompilationCfgFromFile(
                    filePath, passedCondition, expectedConditionNames, false, diag)
                checkUnexpectedCfgNames = foundExpectedNames
                return
            }
        }
        if (options.packagePaths.isEmpty()) { return }
        let filePath = FileUtil.JoinPath(options.packagePaths[0], "cfg.toml")
        if (!FileUtil.FileExist(filePath)) { return }
        let (_, foundExpectedNames) = SetupLSPConditionalCompilationCfgFromFile(
            filePath, passedCondition, expectedConditionNames, false, diag)
        checkUnexpectedCfgNames = foundExpectedNames
    }
}

private func IsLSPCfgFileBuiltinCondition(key: String): Bool {
    return key == "os" || key == "backend" || key == "arch" || key == "debug" ||
        key == "cjc_version" || key == "test" || key == "wasm" || key == "wasm32_wasi" || key == "wasm32_js"
}

private func IsLSPEscaped(input: String, index: Int64): Bool {
    var count: Int64 = 0
    var idx = index
    while (idx >= 0 && input[idx] == b'\\') {
        count++
        idx--
    }
    return count % 2 == 1
}

private func FindLSPTomlComment(line: String): Int64 {
    var insideString = false
    var idx: Int64 = 0
    while (idx < line.size) {
        if (!insideString && line[idx] == b'#') {
            return idx
        }
        if (line[idx] == b'"' && (idx == 0 || !IsLSPEscaped(line, idx - 1))) {
            insideString = !insideString
        }
        idx++
    }
    return -1
}

private func SeeingLSPTomlComment(line: String): Bool {
    if (line.isEmpty() || !line.contains("#")) {
        return false
    }
    var idx: Int64 = 0
    while (idx < line.size) {
        if (line[idx] == b' ' || line[idx] == b'\t') {
            idx++
            continue
        }
        return line[idx] == b'#'
    }
    return true
}

private func ParseAndCheckLSPConditionVar(
    key: String,
    map: HashMap<String, String>,
    diag: BasicDiagnosticEngine
): Option<String> {
    if (!FileUtil.IsIdentifier(key)) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.dirver_cfg_invaild_identifier, DEFAULT_POSITION).Emit()
        return None
    }
    var normalizedKey = key
    if (normalizedKey.size > 2 && normalizedKey[0] == b'`' && normalizedKey[normalizedKey.size - 1] == b'`') {
        normalizedKey = normalizedKey[1..normalizedKey.size - 1]
    }
    normalizedKey = UtilsNFC(normalizedKey)
    if (IsLSPCfgFileBuiltinCondition(normalizedKey)) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.dirver_cfg_same_with_builtin, DEFAULT_POSITION).Emit()
        return None
    }
    if (map.contains(normalizedKey)) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.dirver_cfg_key_repeat, DEFAULT_POSITION).Emit()
        return None
    }
    return normalizedKey
}

private func ParseLSPConditionKeyValueLine(
    line: String,
    map: HashMap<String, String>,
    diag: BasicDiagnosticEngine
): Bool {
    let commentPos = FindLSPTomlComment(line)
    let processedLine = if (commentPos >= 0) { line[0..commentPos] } else { line }
    let kv = SplitString(processedLine, "=")
    if (kv.size != 2) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
        return false
    }
    let key = kv[0].trimAscii()
    let quotedValue = kv[1].trimAscii()
    if (key.isEmpty() || quotedValue.size <= 2 || quotedValue[0] != b'"' ||
        quotedValue[quotedValue.size - 1] != b'"') {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
        return false
    }
    if (let Some(normalizedKey) <- ParseAndCheckLSPConditionVar(key, map, diag)) {
        let unquotedValue = quotedValue[1..quotedValue.size - 1].replace("\\\"", "\"")
        map.add(normalizedKey, unquotedValue)
        return true
    }
    return false
}

private func CollectLSPCfgTomlStatements(content: String): Array<String> {
    let statements = ArrayList<String>()
    var statement = StringBuilder()
    var squareDepth: Int64 = 0
    var inString = false
    var escaped = false
    for (rawLine in SplitLines(content)) {
        if (rawLine.isEmpty() || SeeingLSPTomlComment(rawLine)) { continue }
        let commentPos = FindLSPTomlComment(rawLine)
        let line = (if (commentPos >= 0) { rawLine[0..commentPos] } else { rawLine }).trimAscii()
        if (line.isEmpty()) { continue }
        if (statement.toString().isEmpty()) {
            statement.append(line)
        } else {
            statement.append(" " + line)
        }
        for (byte in line.toArray()) {
            if (inString) {
                if (escaped) {
                    escaped = false
                } else if (byte == b'\\') {
                    escaped = true
                } else if (byte == b'"') {
                    inString = false
                }
            } else if (byte == b'"') {
                inString = true
            } else if (byte == b'[') {
                squareDepth++
            } else if (byte == b']') {
                squareDepth--
            }
        }
        if (squareDepth <= 0 && !inString) {
            statements.add(statement.toString())
            statement = StringBuilder()
            squareDepth = 0
        }
    }
    let rest = statement.toString().trimAscii()
    if (!rest.isEmpty()) { statements.add(rest) }
    return statements.toArray()
}

private func NormalizeLSPExpectedCfgName(rawName: String, diag: BasicDiagnosticEngine): Option<String> {
    if (!FileUtil.IsIdentifier(rawName)) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.dirver_cfg_invaild_identifier, DEFAULT_POSITION).Emit()
        return None
    }
    var name = rawName
    if (name.size > 2 && name[0] == b'`' && name[name.size - 1] == b'`') {
        name = name[1..name.size - 1]
    }
    return Some(UtilsNFC(name))
}

private func ParseLSPExpectedCfgNames(value: String, expectedNames: HashSet<String>,
    diag: BasicDiagnosticEngine): Bool {
    let trimmed = value.trimAscii()
    if (trimmed.size < 2 || trimmed[0] != b'[' || trimmed[trimmed.size - 1] != b']') {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
        return false
    }
    let body = trimmed[1..trimmed.size - 1]
    var idx: Int64 = 0
    while (idx < body.size) {
        while (idx < body.size && (body[idx] == b' ' || body[idx] == b'\t' || body[idx] == b'\r' ||
            body[idx] == b'\n')) { idx++ }
        if (idx == body.size) { return true }
        if (body[idx] != b'"') {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
            return false
        }
        let nameBegin = idx + 1
        idx++
        while (idx < body.size && (body[idx] != b'"' || IsLSPEscaped(body, idx - 1))) { idx++ }
        if (idx == body.size) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
            return false
        }
        let rawName = body[nameBegin..idx]
        if (let Some(name) <- NormalizeLSPExpectedCfgName(rawName, diag)) {
            expectedNames.add(name)
        } else {
            return false
        }
        idx++
        while (idx < body.size && (body[idx] == b' ' || body[idx] == b'\t' || body[idx] == b'\r' ||
            body[idx] == b'\n')) { idx++ }
        if (idx == body.size) { return true }
        if (body[idx] != b',') {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
            return false
        }
        idx++
    }
    return true
}

private func SetupLSPConditionalCompilationCfgFromFile(
    filePath: String,
    map: HashMap<String, String>,
    expectedNames: HashSet<String>,
    loadValues: Bool,
    diag: BasicDiagnosticEngine
): (Bool, Bool) {
    let failReason = Box<String>("")
    if (let Some(content) <- FileUtil.ReadFileContent(filePath, failReason)) {
        var foundExpectedNames = false
        for (statement in CollectLSPCfgTomlStatements(content)) {
            let equalPos = statement.indexOf("=") ?? -1
            if (equalPos < 0) {
                if (loadValues) {
                    diag.DiagnoseRefactor(
                        BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
                    return (false, foundExpectedNames)
                }
                continue
            }
            let key = statement[0..equalPos].trimAscii()
            if (key == "cfg.names") {
                if (foundExpectedNames ||
                    !ParseLSPExpectedCfgNames(statement[equalPos + 1..], expectedNames, diag)) {
                    if (foundExpectedNames) {
                        diag.DiagnoseRefactor(
                            BasicDiagKindRefactor.driver_cfg_toml_content_err, DEFAULT_POSITION).Emit()
                    }
                    return (false, true)
                }
                foundExpectedNames = true
            } else if (loadValues && !ParseLSPConditionKeyValueLine(statement, map, diag)) {
                return (false, foundExpectedNames)
            }
        }
        return (true, foundExpectedNames)
    }
    diag.DiagnoseRefactor(
        BasicDiagKindRefactor.driver_cfg_file_read_failed, DEFAULT_POSITION, arguments: [filePath, failReason.value]).Emit()
    return (false, false)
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
