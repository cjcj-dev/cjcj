package cjcj::chir

import std.collection.*
import std.sort.sort
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::ast.{
    ASTKind, Attribute as AstAttr, ArrayLit, AssignExpr, BinaryExpr, Block as AstBlock, CallExpr,
    CallKind, Decl, DoWhileExpr, ExceptTypePattern, Expr, ForInExpr, ForInKind, FuncDecl, IfExpr,
    IsInstanceConstructor, JumpExpr, LambdaExpr, LitConstExpr, LitConstKind, MatchCaseOther, MatchExpr,
    MemberAccess, Node, ParenExpr, Pattern, Position as AstPosition, PositionStatus, RangeExpr, RefExpr,
    ReturnExpr, SpawnExpr, SubscriptExpr, ThrowExpr, TokenKind, TokenKindLiteral, TryExpr, TupleLit, UnaryExpr,
    VarDecl, VarOrEnumPattern, VarPattern, WhileExpr, WildcardPattern
}
import cjcj::option.GlobalOptions
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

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

// Workers read prepared package IDs and write only their own arena. Generated
// names are attached by the publisher in source order.
class ArenaTranslator {
    let shell: Function
    let decl: Decl
    private let astBody: Option<AstBlock>
    private let initializer: Option<(VarDecl, GlobalVar)>
    private let context: CHIRContext
    private let types: ChirTypeArena
    private let unit: ChirTypeId
    private let bool: ChirTypeId
    private let boolRef: ChirTypeId
    private let unitConst: ConstId
    private let boolConst: Array<ConstId>
    private let returnTy: ChirTypeId
    private let returnRef: ChirTypeId
    private let symbols = HashMap<Int64, ValId>()
    private let metadata = HashMap<Int64, ArenaASTNodeInfo>()
    private let instantiations = HashMap<Int64, Array<ChirTypeId>>()
    private let callArguments = HashMap<Int64, Array<Expr>>()
    private let exceptions = HashMap<Int64, ArenaTryPlan>()
    private let sourceFiles = HashSet<UInt64>()
    private let external = HashMap<Int64, ValId>()
    private let symbolAnnotations = HashMap<Int64, (Option<DebugLocation>, Option<BasicLinkage>)>()
    private let lambdaNames = ArrayList<(ExprId, String)>()
    private let localNames = ArrayList<ValId>()
    private let unreachable = ArrayList<(BlockId, ExprId)>()
    private let loops = HashMap<Int64, (BlockId, BlockId)>()
    private let scope = ArrayList<Int64>([0])
    private let body: ChirFuncArena
    private var group: GroupId = ARENA_INVALID_ID
    private var current: BlockId = ARENA_INVALID_ID
    private var returnSlot: ValId = ARENA_INVALID_ID
    private var receiver: ValId = ARENA_INVALID_ID
    private var lambdaCounter: UInt64 = 0
    private var landing: BlockId = ARENA_INVALID_ID
    private var translatingFinally: Bool = false

    private init(decl: Decl, astBody: Option<AstBlock>, shell: Function, context: CHIRContext, types: ChirTypeArena,
        initializer!: Option<(VarDecl, GlobalVar)> = None) {
        this.shell = shell
        this.decl = decl
        this.astBody = astBody
        this.initializer = initializer
        this.context = context
        this.types = types
        unit = types.ImportType(context.GetUnitTy())
        bool = types.ImportType(context.GetBoolTy())
        boolRef = types.ImportType(context.GetRefTy(context.GetBoolTy()))
        unitConst = InternArenaASTConstant(types, unit, LiteralKind.UNIT, 0)
        boolConst = [InternArenaASTConstant(types, bool, LiteralKind.BOOL, 0),
            InternArenaASTConstant(types, bool, LiteralKind.BOOL, 1)]
        let result = shell.GetReturnType().getOrThrow()
        returnTy = types.ImportType(result)
        returnRef = types.ImportType(context.GetRefTy(result))
        body = ChirFuncArena(types, functionId: types.ImportFunctionDecl(shell))
    }

    static func Prepare(node: Decl, shell: Function, types: ChirTypeArena, chirType: CHIRType,
        context: CHIRContext, globals: FaithfulAST2CHIRNodeMap, opts: GlobalOptions): Option<ArenaTranslator> {
        if (opts.enableCompileDebug || opts.enableCoverage ||
            shell.TestAttr(Attribute.CONST) || shell.TestAttr(Attribute.SKIP_ANALYSIS) ||
            shell.TestAttr(Attribute.DESERIALIZED) || shell.GetBody().isNone() ||
            !shell.GetBody().getOrThrow().GetBlocksRef().isEmpty()) { return None }
        let decl = (node as FuncDecl) ?? return None
        if (decl.astKind != ASTKind.FUNC_DECL || decl.TestAttr(AstAttr.HAS_INITIAL) || IsInstanceConstructor(decl)) {
            return None
        }
        let signature = decl.funcBody ?? return None
        let astBody = signature.body ?? return None
        if (signature.paramLists.size != 1) { return None }
        let receiverCount = shell.GetNumOfParams() - signature.paramLists[0].params.size
        if (receiverCount < 0 || receiverCount > 1) { return None }
        if (receiverCount == 1) { types.strings.Intern("this") }
        for (param in shell.GetParams()) {
            types.ImportOptionalType(param.GetType())
            types.strings.Intern(param.GetIdentifier())
            types.strings.Intern(param.GetSrcCodeIdentifier())
            types.strings.Intern(GetDebugLocation(param).GetAbsPath())
            if (param.paramDftValFunc.isSome() || param.GetAnnotations().isSome()) { return None }
        }
        let result = shell.GetReturnType() ?? return None
        if (!NativeType(result)) { return None }
        let trans = ArenaTranslator(decl, astBody, shell, context, types)
        let symbolIds = HashSet<Int64>()
        for (param in signature.paramLists[0].params) {
            let ty = param.GetTy() ?? return None
            if (!NativeType(chirType.TranslateType(ty))) { return None }
            symbolIds.add(param.objectId)
        }
        try {
            trans.PrepareNode(astBody, chirType, globals, symbolIds)
            for (param in signature.paramLists[0].params) {
                trans.PrepareLocation(param.begin)
                trans.PrepareLocation(param.identifier.Begin())
                trans.types.strings.Intern(param.identifier.GetRawText())
            }
        } catch (_: ArenaUnsupportedBody) {
            return None
        }
        return Some(trans)
    }

