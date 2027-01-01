package cjcj::conditional_compilation

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.MakeRange as BasicMakeRange
import cjcj::basic.SplitString
import cjcj::option.BackendToString
import cjcj::option.GlobalOptions
import cjcj::option.OSType
import cjcj::option.TripleInfo
import cjcj::utils.EraseIf as UtilsEraseIf
import std.collection.*

let BACKEND_STR: String = "backend"
let ARCH_STR: String = "arch"
let OS_STR: String = "os"
let CJC_VERSION_STR: String = "cjc_version"
let WASM_STR: String = "wasm"
let STACK_SWITCHING_STR: String = "wasm_stack_switching"
let WASI_STR: String = "wasm32_wasi"
let WASIP2_STR: String = "wasm32_wasip2"
let WASIP3_STR: String = "wasm32_wasip3"
let JS_STR: String = "wasm32_js"
let DEBUG_STR: String = "debug"
let TEST_STR: String = "test"
let ENV_STR: String = "env"
let CONDITION_TRUE: String = "1"

private struct VersionInfo {
    let major: UInt32
    let minor: UInt32
    let patch: UInt32

    init(major: UInt32, minor: UInt32, patch: UInt32) {
        this.major = major
        this.minor = minor
        this.patch = patch
    }
}

internal struct JudgeConditionInfo {
    let conditionStr: String
    let rightValue: String
    let relatedInfo: ?String

    init(conditionStr: String, rightValue: String, relatedInfo: ?String) {
        this.conditionStr = conditionStr
        this.rightValue = rightValue
        this.relatedInfo = relatedInfo
    }
}

public class ConditionalCompilation {
    private let cjcVersionInfo: VersionInfo
    private let diag: BasicDiagnosticEngine
    private let passedCondition: HashMap<String, String> = HashMap<String, String>()
    private let builtinConditionCache: HashMap<String, String> = HashMap<String, String>()
    private let judgeConditionCache: HashMap<String, Bool> = HashMap<String, Bool>()
    private let conditionExprCache: HashMap<String, Bool> = HashMap<String, Bool>()
    private let expectedConditionNames: HashSet<String> = HashSet<String>()
    private let checkUnexpectedCfgNames: Bool

    public init() {
        this(ConditionalCompilationConfig())
    }

    public init(options: GlobalOptions) {
        this(ConditionalCompilationConfig(options))
    }

    public init(options: GlobalOptions, diag: BasicDiagnosticEngine) {
        this(ConditionalCompilationConfig(options, diag))
    }

    public init(config: ConditionalCompilationConfig) {
        cjcVersionInfo = ParseVersion(config.cjcVersion) ?? VersionInfo(0, 0, 0)
        diag = config.diag
        for ((key, value) in config.passedCondition) {
            passedCondition.add(key, value)
        }
        for (name in config.expectedConditionNames) {
            expectedConditionNames.add(name)
        }
        checkUnexpectedCfgNames = config.checkUnexpectedCfgNames
        InitBuiltinConditionCache(config)
    }

    private func InitBuiltinConditionCache(config: ConditionalCompilationConfig): Unit {
        let triple = config.target
        builtinConditionCache.add(ARCH_STR, triple.ArchToString())
        builtinConditionCache.add(BACKEND_STR, BackendToString(config.backendType))
        builtinConditionCache.add(CJC_VERSION_STR, GetCJCVersion())
        builtinConditionCache.add(DEBUG_STR, if (config.debug) { "1" } else { "0" })
        builtinConditionCache.add(ENV_STR, triple.EnvironmentToSimpleString())
        builtinConditionCache.add(TEST_STR, if (config.test) { "1" } else { "0" })
        builtinConditionCache.add(OS_STR, GetOSType(triple))
        builtinConditionCache.add(WASM_STR, if (triple.IsWasm()) { "1" } else { "0" })
        builtinConditionCache.add(STACK_SWITCHING_STR, if (config.wasmStackSwitching) { "1" } else { "0" })
        // Existing std.env and std.unittest use wasm32_wasi for all WASI profiles.
        let p2 = triple.os == OSType.WASIP2
        let p3 = triple.os == OSType.WASIP3
        builtinConditionCache.add(WASIP2_STR, if (p2) { "1" } else { "0" })
        builtinConditionCache.add(WASIP3_STR, if (p3) { "1" } else { "0" })
        builtinConditionCache.add(WASI_STR, if (triple.os == OSType.WASI || p2 || p3) { "1" } else { "0" })
        builtinConditionCache.add(JS_STR, if (triple.os == OSType.JS) { "1" } else { "0" })
    }

