package cjcj::chir

import std.collection.*
import cjcj::utils.{CJC_ASSERT, OverflowStrategy}
import cjcj::option.GlobalOptions
import cjcj::ast.{ClassThisTy, SubstitutionCacheKey}
import cjcj::ast.{ASTKind, TypeSubst}
import cjcj::ast.IsInstanceConstructor as AstIsInstanceConstructor
import cjcj::ast.ASTKindName
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.IfExpr as AstIfExpr
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.Node as AstNode
import cjcj::ast.Position as AstPosition
import cjcj::ast.PositionStatus as AstPositionStatus
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.TokenKindLiteral as AstTokenKindLiteral
import cjcj::ast.Ty as AstTy
import cjcj::ast.TryExpr as AstTryExpr
import cjcj::ast.ExclaveExpr as AstExclaveExpr
import cjcj::ast.UnaryExpr as AstUnaryExpr
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.WhileExpr as AstWhileExpr

// C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:48-58.
internal func IsCallRegularInit(expr: AstCallExpr): Bool {
    if (let Some(resolvedFunction) <- expr.resolvedFunction) {
        if (AstIsInstanceConstructor(resolvedFunction)) {
            var callOtherInit = false
            if (let Some(baseFunc) <- expr.baseFunc) {
                if (let Some(refExpr) <- (baseFunc as AstRefExpr)) {
                    callOtherInit = refExpr.isThis || refExpr.isSuper
                }
            }
            return !callOtherInit
        }
    }
    return false
}

internal class SecondSwitchInfo {
    public let ep: AstEnumPattern
    public let caseId: Int64
    public let loc: DebugLocation

    public init(ep: AstEnumPattern, caseId: Int64, loc: DebugLocation) {
        this.ep = ep
        this.caseId = caseId
        this.loc = loc
    }
}

// C++: CHIR/AST2CHIR/Utils.cpp:173-176.
func CollectFrozenFuncDecl(funcDecl: AstFuncDecl, opts: GlobalOptions): Bool {
    return opts.IsCHIROptimizationLevelOverO2() && funcDecl.isFrozen &&
        !funcDecl.TestAttr(AstAttribute.ABSTRACT)
}

// C++: CHIR/AST2CHIR/Utils.cpp:178-182.
func IsLocalVarDecl(decl: AstDecl): Bool {
    return decl.astKind == ASTKind.VAR_DECL && !decl.TestAttr(AstAttribute.STATIC) &&
        !decl.TestAttr(AstAttribute.GLOBAL)
}

// C++: CHIR/AST2CHIR/Utils.cpp:184-208.
func IsSrcImportedDecl(decl: AstDecl, opts: GlobalOptions): Bool {
    if (!decl.TestAttr(AstAttribute.IMPORTED)) {
        return false
    }
    if (decl.IsConst()) {
        return true
    }
    if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
        if (CollectFrozenFuncDecl(funcDecl, opts)) {
            return true
        }
    }
    if (decl.TestAttr(AstAttribute.STATIC) && decl.astKind == ASTKind.VAR_DECL) {
        if (let Some(outerDecl) <- decl.outerDecl) {
            if (outerDecl.IsNominalDecl()) {
                for (member in outerDecl.GetMemberDecls()) {
                    if (member.TestAttr(AstAttribute.CONSTRUCTOR) &&
                        member.TestAttr(AstAttribute.STATIC) &&
                        IsSrcCodeImportedGlobalDecl(member, opts)) {
                        return true
                    }
                }
            }
        }
    }
    return false
}

// C++: CHIR/AST2CHIR/Utils.cpp:210-213.
func IsSrcCodeImportedGlobalDecl(decl: AstDecl, opts: GlobalOptions): Bool {
    return IsSrcImportedDecl(decl, opts) && !IsLocalVarDecl(decl)
}

// Static member func and global func should create alloc node for print `unused variable` warning.
internal func ShouldCreateAlloc(decl: AstVarDecl, opts: GlobalOptions, rValueIsEmpty: Bool): Bool {
    if (decl.isConst) {
        return !rValueIsEmpty
    }
    if (rValueIsEmpty || decl.isVar || opts.enableCompileDebug || opts.enableCoverage) {
        return true
    }
    if (let Some(initializerExpr) <- decl.initializer) {
        if (let Some(refExpr) <- (initializerExpr as AstRefExpr)) {
            if (let Some(target) <- refExpr.ref.target) {
                if (target.astKind == ASTKind.FUNC_DECL &&
                    target.TestAnyAttr(AstAttribute.GLOBAL, AstAttribute.STATIC)) {
                    return true
                }
            }
        }
        if (let Some(memberAccess) <- (initializerExpr as AstMemberAccess)) {
            if (let Some(target) <- memberAccess.target) {
                if (target.astKind == ASTKind.FUNC_DECL && target.TestAttr(AstAttribute.STATIC)) {
                    return true
                }
            }
        }
    }
    return false
}

internal class ControlType {
    public static const BREAK: Int64 = 0
    public static const CONTINUE: Int64 = 1
    public static const RETURN: Int64 = 2
    public static const NORMAL: Int64 = 3
    public static const MAX_TYPES: Int64 = 4
}

internal class ScopeContext <: Resource {
    internal let scopeInfo: ArrayList<Int64>
    internal var closed: Bool = false

    public init(scopeInfo: ArrayList<Int64>) {
        this.scopeInfo = scopeInfo
        scopeInfo.add(-1)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }

    public func ScopePlus(): Unit {
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
    }
}

public class FaithfulInstCalleeInfo {
    public let instParentCustomTy: Type
    public let thisType: Type
    public let instParamTys: ArrayList<Type> = ArrayList<Type>()
    public let instRetTy: Type
    public let instantiatedTypeArgs: ArrayList<Type> = ArrayList<Type>()
    public let isVirtualFuncCall: Bool
    public let originalFuncDecl: AstFuncDecl

    public init(instParentCustomTy: Type, thisType: Type, instParamTys: ArrayList<Type>, instRetTy: Type,
        instantiatedTypeArgs: ArrayList<Type>, isVirtualFuncCall: Bool, originalFuncDecl: AstFuncDecl) {
        this.instParentCustomTy = instParentCustomTy
        this.thisType = thisType
        for (ty in instParamTys) {
            this.instParamTys.add(ty)
        }
        this.instRetTy = instRetTy
        for (ty in instantiatedTypeArgs) {
            this.instantiatedTypeArgs.add(ty)
        }
        this.isVirtualFuncCall = isVirtualFuncCall
        this.originalFuncDecl = originalFuncDecl
    }
}

private let FAITHFUL_TRANSLATOR_MANGLE_CANGJIE_PREFIX: String = "_C"
private let FAITHFUL_TRANSLATOR_MANGLE_CHIR_LAMBDA_PREFIX: String = "_CL"
private let FAITHFUL_TRANSLATOR_MANGLE_DOLLAR_PREFIX: String = "$"
private let FAITHFUL_TRANSLATOR_MANGLE_WILDCARD_PREFIX: String = "_"

private func FaithfulTranslatorStartsWith(value: String, prefix: String): Bool {
    return value.size >= prefix.size && value[0..prefix.size] == prefix
}

private func FaithfulTranslatorReplaceManglePrefixWith(mangledName: String, newPrefix: String): String {
    if (FaithfulTranslatorStartsWith(mangledName, FAITHFUL_TRANSLATOR_MANGLE_CANGJIE_PREFIX)) {
        return newPrefix + mangledName[FAITHFUL_TRANSLATOR_MANGLE_CANGJIE_PREFIX.size..]
    }
    throw IllegalArgumentException("Mangle name has no _C prefix to be replaced: " + mangledName)
}

internal func FaithfulTranslatorGenerateLambdaFuncMangleName(baseFunc: Function, counter: UInt64): String {
    return FaithfulTranslatorReplaceManglePrefixWith(baseFunc.GetIdentifierWithoutPrefix(),
        FAITHFUL_TRANSLATOR_MANGLE_CHIR_LAMBDA_PREFIX) +
        FAITHFUL_TRANSLATOR_MANGLE_DOLLAR_PREFIX + counter.toString() +
        FAITHFUL_TRANSLATOR_MANGLE_WILDCARD_PREFIX
}


internal class ArenaLeftValueInfo {
    public let base: Option<IrVal>
    public let path: ArrayList<String> = ArrayList<String>()

    public init(base: Option<IrVal>, path: ArrayList<String>) {
        this.base = base
        for (item in path) {
            this.path.add(item)
        }
    }
}

internal class ArenaEnumMatchInfo {
    public let indexToBodies: TreeMap<UInt64, TreeMap<UInt64, ArrayList<SecondSwitchInfo>>> =
        TreeMap<UInt64, TreeMap<UInt64, ArrayList<SecondSwitchInfo>>>()
    public let firstSwitchBlocks: TreeMap<UInt64, BlockId> = TreeMap<UInt64, BlockId>()
    public let innerDefaultInfos: TreeMap<UInt64, ArrayList<SecondSwitchInfo>> =
        TreeMap<UInt64, ArrayList<SecondSwitchInfo>>()
}

internal class ArenaDanglingBlock {
    public var tb: Option<BlockId>
    public var fb: Option<BlockId>

    public init(tb!: Option<BlockId> = None, fb!: Option<BlockId> = None) {
        this.tb = tb
        this.fb = fb
    }
}

internal open class ArenaTranslateCondCtrlExpr {
    public var endBlock: Option<BlockId> = None

    public init() {}
}

internal class ArenaTranslateIfExpr <: ArenaTranslateCondCtrlExpr {
    public var trueBlock: Option<BlockId> = None
    public var falseBlock: Option<BlockId> = None
    public var retVal: Option<IrVal> = None
    public let e: AstIfExpr

    public init(e: AstIfExpr) {
        super()
        this.e = e
    }
}

internal class ArenaTranslateWhileExpr <: ArenaTranslateCondCtrlExpr {
    public var conditionBlock: Option<BlockId> = None
    public var bodyBlock: Option<BlockId> = None
    public let e: AstWhileExpr

    public init(e: AstWhileExpr) {
        super()
        this.e = e
    }
}

internal struct ArenaLoopTarget {
    let onContinue: BlockId
    let onBreak: BlockId
    let finallyDepth: Int64

    init(onContinue: BlockId, onBreak: BlockId, finallyDepth: Int64) {
        this.onContinue = onContinue
        this.onBreak = onBreak
        this.finallyDepth = finallyDepth
    }
}

// Each exit remembers how many enclosing finally clauses still surround its destination.
internal class ArenaFinallyContext {
    let exits = ArrayList<(BlockId, BlockId, Int64)>()
}

internal struct BodyIntrinsicArgs {
    let kind: IntrinsicKind
    let args: Array<IrVal>
    let types: Array<Type>