    static func PrepareInitializer(decl: VarDecl, global: GlobalVar, shell: Function, types: ChirTypeArena,
        chirType: CHIRType, context: CHIRContext, globals: FaithfulAST2CHIRNodeMap,
        opts: GlobalOptions): Option<ArenaTranslator> {
        if (opts.enableCompileDebug || opts.enableCoverage || shell.TestAttr(Attribute.CONST) ||
            shell.TestAttr(Attribute.DESERIALIZED) || shell.GetBody().getOrThrow().GetEntryBlock().isSome()) {
            return None
        }
        let work = ArenaTranslator(decl, None, shell, context, types, initializer: Some((decl, global)))
        try {
            work.PrepareLocation(decl.begin)
            work.PrepareSymbol(decl, globals)
            work.PrepareNode(decl.initializer.getOrThrow(), chirType, globals, HashSet<Int64>())
        } catch (_: ArenaUnsupportedBody) { return None }
        return Some(work)
    }

    private static func NativeType(ty: Type): Bool {
        if (let Some(refTy) <- (ty as RefType)) { return NativeType(refTy.GetBaseType()) }
        return ty.IsNumeric() || ty.IsUnit() || ty.IsBoolean() || ty.IsRune() ||
            ty.IsTuple() || ty.IsVArray() || ty.IsStruct() || ty.IsClass() || ty.IsGeneric() || ty.GetTypeKind() == TypeKind.TYPE_NOTHING || ty.IsFunc()
    }

    private func PrepareLocation(pos: AstPosition): Unit {
        if (sourceFiles.add(pos.fileID)) { types.strings.Intern(context.GetSourceFileName(UInt32(pos.fileID))) }
    }

