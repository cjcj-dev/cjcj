package cjcj::chir

import cjcj::basic.{WarnGroup, WarnGroupIndex, WarningOptionMgr}

import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, OverflowStrategy, REFLECT_PACKAGE_NAME, STATIC_INIT_FUNC}
import cjcj::basic.LinkageToInt as BasicLinkageToInt
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{CompileTarget, GlobalOptions, OutputMode}
import std.collection.*
import std.sort.sort

// Decode declaration annotations before the workers start. Legacy imports can
// supplement these rows from declaration shells without importing any bodies.
public class ArenaRuleHeaders {
    let skips: Array<UInt8>
    let declarationLocations: Array<UInt64>
    let functionLocations: Array<UInt64>
    let externalFunctions: Array<Bool>
    let globalLocations: Array<UInt64>
    let suppressGlobal: Array<Bool>
    let memberLines = HashMap<UInt32, UInt32>()
    public init(pkg: ChirArenaPackage) {
        let count = Int64(pkg.typeArena.FunctionCount())
        skips = Array<UInt8>(count, repeat: 0)
        declarationLocations = Array<UInt64>(count, repeat: 0)
        functionLocations = Array<UInt64>(count, repeat: 0)
        externalFunctions = Array<Bool>(count, repeat: false)
        globalLocations = Array<UInt64>(Int64(pkg.typeArena.GlobalCount()), repeat: 0)
        suppressGlobal = Array<Bool>(globalLocations.size, repeat: false)
        for ((id, extra) in pkg.wireMetadata.funcs) {
            let index = Int64(id)
            declarationLocations[index] = extra.loc
            functionLocations[index] = extra.loc
            for (j in 0..extra.annotations.len) {
                let annotations = pkg.wireMetadata.annotations
                let row = annotations[ArenaSpanIndex(extra.annotations, j, annotations.size)]
                if (!row.present) { continue }
                if (row.kind == CHIRFB_ANNOTATION_SKIP_CHECK) { skips[index] = UInt8(row.bits) }
                if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && row.bits != 0) {
                    functionLocations[index] = row.bits
                }
            }
            externalFunctions[index] = pkg.typeArena.ReadFunction(id).linkage == UInt8(BasicLinkageToInt(BasicLinkage.EXTERNAL))
        }
        for ((id, extra) in pkg.wireMetadata.members) {
            memberLines[id] = pkg.typeArena.DecodeFunctionLocation(extra.loc).GetBeginPos().line
        }
        for ((id, extra) in pkg.wireMetadata.globals) {
            let index = Int64(id)
            let row = pkg.typeArena.ReadGlobal(id)
            let attrs = (row.attrBits, row.attrHigh)
            globalLocations[index] = extra.loc
            suppressGlobal[index] = !ArenaHasAttr(attrs, Attribute.PRIVATE) && ArenaHasAttr(attrs, Attribute.CONST) &&
                !ArenaHasAttr(attrs, Attribute.COMPILER_ADD)
            for (j in 0..extra.annotations.len) {
                let annotation = pkg.wireMetadata.annotations[extra.annotations.start + j]
                if (!annotation.present) { continue }
                if (annotation.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && annotation.bits != 0) {
                    let warning = pkg.typeArena.DecodeFunctionLocation(annotation.bits)
                    if (ToRangeIfNotZero(warning)[0]) { globalLocations[index] = annotation.bits }
                }
                if ((annotation.kind == CHIRFB_ANNOTATION_SKIP_CHECK &&
                    annotation.bits == UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING))) ||
                    (annotation.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO &&
                    annotation.bits == UInt64(BasicLinkageToInt(BasicLinkage.EXTERNAL)))) {
                    suppressGlobal[index] = true
                }
            }
        }
    }
    public func SetSkip(id: FuncId, kind: SkipKind): Unit { skips[Int64(id)] = UInt8(SkipKindIndex(kind)) }
    public static func FromDeclarations(pkg: ChirArenaPackage, declarations: Package): ArenaRuleHeaders {
        let result = ArenaRuleHeaders(pkg)
        for (fn in declarations.GetGlobalFunctionsRef()) {
            if (let Some(id) <- pkg.FindFunctionId(fn)) {
                result.SetSkip(id, fn.GetSkipCheck())
                result.declarationLocations[Int64(id)] = pkg.typeArena.EncodeFunctionLocation(fn.GetDebugLocation())
                let loc = fn.GetDebugLocationInfoForWarning()
                result.functionLocations[Int64(id)] = pkg.typeArena.EncodeFunctionLocation(
                    if (loc.GetBeginPos().IsZero()) { fn.GetDebugLocation() } else { loc })
                result.externalFunctions[Int64(id)] = fn.GetLinkTypeInfo() == BasicLinkage.EXTERNAL
            }
        }
        for (global in declarations.GetGlobalVarsRef()) {
            let id = try { Int64(pkg.typeArena.PreparedGlobal(global)) } catch (_: NoneValueException) { continue }
            let loc = global.GetDebugLocationInfoForWarning()
            result.globalLocations[id] = pkg.typeArena.EncodeFunctionLocation(
                if (ToRangeIfNotZero(loc)[0]) { loc } else { global.GetDebugLocation() })
            result.suppressGlobal[id] = global.GetSkipCheck() == SkipKind.SKIP_DCE_WARNING ||
                global.GetLinkTypeInfo() == BasicLinkage.EXTERNAL ||
                (!global.TestAttr(Attribute.PRIVATE) && global.TestAttr(Attribute.CONST) && !global.IsLocalConst())
        }
        for (def in declarations.GetAllCustomTypeDef()) {
            // A type slot can be shared by nominal aliases. The shell binding
            // identifies the declaration that owns these source locations.
            let id = pkg.typeArena.BoundDefinition(def) ?? continue
            let rows = pkg.typeArena.ReadDefinition(id).members
            let members = def.GetDirectInstanceVars()
            if (Int64(rows.len) != members.size) { continue }
            for (i in 0..rows.len) {
                result.memberLines[pkg.typeArena.DeclarationIdAt(rows, i)] = members[Int64(i)].loc.GetBeginPos().line
            }
        }
        return result
    }
}

// Worker reports contain only IDs, packed locations and integer operands. The
// source manager and DiagnosticEngine are accessed by the replay thread alone.
private enum ArenaRule { | Divisor | Overflow | Shift | Bounds | Cast | Branch | Dead | Assign | Step | NothingParameter | UnusedFunction | UnusedVariable | UnusedExpr | UnusedOperator }

private struct ArenaFinding {
    let rule: ArenaRule
    let expr: ExprId
    let loc: UInt64
    let a: UInt64
    let b: UInt64
    let upper: UInt64
    let dimension: UInt32
    init(rule: ArenaRule, expr: ExprId, loc: UInt64, a!: UInt64 = 0, b!: UInt64 = 0, upper!: UInt64 = 0, dimension!: UInt32 = 0) {
        this.upper = upper; this.dimension = dimension
        this.rule = rule; this.expr = expr; this.loc = loc; this.a = a; this.b = b
    }
}

private func DceSkipped(body: ChirFuncArena, span: ArenaSpan): Bool {
    ArenaAnnotationBits(body, span, CHIRFB_ANNOTATION_SKIP_CHECK, 0) == UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING))
}

private func ArenaNothingResult(body: ChirFuncArena, e: ExprId): Bool {
    ArenaKind(body, e) != ExprKind.CONSTANT &&
        ArenaNumberFor(body, body.ReadExpr(e).result).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
}

private func ArenaAssignmentFirstSuccessor(body: ChirFuncArena, e: ExprId): UInt32 {
    let first = body.FirstSuccessor(e)
    // A throwing instruction with a Nothing result can only take its error edge.
    if (body.OperandCount(e) - first == 2 && ArenaNothingResult(body, e)) { return first + 1 }
    return first
}

private func ArenaRuleToken(kind: ExprKind): String {
    match (kind) {
        case ExprKind.ADD => "+"
        case ExprKind.NEG | ExprKind.SUB => "-"
        case ExprKind.MUL => "*"
        case ExprKind.DIV => "/"
        case ExprKind.MOD => "%"
        case ExprKind.EXP => "**"
        case _ => throw IllegalArgumentException("expected arithmetic operation")
    }
}

public class ArenaRulesChecking {
    private let diag: DiagnosticEngine
    public init(diag: DiagnosticEngine) { this.diag = diag }