    private func GetOSType(triple: TripleInfo): String {
        match (triple.os) {
            case OSType.DARWIN => return "macOS"
            case OSType.IOS => return "iOS"
            case OSType.WINDOWS => return "Windows"
            case OSType.LINUX => return "Linux"
            case OSType.WASI | OSType.WASIP2 | OSType.WASIP3 => return "WASI"
            case OSType.JS => return "JS"
            case OSType.UNKNOWN => return triple.OSToString()
        }
    }

    private func GetCJCVersion(): String {
        return cjcVersionInfo.major.toString() + "." + cjcVersionInfo.minor.toString() + "." +
            cjcVersionInfo.patch.toString()
    }

    private func GetRelatedInfo(target: String): Option<String> {
        if (let Some(value) <- builtinConditionCache.get(target)) {
            return value
        }
        return passedCondition.get(target)
    }

    private func EvalConditionExpr(condition: Expr): Bool {
        match (condition) {
            case binary: BinaryExpr => EvalBinaryExpr(binary)
            case unary: UnaryExpr => EvalUnaryExpr(unary)
            case refExpr: RefExpr => EvalRefExpr(refExpr)
            case paren: ParenExpr => EvalParenExpr(paren)
            case _ =>
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, condition.begin).Emit()
                return false
        }
    }

    private func EvalCachedConditionExpr(condition: Expr): Bool {
        let cacheKey = MakeConditionExprCacheKey(condition)
        if (let Some(key) <- cacheKey) {
            if (let Some(cached) <- conditionExprCache.get(key)) {
                return cached
            }
        }
        let beforeErrCnt = diag.GetErrorCount()
        if (!CheckConditionExpr(condition)) {
            return false
        }
        let result = EvalConditionExpr(condition)
        if (let Some(key) <- cacheKey) {
            if (beforeErrCnt == diag.GetErrorCount()) {
                conditionExprCache.add(key, result)
            }
        }
        return result
    }

    private func CheckConditionExpr(condition: Expr): Bool {
        match (condition) {
            case binary: BinaryExpr => CheckBinaryExpr(binary)
            case unary: UnaryExpr => CheckUnaryExpr(unary)
            case refExpr: RefExpr => CheckRefExpr(refExpr)
            case paren: ParenExpr => CheckParenExpr(paren)
            case _ =>
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, condition.begin).Emit()
                return false
        }
    }

    private func CheckUnexpectedCfgName(re: RefExpr): Unit {
        let name = re.ref.identifier.Val()
        if (IsTargetCondition(name) || passedCondition.contains(name) || expectedConditionNames.contains(name)) {
            return
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_unexpected_cfg_name,
            BasicMakeRange(re.begin, re.end), arguments: [name]).Emit()
    }

    private func CheckUnexpectedCfgNames(condition: Expr): Unit {
        if (!checkUnexpectedCfgNames) { return }
        match (condition) {
            case binary: BinaryExpr =>
                if (let Some(left) <- binary.leftExpr) { CheckUnexpectedCfgNames(left) }
                if (let Some(right) <- binary.rightExpr) { CheckUnexpectedCfgNames(right) }
            case unary: UnaryExpr =>
                if (let Some(expr) <- unary.expr) { CheckUnexpectedCfgNames(expr) }
            case refExpr: RefExpr => CheckUnexpectedCfgName(refExpr)
            case paren: ParenExpr =>
                if (let Some(expr) <- paren.expr) { CheckUnexpectedCfgNames(expr) }
            case _ => ()
        }
    }

    private func EvalBinaryExpr(be: BinaryExpr): Bool {
        let left = be.leftExpr ?? return false
        let right = be.rightExpr ?? return false
        if (IsLogicBinaryExpr(be.op)) {
            if (be.op == TokenKind.AND) { return EvalConditionExpr(left) && EvalConditionExpr(right) }
            return EvalConditionExpr(left) || EvalConditionExpr(right)
        }
        if (IsJudgeBinaryExpr(be.op) || IsRangeBinaryExpr(be.op)) {
            let info = GetJudgeConditionInfo(be, left, right) ?? return false
            return EvalJudgeBinaryExpr(be, info)
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, be.begin).Emit()
        return false
    }

    private func CheckBinaryExpr(be: BinaryExpr): Bool {
        if ((let Some(left) <- be.leftExpr) && (let Some(right) <- be.rightExpr)) {
            if (IsLogicBinaryExpr(be.op)) {
                // Diagnose both operands even when the first is invalid.
                let leftValid = CheckConditionExpr(left)
                let rightValid = CheckConditionExpr(right)
                return leftValid && rightValid
            }
            if (IsJudgeBinaryExpr(be.op) || IsRangeBinaryExpr(be.op)) {
                let info = GetJudgeConditionInfo(be, left, right) ?? return false
                return ConditionCheck(info.conditionStr, be.begin, info.rightValue) &&
                    info.relatedInfo.isSome() && CheckConditionOp(be, info.conditionStr)
            }
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, be.begin).Emit()
        return false
    }

    private func CheckParenExpr(pe: ParenExpr): Bool {
        if (let Some(expr) <- pe.expr) {
            return CheckConditionExpr(expr)
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, pe.begin).Emit()
        return false
    }

    private func GetJudgeConditionInfo(be: BinaryExpr, leftExpr: Expr, rightExpr: Expr): ?JudgeConditionInfo {
        if (let Some(left) <- (leftExpr as RefExpr)) {
            if ((let Some(right) <- (rightExpr as LitConstExpr)) && right.kind == LitConstKind.STRING &&
                right.siExpr.isNone()) {
                return ResolveJudgeCondition(left.ref.identifier.Val(), right.stringValue)
            }
            diag.DiagnoseRefactor(
                BasicDiagKindRefactor.conditional_compilation_invalid_condition_value, rightExpr.begin).Emit()
        } else {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, be.begin).Emit()
        }
        return None
    }

    internal func ResolveJudgeCondition(conditionStr: String, rightValue: String): JudgeConditionInfo {
        // Mobile targets share the Linux kernel. Preserve os == "Linux" for
        // syscall implementations while accepting the more specific aliases.
        if (conditionStr == OS_STR && (rightValue == "Android" || rightValue == "OHOS")) {
            return JudgeConditionInfo(ENV_STR, rightValue.toAsciiLower(), GetRelatedInfo(ENV_STR))
        }
        return JudgeConditionInfo(conditionStr, rightValue, GetRelatedInfo(conditionStr))
    }

    private func EvalJudgeBinaryExpr(be: BinaryExpr, conditionInfo: JudgeConditionInfo): Bool {
        let cacheKey = MakeJudgeConditionCacheKey(conditionInfo.conditionStr, be.op, conditionInfo.rightValue)
        if (let Some(cached) <- judgeConditionCache.get(cacheKey)) {
            return cached
        }
        let relatedInfo = conditionInfo.relatedInfo ?? return false
        let evalResult = if (conditionInfo.conditionStr == CJC_VERSION_STR) {
            if (let Some(rightVersion) <- ParseVersion(conditionInfo.rightValue)) {
                EvalVersion(be, cjcVersionInfo, rightVersion)
            } else {
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.conditional_compilation_not_support_cjc_version_format, be.begin).Emit()
                return false
            }
        } else {
            Eval(be, relatedInfo, NormalizeConditionValue(conditionInfo.conditionStr, conditionInfo.rightValue))
        }
        judgeConditionCache.add(cacheKey, evalResult)
        return evalResult
    }

    private func EvalParenExpr(pe: ParenExpr): Bool {
        if (let Some(expr) <- pe.expr) {
            return EvalConditionExpr(expr)
        }
        return false
    }

    private func GetBooleanCondition(re: RefExpr, diagnosePos: Position): Option<String> {
        let name = re.ref.identifier.Val()
        if (!IsTargetCondition(name) || ConditionSupportsOp(name, TokenKind.EQUAL)) {
            diag.DiagnoseRefactor(
                BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, diagnosePos).Emit()
            return None
        }
        return GetRelatedInfo(name)
    }

    private func CheckUnaryExpr(ue: UnaryExpr): Bool {
        return CheckAndGetUnaryCondition(ue).isSome()
    }

    private func CheckAndGetUnaryCondition(ue: UnaryExpr): ?String {
        let conditionExpr = if ((let Some(expr) <- ue.expr) && (let Some(re) <- (expr as RefExpr))) {
            re
        } else {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, ue.begin).Emit()
            return None
        }
        let relatedInfo = GetBooleanCondition(conditionExpr, ue.begin) ?? return None
        if (ue.op != TokenKind.NOT) {
            let builder = diag.DiagnoseRefactor(
                BasicDiagKindRefactor.conditional_compilation_invalid_condition_expr, ue.begin)
            builder.AddNote("boolean builtin conditions only support the logic ! operator")
            builder.Emit()
            return None
        }
        return relatedInfo
    }

    private func CheckRefExpr(re: RefExpr): Bool {
        return GetBooleanCondition(re, re.begin).isSome()
    }

    private func EvalUnaryExpr(ue: UnaryExpr): Bool {
        if (let Some(value) <- CheckAndGetUnaryCondition(ue)) {
            return value != CONDITION_TRUE
        }
        return false
    }

    private func EvalRefExpr(re: RefExpr): Bool {
        if (let Some(relatedInfo) <- GetBooleanCondition(re, re.begin)) {
            return relatedInfo == CONDITION_TRUE
        }
        return false
    }

    private func Eval(expr: BinaryExpr, left: String, right: String): Bool {
        match (expr.op) {
            case TokenKind.EQUAL => return left == right
            case TokenKind.NOTEQ => return left != right
            case _ => return false
        }
    }

    private func EvalVersion(expr: BinaryExpr, left: VersionInfo, right: VersionInfo): Bool {
        let cmp = CompareVersion(left, right)
        match (expr.op) {
            case TokenKind.EQUAL => return cmp == 0
            case TokenKind.NOTEQ => return cmp != 0
            case TokenKind.GT => return cmp > 0
            case TokenKind.LT => return cmp < 0
            case TokenKind.GE => return cmp >= 0
            case TokenKind.LE => return cmp <= 0
            case _ => return false
        }
    }

    private func ConditionCheck(conditionStr: String, begin: Position, right: String): Bool {
        let isBuiltin = IsTargetCondition(conditionStr)
        let isUserDefined = !isBuiltin && passedCondition.contains(conditionStr)
        if (!isBuiltin && !isUserDefined) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_not_support_this_condition,
                begin, arguments: [conditionStr]).Emit()
            return false
        }
        if (!ConditionSupportsValue(conditionStr, right)) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_not_support_builtin_value,
                begin, arguments: [conditionStr, right, SupportedValuesText(conditionStr)]).Emit()
            return false
        }
        if (conditionStr == CJC_VERSION_STR && !IsCJCVersionLiteral(right)) {
            diag.DiagnoseRefactor(
                BasicDiagKindRefactor.conditional_compilation_not_support_cjc_version_format, begin).Emit()
            return false
        }
        return true
    }

    private func CheckConditionOp(be: BinaryExpr, conditionStr: String): Bool {
        if (!ConditionSupportsOp(conditionStr, be.op)) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.conditional_compilation_not_support_op,
                be.begin, arguments: [conditionStr, TokenKindText(be.op)]).Emit()
            return false
        }
        return true
    }

    /// Entrance of the conditional-compilation stage.
    public func HandleConditionalCompilation(root: Package): Unit {
        for (file in root.files) {
            HandleFileConditionalCompilation(file)
            if (file.hasMacro) {
                file.hasMacro = false
                let action = { curNode: Node =>
                    if (curNode.astKind == ASTKind.MACRO_EXPAND_DECL ||
                        curNode.astKind == ASTKind.MACRO_EXPAND_EXPR ||
                        curNode.astKind == ASTKind.MACRO_EXPAND_PARAM) {
                        file.hasMacro = true
                        return VisitAction.STOP_NOW
                    }
                    return VisitAction.WALK_CHILDREN
                }
                Walker(file, visitPre: action).Walk()
            }
        }
    }

    /// File entrance used by the package pass and by macro expansion.
    public func HandleFileConditionalCompilation(file: File): Unit {
        let action = { curNode: Node =>
            match (curNode) {
                case fileNode: File =>
                    FilterNodes(fileNode.imports)
                    FilterNodes(fileNode.decls)
                case body: InterfaceBody => FilterNodes(body.decls)
                case body: ClassBody => FilterNodes(body.decls)
                case body: StructBody => FilterNodes(body.decls)
                case enumDecl: EnumDecl =>
                    FilterNodes(enumDecl.members)
                    FilterNodes(enumDecl.constructors)
                case extendDecl: ExtendDecl => FilterNodes(extendDecl.members)
                case propDecl: PropDecl =>
                    FilterNodes(propDecl.setters)
                    FilterNodes(propDecl.getters)
                case paramList: FuncParamList => FilterNodes(paramList.params)
                case block: Block => FilterNodes(block.body)
                case _: MacroExpandDecl => return VisitAction.SKIP_CHILDREN
                case _: MacroExpandExpr => return VisitAction.SKIP_CHILDREN
                case _: MacroExpandParam => return VisitAction.SKIP_CHILDREN
                case _ => ()
            }
            return VisitAction.WALK_CHILDREN
        }
        Walker(file, visitPre: action).Walk()
    }

    private func FilterNodes<T>(nodes: ArrayList<T>): Unit where T <: Node {
        UtilsEraseIf<T>(nodes, { node => !KeepNode(node) })
    }

    private func KeepNode(node: Node): Bool {
        match (node) {
            case decl: Decl => EvalNodeCondition(decl.annotations)
            case spec: ImportSpec => EvalNodeCondition(spec.annotations)
            case expr: MacroExpandExpr => EvalNodeCondition(expr.annotations)
            case _ => true
        }
    }

    private func EvalNodeCondition(annotations: ArrayList<Annotation>): Bool {
        var first: Option<Annotation> = None
        var keep = true
        for (anno in annotations where anno.kind == AstAnnotationKind.WHEN) {
            if (let Some(previous) <- first) {
                // Stacked @When is illegal. ParseAnnotations marks duplicates it already diagnosed.
                if (!anno.isBroken) {
                    let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.parse_duplicated_annotation,
                        anno.begin, "@When")
                    if (!previous.begin.IsZero()) { builder.AddHint(previous.begin) }
                    builder.Emit()
                }
                keep = false
            } else {
                first = anno
            }
            if (let Some(condExpr) <- anno.condExpr) {
                CheckUnexpectedCfgNames(condExpr)
                keep = EvalCachedConditionExpr(condExpr) && keep
            } else {
                diag.DiagnoseRefactor(
                    BasicDiagKindRefactor.conditional_compilation_not_have_condition_expr, anno.begin).Emit()
            }
        }
        if (first.isSome()) {
            UtilsEraseIf<Annotation>(annotations, { anno => anno.kind == AstAnnotationKind.WHEN })
        }
        return keep
    }
}