    private func PrepareNode(node: Node, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>): Unit {
        if (node.astKind == ASTKind.WILDCARD_EXPR) { return }
        if (let Some(arm) <- (node as MatchCaseOther)) {
            PrepareNode(arm.matchExpr.getOrThrow(), chirType, globals, locals)
            PrepareNode(arm.exprOrDecls.getOrThrow(), chirType, globals, locals)
            return
        }
        var data = ArenaASTNodeInfo()
        let expr = node as Expr
        if (let Some(e) <- expr) {
            if (e.desugarExpr.isSome() || e.mapExpr.isSome() || e.TestAttr(AstAttr.UNSAFE)) {
                throw ArenaUnsupportedBody()
            }
        }
        if (let Some(_) <- node.GetTy()) {
            let ty = try {
                chirType.TranslateType(node)
            } catch (_: IllegalArgumentException) {
                throw ArenaUnsupportedBody()
            }
            if (!NativeType(ty)) { throw ArenaUnsupportedBody() }
            data.ty = types.ImportType(ty)
            if ((node as VarDecl).isSome() || (node as IfExpr).isSome() || (node as MatchExpr).isSome() || (node as TryExpr).isSome()) {
                data.refTy = types.ImportType(context.GetRefTy(ty))
            }
        }
        PrepareLocation(node.begin)
        match (node) {
            case expr: LitConstExpr =>
                data.constant = PrepareLiteral(expr, data.ty)
            case expr: BinaryExpr =>
                if (expr.TestAttr(AstAttr.SIDE_EFFECT) || BinaryKind(expr.op) == ExprKind.INVALID) {
                    throw ArenaUnsupportedBody()
                }
                PrepareLocation(expr.operatorPos)
            case expr: UnaryExpr =>
                if (expr.op != TokenKind.NOT && expr.op != TokenKind.SUB) { throw ArenaUnsupportedBody() }
                PrepareLocation(expr.operatorPos)
            case reference: RefExpr =>
                if (reference.isSuper || !reference.instTys.isEmpty()) { throw ArenaUnsupportedBody() }
                if (!reference.isThis) {
                    let target = reference.ref.target ?? throw ArenaUnsupportedBody()
                    // CallExpr prepares its callee separately. Method values need legacy receiver and type substitution.
                    if ((let Some(fn) <- (target as FuncDecl)) && (fn.outerDecl.isSome() ||
                        fn.TestAnyAttr(AstAttr.IN_CLASSLIKE, AstAttr.IN_STRUCT, AstAttr.IN_ENUM) ||
                        fn.TestAttr(AstAttr.IN_EXTEND) || (fn.GetGeneric().map({ g => !g.typeParameters.isEmpty() }) ?? false))) {
                        throw ArenaUnsupportedBody()
                    }
                    if (!locals.contains(target.objectId)) {
                        data.symbol = Some(PrepareSymbol(target, globals))
                    }
                }
            case varDecl: VarDecl =>
                if (varDecl.isConst || varDecl.initializer.isNone()) { throw ArenaUnsupportedBody() }
                locals.add(varDecl.objectId)
                PrepareLocation(varDecl.identifier.Begin())
                data.name = types.strings.Intern(varDecl.identifier.Val())
                PrepareNode(varDecl.initializer.getOrThrow(), chirType, globals, locals)
            case assign: AssignExpr =>
                let left = assign.leftValue.getOrThrow()
                if (assign.isCompound || ((left as RefExpr).isNone() && (left as MemberAccess).isNone())) {
                    throw ArenaUnsupportedBody()
                }
            case call: CallExpr =>
                match (call.callKind) {
                    case CallKind.CALL_INVALID | CallKind.CALL_DECLARED_FUNCTION => ()
                    case _ => throw ArenaUnsupportedBody()
                }
                let target = call.resolvedFunction ?? throw ArenaUnsupportedBody()
                let fn = (PrepareSymbol(target, globals) as Function).getOrThrow()
                if (fn.GetParentCustomTypeDef().isSome() || fn.GetNumOfParams() != call.args.size ||
                    !call.defaultArgs.isEmpty()) {
                    throw ArenaUnsupportedBody()
                }
                let base = (call.baseFunc.getOrThrow() as RefExpr) ?? throw ArenaUnsupportedBody()
                if (base.ref.target != Some(target)) { throw ArenaUnsupportedBody() }
                if (!base.instTys.isEmpty()) {
                    instantiations[call.objectId] = Array<ChirTypeId>(base.instTys.size, { i =>
                        types.ImportType(chirType.TranslateType(base.instTys[i]))
                    })
                }
                data.symbol = Some(fn)
                let ordered = call.desugarArgs
                if ((let Some(args) <- ordered) && args.size != call.args.size) { throw ArenaUnsupportedBody() }
                callArguments[call.objectId] = Array<Expr>(call.args.size, { i =>
                    let arg = if (let Some(args) <- ordered) { args[i] ?? throw ArenaUnsupportedBody() }
                        else { call.args[i] }
                    if (arg.withInout || arg.TestAttr(AstAttr.HAS_INITIAL)) { throw ArenaUnsupportedBody() }
                    let argument = arg.expr ?? throw ArenaUnsupportedBody()
                    PrepareNode(argument, chirType, globals, locals)
                    argument
                })
            case lambda: LambdaExpr =>
                let signature = (chirType.TranslateType(lambda) as FuncType).getOrThrow()
                if (signature.IsCFunc() || lambda.TestAttr(AstAttr.MOCK_SUPPORTED)) { throw ArenaUnsupportedBody() }
                let ret = signature.GetReturnType()
                data.resultType = types.ImportType(ret)
                data.refTy = types.ImportType(context.GetRefTy(ret))
                types.strings.Intern("$lambda")
                let fnBody = lambda.funcBody ?? throw ArenaUnsupportedBody()
                if (fnBody.paramLists.size != 1 || fnBody.paramLists[0].params.size != signature.GetNumOfParams()) {
                    throw ArenaUnsupportedBody()
                }
                let params = fnBody.paramLists[0].params
                for (i in 0..params.size) {
                    let param = params[i]
                    var paramInfo = ArenaASTNodeInfo()
                    paramInfo.ty = types.ImportType(signature.GetParamType(i))
                    paramInfo.name = types.strings.Intern(param.identifier.GetRawText())
                    metadata[param.objectId] = paramInfo
                    PrepareLocation(param.begin)
                    PrepareLocation(param.identifier.Begin())
                    locals.add(param.objectId)
                }
                PrepareNode(fnBody.body.getOrThrow(), chirType, globals, locals)
            case _: ArrayLit =>
                if (types.ReadType(data.ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))) {
                    throw ArenaUnsupportedBody()
                }
            case expr: SubscriptExpr =>
                if (!expr.IsVArrayAccess() && (!expr.isTupleAccess || expr.indexExprs.size != 1 ||
                    (expr.indexExprs[0] as LitConstExpr).isNone())) { throw ArenaUnsupportedBody() }
            case expr: MemberAccess =>
                let field = (expr.target ?? throw ArenaUnsupportedBody()) as VarDecl
                let target = field ?? throw ArenaUnsupportedBody()
                let base = expr.baseExpr ?? throw ArenaUnsupportedBody()
                let owner = target.outerDecl ?? throw ArenaUnsupportedBody()
                if (target.TestAttr(AstAttr.STATIC) || (base as MemberAccess).isSome()) {
                    throw ArenaUnsupportedBody()
                }
                if (base.GetTy().map({ ty => ty.IsGeneric() }) ?? false) {
                    let generic = (chirType.TranslateType(base).StripAllRefs() as GenericType) ??
                        throw ArenaUnsupportedBody()
                    let def = chirType.TryGetGlobalNominalCache(owner) ?? throw ArenaUnsupportedBody()
                    for (bound in generic.GetUpperBounds()) {
                        if ((let Some(cls) <- (bound.StripAllRefs() as ClassType)) &&
                            cls.GetClassDef().nodeId == def.nodeId && !bound.IsGenericRelated()) {
                            let concrete = context.WithModal(cls, ASTModal2CHIRModal(base.resolvedMode))
                            data.memberBaseType = types.ImportType(context.GetRefTy(concrete))
                            break
                        }
                    }
                    // Inherited bounds and bounds with residual generic arguments need legacy substitution.
                    if (data.memberBaseType == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
                }
                data.name = types.strings.Intern(target.identifier.Val())
                data.refTy = types.ImportType(context.GetRefTy(chirType.TranslateType(expr)))
            case expr: SpawnExpr =>
                let future = (expr.futureObj ?? throw ArenaUnsupportedBody()).initializer ?? throw ArenaUnsupportedBody()
                PrepareNode(future, chirType, globals, locals)
                if ((let Some(arg) <- expr.arg) && (let Some(desugared) <- arg.desugarExpr)) {
                    PrepareNode(desugared, chirType, globals, locals)
                }
            case expr: ForInExpr =>
                let (start, stop, _) = PrepareClosedRange(expr)
                let ty = chirType.TranslateType(start)
                if (!ty.IsInteger()) { throw ArenaUnsupportedBody() }
                PrepareNode(start, chirType, globals, locals)
                PrepareNode(stop, chirType, globals, locals)
                data.resultType = types.ImportType(ty)
                data.refTy = types.ImportType(context.GetRefTy(ty))
                data.constant = InternArenaASTConstant(types, data.resultType, LiteralKind.INT, 1)
                if ((let Some(pattern) <- expr.pattern) && (let Some(decl) <- RangeBinding(pattern))) {
                    locals.add(decl.objectId)
                }
                if (let Some(guard) <- expr.patternGuard) { PrepareNode(guard, chirType, globals, locals) }
                PrepareNode(expr.body.getOrThrow(), chirType, globals, locals)
            case expr: TryExpr =>
                PrepareTry(expr, chirType, globals, locals)
            case expr: MatchExpr =>
                if (expr.matchMode || expr.matchCaseOthers.isEmpty() ||
                    expr.matchCaseOthers[expr.matchCaseOthers.size - 1].matchExpr.getOrThrow().astKind !=
                        ASTKind.WILDCARD_EXPR) { throw ArenaUnsupportedBody() }
            case expr: Expr =>
                if ((expr as AstBlock).isNone() &&
                    (expr as IfExpr).isNone() && (expr as WhileExpr).isNone() && (expr as DoWhileExpr).isNone() &&
                    (expr as JumpExpr).isNone() && (expr as ThrowExpr).isNone() && (expr as ParenExpr).isNone() && (expr as ReturnExpr).isNone() &&
                    (expr as TupleLit).isNone()) { throw ArenaUnsupportedBody() }
            case _ => throw ArenaUnsupportedBody()
        }
        metadata[node.objectId] = data
        if ((node as CallExpr).isNone() && (node as LambdaExpr).isNone() &&
            (node as VarDecl).isNone() && (node as SpawnExpr).isNone() && (node as ForInExpr).isNone() && (node as TryExpr).isNone()) {
            for (child in node.Children()) { PrepareNode(child, chirType, globals, locals) }
        }
    }