    public func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64, headers!: Option<ArenaRuleHeaders> = None,
        options!: GlobalOptions = GlobalOptions(), reportUnused!: Bool = true): Bool {
        let targetPtrBits = if (options.target.Is32BitPointer()) { 32u64 } else { 64u64 }
        let count = Int64(pkg.typeArena.FunctionCount())
        // Most function ids are bodiless declarations or report nothing, so a slot only
        // receives a list once its worker has a finding to keep.
        let findings = Array<Option<ArrayList<ArenaFinding>>>(count, repeat: None)
        let constructors = Array<Option<ArenaConstructorCheck>>(count, repeat: None)
        let table = headers ?? ArenaRuleHeaders(pkg)
        let unused = reportUnused && ShouldReportUnusedCodeWarnings()
        if (unused) { pkg.EnsureGlobalUses(jobs: jobs) }
        let funcUses: Option<HashMap<FuncId, ArrayList<(FuncId, ExprId)>>> = if (unused) { Some(pkg.funcUses) } else { None }
        let arrayNames = ArenaArrayNames(pkg.typeArena.strings)
        pkg.typeArena.WithReadOnlyTypes({ =>
            let usesReflection = unused && !options.disableReflection && UsesReflection(pkg)
            ArenaForEachFunction(pkg, jobs, { id, body =>
                let skip = table.skips[Int64(id)]
                if (body.RootGroup() == ARENA_INVALID_ID) { return }
                let fn = pkg.typeArena.ReadFunction(id)
                let out = ArrayList<ArenaFinding>(0)
                let flow = if (ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    None<ArenaRangeAnalysis>
                } else { Some(ArenaRangeAnalysis(body, arrayNames, false, targetPtrBits)) }
                if (let Some(analysis) <- flow) { Analyze(pkg, body, analysis, skip, out) }
                if (ArenaConstructor(fn) && ArenaCallableEntry(body, body.RootGroup()) != ARENA_INVALID_ID &&
                    skip != UInt8(SkipKindIndex(SkipKind.SKIP_VIC)) &&
                    !ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    constructors[Int64(id)] = Some(ArenaConstructorCheck(pkg, body))
                }
                if (let Some(uses) <- funcUses) {
                    CollectUnused(pkg, body, flow, skip, options, table, uses.contains(id), usesReflection, out)
                }
                if (!out.isEmpty()) { findings[Int64(id)] = Some(out) }
            })
        })
        // VarInitCheck is an error barrier in RulesChecking. Complete that stage
        // before replaying any stable constant-analysis or unused-code diagnostics.
        for (i in 0..count) {
            if (let Some(body) <- pkg.GetBody(UInt32(i))) {
                if (let Some(list) <- findings[i]) {
                    for (f in list) {
                        match (f.rule) {
                            case ArenaRule.Dead | ArenaRule.Assign => Replay(pkg.name, body, f, targetPtrBits)
                            case _ => ()
                        }
                    }
                }
                if (let Some(ctor) <- constructors[i]) { ctor.Replay(diag, table) }
            }
        }
        if (diag.GetErrorCount() != 0) { return false }
        if (unused) { ReportUnusedGlobals(pkg, table) }
        for (i in 0..count) {
            let list = findings[i] ?? continue
            let body = pkg.GetBody(UInt32(i)).getOrThrow()
            for (f in list) {
                match (f.rule) {
                    case ArenaRule.Dead | ArenaRule.Assign => ()
                    case _ => Replay(pkg.name, body, f, targetPtrBits)
                }
            }
        }
        return diag.GetErrorCount() == 0
    }

    private func Analyze(pkg: ChirArenaPackage, body: ChirFuncArena, analysis: ArenaRangeAnalysis, skip: UInt8, out: ArrayList<ArenaFinding>): Unit {
        if (body.RootGroup() == ARENA_INVALID_ID) { return }
        let fn = pkg.typeArena.ReadFunction(body.FunctionId())
        let attrs = (fn.attrBits, fn.attrHigh)
        if (ArenaHasAttr(attrs, Attribute.SKIP_ANALYSIS)) { return }
        CollectDead(pkg, body, out)
        let branches = ArrayList<(ExprId, UInt32)>()
        let successes = HashSet<UInt64>()
        let warnings = !ArenaHasAttr(attrs, Attribute.GENERIC_INSTANTIATED) &&
            skip != UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING))
        analysis.Visit({ e =>
            CheckExpression(body, analysis, e, out)
            let selected = analysis.Selected(e)
            if (warnings && ArenaKind(body, e) == ExprKind.BRANCH && selected != 1) {
                let (_, failure) = NextPattern(body, body.ReadLink(e).parent)
                let yes = body.ReadValue(body.Operand(e, 1)).meta
                if (failure != ARENA_INVALID_ID && analysis.IsReachable(yes)) {
                    successes.add((UInt64(failure) << 32) | UInt64(yes))
                }
            }
            if (warnings && selected != ARENA_INVALID_ID) { branches.add((e, selected)) }
        })
        if (skip != UInt8(SkipKindIndex(SkipKind.SKIP_VIC)) && fn.kind != UInt8(FuncKindIndex(FuncKind.INSTANCEVAR_INIT))) {
            let name = if (fn.sourceName == ARENA_INVALID_ID) { "" } else { body.Types().ReadString(fn.sourceName) }
            if (!name.contains("__ad_") && name != STATIC_INIT_FUNC &&
                (fn.name == ARENA_INVALID_ID || !body.Types().ReadString(fn.name).contains("$Mocked"))) {
                CheckAssignments(body, out)
            }
        }
        let seen = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        for ((e, selected) in branches) {
            let first = body.FirstSuccessor(e)
            let taken = body.Operand(e, first + selected)
            if (ArenaKind(body, e) == ExprKind.MULTIBRANCH &&
                ReportMatchTable(body, analysis, e, body.ReadValue(taken).meta, seen, out)) { continue }
            if (ArenaKind(body, e) == ExprKind.BRANCH && selected == 1) {
                let (_, failure) = NextPattern(body, body.ReadLink(e).parent)
                let yes = body.ReadValue(body.Operand(e, 1)).meta
                if (successes.contains((UInt64(failure) << 32) | UInt64(yes))) { continue }
            }
            let (_, failure) = NextCase(body, e)
            for (i in first..body.OperandCount(e)) {
                let other = body.Operand(e, i)
                if (other == taken) { continue }
                let block = body.ReadValue(other).meta
                if (block == failure && analysis.IsReachable(block)) { continue }
                CollectBranch(body, e, block, seen, out)
                if (block == failure) {
                    var current = block
                    let chain = HashSet<BlockId>()
                    while (CaseId(body, current).isNone() && chain.add(current)) {
                        let (term, next) = NextPattern(body, current)
                        if (term == ARENA_INVALID_ID || next == ARENA_INVALID_ID || seen[Int64(next)] || analysis.IsReachable(next)) { break }
                        CollectBranch(body, term, next, seen, out)
                        current = next
                    }
                }
            }
        }
    }

    private func CaseId(body: ChirFuncArena, block: BlockId): Option<Int64> {
        let span = body.ValueAnnotations(body.ReadBlock(block).value)
        for (i in 0..span.len) {
            let row = body.ReadAnnotation(span, i)
            if (row.kind == CHIRFB_ANNOTATION_MATCH_CASE_ID && row.present) { return BCHIRCellFromUInt64(row.bits) }
        }
        return None
    }

    private func NextCase(body: ChirFuncArena, e: ExprId): (ExprId, BlockId) {
        if (e != ARENA_INVALID_ID) {
            let kind = ArenaKind(body, e)
            if (kind == ExprKind.BRANCH || kind == ExprKind.MULTIBRANCH) {
                let tag = CHIRSourceExprFromIndex(Int64(body.WordAt(body.Payload(e), 0)))
                if (tag == SourceExpr.MATCH_CASE || tag == SourceExpr.MATCH_EXPR) {
                    let i = if (kind == ExprKind.BRANCH) { 2u32 } else { 1u32 }
                    return (if (tag == SourceExpr.MATCH_CASE) { e } else { ARENA_INVALID_ID }, body.ReadValue(body.Operand(e, i)).meta)
                }
            }
        }
        return (ARENA_INVALID_ID, ARENA_INVALID_ID)
    }

    private func NextPattern(body: ChirFuncArena, start: BlockId): (ExprId, BlockId) {
        var b = start
        var limit = body.BlockCount()
        while (limit != 0 && ArenaHasAttr(body.ValueAttributes(body.ReadBlock(b).value), Attribute.MATCH_PATTERN)) {
            limit--
            let term = body.ReadBlock(b).lastExpr
            if (term == ARENA_INVALID_ID) { break }
            if (ArenaKind(body, term) == ExprKind.GOTO && ArenaHasAttr(body.ExprAttributes(term), Attribute.MATCH_PATTERN)) {
                b = body.ReadValue(body.Operand(term, 0)).meta
            } else {
                let pair = NextCase(body, term)
                if (pair[0] != ARENA_INVALID_ID || pair[1] == ARENA_INVALID_ID) { return pair }
                b = pair[1]
            }
        }
        return (ARENA_INVALID_ID, ARENA_INVALID_ID)
    }

    private func ReportMatchTable(body: ChirFuncArena, flow: ArenaRangeAnalysis, table: ExprId, target: BlockId,
        seen: Array<Bool>, findings: ArrayList<ArenaFinding>): Bool {
        if (ArenaHasAttr(body.ExprAttributes(table), Attribute.MATCH_PATTERN)) { return false }
        let cases = TreeMap<Int64, ArrayList<(BlockId, BlockId)>>()
        for (i in 2u32..body.OperandCount(table)) {
            let root = body.ReadValue(body.Operand(table, i)).meta
            if (!ArenaHasAttr(body.ValueAttributes(body.ReadBlock(root).value), Attribute.MATCH_PATTERN)) { continue }
            let term = body.ReadBlock(root).lastExpr
            let entries = ArrayList<BlockId>()
            if (term != ARENA_INVALID_ID && ArenaKind(body, term) == ExprKind.MULTIBRANCH &&
                ArenaHasAttr(body.ExprAttributes(term), Attribute.MATCH_PATTERN)) {
                for (j in body.FirstSuccessor(term)..body.OperandCount(term)) { entries.add(body.ReadValue(body.Operand(term, j)).meta) }
            } else { entries.add(root) }
            let walked = HashSet<BlockId>()
            for (entry in entries) {
                var b = entry
                while (ArenaHasAttr(body.ValueAttributes(body.ReadBlock(b).value), Attribute.MATCH_PATTERN) && walked.add(b)) {
                    if (let Some(id) <- CaseId(body, b)) {
                        if (!cases.contains(id)) { cases[id] = ArrayList<(BlockId, BlockId)>() }
                        cases[id].add((b, root))
                    }
                    let e = body.ReadBlock(b).lastExpr
                    if (e == ARENA_INVALID_ID) { break }
                    if (ArenaKind(body, e) == ExprKind.GOTO && ArenaHasAttr(body.ExprAttributes(e), Attribute.MATCH_PATTERN)) {
                        b = body.ReadValue(body.Operand(e, 0)).meta
                    } else {
                        if (ArenaKind(body, e) == ExprKind.MULTIBRANCH && !ArenaHasAttr(body.ExprAttributes(e), Attribute.MATCH_PATTERN)) { break }
                        let (_, next) = NextCase(body, e)
                        if (next == ARENA_INVALID_ID || CaseId(body, next).isNone()) { break }
                        b = next
                    }
                }
            }
        }
        if (cases.isEmpty()) { return false }
        for ((_, parts) in cases) {
            let excluded = ArrayList<BlockId>()
            for ((b, root) in parts) { if (root != target || !flow.IsReachable(b)) { excluded.add(b) } }
            if (excluded.size == parts.size) {
                var first = excluded[0]
                var last = first
                for (b in excluded) {
                    let pos = ToRange(body.DecodeLocation(body.ReadBlock(b).loc)).begin
                    if (pos < ToRange(body.DecodeLocation(body.ReadBlock(first).loc)).begin) { first = b }
                    if (pos > ToRange(body.DecodeLocation(body.ReadBlock(last).loc)).begin) { last = b }
                }
                CollectBranch(body, table, first, seen, findings, mergedEnd: body.ReadBlock(last).loc)
                for (b in excluded) { seen[Int64(b)] = true }
            } else { for (b in excluded) { CollectBranch(body, table, b, seen, findings) } }
        }
        let fallback = body.ReadValue(body.Operand(table, 1)).meta
        if (!flow.IsReachable(fallback)) { CollectBranch(body, table, fallback, seen, findings) }
        return true
    }

    private func CollectUnused(pkg: ChirArenaPackage, body: ChirFuncArena, analysis: Option<ArenaRangeAnalysis>, skip: UInt8, options: GlobalOptions,
        table: ArenaRuleHeaders, hasUses: Bool, usesReflection: Bool, out: ArrayList<ArenaFinding>): Unit {
        if (body.RootGroup() == ARENA_INVALID_ID) { return }
        let fn = pkg.typeArena.ReadFunction(body.FunctionId())
        let attrs = (fn.attrBits, fn.attrHigh)
        if (skip != UInt8(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)) && !ArenaHasAttr(attrs, Attribute.GENERIC_INSTANTIATED) && !ArenaHasAttr(attrs, Attribute.GENERIC)) {
            let owner = fn.owner
            let genericOwner = if (owner == ARENA_INVALID_ID) { false } else {
                let def = pkg.typeArena.ReadDefinition(owner)
                ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.GENERIC) ||
                    ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.GENERIC_INSTANTIATED)
            }
            if (!genericOwner) {
                let id = body.FunctionId()
                let loc = table.functionLocations[Int64(id)]
                if (loc != 0 && !hasUses && UnusedFunction(pkg, id, options, table.externalFunctions[Int64(id)], usesReflection)) {
                    out.add(ArenaFinding(ArenaRule.UnusedFunction, ARENA_INVALID_ID, loc))
                }
                let root = body.ReadGroup(body.RootGroup())
                for (i in 0..root.paramLen) {
                    let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
                    if (ArenaNumberFor(body, param).kind != UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { continue }
                    let e = body.GetDebugExpr(param)
                    if (e != ARENA_INVALID_ID) {
                        let loc = ArenaAnnotationBits(body, body.ExprAnnotations(e),
                            CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, body.ReadExpr(e).packedLoc)
                        if (loc != 0) { out.add(ArenaFinding(ArenaRule.NothingParameter, e, loc)) }
                    }
                }
            }
        }
        if (ArenaHasAttr(attrs, Attribute.SKIP_ANALYSIS)) { return }
        let flow = analysis ?? return ()
        flow.Visit({ e =>
            let kind = ArenaKind(body, e)
            let result = body.ReadExpr(e).result
            if (DceSkipped(body, body.ExprAnnotations(e)) ||
                (result != ARENA_INVALID_ID && DceSkipped(body, body.ValueAnnotations(result)))) { return }
            let loc = ArenaAnnotationBits(body, body.ExprAnnotations(e),
                CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, body.ReadExpr(e).packedLoc)
            if (loc == 0) { return }
            if (kind == ExprKind.DEBUGEXPR) {
                if (UnusedDebug(body, e, options.enableCompileDebug)) {
                    out.add(ArenaFinding(ArenaRule.UnusedVariable, e, loc, a: body.WordAt(body.Payload(e), 0)))
                }
                return
            }
            if (result == ARENA_INVALID_ID || body.ReadValue(result).userLen != 0 || !UnusedExpression(body, flow, e)) { return }
            if (kind == ExprKind.LAMBDA) {
                out.add(ArenaFinding(ArenaRule.UnusedFunction, e, loc, a: body.WordAt(body.Payload(e), 2)))
            } else if (ExprKindMajor(PlainExprKind(kind)) == ExprMajorKind.UNARY_EXPR ||
                ExprKindMajor(PlainExprKind(kind)) == ExprMajorKind.BINARY_EXPR) {
                out.add(ArenaFinding(ArenaRule.UnusedOperator, e, loc))
            } else { out.add(ArenaFinding(ArenaRule.UnusedExpr, e, loc)) }
        })
    }

    private func UnusedFunction(pkg: ChirArenaPackage, id: FuncId, opts: GlobalOptions, external: Bool, usesReflection: Bool): Bool {
        let fn = pkg.typeArena.ReadFunction(id)
        let attrs = (fn.attrBits, fn.attrHigh)
        if (id == pkg.initFunc || id == pkg.literalInit ||
            ArenaHasAttr(attrs, Attribute.COMPILER_ADD) || ArenaHasAttr(attrs, Attribute.VIRTUAL) ||
            ArenaHasAttr(attrs, Attribute.FINAL)) { return false }
        if (fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) || fn.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) || fn.kind == UInt8(FuncKindIndex(FuncKind.DEFAULT_PARAMETER_FUNC))) {
            return false
        }
        let name = pkg.typeArena.ReadString(fn.name)
        if (name == GLOBAL_VALUE_PREFIX + "user.main" || name.contains("_CNat6Future") || name.contains(ANNOTATION_VAR_POSTFIX)) { return false }
        if (fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY)) && !opts.interpreter) {
            return opts.outputMode == OutputMode.STATIC_LIB || opts.outputMode == OutputMode.SHARED_LIB ||
                (opts.outputMode == OutputMode.OBJ && opts.compileTarget != CompileTarget.EXECUTABLE)
        }
        if (ArenaHasAttr(attrs, Attribute.PUBLIC) && fn.signature != ARENA_INVALID_ID &&
            (pkg.typeArena.ReadType(fn.signature).flags & 2) != 0) { return false }
        if (usesReflection && ArenaHasAttr(attrs, Attribute.PUBLIC) &&
            !ArenaHasAttr(attrs, Attribute.NO_REFLECT_INFO)) { return false }
        return opts.CompileExecutable() || !(external || (!ArenaHasAttr(attrs, Attribute.PRIVATE) && ArenaHasAttr(attrs, Attribute.CONST)))
    }

    private func UsesReflection(pkg: ChirArenaPackage): Bool {
        let types = pkg.typeArena
        for (id in pkg.definitions) {
            let name = types.ReadDefinition(id).packageName
            if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
        }
        for (id in pkg.srcCodeImportedFuncs) {
            let name = types.ReadFunction(id).packageName
            if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
        }
        for (id in pkg.srcCodeImportedVars) {
            let name = types.ReadGlobal(id).packageName
            if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
        }
        return false
    }

    private func UnusedDebug(body: ChirFuncArena, e: ExprId, debug: Bool): Bool {
        let v = body.Operand(e, 0)
        let row = body.ReadValue(v)
        if (DceSkipped(body, body.ValueAnnotations(v)) || row.typeId == ARENA_INVALID_ID ||
            body.Types().ReadType(row.typeId).kind == UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))) { return false }
        if (ArenaValueTag(v) == ARENA_PARAMETER) {
            let name = body.ValueNames(v)[1]
            return row.userLen == 1 && (name == ARENA_INVALID_ID || body.Types().ReadString(name) != "_")
        }
        if (ArenaValueTag(v) != ARENA_LOCAL) { return false }
        if (row.defExpr != ARENA_INVALID_ID && (ArenaKind(body, row.defExpr) == ExprKind.APPLY ||
            ArenaKind(body, row.defExpr) == ExprKind.TRY_APPLY)) {
            let callee = body.Operand(row.defExpr, 0)
            if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                let fn = body.Types().ReadFunction(body.ReadValue(callee).meta)
                if ((fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
                    fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))) &&
                    !ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.STATIC) &&
                    !ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.FOREIGN)) { return false }
            }
        }
        let readonly = ArenaHasAttr(body.ValueAttributes(body.ReadExpr(e).result), Attribute.READONLY)
        if (row.userLen == 2 && body.User(v, 0) == e && ArenaKind(body, body.User(v, 1)) == ExprKind.STORE &&
            (!readonly || debug)) { return true }
        if (body.GetDebugExpr(v) != e) { return false }
        for (i in 0..row.userLen) {
            let user = body.User(v, i)
            match (ArenaKind(body, user)) {
                case ExprKind.DEBUGEXPR => ()
                case ExprKind.LOAD => if (body.ReadValue(body.ReadExpr(user).result).userLen != 0) { return false }
                case ExprKind.STORE =>
                    let group = body.ReadBlock(body.ReadLink(user).parent).group
                    if (body.Operand(user, 0) == v || body.Operand(user, 1) == body.ReadGroup(group).returnValue) { return false }
                case _ => return false
            }
        }
        return true
    }

    private func UnusedExpression(body: ChirFuncArena, flow: ArenaRangeAnalysis, e: ExprId): Bool {
        let kind = ArenaKind(body, e)
        let op = PlainExprKind(kind)
        let result = body.ReadExpr(e).result
        // Legacy stable const analysis marks successfully evaluated operations before DCE.
        let evaluated = (ArenaArith(op) || op == ExprKind.EXP || op == ExprKind.LSHIFT || op == ExprKind.RSHIFT ||
            kind == ExprKind.NUMERIC_CAST) && ArenaNumberFor(body, result).width > 1 && flow.Range(result).Single()
        let safe = evaluated || ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0) != 0
        if (body.IsTerminator(e)) { return op != kind && safe }
        if (safe) { return true }
        match (ExprKindMajor(kind)) {
            case ExprMajorKind.UNARY_EXPR => return kind != ExprKind.NEG || ArenaOverflow(body, e) != OverflowStrategy.THROWING
            case ExprMajorKind.BINARY_EXPR =>
                if (kind == ExprKind.MOD || kind == ExprKind.DIV || kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT) { return false }
                return !(ArenaArith(kind) || kind == ExprKind.EXP) || ArenaOverflow(body, e) != OverflowStrategy.THROWING
            case _ => return kind == ExprKind.LOAD || kind == ExprKind.GET_ELEMENT_REF || kind == ExprKind.LAMBDA ||
                kind == ExprKind.CONSTANT || kind == ExprKind.TUPLE || kind == ExprKind.FIELD || kind == ExprKind.VARRAY
        }
    }

    private func ReportUnusedGlobals(pkg: ChirArenaPackage, table: ArenaRuleHeaders): Unit {
        let globalUses = pkg.globalUses
        for (g in pkg.globals) {
            let row = pkg.typeArena.ReadGlobal(g)
            let i = Int64(g)
            if (row.initializerKind == 0 || table.globalLocations[i] == 0 || table.suppressGlobal[i]) { continue }
            let uses = globalUses.get(g)
            let unused = if (let Some(users) <- uses) {
                users.size == 1 && ArenaKind(pkg.GetBody(users[0][0]).getOrThrow(), users[0][1]) == ExprKind.STORE
            } else { ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.READONLY) || ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.CONST) }
            if (unused) {
                let (valid, range) = ToRangeIfNotZero(pkg.typeArena.DecodeFunctionLocation(table.globalLocations[i]))
                if (valid && !IsCrossPackage(range.begin, pkg.name, diag)) {
                    diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_variable, range, pkg.typeArena.ReadString(row.sourceName)).Emit()
                }
            }
        }
    }

    private func CollectBranch(body: ChirFuncArena, e: ExprId, block: BlockId, seen: Array<Bool>,
        out: ArrayList<ArenaFinding>, mergedEnd!: UInt64 = 0): Unit {
        let row = body.ReadBlock(block)
        if (seen[Int64(block)] || DceSkipped(body, body.ValueAnnotations(row.value)) ||
            DceSkipped(body, body.ExprAnnotations(e))) { return }
        let source = body.WordAt(body.Payload(e), 0)
        let loc = ArenaAnnotationBits(body, body.ValueAnnotations(row.value), CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, row.loc)
        if (body.DecodeLocation(loc).GetBeginPos().IsZero()) { return }
        seen[Int64(block)] = true
        let nested = row.lastExpr
        if (source == UInt64(SourceExprIndex(SourceExpr.IF_EXPR)) && ArenaKind(body, e) == ExprKind.BRANCH &&
            body.Operand(e, 2) == row.value && nested != ARENA_INVALID_ID && ArenaKind(body, nested) == ExprKind.BRANCH &&
            body.WordAt(body.Payload(nested), 0) == source) {
            let a = body.DecodeLocation(row.loc)
            let b = body.DecodeLocation(body.ReadExpr(nested).packedLoc)
            if (a.GetFileID() == b.GetFileID() && a.GetBeginPos() == b.GetBeginPos() && a.GetEndPos() == b.GetEndPos()) {
                for (i in 1u32..3u32) { CollectBranch(body, nested, body.ReadValue(body.Operand(nested, i)).meta, seen, out) }
                return
            }
        }
        out.add(ArenaFinding(ArenaRule.Branch, e, if (mergedEnd == 0) { loc } else { row.loc }, a: source, b: mergedEnd))
    }

    private func CheckExpression(body: ChirFuncArena, flow: ArenaRangeAnalysis, e: ExprId,
        out: ArrayList<ArenaFinding>): Unit {
        let expr = body.ReadExpr(e)
        let kind = PlainExprKind(ArenaKind(body, e))
        if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
            flow.VArrayTarget(e, outOfBounds: { _, range, length, dimension =>
                out.add(ArenaFinding(ArenaRule.Bounds, e, expr.packedLoc, a: range.lo, b: length,
                    upper: range.hi, dimension: dimension))
            })
            return
        }
        if (let Some(length) <- flow.ArrayAccessLength(e)) {
            let index = body.Operand(e, 2)
            let num = flow.Number(index)
            let r = flow.Range(index)
            if (num.IndexTarget(r, length) == 1) {
                out.add(ArenaFinding(ArenaRule.Bounds, e, expr.packedLoc, a: r.lo, b: length, upper: r.hi))
            }
            return
        }
        if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && body.FirstSuccessor(e) == 8) {
            let callee = body.Operand(e, 0)
            if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                let types = body.Types()
                let fn = types.ReadFunction(body.ReadValue(callee).meta)
                if (fn.owner != ARENA_INVALID_ID && fn.sourceName != ARENA_INVALID_ID && fn.packageName != ARENA_INVALID_ID &&
                    types.ReadString(fn.sourceName) == "init" && types.ReadString(fn.packageName) == "std.core") {
                    let owner = types.ReadDefinition(fn.owner)
                    let arg = body.Operand(e, 4)
                    let num = flow.Number(arg)
                    let r = flow.Range(arg)
                    if (owner.sourceName != ARENA_INVALID_ID && types.ReadString(owner.sourceName) == "Range" &&
                        num.sign != 0 && r.Single() && num.Bits(r.lo) == 0) { out.add(ArenaFinding(ArenaRule.Step, e, expr.packedLoc)) }
                }
            }
            return
        }
        if (!ArenaArith(kind) && kind != ExprKind.LSHIFT && kind != ExprKind.RSHIFT && kind != ExprKind.EXP &&
            kind != ExprKind.NUMERIC_CAST && kind != ExprKind.TRY_NUMERIC_CAST) { return }
        let num = flow.Number(expr.result)
        if (num.width == 0 || num.kind == 15) { return }
        let left = body.Operand(e, 0)
        let x = flow.Range(left)
        let leftNum = flow.Number(left)
        if (leftNum.width == 0) { return }
        if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.TRY_NUMERIC_CAST) {
            if (!x.Single() || ArenaOverflow(body, e) != OverflowStrategy.THROWING) { return }
            let cast = leftNum.Cast(x.lo, num, OverflowStrategy.THROWING)
            if (cast.isOverflow) { out.add(ArenaFinding(ArenaRule.Cast, e, expr.packedLoc, a: x.lo)) }
            return
        }
        let right = if (kind == ExprKind.NEG) { left } else { body.Operand(e, 1) }
        let y = flow.Range(right)
        let rightNum = flow.Number(right)
        if (!y.Single() || rightNum.width == 0) { return }
        if (kind == ExprKind.DIV || kind == ExprKind.MOD) {
            if (rightNum.Bits(y.lo) == 0) {
                out.add(ArenaFinding(ArenaRule.Divisor, e, expr.packedLoc))
                return
            }
        }
        if (kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT) {
            if (y.lo < rightNum.sign || rightNum.Bits(y.lo) >= num.width) {
                out.add(ArenaFinding(ArenaRule.Shift, e, expr.packedLoc, a: y.lo))
            }
            return
        }
        if (!x.Single() || ArenaOverflow(body, e) != OverflowStrategy.THROWING) { return }
        let overflow = if (kind == ExprKind.EXP) {
            OverflowChecker.IsExpOverflow(BCHIRCellFromUInt64(leftNum.Bits(x.lo)), rightNum.Bits(y.lo),
                OverflowStrategy.THROWING).isOverflow
        } else { ArenaArithmeticPoint(num, kind, x.lo, y.lo, OverflowStrategy.THROWING).isOverflow }
        if (overflow) { out.add(ArenaFinding(ArenaRule.Overflow, e, expr.packedLoc, a: x.lo, b: y.lo)) }
    }

    private func CollectDead(pkg: ChirArenaPackage, body: ChirFuncArena, out: ArrayList<ArenaFinding>): Unit {
        // Structural reachability deliberately walks both arms of a branch. A
        // constant untaken arm is diagnosed separately at its source construct.
        let seen = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        let work = ArrayList<BlockId>()
        for (g in 0..body.GroupCount()) {
            let entry = body.ReadGroup(g).entry
            if (entry != ARENA_INVALID_ID) { work.add(entry); seen[Int64(entry)] = true }
        }
        var i = 0
        while (i < work.size) { AddNeighbors(body, work[i], false, work, seen); i++ }
        // The translator can identify an earlier terminating expression in a
        // different block. Preserve the once-per-function warning for this map.
        for (b in 0..body.BlockCount()) {
            let row = body.ReadBlock(b)
            if (row.group == ARENA_INVALID_ID || seen[Int64(b)] || row.predLen != 0 ||
                ArenaHasAttr(body.ValueAttributes(row.value), Attribute.UNREACHABLE)) { continue }
            let key = (UInt64(body.FunctionId()) << 32) | UInt64(b)
            if (let Some(e) <- pkg.maybeUnreachable.get(key)) {
                if (DeadExpression(pkg.name, body, b, body.ReadExpr(e).packedLoc, [], true, out)) { break }
            }
        }
        let components = ArrayList<(UInt64, ArrayList<BlockId>)>()
        for (b in 0..body.BlockCount()) {
            if (seen[Int64(b)] || body.ReadBlock(b).group == ARENA_INVALID_ID) { continue }
            let blocks = ArrayList<BlockId>([b])
            seen[Int64(b)] = true
            i = 0
            while (i < blocks.size) { AddNeighbors(body, blocks[i], true, blocks, seen); i++ }
            sort(blocks, by: { a: BlockId, b: BlockId =>
                if (EarlierRoot(body, a, b)) { Ordering.LT } else if (EarlierRoot(body, b, a)) { Ordering.GT } else { Ordering.EQ }
            })
            components.add((RootLocation(body, blocks[0]), blocks))
        }
        sort(components, by: { a, b =>
            let x = ToRange(body.DecodeLocation(a[0])).begin
            let y = ToRange(body.DecodeLocation(b[0])).begin
            if (x < y) { Ordering.LT } else if (x > y) { Ordering.GT } else { Ordering.EQ }
        })
        let merged = ArrayList<(UInt64, ArrayList<BlockId>)>()
        for ((root, blocks) in components) {
            var absorbed = false
            for ((outer, region) in merged) {
                if (body.ReadBlock(region[0]).group != body.ReadBlock(blocks[0]).group || ContainsLocation(body, outer, root)) { continue }
                if (RegionContains(body, region, root)) { region.add(all: blocks); absorbed = true; break }
            }
            if (!absorbed) { merged.add((root, blocks)) }
        }
        for ((root, region) in merged) {
            if (root == 0) { continue }
            let hints = ArrayList<UInt64>()
            for (b in region) {
                let row = body.ReadBlock(b)
                var skipped = row.predLen != 0
                for (j in 0..row.predLen) {
                    let e = body.ReadBlock(body.Predecessor(b, j)).lastExpr
                    if (e == ARENA_INVALID_ID || !DceSkipped(body, body.ExprAnnotations(e))) { skipped = false; break }
                }
                if (skipped) {
                    var loc = row.loc
                    var e = row.firstExpr
                    while (loc == 0 && e != ARENA_INVALID_ID) { loc = body.ReadExpr(e).packedLoc; e = body.ReadLink(e).next }
                    if (ContainsLocation(body, loc, root)) { hints.add(loc) }
                }
            }
            let group = body.ReadGroup(body.ReadBlock(region[0]).group)
            for (j in 0..group.blockLen) {
                let term = body.ReadBlock(ArenaBlockAt(body, group, j)).lastExpr
                if (term != ARENA_INVALID_ID && ArenaKind(body, term) == ExprKind.BRANCH &&
                    body.WordAt(body.Payload(term), 0) == UInt64(SourceExprIndex(SourceExpr.IF_EXPR)) &&
                    ContainsLocation(body, body.ReadExpr(term).packedLoc, root)) { hints.add(body.ReadExpr(term).packedLoc) }
            }
            let ranges = hints.toArray()
            for (b in region) { if (DeadExpression(pkg.name, body, b, root, ranges, false, out)) { break } }
        }
    }

    private func ContainsLocation(body: ChirFuncArena, outer: UInt64, inner: UInt64): Bool {
        if (outer == 0 || inner == 0) { return false }
        let span = ToRange(body.DecodeLocation(outer))
        let pos = ToRange(body.DecodeLocation(inner)).begin
        return span.begin.fileID == pos.fileID && span.begin <= pos && span.end >= pos
    }

    private func RegionContains(body: ChirFuncArena, region: ArrayList<BlockId>, loc: UInt64): Bool {
        for (b in region) {
            var e = body.ReadBlock(b).firstExpr
            while (e != ARENA_INVALID_ID) {
                if (ContainsLocation(body, body.ReadExpr(e).packedLoc, loc)) { return true }
                e = body.ReadLink(e).next
            }
        }
        return false
    }

    private func RootLocation(body: ChirFuncArena, block: BlockId): UInt64 {
        let row = body.ReadBlock(block)
        if (row.loc != 0) { return row.loc }
        if (row.lastExpr != ARENA_INVALID_ID && body.ReadExpr(row.lastExpr).packedLoc != 0) { return body.ReadExpr(row.lastExpr).packedLoc }
        for (i in 0..row.predLen) {
            let term = body.ReadBlock(body.Predecessor(block, i)).lastExpr
            if (term != ARENA_INVALID_ID && body.ReadExpr(term).packedLoc != 0) { return body.ReadExpr(term).packedLoc }
        }
        let term = row.lastExpr
        if (term != ARENA_INVALID_ID) {
            for (j in body.FirstSuccessor(term)..body.OperandCount(term)) {
                var e = body.ReadBlock(body.ReadValue(body.Operand(term, j)).meta).firstExpr
                while (e != ARENA_INVALID_ID) {
                    if (body.ReadExpr(e).packedLoc != 0) { return body.ReadExpr(e).packedLoc }
                    e = body.ReadLink(e).next
                }
            }
        }
        return 0
    }

    private func EarlierRoot(body: ChirFuncArena, a: BlockId, b: BlockId): Bool {
        let x = body.ReadBlock(a)
        let y = body.ReadBlock(b)
        if ((x.predLen == 0) != (y.predLen == 0)) { return x.predLen == 0 }
        if (x.loc == 0 || y.loc == 0) { return x.loc != 0 }
        return ToRange(body.DecodeLocation(x.loc)).begin < ToRange(body.DecodeLocation(y.loc)).begin
    }

    private func AddNeighbors(body: ChirFuncArena, block: BlockId, both: Bool, work: ArrayList<BlockId>, seen: Array<Bool>): Unit {
        let row = body.ReadBlock(block)
        let add = { b: BlockId => if (!seen[Int64(b)]) { seen[Int64(b)] = true; work.add(b) } }
        if (both) { for (p in 0..row.predLen) { add(body.Predecessor(block, p)) } }
        let e = row.lastExpr
        if (e != ARENA_INVALID_ID) {
            for (j in body.FirstSuccessor(e)..body.OperandCount(e)) { add(body.ReadValue(body.Operand(e, j)).meta) }
        }
    }

    private func HasNothingOperand(body: ChirFuncArena, e: ExprId): Bool {
        for (i in 0..body.FirstSuccessor(e)) {
            if (ArenaNumberFor(body, body.Operand(e, i)).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { return true }
        }
        return false
    }

    private func PreferSource(body: ChirFuncArena, e: ExprId): Bool {
        let result = body.ReadExpr(e).result
        if (result == ARENA_INVALID_ID || body.ReadValue(result).userLen == 0) { return true }
        let first = body.User(result, 0)
        let kind = ArenaKind(body, first)
        if (kind == ExprKind.STORE) { return body.ReadValue(result).userLen == 1 && body.ReadExpr(first).packedLoc == 0 }
        if (kind != ExprKind.TUPLE && kind != ExprKind.APPLY && kind != ExprKind.RAW_ARRAY_LITERAL_INIT) { return false }
        for (i in 0..body.ReadValue(result).userLen) {
            let user = body.User(result, i)
            if (ArenaKind(body, user) != kind || !HasNothingOperand(body, user)) { return false }
        }
        return true
    }

    private func DeadExpression(pkg: String, body: ChirFuncArena, block: BlockId, root: UInt64, hints: Array<UInt64>,
        marked: Bool, out: ArrayList<ArenaFinding>): Bool {
        let row = body.ReadBlock(block)
        // Synthesized continuations can have a packed location with only a begin position.
        let (hasRoot, rootRange) = ToRangeIfNotZero(body.DecodeLocation(root))
        if (!hasRoot || (!marked && DceSkipped(body, body.ValueAnnotations(row.value)))) { return false }
        var e = row.firstExpr
        while (e != ARENA_INVALID_ID) {
            let expr = body.ReadExpr(e)
            let kind = ArenaKind(body, e)
            let warning = ArenaAnnotationBits(body, body.ExprAnnotations(e), CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, 0)
            let arithmetic = ExprKindMajor(kind) == ExprMajorKind.BINARY_EXPR ||
                (PlainExprKind(kind) != kind && (!marked || kind != ExprKind.TRY_NEG))
            let hasWarning = warning != 0 && ToRangeIfNotZero(body.DecodeLocation(warning))[0]
            let useHint = hasWarning && kind != ExprKind.DEBUGEXPR && !(arithmetic && !HasNothingOperand(body, e))
            let source = if (useHint) { warning } else { expr.packedLoc }
            let (hasSource, range) = ToRangeIfNotZero(body.DecodeLocation(source))
            if (hasSource && (useHint || (hasWarning && arithmetic) ||
                (PreferSource(body, e) && !IsCrossPackage(range.begin, pkg, diag)))) {
                var hint = root
                var terminal = rootRange
                for (h in hints) {
                    let (hasCandidate, candidate) = ToRangeIfNotZero(body.DecodeLocation(h))
                    if (hasCandidate && range.begin > candidate.end && terminal.begin > candidate.begin) { hint = h; terminal = candidate }
                }
                if (range.begin == terminal.begin || (!marked && range.begin > terminal.begin && range.begin <= terminal.end) ||
                    DceSkipped(body, body.ExprAnnotations(e)) || IsCrossPackage(terminal.begin, pkg, diag)) { return false }
                if (kind == ExprKind.CONSTANT && ArenaHasAttr(body.ValueAttributes(expr.result), Attribute.COMPILER_ADD) &&
                    body.Types().ReadConstant(body.ReadValue(body.Operand(e, 0)).meta).kind == UInt8(LiteralKindIndex(LiteralKind.UNIT))) { return false }
                let flags = (if (useHint) { 1u64 } else { 0u64 }) | (if (marked) { 2u64 } else { 0u64 })
                out.add(ArenaFinding(ArenaRule.Dead, e, source, a: hint, b: flags))
                return true
            }
            e = body.ReadLink(e).next
        }
        return false
    }

    private func Replay(packageName: String, body: ChirFuncArena, f: ArenaFinding, targetPtrBits: UInt64): Unit {
        var loc = if (f.expr == ARENA_INVALID_ID) { body.Types().DecodeFunctionLocation(f.loc) } else { body.DecodeLocation(f.loc) }
        match (f.rule) {
            case ArenaRule.Branch => if (f.b != 0) { loc.SetEndPos(body.DecodeLocation(f.b).GetEndPos()) }
            case _ => ()
        }
        let (validRange, range) = ToRangeIfNotZero(loc)
        let isAssign = match (f.rule) {
            case ArenaRule.Assign => true
            case _ => false
        }
        if (!isAssign && !validRange) { return }
        let kind = if (f.expr == ARENA_INVALID_ID) { ExprKind.EXIT } else { PlainExprKind(ArenaKind(body, f.expr)) }
        match (f.rule) {
            case ArenaRule.Divisor =>
                let action = if (kind == ExprKind.DIV) { "divide" } else { "modulo" }
                let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_divisor_is_zero, range, action)
                report.AddMainHintArguments(action)
                report.Emit()
            case ArenaRule.Bounds =>
                let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_idx_out_of_bounds, range)
                let intrinsic = kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC
                let first = if (intrinsic && ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(f.expr), 1))) ==
                    IntrinsicKind.VARRAY_GET) { 1u32 } else { 2u32 }
                let num = ArenaNumberFor(body, body.Operand(f.expr, first + f.dimension), targetPtrBits: targetPtrBits)
                report.AddMainHintArguments(ArenaBoundsHint(num, ArenaInterval(f.a, f.upper), f.b, f.dimension))
                report.Emit()
            case ArenaRule.Shift =>
                let num = ArenaNumberFor(body, body.Operand(f.expr, 0), targetPtrBits: targetPtrBits)
                let rhs = ArenaNumberFor(body, body.Operand(f.expr, 1), targetPtrBits: targetPtrBits)
                let name = TypeKindName(ArenaWireTypeKind(num.kind))
                let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_shift_length_overflow, range)
                report.AddMainHintArguments(rhs.Text(f.a), name)
                report.AddNote(if (f.a < rhs.sign) { "right operand can not be negative" }
                    else { "the type of left operand is ${name}, the most bits that expected to shift are ${num.width - 1}" })
                report.Emit()
            case ArenaRule.Cast | ArenaRule.Overflow =>
                let num = ArenaNumberFor(body, body.ReadExpr(f.expr).result, targetPtrBits: targetPtrBits)
                let name = TypeKindName(ArenaWireTypeKind(num.kind))
                let note = "range of ${name} is ${num.Text(0)} ~ ${num.Text(num.mask)}"
                let src = ArenaNumberFor(body, body.Operand(f.expr, 0), targetPtrBits: targetPtrBits)
                let left = "${TypeKindName(ArenaWireTypeKind(src.kind))}(${src.Text(f.a)})"
                if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.TRY_NUMERIC_CAST) {
                    let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_typecast_overflow, range)
                    report.AddMainHintArguments(left, name)
                    report.AddNote(note)
                    report.Emit()
                } else {
                    let token = ArenaRuleToken(kind)
                    let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_arithmetic_operator_overflow, range, token)
                    if (kind == ExprKind.NEG) { report.AddMainHintArguments("-" + left) }
                    else {
                        let rhs = ArenaNumberFor(body, body.Operand(f.expr, 1), targetPtrBits: targetPtrBits)
                        report.AddMainHintArguments("${left} ${token} ${TypeKindName(ArenaWireTypeKind(rhs.kind))}(${rhs.Text(f.b)})")
                    }
                    report.AddNote(note)
                    report.Emit()
                }
            case ArenaRule.UnusedFunction | ArenaRule.UnusedVariable | ArenaRule.UnusedExpr | ArenaRule.UnusedOperator =>
                if (IsCrossPackage(range.begin, packageName, diag)) { return }
                match (f.rule) {
                    case ArenaRule.UnusedExpr => diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_expression, range).Emit()
                    case ArenaRule.UnusedOperator =>
                        let token = match (kind) {
                            case ExprKind.NOT => "!"
                            case ExprKind.BITNOT => "~"
                            case ExprKind.LSHIFT => "<<"
                            case ExprKind.RSHIFT => ">>"
                            case ExprKind.BITAND => "&"
                            case ExprKind.BITOR => "|"
                            case ExprKind.BITXOR => "^"
                            case ExprKind.LT => "<"
                            case ExprKind.GT => ">"
                            case ExprKind.LE => "<="
                            case ExprKind.GE => ">="
                            case ExprKind.EQUAL => "=="
                            case ExprKind.NOTEQUAL => "!="
                            case ExprKind.AND => "&&"
                            case ExprKind.OR => "||"
                            case _ => ArenaRuleToken(kind)
                        }
                        diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_operator, range, token).Emit()
                    case ArenaRule.UnusedVariable =>
                        let name = if (UInt32(f.a) == ARENA_INVALID_ID) { "" } else { body.Types().ReadString(UInt32(f.a)) }
                        diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_variable, range, name).Emit()
                    case _ =>
                        let name = if (f.expr == ARENA_INVALID_ID) {
                            let fn = body.Types().ReadFunction(body.FunctionId())
                            if (fn.kind == UInt8(FuncKindIndex(FuncKind.GETTER))) { "get" }
                            else if (fn.kind == UInt8(FuncKindIndex(FuncKind.SETTER))) { "set" }
                            else { body.Types().ReadString(fn.sourceName) }
                        } else if (UInt32(f.a) != ARENA_INVALID_ID) { body.Types().ReadString(UInt32(f.a)) } else { "" }
                        if (name == "main") { diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_function_main, range).Emit() }
                        else { diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unused_function, range, name).Emit() }
                }
            case ArenaRule.NothingParameter =>
                if (!IsCrossPackage(range.begin, packageName, diag)) {
                    diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable_function, range).Emit()
                }
            case ArenaRule.Step => diag.DiagnoseRefactor(DiagKindRefactor.chir_step_non_zero_range, range).Emit()
            case ArenaRule.Assign => diag.DiagnoseRefactor(DiagKindRefactor.chir_cannot_assign_initialized_let_variable, ToPosition(loc)).Emit()
            case ArenaRule.Branch =>
                if (IsCrossPackage(range.begin, packageName, diag)) { return }
                let source = CHIRSourceExprFromIndex(Int64(f.a))
                match (source) {
                    case SourceExpr.QUEST | SourceExpr.BINARY => diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable_expression, range).Emit()
                    case SourceExpr.MATCH_EXPR | SourceExpr.MATCH_CASE => diag.DiagnoseRefactor(DiagKindRefactor.chir_unreachable_pattern, range).Emit()
                    case _ =>
                        if (kind == ExprKind.MULTIBRANCH && source == SourceExpr.OTHER) {
                            diag.DiagnoseRefactor(DiagKindRefactor.chir_unreachable_pattern, range).Emit()
                            return
                        }
                        let word = match (source) {
                            case SourceExpr.IF_EXPR => "if"
                            case SourceExpr.WHILE_EXPR => "while"
                            case SourceExpr.FOR_IN_EXPR => "for"
                            case _ => ""
                        }
                        let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable_block_in_expression, range, word)
                        report.AddMainHintArguments(word)
                        report.Emit()
                }
            case ArenaRule.Dead =>
                let (hasHint, hint) = ToRangeIfNotZero(body.DecodeLocation(f.a))
                if (!hasHint || range.begin.IsZero() || range.end.IsZero() || IsCrossPackage(range.begin, packageName, diag) ||
                    IsCrossPackage(hint.begin, packageName, diag)) { return }
                let op = ExprKindMajor(kind) == ExprMajorKind.BINARY_EXPR || ExprKindMajor(kind) == ExprMajorKind.UNARY_EXPR
                let call = kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY || kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC
                let report = if ((f.b & 1) != 0 && (op || call)) {
                    let token = if (op) { "operator" } else { "call" }
                    let r = diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable, range, token)
                    r.AddMainHintArguments(token)
                    r
                } else { diag.DiagnoseRefactor(DiagKindRefactor.chir_dce_unreachable_expression_hint, range) }
                if ((f.b & 2) != 0 || range.begin.fileID != hint.begin.fileID ||
                    range.end < hint.begin || hint.end < range.begin) {
                    report.AddHint(hint)
                }
                report.Emit()
        }
    }

    // Each tracked source 'let' has a may-initialized bit. The CFG for variable
    // initialization includes both arms even when constant propagation excludes one.
    private func CheckAssignments(body: ChirFuncArena, out: ArrayList<ArenaFinding>): Unit {
        let rootEntry = ArenaCallableEntry(body, body.RootGroup())
        if (rootEntry == ARENA_INVALID_ID) { return }
        let slots = Array<Int64>(Int64(body.ValueCount()), repeat: -1)
        var count = 0
        for (e in 0..body.ExprCount()) {
            if (body.IsDeleted(e)) { continue }
            let kind = ArenaKind(body, e)
            if (kind != ExprKind.ALLOCATE && kind != ExprKind.TRY_ALLOCATE) { continue }
            let value = body.ReadExpr(e).result
            if (ArenaHasAttr(body.ValueAttributes(value), Attribute.READONLY) && body.GetDebugExpr(value) != ARENA_INVALID_ID) {
                slots[ArenaIndexOfValue(value)] = count
                count++
            }
        }
        if (count == 0) { return }
        let words = (count + 63) / 64
        let states = Array<UInt64>(words * Int64(body.BlockCount()), repeat: 0)
        let state = Array<UInt64>(words, repeat: 0)
        let reached = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        let work = ArrayList<BlockId>([rootEntry])
        reached[Int64(rootEntry)] = true
        let visit = { block: BlockId, report: Bool =>
            states.copyTo(state, Int64(block) * words, 0, words)
            var e = body.ReadBlock(block).firstExpr
            while (e != ARENA_INVALID_ID) {
                let kind = ArenaKind(body, e)
                if (kind == ExprKind.ALLOCATE || kind == ExprKind.STORE) {
                    let value = if (kind == ExprKind.STORE) { body.Operand(e, 1) } else { body.ReadExpr(e).result }
                    let idx = slots[ArenaIndexOfValue(value)]
                    if (idx >= 0) {
                        let mask = 1u64 << UInt64(idx % 64)
                        let w = idx / 64
                        if (kind == ExprKind.ALLOCATE) { state[w] &= UInt64.Max ^ mask }
                        else {
                            if (report && (state[w] & mask) != 0) { out.add(ArenaFinding(ArenaRule.Assign, e, body.ReadExpr(e).packedLoc)) }
                            state[w] |= mask
                        }
                    }
                }
                if (!report) {
                    let groups = body.OwnedGroups(e)
                    for (i in 0..groups.len) {
                        let entry = ArenaCallableEntry(body, body.IdAt(groups, i))
                        if (entry != ARENA_INVALID_ID && !reached[Int64(entry)]) {
                            work.add(entry)
                            reached[Int64(entry)] = true
                        }
                    }
                }
                if (!body.IsTerminator(e) && ArenaNothingResult(body, e)) { break }
                if (!report && body.IsTerminator(e)) {
                    for (j in ArenaAssignmentFirstSuccessor(body, e)..body.OperandCount(e)) {
                        let next = body.ReadValue(body.Operand(e, j)).meta
                        var changed = !reached[Int64(next)]
                        for (w in 0..words) {
                            let at = Int64(next) * words + w
                            let bits = states[at] | state[w]
                            if (bits != states[at]) { states[at] = bits; changed = true }
                        }
                        if (changed) { work.add(next); reached[Int64(next)] = true }
                    }
                }
                e = body.ReadLink(e).next
            }
        }
        while (!work.isEmpty()) {
            let block = work[work.size - 1]
            work.remove(at: work.size - 1)
            visit(block, false)
        }
        for (b in 0..body.BlockCount()) { if (reached[Int64(b)]) { visit(b, true) } }
    }
}

