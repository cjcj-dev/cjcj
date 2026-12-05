package cjcj::chir

import std.collection.*
import std.core.Box as CoreBox
import std.sort.sort
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::ast.{
    ASTKind, ASTMode, Attribute as AstAttr, ArrayExpr, ArrayLit, ArrayTy, AssignExpr, BinaryExpr, Block as AstBlock, CallExpr,
    CallKind, ClassThisTy, ClassTy, Decl, DoWhileExpr, EnumDecl, EnumTy, ExceptTypePattern, ExclaveExpr, Expr, ForInExpr, ForInKind,
    FuncDecl, FuncTy, GenericsTy, IfExpr, InterfaceTy, IntersectionTy, IsInstanceConstructor, JumpExpr, LambdaExpr,
    LitConstExpr, LitConstKind, MatchCaseOther, MatchExpr, MemberAccess, MonoCatalog, MonoItem, MonoKey,
    NameReferenceExpr, Node, ParenExpr, Pattern, Position as AstPosition, PositionStatus, RangeExpr, RefEnumTy,
    RefExpr, ReturnExpr, SpawnExpr, StructTy, SubscriptExpr, ThrowExpr, TokenKind, TokenKindLiteral, TryExpr,
    TupleLit, TuplePattern, TupleTy, Ty, TypeAliasTy, TypeConvExpr, TypeKind as AstTypeKind, TypeSubst, UnaryExpr,
    UnionTy, VArrayTy, VarDecl, VarOrEnumPattern, VarPattern, VarWithPatternDecl, VisitAction, Walker, WhileExpr,
    WildcardPattern
}
import cjcj::option.GlobalOptions
import cjcj::sema.{GenerateTypeMapping, GetRealTarget, TypeManager}
import cjcj::utils.{CFFI_FUNC_SUFFIX, OverflowStrategy, OverflowStrategyIndex}

private class ArenaUnsupportedBody <: Exception {
    init() { super("function needs compatibility lowering") }
}

private struct ArenaASTNodeInfo {
    var ty: ChirTypeId = ARENA_INVALID_ID
    var refTy: ChirTypeId = ARENA_INVALID_ID
    var constant: ConstId = ARENA_INVALID_ID
    var name: StrId = ARENA_INVALID_ID
    var resultType: ChirTypeId = ARENA_INVALID_ID
    var memberBaseType: ChirTypeId = ARENA_INVALID_ID
    var enumTuple: Bool = false
    var lambdaCFunc: Bool = false
    var symbol: Option<GlobalValue> = None
}

private struct ArenaCatchPlan {
    let matches: Array<ChirTypeId>
    let binding: Option<VarDecl>
    let bindingType: ChirTypeId

    init(matches: Array<ChirTypeId>, binding: Option<VarDecl>, bindingType: ChirTypeId) {
        this.matches = matches
        this.binding = binding
        this.bindingType = bindingType
    }
}

private struct ArenaTryPlan {
    let exceptionType: ChirTypeId
    let catches: Array<ArenaCatchPlan>
    let landingTypes: Array<ChirTypeId>

    init(exceptionType: ChirTypeId, catches: Array<ArenaCatchPlan>, landingTypes: Array<ChirTypeId>) {
        this.exceptionType = exceptionType
        this.catches = catches
        this.landingTypes = landingTypes
    }
}

private enum ArenaInitializer {
    | StoreGlobal(Expr, GlobalVar, UInt64)
    | StorePattern(Expr, Pattern)
}

// A fresh TypeManager can rebuild a concrete argument with different child IDs.
private func SameMonoType(left: Ty, right: Ty): Bool {
    if (refEq(left, right)) { return true }
    if (left.kindIndex != right.kindIndex || left.name != right.name || left.TypeArgCount() != right.TypeArgCount() ||
        left.HasGeneric() || right.HasGeneric()) { return false }
    if ((left is ClassThisTy) != (right is ClassThisTy) || (left is RefEnumTy) != (right is RefEnumTy)) { return false }
    if ((left.IsNominal() || left.kind == AstTypeKind.TYPE) && MonoNominalId(left) != MonoNominalId(right)) {
        return false
    }
    match (left) {
        case u: UnionTy => return SameMonoMembers(u.tys, ((right as UnionTy) ?? return false).tys)
        case i: IntersectionTy => return SameMonoMembers(i.tys, ((right as IntersectionTy) ?? return false).tys)
        case f: FuncTy =>
            let r = (right as FuncTy) ?? return false
            if (!f.SameModes(r) || f.isClosureTy != r.isClosureTy || f.isC != r.isC ||
                f.hasVariableLenArg != r.hasVariableLenArg || f.noCast != r.noCast) { return false }
        case t: TupleTy => if (t.isClosureTy != ((right as TupleTy) ?? return false).isClosureTy) { return false }
        case a: ArrayTy => if (a.dims != ((right as ArrayTy) ?? return false).dims) { return false }
        case a: VArrayTy => if (a.size != ((right as VArrayTy) ?? return false).size) { return false }
        case _ => ()
    }
    for (i in 0..left.TypeArgCount()) {
        if (!SameMonoType(left.TypeArgAt(i), right.TypeArgAt(i))) { return false }
    }
    return true
}

// Sema can rebind decl to an instance. The interning key uses the original declPtr.
private func MonoNominalId(ty: Ty): Option<Int64> {
    match (ty) {
        case c: ClassTy => c.declPtr.map({ d => d.objectId })
        case i: InterfaceTy => i.declPtr.map({ d => d.objectId })
        case s: StructTy => s.declPtr.map({ d => d.objectId })
        case e: EnumTy => e.declPtr.map({ d => d.objectId })
        case a: TypeAliasTy => a.declPtr.map({ d => d.objectId })
        case _ => None
    }
}

private func SameMonoMembers(left: ArrayList<Ty>, right: ArrayList<Ty>): Bool {
    if (left.size != right.size) { return false }
    let used = Array<Bool>(right.size, repeat: false)
    for (ty in left) {
        var i = 0
        while (i < right.size && (used[i] || !SameMonoType(ty, right[i]))) { i++ }
        if (i == right.size) { return false }
        used[i] = true
    }
    return true
}

private func SameMonoBindings(left: TypeSubst, right: TypeSubst): Bool {
    if (left.entries.size != right.entries.size) { return false }
    for (i in 0..left.entries.size) {
        if (left.entries.KeyAt(i) != right.entries.KeyAt(i) ||
            !SameMonoType(left.entries.ValueAt(i), right.entries.ValueAt(i))) { return false }
    }
    return true
}

private enum ArenaMonoCallee {
    | NotApplicable
    | Found(FuncId)
    | Missing(String)

    func RequiredId(): Option<FuncId> {
        match (this) {
            case NotApplicable => None
            case Found(id) => Some(id)
            case Missing(reason) => throw IllegalStateException(reason)
        }
    }
}

class ArenaMonoFunctions {
    let catalog: MonoCatalog
    let manager: TypeManager
    private let shells = HashMap<MonoKey, Function>()
    private let byId = HashMap<FuncId, Function>()
    private let byDecl = HashMap<Int64, ArrayList<MonoItem>>()

    init(catalog: MonoCatalog, manager: TypeManager) {
        this.catalog = catalog
        this.manager = manager
        let names = HashSet<String>()
        for (item in catalog.funcItems) {
            if (!names.add(item.mangledName)) {
                throw IllegalStateException("duplicate catalog function name " + item.mangledName)
            }
            let id = item.genericDecl.objectId
            if (!byDecl.contains(id)) { byDecl[id] = ArrayList<MonoItem>() }
            byDecl[id].add(item)
        }
    }

    func Register(item: MonoItem, fn: Function): Unit {
        let key = MonoKey(item.genericDecl, item.subst)
        if (shells.contains(key)) { throw IllegalStateException("duplicate catalog function key for " + item.mangledName) }
        shells[key] = fn
    }
    func Bind(id: FuncId, fn: Function): Unit { byId[id] = fn }
    func Shell(id: FuncId): Function { return byId[id] }
    func Shell(item: MonoItem): Function { return shells[MonoKey(item.genericDecl, item.subst)] }

    // None means that this reference has no concrete specialization to dispatch to.
    // An empty or incomplete mapping for a generic target still requires a catalog hit.
    func ConcreteBindings(ref: Option<NameReferenceExpr>, target: FuncDecl, result: Option<Ty>,
        active: Option<TypeSubst>): Option<TypeSubst> {
        if (target.TestAttr(AstAttr.INTRINSIC) ||
            (target.TestAttr(AstAttr.GENERIC_INSTANTIATED) && !target.TestAttr(AstAttr.GENERIC))) { return None }
        let args = ArrayList<Ty>()
        let resolve = { ty: Ty => if (let Some(subst) <- active) { manager.GetInstantiatedTy(ty, subst) } else { ty } }
        if (let Some(inst) <- ref.flatMap({ r => r.GetInstantiationTypesOrNone() })) {
            for (ty in inst) {
                let arg = resolve(ty)
                if (arg.HasGeneric()) { return None }
                args.add(arg)
            }
        }
        var required = !args.isEmpty() || target.GetGeneric().isSome() || target.TestAttr(AstAttr.GENERIC)
        if (!required && target.outerDecl.isNone()) { return None }
        let mapping = GenerateTypeMapping(target, args)
        var outer = target.outerDecl
        while (let Some(scope) <- outer) {
            if (let Some(generic) <- scope.GetGeneric()) {
                var receiver: Option<Ty> = None
                if (scope.IsNominalDecl()) {
                    let matched = ref.flatMap({ r => r.matchedParentTy }).map(resolve)
                    if (IsInstanceConstructor(target)) { receiver = result.map(resolve) }
                    else if ((let Some(ty) <- matched) && Ty.IsTyCorrect(ty) && !ty.HasGeneric()) { receiver = matched }
                    else if (let Some(member) <- ref.flatMap({ r => r as MemberAccess })) {
                        receiver = member.baseExpr.flatMap({ e => e.GetTy() }).map(resolve)
                    } else { receiver = scope.GetTy().map(resolve) }
                    if ((let Some(ty) <- receiver) && ty.HasGeneric()) { return None }
                    required = true
                }
                let ownerMapping = receiver.map({ ty => GenerateTypeMapping(scope, ty.typeArgs) })
                for (param in generic.typeParameters) {
                    let formal = param.GetTy().flatMap({ ty => ty as GenericsTy }) ?? continue
                    var binding = ownerMapping.flatMap({ m => m.Get(formal) })
                    if (binding.isNone()) { binding = active.flatMap({ m => m.Get(formal) }) }
                    if (let Some(value) <- binding) {
                        if (value.HasGeneric()) { return None }
                        mapping.Put(formal, value)
                        required = true
                    }
                }
            }
            outer = scope.outerDecl
        }
        return if (required) { Some(mapping) } else { None }
    }

    private func CheckFallbackCallee(ref: Option<NameReferenceExpr>, target: Option<FuncDecl>, result: Option<Ty>,
        initTypeArgs!: Option<ArrayList<Ty>> = None): Unit {
        if ((let Some(args) <- initTypeArgs) && args.any({ ty => ty.HasGeneric() })) { return }
        if ((let Some(fn) <- target) && !fn.TestAttr(AstAttr.ENUM_CONSTRUCTOR) &&
            ConcreteBindings(ref, fn, result, None).isSome()) {
            throw IllegalStateException("compatibility lowering cannot bind catalog specialization of " + fn.identifier.Val())
        }
    }

    func CheckFallbackBody(root: Node): Unit {
        let body: Node = if (let Some(fn) <- (root as FuncDecl)) {
            if (IsInstanceConstructor(fn) && (let Some(owner) <- fn.outerDecl) &&
                (owner.astKind == ASTKind.CLASS_DECL || owner.astKind == ASTKind.STRUCT_DECL)) {
                for (member in owner.GetMemberDeclPtrs() where !member.TestAttr(AstAttr.STATIC)) {
                    if ((let Some(field) <- (member as VarDecl)) && (let Some(expr) <- field.initializer)) {
                        CheckFallbackBody(expr)
                    }
                }
            }
            fn.funcBody.flatMap({ b => b.body }) ?? return
        } else if (let Some(field) <- (root as VarDecl)) { field.initializer ?? return } else { root }
        let walkerBox = CoreBox<Option<Walker>>(None)
        let walker = Walker(body, localVisits: true, visitPre: { node: Node =>
            if ((let Some(expr) <- (node as Expr)) && (let Some(lowered) <- expr.desugarExpr)) {
                walkerBox.value.getOrThrow().WalkNode(lowered)
                return VisitAction.SKIP_CHILDREN
            }
            match (node) {
                case call: CallExpr =>
                    let ref = call.baseFunc.flatMap({ base => base as NameReferenceExpr })
                    var callee = call.resolvedFunction
                    if (callee.isNone()) { callee = ref.flatMap({ r => r.GetTarget() }).flatMap({ d => d as FuncDecl }) }
                    if (let Some(fn) <- callee) {
                        CheckFallbackCallee(ref, fn, call.GetTy())
                        let args = Translator.ActiveCallArgs(call)
                        for (i in 0..args.size where args[i].map({ a => a.TestAttr(AstAttr.HAS_INITIAL) }) ?? false) {
                            CheckFallbackCallee(ref, Translator.DefaultValueFuncDecl(fn, i), call.GetTy())
                        }
                    }
                case ref: NameReferenceExpr =>
                    CheckFallbackCallee(ref, GetRealTarget(ref.GetTarget()).flatMap({ d => d as FuncDecl }), ref.GetTy())
                case array: ArrayExpr =>
                    let ty = array.GetTy()
                    CheckFallbackCallee(None, array.initFunc, ty, initTypeArgs: ty.map({ t => t.typeArgs }))
                case lit: ArrayLit =>
                    let ty = lit.GetTy()
                    CheckFallbackCallee(None, lit.initFunc, ty, initTypeArgs: ty.map({ t => t.typeArgs }))
                case _ => ()
            }
            VisitAction.WALK_CHILDREN
        })
        walkerBox.value = walker
        walker.Walk()
    }

    func Find(decl: Decl, mapping: TypeSubst): Option<Function> {
        if (let Some(fn) <- shells.get(MonoKey(decl, mapping))) { return fn }
        let items = byDecl.get(decl.objectId) ?? return None
        var found: Option<Function> = None
        for (item in items where SameMonoBindings(item.subst, mapping)) {
            if (found.isSome()) { throw IllegalStateException("ambiguous catalog specialization of " + decl.identifier.Val()) }
            found = Shell(item)
        }
        return found
    }
}

// Workers read prepared package IDs and write only their own arena. Generated
// names are attached by the publisher in source order.
class ArenaTranslator {
    let shell: Function
    let activeSubst: Option<TypeSubst>
    private let mono: Option<ArenaMonoFunctions>
    let decl: Decl
    private let astBody: Option<AstBlock>
    private var initializer: Option<ArenaInitializer> = None
    private let worker: Option<ArenaBodyTranslationContext>
    private let context: CHIRContext
    private let emitter: Option<ArenaBodyBuilder>
    private let types: ChirTypeArena
    private let unit: ChirTypeId
    private let bool: ChirTypeId
    private let boolRef: ChirTypeId
    private let unitConst: ConstId
    private let boolConst: Array<ConstId>
    private let returnTy: ChirTypeId
    private let returnRef: ChirTypeId
    private var symbols = HashMap<Int64, ValId>()
    private let bodyLocals = HashSet<Int64>()
    private var metadata = HashMap<Int64, ArenaASTNodeInfo>()
    private var desugared = HashMap<Int64, Expr>()
    private var instantiations = HashMap<Int64, Array<ChirTypeId>>()
    private var callArguments = HashMap<Int64, Array<Expr>>()
    private var exceptions = HashMap<Int64, ArenaTryPlan>()
    private var sourceFiles = HashSet<UInt64>()
    private var external = HashMap<Int64, ValId>()
    private var symbolAnnotations = HashMap<Int64, (Option<DebugLocation>, Option<BasicLinkage>, Option<SkipKind>)>()
    private let lambdaNames = ArrayList<(ExprId, String)>()
    private let localNames = ArrayList<ValId>()
    private let unreachable = ArrayList<(BlockId, ExprId)>()
    private var closedRanges = HashMap<Int64, (Expr, Expr, Int64)>()
    private var loops = HashMap<Int64, (BlockId, BlockId)>()
    private let scope = ArrayList<Int64>([0])
    // Consecutive nodes almost always share one source file; skip the per-node path hash probe.
    private let pathIds = ArenaLastPathId()
    private let body: ChirFuncArena
    private var group: GroupId = ARENA_INVALID_ID
    private var current: BlockId = ARENA_INVALID_ID
    private var returnSlot: ValId = ARENA_INVALID_ID
    private var receiver: ValId = ARENA_INVALID_ID
    private var lambdaCounter: UInt64 = 0
    private var landing: BlockId = ARENA_INVALID_ID
    private var translatingFinally: Bool = false

    private init(decl: Decl, astBody: Option<AstBlock>, shell: Function, context: CHIRContext, types: ChirTypeArena,
        mono!: Option<ArenaMonoFunctions> = None, activeSubst!: Option<TypeSubst> = None,
        worker!: Option<ArenaBodyTranslationContext> = None) {
        this.worker = worker
        this.mono = mono
        this.activeSubst = activeSubst
        this.shell = shell
        this.decl = decl
        this.astBody = astBody
        this.context = context
        this.types = types
        let intern = { ty: Type => if (let Some(w) <- worker) { w.pool.ImportType(ty) } else { types.ImportType(ty) } }
        let literal = { ty: ChirTypeId, k: LiteralKind, bits: UInt64 =>
            InternArenaASTConstant(types, ty, k, bits, worker: worker)
        }
        unit = intern(context.GetUnitTy())
        bool = intern(context.GetBoolTy())
        boolRef = intern(context.GetRefTy(context.GetBoolTy()))
        unitConst = literal(unit, LiteralKind.UNIT, 0)
        boolConst = [literal(bool, LiteralKind.BOOL, 0), literal(bool, LiteralKind.BOOL, 1)]
        let result = shell.GetReturnType().getOrThrow()
        returnTy = intern(result)
        returnRef = intern(context.GetRefTy(result))
        let arenaBody = ChirFuncArena(types, functionId: if (worker.isSome()) { types.PreparedFunction(shell) }
            else { types.ImportFunctionDecl(shell) })
        body = arenaBody
        emitter = worker.map({ w => ArenaBodyBuilder(arenaBody, types, w.pool, context) })
        if (let Some(b) <- emitter) { b.inConstFunc = shell.TestAttr(Attribute.CONST) }
    }