    private func PrepareTry(expr: TryExpr, chirType: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        locals: HashSet<Int64>): Unit {
        if (!expr.resourceSpec.isEmpty() || !expr.handlers.isEmpty() || expr.TestAttr(AstAttr.MACRO_INVOKE_BODY) ||
            expr.catchBlocks.size != expr.catchPatterns.size ||
            (expr.catchBlocks.isEmpty() && expr.finallyBlock.isNone())) { throw ArenaUnsupportedBody() }
        let base = context.GetObjectTy() ?? context.GetAnyTy() ?? throw ArenaUnsupportedBody()
        let exceptionType = types.ImportType(context.GetRefTy(base))
        let allClasses = HashMap<String, ChirTypeId>()
        PrepareNode(expr.tryBlock.getOrThrow(), chirType, globals, locals)
        let cases = Array<ArenaCatchPlan>(expr.catchPatterns.size, { i =>
            let pattern = expr.catchPatterns[i]
            let targets = ArrayList<Type>()
            var binding: Option<VarDecl> = None
            var bindingType: ChirTypeId = ARENA_INVALID_ID
            if (let Some(except) <- (pattern as ExceptTypePattern)) {
                for (typeNode in except.types) { targets.add(chirType.TranslateType(typeNode)) }
                binding = RangeBinding(except.pattern.getOrThrow())
                if (let Some(v) <- binding) {
                    locals.add(v.objectId)
                    bindingType = types.ImportType(chirType.TranslateType(v))
                }
            } else if ((pattern as WildcardPattern).isSome()) {
                let ty = pattern.GetTy().map({ t => chirType.TranslateType(t) }) ?? context.GetRefTy(base)
                targets.add(ty)
            } else { throw ArenaUnsupportedBody() }
            if (targets.isEmpty()) { throw ArenaUnsupportedBody() }
            let ids = Array<ChirTypeId>(targets.size, { j =>
                let target = targets[j]
                let cls = (target.StripAllRefs() as ClassType) ?? throw ArenaUnsupportedBody()
                if (pattern.GetTy().isSome() || (pattern as ExceptTypePattern).isSome()) {
                    allClasses[cls.ToString()] = types.ImportType(cls)
                }
                types.ImportType(target)
            })
            PrepareNode(expr.catchBlocks[i], chirType, globals, locals)
            ArenaCatchPlan(ids, binding, bindingType)
        })
        let landingTypes = if (let Some(finallyBlock) <- expr.finallyBlock) {
            PrepareNode(finallyBlock, chirType, globals, locals)
            Array<ChirTypeId>()
        } else {
            let names = ArrayList<String>()
            for ((name, _) in allClasses) { names.add(name) }
            sort(names, stable: true)
            Array<ChirTypeId>(names.size, { i => allClasses[names[i]] })
        }
        exceptions[expr.objectId] = ArenaTryPlan(exceptionType, cases, landingTypes)
    }

    private func PrepareSymbol(target: Decl, globals: FaithfulAST2CHIRNodeMap): GlobalValue {
        let value = globals.TryGet(target) ?? throw ArenaUnsupportedBody()
        let symbol = (value as GlobalValue) ?? throw ArenaUnsupportedBody()
        if (let Some(entries) <- symbol.GetAnnotations()) {
            var warning: Option<DebugLocation> = None
            var linkage: Option<BasicLinkage> = None
            for ((_, annotation) in entries) {
                match (annotation) {
                    case loc: DebugLocationInfoForWarning =>
                        let location = DebugLocationInfoForWarning.Extract(loc)
                        types.strings.Intern(location.GetAbsPath())
                        warning = Some(location)
                    case info: LinkTypeInfo => linkage = Some(LinkTypeInfo.Extract(info))
                    case _ => throw ArenaUnsupportedBody()
                }
            }
            symbolAnnotations[symbol.nodeId] = (warning, linkage)
        }
        types.ImportOptionalType(symbol.GetType())
        if (let Some(fn) <- (symbol as Function)) {
            if (target.TestAttr(AstAttr.INTRINSIC) || target.TestAttr(AstAttr.FOREIGN)) {
                throw ArenaUnsupportedBody()
            }
            types.ImportFunctionDecl(fn)
        } else if (let Some(global) <- (symbol as GlobalVar)) {
            types.ImportGlobal(global)
        } else {
            throw ArenaUnsupportedBody()
        }
        types.strings.Intern(symbol.GetIdentifier())
        types.strings.Intern(symbol.GetSrcCodeIdentifier())
        types.strings.Intern(GetDebugLocation(symbol).GetAbsPath())
        return symbol
    }