private func ArenaConstructor(fn: FuncSlot): Bool {
    return fn.kind >= UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
        fn.kind <= UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)) &&
        !ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.STATIC)
}

private func ArenaReceiver(body: ChirFuncArena, value: ValId): Bool {
    let root = body.ReadGroup(body.RootGroup())
    if (root.paramLen == 0) { return false }
    let receiver = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
    let types = body.Types()
    let fn = types.ReadFunction(body.FunctionId())
    var v = value
    var remaining = body.ExprCount()
    while (v != receiver && remaining > 0) {
        remaining--
        let def = body.ReadValue(v).defExpr
        if (def == ARENA_INVALID_ID) { return false }
        let kind = ArenaKind(body, def)
        if (kind == ExprKind.CLASS_STATIC_CAST) { v = body.Operand(def, 0); continue }
        if ((fn.kind != UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
            fn.kind != UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))) ||
            ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.FOREIGN)) { return false }
        if (kind == ExprKind.LOAD) { return body.Operand(def, 0) == root.returnValue }
        if (kind == ExprKind.INTRINSIC && ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(def), 1))) == IntrinsicKind.REGISTER_FINALIZER) {
            v = body.Operand(def, 0)
            continue
        }
        if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && body.FirstSuccessor(def) > 1) {
            let callee = body.Operand(def, 0)
            if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                let called = types.ReadFunction(body.ReadValue(callee).meta)
                if ((called.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
                    called.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))) &&
                    !ArenaHasAttr((called.attrBits, called.attrHigh), Attribute.FOREIGN) &&
                    !ArenaHasAttr((called.attrBits, called.attrHigh), Attribute.STATIC)) {
                    v = body.Operand(def, 1)
                    continue
                }
            }
        }
        return false
    }
    return v == receiver
}