    // Check the declaration and its lowered signature before allocating body storage.
    private static func HasBodySignature(node: Decl, shell: Function, opts: GlobalOptions,
        activeSubst!: Option<TypeSubst> = None, workerBody!: Bool = false): Bool {
        if (opts.enableCompileDebug || opts.enableCoverage ||
            (!workerBody && activeSubst.isNone() && shell.TestAttr(Attribute.CONST)) || shell.TestAttr(Attribute.SKIP_ANALYSIS) ||
            shell.TestAttr(Attribute.DESERIALIZED) || shell.GetBody().isNone() ||
            !shell.GetBody().getOrThrow().GetBlocksRef().isEmpty()) { return false }
        let decl = (node as FuncDecl) ?? return false
        if (decl.astKind != ASTKind.FUNC_DECL || decl.TestAttr(AstAttr.HAS_INITIAL)) {
            return false
        }
        if (IsInstanceConstructor(decl) && !CanLowerConstructorBody(decl, shell)) { return false }
        let signature = decl.funcBody ?? return false
        if (signature.body.isNone()) { return false }
        if (signature.paramLists.size != 1) { return false }
        let receiverCount = shell.GetNumOfParams() - signature.paramLists[0].params.size
        if (receiverCount < 0 || receiverCount > 1) { return false }
        for (param in shell.GetParams()) {
            if (param.paramDftValFunc.isSome() || param.GetAnnotations().isSome()) { return false }
        }
        let result = shell.GetReturnType() ?? return false
        if (!NativeType(result)) { return false }
        for (param in signature.paramLists[0].params) {
            if (Ty.IsInitialTy(param.GetTy())) { return false }
        }
        return true
    }

    static func CanPrepare(node: Decl, shell: Function, opts: GlobalOptions,
        activeSubst!: Option<TypeSubst> = None): Bool {
        if (!HasBodySignature(node, shell, opts, activeSubst: activeSubst)) { return false }
        let block = (node as FuncDecl).getOrThrow().funcBody.getOrThrow().body.getOrThrow()
        return PreFilterNode(block, activeSubst.isSome())
    }

    static func LowerFunction(node: Decl, shell: Function, ctx: ArenaBodyTranslationContext, opts: GlobalOptions,
        mono: Option<ArenaMonoFunctions>, subst: Option<TypeSubst>): Option<(ArenaTranslator, ChirFuncArena)> {
        if (!HasBodySignature(node, shell, opts, activeSubst: subst, workerBody: true)) { return None }
        let sig = (node as FuncDecl).getOrThrow().funcBody.getOrThrow()
        let work = ArenaTranslator(node, sig.body, shell, ctx.context, ctx.pool.types, mono: mono,
            activeSubst: subst, worker: Some(ctx))
        for (p in sig.paramLists[0].params) {
            let ty = work.ResolveTy(p) ?? return None
            if (!NativeType(ctx.chirType.TranslateType(ty))) { return None }
        }
        let body = work.Run() ?? return None
        work.ReleasePrepared()
        return Some((work, body))
    }

    private static func PreFilterRangeBinding(pattern: Pattern): Option<Option<VarDecl>> {
        return match (pattern) {
            case varPattern: VarPattern =>
                if (let Some(v) <- varPattern.varDecl) { Some(Some(v)) } else { None }
            case varOrEnum: VarOrEnumPattern =>
                if (let Some(p) <- varOrEnum.pattern) { PreFilterRangeBinding(p) } else { None }
            case _: WildcardPattern => Some(None)
            case _ => None
        }
    }

    private static func PreFilterBindingPattern(pattern: Pattern): Bool {
        if (Ty.IsInitialTy(pattern.GetTy())) { return false }
        return match (pattern) {
            case tuple: TuplePattern =>
                for (sub in tuple.patterns) {
                    if (!PreFilterBindingPattern(sub)) { return false }
                }
                true
            case binding: VarPattern =>
                let v = binding.varDecl ?? return false
                !v.isConst && !Ty.IsInitialTy(v.GetTy())
            case _: WildcardPattern => true
            case _ => false
        }
    }

    private static func PreFilterClosedRange(expr: ForInExpr, hasSubst: Bool): Bool {
        let range = ((expr.inExpression ?? return false) as RangeExpr) ?? return false
        match (expr.forInKind) {
            case ForInKind.FORIN_INVALID => ()
            case _ => return false
        }
        if (!range.isClosed) { return false }
        let body = expr.body ?? return false
        var start = range.startExpr ?? return false
        var stop = range.stopExpr ?? return false
        var step = range.stepExpr
        if (let Some(desugared) <- range.desugarExpr) {
            let call = (desugared as CallExpr) ?? return false
            let ctor = call.resolvedFunction ?? return false
            let decl = range.decl ?? return false
            let callee = ((call.baseFunc ?? return false) as RefExpr) ?? return false
            if (call.callKind != CallKind.CALL_OBJECT_CREATION || callee.GetTarget() != Some(ctor) ||
                !IsInstanceConstructor(ctor) || ctor.outerDecl != Some(decl) ||
                (!hasSubst && !(range.GetTy().map({ ty => ty.IsRange() }) ?? false)) || call.args.size != 6) {
                return false
            }
            for (i in 3..6) {
                let flagExpr = call.args[i].expr ?? return false
                let flag = (flagExpr as LitConstExpr) ?? return false
                if (flag.kind != LitConstKind.BOOL || !(flag.GetConstNumValue().map({ n => n.asBoolean }) ?? false)) {
                    return false
                }
            }
            start = call.args[0].expr ?? return false
            stop = call.args[1].expr ?? return false
            step = Some(call.args[2].expr ?? return false)
        }
        if (let Some(stepExpr) <- step) {
            let lit = (stepExpr as LitConstExpr) ?? return false
            if (lit.kind != LitConstKind.INTEGER) { return false }
            let n = lit.GetConstNumValue().map({ value => value.asInt.`Int64`() }) ?? 0
            if (n != 1 && n != -1) { return false }
        }
        if (!PreFilterNode(start, hasSubst) || !PreFilterNode(stop, hasSubst)) { return false }
        if (let Some(pattern) <- expr.pattern) {
            if (PreFilterRangeBinding(pattern).isNone()) { return false }
        }
        if (let Some(guard) <- expr.patternGuard) {
            if (!PreFilterNode(guard, hasSubst)) { return false }
        }
        return PreFilterNode(body, hasSubst)
    }