private func IsCJCVersionLiteral(value: String): Bool {
    let parts = SplitString(value, ".")
    if (parts.size != 3) {
        return false
    }
    for (part in parts) {
        if (part.isEmpty() || part.size > 2) {
            return false
        }
        for (idx in 0..part.size) {
            if (part[idx] < b'0' || part[idx] > b'9') {
                return false
            }
        }
    }
    return true
}

private func ParseVersionNumber(version: String, begin: Int64, end: Int64): Option<UInt32> {
    if (begin == end) {
        return None
    }
    var value = 0u32
    for (idx in begin..end) {
        value = value * 10u32 + UInt32(version[idx] - b'0')
        if (value > 99u32) {
            return None
        }
    }
    return Some(value)
}

// Parse the first major.minor.patch sequence and ignore a following prerelease suffix.
private func ParseVersion(version: String): ?VersionInfo {
    var searchBegin: Int64 = 0
    while (searchBegin < version.size) {
        while (searchBegin < version.size && (version[searchBegin] < b'0' || version[searchBegin] > b'9')) {
            searchBegin++
        }
        let majorBegin = searchBegin
        var majorEnd = majorBegin
        while (majorEnd < version.size && version[majorEnd] >= b'0' && version[majorEnd] <= b'9') {
            majorEnd++
        }
        if (majorEnd >= version.size || version[majorEnd] != b'.') {
            searchBegin = majorEnd
            continue
        }
        let minorBegin = majorEnd + 1
        var minorEnd = minorBegin
        while (minorEnd < version.size && version[minorEnd] >= b'0' && version[minorEnd] <= b'9') {
            minorEnd++
        }
        if (minorBegin == minorEnd || minorEnd >= version.size || version[minorEnd] != b'.') {
            searchBegin = majorEnd + 1
            continue
        }
        let patchBegin = minorEnd + 1
        var patchEnd = patchBegin
        while (patchEnd < version.size && version[patchEnd] >= b'0' && version[patchEnd] <= b'9') {
            patchEnd++
        }
        if (patchBegin == patchEnd) {
            searchBegin = minorEnd + 1
            continue
        }
        let major = ParseVersionNumber(version, majorBegin, majorEnd) ?? return None
        let minor = ParseVersionNumber(version, minorBegin, minorEnd) ?? return None
        let patch = ParseVersionNumber(version, patchBegin, patchEnd) ?? return None
        return Some(VersionInfo(major, minor, patch))
    }
    return None
}

private func CompareVersion(left: VersionInfo, right: VersionInfo): Int64 {
    if (left.major != right.major) {
        return if (left.major < right.major) { -1 } else { 1 }
    }
    if (left.minor != right.minor) {
        return if (left.minor < right.minor) { -1 } else { 1 }
    }
    if (left.patch != right.patch) {
        return if (left.patch < right.patch) { -1 } else { 1 }
    }
    return 0
}