private enum ArenaFieldOp { | Read | Write | Delegate | Super | Exit }
private struct ArenaFieldEffect {
    let op: ArenaFieldOp
    let fn: FuncId
    let expr: ExprId
    let slot: Int64
    let lineBit: Int64
    init(op: ArenaFieldOp, fn: FuncId, expr: ExprId, slot!: Int64 = -1, lineBit!: Int64 = -1) {
        this.op = op; this.fn = fn; this.expr = expr; this.slot = slot; this.lineBit = lineBit
    }
}

// May-initialized, may-uninitialized, and reaching assignment lines are bit
// planes in the same flat row. Each distinct (member, source line) gets a bit.
private class ArenaConstructorCheck {
    private let pkg: ChirArenaPackage
    private let body: ChirFuncArena
    private let fn: FuncSlot
    private let members = ArrayList<UInt32>()
    private var inherited = 0
    private let lines = ArrayList<(Int64, UInt32)>()
    private let lineBits = HashMap<UInt64, Int64>()
    private let effects = ArrayList<ArenaFieldEffect>()
    private let terminators: Array<ExprId>
    private let starts: Array<Int64>
    private let reports = ArrayList<(ArenaFieldEffect, ArenaSpan)>()
    private let details = ArenaBuffer<UInt32>(0)