    private static func PreFilterNode(node: Node, hasSubst: Bool, rangeLatch!: Bool = false): Bool {
        if (node.astKind == ASTKind.WILDCARD_EXPR) { return true }
        if ((node.astKind == ASTKind.MATCH_CASE_OTHER) && (let Some(arm) <- (node as MatchCaseOther))) {
            let m = arm.matchExpr ?? return false
            let e = arm.exprOrDecls ?? return false
            return PreFilterNode(m, hasSubst) && PreFilterNode(e, hasSubst)
        }
        if (let Some(e) <- (node as Expr)) {
            if (e.mapExpr.isSome() || e.TestAttr(AstAttr.UNSAFE)) { return false }
            if (let Some(replacement) <- e.desugarExpr) {
                return PreFilterNode(replacement, hasSubst)
            }
        }
        match (ArenaPreFilterArm(node)) {
            case 0 => match (node) {
                case expr: LitConstExpr =>
                    match (expr.kind) {
                        case LitConstKind.INTEGER | LitConstKind.RUNE_BYTE | LitConstKind.FLOAT |
                            LitConstKind.STRING | LitConstKind.JSTRING | LitConstKind.BOOL |
                            LitConstKind.UNIT | LitConstKind.RUNE => ()
                        case _ => return false
                    }
                    if (expr.siExpr.isSome()) { return false }
                    return true
                case _ => return false
            }
            case 1 => match (node) {
                case expr: BinaryExpr =>
                    if (expr.TestAttr(AstAttr.SIDE_EFFECT) || BinaryKind(expr.op) == ExprKind.INVALID) {
                        return false
                    }
                    if (let Some(l) <- expr.leftExpr) { if (!PreFilterNode(l, hasSubst)) { return false } }
                    if (let Some(r) <- expr.rightExpr) { if (!PreFilterNode(r, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 2 => match (node) {
                case expr: UnaryExpr =>
                    if (expr.op != TokenKind.NOT && expr.op != TokenKind.SUB) { return false }
                    if (let Some(c) <- expr.expr) { return PreFilterNode(c, hasSubst) }
                    return true
                case _ => return false
            }
            case 3 => match (node) {
                case expr: TypeConvExpr =>
                    let operand = expr.expr ?? return false
                    if (Ty.IsInitialTy(operand.GetTy()) || Ty.IsInitialTy(expr.GetTy())) { return false }
                    return PreFilterNode(operand, hasSubst)
                case _ => return false
            }
            case 4 => match (node) {
                case reference: RefExpr =>
                    if (reference.isSuper) { return false }
                    if (!reference.isThis) {
                        let target = reference.GetTarget() ?? return false
                        if (target.TestAttr(AstAttr.ENUM_CONSTRUCTOR) && target.astKind == ASTKind.VAR_DECL) {
                            return true
                        }
                        if (reference.HasNonEmptyInstantiationTypes()) { return false }
                        if ((let Some(fn) <- (target as FuncDecl)) && (fn.outerDecl.isSome() ||
                            fn.TestAnyAttr(AstAttr.IN_CLASSLIKE, AstAttr.IN_STRUCT, AstAttr.IN_ENUM) ||
                            fn.TestAttr(AstAttr.IN_EXTEND) ||
                            (fn.GetGeneric().map({ g => !g.typeParameters.isEmpty() }) ?? false))) {
                            return false
                        }
                    }
                    if (reference.HasNonEmptyTypeArguments()) { return false }
                    return true
                case _ => return false
            }
            case 5 => match (node) {
                case varDecl: VarDecl =>
                    if (varDecl.astKind != ASTKind.VAR_DECL || varDecl.isConst || Ty.IsInitialTy(varDecl.GetTy())) {
                        return false
                    }
                    if (let Some(initExpr) <- varDecl.initializer) { return PreFilterNode(initExpr, hasSubst) }
                    return true
                case _ => return false
            }
            case 6 => match (node) {
                case decl: VarWithPatternDecl =>
                    if (decl.isConst) { return false }
                    if (let Some(initializer) <- decl.initializer) {
                        if (!PreFilterNode(initializer, hasSubst)) { return false }
                    }
                    let pat = decl.irrefutablePattern ?? return false
                    return PreFilterBindingPattern(pat)
                case _ => return false
            }
            case 7 => match (node) {
                case assign: AssignExpr =>
                    let left = assign.leftValue ?? return false
                    if ((!rangeLatch && Ty.IsInitialTy(assign.GetTy())) || left.desugarExpr.isSome() ||
                        ((left as RefExpr).isNone() && (left as MemberAccess).isNone())) {
                        return false
                    }
                    if (assign.isCompound && ((left as RefExpr).isNone() ||
                        CompoundKind(assign.op) == ExprKind.INVALID || assign.TestAttr(AstAttr.SIDE_EFFECT))) {
                        return false
                    }
                    if (!PreFilterNode(left, hasSubst)) { return false }
                    if (let Some(r) <- assign.rightExpr) { if (!PreFilterNode(r, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 8 => match (node) {
                case call: CallExpr =>
                    match (call.callKind) {
                        case CallKind.CALL_INVALID | CallKind.CALL_DECLARED_FUNCTION |
                            CallKind.CALL_OBJECT_CREATION | CallKind.CALL_STRUCT_CREATION => ()
                        case _ => return false
                    }
                    if (call.TestAttr(AstAttr.SIDE_EFFECT) || call.HasNonEmptyDefaultArgs()) { return false }
                    let target = call.resolvedFunction ?? return false
                    let base = call.baseFunc ?? return false
                    if (Ty.IsInitialTy(call.GetTy()) || base.mapExpr.isSome() || base.desugarExpr.isSome()) {
                        return false
                    }
                    if (!target.TestAttr(AstAttr.ENUM_CONSTRUCTOR)) {
                        if (target.TestAnyAttr(AstAttr.INTRINSIC, AstAttr.FOREIGN)) { return false }
                        if (IsInstanceConstructor(target)) {
                            if ((let Some(ref) <- (base as RefExpr)) && (ref.isThis || ref.isSuper)) { return false }
                            if ((call.callKind != CallKind.CALL_OBJECT_CREATION &&
                                call.callKind != CallKind.CALL_STRUCT_CREATION) || target.outerDecl.isNone()) {
                                return false
                            }
                        } else if (let Some(member) <- (base as MemberAccess)) {
                            let receiverExpr = member.baseExpr ?? return false
                            let owner = target.outerDecl ?? return false
                            if ((call.callKind != CallKind.CALL_INVALID && call.callKind != CallKind.CALL_DECLARED_FUNCTION) ||
                                target.TestAnyAttr(AstAttr.STATIC, AstAttr.MUT, AstAttr.OPEN) ||
                                target.TestAttr(AstAttr.ABSTRACT) ||
                                (owner.astKind != ASTKind.STRUCT_DECL && owner.astKind != ASTKind.CLASS_DECL) ||
                                member.target != Some(target) || member.HasNonEmptyInstantiationTypes()) {
                                return false
                            }
                            if (!PreFilterNode(receiverExpr, hasSubst)) { return false }
                        } else if (let Some(reference) <- (base as RefExpr)) {
                            if (reference.GetTarget() != Some(target) ||
                                (call.callKind != CallKind.CALL_INVALID && call.callKind != CallKind.CALL_DECLARED_FUNCTION)) {
                                return false
                            }
                        } else {
                            return false
                        }
                    }
                    let ordered = call.desugarArgs
                    if ((let Some(args) <- ordered) && args.size != call.args.size) { return false }
                    for (i in 0..call.args.size) {
                        let arg = if (let Some(args) <- ordered) { args[i] ?? return false } else { call.args[i] }
                        if (arg.withInout || arg.TestAttr(AstAttr.HAS_INITIAL)) { return false }
                        let argument = arg.expr ?? return false
                        if (!PreFilterNode(argument, hasSubst)) { return false }
                    }
                    return true
                case _ => return false
            }
            case 9 => match (node) {
                case lambda: LambdaExpr =>
                    if (lambda.TestAttr(AstAttr.MOCK_SUPPORTED)) { return false }
                    let fnBody = lambda.funcBody ?? return false
                    if (fnBody.paramLists.size != 1) { return false }
                    let b = fnBody.body ?? return false
                    return PreFilterNode(b, hasSubst)
                case _ => return false
            }
            case 10 => match (node) {
                case expr: ArrayLit =>
                    if (!hasSubst) {
                        let ty = expr.GetTy() ?? return false
                        if (ty.kind != AstTypeKind.TYPE_VARRAY) { return false }
                    }
                    for (child in expr.children) { if (!PreFilterNode(child, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 11 => match (node) {
                case expr: SubscriptExpr =>
                    if (!hasSubst) {
                        let varray = expr.baseExpr.flatMap({ e => e.GetTy() }).map({ t => t.kind == AstTypeKind.TYPE_VARRAY }) ?? false
                        if (!varray && (!expr.isTupleAccess || expr.indexExprs.size != 1 ||
                            (expr.indexExprs[0] as LitConstExpr).isNone())) { return false }
                    }
                    if (let Some(base) <- expr.baseExpr) { if (!PreFilterNode(base, hasSubst)) { return false } }
                    for (idx in expr.indexExprs) { if (!PreFilterNode(idx, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 12 => match (node) {
                case expr: MemberAccess =>
                    if ((let Some(target) <- expr.target) && target.TestAttr(AstAttr.ENUM_CONSTRUCTOR) &&
                        target.astKind == ASTKind.VAR_DECL) {
                        return true
                    }
                    let target = ((expr.target ?? return false) as VarDecl) ?? return false
                    let base = expr.baseExpr ?? return false
                    if (target.outerDecl.isNone() || target.astKind != ASTKind.VAR_DECL || target.TestAttr(AstAttr.STATIC) ||
                        (base as MemberAccess).isSome()) {
                        return false
                    }
                    if (expr.HasNonEmptyTypeArguments()) { return false }
                    return PreFilterNode(base, hasSubst)
                case _ => return false
            }
            case 13 => match (node) {
                case expr: SpawnExpr =>
                    let future = (expr.futureObj ?? return false).initializer ?? return false
                    if (!PreFilterNode(future, hasSubst)) { return false }
                    if ((let Some(arg) <- expr.arg) && (let Some(desugared) <- arg.desugarExpr)) {
                        if (!PreFilterNode(desugared, hasSubst)) { return false }
                    }
                    return true
                case _ => return false
            }
            case 14 => match (node) {
                case expr: ForInExpr =>
                    if (let ForInKind.FORIN_RANGE <- expr.forInKind) {
                        let range = ((expr.inExpression ?? return false) as AstBlock) ?? return false
                        if (range.body.size != 4 || (range.body[0] as VarDecl).isNone() ||
                            (range.body[1] as VarDecl).isNone() || (range.body[2] as AssignExpr).isNone() ||
                            (range.body[3] as BinaryExpr).isNone()) {
                            return false
                        }
                        for (i in 0..range.body.size) {
                            if (!PreFilterNode(range.body[i], hasSubst, rangeLatch: i == 2)) { return false }
                        }
                        if (let Some(pattern) <- expr.pattern) {
                            let bindingOpt = PreFilterRangeBinding(pattern) ?? return false
                            if (let Some(binding) <- bindingOpt) {
                                if (binding.initializer.isNone()) { return false }
                                if (!PreFilterNode(binding, hasSubst)) { return false }
                            }
                        }
                        if (let Some(guard) <- expr.patternGuard) {
                            if (!PreFilterNode(guard, hasSubst)) { return false }
                        }
                        let b = expr.body ?? return false
                        return PreFilterNode(b, hasSubst)
                    }
                    return PreFilterClosedRange(expr, hasSubst)
                case _ => return false
            }
            case 15 => match (node) {
                case expr: TryExpr =>
                    if (!expr.resourceSpec.isEmpty() || !expr.handlers.isEmpty() ||
                        expr.TestAttr(AstAttr.MACRO_INVOKE_BODY) || expr.catchBlocks.size != expr.catchPatterns.size ||
                        (expr.catchBlocks.isEmpty() && expr.finallyBlock.isNone())) { return false }
                    let tb = expr.tryBlock ?? return false
                    if (!PreFilterNode(tb, hasSubst)) { return false }
                    for (i in 0..expr.catchPatterns.size) {
                        let pattern = expr.catchPatterns[i]
                        if (let Some(except) <- (pattern as ExceptTypePattern)) {
                            if (except.types.isEmpty()) { return false }
                            let inner = except.pattern ?? return false
                            if (PreFilterRangeBinding(inner).isNone()) { return false }
                        } else if ((pattern as WildcardPattern).isNone()) {
                            return false
                        }
                        if (!PreFilterNode(expr.catchBlocks[i], hasSubst)) { return false }
                    }
                    if (let Some(fb) <- expr.finallyBlock) {
                        if (!PreFilterNode(fb, hasSubst)) { return false }
                    }
                    return true
                case _ => return false
            }
            case 16 => match (node) {
                case expr: MatchExpr =>
                    if (expr.matchMode || expr.selector.isSome() || !expr.matchCases.isEmpty() ||
                        expr.matchCaseOthers.isEmpty()) { return false }
                    let lastMatch = expr.matchCaseOthers[expr.matchCaseOthers.size - 1].matchExpr ?? return false
                    if (lastMatch.astKind != ASTKind.WILDCARD_EXPR) { return false }
                    for (arm in expr.matchCaseOthers) { if (!PreFilterNode(arm, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 17 => match (node) {
                case block: AstBlock =>
                    for (stmt in block.body) { if (!PreFilterNode(stmt, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 18 => match (node) {
                case expr: IfExpr =>
                    if (let Some(c) <- expr.condExpr) { if (!PreFilterNode(c, hasSubst)) { return false } }
                    if (let Some(t) <- expr.thenBody) { if (!PreFilterNode(t, hasSubst)) { return false } }
                    if (let Some(e) <- expr.elseBody) { if (!PreFilterNode(e, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 19 => match (node) {
                case expr: WhileExpr =>
                    if (let Some(c) <- expr.condExpr) { if (!PreFilterNode(c, hasSubst)) { return false } }
                    if (let Some(b) <- expr.body) { if (!PreFilterNode(b, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 20 => match (node) {
                case expr: DoWhileExpr =>
                    if (let Some(b) <- expr.body) { if (!PreFilterNode(b, hasSubst)) { return false } }
                    if (let Some(c) <- expr.condExpr) { if (!PreFilterNode(c, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case 21 => match (node) {
                case _: JumpExpr => return true
                case _ => return false
            }
            case 22 => match (node) {
                case expr: ThrowExpr =>
                    if (let Some(c) <- expr.expr) { return PreFilterNode(c, hasSubst) }
                    return true
                case _ => return false
            }
            case 23 => match (node) {
                case expr: ParenExpr =>
                    if (let Some(c) <- expr.expr) { return PreFilterNode(c, hasSubst) }
                    return true
                case _ => return false
            }
            case 24 => match (node) {
                case expr: ReturnExpr =>
                    if (let Some(c) <- expr.expr) { return PreFilterNode(c, hasSubst) }
                    return true
                case _ => return false
            }
            case 25 => match (node) {
                case expr: TupleLit =>
                    for (c in expr.children) { if (!PreFilterNode(c, hasSubst)) { return false } }
                    return true
                case _ => return false
            }
            case _ => return false
        }
    }

    static func Prepare(node: Decl, shell: Function, types: ChirTypeArena, chirType: CHIRType,
        context: CHIRContext, globals: FaithfulAST2CHIRNodeMap, opts: GlobalOptions,
        mono!: Option<ArenaMonoFunctions> = None, activeSubst!: Option<TypeSubst> = None,
        preFiltered!: Bool = false): Option<ArenaTranslator> {
        if (!preFiltered && mono.isNone()) {
            if (!CanPrepare(node, shell, opts, activeSubst: activeSubst)) { return None }
        } else if (!preFiltered) {
            if (opts.enableCompileDebug || opts.enableCoverage ||
                (activeSubst.isNone() && shell.TestAttr(Attribute.CONST)) || shell.TestAttr(Attribute.SKIP_ANALYSIS) ||
                shell.TestAttr(Attribute.DESERIALIZED) || shell.GetBody().isNone() ||
                !shell.GetBody().getOrThrow().GetBlocksRef().isEmpty()) { return None }
        }
        let decl = (node as FuncDecl) ?? return None
        if (!preFiltered && mono.isSome()) {
            if (decl.astKind != ASTKind.FUNC_DECL || decl.TestAttr(AstAttr.HAS_INITIAL)) {
                return None
            }
            if (IsInstanceConstructor(decl) && !CanLowerConstructorBody(decl, shell)) { return None }
        }
        let signature = decl.funcBody ?? return None
        let astBody = signature.body ?? return None
        if (!preFiltered && mono.isSome()) {
            if (signature.paramLists.size != 1) { return None }
            let receiverCount = shell.GetNumOfParams() - signature.paramLists[0].params.size
            if (receiverCount < 0 || receiverCount > 1) { return None }
            for (param in shell.GetParams()) {
                if (param.paramDftValFunc.isSome() || param.GetAnnotations().isSome()) { return None }
            }
            let result = shell.GetReturnType() ?? return None
            if (!NativeType(result)) { return None }
        }
        let receiverCount = shell.GetNumOfParams() - signature.paramLists[0].params.size
        if (receiverCount == 1) { types.strings.Intern("this") }
        for (param in shell.GetParams()) {
            types.ImportOptionalType(param.GetType())
            types.strings.Intern(param.GetIdentifier())
            types.strings.Intern(param.GetSrcCodeIdentifier())
            types.strings.Intern(GetDebugLocation(param).GetAbsPath())
        }
        let trans = ArenaTranslator(decl, astBody, shell, context, types, mono: mono, activeSubst: activeSubst)
        let symbolIds = HashSet<Int64>()
        for (param in signature.paramLists[0].params) {
            let ty = trans.ResolveTy(param) ?? return None
            if (!NativeType(chirType.TranslateType(ty))) { return None }
            symbolIds.add(param.objectId)
        }
        if (!trans.PrepareNode(astBody, chirType, globals, symbolIds)) { return None }
        for (param in signature.paramLists[0].params) {
            trans.PrepareLocation(param.begin)
            trans.PrepareLocation(param.identifier.Begin())
            trans.types.strings.Intern(param.identifier.GetRawText())
        }
        return Some(trans)
    }

    private static func CanLowerConstructorBody(decl: FuncDecl, shell: Function): Bool {
        let owner = decl.outerDecl ?? return false
        let def = shell.GetParentCustomTypeDef() ?? return false
        if (owner.TestAnyAttr(AstAttr.COMMON, AstAttr.SPECIFIC) ||
            (def.GetPackageName() == "std.core" && def.GetSrcCodeIdentifier() == "Object")) { return false }
        for (member in owner.GetMemberDeclPtrs()) {
            if ((let Some(field) <- (member as VarDecl)) && field.astKind == ASTKind.VAR_DECL &&
                !field.TestAttr(AstAttr.STATIC) && field.initializer.isSome()) { return false }
        }
        return owner.astKind == ASTKind.CLASS_DECL || owner.astKind == ASTKind.STRUCT_DECL
    }

    static func PrepareInitializer(decl: Decl, shell: Function, types: ChirTypeArena,
        chirType: CHIRType, context: CHIRContext, globals: FaithfulAST2CHIRNodeMap,
        opts: GlobalOptions, mono!: Option<ArenaMonoFunctions> = None): Option<ArenaTranslator> {
        if (opts.enableCompileDebug || opts.enableCoverage || shell.TestAttr(Attribute.CONST) ||
            shell.TestAttr(Attribute.DESERIALIZED)) {
            return None
        }
        if (mono.isNone()) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                if (shell.GetEntryBlock().isSome()) { return None }
                let expr = varDecl.initializer ?? return None
                if (!PreFilterNode(expr, false)) { return None }
            } else if (let Some(patternDecl) <- (decl as VarWithPatternDecl)) {
                let expr = patternDecl.initializer ?? return None
                let pattern = patternDecl.irrefutablePattern ?? return None
                if (!PreFilterNode(expr, false) || !PreFilterBindingPattern(pattern)) { return None }
            } else { return None }
        }
        let work = ArenaTranslator(decl, None, shell, context, types, mono: mono)
        let locals = HashSet<Int64>()
        if (let Some(varDecl) <- (decl as VarDecl)) {
            if (shell.GetEntryBlock().isSome()) { return None }
            let global = ((work.PrepareSymbol(decl, globals) ?? return None) as GlobalVar) ?? return None
            work.PrepareLocation(decl.begin)
            let expr = varDecl.initializer.getOrThrow()
            if (!work.PrepareNode(expr, chirType, globals, locals)) { return None }
            work.initializer = Some(StoreGlobal(expr, global, work.Location(decl)))
        } else if (let Some(patternDecl) <- (decl as VarWithPatternDecl)) {
            let expr = patternDecl.initializer.getOrThrow()
            let pattern = patternDecl.irrefutablePattern.getOrThrow()
            if (!work.PrepareNode(expr, chirType, globals, locals)) { return None }
            if (!work.PrepareBindingPattern(pattern, chirType, globals, locals, true)) { return None }
            work.initializer = Some(StorePattern(expr, pattern))
        } else { return None }
        return Some(work)
    }

    static func PrepareAnnotationTarget(owner: Decl, expr: Expr, global: GlobalVar, shell: Function,
        types: ChirTypeArena, chirType: CHIRType, context: CHIRContext, globals: FaithfulAST2CHIRNodeMap,
        opts: GlobalOptions, mono!: Option<ArenaMonoFunctions> = None): Option<ArenaTranslator> {
        if (opts.enableCompileDebug || opts.enableCoverage || shell.TestAttr(Attribute.DESERIALIZED)) { return None }
        if (mono.isNone() && !PreFilterNode(expr, false)) { return None }
        let work = ArenaTranslator(owner, None, shell, context, types, mono: mono)
        if (!work.PrepareGlobalSymbol(global)) { return None }
        if (!work.PrepareNode(expr, chirType, globals, HashSet<Int64>())) { return None }
        work.initializer = Some(StoreGlobal(expr, global, work.Encode(global.GetDebugLocation())))
        return Some(work)
    }

    private func ApplySubst(ty: Ty): Ty {
        if (let Some(subst) <- activeSubst) { return mono.getOrThrow().manager.GetInstantiatedTy(ty, subst) }
        return ty
    }

    private func ResolveTy(node: Node): Option<Ty> {
        let ty = node.GetTy() ?? return None
        return ApplySubst(ty)
    }

    private func TranslateResolvedType(node: Node, ty: Ty, chirType: CHIRType): Type {
        if (activeSubst.isNone()) { return chirType.TranslateType(node) }
        // Preserve CHIRType's local-slot policy for this occurrence.
        if (node.resolvedMode != ASTMode.NOT && chirType.TranslateType(node).StripAllRefs().IsModal()) {
            return chirType.TranslateType(ty, node.resolvedMode)
        }
        return chirType.TranslateType(ty)
    }

    private func ResolveMemberTypeOpt(node: Node, chirType: CHIRType): Option<Type> {
        let ty = ResolveTy(node) ?? return None
        return Some(TranslateResolvedType(node, ty, chirType))
    }

    private func ResolveRefTarget(ref: RefExpr): Option<Decl> { return ref.GetTarget() }

    private func ResolveCalleeFunc(call: CallExpr): ArenaMonoCallee {
        let registry = mono ?? return NotApplicable
        let target = call.resolvedFunction ?? return NotApplicable
        let ref = call.baseFunc.flatMap({ base => base as NameReferenceExpr })
        let mapping = registry.ConcreteBindings(ref, target, call.GetTy(), activeSubst) ?? return NotApplicable
        if (let Some(fn) <- registry.Find(target, mapping)) { return Found(types.PreparedFunction(fn)) }
        return Missing("missing catalog specialization of " + target.identifier.Val())
    }

    private static func NativeType(ty: Type): Bool {
        if (let Some(refTy) <- (ty as RefType)) { return NativeType(refTy.GetBaseType()) }
        return ty.IsNumeric() || ty.IsUnit() || ty.IsBoolean() || ty.IsRune() ||
            ty.IsTuple() || ty.IsVArray() || ty.IsStruct() || ty.IsClass() || ty.IsEnum() ||
            ty.IsGeneric() || ty.IsNothing() || ty.IsFunc()
    }

    private func PrepareLocation(pos: AstPosition): Unit {
        if (worker.isNone() && sourceFiles.add(pos.fileID)) { InternName(context.GetSourceFileName(UInt32(pos.fileID))) }
    }

    // Synthesized initializers prepare their children before the read-only batch.
    // Function workers inspect each child as they emit it.
    private func PrepareNode(node: Node, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>, rangeLatch!: Bool = false): Bool {
        return worker.isSome() || InspectNode(node, chirType, globals, locals, rangeLatch: rangeLatch)
    }

    private func NodeInfo(node: Node, rangeLatch!: Bool = false): ArenaASTNodeInfo {
        if (let Some(info) <- metadata.get(node.objectId)) { return info }
        let ctx = worker ?? throw ArenaUnsupportedBody()
        if (!InspectNode(node, ctx.chirType, ctx.globals, bodyLocals, rangeLatch: rangeLatch)) {
            throw ArenaUnsupportedBody()
        }
        return metadata.get(node.objectId) ?? throw ArenaUnsupportedBody()
    }

    private func InternType(ty: Type): ChirTypeId {
        if (let Some(w) <- worker) { return w.pool.ImportType(ty) }
        return types.ImportType(ty)
    }

    private func ValueType(ty: Type): ChirTypeId {
        if (let Some(w) <- worker) { return w.pool.ImportType(ty) }
        return types.PreparedType(ty)
    }

    private func InternName(name: String): StrId {
        if (let Some(w) <- worker) { return w.pool.InternString(name) }
        return types.strings.Intern(name)
    }

    private func ValueName(name: String): StrId {
        if (let Some(w) <- worker) { return w.pool.InternString(name) }
        return types.strings.PreparedId(name)
    }

    private func ReadType(id: ChirTypeId): TypeSlot {
        if (let Some(w) <- worker) { return w.pool.ReadType(id) }
        return types.ReadType(id)
    }

    private func TypeArgument(id: ChirTypeId, i: UInt32): ChirTypeId {
        if (let Some(w) <- worker) { return w.pool.TypeArgument(id, i) }
        return types.TypeArgument(id, i)
    }

    private func ConstantId(ty: ChirTypeId, kind: LiteralKind, bits: UInt64): ConstId {
        InternArenaASTConstant(types, ty, kind, bits, worker: worker)
    }

    private func InspectNode(node: Node, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>, rangeLatch!: Bool = false): Bool {
        if (node.astKind == ASTKind.WILDCARD_EXPR) { return true }
        if ((node.astKind == ASTKind.MATCH_CASE_OTHER) && (let Some(arm) <- (node as MatchCaseOther))) {
            if (!PrepareNode(arm.matchExpr.getOrThrow(), chirType, globals, locals)) { return false }
            return PrepareNode(arm.exprOrDecls.getOrThrow(), chirType, globals, locals)
        }
        var data = ArenaASTNodeInfo()
        let expr = node as Expr
        if (let Some(e) <- expr) {
            if (e.mapExpr.isSome() || e.TestAttr(AstAttr.UNSAFE)) {
                return false
            }
            if (let Some(replacement) <- e.desugarExpr) {
                if (!PrepareNode(replacement, chirType, globals, locals)) { return false }
                let lowered = desugared.get(replacement.objectId) ?? replacement
                desugared[e.objectId] = lowered
                return true
            }
        }
        let resolvedTy = ResolveTy(node)
        if ((rangeLatch || (worker.isSome() && node is AssignExpr)) && Ty.IsInitialTy(resolvedTy)) {
            // The range desugar can synthesize an effect-only latch assignment without a Unit type.
            data.ty = unit
        } else if (let Some(astTy) <- resolvedTy) {
            let ty = try {
                TranslateResolvedType(node, astTy, chirType)
            } catch (_: IllegalArgumentException) {
                return false
            }
            if (!NativeType(ty)) { return false }
            data.ty = InternType(ty)
            if ((node as VarDecl).isSome() || (node as IfExpr).isSome() || (node as MatchExpr).isSome() || (node as TryExpr).isSome()) {
                data.refTy = InternType(context.GetRefTy(ty))
            }
        }
        PrepareLocation(node.begin)
        if (worker.isSome() && (let Some(exclave) <- (node as ExclaveExpr))) {
            if (exclave.body.isNone()) { return false }
            metadata[node.objectId] = data
            return true
        }
        let prepareArm = ArenaPrepareArm(node)
        match (prepareArm) {
            case 0 => match (node) {
                case expr: LitConstExpr =>
                    if (expr.siExpr.isSome()) { return false }
                    data.constant = PrepareLiteral(expr, data.ty) ?? return false
                case _ => return false
            }
            case 1 => match (node) {
                case expr: BinaryExpr =>
                    if (expr.TestAttr(AstAttr.SIDE_EFFECT) || BinaryKind(expr.op) == ExprKind.INVALID) {
                        return false
                    }
                    PrepareLocation(expr.operatorPos)
                case _ => return false
            }
            case 2 => match (node) {
                case expr: UnaryExpr =>
                    if (expr.op != TokenKind.NOT && expr.op != TokenKind.SUB) { return false }
                    PrepareLocation(expr.operatorPos)
                case _ => return false
            }
            case 3 => match (node) {
                case expr: TypeConvExpr =>
                    let operand = expr.expr ?? return false
                    if (ResolveTy(operand).isNone()) { return false }
                    let source = ResolveMemberTypeOpt(operand, chirType) ?? return false
                    let targetTy = ResolveMemberTypeOpt(expr, chirType) ?? return false
                    if (data.ty == ARENA_INVALID_ID || !targetTy.IsNumeric() || !source.IsNumeric()) {
                        return false
                    }
                    data.resultType = InternType(source)
                    if (!PrepareNode(operand, chirType, globals, locals)) { return false }
                case _ => return false
            }
            case 4 => match (node) {
                case reference: RefExpr =>
                    if (reference.isSuper) { return false }
                    if (!reference.isThis) {
                        let target = ResolveRefTarget(reference) ?? return false
                        if (target.TestAttr(AstAttr.ENUM_CONSTRUCTOR) && target.astKind == ASTKind.VAR_DECL) {
                            let refTy = ResolveMemberTypeOpt(reference, chirType) ?? return false
                            data = PrepareEnumCtor(target, refTy, data) ?? return false
                            metadata[node.objectId] = data
                            return true
                        }
                        if ((let Some(registry) <- mono) && (let Some(fn) <- (target as FuncDecl)) && !fn.IsMemberDecl() &&
                            (let Some(mapping) <- registry.ConcreteBindings(reference, fn, None, activeSubst))) {
                            let concrete = registry.Find(fn, mapping) ??
                                throw IllegalStateException("missing catalog specialization of " + fn.identifier.Val())
                            if (!PrepareGlobalSymbol(concrete)) { return false }
                            data.symbol = Some(concrete)
                            metadata[node.objectId] = data
                            return true
                        }
                        if (reference.HasNonEmptyTypeArguments() || reference.HasNonEmptyInstantiationTypes()) { return false }
                        // CallExpr prepares its callee separately. Method values need legacy receiver and type substitution.
                        if ((let Some(fn) <- (target as FuncDecl)) && (fn.outerDecl.isSome() ||
                            fn.TestAnyAttr(AstAttr.IN_CLASSLIKE, AstAttr.IN_STRUCT, AstAttr.IN_ENUM) ||
                            fn.TestAttr(AstAttr.IN_EXTEND) || (fn.GetGeneric().map({ g => !g.typeParameters.isEmpty() }) ?? false))) {
                            return false
                        }
                        if (!locals.contains(target.objectId) && !symbols.contains(target.objectId)) {
                            data.symbol = Some(PrepareSymbol(target, globals) ?? return false)
                        }
                    }
                case _ => return false
            }
            case 5 => match (node) {
                case varDecl: VarDecl =>
                    if (varDecl.astKind != ASTKind.VAR_DECL || varDecl.isConst || data.ty == ARENA_INVALID_ID) {
                        return false
                    }
                    data = PrepareLocal(varDecl, data, locals)
                    if (let Some(initExpr) <- varDecl.initializer) {
                        if (!PrepareNode(initExpr, chirType, globals, locals)) { return false }
                    }
                case _ => return false
            }
            case 6 => match (node) {
                case decl: VarWithPatternDecl =>
                    if (decl.isConst) { return false }
                    if (let Some(initializer) <- decl.initializer) {
                        if (!PrepareNode(initializer, chirType, globals, locals)) { return false }
                    }
                    if (!PrepareBindingPattern(decl.irrefutablePattern.getOrThrow(), chirType, globals, locals, false)) {
                        return false
                    }
                case _ => return false
            }
            case 7 => match (node) {
                case assign: AssignExpr =>
                    let left = assign.leftValue.getOrThrow()
                    if (data.ty == ARENA_INVALID_ID || left.desugarExpr.isSome() ||
                        ((left as RefExpr).isNone() && (left as MemberAccess).isNone())) {
                        return false
                    }
                    if (assign.isCompound && ((left as RefExpr).isNone() ||
                        CompoundKind(assign.op) == ExprKind.INVALID || assign.TestAttr(AstAttr.SIDE_EFFECT))) {
                        return false
                    }
                case _ => return false
            }
            case 8 => match (node) {
                case call: CallExpr =>
                    match (call.callKind) {
                        case CallKind.CALL_INVALID | CallKind.CALL_DECLARED_FUNCTION |
                            CallKind.CALL_OBJECT_CREATION | CallKind.CALL_STRUCT_CREATION => ()
                        case _ => return false
                    }
                    if (call.TestAttr(AstAttr.SIDE_EFFECT) || call.HasNonEmptyDefaultArgs()) {
                        return false
                    }
                    let target = call.resolvedFunction ?? return false
                    let base = call.baseFunc ?? return false
                    if (data.ty == ARENA_INVALID_ID || base.mapExpr.isSome() || base.desugarExpr.isSome()) {
                        return false
                    }
                    if (target.TestAttr(AstAttr.ENUM_CONSTRUCTOR)) {
                        let callTy = ResolveMemberTypeOpt(call, chirType) ?? return false
                        data = PrepareEnumCtor(target, callTy, data) ?? return false
                        let astSig = if ((let Some(baseTy) <- ResolveTy(base)) && (let Some(sig) <- (baseTy as FuncTy))) {
                            sig
                        } else {
                            let targetTy = ResolveTy(target) ?? return false
                            (targetTy as FuncTy) ?? return false
                        }
                        let sigOpt: Option<FuncType> = try {
                            chirType.TranslateType(astSig) as FuncType
                        } catch (_: IllegalArgumentException) {
                            None
                        } catch (_: IllegalStateException) {
                            // A stale callee signature can refer to an unregistered nominal type.
                            None
                        }
                        let sig = sigOpt ?? return false
                        if (!data.enumTuple || sig.GetNumOfParams() != call.args.size ||
                            InternType(sig.GetReturnType()) != data.ty) { return false }
                        instantiations[call.objectId] = Array<ChirTypeId>(call.args.size, { i =>
                            InternType(sig.GetParamType(i))
                        })
                    } else {
                        let specialized = ResolveCalleeFunc(call).RequiredId()
                        let fn = if (let Some(id) <- specialized) {
                            let concrete = mono.getOrThrow().Shell(id)
                            if (!PrepareGlobalSymbol(concrete)) { return false }
                            concrete
                        } else {
                            let sym = PrepareSymbol(target, globals) ?? return false
                            (sym as Function) ?? return false
                        }
                        data.symbol = Some(fn)
                        if (IsInstanceConstructor(target)) {
                            data = PrepareConstruction(call, target, fn, base, chirType, data, specialized.isSome()) ?? return false
                        } else if (specialized.isSome() && target.TestAttr(AstAttr.STATIC)) {
                            if (base.GetTarget() != Some(target) || fn.GetNumOfParams() != call.args.size) {
                                return false
                            }
                        } else if (fn.GetParentCustomTypeDef().isSome()) {
                            data.memberBaseType = PrepareMemberCall(call, target, fn, base, chirType, globals, locals,
                                specialized.isSome()) ?? return false
                        } else {
                            let reference = (base as RefExpr) ?? return false
                            if (ResolveRefTarget(reference) != Some(target) || fn.GetNumOfParams() != call.args.size ||
                                (call.callKind != CallKind.CALL_INVALID && call.callKind != CallKind.CALL_DECLARED_FUNCTION)) {
                                return false
                            }
                            if (specialized.isNone() && (let Some(args) <- reference.GetInstantiationTypesOrNone())) {
                                instantiations[call.objectId] = Array<ChirTypeId>(args.size, { i =>
                                    InternType(chirType.TranslateType(ApplySubst(args[i])))
                                })
                            }
                        }
                    }
                    let ordered = call.desugarArgs
                    if ((let Some(args) <- ordered) && args.size != call.args.size) { return false }
                    let preparedArgs = ArrayList<Expr>(call.args.size)
                    for (i in 0..call.args.size) {
                        let arg = if (let Some(args) <- ordered) { args[i] ?? return false } else { call.args[i] }
                        if (arg.withInout || arg.TestAttr(AstAttr.HAS_INITIAL)) { return false }
                        let argument = arg.expr ?? return false
                        if (!PrepareNode(argument, chirType, globals, locals)) { return false }
                        preparedArgs.add(argument)
                    }
                    callArguments[call.objectId] = preparedArgs.toArray()
                case _ => return false
            }
            case 9 => match (node) {
                case lambda: LambdaExpr =>
                    let lambdaTy = ResolveMemberTypeOpt(lambda, chirType) ?? return false
                    let signature = (lambdaTy as FuncType).getOrThrow()
                    if (worker.isNone() && (signature.IsCFunc() || lambda.TestAttr(AstAttr.MOCK_SUPPORTED))) { return false }
                    data.lambdaCFunc = signature.IsCFunc()
                    let ret = signature.GetReturnType()
                    data.resultType = InternType(ret)
                    data.refTy = InternType(context.GetRefTy(ret))
                    InternName("$lambda")
                    let fnBody = lambda.funcBody ?? return false
                    if (fnBody.paramLists.size != 1 || fnBody.paramLists[0].params.size != signature.GetNumOfParams()) {
                        return false
                    }
                    let params = fnBody.paramLists[0].params
                    for (i in 0..params.size) {
                        let param = params[i]
                        var paramInfo = ArenaASTNodeInfo()
                        paramInfo.ty = InternType(signature.GetParamType(i))
                        paramInfo.name = InternName(param.identifier.GetRawText())
                        metadata[param.objectId] = paramInfo
                        PrepareLocation(param.begin)
                        PrepareLocation(param.identifier.Begin())
                        locals.add(param.objectId)
                    }
                    if (!PrepareNode(fnBody.body.getOrThrow(), chirType, globals, locals)) { return false }
                case _ => return false
            }
            case 10 => match (node) {
                case _: ArrayLit =>
                    if (ReadType(data.ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))) {
                        return false
                    }
                case _ => return false
            }
            case 11 => match (node) {
                case expr: SubscriptExpr =>
                    let varray = expr.baseExpr.flatMap({ e => ResolveTy(e) }).map({ t => t.kind == AstTypeKind.TYPE_VARRAY })
                    if (!(varray ?? false) && (!expr.isTupleAccess || expr.indexExprs.size != 1 ||
                        (expr.indexExprs[0] as LitConstExpr).isNone())) { return false }
                case _ => return false
            }
            case 12 => match (node) {
                case expr: MemberAccess =>
                    if ((let Some(target) <- expr.target) && target.TestAttr(AstAttr.ENUM_CONSTRUCTOR) &&
                        target.astKind == ASTKind.VAR_DECL) {
                        let memTy = ResolveMemberTypeOpt(expr, chirType) ?? return false
                        data = PrepareEnumCtor(target, memTy, data) ?? return false
                        PrepareLocation(target.begin)
                        metadata[node.objectId] = data
                        return true
                    }
                    let field = (expr.target ?? return false) as VarDecl
                    let target = field ?? return false
                    let base = expr.baseExpr ?? return false
                    let owner = target.outerDecl ?? return false
                    if (target.astKind != ASTKind.VAR_DECL || target.TestAttr(AstAttr.STATIC) ||
                        (base as MemberAccess).isSome()) {
                        return false
                    }
                    if (ResolveTy(base).map({ ty => ty.IsGeneric() }) ?? false) {
                        let baseTy = ResolveMemberTypeOpt(base, chirType) ?? return false
                        let generic = (baseTy.StripAllRefs() as GenericType) ?? return false
                        let def = chirType.TryGetGlobalNominalCache(owner) ?? return false
                        for (bound in generic.GetUpperBounds()) {
                            if ((let Some(cls) <- (bound.StripAllRefs() as ClassType)) &&
                                cls.GetClassDef().nodeId == def.nodeId && !bound.IsGenericRelated()) {
                                let concrete = context.WithModal(cls, ASTModal2CHIRModal(base.resolvedMode))
                                data.memberBaseType = InternType(context.GetRefTy(concrete))
                                break
                            }
                        }
                        // Inherited bounds and bounds with residual generic arguments need legacy substitution.
                        if (data.memberBaseType == ARENA_INVALID_ID) { return false }
                    }
                    data.name = InternName(target.identifier.Val())
                    let exprTy = ResolveMemberTypeOpt(expr, chirType) ?? return false
                    data.refTy = InternType(context.GetRefTy(exprTy))
                case _ => return false
            }
            case 13 => match (node) {
                case expr: SpawnExpr =>
                    let future = (expr.futureObj ?? return false).initializer ?? return false
                    if (!PrepareNode(future, chirType, globals, locals)) { return false }
                    if ((let Some(arg) <- expr.arg) && (let Some(desugared) <- arg.desugarExpr)) {
                        if (!PrepareNode(desugared, chirType, globals, locals)) { return false }
                    }
                case _ => return false
            }
            case 14 => match (node) {
                case expr: ForInExpr =>
                    if (let ForInKind.FORIN_RANGE <- expr.forInKind) {
                        if (!PrepareRange(expr, chirType, globals, locals)) { return false }
                        metadata[node.objectId] = data
                        return true
                    }
                    let range = PrepareClosedRange(expr) ?? return false
                    closedRanges[expr.objectId] = range
                    let (start, stop, _) = range
                    let ty = ResolveMemberTypeOpt(start, chirType) ?? return false
                    if (!ty.IsInteger()) { return false }
                    if (!PrepareNode(start, chirType, globals, locals)) { return false }
                    if (!PrepareNode(stop, chirType, globals, locals)) { return false }
                    data.resultType = InternType(ty)
                    data.refTy = InternType(context.GetRefTy(ty))
                    data.constant = ConstantId(data.resultType, LiteralKind.INT, 1)
                    if (let Some(pattern) <- expr.pattern) {
                        let bindingOpt = RangeBindingOpt(pattern) ?? return false
                        if (let Some(decl) <- bindingOpt) { locals.add(decl.objectId) }
                    }
                    if (let Some(guard) <- expr.patternGuard) {
                        if (!PrepareNode(guard, chirType, globals, locals)) { return false }
                    }
                    if (!PrepareNode(expr.body.getOrThrow(), chirType, globals, locals)) { return false }
                case _ => return false
            }
            case 15 => match (node) {
                case expr: TryExpr =>
                    if (!PrepareTry(expr, chirType, globals, locals)) { return false }
                case _ => return false
            }
            case 16 => match (node) {
                case expr: MatchExpr =>
                    if (expr.matchMode || expr.selector.isSome() || !expr.matchCases.isEmpty() || expr.matchCaseOthers.isEmpty() ||
                        expr.matchCaseOthers[expr.matchCaseOthers.size - 1].matchExpr.getOrThrow().astKind !=
                            ASTKind.WILDCARD_EXPR) { return false }
                case _ => return false
            }
            case 17 => match (node) {
                case expr: Expr =>
                    if ((expr as AstBlock).isNone() &&
                        (expr as IfExpr).isNone() && (expr as WhileExpr).isNone() && (expr as DoWhileExpr).isNone() &&
                        (expr as JumpExpr).isNone() && (expr as ThrowExpr).isNone() && (expr as ParenExpr).isNone() && (expr as ReturnExpr).isNone() &&
                        (expr as TupleLit).isNone()) { return false }
                case _ => return false
            }
            case _ => return false
        }
        metadata[node.objectId] = data
        if (worker.isNone() && ArenaPrepareArmWalksChildren(prepareArm)) {
            for (child in node.Children()) {
                if (!PrepareNode(child, chirType, globals, locals)) { return false }
            }
        }
        return true
    }

    private func PrepareRange(expr: ForInExpr, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>): Bool {
        let range = ((expr.inExpression ?? return false) as AstBlock) ?? return false
        if (range.body.size != 4 || (range.body[0] as VarDecl).isNone() || (range.body[1] as VarDecl).isNone() ||
            (range.body[2] as AssignExpr).isNone() || (range.body[3] as BinaryExpr).isNone()) {
            return false
        }
        for (i in 0..range.body.size) {
            if (!PrepareNode(range.body[i], chirType, globals, locals, rangeLatch: i == 2)) { return false }
        }
        if (let Some(pattern) <- expr.pattern) {
            let bindingOpt = RangeBindingOpt(pattern) ?? return false
            if (let Some(binding) <- bindingOpt) {
                if (binding.initializer.isNone()) { return false }
                if (!PrepareNode(binding, chirType, globals, locals)) { return false }
            }
        }
        if (let Some(guard) <- expr.patternGuard) {
            if (!PrepareNode(guard, chirType, globals, locals)) { return false }
        }
        let body = expr.body ?? return false
        return PrepareNode(body, chirType, globals, locals)
    }

    private func PrepareLocal(decl: VarDecl, data: ArenaASTNodeInfo, locals: HashSet<Int64>): ArenaASTNodeInfo {
        var info = data
        locals.add(decl.objectId)
        PrepareLocation(decl.begin)
        PrepareLocation(decl.identifier.Begin())
        info.name = InternName(decl.identifier.Val())
        return info
    }

    private func PrepareBindingPattern(pattern: Pattern, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>, global: Bool, expected!: Option<Type> = None): Bool {
        if (ResolveTy(pattern).isNone()) { return false }
        let tyOpt: Option<Type> = try {
            ResolveMemberTypeOpt(pattern, chirType)
        } catch (_: IllegalArgumentException) {
            None
        }
        let ty = tyOpt ?? return false
        if (!NativeType(ty)) { return false }
        if ((let Some(elementTy) <- expected) && ty != elementTy) { return false }
        var data = ArenaASTNodeInfo()
        data.ty = InternType(ty)
        match (pattern) {
            case tuple: TuplePattern =>
                let elements = ((ty as TupleType) ?? return false).GetElementTypes()
                if (tuple.patterns.size != elements.size) { return false }
                for (i in 0..elements.size) {
                    if (!PrepareBindingPattern(tuple.patterns[i], chirType, globals, locals, global, expected: elements[i])) {
                        return false
                    }
                }
            case binding: VarPattern =>
                let v = binding.varDecl ?? return false
                if (v.isConst || Ty.IsInitialTy(ResolveTy(v))) { return false }
                let vTy = ResolveMemberTypeOpt(v, chirType) ?? return false
                if (vTy != ty) { return false }
                if (global) {
                    PrepareLocation(v.begin)
                    data.symbol = Some(PrepareSymbol(v, globals) ?? return false)
                }
                else {
                    data.refTy = InternType(context.GetRefTy(ty))
                    metadata[v.objectId] = PrepareLocal(v, data, locals)
                }
            case _: WildcardPattern => ()
            case _ => return false
        }
        metadata[pattern.objectId] = data
        return true
    }

    private func PrepareEnumCtor(ctor: Decl, ty: Type, data: ArenaASTNodeInfo): Option<ArenaASTNodeInfo> {
        var info = data
        let enumTy = (ty as EnumType) ?? return None
        let owner = ((ctor.outerDecl ?? return None) as EnumDecl) ?? return None
        let def = enumTy.GetEnumDef()
        let ctors = def.GetCtors()
        // Instantiated enum types share their definition with the generic declaration.
        if (ctors.size != owner.constructors.size) { return None }
        for (i in 0..ctors.size) {
            if (owner.constructors[i].objectId != ctor.objectId) { continue }
            if (ctors[i].name != ctor.identifier.Val()) { return None }
            let optionLike = def.IsOptionLike()
            info.resultType = if (optionLike) { bool } else { InternType(context.GetUInt32Ty()) }
            info.constant = ConstantId(info.resultType,
                if (optionLike) { LiteralKind.BOOL } else { LiteralKind.INT },
                if (optionLike && i != 0) { 1 } else { UInt64(i) })
            info.enumTuple = owner.hasArguments
            return Some(info)
        }
        return None
    }

    private func PrepareConstruction(call: CallExpr, target: FuncDecl, fn: Function, base: Expr,
        chirType: CHIRType, data: ArenaASTNodeInfo, specialized: Bool): Option<ArenaASTNodeInfo> {
        if ((let Some(ref) <- (base as RefExpr)) && (ref.isThis || ref.isSuper)) { return None }
        if ((call.callKind != CallKind.CALL_OBJECT_CREATION && call.callKind != CallKind.CALL_STRUCT_CREATION) ||
            fn.GetNumOfParams() != call.args.size + 1) { return None }
        var info = data
        let owner = target.outerDecl ?? return None
        let callTy = ResolveMemberTypeOpt(call, chirType) ?? return None
        let ty = callTy.StripAllRefs()
        let def = fn.GetParentCustomTypeDef() ?? return None
        let nominal = (ty as CustomType) ?? return None
        if ((!ty.IsStruct() && !ty.IsClass()) || ty.IsGenericRelated() ||
            (!specialized && !nominal.GetGenericArgs().isEmpty()) ||
            (chirType.TryGetGlobalNominalCache(owner).map({ d => d.nodeId }) ?? -1) != def.nodeId ||
            nominal.GetCustomTypeDef().nodeId != def.nodeId) { return None }
        info.resultType = InternType(ty)
        info.refTy = InternType(context.GetRefTy(ty))
        if (InternType(fn.GetParam(0).GetType().getOrThrow()) != info.refTy) {
            return None
        }
        return Some(info)
    }

    private func PrepareMemberCall(call: CallExpr, target: FuncDecl, fn: Function, base: Expr,
        chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap, locals: HashSet<Int64>, specialized: Bool): Option<ChirTypeId> {
        let member = (base as MemberAccess) ?? return None
        let receiverExpr = member.baseExpr ?? return None
        let owner = target.outerDecl ?? return None
        let def = fn.GetParentCustomTypeDef().getOrThrow()
        let receiverTy = ResolveMemberTypeOpt(receiverExpr, chirType) ?? return None
        let nominal = (receiverTy.StripAllRefs() as CustomType) ?? return None
        if ((call.callKind != CallKind.CALL_INVALID && call.callKind != CallKind.CALL_DECLARED_FUNCTION) ||
            target.TestAnyAttr(AstAttr.STATIC, AstAttr.MUT, AstAttr.OPEN) || target.TestAttr(AstAttr.ABSTRACT) ||
            (owner.astKind != ASTKind.STRUCT_DECL && owner.astKind != ASTKind.CLASS_DECL) ||
            nominal.GetCustomTypeDef().nodeId != def.nodeId || member.target != Some(target) ||
            (!specialized && (!nominal.GetGenericArgs().isEmpty() || member.HasNonEmptyInstantiationTypes())) ||
            fn.GetNumOfParams() != call.args.size + 1) { return None }
        let expected = fn.GetParam(0).GetType().getOrThrow()
        if (expected != receiverTy) { return None }
        if (!PrepareNode(receiverExpr, chirType, globals, locals)) { return None }
        return Some(InternType(receiverTy))
    }

    private func PrepareTry(expr: TryExpr, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>): Bool {
        if (!expr.resourceSpec.isEmpty() || !expr.handlers.isEmpty() || expr.TestAttr(AstAttr.MACRO_INVOKE_BODY) ||
            expr.catchBlocks.size != expr.catchPatterns.size ||
            (expr.catchBlocks.isEmpty() && expr.finallyBlock.isNone())) { return false }
        let exceptionRef: Type = if (let Some(w) <- worker) { w.baseExceptionType ?? return false } else {
            let base = context.GetObjectTy() ?? context.GetAnyTy() ?? return false
            context.GetRefTy(base)
        }
        let exceptionType = InternType(exceptionRef)
        let allClasses = HashMap<String, ChirTypeId>()
        if (!PrepareNode(expr.tryBlock.getOrThrow(), chirType, globals, locals)) { return false }
        let caseList = ArrayList<ArenaCatchPlan>(expr.catchPatterns.size)
        for (i in 0..expr.catchPatterns.size) {
            let pattern = expr.catchPatterns[i]
            let targets = ArrayList<Type>()
            var binding: Option<VarDecl> = None
            var bindingType: ChirTypeId = ARENA_INVALID_ID
            if (let Some(except) <- (pattern as ExceptTypePattern)) {
                for (typeNode in except.types) {
                    targets.add(ResolveMemberTypeOpt(typeNode, chirType) ?? return false)
                }
                let bindingOpt = RangeBindingOpt(except.pattern.getOrThrow()) ?? return false
                binding = bindingOpt
                if (let Some(v) <- binding) {
                    locals.add(v.objectId)
                    let vTy = ResolveMemberTypeOpt(v, chirType) ?? return false
                    bindingType = InternType(vTy)
                }
            } else if ((pattern as WildcardPattern).isSome()) {
                let ty = ResolveTy(pattern).map({ t => chirType.TranslateType(t) }) ?? exceptionRef
                targets.add(ty)
            } else { return false }
            if (targets.isEmpty()) { return false }
            let idList = ArrayList<ChirTypeId>(targets.size)
            for (j in 0..targets.size) {
                let target = targets[j]
                let cls = (target.StripAllRefs() as ClassType) ?? return false
                if (ResolveTy(pattern).isSome() || (pattern as ExceptTypePattern).isSome()) {
                    allClasses[cls.ToString()] = InternType(cls)
                }
                idList.add(InternType(target))
            }
            if (!PrepareNode(expr.catchBlocks[i], chirType, globals, locals)) { return false }
            caseList.add(ArenaCatchPlan(idList.toArray(), binding, bindingType))
        }
        let landingTypes = if (let Some(finallyBlock) <- expr.finallyBlock) {
            if (!PrepareNode(finallyBlock, chirType, globals, locals)) { return false }
            Array<ChirTypeId>()
        } else {
            let names = ArrayList<String>()
            for ((name, _) in allClasses) { names.add(name) }
            sort(names, stable: true)
            Array<ChirTypeId>(names.size, { i => allClasses[names[i]] })
        }
        exceptions[expr.objectId] = ArenaTryPlan(exceptionType, caseList.toArray(), landingTypes)
        return true
    }

    private func PrepareSymbol(target: Decl, globals: FaithfulAST2CHIRNodeMap): Option<GlobalValue> {
        let value = globals.TryGet(target) ?? return None
        let symbol = (value as GlobalValue) ?? return None
        if ((symbol as Function).isSome() && target.TestAnyAttr(AstAttr.INTRINSIC, AstAttr.FOREIGN)) {
            return None
        }
        if (!PrepareGlobalSymbol(symbol)) { return None }
        return Some(symbol)
    }

    private func PrepareGlobalSymbol(symbol: GlobalValue): Bool {
        if (let Some(entries) <- symbol.GetAnnotations()) {
            var warning: Option<DebugLocation> = None
            var linkage: Option<BasicLinkage> = None
            var skip: Option<SkipKind> = None
            for ((_, annotation) in entries) {
                match (annotation) {
                    case loc: DebugLocationInfoForWarning =>
                        let location = DebugLocationInfoForWarning.Extract(loc)
                        InternName(location.GetAbsPath())
                        warning = Some(location)
                    case info: LinkTypeInfo => linkage = Some(LinkTypeInfo.Extract(info))
                    case info: SkipCheck => skip = Some(SkipCheck.Extract(info))
                    case _ => return false
                }
            }
            symbolAnnotations[symbol.nodeId] = (warning, linkage, skip)
        }
        if (let Some(ty) <- symbol.GetType()) { InternType(ty) }
        if (let Some(fn) <- (symbol as Function)) {
            if (worker.isNone()) { types.ImportFunctionDecl(fn) }
        } else if (let Some(global) <- (symbol as GlobalVar)) {
            if (worker.isNone()) { types.ImportGlobal(global) }
        } else {
            return false
        }
        InternName(symbol.GetIdentifier())
        InternName(symbol.GetSrcCodeIdentifier())
        InternName(GetDebugLocation(symbol).GetAbsPath())
        return true
    }

    private func PrepareLiteral(expr: LitConstExpr, ty: ChirTypeId): Option<ConstId> {
        let (kind, bits) = match (expr.kind) {
            case LitConstKind.INTEGER | LitConstKind.RUNE_BYTE => (LiteralKind.INT, expr.GetConstNumValue().map({ n => n.asInt.Uint64() }) ?? 0u64)
            case LitConstKind.FLOAT =>
                var value = expr.GetConstNumValue().map({ n => n.asFloat.value }) ?? 0.0
                if (ReadType(ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_FLOAT32))) {
                    try (text = unsafe { LibC.mallocCString(expr.stringValue.replace("_", "")) }.asResource()) {
                        value = unsafe { CJSelfhostStrtoldToFloat32(text.value) }
                    }
                }
                (LiteralKind.FLOAT, value.toBits())
            case LitConstKind.STRING | LitConstKind.JSTRING =>
                if (ReadType(ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) {
                    return None
                }
                (LiteralKind.STRING, UInt64(InternName(expr.stringValue)))
            case LitConstKind.BOOL => (LiteralKind.BOOL, if (expr.stringValue == "true") { 1u64 } else { 0u64 })
            case LitConstKind.UNIT => (LiteralKind.UNIT, 0u64)
            case LitConstKind.RUNE => (LiteralKind.RUNE, UInt64(expr.codepoint[0]))
            case _ => return None
        }
        return Some(ConstantId(ty, kind, bits))
    }

    // Run is the last reader of the prepare-time side tables: PublishMetadata
    // only needs the body plus the lambda, local and unreachable lists.
    // HashMap.clear() keeps its backing arrays, so fresh tables replace the old ones.
    func ReleasePrepared(): Unit {
        symbols = HashMap<Int64, ValId>()
        metadata = HashMap<Int64, ArenaASTNodeInfo>()
        desugared = HashMap<Int64, Expr>()
        instantiations = HashMap<Int64, Array<ChirTypeId>>()
        callArguments = HashMap<Int64, Array<Expr>>()
        exceptions = HashMap<Int64, ArenaTryPlan>()
        sourceFiles = HashSet<UInt64>()
        external = HashMap<Int64, ValId>()
        symbolAnnotations = HashMap<Int64, (Option<DebugLocation>, Option<BasicLinkage>, Option<SkipKind>)>()
        closedRanges = HashMap<Int64, (Expr, Expr, Int64)>()
        loops = HashMap<Int64, (BlockId, BlockId)>()
    }

    func Run(): Option<ChirFuncArena> {
        try {
            group = body.CreateGroup()
            body.SetRootGroup(group)
            current = NewBlock()
            let entry = current
            body.SetGroupEntry(group, entry)
            let params = if (initializer.isNone()) { BindParameters() } else { Array<ValId>() }
            returnSlot = EmitValue(ExprKind.ALLOCATE, returnRef, [], payload: [UInt64(returnTy)], meta: 1)
            body.SetGroupParameters(group, params, returnValue: returnSlot)
            let forwardsReceiver = ConstructorReturnsReceiver(shell)
            if (forwardsReceiver) { Store(receiver, returnSlot) }
            match (initializer) {
                case Some(StoreGlobal(expr, global, loc)) =>
                    let dest = External(global)
                    let ty = RefBase(body.ReadValue(dest).typeId)
                    if (ty == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
                    Store(TypedArg(expr, ty), dest, loc: loc)
                case Some(StorePattern(expr, pattern)) => TranslateBindingPattern(pattern, Arg(expr))
                case None =>
                    let astEntry = NewBlock()
                    Goto(astEntry)
                    current = astEntry
                    let result = TranslateBlock(astBody.getOrThrow())
                    if (!forwardsReceiver && result != ARENA_INVALID_ID) { Store(result, returnSlot) }
            }
            body.AppendExpr(current, ExprKind.EXIT, [])
            return Some(body)
        } catch (_: ArenaUnsupportedBody) {
            return None
        }
    }

    private func BindParameters(): Array<ValId> {
        let astParams = (decl as FuncDecl).getOrThrow().funcBody.getOrThrow().paramLists[0].params
        let count = shell.GetNumOfParams()
        let offset = count - astParams.size
        return Array<ValId>(count, { i =>
            let param = shell.GetParam(i)
            let ty = param.GetType().getOrThrow()
            let id = if (let Some(b) <- emitter) { b.CreateParameter(ty, GetDebugLocation(param), group).id }
                else { body.CreateValue(ARENA_PARAMETER, ValueType(ty), meta: UInt32(i)) }
            CopySymbolMetadata(id, param)
            if (i < offset) {
                receiver = id
                if (NeedReceiverDebug()) {
                    EmitValue(ExprKind.DEBUGEXPR, unit, [id], payload: [UInt64(ValueName("this"))])
                }
                return id
            }
            let ast = astParams[i - offset]
            symbols[ast.objectId] = id
            let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [id],
                payload: [UInt64(ValueName(ast.identifier.GetRawText()))],
                loc: Encode(TranslateLocationWithoutScope(context, ast.begin, ast.end)))
            Warning(debug, GetDeclLoc(context, ast))
            id
        })
    }

    private func NeedReceiverDebug(): Bool {
        if (shell.TestAttr(Attribute.STATIC)) { return false }
        let def = shell.GetParentCustomTypeDef() ?? return false
        if (let Some(extension) <- (def as ExtendDef)) {
            return extension.GetExtendedType().getOrThrow().IsNominal()
        }
        return true
    }

    private func CopySymbolMetadata(id: ValId, value: Value): Unit {
        let attrs = value.SnapshotAttrs()
        let name = value.GetIdentifier()
        let source = value.GetSrcCodeIdentifier()
        body.SetValueMetadata(id, body.ReadValue(id).typeId, attrs.GetRawAttrs(), attrs.GetHiAttrs(),
            name: if (name.isEmpty()) { ARENA_INVALID_ID } else { ValueName(name) },
            sourceName: if (source.isEmpty()) { ARENA_INVALID_ID } else { ValueName(source) },
            loc: Encode(GetDebugLocation(value)))
    }

    private func External(symbol: GlobalValue): ValId {
        if (let Some(id) <- external.get(symbol.nodeId)) { return id }
        let (tag, meta) = match (symbol) {
            case fn: Function => (ARENA_FUNCTION, types.PreparedFunction(fn))
            case global: GlobalVar => (ARENA_GLOBAL, types.PreparedGlobal(global))
            case _ => throw ArenaUnsupportedBody()
        }
        let id = body.CreateValue(tag, ValueType(symbol.GetType().getOrThrow()), meta: meta)
        CopySymbolMetadata(id, symbol)
        if (let Some((warning, linkage, skip)) <- symbolAnnotations.get(symbol.nodeId)) {
            let annotations = ArrayList<ArenaAnnotationSlot>()
            if (let Some(loc) <- warning) {
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, Encode(loc)))
            }
            if (let Some(info) <- linkage) {
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(BasicLinkageIndex(info))))
            }
            if (let Some(info) <- skip) {
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(info))))
            }
            body.SetValueAnnotations(id, annotations.toArray())
        }
        external[symbol.nodeId] = id
        return id
    }

    private func Encode(loc: DebugLocation): UInt64 {
        if (let Some(b) <- emitter) { return b.Encode(loc) }
        if (loc == INVALID_LOCATION) { return 0 }
        return body.EncodeLocationWithPath(loc, pathIds.Resolve(loc.GetAbsPath(), types.strings))
    }

    private func Location(node: Node): UInt64 { return Encode(Location(node.begin, node.end)) }

    private func Location(begin: AstPosition, end: AstPosition): DebugLocation {
        match (begin.GetStatus()) {
            case PositionStatus.IGNORE =>
                return DebugLocation(context.GetSourceFileName(UInt32(begin.fileID)), UInt32(begin.fileID),
                    Position(), Position())
            case _ => ()
        }
        var loc = TranslateLocationWithoutScope(context, begin, end)
        loc.SetScopeInfo(scope)
        return loc
    }

    private func Warning(result: ValId, loc: DebugLocation): Unit {
        body.SetExprAnnotations(body.ReadValue(result).defExpr,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, Encode(loc))])
    }

    private func EmitValue(kind: ExprKind, ty: ChirTypeId, operands: Array<ValId>,
        payload!: Array<UInt64> = [], loc!: UInt64 = 0, meta!: UInt32 = 0): ValId {
        let result = body.CreateValue(ARENA_LOCAL, ty, meta: meta)
        localNames.add(result)
        body.AppendExpr(current, kind, operands, result: result, payload: payload, loc: loc)
        return result
    }

    private func Constant(ty: ChirTypeId, constant: ConstId, loc!: UInt64 = 0): ValId {
        let operand = body.CreateValue(ARENA_LITERAL, ty, meta: constant)
        return EmitValue(ExprKind.CONSTANT, ty, [operand], loc: loc)
    }

    private func Allocate(ty: ChirTypeId, refTy: ChirTypeId, loc: UInt64): ValId {
        return EmitValue(ExprKind.ALLOCATE, refTy, [], payload: [UInt64(ty)], loc: loc)
    }

    private func RefBase(ty: ChirTypeId): ChirTypeId {
        if (ReadType(ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            return ARENA_INVALID_ID
        }
        return TypeArgument(ty, 0)
    }

    private func Load(value: ValId, loc: UInt64): ValId {
        let base = RefBase(body.ReadValue(value).typeId)
        if (base == ARENA_INVALID_ID) { return value }
        let kind = ReadType(base).kind
        if (kind == UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) || kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))) {
            return value
        }
        return EmitValue(ExprKind.LOAD, base, [value], loc: loc)
    }

    private func Store(value: ValId, dest: ValId, loc!: UInt64 = 0): Unit {
        if (body.ReadValue(value).typeId != RefBase(body.ReadValue(dest).typeId)) { throw ArenaUnsupportedBody() }
        EmitValue(ExprKind.STORE, unit, [value, dest], loc: loc)
    }

    private func Goto(dest: BlockId, loc!: UInt64 = 0, skipWarning!: Bool = false): ExprId {
        let id = body.AppendExpr(current, ExprKind.GOTO, [body.ReadBlock(dest).value], loc: loc)
        if (skipWarning) { MarkSkipWarning(id) }
        return id
    }

    private func MarkSkipWarning(expr: ExprId): Unit {
        body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK,
            UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))])
    }

    private func Branch(cond: ValId, yes: BlockId, no: BlockId, source: SourceExpr, loc: UInt64): ExprId {
        if (body.ReadValue(cond).typeId != bool) { throw ArenaUnsupportedBody() }
        return body.AppendExpr(current, ExprKind.BRANCH, [cond, body.ReadBlock(yes).value, body.ReadBlock(no).value],
            payload: [UInt64(SourceExprIndex(source))], loc: loc)
    }

    private func NewBlock(): BlockId {
        if (let Some(b) <- emitter) { return b.CreateBlock(group) }
        return body.CreateBlock(group)
    }

    private func SetBlockLocation(block: BlockId, loc: UInt64): Unit {
        let id = body.ReadBlock(block).value
        let attrs = body.ReadValue(id).attrBits
        body.SetValueMetadata(id, ARENA_INVALID_ID, attrs, body.ValueAttributes(id)[1], loc: loc)
    }

    private func RecordUnreachable(term: ExprId, loc: UInt64): Unit {
        current = NewBlock()
        SetBlockLocation(current, loc)
        unreachable.add((current, term))
    }

    private func TranslateBlock(block: AstBlock): ValId {
        for (i in 0..block.body.size) {
            let node = block.body[i]
            let value = Translate(node)
            if (i == block.body.size - 1) {
                return if (value == ARENA_INVALID_ID || (node as Expr).isNone()) { value } else { Load(value, Location(node)) }
            }
            if (let Some(literal) <- (node as LitConstExpr)) {
                if (literal.kind == LitConstKind.UNIT) { Constant(unit, unitConst, loc: Location(literal)) }
            }
        }
        return ARENA_INVALID_ID
    }

    private func LoweredExpr(expr: Expr): Expr {
        if (worker.isNone()) { return desugared.get(expr.objectId) ?? expr }
        var currentExpr = expr
        while (let Some(next) <- currentExpr.desugarExpr) { currentExpr = next }
        return currentExpr
    }

    private func Arg(expr: Expr): ValId {
        let value = Translate(expr)
        if (value != ARENA_INVALID_ID) { return value }
        let lowered = LoweredExpr(expr)
        if (NodeInfo(lowered).ty == unit) { return Constant(unit, unitConst) }
        throw ArenaUnsupportedBody()
    }

    private func Address(expr: RefExpr): ValId {
        if (expr.isThis) {
            if (receiver == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            return receiver
        }
        let target = ResolveRefTarget(expr).getOrThrow()
        if (let Some(id) <- symbols.get(target.objectId)) { return id }
        return External(NodeInfo(expr).symbol ?? throw ArenaUnsupportedBody())
    }

    private func Translate(node: Node, rangeLatch!: Bool = false): ValId {
        let replacementNode = if (worker.isSome()) {
            (node as Expr).flatMap({ e =>
                if (e.mapExpr.isSome() || e.TestAttr(AstAttr.UNSAFE)) { throw ArenaUnsupportedBody() }
                e.desugarExpr
            })
        } else { desugared.get(node.objectId) }
        if (let Some(replacement) <- replacementNode) {
            if (let Some(block) <- (replacement as AstBlock)) {
                let entry = NewBlock()
                Goto(entry)
                current = entry
                return TranslateBlock(block)
            }
            return Translate(replacement)
        }
        let data = NodeInfo(node, rangeLatch: rangeLatch)
        return match (node) {
            case expr: LitConstExpr =>
                if (data.ty == unit) { ARENA_INVALID_ID } else { Constant(data.ty, data.constant, loc: Location(expr)) }
            case expr: RefExpr =>
                if (data.constant != ARENA_INVALID_ID) { TranslateNullaryEnum(data, Location(expr), Location(expr)) }
                else { Load(Address(expr), Location(expr)) }
            case expr: ParenExpr => Arg(expr.expr.getOrThrow())
            case expr: BinaryExpr => TranslateBinary(expr, data.ty)
            case expr: UnaryExpr => TranslateUnary(expr, data.ty)
            case expr: TypeConvExpr =>
                let overflow = expr.overflowStrategy
                let exceptional = if (IsInteger(data.ty) && overflow != OverflowStrategy.THROWING) {
                    ExprKind.INVALID
                } else { ExprKind.TRY_NUMERIC_CAST }
                let value = TypedArg(expr.expr.getOrThrow(), data.resultType)
                EmitMayThrow(ExprKind.NUMERIC_CAST, exceptional, data.ty, [value],
                    [UInt64(OverflowStrategyIndex(if (landing != ARENA_INVALID_ID && exceptional != ExprKind.INVALID) {
                        OverflowStrategy.THROWING
                    } else { overflow }))], Location(expr))
            case expr: CallExpr => TranslateCall(expr, data)
            case expr: TupleLit => TranslateTuple(expr, data.ty)
            case expr: LambdaExpr => TranslateLambda(expr, data)
            case expr: ArrayLit =>
                let element = TypeArgument(data.ty, 0)
                let args = Array<ValId>(expr.children.size, { i => TypedArg(expr.children[i], element) })
                EmitValue(ExprKind.VARRAY, data.ty, args)
            case expr: SubscriptExpr => TranslateSubscript(expr, data.ty)
            case expr: IfExpr => TranslateIf(expr, data)
            case expr: MatchExpr => TranslateMatch(expr, data)
            case expr: TryExpr => TranslateTry(expr, data)
            case expr: MemberAccess => TranslateMember(expr, data)
            case expr: SpawnExpr => TranslateSpawn(expr, data.ty)
            case expr: ExclaveExpr => TranslateExclave(expr)
            case expr: ThrowExpr =>
                let value = Arg(expr.expr.getOrThrow())
                let loc = Location(expr)
                let term = Raise(value, loc)
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case expr: WhileExpr => TranslateWhile(expr)
            case expr: ForInExpr =>
                if (let ForInKind.FORIN_RANGE <- expr.forInKind) { TranslateRange(expr) }
                else { TranslateClosedRange(expr, data) }
            case expr: DoWhileExpr => TranslateDoWhile(expr)
            case expr: JumpExpr =>
                if (translatingFinally) { throw ArenaUnsupportedBody() }
                let loop = expr.refLoop ?? throw ArenaUnsupportedBody()
                let (condition, exit) = loops.get(loop.objectId) ?? throw ArenaUnsupportedBody()
                let loc = Location(expr)
                let term = Goto(if (expr.isBreak) { exit } else { condition }, loc: loc)
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case expr: ReturnExpr =>
                if (translatingFinally || ConstructorReturnsReceiver(shell)) { throw ArenaUnsupportedBody() }
                let value = Arg(expr.expr ?? throw ArenaUnsupportedBody())
                let loc = Location(expr)
                let generated = expr.TestAttr(AstAttr.COMPILER_ADD)
                Store(value, returnSlot, loc: if (generated) { 0 } else { loc })
                let term = body.AppendExpr(current, ExprKind.EXIT, [], loc: loc)
                if (generated) { MarkSkipWarning(term) }
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case decl: VarDecl => TranslateVar(decl, data)
            case decl: VarWithPatternDecl =>
                let value = if (let Some(expr) <- decl.initializer) { Arg(expr) } else { ARENA_INVALID_ID }
                if (value != ARENA_INVALID_ID) {
                    let previous = body.ValueAnnotations(value)
                    let entries = ArrayList<ArenaAnnotationSlot>()
                    for (i in 0..previous.len) {
                        let annotation = body.ReadAnnotation(previous, i)
                        if (annotation.kind != CHIRFB_ANNOTATION_SKIP_CHECK) { entries.add(annotation) }
                    }
                    entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK,
                        UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING))))
                    body.SetValueAnnotations(value, entries.toArray())
                }
                TranslateBindingPattern(decl.irrefutablePattern.getOrThrow(), value)
                ARENA_INVALID_ID
            case expr: AssignExpr =>
                if (expr.isCompound) { return TranslateCompound(expr) }
                let value = Arg(expr.rightExpr.getOrThrow())
                let left = expr.leftValue.getOrThrow()
                let loc = Location(expr)
                if (NodeInfo(left).constant != ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
                if (let Some(member) <- (left as MemberAccess)) {
                    let field = NodeInfo(member)
                    let base = MemberBase(member, field)
                    if (RefBase(body.ReadValue(base).typeId) == ARENA_INVALID_ID ||
                        body.ReadValue(value).typeId != field.ty) { throw ArenaUnsupportedBody() }
                    EmitValue(ExprKind.STORE_ELEMENT_BY_NAME, unit, [value, base],
                        payload: [body.StoreIds([field.name]).Pack()], loc: loc)
                } else {
                    Store(value, Address((left as RefExpr).getOrThrow()), loc: loc)
                }
                ARENA_INVALID_ID
            case _ => throw ArenaUnsupportedBody()
        }
    }

    private func TranslateCompound(expr: AssignExpr): ValId {
        let left = (expr.leftValue.getOrThrow() as RefExpr).getOrThrow()
        let addr = Address(left)
        let ty = RefBase(body.ReadValue(addr).typeId)
        let kind = CompoundKind(expr.op)
        if (ty == ARENA_INVALID_ID || !IsInteger(ty)) { throw ArenaUnsupportedBody() }
        let lhs = Load(addr, 0)
        let rhs = TypedArg(expr.rightExpr.getOrThrow(), ty)
        let overflow = expr.overflowStrategy
        let result = EmitMayThrow(kind, ExceptionalBinary(kind, ty, overflow), ty, [lhs, rhs],
            [UInt64(OverflowStrategyIndex(overflow))], Location(expr))
        Store(result, addr)
        return ARENA_INVALID_ID
    }

    private static func CompoundKind(op: TokenKind): ExprKind {
        if (op == TokenKind.ADD_ASSIGN) { return ExprKind.ADD }
        if (op == TokenKind.SUB_ASSIGN) { return ExprKind.SUB }
        return ExprKind.INVALID
    }

    private func MemberBase(expr: MemberAccess, data: ArenaASTNodeInfo): ValId {
        let base = expr.baseExpr.getOrThrow()
        let lowered = LoweredExpr(base)
        let value = if (let Some(reference) <- (lowered as RefExpr)) {
            let address = Address(reference)
            let element = RefBase(body.ReadValue(address).typeId)
            if (element != ARENA_INVALID_ID && RefBase(element) != ARENA_INVALID_ID) {
                Load(address, Location(lowered))
            } else { address }
        } else { Arg(base) }
        let ty = body.ReadValue(value).typeId
        let element = RefBase(ty)
        let kind = ReadType(if (element == ARENA_INVALID_ID) { ty } else { element }).kind
        if (kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
            if (data.memberBaseType == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            return EmitValue(ExprKind.CAST_TO_CONCRETE, data.memberBaseType, [value], loc: Location(expr))
        }
        return value
    }

    private func TranslateMember(expr: MemberAccess, data: ArenaASTNodeInfo): ValId {
        if (data.constant != ARENA_INVALID_ID) {
            return TranslateNullaryEnum(data, Location(expr.target.getOrThrow()), Location(expr))
        }
        let base = MemberBase(expr, data)
        let path = body.StoreIds([data.name]).Pack()
        let loc = Location(expr)
        if (RefBase(body.ReadValue(base).typeId) == ARENA_INVALID_ID) {
            return EmitValue(ExprKind.FIELD_BY_NAME, data.ty, [base], payload: [path], loc: loc)
        }
        let ref = EmitValue(ExprKind.GET_ELEMENT_BY_NAME, data.refTy, [base], payload: [path], loc: loc)
        let target = (expr.target.getOrThrow() as VarDecl).getOrThrow()
        let bit = 1u64 << UInt64(AttributeIndex(Attribute.READONLY))
        if (!target.isVar || (body.ReadValue(base).attrBits & bit) != 0) {
            body.SetValueMetadata(ref, data.refTy, bit, 0)
        }
        return EmitValue(ExprKind.LOAD, data.ty, [ref], loc: loc)
    }

    private func TranslateNullaryEnum(data: ArenaASTNodeInfo, selectorLoc: UInt64, loc: UInt64): ValId {
        let selector = Constant(data.resultType, data.constant, loc: selectorLoc)
        if (data.enumTuple) { return EmitValue(ExprKind.TUPLE, data.ty, [selector], loc: loc) }
        let result = EmitValue(ExprKind.CLASS_STATIC_CAST, data.ty, [selector], loc: selectorLoc)
        body.SetExprAnnotations(body.ReadValue(result).defExpr,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_CAST, 1)])
        return result
    }

    private func TranslateSpawn(expr: SpawnExpr, ty: ChirTypeId): ValId {
        let future = Arg(expr.futureObj.getOrThrow().initializer.getOrThrow())
        let operand = if ((let Some(arg) <- expr.arg) && (let Some(desugar) <- arg.desugarExpr)) {
            let data = Translate(desugar)
            if (data == ARENA_INVALID_ID) { [future] } else { [future, data] }
        } else { [future] }
        let absent = UInt64(ARENA_INVALID_ID)
        EmitMayThrow(ExprKind.SPAWN, ExprKind.TRY_SPAWN, ty, operand, [absent, absent], 0)
        return future
    }

    private func TranslateVar(decl: VarDecl, data: ArenaASTNodeInfo): ValId {
        let slot = LocalSlot(decl, data, decl.isVar || decl.initializer.isNone())
        let value = if (let Some(expr) <- decl.initializer) { Arg(expr) } else { ARENA_INVALID_ID }
        return BindLocal(decl, data, slot, value)
    }

    private func LocalSlot(decl: VarDecl, data: ArenaASTNodeInfo, allocate: Bool): ValId {
        if (!allocate) { return ARENA_INVALID_ID }
        let loc = Location(decl)
        let implicit = decl.TestAttr(AstAttr.IMPLICIT_ADD)
        let slot = Allocate(data.ty, data.refTy, loc)
        let attrs = BuildVarDeclAttr(decl)
        body.SetValueMetadata(slot, data.refTy, attrs.GetRawAttrs(), 0,
            sourceName: if (implicit) { ARENA_INVALID_ID } else { data.name })
        if (!implicit) {
            let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [slot], payload: [UInt64(data.name)], loc: loc)
            Warning(debug, GetDeclLoc(context, decl))
        }
        return slot
    }

    private func BindLocal(decl: VarDecl, data: ArenaASTNodeInfo, slot: ValId, initValue: ValId): ValId {
        if (initValue == ARENA_INVALID_ID) {
            symbols[decl.objectId] = slot
            return slot
        }
        let loc = Location(decl)
        if (body.ReadValue(initValue).typeId != data.ty) { throw ArenaUnsupportedBody() }
        if (slot != ARENA_INVALID_ID) { Store(initValue, slot, loc: loc) }
        else if (!decl.TestAttr(AstAttr.IMPLICIT_ADD)) {
            let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [initValue], payload: [UInt64(data.name)], loc: loc)
            let warning = GetDeclLoc(context, decl)
            Warning(debug, warning)
            var attrs = AttributeInfo()
            attrs.Enable(Attribute.READONLY)
            body.SetValueMetadata(debug, unit, attrs.GetRawAttrs(), 0, loc: Encode(warning))
        }
        let value = if (slot == ARENA_INVALID_ID) { initValue } else { slot }
        symbols[decl.objectId] = value
        return value
    }

    private func TranslateBindingPattern(pattern: Pattern, value: ValId): Unit {
        let data = NodeInfo(pattern)
        if (value != ARENA_INVALID_ID && body.ReadValue(value).typeId != data.ty) {
            throw ArenaUnsupportedBody()
        }
        match (pattern) {
            case tuple: TuplePattern =>
                for (i in 0..tuple.patterns.size) {
                    let child = tuple.patterns[i]
                    let field = if (value == ARENA_INVALID_ID) { value } else {
                        EmitValue(ExprKind.FIELD, NodeInfo(child).ty, [value], payload: [UInt64(i)])
                    }
                    TranslateBindingPattern(child, field)
                }
            case binding: VarPattern =>
                let decl = binding.varDecl.getOrThrow()
                if (let Some(global) <- data.symbol) {
                    Store(value, External(global), loc: Location(decl))
                } else {
                    let info = NodeInfo(decl)
                    let slot = LocalSlot(decl, info, decl.isVar || value == ARENA_INVALID_ID)
                    BindLocal(decl, info, slot, value)
                }
            case _ => ()
        }
    }

    private func TranslateLambda(expr: LambdaExpr, data: ArenaASTNodeInfo): ValId {
        let name = if (activeSubst.isNone() && !expr.mangledName.isEmpty()) { expr.mangledName }
            else { shell.GetIdentifierWithoutPrefix() + "$lambda$" + lambdaCounter.toString() }
        lambdaCounter++
        let absent = UInt64(ARENA_INVALID_ID)
        let flags = if (shell.TestAttr(Attribute.CONST)) { 3u64 } else { 1u64 }
        let value = EmitValue(ExprKind.LAMBDA, data.ty, [],
            payload: [UInt64(data.ty), absent, UInt64(ValueName("$lambda")),
                flags, ArenaSpan().Pack(), absent, absent], loc: Location(expr))
        let owner = body.ReadValue(value).defExpr
        lambdaNames.add((owner, if (data.lambdaCFunc) { name + CFFI_FUNC_SUFFIX } else { name }))
        let savedGroup = group
        let savedBlock = current
        let savedReturn = returnSlot
        let savedLambdaCounter = lambdaCounter
        let savedLanding = landing
        let savedFinally = translatingFinally
        landing = ARENA_INVALID_ID
        translatingFinally = false
        let savedScope = scope.toArray()
        scope.clear()
        scope.add(0)
        lambdaCounter = 0
        group = body.CreateGroup()
        body.SetOwnedGroups(owner, [group])
        if (expr.TestAttr(AstAttr.MOCK_SUPPORTED)) {
            body.SetValueMetadata(body.ReadGroup(group).value, ARENA_INVALID_ID, ArenaAttr(Attribute.NO_INLINE), 0)
        }
        current = NewBlock()
        body.SetGroupEntry(group, current)
        let fn = expr.funcBody.getOrThrow()
        let astParams = fn.paramLists[0].params
        let params = Array<ValId>(astParams.size, { i =>
            let param = astParams[i]
            let info = NodeInfo(param)
            let id = body.CreateValue(ARENA_PARAMETER, info.ty, meta: UInt32(i))
            let loc = Encode(TranslateLocationWithoutScope(context, param.begin, param.end))
            let readonly = 1u64 << UInt64(AttributeIndex(Attribute.READONLY))
            body.SetValueMetadata(id, info.ty, readonly, 0, sourceName: info.name, loc: loc)
            localNames.add(id)
            symbols[param.objectId] = id
            let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [id], payload: [UInt64(info.name)], loc: loc)
            Warning(debug, GetDeclLoc(context, param))
            id
        })
        returnSlot = EmitValue(ExprKind.ALLOCATE, data.refTy, [], payload: [UInt64(data.resultType)], meta: 1)
        body.SetGroupParameters(group, params, returnValue: returnSlot)
        let entry = NewBlock()
        Goto(entry)
        current = entry
        let result = TranslateBlock(fn.body.getOrThrow())
        if (result != ARENA_INVALID_ID && data.resultType != unit &&
            ReadType(data.resultType).kind != UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
            Store(result, returnSlot)
        }
        body.AppendExpr(current, ExprKind.EXIT, [])
        group = savedGroup
        current = savedBlock
        returnSlot = savedReturn
        lambdaCounter = savedLambdaCounter
        landing = savedLanding
        translatingFinally = savedFinally
        scope.clear()
        scope.add(all: savedScope)
        return value
    }

    private func TranslateCall(expr: CallExpr, data: ArenaASTNodeInfo): ValId {
        let loc = Location(expr)
        let arguments = callArguments[expr.objectId]
        if (data.constant != ARENA_INVALID_ID) {
            let selector = Constant(data.resultType, data.constant, loc: loc)
            let expected = instantiations[expr.objectId]
            let values = Array<ValId>(arguments.size, { i => TypedArg(arguments[i], expected[i]) })
            return EmitValue(ExprKind.TUPLE, data.ty, [selector].concat(values), loc: loc)
        }
        let fn = (data.symbol.getOrThrow() as Function).getOrThrow()
        let callee = External(fn)
        let sig = body.ReadValue(callee).typeId
        let sigRow = ReadType(sig)
        let formals = types.ReadFunction(types.PreparedFunction(fn)).genericParams
        let substitution = instantiations.get(expr.objectId) ?? Array<ChirTypeId>()
        let construction = data.refTy != ARENA_INVALID_ID
        let method = data.memberBaseType != ARENA_INVALID_ID
        let receiverCount: UInt32 = if (construction || method) { 1 } else { 0 }
        if (sigRow.argLen != UInt32(arguments.size) + receiverCount + 1 ||
            formals.len > UInt32(substitution.size)) { throw ArenaUnsupportedBody() }
        let resultTy = SubstituteCallType(TypeArgument(sig, sigRow.argLen - 1), formals, substitution)
        if ((!construction && resultTy != data.ty) ||
            ReadType(resultTy).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
            throw ArenaUnsupportedBody()
        }
        let receiver = if (method) {
            let member = (expr.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
            TypedArg(member.baseExpr.getOrThrow(), data.memberBaseType)
        } else { ARENA_INVALID_ID }
        let args = Array<ValId>(arguments.size, { i =>
            let value = Arg(arguments[i])
            let expected = SubstituteCallType(TypeArgument(sig, UInt32(i) + receiverCount), formals, substitution)
            if (body.ReadValue(value).typeId != expected) {
                throw ArenaUnsupportedBody()
            }
            value
        })
        let inst = body.StoreIds(substitution)
        if (construction) {
            let returnsReceiver = ConstructorReturnsReceiver(fn)
            if (resultTy != (if (returnsReceiver) { data.refTy } else { unit }) ||
                (data.ty != data.refTy && data.ty != data.resultType)) { throw ArenaUnsupportedBody() }
            let allocated = EmitMayThrow(ExprKind.ALLOCATE, ExprKind.TRY_ALLOCATE, data.refTy, [],
                [UInt64(data.resultType)], loc)
            Warning(allocated, Location(expr.begin, expr.end))
            let result = EmitMayThrow(ExprKind.APPLY, ExprKind.TRY_APPLY, resultTy, [callee, allocated].concat(args),
                [inst.Pack(), UInt64(data.refTy), 0], loc)
            if (returnsReceiver) { return result }
            return if (data.ty == data.resultType) { Load(allocated, loc) } else { allocated }
        }
        let prefix = if (method) { [callee, receiver] } else { [callee] }
        return EmitMayThrow(ExprKind.APPLY, ExprKind.TRY_APPLY, data.ty, prefix.concat(args),
            [inst.Pack(), UInt64(data.memberBaseType), 0], loc)
    }

    private func SubstituteCallType(ty: ChirTypeId, formals: ArenaSpan, substitution: Array<ChirTypeId>): ChirTypeId {
        for (i in 0..formals.len) {
            if (types.DeclarationIdAt(formals, i) == ty) { return substitution[Int64(i)] }
        }
        return ty
    }

    private func TypedArg(expr: Expr, expected: ChirTypeId): ValId {
        let value = if (expected == unit) {
            let _ = Translate(expr)
            Constant(unit, unitConst)
        } else { Arg(expr) }
        if (body.ReadValue(value).typeId != expected) { throw ArenaUnsupportedBody() }
        return value
    }

    private func TranslateTuple(expr: TupleLit, ty: ChirTypeId): ValId {
        let args = Array<ValId>(expr.children.size, { i =>
            TypedArg(expr.children[i], TypeArgument(ty, UInt32(i)))
        })
        return EmitValue(ExprKind.TUPLE, ty, args, loc: Location(expr))
    }

    private func TranslateSubscript(expr: SubscriptExpr, ty: ChirTypeId): ValId {
        let tuple = expr.isTupleAccess
        var base: Expr = expr
        let indices = ArrayList<Expr>()
        while (let Some(subscript) <- (base as SubscriptExpr)) {
            if (subscript.isTupleAccess != tuple) { break }
            if (subscript.indexExprs.size != 1) { throw ArenaUnsupportedBody() }
            indices.add(subscript.indexExprs[0])
            base = subscript.baseExpr.getOrThrow()
        }
        let value = Arg(base)
        if (tuple) {
            let path = Array<UInt64>(indices.size, { i =>
                indices[indices.size - i - 1].GetConstNumValue().map({ n => n.asInt.Uint64() }) ?? 0u64
            })
            let out = EmitValue(ExprKind.FIELD, ty, [value], payload: path, loc: Location(expr))
            if (expr.TestAttr(AstAttr.IMPLICIT_ADD)) { MarkSkipWarning(body.ReadValue(out).defExpr) }
            return out
        }
        let args = Array<ValId>(indices.size + 1, { i => if (i == 0) { value } else { Arg(indices[indices.size - i]) } })
        return EmitMayThrow(ExprKind.INTRINSIC, ExprKind.TRY_INTRINSIC, ty, args,
            [ArenaSpan().Pack(), UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.VARRAY_GET))], Location(expr))
    }

    private func TranslateBinary(expr: BinaryExpr, ty: ChirTypeId): ValId {
        let lhs = Arg(expr.leftExpr.getOrThrow())
        let right = expr.rightExpr.getOrThrow()
        let loc = Location(expr)
        let kind = BinaryKind(expr.op)
        if (kind == ExprKind.AND || kind == ExprKind.OR) {
            return ShortCircuit(lhs, right, kind == ExprKind.AND, loc, expr.TestAttr(AstAttr.COMPILER_ADD))
        }
        let rhs = Arg(right)
        let result = EmitMayThrow(kind, ExceptionalBinary(kind, ty, expr.overflowStrategy), ty, [lhs, rhs],
            [UInt64(OverflowStrategyIndex(expr.overflowStrategy))], loc)
        SetOperatorWarning(result, expr.operatorPos, expr.begin, expr.op)
        return result
    }

    private func TranslateUnary(expr: UnaryExpr, ty: ChirTypeId): ValId {
        let kind = if (expr.op == TokenKind.SUB) { ExprKind.NEG }
            else if (ty == bool) { ExprKind.NOT } else { ExprKind.BITNOT }
        let operand = Arg(expr.expr.getOrThrow())
        let exceptional = if (kind == ExprKind.NEG && IsInteger(ty) && expr.overflowStrategy == OverflowStrategy.THROWING) {
            ExprKind.TRY_NEG
        } else { ExprKind.INVALID }
        let result = EmitMayThrow(kind, exceptional, ty, [operand],
            [UInt64(OverflowStrategyIndex(expr.overflowStrategy))], Location(expr))
        SetOperatorWarning(result, expr.operatorPos, expr.begin, expr.op)
        return result
    }

    private func IsInteger(ty: ChirTypeId): Bool {
        let kind = Int64(ReadType(ty).kind)
        return kind >= TypeKindIndex(TypeKind.TYPE_INT8) && kind <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
    }

    private func ExceptionalBinary(kind: ExprKind, ty: ChirTypeId, overflow: OverflowStrategy): ExprKind {
        if (landing == ARENA_INVALID_ID) { return ExprKind.INVALID }
        if (kind == ExprKind.LSHIFT) { return ExprKind.TRY_LSHIFT }
        if (kind == ExprKind.RSHIFT) { return ExprKind.TRY_RSHIFT }
        if (!IsInteger(ty)) { return ExprKind.INVALID }
        if (kind == ExprKind.DIV) { return ExprKind.TRY_DIV }
        if (kind == ExprKind.MOD) { return ExprKind.TRY_MOD }
        if (overflow != OverflowStrategy.THROWING) { return ExprKind.INVALID }
        return match (kind) {
            case ExprKind.ADD => ExprKind.TRY_ADD
            case ExprKind.SUB => ExprKind.TRY_SUB
            case ExprKind.MUL => ExprKind.TRY_MUL
            case ExprKind.EXP => ExprKind.TRY_EXP
            case _ => ExprKind.INVALID
        }
    }

    private func EmitMayThrow(kind: ExprKind, exceptional: ExprKind, ty: ChirTypeId, args: Array<ValId>,
        payload: Array<UInt64>, loc: UInt64): ValId {
        if (landing == ARENA_INVALID_ID || exceptional == ExprKind.INVALID) {
            return EmitValue(kind, ty, args, payload: payload, loc: loc)
        }
        let next = NewBlock()
        let operands = args.concat([body.ReadBlock(next).value, body.ReadBlock(landing).value])
        let result = EmitValue(exceptional, ty, operands, payload: payload, loc: loc)
        current = next
        return result
    }

    private func Raise(value: ValId, loc: UInt64): ExprId {
        let arguments = if (landing == ARENA_INVALID_ID) { [value] } else { [value, body.ReadBlock(landing).value] }
        return body.AppendExpr(current, ExprKind.RAISE_EXCEPTION, arguments, loc: loc)
    }

    private func BeginCatch(ty: ChirTypeId): ValId {
        let thrown = EmitValue(ExprKind.GET_EXCEPTION, ty, [])
        return EmitValue(ExprKind.INTRINSIC, ty, [thrown],
            payload: [ArenaSpan().Pack(), UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.BEGIN_CATCH))])
    }

    private func TranslateTry(expr: TryExpr, data: ArenaASTNodeInfo): ValId {
        if (landing != ARENA_INVALID_ID || translatingFinally) { throw ArenaUnsupportedBody() }
        let plan = exceptions[expr.objectId]
        let result = if (data.ty == unit || ReadType(data.ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
            ARENA_INVALID_ID
        } else { Allocate(data.ty, data.refTy, 0) }
        let normal = NewBlock()
        SetBlockLocation(normal, Location(expr))
        let finallyBlock = expr.finallyBlock
        translatingFinally = finallyBlock.isSome()
        let join = if (translatingFinally) { NewBlock() } else { normal }
        scope.add(0)
        let landingPad = NewBlock()
        body.SetCatchTypes(landingPad, plan.landingTypes)
        landing = landingPad
        let entry = NewBlock()
        let loc = Location(expr)
        Goto(entry, loc: loc)
        current = entry
        let value = TranslateBlock(expr.tryBlock.getOrThrow())
        if (result != ARENA_INVALID_ID) {
            if (value == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            Store(value, result, loc: body.ValueLocation(value))
        } else if (value == ARENA_INVALID_ID) {
            Constant(unit, unitConst)
        }
        Goto(normal, loc: loc, skipWarning: true)
        landing = ARENA_INVALID_ID

        current = landingPad
        if (!plan.catches.isEmpty()) {
            scope[scope.size - 1]++
            let rethrow = if (finallyBlock.isSome()) { NewBlock() } else { ARENA_INVALID_ID }
            landing = rethrow
            let exception = BeginCatch(plan.exceptionType)
            for (i in 0..plan.catches.size) {
                let entry = NewBlock()
                let clause = plan.catches[i]
                for (ty in clause.matches) {
                    let next = NewBlock()
                    let condition = EmitValue(ExprKind.INSTANCEOF, bool, [exception], payload: [UInt64(ty)])
                    Branch(condition, entry, next, SourceExpr.OTHER, 0)
                    current = next
                }
                let fail = current
                current = entry
                if (let Some(v) <- clause.binding) {
                    symbols[v.objectId] = if (plan.exceptionType == clause.bindingType) { exception }
                        else { EmitValue(ExprKind.CLASS_STATIC_CAST, clause.bindingType, [exception]) }
                }
                let block = NewBlock()
                Goto(block)
                current = block
                TranslateArm(expr.catchBlocks[i], result, Location(expr.catchBlocks[i]))
                Goto(normal)
                current = fail
            }
            Raise(exception, 0)
            landing = ARENA_INVALID_ID
            current = rethrow
        }
        if (let Some(cleanup) <- finallyBlock) {
            scope[scope.size - 1]++
            body.SetCatchTypes(current, [])
            let exception = BeginCatch(plan.exceptionType)
            let errorCleanup = NewBlock()
            Goto(errorCleanup)
            current = errorCleanup
            TranslateBlock(cleanup)
            let rethrow = NewBlock()
            Goto(rethrow)
            current = rethrow
            Raise(exception, 0)
            current = normal
            let normalCleanup = NewBlock()
            Goto(normalCleanup)
            current = normalCleanup
            TranslateBlock(cleanup)
            Goto(join)
        }
        translatingFinally = false
        current = join
        scope.remove(at: scope.size - 1)
        if (result == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        return Load(result, Location(expr))
    }

    private func SetOperatorWarning(result: ValId, opPos: AstPosition, fallback: AstPosition, token: TokenKind): Unit {
        let begin = if (opPos.line == 0 && opPos.column == 0) { fallback } else { opPos }
        Warning(result, Location(begin, begin + TokenKindLiteral(token).size))
    }

    private func ShortCircuit(lhs: ValId, rhs: Expr, isAnd: Bool, loc: UInt64, generated: Bool): ValId {
        let dest = Allocate(bool, boolRef, loc)
        let yes = NewBlock()
        let no = NewBlock()
        let end = NewBlock()
        Branch(lhs, yes, no, SourceExpr.BINARY, loc)
        let rhsLoc = Location(rhs)
        current = yes
        if (isAnd) {
            if (!generated) { SetBlockLocation(yes, rhsLoc) }
            Store(Arg(rhs), dest, loc: rhsLoc)
        } else {
            Store(Constant(bool, boolConst[1], loc: loc), dest, loc: loc)
        }
        Goto(end, loc: loc)
        current = no
        if (isAnd) {
            Store(Constant(bool, boolConst[0], loc: loc), dest, loc: loc)
        } else {
            if (!generated) { SetBlockLocation(no, rhsLoc) }
            Store(Arg(rhs), dest, loc: rhsLoc)
        }
        Goto(end, loc: if (isAnd) { loc } else { rhsLoc })
        current = end
        return Load(dest, loc)
    }

    private func TranslateIf(expr: IfExpr, data: ArenaASTNodeInfo): ValId {
        let loc = Location(expr)
        let slot = if (data.ty == unit) { ARENA_INVALID_ID } else { Allocate(data.ty, data.refTy, loc) }
        let test = Arg(expr.condExpr.getOrThrow())
        let branch = current
        let merge = NewBlock()
        let yes = NewBlock()
        let yesBody = expr.thenBody.getOrThrow()
        current = yes
        TranslateArm(yesBody, slot, loc)
        SetBlockLocation(yes, Location(yesBody))
        Goto(merge, skipWarning: true)
        var no = merge
        if (let Some(other) <- expr.elseBody) {
            no = NewBlock()
            current = no
            TranslateArm(other, slot, loc)
            SetBlockLocation(no, Location(other))
            Goto(merge, skipWarning: true)
        }
        current = branch
        Branch(test, yes, no, SourceExpr.IF_EXPR, loc)
        current = merge
        if (slot == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        return Load(slot, loc)
    }

    private func TranslateArm(expr: Expr, dest: ValId, loc: UInt64): Unit {
        let result = if (let Some(block) <- (expr as AstBlock)) { TranslateBlock(block) } else { Translate(expr) }
        if (dest != ARENA_INVALID_ID) {
            if (result == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            Store(result, dest, loc: loc)
        }
    }

    private func TranslateExclave(expr: ExclaveExpr): ValId {
        let builder = emitter.getOrThrow()
        let parentGroup = group
        let continuation = NewBlock()
        let subgroup = builder.CreateBlockGroup()
        let ex = builder.CreateExclave(subgroup, current)
        let loc = Location(expr)
        body.SetExprLocation(ex, loc)
        group = subgroup
        current = NewBlock()
        body.SetGroupEntry(group, current)
        let entry = NewBlock()
        Goto(entry)
        current = entry
        let value = TranslateBlock(expr.body.getOrThrow())
        if (value != ARENA_INVALID_ID) { Store(value, returnSlot, loc: loc) }
        let exit = builder.CreateExit(None, current)
        body.SetExprLocation(exit, loc)
        MarkSkipWarning(exit)
        group = parentGroup
        current = continuation
        unreachable.add((continuation, ex))
        return ARENA_INVALID_ID
    }

    private func TranslateMatch(expr: MatchExpr, data: ArenaASTNodeInfo): ValId {
        let slot = if (data.ty == unit) { ARENA_INVALID_ID } else { Allocate(data.ty, data.refTy, 0) }
        let end = NewBlock()
        var reachable = true
        scope.add(-1)
        for (arm in expr.matchCaseOthers) {
            scope[scope.size - 1] = scope[scope.size - 1] + 1
            let test = current
            let armBlock = NewBlock()
            current = armBlock
            let astBody = arm.exprOrDecls.getOrThrow()
            let loc = if (!astBody.rightCurlPos.IsZero()) { Location(astBody) }
                else if (astBody.body.isEmpty()) { Encode(Location(astBody.end, astBody.end)) }
                else { Location(astBody.body[astBody.body.size - 1]) }
            let unreachableBefore = unreachable.size
            TranslateArm(astBody, slot, loc)
            if (unreachable.size != unreachableBefore) { throw ArenaUnsupportedBody() }
            Goto(end)
            if (!reachable) { continue }
            current = test
            let cond = arm.matchExpr.getOrThrow()
            if (cond.astKind == ASTKind.WILDCARD_EXPR) {
                Goto(armBlock)
                reachable = false
            } else {
                let next = NewBlock()
                Branch(Arg(cond), armBlock, next, SourceExpr.OTHER, 0)
                current = next
            }
        }
        scope.remove(at: scope.size - 1)
        current = end
        if (slot == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        return Load(slot, 0)
    }

    private func PrepareClosedRange(expr: ForInExpr): Option<(Expr, Expr, Int64)> {
        let range = (expr.inExpression.getOrThrow() as RangeExpr) ?? return None
        match (expr.forInKind) {
            case ForInKind.FORIN_INVALID => ()
            case _ => return None
        }
        if (!range.isClosed || expr.body.isNone()) {
            return None
        }
        var start = range.startExpr ?? return None
        var stop = range.stopExpr ?? return None
        var step = range.stepExpr
        if (let Some(desugared) <- range.desugarExpr) {
            let call = (desugared as CallExpr) ?? return None
            let ctor = call.resolvedFunction ?? return None
            let decl = range.decl ?? return None
            let callee = ((call.baseFunc ?? return None) as RefExpr) ?? return None
            if (call.callKind != CallKind.CALL_OBJECT_CREATION || ResolveRefTarget(callee) != Some(ctor) ||
                !IsInstanceConstructor(ctor) || ctor.outerDecl != Some(decl) ||
                !(ResolveTy(range).map({ ty => ty.IsRange() }) ?? false) || call.args.size != 6) {
                return None
            }
            for (i in 3..6) {
                let flagExpr = call.args[i].expr ?? return None
                let flag = (flagExpr as LitConstExpr) ?? return None
                if (flag.kind != LitConstKind.BOOL || !(flag.GetConstNumValue().map({ n => n.asBoolean }) ?? false)) { return None }
            }
            start = call.args[0].expr ?? return None
            stop = call.args[1].expr ?? return None
            step = Some(call.args[2].expr ?? return None)
        }
        if (let Some(expr) <- step) {
            let lit = (expr as LitConstExpr) ?? return None
            if (lit.kind != LitConstKind.INTEGER) { return None }
            let n = lit.GetConstNumValue().map({ value => value.asInt.`Int64`() }) ?? 0
            if (n != 1 && n != -1) { return None }
            return Some((start, stop, n))
        }
        return Some((start, stop, 1))
    }

    private func RangeBindingOpt(pattern: Pattern): Option<Option<VarDecl>> {
        return match (pattern) {
            case varPattern: VarPattern => Some(Some(varPattern.varDecl.getOrThrow()))
            case varOrEnum: VarOrEnumPattern => RangeBindingOpt(varOrEnum.pattern.getOrThrow())
            case _: WildcardPattern => Some(None)
            case _ => None
        }
    }

    private func RangeBinding(pattern: Pattern): Option<VarDecl> {
        return RangeBindingOpt(pattern) ?? throw ArenaUnsupportedBody()
    }

    private func TranslateClosedRange(expr: ForInExpr, data: ArenaASTNodeInfo): ValId {
        let (startExpr, stopExpr, direction) = closedRanges[expr.objectId]
        let start = Arg(startExpr)
        let stop = Arg(stopExpr)
        let ty = data.resultType
        if (body.ReadValue(start).typeId != ty || body.ReadValue(stop).typeId != ty) {
            throw ArenaUnsupportedBody()
        }
        let loc = Location(expr)
        let state = Allocate(ty, data.refTy, 0)
        body.SetExprAnnotations(body.ReadValue(state).defExpr,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)])
        Store(start, state)
        let overflow = [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))]
        let first = EmitValue(if (direction == 1) { ExprKind.LE } else { ExprKind.GE }, bool,
            [start, stop], payload: overflow)
        let loop = NewBlock()
        let check = NewBlock()
        let step = NewBlock()
        let done = NewBlock()
        Branch(first, loop, done, SourceExpr.FOR_IN_EXPR, loc)
        current = loop
        let iter = Load(state, 0)
        if ((let Some(pattern) <- expr.pattern) && (let Some(decl) <- RangeBinding(pattern))) {
            symbols[decl.objectId] = iter
        }
        loops[expr.objectId] = (check, done)
        if (let Some(guard) <- expr.patternGuard) {
            let enter = NewBlock()
            Branch(Arg(guard), enter, check, SourceExpr.FOR_IN_EXPR, Location(guard))
            current = enter
        }
        TranslateBlock(expr.body.getOrThrow())
        Goto(check, skipWarning: true)
        current = check
        let test = EmitValue(ExprKind.NOTEQUAL, bool, [iter, stop], payload: overflow)
        Branch(test, step, done, SourceExpr.FOR_IN_EXPR, loc)
        current = step
        let one = Constant(ty, data.constant)
        let next = EmitValue(if (direction == 1) { ExprKind.ADD } else { ExprKind.SUB }, ty,
            [iter, one], payload: overflow)
        Store(next, state)
        Goto(loop, skipWarning: true)
        loops.remove(expr.objectId)
        current = done
        return ARENA_INVALID_ID
    }

    private func TranslateRange(expr: ForInExpr): ValId {
        let range = (expr.inExpression.getOrThrow() as AstBlock).getOrThrow()
        for (i in 0..2) {
            let value = Translate(range.body[i])
            MarkForInValue(value)
        }
        let test = NewBlock()
        let loop = NewBlock()
        let update = NewBlock()
        let done = NewBlock()
        Goto(test)
        current = test
        let condition = Arg((range.body[3] as Expr).getOrThrow())
        MarkForInValue(condition)
        Branch(condition, loop, done, SourceExpr.FOR_IN_EXPR, Location(expr))

        current = loop
        loops[expr.objectId] = (update, done)
        if ((let Some(pattern) <- expr.pattern) && (let Some(binding) <- RangeBinding(pattern))) {
            Translate(binding)
        }
        if (let Some(guard) <- expr.patternGuard) {
            let enter = NewBlock()
            Branch(Arg(guard), enter, update, SourceExpr.FOR_IN_EXPR, Location(guard))
            current = enter
        }
        TranslateBlock(expr.body.getOrThrow())
        Goto(update, skipWarning: true)
        current = update
        Translate(range.body[2], rangeLatch: true)
        Goto(test, skipWarning: true)
        loops.remove(expr.objectId)
        current = done
        return ARENA_INVALID_ID
    }

    private func MarkForInValue(value: ValId): Unit {
        let expr = body.ReadValue(value).defExpr
        if (expr == ARENA_INVALID_ID) { return }
        let previous = body.ExprAnnotations(expr)
        let entries = ArrayList<ArenaAnnotationSlot>()
        for (i in 0..previous.len) { entries.add(body.ReadAnnotation(previous, i)) }
        entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1))
        body.SetExprAnnotations(expr, entries.toArray())
    }

    private func TranslateWhile(expr: WhileExpr): ValId {
        let condition = NewBlock()
        Goto(condition)
        current = condition
        scope.add(0)
        let end = NewBlock()
        SetBlockLocation(end, Location(expr))
        let test = Arg(expr.condExpr.getOrThrow())
        let branch = current
        let loop = NewBlock()
        let loopBody = expr.body.getOrThrow()
        loops[expr.objectId] = (condition, end)
        current = loop
        scope.add(0)
        TranslateBlock(loopBody)
        SetBlockLocation(loop, Location(loopBody))
        scope.remove(at: scope.size - 1)
        Goto(condition, loc: Location(expr.condExpr.getOrThrow()), skipWarning: true)
        loops.remove(expr.objectId)
        current = branch
        Branch(test, loop, end, SourceExpr.WHILE_EXPR, Location(expr))
        current = end
        scope.remove(at: scope.size - 1)
        return ARENA_INVALID_ID
    }

    private func TranslateDoWhile(expr: DoWhileExpr): ValId {
        let condition = NewBlock()
        let end = NewBlock()
        SetBlockLocation(end, Location(expr))
        let loop = NewBlock()
        Goto(loop)
        loops[expr.objectId] = (condition, end)
        current = loop
        scope.add(0)
        TranslateBlock(expr.body.getOrThrow())
        let loc = Location(expr.condExpr.getOrThrow())
        Goto(condition, loc: loc, skipWarning: true)
        current = condition
        let test = Arg(expr.condExpr.getOrThrow())
        MarkSkipWarning(Branch(test, loop, end, SourceExpr.OTHER, loc))
        scope.remove(at: scope.size - 1)
        loops.remove(expr.objectId)
        current = end
        return ARENA_INVALID_ID
    }

    func PublishMetadata(arena: ChirArenaPackage): Unit {
        let root = shell.GetBody().getOrThrow()
        let groupName = types.strings.Intern(root.GetIdentifier())
        body.SetValueMetadata(body.ReadGroup(group).value, ARENA_INVALID_ID, 0, 0, name: groupName)
        for (i in 1..Int64(body.GroupCount())) {
            let child = body.ReadGroup(UInt32(i)).value
            SetName(child, types.strings.Intern(shell.GenerateBlockGroupId().toString()))
        }
        for ((expr, name) in lambdaNames) {
            let payload = body.Payload(expr)
            let values = Array<UInt64>(Int64(payload.len), { i => body.WordAt(payload, UInt32(i)) })
            values[1] = UInt64(types.strings.Intern(name))
            body.SetExprPayload(expr, values)
        }
        for (i in 0..Int64(body.BlockCount())) {
            let id = body.ReadBlock(UInt32(i)).value
            SetName(id, types.strings.Intern("#" + shell.GenerateBlockId().toString()))
        }
        for (id in localNames) {
            SetName(id, types.strings.Intern("%" + shell.GenerateLocalId().toString()))
        }
        for ((block, term) in unreachable) {
            arena.maybeUnreachable[(UInt64(body.FunctionId()) << 32) | UInt64(block)] = term
        }
    }

    private func SetName(id: ValId, name: StrId): Unit {
        let row = body.ReadValue(id)
        body.SetValueMetadata(id, row.typeId, row.attrBits, body.ValueAttributes(id)[1], name: name,
            sourceName: body.ValueNames(id)[1], loc: body.ValueLocation(id))
    }

    private static func BinaryKind(op: TokenKind): ExprKind {
        return match (op) {
            case TokenKind.ADD => ExprKind.ADD
            case TokenKind.SUB => ExprKind.SUB
            case TokenKind.MUL => ExprKind.MUL
            case TokenKind.DIV => ExprKind.DIV
            case TokenKind.MOD => ExprKind.MOD
            case TokenKind.EXP => ExprKind.EXP
            case TokenKind.LSHIFT => ExprKind.LSHIFT
            case TokenKind.RSHIFT => ExprKind.RSHIFT
            case TokenKind.BITAND => ExprKind.BITAND
            case TokenKind.BITOR => ExprKind.BITOR
            case TokenKind.BITXOR => ExprKind.BITXOR
            case TokenKind.LT => ExprKind.LT
            case TokenKind.GT => ExprKind.GT
            case TokenKind.LE => ExprKind.LE
            case TokenKind.GE => ExprKind.GE
            case TokenKind.EQUAL => ExprKind.EQUAL
            case TokenKind.NOTEQ => ExprKind.NOTEQUAL
            case TokenKind.AND => ExprKind.AND
            case TokenKind.OR => ExprKind.OR
            case _ => ExprKind.INVALID
        }
    }
}

private func InternArenaASTConstant(types: ChirTypeArena, ty: ChirTypeId, kind: LiteralKind, bits: UInt64,
    worker!: Option<ArenaBodyTranslationContext> = None): ConstId {
    var row = ConstSlot()
    row.typeId = ty
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    if (let Some(w) <- worker) { return w.pool.InternConstant(row) }
    return types.InternConstant(row)
}

// PrepareNode handles a node in the first arm of its class cascade that the node is
// an instance of; arms are numbered in cascade order. A kind that only one arm's
// classes are ever constructed with is answered from the kind alone, every other
// node takes the cascade itself.
//  0 LitConstExpr  1 BinaryExpr  2 UnaryExpr  3 TypeConvExpr  4 RefExpr  5 VarDecl
//  6 VarWithPatternDecl  7 AssignExpr  8 CallExpr  9 LambdaExpr  10 ArrayLit
//  11 SubscriptExpr  12 MemberAccess  13 SpawnExpr  14 ForInExpr  15 TryExpr
//  16 MatchExpr  17 Expr
func ArenaPrepareArm(node: Node): Int64 {
    match (node.astKind) {
        case ASTKind.LIT_CONST_EXPR => 0
        case ASTKind.BINARY_EXPR => 1
        case ASTKind.UNARY_EXPR => 2
        case ASTKind.TYPE_CONV_EXPR => 3
        case ASTKind.REF_EXPR => 4
        case ASTKind.FUNC_PARAM | ASTKind.FUNC_PARAM_LIST | ASTKind.MACRO_EXPAND_PARAM | ASTKind.PROP_DECL |
            ASTKind.VAR_DECL => 5
        case ASTKind.VAR_WITH_PATTERN_DECL => 6
        case ASTKind.ASSIGN_EXPR => 7
        case ASTKind.CALL_EXPR => 8
        case ASTKind.LAMBDA_EXPR => 9
        case ASTKind.ARRAY_LIT => 10
        case ASTKind.SUBSCRIPT_EXPR => 11
        case ASTKind.MEMBER_ACCESS => 12
        case ASTKind.SPAWN_EXPR => 13
        case ASTKind.FOR_IN_EXPR => 14
        case ASTKind.TRY_EXPR => 15
        case ASTKind.MATCH_EXPR => 16
        case ASTKind.ARRAY_EXPR | ASTKind.AS_EXPR | ASTKind.BLOCK | ASTKind.DO_WHILE_EXPR |
            ASTKind.EXCLAVE_EXPR | ASTKind.EXPR | ASTKind.IF_AVAILABLE_EXPR | ASTKind.IF_EXPR |
            ASTKind.INC_OR_DEC_EXPR | ASTKind.INTERPOLATION_EXPR | ASTKind.INVALID_EXPR | ASTKind.IS_EXPR |
            ASTKind.JUMP_EXPR | ASTKind.LET_PATTERN_DESTRUCTOR | ASTKind.MACRO_EXPAND_EXPR |
            ASTKind.OPTIONAL_CHAIN_EXPR | ASTKind.OPTIONAL_EXPR | ASTKind.PAREN_EXPR | ASTKind.PERFORM_EXPR |
            ASTKind.POINTER_EXPR | ASTKind.PRIMITIVE_TYPE_EXPR | ASTKind.QUOTE_EXPR | ASTKind.RANGE_EXPR |
            ASTKind.RESUME_EXPR | ASTKind.RETURN_EXPR | ASTKind.STR_INTERPOLATION_EXPR |
            ASTKind.SYNCHRONIZED_EXPR | ASTKind.THROW_EXPR | ASTKind.TOKEN_PART | ASTKind.TRAIL_CLOSURE_EXPR |
            ASTKind.TUPLE_LIT | ASTKind.WHILE_EXPR | ASTKind.WILDCARD_EXPR => 17
        case _ => ArenaPrepareArmByType(node)
    }
}

func ArenaPrepareArmByType(node: Node): Int64 {
    match (node) {
        case _: LitConstExpr => 0
        case _: BinaryExpr => 1
        case _: UnaryExpr => 2
        case _: TypeConvExpr => 3
        case _: RefExpr => 4
        case _: VarDecl => 5
        case _: VarWithPatternDecl => 6
        case _: AssignExpr => 7
        case _: CallExpr => 8
        case _: LambdaExpr => 9
        case _: ArrayLit => 10
        case _: SubscriptExpr => 11
        case _: MemberAccess => 12
        case _: SpawnExpr => 13
        case _: ForInExpr => 14
        case _: TryExpr => 15
        case _: MatchExpr => 16
        case _: Expr => 17
        case _ => 18
    }
}

// TypeConvExpr, VarDecl, VarWithPatternDecl, CallExpr, LambdaExpr, SpawnExpr, ForInExpr and TryExpr prepare
// their own children; every other arm leaves them to the generic child walk.
func ArenaPrepareArmWalksChildren(arm: Int64): Bool {
    match (arm) {
        case 3 | 5 | 6 | 8 | 9 | 13 | 14 | 15 => false
        case _ => true
    }
}

// PreFilterNode arm for a node, numbered in the order of its class cascade. As in
// ArenaPrepareArm, a kind owned by one arm is answered from the kind alone and
// every other node takes the cascade itself.
//  0 LitConstExpr  1 BinaryExpr  2 UnaryExpr  3 TypeConvExpr  4 RefExpr  5 VarDecl
//  6 VarWithPatternDecl  7 AssignExpr  8 CallExpr  9 LambdaExpr  10 ArrayLit
//  11 SubscriptExpr  12 MemberAccess  13 SpawnExpr  14 ForInExpr  15 TryExpr
//  16 MatchExpr  17 AstBlock  18 IfExpr  19 WhileExpr  20 DoWhileExpr  21 JumpExpr
//  22 ThrowExpr  23 ParenExpr  24 ReturnExpr  25 TupleLit
func ArenaPreFilterArm(node: Node): Int64 {
    match (node.astKind) {
        case ASTKind.LIT_CONST_EXPR => 0
        case ASTKind.BINARY_EXPR => 1
        case ASTKind.UNARY_EXPR => 2
        case ASTKind.TYPE_CONV_EXPR => 3
        case ASTKind.REF_EXPR => 4
        case ASTKind.FUNC_PARAM | ASTKind.FUNC_PARAM_LIST | ASTKind.MACRO_EXPAND_PARAM | ASTKind.PROP_DECL |
            ASTKind.VAR_DECL => 5
        case ASTKind.VAR_WITH_PATTERN_DECL => 6
        case ASTKind.ASSIGN_EXPR => 7
        case ASTKind.CALL_EXPR => 8
        case ASTKind.LAMBDA_EXPR => 9
        case ASTKind.ARRAY_LIT => 10
        case ASTKind.SUBSCRIPT_EXPR => 11
        case ASTKind.MEMBER_ACCESS => 12
        case ASTKind.SPAWN_EXPR => 13
        case ASTKind.FOR_IN_EXPR => 14
        case ASTKind.TRY_EXPR => 15
        case ASTKind.MATCH_EXPR => 16
        case ASTKind.BLOCK => 17
        case ASTKind.IF_EXPR => 18
        case ASTKind.WHILE_EXPR => 19
        case ASTKind.DO_WHILE_EXPR => 20
        case ASTKind.JUMP_EXPR => 21
        case ASTKind.THROW_EXPR => 22
        case ASTKind.PAREN_EXPR => 23
        case ASTKind.RETURN_EXPR => 24
        case ASTKind.TUPLE_LIT => 25
        case _ => ArenaPreFilterArmByType(node)
    }
}

func ArenaPreFilterArmByType(node: Node): Int64 {
    match (node) {
        case _: LitConstExpr => 0
        case _: BinaryExpr => 1
        case _: UnaryExpr => 2
        case _: TypeConvExpr => 3
        case _: RefExpr => 4
        case _: VarDecl => 5
        case _: VarWithPatternDecl => 6
        case _: AssignExpr => 7
        case _: CallExpr => 8
        case _: LambdaExpr => 9
        case _: ArrayLit => 10
        case _: SubscriptExpr => 11
        case _: MemberAccess => 12
        case _: SpawnExpr => 13
        case _: ForInExpr => 14
        case _: TryExpr => 15
        case _: MatchExpr => 16
        case _: AstBlock => 17
        case _: IfExpr => 18
        case _: WhileExpr => 19
        case _: DoWhileExpr => 20
        case _: JumpExpr => 21
        case _: ThrowExpr => 22
        case _: ParenExpr => 23
        case _: ReturnExpr => 24
        case _: TupleLit => 25
        case _ => 26
    }
}