    init(kind!: IntrinsicKind, args!: ArrayList<IrVal>, instTypeArgs!: ArrayList<Type> = ArrayList<Type>()) {
        this.kind = kind
        this.args = args.toArray()
        types = instTypeArgs.toArray()
    }
}

class ArenaFunctionValues {
    let globals = HashMap<Int64, IrVal>()
    let localInstances = HashMap<String, IrVal>()
    var nextLambda: UInt64 = 0
    let rootParams = ArrayList<IrVal>()
    let localGenerics = HashMap<ExprId, ArrayList<GenericType>>()
    let typesByValue = HashMap<ValId, Type>()
    let isComputingAnnos: Bool

    init(isComputingAnnos: Bool) { this.isComputingAnnos = isComputingAnnos }
}

class Translator {
    internal let builder: CHIRBuilder
    internal let chirTy: CHIRType
    internal let clonesOf: Option<(AstDecl) -> ArrayList<AstDecl>>
    internal let globalSymbolTable: FaithfulAST2CHIRNodeMap
    internal let localConstVars: ElementList
    internal let localConstFuncs: ElementList
    internal var astNodeSymbolTable = AST2CHIRNodeMap<BlockId>()
    internal var localValSymbolTable: AST2CHIRNodeMap<IrVal> = AST2CHIRNodeMap<IrVal>()
    internal let exprValueTable: HashMap<Int64, IrVal> = HashMap<Int64, IrVal>()
    internal var currentBlock: Option<BlockId> = None
    internal var currentFunc: Option<Function> = None
    internal var currentLambda: Option<IrVal> = None
    internal var currentAstFuncDecl: Option<AstFuncDecl> = None
    internal var topLevelDecl: Option<AstDecl> = None
    internal var lambdaCounter: UInt64 = 0u64
    internal var lambdaWrapperCounter: UInt64 = 0u64
    internal var delayExitSignal: Option<IrVal> = None
    internal let blockGroupStack: ArrayList<GroupId> = ArrayList<GroupId>()
    internal var loopTargets = AST2CHIRNodeMap<ArenaLoopTarget>()
    internal let tryCatchContext: ArrayList<BlockId> = ArrayList<BlockId>()
    internal let tryBodyContext: ArrayList<AstTryExpr> = ArrayList<AstTryExpr>()
    internal let finallyContext: ArrayList<ArenaFinallyContext> = ArrayList<ArenaFinallyContext>()
    internal let forInExprReturnMap = HashMap<ValId, IrVal>()
    internal let overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>
    internal let scopeInfo: ArrayList<Int64> = ArrayList<Int64>([0])
    internal let opts: GlobalOptions

    internal let emit: ArenaBodyBuilder
    internal let mono: Option<ArenaMonoFunctions>
    internal var scopeOverflow = OverflowStrategy.NA
    internal let subst: Option<TypeSubst>
    internal let shell: Function
    internal let state: ArenaFunctionValues

    internal let packageInitFunc: Option<Function>
    internal let baseExceptionObjectTy: Option<Type>

    internal var resolvedTypes: Option<HashMap<Int64, AstTy>> = None

    init(builder: CHIRBuilder, chirTy: CHIRType, globalSymbolTable: FaithfulAST2CHIRNodeMap,
        emit: ArenaBodyBuilder, shell: Function, opts: GlobalOptions, localConstVars: ElementList,
        localConstFuncs: ElementList, clonesOf: Option<(AstDecl) -> ArrayList<AstDecl>>,
        overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>,
        packageInitFunc: Option<Function>, baseExceptionObjectTy: Option<Type>,
        state: ArenaFunctionValues, mono: Option<ArenaMonoFunctions>, subst: Option<TypeSubst>) {
        this.mono = mono
        this.subst = subst
        this.builder = builder
        this.chirTy = chirTy
        this.globalSymbolTable = globalSymbolTable
        this.emit = emit
        this.shell = shell
        this.opts = opts
        this.localConstVars = localConstVars
        this.localConstFuncs = localConstFuncs
        this.clonesOf = clonesOf
        this.overrideSrcFuncResolver = overrideSrcFuncResolver
        this.packageInitFunc = packageInitFunc
        this.baseExceptionObjectTy = baseExceptionObjectTy
        this.state = state
    }
}