    init(pkg: ChirArenaPackage, body: ChirFuncArena) {
        this.pkg = pkg
        this.body = body
        fn = pkg.typeArena.ReadFunction(body.FunctionId())
        terminators = Array<ExprId>(Int64(body.BlockCount()), repeat: ARENA_INVALID_ID)
        starts = Array<Int64>(Int64(body.BlockCount()) + 1, repeat: 0)
        if (fn.owner == ARENA_INVALID_ID || !ArenaConstructor(fn)) { return }
        let chain = ArrayList<DefSlot>()
        var owner = fn.owner
        while (owner != ARENA_INVALID_ID) {
            let def = pkg.typeArena.ReadDefinition(owner)
            chain.add(def)
            owner = if (def.superClass == ARENA_INVALID_ID) { ARENA_INVALID_ID }
                else { pkg.typeArena.ReadType(def.superClass).defId }
            ArenaRequire(chain.size <= Int64(pkg.typeArena.DefinitionCount()), "cyclic superclass chain")
        }
        var i = chain.size
        while (i > 0) {
            i--
            if (i == 0) { inherited = members.size }
            for (j in 0..chain[i].members.len) {
                members.add(pkg.typeArena.DeclarationIdAt(chain[i].members, j))
            }
        }
        if (members.isEmpty()) { return }
        let activeInit = HashSet<FuncId>()
        for (b in 0..body.BlockCount()) {
            starts[Int64(b)] = effects.size
            if (body.ReadBlock(b).group == body.RootGroup()) { terminators[Int64(b)] = Collect(body, b, activeInit) }
        }
        starts[Int64(body.BlockCount())] = effects.size
        Solve()
    }