    private func PrepareLiteral(expr: LitConstExpr, ty: ChirTypeId): ConstId {
        let (kind, bits) = match (expr.kind) {
            case LitConstKind.INTEGER | LitConstKind.RUNE_BYTE => (LiteralKind.INT, expr.constNumValue.asInt.Uint64())
            case LitConstKind.FLOAT =>
                var value = expr.constNumValue.asFloat.value
                if (types.ReadType(ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_FLOAT32))) {
                    try (text = unsafe { LibC.mallocCString(expr.stringValue.replace("_", "")) }.asResource()) {
                        value = unsafe { CJSelfhostStrtoldToFloat32(text.value) }
                    }
                }
                (LiteralKind.FLOAT, value.toBits())
            case LitConstKind.STRING | LitConstKind.JSTRING =>
                if (types.ReadType(ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) {
                    throw ArenaUnsupportedBody()
                }
                (LiteralKind.STRING, UInt64(types.strings.Intern(expr.stringValue)))
            case LitConstKind.BOOL => (LiteralKind.BOOL, if (expr.stringValue == "true") { 1u64 } else { 0u64 })
            case LitConstKind.UNIT => (LiteralKind.UNIT, 0u64)
            case LitConstKind.RUNE => (LiteralKind.RUNE, UInt64(expr.codepoint[0]))
            case _ => throw ArenaUnsupportedBody()
        }
        return InternArenaASTConstant(types, ty, kind, bits)
    }