extend Translator {
    internal func BlockCaseId(block: BlockId): Option<Int64> {
        let span = emit.body.ValueAnnotations(emit.body.ReadBlock(block).value)
        let value = ArenaAnnotationBits(emit.body, span, CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64.Max)
        return if (value == UInt64.Max) { None } else { Some(Int64(value)) }
    }
    internal func Load(ty: Type, location: IrVal, block: BlockId): IrVal {
        Remember(location)
        return emit.CreateLoad(ty, location, block)
    }
    internal func SetBranchSource(expr: ExprId, source: SourceExpr): Unit {
        let words = ArenaExprWords(emit.body, expr)
        words[0] = UInt64(SourceExprIndex(source))
        emit.body.SetExprPayload(expr, words)
    }
    internal func IsTopLevel(decl: AstDecl): Bool { topLevelDecl == Some(decl) }
    internal func RootParam(i: Int64): IrVal { state.rootParams[i] }
    internal func AsLocal(value: IrVal): Option<IrVal> {
        if (ArenaValueTag(value.id) == ARENA_LOCAL) { Some(value) } else { None }
    }
    internal func CopySymbolMetadata(id: ValId, symbol: Value): Unit {
        let attrs = symbol.SnapshotAttrs()
        let src = symbol.GetSrcCodeIdentifier()
        let name = symbol.GetIdentifier()
        emit.body.SetValueMetadata(id, emit.body.ReadValue(id).typeId, attrs.GetRawAttrs(), attrs.GetHiAttrs(),
            name: if (name.isEmpty()) { ARENA_INVALID_ID } else { emit.pool.InternString(name) },
            sourceName: if (src.isEmpty()) { ARENA_INVALID_ID } else { emit.pool.InternString(src) },
            loc: emit.Encode(GetDebugLocation(symbol)))
        if (let Some(entries) <- symbol.GetAnnotations()) {
            let encoder = ArenaAnnotationEncoder({ loc => emit.Encode(BodyLocation(loc)) }, { ty => emit.pool.ImportType(ty) },
                { fn => emit.pool.LookupFunction(fn) }, { gv => emit.pool.LookupGlobal(gv) },
                { ids => emit.body.StoreIds(ids) })
            emit.body.SetValueAnnotations(id, encoder.Encode(entries))
        }
    }

    internal func External(symbol: Value): IrVal {
        if (let Some(found) <- state.globals.get(symbol.nodeId)) { return found }
        let (tag, meta) = match (symbol) {
            case fn: Function => (ARENA_FUNCTION, emit.pool.LookupFunction(fn))
            case gv: GlobalVar => (ARENA_GLOBAL, emit.pool.LookupGlobal(gv))
            case _ => throw IllegalStateException("expected a declared function or global")
        }
        let ty = symbol.GetType().getOrThrow()
        let typeId = emit.pool.ImportType(ty)
        let id = emit.body.CreateValue(tag, typeId, meta: meta)
        CopySymbolMetadata(id, symbol)
        let value = IrVal(id, ty)
        state.globals[symbol.nodeId] = value
        return value
    }
    internal func Remember(value: IrVal): IrVal {
        state.typesByValue[value.id] = value.ty
        return value
    }
    internal func Param(lambda: IrVal, index: Int64): IrVal {
        let id = emit.body.IdAt(emit.body.LambdaParameters(emit.DefExpr(lambda)), UInt32(index))
        return IrVal(id, state.typesByValue[id])
    }
    internal func SetGroupReturn(group: GroupId, value: IrVal): Unit {
        let row = emit.body.ReadGroup(group)
        let span = ArenaSpan(start: row.paramStart, len: row.paramLen)
        emit.body.SetGroupParameters(group, Array<ValId>(Int64(span.len), { i => emit.body.IdAt(span, UInt32(i)) }),
            returnValue: value.id)
        Remember(value)
    }
    internal func GroupReturn(group: GroupId): Option<IrVal> {
        let value = emit.body.ReadGroup(group).returnValue
        if (value == ARENA_INVALID_ID) { return None }
        return IrVal(value, state.typesByValue[value])
    }
    internal func FunctionOrLambdaReturn(): Option<IrVal> {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { return GroupReturn(group) }
        }
        return None
    }
    internal func SetPayloadWord(value: IrVal, index: Int64, word: UInt64): Unit {
        let e = emit.DefExpr(value)
        let words = ArenaExprWords(emit.body, e)
        words[index] = word
        emit.body.SetExprPayload(e, words)
    }
    internal func Part(value: IrVal, index: UInt32): GroupId {
        emit.body.IdAt(emit.body.OwnedGroups(emit.DefExpr(value)), index)
    }
    internal func Entry(group: GroupId): Option<BlockId> {
        let entry = emit.body.ReadGroup(group).entry
        if (entry == ARENA_INVALID_ID) { None } else { Some(entry) }
    }
    internal func TerminatorOf(block: BlockId): Option<ExprId> {
        let last = emit.body.ReadBlock(block).lastExpr
        if (last != ARENA_INVALID_ID && emit.body.IsTerminator(last)) { Some(last) } else { None }
    }
    internal func Predecessors(block: BlockId): Array<BlockId> {
        Array<BlockId>(Int64(emit.PredCount(block)), { i => emit.PredAt(block, UInt32(i)) })
    }
    internal func Users(value: IrVal): Array<ExprId> {
        Array<ExprId>(Int64(emit.UserCount(value)), { i => emit.UserAt(value, UInt32(i)) })
    }
    private func BodyLocation(loc: DebugLocation): DebugLocation {
        if (subst.isSome() && opts.enableCoverage) {
            return DebugLocation(loc.GetAbsPath(), loc.GetFileID(), Position(), Position())
        }
        return loc
    }
    internal func SetExpressionLocation(expr: ExprId, loc: DebugLocation): Unit {
        emit.body.SetExprLocation(expr, emit.Encode(BodyLocation(loc)))
    }
    internal func SetExpressionLocation(value: IrVal, loc: DebugLocation): Unit {
        SetExpressionLocation(emit.DefExpr(value), loc)
    }
    internal func SetWarning(value: IrVal, loc: DebugLocation): Unit {
        ArenaSetExprAnnotation(emit.body, emit.DefExpr(value), CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, emit.Encode(BodyLocation(loc)))
    }
    internal func SetSkipCheck(expr: ExprId, skip: SkipKind): Unit {
        ArenaSetExprAnnotation(emit.body, expr, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(skip)))
    }
    internal func SetSkipCheck(value: IrVal, skip: SkipKind): Unit { SetSkipCheck(emit.DefExpr(value), skip) }
    internal func SetBlockAnnotation(block: BlockId, kind: UInt8, bits: UInt64): Unit {
        SetValueAnnotation(emit.body.ReadBlock(block).value, kind, bits)
    }
    internal func SetValueAnnotation(value: ValId, kind: UInt8, bits: UInt64): Unit {
        let span = emit.body.ValueAnnotations(value)
        let rows = ArrayList<ArenaAnnotationSlot>()
        for (i in 0..span.len) {
            let row = emit.body.ReadAnnotation(span, i)
            if (row.kind != kind) { rows.add(row) }
        }
        rows.add(ArenaAnnotationSlot(kind, bits))
        emit.body.SetValueAnnotations(value, rows.toArray())
    }
    internal func SetBlockSkip(block: BlockId, skip: SkipKind): Unit {
        SetBlockAnnotation(block, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(skip)))
    }
    internal func BlockLocation(block: BlockId): DebugLocation { emit.Decode(emit.body.ReadBlock(block).loc) }
    internal func ValueLocation(value: IrVal): DebugLocation {
        let def = emit.DefExpr(value)
        return emit.Decode(if (def == ARENA_INVALID_ID) { emit.body.ValueLocation(value.id) } else { emit.body.ReadExpr(def).packedLoc })
    }
    internal func SetBlockLocation(block: BlockId, loc: DebugLocation): Unit {
        let id = emit.body.ReadBlock(block).value
        let (low, high) = emit.body.ValueAttributes(id)
        let (name, src) = emit.body.ValueNames(id)
        emit.body.SetValueMetadata(id, ARENA_INVALID_ID, low, high, name: name, sourceName: src, loc: emit.Encode(BodyLocation(loc)))
    }
    internal func AppendAttrs(id: ValId, low: UInt64, high: UInt64): Unit {
        let (a, b) = emit.body.ValueAttributes(id)
        let (name, src) = emit.body.ValueNames(id)
        emit.body.SetValueMetadata(id, emit.body.ReadValue(id).typeId, low | a, high | b, name: name, sourceName: src,
            loc: emit.body.ValueLocation(id))
    }
    internal func SetSourceName(value: IrVal, name: String): Unit {
        let (low, high) = emit.body.ValueAttributes(value.id)
        emit.body.SetValueMetadata(value.id, emit.body.ReadValue(value.id).typeId, low, high,
            name: emit.body.ValueNames(value.id)[0], sourceName: emit.pool.InternString(name), loc: emit.body.ValueLocation(value.id))
    }
    internal func EnableExprAttr(expr: ExprId, attr: Attribute): Unit {
        let (low, high) = emit.body.ExprAttributes(expr)
        emit.body.SetExprAttributes(expr, low | ArenaAttr(attr), high)
    }
    internal func ForInMark(value: IrVal): Unit { ForInMark(emit.DefExpr(value)) }
    internal func ForInMark(expr: ExprId): Unit {
        ArenaSetExprAnnotation(emit.body, expr, CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
    }
    internal func Call(args!: ArrayList<IrVal> = ArrayList<IrVal>(), instTypeArgs!: ArrayList<Type> = ArrayList<Type>(),
        thisType!: Option<Type> = None): ArenaCallContext {
        ArenaCallContext(args: args.toArray(), instTypeArgs: instTypeArgs.toArray(), thisType: thisType)
    }

    func Lower(decl: AstDecl): Bool {
        topLevelDecl = decl
        CreateRoot()
        let _ = TranslateASTNode(decl, this)
        if (emit.body.BlockCount() == 0) { return shell.GetBody().isSome() }
        emit.FlattenForIn()
        return true
    }

    internal func Copy(mapping: Option<TypeSubst>): Translator {
        let result = Translator(builder, chirTy, globalSymbolTable, emit, shell, opts, localConstVars, localConstFuncs,
            clonesOf, overrideSrcFuncResolver, packageInitFunc, baseExceptionObjectTy, state, mono, mapping)
        result.scopeOverflow = scopeOverflow
        return result
    }

    internal func CopyForFork(): Translator {
        let copied = Copy(subst)
        copied.astNodeSymbolTable = AST2CHIRNodeMap<BlockId>(astNodeSymbolTable)
        copied.localValSymbolTable = AST2CHIRNodeMap<IrVal>(localValSymbolTable)
        for ((key, value) in exprValueTable) {
            copied.exprValueTable[key] = value
        }
        copied.currentBlock = currentBlock
        copied.currentFunc = currentFunc
        copied.currentLambda = currentLambda
        copied.currentAstFuncDecl = currentAstFuncDecl
        copied.topLevelDecl = topLevelDecl
        copied.lambdaCounter = lambdaCounter
        copied.lambdaWrapperCounter = lambdaWrapperCounter
        copied.delayExitSignal = delayExitSignal
        for (blockGroup in blockGroupStack) {
            copied.blockGroupStack.add(blockGroup)
        }
        copied.loopTargets = AST2CHIRNodeMap<ArenaLoopTarget>(loopTargets)
        for (tryCatchBlock in tryCatchContext) {
            copied.tryCatchContext.add(tryCatchBlock)
        }
        for (tryExpr in tryBodyContext) {
            copied.tryBodyContext.add(tryExpr)
        }
        for (finallyControl in finallyContext) {
            copied.finallyContext.add(finallyControl)
        }
        for ((key, value) in forInExprReturnMap) {
            copied.forInExprReturnMap[key] = value
        }
        copied.scopeInfo.clear()
        for (scope in scopeInfo) {
            copied.scopeInfo.add(scope)
        }

        return copied
    }
    public static func TranslateASTNode(node: AstNode, trans: Translator): Option<IrVal> {
        var base = node
        let backBlock = trans.currentBlock
        let nodePtr = trans.DesugaredNode(node)
        if (let Some(expr) <- (nodePtr as AstExpr)) {
            if (let Some(mapExpr) <- expr.mapExpr) {
                base = mapExpr
            }
        }
        if (let Some(baseExpr) <- (base as AstExpr)) {
            if (let Some(value) <- trans.TryGetExprValue(baseExpr)) {
                return value
            }
        }
        let result = match (nodePtr.astKind) {
            case ASTKind.MAIN_DECL => trans.Visit(TranslatorAST.RequireNodeAsMainDecl(nodePtr))
            case ASTKind.FUNC_DECL => trans.Visit(TranslatorAST.RequireNodeAsFuncDecl(nodePtr))
            case ASTKind.VAR_DECL => trans.Visit(TranslatorAST.RequireNodeAsVarDecl(nodePtr))
            case ASTKind.BLOCK => trans.Visit(TranslatorAST.RequireNodeAsBlock(nodePtr))
            case ASTKind.LIT_CONST_EXPR => trans.Visit(TranslatorAST.RequireNodeAsLitConstExpr(nodePtr))
            case ASTKind.REF_EXPR => trans.Visit(TranslatorAST.RequireNodeAsRefExpr(nodePtr))
            case ASTKind.RETURN_EXPR => trans.Visit(TranslatorAST.RequireNodeAsReturnExpr(nodePtr))
            case ASTKind.BINARY_EXPR => trans.Visit(TranslatorAST.RequireNodeAsBinaryExpr(nodePtr))
            case ASTKind.UNARY_EXPR => trans.Visit(TranslatorAST.RequireNodeAsUnaryExpr(nodePtr))
            case ASTKind.CALL_EXPR => trans.Visit(TranslatorAST.RequireNodeAsCallExpr(nodePtr))
            case ASTKind.IF_EXPR => trans.Visit(TranslatorAST.RequireNodeAsIfExpr(nodePtr))
            case ASTKind.ASSIGN_EXPR => trans.Visit(TranslatorAST.RequireNodeAsAssignExpr(nodePtr))
            case ASTKind.MEMBER_ACCESS => trans.Visit(TranslatorAST.RequireNodeAsMemberAccess(nodePtr))
            case ASTKind.WHILE_EXPR => trans.Visit(TranslatorAST.RequireNodeAsWhileExpr(nodePtr))
            case ASTKind.DO_WHILE_EXPR => trans.Visit(TranslatorAST.RequireNodeAsDoWhileExpr(nodePtr))
            case ASTKind.FOR_IN_EXPR => trans.Visit(TranslatorAST.RequireNodeAsForInExpr(nodePtr))
            case ASTKind.JUMP_EXPR => trans.Visit(TranslatorAST.RequireNodeAsJumpExpr(nodePtr))
            case ASTKind.LAMBDA_EXPR => trans.Visit(TranslatorAST.RequireNodeAsLambdaExpr(nodePtr))
            case ASTKind.MATCH_EXPR => trans.Visit(TranslatorAST.RequireNodeAsMatchExpr(nodePtr))
            case ASTKind.TRY_EXPR => trans.Visit(TranslatorAST.RequireNodeAsTryExpr(nodePtr))
            case ASTKind.EXCLAVE_EXPR => trans.Visit((nodePtr as AstExclaveExpr).getOrThrow())
            case ASTKind.THROW_EXPR => trans.Visit(TranslatorAST.RequireNodeAsThrowExpr(nodePtr))
            case ASTKind.ARRAY_LIT => trans.Visit(TranslatorAST.RequireNodeAsArrayLit(nodePtr))
            case ASTKind.ARRAY_EXPR => trans.Visit(TranslatorAST.RequireNodeAsArrayExpr(nodePtr))
            case ASTKind.TUPLE_LIT => trans.Visit(TranslatorAST.RequireNodeAsTupleLit(nodePtr))
            case ASTKind.SUBSCRIPT_EXPR => trans.Visit(TranslatorAST.RequireNodeAsSubscriptExpr(nodePtr))
            case ASTKind.TYPE_CONV_EXPR => trans.Visit(TranslatorAST.RequireNodeAsTypeConvExpr(nodePtr))
            case ASTKind.VAR_WITH_PATTERN_DECL => trans.Visit(TranslatorAST.RequireNodeAsVarWithPatternDecl(nodePtr))
            case ASTKind.PAREN_EXPR => trans.Visit(TranslatorAST.RequireNodeAsParenExpr(nodePtr))
            case ASTKind.POINTER_EXPR => trans.Visit(TranslatorAST.RequireNodeAsPointerExpr(nodePtr))
            case ASTKind.SPAWN_EXPR => trans.Visit(TranslatorAST.RequireNodeAsSpawnExpr(nodePtr))
            case _ => trans.Visit(nodePtr)
        }
        if (let Some(block) <- (nodePtr as AstBlock)) {
            if (nodePtr != node || nodePtr.TestAttr(AstAttribute.UNSAFE)) {
                let sourceBlock = backBlock ??
                    throw IllegalStateException("faithful AST2CHIR desugar block has no source block")
                trans.emit.CreateGoTo(trans.GetBlockByAST(block), sourceBlock)
            }
        }
        return result
    }

    internal func Visit(node: AstNode): Option<IrVal> {
        if (state.isComputingAnnos && node.astKind == ASTKind.IF_AVAILABLE_EXPR) {
            return None
        }
        CJC_ASSERT(false)
        return None
    }

    internal func DesugaredNode(node: AstNode): AstNode {
        let registry = mono ?? return GetDesugaredExpr(node)
        if (registry.catalog.mockReplacements.isEmpty()) { return GetDesugaredExpr(node) }
        var current = node
        while (let Some(expr) <- (current as AstExpr)) {
            let replacement = registry.catalog.mockReplacements.get(SubstitutionCacheKey(expr.objectId, subst ?? TypeSubst()))
            current = replacement ?? expr.desugarExpr ?? return current
        }
        return current
    }

    public static func GetDesugaredExpr(node: AstNode): AstNode {
        var nodePtr = node
        var keepGoing = true
        while (keepGoing) {
            keepGoing = false
            if (let Some(expr) <- (nodePtr as AstExpr)) {
                if (let Some(desugar) <- expr.desugarExpr) {
                    nodePtr = desugar
                    keepGoing = true
                }
            }
        }
        return nodePtr
    }

    internal func GetEnumTagValueFromValue(value: IrVal): IrVal {
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let selectorTy = GetEnumSelectorType(value.ty)
        return emit.CreateField(selectorTy, value, path.toArray(), CurrentBlock())
    }

    internal func TranslateSubExprAsValue(node: AstNode): Option<IrVal> {
        let value = Translator.TranslateASTNode(node, this)
        if (let Some(result) <- value) {
            if (let Some(_) <- (node as AstExpr)) {
                return Some(GetDerefedValue(result, TranslateLocation(node)))
            }
        }
        return value
    }

    internal func CurrentFunction(): Function {
        return currentFunc ?? throw IllegalStateException("faithful AST2CHIR has no current function")
    }

    internal func EmitImplicitFunctionExit(fn: Function, value: Option<IrVal>): Unit {
        if (let Some(retValue) <- value) {
            StoreReturnValueIfNeeded(fn, retValue)
        }
        emit.CreateExit(None, CurrentBlock())
    }

    internal func EmitImplicitLambdaExit(lambda: IrVal, value: Option<IrVal>): Unit {
        let retTy = (lambda.ty as FuncType).getOrThrow().GetReturnType()
        if (retTy.IsUnit() || retTy.IsNothing() || retTy.IsVoid()) {
                emit.CreateExit(None, CurrentBlock())
            return
        }
        if (let Some(retValue) <- value) {
            StoreLambdaReturnValueIfNeeded(lambda, retValue)
        }
        emit.CreateExit(None, CurrentBlock())
    }

    private func StoreLambdaReturnValueIfNeeded(lambda: IrVal, value: IrVal): Unit {
        if (let Some(returnLocation) <- GroupReturn(emit.body.LambdaGroup(emit.DefExpr(lambda)))) {
            emit.CreateStore(CastValueIfNeeded(value, RequireRefBaseType(returnLocation)), returnLocation,
                CurrentBlock())
        }
    }

    private func StoreReturnValueIfNeeded(fn: Function, value: IrVal): Unit {
        if (ConstructorReturnsReceiver(fn)) {
            return
        }
        if (let Some(returnLocation) <- GroupReturn(emit.body.RootGroup())) {
            emit.CreateStore(CastValueIfNeeded(value, RequireRefBaseType(returnLocation)), returnLocation,
                CurrentBlock())
        }
    }

    internal func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal, loc: DebugLocation): Unit {
        CreateAndAppendWrappedStore(rhs, lhs, CurrentBlock(), loc)
    }

    internal func CreateAndAppendWrappedStoreElementByName(
        loc: DebugLocation, rhs: IrVal, lhs: IrVal, path: ArrayList<String>
    ): Unit {
        let lhsCustomType = (lhs.ty.StripAllRefs() as CustomType).getOrThrow()
        let memberType = GetInstMemberTypeByName(lhsCustomType, path, builder)
        let castedRhs = TypeCastOrBoxIfNeeded(rhs, memberType, loc)
        let store = emit.CreateStoreElementByName(castedRhs, lhs, path.toArray(), CurrentBlock())
        SetExpressionLocation(store, loc)
    }

    internal func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal): Unit {
        CreateAndAppendWrappedStore(rhs, lhs, CurrentBlock(), INVALID_LOCATION)
    }

    internal func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal, parent: BlockId, loc: DebugLocation): Unit {
        let lhsType = (lhs.ty as RefType) ??
            throw IllegalStateException("faithful AST2CHIR wrapped store lhs is not ref: ${lhs.id}")
        let castedRhs = TypeCastOrBoxIfNeeded(rhs, lhsType.GetBaseType(), loc)
        let store = emit.CreateStore(castedRhs, lhs, parent)
        SetExpressionLocation(store, loc)
        if (let Some(local) <- AsLocal(rhs)) {
            if (ArenaAnnotationBits(emit.body, emit.body.ExprAnnotations(emit.DefExpr(local)), CHIRFB_ANNOTATION_SKIP_CHECK, 0) == UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING))) {
                SetSkipCheck(store, SkipKind.SKIP_DCE_WARNING)
            }
        }
    }

    public func TranslateLocation(node: AstNode): DebugLocation {
        return TranslateLocation(node.begin, node.end)
    }

    internal func GetOperatorLoc(expr: AstBinaryExpr): DebugLocation {
        let begin = if (expr.operatorPos.line == 0 && expr.operatorPos.column == 0) {
            expr.begin
        } else {
            expr.operatorPos
        }
        return TranslateLocation(begin, begin + AstTokenKindLiteral(expr.op).size)
    }

    internal func GetOperatorLoc(expr: AstUnaryExpr): DebugLocation {
        let begin = if (expr.operatorPos.line == 0 && expr.operatorPos.column == 0) {
            expr.begin
        } else {
            expr.operatorPos
        }
        return TranslateLocation(begin, begin + AstTokenKindLiteral(expr.op).size)
    }

    public func TranslateLocation(beginPos: AstPosition, endPos: AstPosition): DebugLocation {
        if (subst.isSome() && opts.enableCoverage) { return TranslateFileLocation(beginPos.fileID) }
        match (beginPos.GetStatus()) {
            case AstPositionStatus.IGNORE => return TranslateFileLocation(beginPos.fileID)
            case _ => ()
        }
        var loc = TranslateLocationWithoutScope(builder.context, beginPos, endPos)
        loc.SetScopeInfo(scopeInfo)
        return loc
    }

    public func TranslateFileLocation(fileID: UInt64): DebugLocation {
        let fileId = UInt32(fileID)
        return DebugLocation(builder.context.GetSourceFileName(fileId), fileId, Position(), Position())
    }

    internal func SetSymbolTable(node: AstNode, value: IrVal): Unit {
        localValSymbolTable.Set(node, value)
    }

    internal func GetBlockByAST(block: AstBlock): BlockId {
        return astNodeSymbolTable.Get(block)
    }

    internal func CreateBlock(): BlockId {
        if (blockGroupStack.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR CreateBlock without block group")
        }
        return emit.CreateBlock(blockGroupStack[blockGroupStack.size - 1])
    }

    internal func GetSymbolTable(decl: AstDecl): IrVal {
        if (TranslatorAST.ShouldInGlobalTable(decl)) {
            return External(globalSymbolTable.Get(decl))
        }
        if (localConstVars.HasElement(decl)) {
            return External(globalSymbolTable.Get(decl))
        }
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (localConstFuncs.HasElement(funcDecl)) {
                return External(globalSymbolTable.Get(decl))
            }
        }
        return localValSymbolTable.Get(decl)
    }

    internal func GetDerefedValue(value: IrVal): IrVal {
        if (let Some(refTy) <- (value.ty as RefType)) {
            let valType = refTy.GetBaseType()
            if (valType.IsClassOrArray()) {
                return value
            }
            return Load(valType, value, CurrentBlock())
        }
        return value
    }

    internal func GetDerefedValue(value: IrVal, loc: DebugLocation): IrVal {
        if (let Some(refTy) <- (value.ty as RefType)) {
            let valType = refTy.GetBaseType()
            if (valType.IsClassOrArray()) {
                return value
            }
            let load = Load(valType, value, CurrentBlock())
            SetExpressionLocation(load, loc)
            return load
        }
        return value
    }

    internal func GenerateLoadIfNeccessary(value: IrVal, isInOut: Bool): IrVal {
        let argTy = value.ty
        let pureArgTy = argTy.StripAllRefs()
        if (isInOut && (pureArgTy.IsValueType() || pureArgTy.IsGeneric())) {
            if (argTy.IsCPointer()) {
                return value
            }
            if (pureArgTy.IsGeneric()) {
                if (let Some(refTy) <- (argTy as RefType)) {
                    return Load(refTy.GetBaseType(), value, CurrentBlock())
                }
            }
            return value
        }
        if (pureArgTy.IsValueType() || pureArgTy.IsGeneric() || pureArgTy.IsFunc()) {
            if (let Some(refTy) <- (argTy as RefType)) {
                return Load(refTy.GetBaseType(), value, CurrentBlock())
            }
            return value
        }
        if (pureArgTy.IsReferenceType()) {
            if (let Some(refTy) <- (argTy as RefType)) {
                let baseTy = refTy.GetBaseType()
                if (baseTy.IsRef()) {
                    return Load(baseTy, value, CurrentBlock())
                }
            }
        }
        return value
    }

    internal func CurrentBlock(): BlockId {
        return currentBlock ?? throw IllegalStateException("faithful AST2CHIR has no current block")
    }

    internal func RequireResult(expr: IrVal): IrVal {
        return expr
    }

    internal func RequireAstTy(node: AstNode): AstTy {
        let ty = ResolveType(node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for ${ASTKindName(node.astKind)}"))
        if (subst.isSome() && (let Some(call) <- (node as AstCallExpr)) &&
            (let Some(member) <- call.baseFunc.flatMap({ base => base as AstMemberAccess })) &&
            (ty is ClassThisTy || (call.resolvedFunction.flatMap({ fn => fn.GetTy() }).flatMap({ t => t as AstFuncTy })
                .map({ sig => sig.retTy is ClassThisTy }) ?? false)) && (let Some(receiver) <- member.baseExpr)) {
            return RequireAstTy(receiver)
        }
        return ty
    }

    internal func RequireBlockExpr(value: Option<AstExpr>, name: String): AstBlock {
        let expr = value ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
        return (expr as AstBlock) ?? throw IllegalStateException("faithful AST2CHIR ${name} is not a Block")
    }
}