    private func Field(body: ChirFuncArena, location: ValId): Int64 {
        var v = location
        var remaining = body.ExprCount()
        while (remaining > 0) {
            remaining--
            let def = body.ReadValue(v).defExpr
            if (def == ARENA_INVALID_ID || ArenaKind(body, def) != ExprKind.GET_ELEMENT_REF) { break }
            v = body.Operand(def, 0)
            if (ArenaReceiver(body, v)) { return Int64(body.WordAt(body.Payload(def), 0)) }
        }
        return -1
    }

    private func Collect(owner: ChirFuncArena, b: BlockId, active: HashSet<FuncId>): ExprId {
        let id = owner.FunctionId()
        var e = owner.ReadBlock(b).firstExpr
        while (e != ARENA_INVALID_ID) {
            let kind = ArenaKind(owner, e)
            if (kind == ExprKind.STORE_ELEMENT_REF) {
                let dest = owner.Operand(e, 1)
                let path = owner.Payload(e)
                let direct = ArenaReceiver(owner, dest)
                let field = if (direct) { Int64(owner.WordAt(path, 0)) } else { Field(owner, dest) }
                if (field >= 0 && field < members.size) {
                    if (direct && path.len == 1) {
                        let line = owner.DecodeLocation(owner.ReadExpr(e).packedLoc).GetBeginPos().line
                        let key = (UInt64(field) << 32) | UInt64(line)
                        if (!lineBits.contains(key)) { lineBits[key] = lines.size; lines.add((field, line)) }
                        effects.add(ArenaFieldEffect(ArenaFieldOp.Write, id, e, slot: field, lineBit: lineBits[key]))
                    } else { effects.add(ArenaFieldEffect(ArenaFieldOp.Read, id, e, slot: field)) }
                }
            } else if (kind == ExprKind.LOAD) {
                let field = Field(owner, owner.Operand(e, 0))
                if (field >= 0 && field < members.size) { effects.add(ArenaFieldEffect(ArenaFieldOp.Read, id, e, slot: field)) }
            } else if (kind == ExprKind.APPLY) {
                let callee = owner.Operand(e, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                    let called = owner.ReadValue(callee).meta
                    let row = pkg.typeArena.ReadFunction(called)
                    if (owner.WordAt(owner.Payload(e), 2) != 0) {
                        effects.add(ArenaFieldEffect(ArenaFieldOp.Super, id, e))
                    } else if (row.owner == fn.owner && ArenaConstructor(row) && owner.FirstSuccessor(e) > 1 &&
                        ArenaReceiver(owner, owner.Operand(e, 1))) { effects.add(ArenaFieldEffect(ArenaFieldOp.Delegate, id, e)) }
                    if (row.kind == UInt8(FuncKindIndex(FuncKind.INSTANCEVAR_INIT)) && row.owner == fn.owner &&
                        (let Some(initBody) <- pkg.GetBody(called)) && active.add(called)) {
                        let group = initBody.ReadGroup(initBody.RootGroup())
                        for (j in 0..group.blockLen) { Collect(initBody, ArenaBlockAt(initBody, group, j), active) }
                        active.remove(called)
                    }
                }
            } else if (kind == ExprKind.EXIT && id == body.FunctionId() &&
                ArenaAnnotationBits(owner, owner.ExprAnnotations(e), CHIRFB_ANNOTATION_SKIP_CHECK, 0) != UInt64(SkipKindIndex(SkipKind.SKIP_FORIN_EXIT))) {
                effects.add(ArenaFieldEffect(ArenaFieldOp.Exit, id, e))
            }
            if (owner.IsTerminator(e)) { return e }
            if (ArenaNothingResult(owner, e)) { break }
            e = owner.ReadLink(e).next
        }
        return ARENA_INVALID_ID
    }