    func Run(): Option<ChirFuncArena> {
        try {
            group = body.CreateGroup()
            body.SetRootGroup(group)
            current = body.CreateBlock(group)
            let entry = current
            body.SetGroupEntry(group, entry)
            let params = if (initializer.isNone()) { BindParameters() } else { Array<ValId>() }
            returnSlot = EmitValue(ExprKind.ALLOCATE, returnRef, [], payload: [UInt64(returnTy)], meta: 1)
            body.SetGroupParameters(group, params, returnValue: returnSlot)
            if (let Some((varDecl, global)) <- initializer) {
                let dest = External(global)
                let ty = RefBase(body.ReadValue(dest).typeId)
                if (ty == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
                Store(TypedArg(varDecl.initializer.getOrThrow(), ty), dest, loc: Location(varDecl))
            } else {
                let astEntry = body.CreateBlock(group)
                Goto(astEntry)
                current = astEntry
                let result = TranslateBlock(astBody.getOrThrow())
                if (result != ARENA_INVALID_ID) { Store(result, returnSlot) }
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
            let id = body.CreateValue(ARENA_PARAMETER, types.PreparedType(param.GetType().getOrThrow()), meta: UInt32(i))
            CopySymbolMetadata(id, param)
            if (i < offset) {
                receiver = id
                if (NeedReceiverDebug()) {
                    EmitValue(ExprKind.DEBUGEXPR, unit, [id], payload: [UInt64(types.strings.PreparedId("this"))])
                }
                return id
            }
            let ast = astParams[i - offset]
            symbols[ast.objectId] = id
            let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [id],
                payload: [UInt64(types.strings.PreparedId(ast.identifier.GetRawText()))],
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
            name: if (name.isEmpty()) { ARENA_INVALID_ID } else { types.strings.PreparedId(name) },
            sourceName: if (source.isEmpty()) { ARENA_INVALID_ID } else { types.strings.PreparedId(source) },
            loc: Encode(GetDebugLocation(value)))
    }

    private func External(symbol: GlobalValue): ValId {
        if (let Some(id) <- external.get(symbol.nodeId)) { return id }
        let (tag, meta) = match (symbol) {
            case fn: Function => (ARENA_FUNCTION, types.PreparedFunction(fn))
            case global: GlobalVar => (ARENA_GLOBAL, types.PreparedGlobal(global))
            case _ => throw ArenaUnsupportedBody()
        }
        let id = body.CreateValue(tag, types.PreparedType(symbol.GetType().getOrThrow()), meta: meta)
        CopySymbolMetadata(id, symbol)
        if (let Some((warning, linkage)) <- symbolAnnotations.get(symbol.nodeId)) {
            let annotations = ArrayList<ArenaAnnotationSlot>()
            if (let Some(loc) <- warning) {
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, Encode(loc)))
            }
            if (let Some(info) <- linkage) {
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(BasicLinkageIndex(info))))
            }
            body.SetValueAnnotations(id, annotations.toArray())
        }
        external[symbol.nodeId] = id
        return id
    }

    private func Encode(loc: DebugLocation): UInt64 {
        if (loc == INVALID_LOCATION) { return 0 }
        return body.EncodeLocationWithPath(loc, types.strings.PreparedId(loc.GetAbsPath()))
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
        if (types.ReadType(ty).kind != UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            return ARENA_INVALID_ID
        }
        return types.TypeArgument(ty, 0)
    }

    private func Load(value: ValId, loc: UInt64): ValId {
        let base = RefBase(body.ReadValue(value).typeId)
        if (base == ARENA_INVALID_ID) { return value }
        let kind = types.ReadType(base).kind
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

    private func SetBlockLocation(block: BlockId, loc: UInt64): Unit {
        let id = body.ReadBlock(block).value
        let attrs = body.ReadValue(id).attrBits
        body.SetValueMetadata(id, ARENA_INVALID_ID, attrs, body.ValueAttributes(id)[1], loc: loc)
    }

    private func RecordUnreachable(term: ExprId, loc: UInt64): Unit {
        current = body.CreateBlock(group)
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

    private func Arg(expr: Expr): ValId {
        let value = Translate(expr)
        if (value != ARENA_INVALID_ID) { return value }
        if (metadata[expr.objectId].ty == unit) { return Constant(unit, unitConst) }
        throw ArenaUnsupportedBody()
    }

    private func Address(expr: RefExpr): ValId {
        if (expr.isThis) {
            if (receiver == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            return receiver
        }
        let target = expr.ref.target.getOrThrow()
        if (let Some(id) <- symbols.get(target.objectId)) { return id }
        return External(metadata[expr.objectId].symbol ?? throw ArenaUnsupportedBody())
    }

    private func Translate(node: Node): ValId {
        let data = metadata[node.objectId]
        return match (node) {
            case expr: LitConstExpr =>
                if (data.ty == unit) { ARENA_INVALID_ID } else { Constant(data.ty, data.constant, loc: Location(expr)) }
            case expr: RefExpr => Load(Address(expr), Location(expr))
            case expr: ParenExpr => Arg(expr.expr.getOrThrow())
            case expr: BinaryExpr => TranslateBinary(expr, data.ty)
            case expr: UnaryExpr => TranslateUnary(expr, data.ty)
            case expr: CallExpr => TranslateCall(expr, data)
            case expr: TupleLit => TranslateTuple(expr, data.ty)
            case expr: LambdaExpr => TranslateLambda(expr, data)
            case expr: ArrayLit =>
                let element = types.TypeArgument(data.ty, 0)
                let args = Array<ValId>(expr.children.size, { i => TypedArg(expr.children[i], element) })
                EmitValue(ExprKind.VARRAY, data.ty, args)
            case expr: SubscriptExpr => TranslateSubscript(expr, data.ty)
            case expr: IfExpr => TranslateIf(expr, data)
            case expr: MatchExpr => TranslateMatch(expr, data)
            case expr: TryExpr => TranslateTry(expr, data)
            case expr: MemberAccess => TranslateMember(expr, data)
            case expr: SpawnExpr => TranslateSpawn(expr, data.ty)
            case expr: ThrowExpr =>
                let value = Arg(expr.expr.getOrThrow())
                let loc = Location(expr)
                let term = Raise(value, loc)
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case expr: WhileExpr => TranslateWhile(expr)
            case expr: ForInExpr => TranslateClosedRange(expr, data)
            case expr: DoWhileExpr => TranslateDoWhile(expr)
            case expr: JumpExpr =>
                if (translatingFinally) { throw ArenaUnsupportedBody() }
                let (condition, exit) = loops.get(expr.refLoop.getOrThrow().objectId) ?? throw ArenaUnsupportedBody()
                let loc = Location(expr)
                let term = Goto(if (expr.isBreak) { exit } else { condition }, loc: loc)
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case expr: ReturnExpr =>
                if (translatingFinally) { throw ArenaUnsupportedBody() }
                let value = Arg(expr.expr.getOrThrow())
                let loc = Location(expr)
                let generated = expr.TestAttr(AstAttr.COMPILER_ADD)
                Store(value, returnSlot, loc: if (generated) { 0 } else { loc })
                let term = body.AppendExpr(current, ExprKind.EXIT, [], loc: loc)
                if (generated) { MarkSkipWarning(term) }
                RecordUnreachable(term, loc)
                ARENA_INVALID_ID
            case decl: VarDecl => TranslateVar(decl, data)
            case expr: AssignExpr =>
                let value = Arg(expr.rightExpr.getOrThrow())
                let left = expr.leftValue.getOrThrow()
                let loc = Location(expr)
                if (let Some(member) <- (left as MemberAccess)) {
                    let field = metadata[member.objectId]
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

    private func MemberBase(expr: MemberAccess, data: ArenaASTNodeInfo): ValId {
        let base = expr.baseExpr.getOrThrow()
        let value = if (let Some(reference) <- (base as RefExpr)) {
            let address = Address(reference)
            let element = RefBase(body.ReadValue(address).typeId)
            if (element != ARENA_INVALID_ID && RefBase(element) != ARENA_INVALID_ID) {
                Load(address, Location(base))
            } else { address }
        } else { Arg(base) }
        let ty = body.ReadValue(value).typeId
        let element = RefBase(ty)
        let kind = types.ReadType(if (element == ARENA_INVALID_ID) { ty } else { element }).kind
        if (kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
            if (data.memberBaseType == ARENA_INVALID_ID) { throw ArenaUnsupportedBody() }
            return EmitValue(ExprKind.CAST_TO_CONCRETE, data.memberBaseType, [value], loc: Location(expr))
        }
        return value
    }

    private func TranslateMember(expr: MemberAccess, data: ArenaASTNodeInfo): ValId {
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
        let loc = Location(decl)
        let implicit = decl.TestAttr(AstAttr.IMPLICIT_ADD)
        let slot = if (decl.isVar) { Allocate(data.ty, data.refTy, loc) } else { ARENA_INVALID_ID }
        if (slot != ARENA_INVALID_ID) {
            let attrs = BuildVarDeclAttr(decl)
            body.SetValueMetadata(slot, data.refTy, attrs.GetRawAttrs(), 0,
                sourceName: if (implicit) { ARENA_INVALID_ID } else { data.name })
            if (!implicit) {
                let debug = EmitValue(ExprKind.DEBUGEXPR, unit, [slot], payload: [UInt64(data.name)], loc: loc)
                Warning(debug, GetDeclLoc(context, decl))
            }
        }
        let initValue = Arg(decl.initializer.getOrThrow())
        if (body.ReadValue(initValue).typeId != data.ty) { throw ArenaUnsupportedBody() }
        if (slot != ARENA_INVALID_ID) { Store(initValue, slot, loc: loc) }
        else if (!implicit) {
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

    private func TranslateLambda(expr: LambdaExpr, data: ArenaASTNodeInfo): ValId {
        let name = if (!expr.mangledName.isEmpty()) { expr.mangledName }
            else { shell.GetIdentifierWithoutPrefix() + "$lambda$" + lambdaCounter.toString() }
        lambdaCounter++
        let absent = UInt64(ARENA_INVALID_ID)
        let value = EmitValue(ExprKind.LAMBDA, data.ty, [],
            payload: [UInt64(data.ty), absent, UInt64(types.strings.PreparedId("$lambda")),
                1u64, ArenaSpan().Pack(), absent, absent], loc: Location(expr))
        let owner = body.ReadValue(value).defExpr
        lambdaNames.add((owner, name))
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
        current = body.CreateBlock(group)
        body.SetGroupEntry(group, current)
        let fn = expr.funcBody.getOrThrow()
        let astParams = fn.paramLists[0].params
        let params = Array<ValId>(astParams.size, { i =>
            let param = astParams[i]
            let info = metadata[param.objectId]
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
        let entry = body.CreateBlock(group)
        Goto(entry)
        current = entry
        let result = TranslateBlock(fn.body.getOrThrow())
        if (result != ARENA_INVALID_ID && data.resultType != unit &&
            types.ReadType(data.resultType).kind != UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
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
        let fn = (data.symbol.getOrThrow() as Function).getOrThrow()
        let callee = External(fn)
        let sig = body.ReadValue(callee).typeId
        let sigRow = types.ReadType(sig)
        let formals = types.ReadFunction(types.PreparedFunction(fn)).genericParams
        let substitution = instantiations.get(expr.objectId) ?? Array<ChirTypeId>()
        let arguments = callArguments[expr.objectId]
        if (sigRow.argLen != UInt32(arguments.size) + 1 || formals.len > UInt32(substitution.size) ||
            SubstituteCallType(types.TypeArgument(sig, sigRow.argLen - 1), formals, substitution) != data.ty ||
            types.ReadType(data.ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
            throw ArenaUnsupportedBody()
        }
        let args = Array<ValId>(arguments.size + 1, { i =>
            if (i == 0) { return callee }
            let value = Arg(arguments[i - 1])
            let expected = SubstituteCallType(types.TypeArgument(sig, UInt32(i - 1)), formals, substitution)
            if (body.ReadValue(value).typeId != expected) {
                throw ArenaUnsupportedBody()
            }
            value
        })
        let inst = body.StoreIds(substitution)
        return EmitMayThrow(ExprKind.APPLY, ExprKind.TRY_APPLY, data.ty, args,
            [inst.Pack(), UInt64(ARENA_INVALID_ID), 0], Location(expr))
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
            TypedArg(expr.children[i], types.TypeArgument(ty, UInt32(i)))
        })
        return EmitValue(ExprKind.TUPLE, ty, args, loc: Location(expr))
    }

    private func TranslateSubscript(expr: SubscriptExpr, ty: ChirTypeId): ValId {
        let tuple = expr.isTupleAccess
        var base: Expr = expr
        let indices = ArrayList<Expr>()
        while (let Some(subscript) <- (base as SubscriptExpr)) {
            if (subscript.isTupleAccess != tuple || (!tuple && !subscript.IsVArrayAccess())) { break }
            if (subscript.indexExprs.size != 1) { throw ArenaUnsupportedBody() }
            indices.add(subscript.indexExprs[0])
            base = subscript.baseExpr.getOrThrow()
        }
        let value = Arg(base)
        if (tuple) {
            let path = Array<UInt64>(indices.size, { i => indices[indices.size - i - 1].constNumValue.asInt.Uint64() })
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
        let kind = Int64(types.ReadType(ty).kind)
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
        let next = body.CreateBlock(group)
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
        let result = if (data.ty == unit || types.ReadType(data.ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) {
            ARENA_INVALID_ID
        } else { Allocate(data.ty, data.refTy, 0) }
        let normal = body.CreateBlock(group)
        SetBlockLocation(normal, Location(expr))
        let finallyBlock = expr.finallyBlock
        translatingFinally = finallyBlock.isSome()
        let join = if (translatingFinally) { body.CreateBlock(group) } else { normal }
        scope.add(0)
        let landingPad = body.CreateBlock(group)
        body.SetCatchTypes(landingPad, plan.landingTypes)
        landing = landingPad
        let entry = body.CreateBlock(group)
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
            let rethrow = if (finallyBlock.isSome()) { body.CreateBlock(group) } else { ARENA_INVALID_ID }
            landing = rethrow
            let exception = BeginCatch(plan.exceptionType)
            for (i in 0..plan.catches.size) {
                let entry = body.CreateBlock(group)
                let clause = plan.catches[i]
                for (ty in clause.matches) {
                    let next = body.CreateBlock(group)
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
                let block = body.CreateBlock(group)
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
            let errorCleanup = body.CreateBlock(group)
            Goto(errorCleanup)
            current = errorCleanup
            TranslateBlock(cleanup)
            let rethrow = body.CreateBlock(group)
            Goto(rethrow)
            current = rethrow
            Raise(exception, 0)
            current = normal
            let normalCleanup = body.CreateBlock(group)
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
        let yes = body.CreateBlock(group)
        let no = body.CreateBlock(group)
        let end = body.CreateBlock(group)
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
        let merge = body.CreateBlock(group)
        let yes = body.CreateBlock(group)
        let yesBody = expr.thenBody.getOrThrow()
        current = yes
        TranslateArm(yesBody, slot, loc)
        SetBlockLocation(yes, Location(yesBody))
        Goto(merge, skipWarning: true)
        var no = merge
        if (let Some(other) <- expr.elseBody) {
            no = body.CreateBlock(group)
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

    private func TranslateMatch(expr: MatchExpr, data: ArenaASTNodeInfo): ValId {
        let slot = if (data.ty == unit) { ARENA_INVALID_ID } else { Allocate(data.ty, data.refTy, 0) }
        let end = body.CreateBlock(group)
        var reachable = true
        scope.add(-1)
        for (arm in expr.matchCaseOthers) {
            scope[scope.size - 1] = scope[scope.size - 1] + 1
            let test = current
            let armBlock = body.CreateBlock(group)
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
                let next = body.CreateBlock(group)
                Branch(Arg(cond), armBlock, next, SourceExpr.OTHER, 0)
                current = next
            }
        }
        scope.remove(at: scope.size - 1)
        current = end
        if (slot == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        return Load(slot, 0)
    }

    private func PrepareClosedRange(expr: ForInExpr): (Expr, Expr, Int64) {
        let range = (expr.inExpression.getOrThrow() as RangeExpr) ?? throw ArenaUnsupportedBody()
        match (expr.forInKind) {
            case ForInKind.FORIN_INVALID => ()
            case _ => throw ArenaUnsupportedBody()
        }
        if (!range.isClosed || expr.body.isNone()) {
            throw ArenaUnsupportedBody()
        }
        var start = range.startExpr ?? throw ArenaUnsupportedBody()
        var stop = range.stopExpr ?? throw ArenaUnsupportedBody()
        var step = range.stepExpr
        if (let Some(desugared) <- range.desugarExpr) {
            let call = (desugared as CallExpr) ?? throw ArenaUnsupportedBody()
            let ctor = call.resolvedFunction ?? throw ArenaUnsupportedBody()
            let decl = range.decl ?? throw ArenaUnsupportedBody()
            let callee = ((call.baseFunc ?? throw ArenaUnsupportedBody()) as RefExpr) ?? throw ArenaUnsupportedBody()
            if (call.callKind != CallKind.CALL_OBJECT_CREATION || callee.ref.target != Some(ctor) ||
                !IsInstanceConstructor(ctor) || ctor.outerDecl != Some(decl) ||
                !(range.GetTy().map({ ty => ty.IsRange() }) ?? false) || call.args.size != 6) {
                throw ArenaUnsupportedBody()
            }
            for (i in 3..6) {
                let flagExpr = call.args[i].expr ?? throw ArenaUnsupportedBody()
                let flag = (flagExpr as LitConstExpr) ?? throw ArenaUnsupportedBody()
                if (flag.kind != LitConstKind.BOOL || !flag.constNumValue.asBoolean) { throw ArenaUnsupportedBody() }
            }
            start = call.args[0].expr ?? throw ArenaUnsupportedBody()
            stop = call.args[1].expr ?? throw ArenaUnsupportedBody()
            step = Some(call.args[2].expr ?? throw ArenaUnsupportedBody())
        }
        if (let Some(expr) <- step) {
            let lit = (expr as LitConstExpr) ?? throw ArenaUnsupportedBody()
            if (lit.kind != LitConstKind.INTEGER) { throw ArenaUnsupportedBody() }
            let n = lit.constNumValue.asInt.`Int64`()
            if (n != 1 && n != -1) { throw ArenaUnsupportedBody() }
            return (start, stop, n)
        }
        return (start, stop, 1)
    }

    private func RangeBinding(pattern: Pattern): Option<VarDecl> {
        return match (pattern) {
            case varPattern: VarPattern => Some(varPattern.varDecl.getOrThrow())
            case varOrEnum: VarOrEnumPattern => RangeBinding(varOrEnum.pattern.getOrThrow())
            case _: WildcardPattern => None
            case _ => throw ArenaUnsupportedBody()
        }
    }

    private func TranslateClosedRange(expr: ForInExpr, data: ArenaASTNodeInfo): ValId {
        let (startExpr, stopExpr, direction) = PrepareClosedRange(expr)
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
        let loop = body.CreateBlock(group)
        let check = body.CreateBlock(group)
        let step = body.CreateBlock(group)
        let done = body.CreateBlock(group)
        Branch(first, loop, done, SourceExpr.FOR_IN_EXPR, loc)
        current = loop
        let iter = Load(state, 0)
        if ((let Some(pattern) <- expr.pattern) && (let Some(decl) <- RangeBinding(pattern))) {
            symbols[decl.objectId] = iter
        }
        loops[expr.objectId] = (check, done)
        if (let Some(guard) <- expr.patternGuard) {
            let enter = body.CreateBlock(group)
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

    private func TranslateWhile(expr: WhileExpr): ValId {
        let condition = body.CreateBlock(group)
        Goto(condition)
        current = condition
        scope.add(0)
        let end = body.CreateBlock(group)
        SetBlockLocation(end, Location(expr))
        let test = Arg(expr.condExpr.getOrThrow())
        let branch = current
        let loop = body.CreateBlock(group)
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
        let condition = body.CreateBlock(group)
        let end = body.CreateBlock(group)
        SetBlockLocation(end, Location(expr))
        let loop = body.CreateBlock(group)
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

private func InternArenaASTConstant(types: ChirTypeArena, ty: ChirTypeId, kind: LiteralKind, bits: UInt64): ConstId {
    var row = ConstSlot()
    row.typeId = ty
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    return types.InternConstant(row)
}