    private func Solve(): Unit {
        let blocks = Int64(body.BlockCount())
        let words = (2 * members.size + lines.size + 63) / 64
        let rows = Array<UInt64>(blocks * words, repeat: 0)
        let state = Array<UInt64>(words, repeat: 0)
        let reached = Array<Bool>(blocks, repeat: false)
        let queued = Array<Bool>(blocks, repeat: false)
        let entry = body.ReadGroup(body.RootGroup()).entry
        if (ArenaUnreachable(body, entry)) { return }
        for (field in 0..members.size) { Set(state, members.size + field, true) }
        state.copyTo(rows, 0, Int64(entry) * words, words)
        let queue = ArrayList<BlockId>([entry])
        reached[Int64(entry)] = true
        while (!queue.isEmpty()) {
            let b = queue[queue.size - 1]
            queue.remove(at: queue.size - 1)
            let block = Int64(b)
            queued[block] = false
            rows.copyTo(state, block * words, 0, words)
            for (i in starts[block]..starts[block + 1]) { Transfer(state, effects[i], false) }
            let e = terminators[block]
            if (e == ARENA_INVALID_ID) { continue }
            for (j in ArenaAssignmentFirstSuccessor(body, e)..body.OperandCount(e)) {
                let next = ArenaTarget(body, e, j)
                // Exhaustive matches can retain a synthetic exit until rules cleanup.
                if (ArenaUnreachable(body, next)) { continue }
                let n = Int64(next)
                var changed = !reached[n]
                for (w in 0..words) {
                    let old = rows[n * words + w]
                    if ((old | state[w]) != old) { rows[n * words + w] = old | state[w]; changed = true }
                }
                if (changed && !queued[n]) { queue.add(next); reached[n] = true; queued[n] = true }
            }
        }
        for (b in 0..blocks) {
            if (!reached[b]) { continue }
            rows.copyTo(state, b * words, 0, words)
            for (i in starts[b]..starts[b + 1]) { Transfer(state, effects[i], true) }
        }
    }

    private func Bit(state: Array<UInt64>, i: Int64): Bool { (state[i / 64] & (1u64 << UInt64(i % 64))) != 0 }
    private func Set(state: Array<UInt64>, i: Int64, value: Bool): Unit {
        let mask = 1u64 << UInt64(i % 64)
        if (value) { state[i / 64] |= mask } else { state[i / 64] &= UInt64.Max ^ mask }
    }
    private func InitField(state: Array<UInt64>, i: Int64): Unit {
        Set(state, i, true)
        Set(state, members.size + i, false)
    }
    private func SaveMember(state: Array<UInt64>, slot: Int64): Unit {
        details.Add(members[slot])
        let assigned = TreeSet<UInt32>()
        for (i in 0..lines.size) {
            if (lines[i][0] == slot && Bit(state, 2 * members.size + i)) { assigned.add(lines[i][1]) }
        }
        details.Add(UInt32(assigned.size))
        for (line in assigned) { details.Add(line) }
    }

    private func Transfer(state: Array<UInt64>, effect: ArenaFieldEffect, stable: Bool): Unit {
        let i = effect.slot
        let start = details.size
        match (effect.op) {
            case ArenaFieldOp.Super => for (n in 0..inherited) { InitField(state, n) }
            case ArenaFieldOp.Delegate => for (n in 0..members.size) { InitField(state, n) }
            case ArenaFieldOp.Write =>
                let member = pkg.typeArena.ReadMember(members[i])
                if (stable && Bit(state, i) && ArenaHasAttr((member.attrBits, member.attrHigh), Attribute.READONLY)) {
                    reports.add((effect, ArenaSpan()))
                }
                if (i >= inherited) { InitField(state, i); Set(state, 2 * members.size + effect.lineBit, true) }
            case ArenaFieldOp.Read =>
                if (stable && i >= inherited && Bit(state, members.size + i)) {
                    SaveMember(state, i)
                    reports.add((effect, ArenaSpan(start: start, len: details.size - start)))
                }
            case ArenaFieldOp.Exit =>
                if (!stable) { return }
                var warn = false
                for (n in inherited..members.size) {
                    if (Bit(state, members.size + n)) {
                        let member = pkg.typeArena.ReadMember(members[n])
                        let attrs = (member.attrBits, member.attrHigh)
                        if (!ArenaHasAttr(attrs, Attribute.COMMON) || ArenaHasAttr(attrs, Attribute.DESERIALIZED)) { warn = true }
                    }
                }
                if (warn) {
                    for (n in inherited..members.size) {
                        if (Bit(state, members.size + n)) { SaveMember(state, n) }
                    }
                    reports.add((effect, ArenaSpan(start: start, len: details.size - start)))
                }
        }
    }

    func Replay(diag: DiagnosticEngine, table: ArenaRuleHeaders): Unit {
        for ((effect, span) in reports) {
            let owner = pkg.GetBody(effect.fn).getOrThrow()
            let loc = owner.DecodeLocation(owner.ReadExpr(effect.expr).packedLoc)
            let report = match (effect.op) {
                case ArenaFieldOp.Write => diag.DiagnoseRefactor(DiagKindRefactor.chir_cannot_assign_initialized_let_variable, ToPosition(loc))
                case ArenaFieldOp.Read => diag.DiagnoseRefactor(DiagKindRefactor.chir_used_before_initialization, ToPosition(loc),
                    pkg.typeArena.ReadString(pkg.typeArena.ReadMember(details[span.start]).name))
                case _ =>
                    let packed = table.declarationLocations[Int64(body.FunctionId())]
                    diag.DiagnoseRefactor(DiagKindRefactor.chir_class_uninitialized_field, ToPosition(pkg.typeArena.DecodeFunctionLocation(packed)))
            }
            var i = span.start
            while (i < span.start + span.len) {
                let member = details[i]
                let name = pkg.typeArena.ReadString(pkg.typeArena.ReadMember(member).name)
                match (effect.op) {
                    case ArenaFieldOp.Exit =>
                        let line = table.memberLines.get(member) ?? 0u32
                        report.AddNote("in line ${line}, variable '${name}' need to be initialized")
                    case _ => ()
                }
                let count = details[i + 1]
                i += 2
                if (count != 0) {
                    var msg = "we detected variable '${name}' is assigned in line "
                    for (j in 0..count) { msg += "${details[i+j]}, " }
                    report.AddNote(msg + "but in runtime, these codes might not be executed.")
                }
                i += count
            }
            report.Emit()
        }
    }
}

public func ShouldReportUnusedCodeWarnings(): Bool {
    return !WarningOptionMgr.GetInstance().IsSuppressed(UInt64(WarnGroupIndex(WarnGroup.UNUSED)))
}
