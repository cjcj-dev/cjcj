package cjcj::chir

import cjcj::ast.IsExternalForeign

import std.collection.*
import std.sort.*
import cjcj::utils.OverflowStrategyIndex

import cjcj::utils.{CFFI_FUNC_SUFFIX, CJC_ABORT, CJC_ASSERT, InternalError, OverflowStrategy}
import cjcj::option.{GlobalOptions, OptimizationFlag}
import cjcj::sema.{GenerateTypeMapping, IsBuiltinBinaryExpr, IsBuiltinUnaryExpr}
import cjcj::sema.Desugar.AfterTypeCheck.IsNeedRuntimeCheck
import cjcj::sema.GenericInstantiation.{GetDeclTy, GetOuterStructDecl}
import cjcj::ast.{ClassThisTy, IsInDeclWithAttribute, MonoItem, SubstitutionCacheKey}
import cjcj::ast.{ASTKind, ASTMode, TypeSubst}
import cjcj::ast.GetVarsInitializationOrderWithPositions as AstGetVarsInitializationOrderWithPositions
import cjcj::ast.GetReceiverMode
import cjcj::ast.IsInstanceConstructor as AstIsInstanceConstructor
import cjcj::ast.IsValidCFuncConstructorCall
import cjcj::ast.IsCondition as AstIsCondition
import cjcj::ast.IsCommonWithoutDefault as AstIsCommonWithoutDefault
import cjcj::ast.IsGlobalOrMember as AstIsGlobalOrMember
import cjcj::ast.BuiltInDecl
import cjcj::ast.BuiltInType
import cjcj::ast.ASTKindName
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.AssignExpr as AstAssignExpr
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.BinaryExpr as AstBinaryExpr
import cjcj::ast.Block as AstBlock
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.CallKind as AstCallKind
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.CompNodeByPos as AstCompNodeByPos
import cjcj::ast.ConstPattern as AstConstPattern
import cjcj::ast.Decl as AstDecl
import cjcj::ast.DoWhileExpr as AstDoWhileExpr
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.ExceptTypePattern as AstExceptTypePattern
import cjcj::ast.ForInExpr as AstForInExpr
import cjcj::ast.ForInKind as AstForInKind
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.FuncBody as AstFuncBody
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.IfExpr as AstIfExpr
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.JumpExpr as AstJumpExpr
import cjcj::ast.LambdaExpr as AstLambdaExpr
import cjcj::ast.LetPatternDestructor as AstLetPatternDestructor
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.MatchCase as AstMatchCase
import cjcj::ast.MainDecl as AstMainDecl
import cjcj::ast.MatchExpr as AstMatchExpr
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.NameReferenceExpr as AstNameReferenceExpr
import cjcj::ast.Node as AstNode
import cjcj::ast.ParenExpr as AstParenExpr
import cjcj::ast.RangeExpr as AstRangeExpr
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.PointerExpr as AstPointerExpr
import cjcj::ast.Position as AstPosition
import cjcj::ast.PositionStatus as AstPositionStatus
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.ReturnExpr as AstReturnExpr
import cjcj::ast.SpawnExpr as AstSpawnExpr
import cjcj::ast.SubscriptExpr as AstSubscriptExpr
import cjcj::ast.SugarKind as AstSugarKind
import cjcj::ast.TokenKind as AstTokenKind
import cjcj::ast.TokenKindLiteral as AstTokenKindLiteral
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.TypeKindInRange as AstTypeKindInRange
import cjcj::ast.TupleLit as AstTupleLit
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.TupleTy as AstTupleTy
import cjcj::ast.TryExpr as AstTryExpr
import cjcj::ast.TypePattern as AstTypePattern
import cjcj::ast.TypeConvExpr as AstTypeConvExpr
import cjcj::ast.ExclaveExpr as AstExclaveExpr
import cjcj::ast.HasLocalModifier
import cjcj::ast.ThrowExpr as AstThrowExpr
import cjcj::ast.UnaryExpr as AstUnaryExpr
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VarOrEnumPattern as AstVarOrEnumPattern
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker
import cjcj::ast.WildcardPattern as AstWildcardPattern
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
    private let scopeInfo: ArrayList<Int64>
    private var closed: Bool = false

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


private class ArenaLeftValueInfo {
    public let base: Option<IrVal>
    public let path: ArrayList<String> = ArrayList<String>()

    public init(base: Option<IrVal>, path: ArrayList<String>) {
        this.base = base
        for (item in path) {
            this.path.add(item)
        }
    }
}

private class ArenaEnumMatchInfo {
    public let indexToBodies: TreeMap<UInt64, TreeMap<UInt64, ArrayList<SecondSwitchInfo>>> =
        TreeMap<UInt64, TreeMap<UInt64, ArrayList<SecondSwitchInfo>>>()
    public let firstSwitchBlocks: TreeMap<UInt64, BlockId> = TreeMap<UInt64, BlockId>()
    public let innerDefaultInfos: TreeMap<UInt64, ArrayList<SecondSwitchInfo>> =
        TreeMap<UInt64, ArrayList<SecondSwitchInfo>>()
}

private class ArenaDanglingBlock {
    public var tb: Option<BlockId>
    public var fb: Option<BlockId>

    public init(tb!: Option<BlockId> = None, fb!: Option<BlockId> = None) {
        this.tb = tb
        this.fb = fb
    }
}

private open class ArenaTranslateCondCtrlExpr {
    public var endBlock: Option<BlockId> = None

    public init() {}
}

private class ArenaTranslateIfExpr <: ArenaTranslateCondCtrlExpr {
    public var trueBlock: Option<BlockId> = None
    public var falseBlock: Option<BlockId> = None
    public var retVal: Option<IrVal> = None
    public let e: AstIfExpr

    public init(e: AstIfExpr) {
        super()
        this.e = e
    }
}

private class ArenaTranslateWhileExpr <: ArenaTranslateCondCtrlExpr {
    public var conditionBlock: Option<BlockId> = None
    public var bodyBlock: Option<BlockId> = None
    public let e: AstWhileExpr

    public init(e: AstWhileExpr) {
        super()
        this.e = e
    }
}

private struct ArenaLoopTarget {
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
private class ArenaFinallyContext {
    let exits = ArrayList<(BlockId, BlockId, Int64)>()
}

private struct BodyIntrinsicArgs {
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
    private let builder: CHIRBuilder
    private let chirTy: CHIRType
    private let clonesOf: Option<(AstDecl) -> ArrayList<AstDecl>>
    private let globalSymbolTable: FaithfulAST2CHIRNodeMap
    private let localConstVars: ElementList
    private let localConstFuncs: ElementList
    private var astNodeSymbolTable = AST2CHIRNodeMap<BlockId>()
    private var localValSymbolTable: AST2CHIRNodeMap<IrVal> = AST2CHIRNodeMap<IrVal>()
    private let exprValueTable: HashMap<Int64, IrVal> = HashMap<Int64, IrVal>()
    private var currentBlock: Option<BlockId> = None
    private var currentFunc: Option<Function> = None
    private var currentLambda: Option<IrVal> = None
    private var currentAstFuncDecl: Option<AstFuncDecl> = None
    private var topLevelDecl: Option<AstDecl> = None
    private var lambdaCounter: UInt64 = 0u64
    private var lambdaWrapperCounter: UInt64 = 0u64
    private var delayExitSignal: Option<IrVal> = None
    private let blockGroupStack: ArrayList<GroupId> = ArrayList<GroupId>()
    private var loopTargets = AST2CHIRNodeMap<ArenaLoopTarget>()
    private let tryCatchContext: ArrayList<BlockId> = ArrayList<BlockId>()
    private let tryBodyContext: ArrayList<AstTryExpr> = ArrayList<AstTryExpr>()
    private let finallyContext: ArrayList<ArenaFinallyContext> = ArrayList<ArenaFinallyContext>()
    private let forInExprReturnMap = HashMap<ValId, IrVal>()
    private let overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>
    private let scopeInfo: ArrayList<Int64> = ArrayList<Int64>([0])
    private let opts: GlobalOptions

    private let emit: ArenaBodyBuilder
    private let mono: Option<ArenaMonoFunctions>
    private var scopeOverflow = OverflowStrategy.NA
    private let subst: Option<TypeSubst>
    private let shell: Function
    private let state: ArenaFunctionValues

    private let packageInitFunc: Option<Function>
    private let baseExceptionObjectTy: Option<Type>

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

    private func BlockCaseId(block: BlockId): Option<Int64> {
        let span = emit.body.ValueAnnotations(emit.body.ReadBlock(block).value)
        let value = ArenaAnnotationBits(emit.body, span, CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64.Max)
        return if (value == UInt64.Max) { None } else { Some(Int64(value)) }
    }
    private func Load(ty: Type, location: IrVal, block: BlockId): IrVal {
        Remember(location)
        return emit.CreateLoad(ty, location, block)
    }
    private func SetBranchSource(expr: ExprId, source: SourceExpr): Unit {
        let words = ArenaExprWords(emit.body, expr)
        words[0] = UInt64(SourceExprIndex(source))
        emit.body.SetExprPayload(expr, words)
    }
    private func IsTopLevel(decl: AstDecl): Bool { topLevelDecl == Some(decl) }
    private func RootParam(i: Int64): IrVal { state.rootParams[i] }
    private func AsLocal(value: IrVal): Option<IrVal> {
        if (ArenaValueTag(value.id) == ARENA_LOCAL) { Some(value) } else { None }
    }
    private func CopySymbolMetadata(id: ValId, symbol: Value): Unit {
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

    private func External(symbol: Value): IrVal {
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
    private func Remember(value: IrVal): IrVal {
        state.typesByValue[value.id] = value.ty
        return value
    }
    private func Param(lambda: IrVal, index: Int64): IrVal {
        let id = emit.body.IdAt(emit.body.LambdaParameters(emit.DefExpr(lambda)), UInt32(index))
        return IrVal(id, state.typesByValue[id])
    }
    private func SetGroupReturn(group: GroupId, value: IrVal): Unit {
        let row = emit.body.ReadGroup(group)
        let span = ArenaSpan(start: row.paramStart, len: row.paramLen)
        emit.body.SetGroupParameters(group, Array<ValId>(Int64(span.len), { i => emit.body.IdAt(span, UInt32(i)) }),
            returnValue: value.id)
        Remember(value)
    }
    private func GroupReturn(group: GroupId): Option<IrVal> {
        let value = emit.body.ReadGroup(group).returnValue
        if (value == ARENA_INVALID_ID) { return None }
        return IrVal(value, state.typesByValue[value])
    }
    private func FunctionOrLambdaReturn(): Option<IrVal> {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { return GroupReturn(group) }
        }
        return None
    }
    private func SetPayloadWord(value: IrVal, index: Int64, word: UInt64): Unit {
        let e = emit.DefExpr(value)
        let words = ArenaExprWords(emit.body, e)
        words[index] = word
        emit.body.SetExprPayload(e, words)
    }
    private func Part(value: IrVal, index: UInt32): GroupId {
        emit.body.IdAt(emit.body.OwnedGroups(emit.DefExpr(value)), index)
    }
    private func Entry(group: GroupId): Option<BlockId> {
        let entry = emit.body.ReadGroup(group).entry
        if (entry == ARENA_INVALID_ID) { None } else { Some(entry) }
    }
    private func TerminatorOf(block: BlockId): Option<ExprId> {
        let last = emit.body.ReadBlock(block).lastExpr
        if (last != ARENA_INVALID_ID && emit.body.IsTerminator(last)) { Some(last) } else { None }
    }
    private func Predecessors(block: BlockId): Array<BlockId> {
        Array<BlockId>(Int64(emit.PredCount(block)), { i => emit.PredAt(block, UInt32(i)) })
    }
    private func Users(value: IrVal): Array<ExprId> {
        Array<ExprId>(Int64(emit.UserCount(value)), { i => emit.UserAt(value, UInt32(i)) })
    }
    private func BodyLocation(loc: DebugLocation): DebugLocation {
        if (subst.isSome() && opts.enableCoverage) {
            return DebugLocation(loc.GetAbsPath(), loc.GetFileID(), Position(), Position())
        }
        return loc
    }
    private func SetExpressionLocation(expr: ExprId, loc: DebugLocation): Unit {
        emit.body.SetExprLocation(expr, emit.Encode(BodyLocation(loc)))
    }
    private func SetExpressionLocation(value: IrVal, loc: DebugLocation): Unit {
        SetExpressionLocation(emit.DefExpr(value), loc)
    }
    private func SetWarning(value: IrVal, loc: DebugLocation): Unit {
        ArenaSetExprAnnotation(emit.body, emit.DefExpr(value), CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, emit.Encode(BodyLocation(loc)))
    }
    private func SetSkipCheck(expr: ExprId, skip: SkipKind): Unit {
        ArenaSetExprAnnotation(emit.body, expr, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(skip)))
    }
    private func SetSkipCheck(value: IrVal, skip: SkipKind): Unit { SetSkipCheck(emit.DefExpr(value), skip) }
    private func SetBlockAnnotation(block: BlockId, kind: UInt8, bits: UInt64): Unit {
        SetValueAnnotation(emit.body.ReadBlock(block).value, kind, bits)
    }
    private func SetValueAnnotation(value: ValId, kind: UInt8, bits: UInt64): Unit {
        let span = emit.body.ValueAnnotations(value)
        let rows = ArrayList<ArenaAnnotationSlot>()
        for (i in 0..span.len) {
            let row = emit.body.ReadAnnotation(span, i)
            if (row.kind != kind) { rows.add(row) }
        }
        rows.add(ArenaAnnotationSlot(kind, bits))
        emit.body.SetValueAnnotations(value, rows.toArray())
    }
    private func SetBlockSkip(block: BlockId, skip: SkipKind): Unit {
        SetBlockAnnotation(block, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(skip)))
    }
    private func BlockLocation(block: BlockId): DebugLocation { emit.Decode(emit.body.ReadBlock(block).loc) }
    private func ValueLocation(value: IrVal): DebugLocation {
        let def = emit.DefExpr(value)
        return emit.Decode(if (def == ARENA_INVALID_ID) { emit.body.ValueLocation(value.id) } else { emit.body.ReadExpr(def).packedLoc })
    }
    private func SetBlockLocation(block: BlockId, loc: DebugLocation): Unit {
        let id = emit.body.ReadBlock(block).value
        let (low, high) = emit.body.ValueAttributes(id)
        let (name, src) = emit.body.ValueNames(id)
        emit.body.SetValueMetadata(id, ARENA_INVALID_ID, low, high, name: name, sourceName: src, loc: emit.Encode(BodyLocation(loc)))
    }
    private func AppendAttrs(id: ValId, low: UInt64, high: UInt64): Unit {
        let (a, b) = emit.body.ValueAttributes(id)
        let (name, src) = emit.body.ValueNames(id)
        emit.body.SetValueMetadata(id, emit.body.ReadValue(id).typeId, low | a, high | b, name: name, sourceName: src,
            loc: emit.body.ValueLocation(id))
    }
    private func SetSourceName(value: IrVal, name: String): Unit {
        let (low, high) = emit.body.ValueAttributes(value.id)
        emit.body.SetValueMetadata(value.id, emit.body.ReadValue(value.id).typeId, low, high,
            name: emit.body.ValueNames(value.id)[0], sourceName: emit.pool.InternString(name), loc: emit.body.ValueLocation(value.id))
    }
    private func EnableExprAttr(expr: ExprId, attr: Attribute): Unit {
        let (low, high) = emit.body.ExprAttributes(expr)
        emit.body.SetExprAttributes(expr, low | ArenaAttr(attr), high)
    }
    private func ForInMark(value: IrVal): Unit { ForInMark(emit.DefExpr(value)) }
    private func ForInMark(expr: ExprId): Unit {
        ArenaSetExprAnnotation(emit.body, expr, CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
    }
    private func Call(args!: ArrayList<IrVal> = ArrayList<IrVal>(), instTypeArgs!: ArrayList<Type> = ArrayList<Type>(),
        thisType!: Option<Type> = None): ArenaCallContext {
        ArenaCallContext(args: args.toArray(), instTypeArgs: instTypeArgs.toArray(), thisType: thisType)
    }

    private func CreateRoot(): GroupId {
        let group = emit.CreateBlockGroup()
        emit.body.SetRootGroup(group)
        for (i in 0..shell.GetNumOfParams()) {
            let param = shell.GetParam(i)
            let value = emit.CreateParameter(param.GetType().getOrThrow(), GetDebugLocation(param), group)
            state.rootParams.add(value)
            CopySymbolMetadata(value.id, param)
        }
        for (i in 0..state.rootParams.size) {
            if (let Some(helper) <- shell.GetParam(i).paramDftValFunc) {
                emit.body.SetParameterDefaultValue(state.rootParams[i].id, External(helper).id)
            }
        }
        emit.inConstFunc = shell.TestAttr(Attribute.CONST)
        return group
    }

    func BeginInitializer(unitSlot!: Bool = true): BlockId {
        let group = CreateRoot()
        blockGroupStack.add(group)
        let entry = emit.CreateBlock(group)
        emit.body.SetGroupEntry(group, entry)
        currentBlock = entry
        currentFunc = shell
        if (unitSlot) {
            let unit = builder.context.GetUnitTy()
            SetGroupReturn(group, emit.CreateAllocate(builder.context.GetRefTy(unit), unit, entry))
        }
        return entry
    }

    func FinishInitializer(): Unit {
        if (TerminatorOf(CurrentBlock()).isNone()) { emit.CreateExit(None, CurrentBlock()) }
        emit.FlattenForIn()
    }

    func LowerVariableInitializer(decl: AstDecl): Unit {
        if (let Some(variable) <- (decl as AstVarDecl)) {
            let global = External(globalSymbolTable.Get(variable))
            let expr = TranslatorAST.RequireExpr(variable.initializer, "global variable initializer")
            let value = TranslateExprArg(expr, RequireRefBaseType(global))
            CreateAndAppendWrappedStore(value, global, TranslateLocation(variable))
        } else {
            let binding = (decl as AstVarWithPatternDecl).getOrThrow()
            let expr = TranslatorAST.RequireExpr(binding.initializer, "global pattern initializer")
            FlattenVarWithPatternDecl(TranslatorAST.RequirePattern(binding.irrefutablePattern, "global pattern"),
                Some(TranslateASTNode(expr, this).getOrThrow()), isLocalPattern: false)
        }
    }

    func LowerAnnotationTarget(global: GlobalVar, expr: AstExpr): Unit {
        let value = TranslateASTNode(expr, this).getOrThrow()
        SetExpressionLocation(emit.CreateStore(value, External(global), CurrentBlock()), global.GetDebugLocation())
    }

    func GuardPackageInitializer(flag: GlobalVar): Unit {
        let boolTy = builder.context.GetBoolTy()
        let entry = CurrentBlock()
        let done = CreateBlock()
        let run = CreateBlock()
        let global = External(flag)
        emit.CreateBranch(Load(boolTy, global, entry), done, run, entry)
        emit.CreateExit(None, done)
        currentBlock = run
        MarkInitializerBlock()
        emit.CreateStore(emit.CreateConstant(boolTy, BoolLiteral(true), run), global, run)
    }

    func MarkInitializerBlock(): Unit {
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.INITIALIZER), 0)
    }

    // A specific package can extend initialization code restored from its common part.
    func ResumeInitializer(): Unit {
        let group = emit.body.RootGroup()
        blockGroupStack.add(group)
        currentFunc = shell
        currentBlock = Entry(group)
        for (block in ArenaGroupBlocks(emit.body, group)) {
            if ((emit.body.ValueAttributes(emit.body.ReadBlock(block).value)[0] & ArenaAttr(Attribute.INITIALIZER)) != 0) {
                currentBlock = block
                break
            }
        }
        if (let Some(term) <- TerminatorOf(CurrentBlock())) { emit.RemoveExpr(term) }
    }

    func Preinitialize(): Unit {
        emit.CreateIntrinsic(builder.context.GetUnitTy(), IntrinsicKind.PREINITIALIZE, [], [], CurrentBlock())
    }

    private func FindInitializerCall(fn: Function): Option<ExprId> {
        let id = emit.pool.LookupFunction(fn)
        var expr = emit.body.ReadBlock(CurrentBlock()).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaKind(emit.body, expr) == ExprKind.APPLY && emit.body.ReadValue(emit.body.Operand(expr, 0)).meta == id) {
                return expr
            }
            expr = emit.body.ReadLink(expr).next
        }
        return None
    }

    func CallInitializer(fn: Function): Unit {
        if (fn.TestAttr(Attribute.DESERIALIZED) && shell.TestAttr(Attribute.DESERIALIZED)) {
            if (let Some(expr) <- FindInitializerCall(fn)) {
                emit.body.MoveExpr(expr, CurrentBlock())
                return
            }
        }
        emit.CreateApply(fn.GetReturnType().getOrThrow(), External(fn), ArenaCallContext(), CurrentBlock())
    }

    func RemoveInitializerCall(fn: Function): Unit {
        if (let Some(expr) <- FindInitializerCall(fn)) { emit.RemoveExpr(expr) }
    }

    func InsertAnnotationInitializers(funcs: ArrayList<Function>): Unit {
        if (funcs.isEmpty()) { return }
        let block = CurrentBlock()
        var previous = emit.body.ReadBlock(block).firstExpr
        while (previous != ARENA_INVALID_ID) {
            if (ArenaKind(emit.body, previous) == ExprKind.INTRINSIC &&
                ArenaExprWords(emit.body, previous)[1] == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.PREINITIALIZE))) { break }
            previous = emit.body.ReadLink(previous).next
        }
        ArenaRequire(previous != ARENA_INVALID_ID, "package initializer has no PREINITIALIZE")
        for (fn in funcs) {
            let expr = FindInitializerCall(fn) ?? emit.DefExpr(emit.CreateApply(builder.context.GetUnitTy(),
                External(fn), ArenaCallContext(), block))
            let next = emit.body.ReadLink(previous).next
            if (next != expr) { emit.body.MoveExpr(expr, block, before: next) }
            previous = expr
        }
    }

    func StoreLiteral(global: GlobalVar, ty: Type, literal: LiteralValue): Unit {
        emit.CreateStore(emit.CreateConstant(ty, literal, CurrentBlock()), External(global), CurrentBlock())
    }

    func LowerAnnotationInstance(global: GlobalVar, expr: AstExpr): Unit {
        TranslateSubExprToLoc(expr, Some(External(global)))
    }

    func LowerAnnotationFactory(instances: ArrayList<GlobalVar>): Unit {
        let block = CurrentBlock()
        let intTy = builder.context.GetInt64Ty()
        let size = emit.CreateConstant(intTy, IntLiteral(instances.size), block)
        let objectTy = builder.context.GetRefTy(builder.context.GetObjectTy().getOrThrow())
        let raw = emit.CreateRawArrayAllocate(builder.context.GetRefTy(builder.context.GetRawArrayTy(objectTy)),
            objectTy, size, block)
        let generic = builder.GetStructType("std.core", "Array").getOrThrow()
        let table = HashMap<Int64, Type>([(generic.GetGenericArgs()[0].objectId, objectTy)])
        let arrayTy = ReplaceRawGenericArgType(generic, table, builder)
        let address = builder.context.GetRefTy(arrayTy)
        let result = emit.CreateAllocate(address, arrayTy, block)
        var constructor: Option<Function> = None
        for (method in generic.GetStructDef().GetMethods()) {
            if (method.IsConstructor() && method.GetNumOfParams() == 4) {
                constructor = method
                break
            }
        }
        let initFn = constructor.getOrThrow()
        let zero = emit.CreateConstant(intTy, IntLiteral(0), block)
        emit.CreateApply(ReplaceRawGenericArgType(initFn.GetReturnType().getOrThrow(), table, builder),
            External(initFn), ArenaCallContext(args: [result, raw, zero, size], thisType: address), block)
        for (i in 0..instances.size) {
            let global = External(instances[i])
            let value = Load(RequireRefBaseType(global), global, block)
            emit.CreateStoreElementRef(emit.CreateClassStaticCast(objectTy, value, block), raw, [UInt64(i)], block)
        }
        SetGroupReturn(emit.body.RootGroup(), result)
    }

    func LowerMemberInitializer(decl: AstDecl): Unit {
        let receiver = RootParam(0)
        let entry = CurrentBlock()
        emit.CreateDebug(builder.context.GetUnitTy(), receiver, "this", entry)
        currentBlock = CreateBlock()
        emit.CreateGoTo(CurrentBlock(), entry)
        if (let Some(field) <- (decl as AstVarDecl)) {
            SetSymbolTable(field.outerDecl.getOrThrow(), receiver)
            let value = TranslateExprArg(field.initializer.getOrThrow())
            let ty = shell.GetReturnType().getOrThrow()
            let slot = emit.CreateAllocate(builder.context.GetRefTy(ty), ty, CurrentBlock())
            let loc = TranslateLocationWithoutScope(builder.context, field.begin, field.end)
            SetExpressionLocation(slot, loc)
            SetGroupReturn(emit.body.RootGroup(), slot)
            SetExpressionLocation(emit.CreateStore(value, slot, CurrentBlock()), loc)
            return
        }
        SetSymbolTable(decl, receiver)
        let members = HashMap<String, MemberVarInfo>()
        for (member in chirTy.GetGlobalNominalCache(decl).GetDirectInstanceVars()) { members[member.name] = member }
        let offset = TranslatorAST.GetSuperInstanceVarSize(receiver.ty)
        for (item in AstGetVarsInitializationOrderWithPositions(decl)) {
            let field = item.decl.getOrThrow()
            let initFn = members[field.identifier.Val()].initializerFunc ?? continue
            let loc = TranslateLocation(field)
            let value = emit.CreateApply(initFn.GetReturnType().getOrThrow(), External(initFn),
                ArenaCallContext(args: [receiver], thisType: receiver.ty), CurrentBlock())
            SetExpressionLocation(value, loc)
            let path = ArrayList<UInt64>([offset + item.fieldPosition])
            let ty = (receiver.ty.StripAllRefs() as CustomType).getOrThrow().GetInstMemberTypeByPath(path, builder)
            let cast = if (refEq(value.ty, ty)) { value } else { TypeCastOrBoxIfNeeded(value, ty, loc) }
            SetExpressionLocation(emit.CreateStoreElementRef(cast, receiver, path.toArray(), CurrentBlock()), loc)
        }
    }

    func Lower(decl: AstDecl): Bool {
        topLevelDecl = decl
        CreateRoot()
        let _ = TranslateASTNode(decl, this)
        if (emit.body.BlockCount() == 0) { return shell.GetBody().isSome() }
        emit.FlattenForIn()
        return true
    }

    private func Copy(mapping: Option<TypeSubst>): Translator {
        let result = Translator(builder, chirTy, globalSymbolTable, emit, shell, opts, localConstVars, localConstFuncs,
            clonesOf, overrideSrcFuncResolver, packageInitFunc, baseExceptionObjectTy, state, mono, mapping)
        result.scopeOverflow = scopeOverflow
        return result
    }

    private func CopyForFork(): Translator {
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

    private func Visit(node: AstNode): Option<IrVal> {
        if (state.isComputingAnnos && node.astKind == ASTKind.IF_AVAILABLE_EXPR) {
            return None
        }
        CJC_ASSERT(false)
        return None
    }

    private func DesugaredNode(node: AstNode): AstNode {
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

    private var resolvedTypes: Option<HashMap<Int64, AstTy>> = None

    private func ResolveType(ty: AstTy): AstTy {
        if (!ty.MayNeedInstantiation()) { return ty }
        let mapping = subst ?? return ty
        if (mapping.IsEmpty()) { return ty }
        let cache = resolvedTypes ?? HashMap<Int64, AstTy>()
        if (let Some(value) <- cache.get(ty.objectId)) { return value }
        let value = mono.getOrThrow().manager.GetInstantiatedTy(ty, mapping)
        cache[ty.objectId] = value
        resolvedTypes = cache
        return value
    }

    private func TranslateType(ty: AstTy): Type { chirTy.TranslateType(ResolveType(ty)) }

    private func TranslateType(ty: AstTy, mode: ASTMode): Type { chirTy.TranslateType(ResolveType(ty), mode) }

    private func TranslateType(node: AstNode): Type {
        chirTy.TranslateResolvedType(node, RequireAstTy(node))
    }

    public func Visit(funcDecl: AstFuncDecl): Option<IrVal> {
        if (funcDecl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ABSTRACT, AstAttribute.ENUM_CONSTRUCTOR) ||
            IsExternalForeign(funcDecl)) {
            return None
        }
        if (AstIsCommonWithoutDefault(funcDecl)) {
            return None
        }
        let isLifted = localConstFuncs.HasElement(funcDecl)
        if (isLifted && !IsTopLevel(funcDecl)) {
            return None
        }
        let isLocal = if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
            !AstIsGlobalOrMember(ownerFunc)
        } else {
            !AstIsGlobalOrMember(funcDecl)
        }
        if (isLocal && !isLifted && !(IsTopLevel(funcDecl) && subst.isSome() && funcDecl.isConst)) {
            if (let Some(registry) <- mono) {
                for (item in registry.catalog.FindByGenericDecl(funcDecl) where registry.IsNestedLambda(item)) {
                    if (!registry.MatchesLexicalScope(item, subst)) { continue }
                    let lowered = TranslateNestedFunc(funcDecl, item: item) ?? continue
                    if (!funcDecl.TestAttr(AstAttribute.GENERIC)) { return lowered }
                }
            }
            return TranslateNestedFunc(funcDecl)
        }
        let fn = shell
        if (let None <- funcDecl.funcBody) {
            return None
        }
        if (funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            if (let Some(funcBody) <- funcDecl.funcBody) {
                if (let None <- funcBody.body) {
                    return None
                }
            }
        }

        let body = emit.body.RootGroup()
        blockGroupStack.add(body)
        let savedAstFuncDecl = currentAstFuncDecl
        let savedDelayExitSignal = delayExitSignal
        delayExitSignal = None
        currentFunc = fn
        currentAstFuncDecl = funcDecl
        scopeOverflow = funcDecl.overflowStrategy
        let savedBlock = currentBlock
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        if (TranslatorAST.NeedCreateDebugForFirstParam(fn)) {
            emit.CreateDebug(builder.context.GetUnitTy(), RootParam(0), "this", entry)
        }
        BindingFuncParam(funcDecl, fn, entry)
        if (let Some(returnType) <- fn.GetReturnType()) {
            if (!returnType.IsVoid()) {
                let retValue = emit.CreateAllocate(builder.context.GetRefTy(returnType), returnType, entry)
                let returnSlot = retValue
                SetGroupReturn(body, returnSlot)
                if (ConstructorReturnsReceiver(fn)) {
                    emit.CreateStore(RootParam(0), returnSlot, entry)
                }
            }
        }
        currentBlock = entry
        if (let Some(funcBody) <- funcDecl.funcBody) {
            if (let Some(astBody) <- funcBody.body) {
                TranslateConstructorDefaultFieldInitializers(funcDecl, funcBody)
                let lastBlock = CurrentBlock()
                let result = Translator.TranslateASTNode(astBody, this)
                if (TerminatorOf(lastBlock).isNone()) {
                    emit.CreateGoTo(GetBlockByAST(astBody), lastBlock)
                }
                if (TerminatorOf(CurrentBlock()).isNone()) {
                    EmitImplicitFunctionExit(fn, result)
                }
            } else if (TerminatorOf(CurrentBlock()).isNone()) {
                emit.CreateExit(None, CurrentBlock())
            }
        }
        EmitObjectInitReturn(fn, body)
        currentBlock = savedBlock
        delayExitSignal = savedDelayExitSignal
        currentFunc = None
        currentAstFuncDecl = savedAstFuncDecl
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return None
    }

    private func EmitObjectInitReturn(fn: Function, body: GroupId): Unit {
        if (!ConstructorReturnsReceiver(fn)) {
            return
        }
        let owner = match (fn.GetParentCustomTypeDef()) {
            case Some(value) => value
            case None => return
        }
        if (owner.GetPackageName() != "std.core" || owner.GetSrcCodeIdentifier() != "Object") {
            return
        }
        for (block in ArenaGroupBlocks(emit.body, body)) {
            if (let Some(exit) <- TerminatorOf(block)) {
                if (ArenaKind(emit.body, exit) == ExprKind.EXIT) {
                    let receiverType = fn.GetReturnType().getOrThrow()
                    let receiverSlot = GroupReturn(emit.body.RootGroup()).getOrThrow()
                    let receiver = emit.InsertBefore(exit, ExprKind.LOAD, receiverType, [receiverSlot])
                    let registration = emit.InsertBefore(exit, ExprKind.INTRINSIC, receiverType, [receiver],
                        payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.REGISTER_FINALIZER))])
                    emit.InsertBefore(exit, ExprKind.STORE, builder.context.GetUnitTy(), [registration, receiverSlot])
                }
            }
        }
    }

    private func TranslateConstructorDefaultFieldInitializers(funcDecl: AstFuncDecl, funcBody: AstFuncBody): Unit {
        if (!AstIsInstanceConstructor(funcDecl)) {
            return
        }
        let owner = match (funcDecl.outerDecl) {
            case Some(value) => value
            case None => return
        }
        let thisVar = RootParam(0)
        SetSymbolTable(owner, thisVar)
        if (TranslatorAST.HasDelegatedThisCall(funcBody)) {
            return
        }
        if (owner.TestAnyAttr(AstAttribute.COMMON, AstAttribute.SPECIFIC)) {
            let typeDef = chirTy.GetGlobalNominalCache(owner)
            let varInitFunc = typeDef.GetVarInitializationFunc().getOrThrow()
            let args = ArrayList<IrVal>()
            args.add(thisVar)
            emit.CreateApply(varInitFunc.GetReturnType().getOrThrow(), External(varInitFunc),
                Call(args: args, thisType: thisVar.ty), CurrentBlock())
            return
        }
        if (owner.astKind != ASTKind.CLASS_DECL && owner.astKind != ASTKind.STRUCT_DECL) {
            return
        }
        var fieldOffset = TranslatorAST.GetSuperInstanceVarSize(thisVar.ty)
        for (member in owner.GetMemberDeclPtrs()) {
            if (member.astKind != ASTKind.VAR_DECL || member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            let varDecl = TranslatorAST.RequireNodeAsVarDecl(member)
            if (let Some(initializer) <- varDecl.initializer) {
                let initValue = TranslateExprArg(initializer)
                let loc = TranslateLocation(member)
                let path = ArrayList<UInt64>()
                path.add(fieldOffset)
                let pureCurObjType = (thisVar.ty as RefType).getOrThrow().GetBaseType()
                CJC_ASSERT(!pureCurObjType.IsRef() && pureCurObjType.IsNominal())
                let memberTy = (pureCurObjType as CustomType).getOrThrow()
                    .GetInstMemberTypeByPath(path, builder)
                let storedValue = if (refEq(initValue.ty, memberTy)) {
                    initValue
                } else {
                    TypeCastOrBoxIfNeeded(initValue, memberTy, loc)
                }
                let store = emit.CreateStoreElementRef(storedValue, GetCurrentThisObject(), path.toArray(), CurrentBlock())
                SetExpressionLocation(store, loc)
            }
            fieldOffset++
        }
    }

    public func Visit(mainDecl: AstMainDecl): Option<IrVal> {
        let fn = shell
        let funcBody = match (mainDecl.funcBody) {
            case Some(value) => value
            case None =>
                if (let Some(desugared) <- mainDecl.GetDesugarDecl()) {
                    match (desugared.funcBody) {
                        case Some(value) => value
                        case None => return None
                    }
                } else {
                    return None
                }
        }
        let body = emit.body.RootGroup()
        blockGroupStack.add(body)
        let savedAstFuncDecl = currentAstFuncDecl
        let savedDelayExitSignal = delayExitSignal
        delayExitSignal = None
        currentFunc = fn
        currentAstFuncDecl = None
        let savedBlock = currentBlock
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        currentBlock = entry
        if (let Some(astBody) <- funcBody.body) {
            let result = Translator.TranslateASTNode(astBody, this)
            if (TerminatorOf(entry).isNone()) {
                emit.CreateGoTo(GetBlockByAST(astBody), entry)
            }
            if (TerminatorOf(CurrentBlock()).isNone()) {
                EmitImplicitFunctionExit(fn, result)
            }
        } else if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
        currentBlock = savedBlock
        delayExitSignal = savedDelayExitSignal
        currentFunc = None
        currentAstFuncDecl = savedAstFuncDecl
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return None
    }

    public func Visit(varDecl: AstVarDecl): Option<IrVal> {
        if (currentBlock.isNone()) {
            return globalSymbolTable.TryGet(varDecl).map({ value => External(value) })
        }
        if (localConstVars.HasElement(varDecl)) {
            return None
        }
        let initializer = varDecl.initializer
        var leftValue = TranslateLeftValueOfVarDecl(varDecl, initializer.isNone(), true)
        if (let Some(initializerExpr) <- initializer) {
            let oldCompileTimeValueMark = emit.inConstFunc
            emit.inConstFunc = oldCompileTimeValueMark || varDecl.isConst
            let initNode = TranslateExprArg(initializerExpr)
            emit.inConstFunc = oldCompileTimeValueMark
            leftValue = Some(StoreRValueToLValue(varDecl, initNode, leftValue))
        }
        let finalLeftValue = leftValue ??
            throw IllegalStateException("faithful AST2CHIR VarDecl has no left value: ${varDecl.identifier.Val()}")
        SetSymbolTable(varDecl, finalLeftValue)
        return Some(finalLeftValue)
    }

    private func TranslateLeftValueOfVarDecl(decl: AstVarDecl, rValueIsEmpty: Bool, isLocalVar: Bool): Option<IrVal> {
        var leftValue: Option<IrVal> = None
        let varPos = TranslateLocation(decl)
        let leftType = TranslateType(decl)
        if (isLocalVar) {
            if (ShouldCreateAlloc(decl, opts, rValueIsEmpty)) {
                let allocate = emit.CreateAllocate(builder.context.GetRefTy(leftType), leftType, CurrentBlock())
                SetExpressionLocation(allocate, varPos)
                let allocatedValue = allocate
                leftValue = Some(allocatedValue)
                if (!decl.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                    SetSourceName(allocatedValue, decl.identifier.Val())
                    let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), allocatedValue,
                        decl.identifier.Val(), CurrentBlock())
                    SetExpressionLocation(debugInfo, varPos)
                    SetWarning(debugInfo, GetDeclLoc(builder.context, decl))
                }
                let bits = BuildVarDeclAttr(decl).GetBits()
                AppendAttrs(allocatedValue.id, bits.GetRawAttrs(), bits.GetHiAttrs())
            }
        } else {
            let symbol = GetSymbolTable(decl)
            let bits = BuildVarDeclAttr(decl).GetBits()
                AppendAttrs(symbol.id, bits.GetRawAttrs(), bits.GetHiAttrs())
            leftValue = Some(symbol)
        }
        return leftValue
    }

    private func StoreRValueToLValue(decl: AstVarDecl, rVal: IrVal, lVal: Option<IrVal>): IrVal {
        let leftType = TranslateType(decl)
        let varPos = TranslateLocation(decl)
        if (let Some(leftValue) <- lVal) {
            CreateAndAppendWrappedStore(rVal, leftValue, varPos)
            return leftValue
        }
        let warnPos = GetDeclLoc(builder.context, decl)
        let castedValue = TypeCastOrBoxIfNeeded(rVal, leftType, varPos)
        if (!decl.TestAttr(AstAttribute.IMPLICIT_ADD) && !decl.isConst) {
            let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), castedValue,
                decl.identifier.Val(), CurrentBlock())
            SetExpressionLocation(debugInfo, varPos)
            SetWarning(debugInfo, warnPos)
            AppendAttrs(debugInfo.id, ArenaAttr(Attribute.READONLY), 0)
        }
        return castedValue
    }


    // C++: TranslateBlock.cpp:39-59 CollectBlockBodyNodes.
    private func CollectBlockBodyNodes(block: AstBlock): ArrayList<AstNode> {
        let nodes = ArrayList<AstNode>()
        for (body in block.body) {
            if (let Some(funcDecl) <- (body as AstFuncDecl)) {
                if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
                    if (let Some(lookup) <- clonesOf) {
                        TranslatorAST.CollectInstantiatedFuncNodes(nodes, funcDecl, lookup)
                    }
                    nodes.add(funcDecl)
                    continue
                }
            }
            nodes.add(body)
        }
        return nodes
    }

    public func Visit(block: AstBlock): Option<IrVal> {
        let chirBlock = CreateBlock()
        astNodeSymbolTable.Set(block, chirBlock)
        currentBlock = chirBlock
        let nodes = CollectBlockBodyNodes(block)
        if (nodes.isEmpty()) {
            return None
        }
        var idx: Int64 = 0
        while (idx + 1 < nodes.size) {
            TranslateSubExprToDiscarded(nodes[idx])
            idx++
        }
        return TranslateSubExprAsValue(nodes[idx])
    }

    public func Visit(expr: AstLitConstExpr): Option<IrVal> {
        let resultTy = TranslateType(expr)
        if (resultTy.IsUnit()) {
            return None
        }
        let literal = TranslateLitConstant(expr)
        let constant = emit.CreateConstant(resultTy, literal, CurrentBlock())
        SetExpressionLocation(constant, TranslateLocation(expr))
        return constant
    }

    public func Visit(expr: AstRefExpr): Option<IrVal> {
        if (let Some(value) <- TryGetExprValue(expr)) {
            return value
        }
        if (expr.isThis || expr.isSuper) {
            return TranslateThisOrSuperRef(expr)
        }
        if (let Some(target) <- expr.ref.target) {
            if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
                return TranslateEnumMemberVarRef(expr).base
            }
            if (target.astKind == ASTKind.FUNC_DECL) {
                return TranslateFuncRef(expr)
            }
            if (let Some(varDecl) <- (target as AstVarDecl)) {
                if (TranslatorAST.IsInstanceMember(varDecl)) {
                    let leftValueInfo = TranslateInstanceFieldRefAsLeftValue(varDecl)
                    // C++ TranslateVarRef creates the member read at the RefExpr location.
                    return LoadLeftValue(leftValueInfo, TranslateType(expr),
                        loc: TranslateLocation(expr))
                }
            }
            let value = GetSymbolTable(target)
            return GetDerefedValue(value, TranslateLocation(expr))
        }
        throw IllegalStateException("faithful AST2CHIR RefExpr has no Sema target: ${expr.ref.identifier.Val()}")
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:332-348.
    private func TranslateMemberFuncRef(refExpr: AstRefExpr): IrVal {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.FUNC_DECL)
        var thisObj: Option<IrVal> = None
        if (!target.TestAttr(AstAttribute.STATIC)) {
            thisObj = Some(GetImplicitThisParam())
        }
        let targetFuncDecl = ResolvedMethod(refExpr, (target as AstFuncDecl).getOrThrow())
        let instFuncType = GetInstCalleeInfoFromRefExpr(refExpr, targetFuncDecl)
        if (!instFuncType.isVirtualFuncCall && target.TestAttr(AstAttribute.STATIC)) {
            if (let Some(fn) <- Specialization(refExpr, targetFuncDecl, None)) { return fn }
            let targetFunc = GetSymbolTable(targetFuncDecl)
            return TranslateGlobalOrLocalFuncRef(refExpr, targetFunc)
        } else {
            return WrapMemberMethodByLambda(targetFuncDecl, instFuncType, thisObj, ref: refExpr)
        }
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:350-421.
    private func TranslateGlobalOrLocalFuncRef(refExpr: AstRefExpr, originalFunc: IrVal): IrVal {
        let decl = refExpr.GetTarget().flatMap({ target => globalSymbolTable.TryGet(target) }).flatMap({ v => v as Function })
        let outerDeclaredTypes = if (let Some(fn) <- decl) { GetOutDefDeclaredTypes(fn) } else { LocalDeclaredTypes(originalFunc) }
        if (let Some(originalFunction) <- decl) {
            if (originalFunction.IsMemberFunc()) {
                if (let Some(currentFunction) <- currentFunc) {
                    if (currentFunction.GetParentCustomTypeDef().isSome()) {
                        let originCustomDef = originalFunction.GetParentCustomTypeDef().getOrThrow()
                        let parentFuncCustomDef = currentFunction.GetParentCustomTypeDef().getOrThrow()
                        if (originCustomDef != parentFuncCustomDef) {
                            let instMap = HashMap<Int64, (GenericType, Type)>()
                            GetInstMapFromCustomDefAndParent(parentFuncCustomDef, instMap, builder)
                            var idx: Int64 = 0
                            while (idx < originCustomDef.GetGenericTypeParams().size) {
                                if (outerDeclaredTypes[idx].IsGeneric()) {
                                    let genericType = (outerDeclaredTypes[idx] as GenericType).getOrThrow()
                                    if (let Some(found) <- instMap.get(genericType.objectId)) {
                                        outerDeclaredTypes[idx] = found[1]
                                    }
                                }
                                idx++
                            }
                        }
                    }
                }
            }
        }

        let instArgs = ArrayList<Type>()
        CJC_ASSERT(outerDeclaredTypes.size >= refExpr.instTys.size)
        var idx: Int64 = 0
        while (idx < outerDeclaredTypes.size - refExpr.instTys.size) {
            instArgs.add(outerDeclaredTypes[idx])
            idx++
        }
        for (ty in refExpr.instTys) {
            instArgs.add(TranslateType(ty))
        }
        if (instArgs.isEmpty()) {
            return originalFunc
        }
        let getInstantiateValue = emit.CreateGetInstantiateValue(
            TranslateType(refExpr), originalFunc, instArgs.toArray(), CurrentBlock())
        SetExpressionLocation(getInstantiateValue, TranslateLocation(refExpr))
        return getInstantiateValue
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:423-438.
    private func TranslateFuncRef(refExpr: AstRefExpr): IrVal {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.FUNC_DECL)
        let _ = TranslateLocation(refExpr)
        if (let Some(outerDecl) <- target.outerDecl) {
            if (outerDecl.IsNominalDecl()) {
                return TranslateMemberFuncRef(refExpr)
            }
        }
        if (let Some(fn) <- Specialization(refExpr, (target as AstFuncDecl).getOrThrow(), None)) { return fn }
        let targetFunc = GetSymbolTable(target)
        return TranslateGlobalOrLocalFuncRef(refExpr, targetFunc)
    }

    public func Visit(expr: AstReturnExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let retExpr = TranslatorAST.RequireExpr(expr.expr, "return expression")
        let value = TranslateExprArg(retExpr)
        StoreReturnExprValueIfNeeded(expr, value)
        if (!finallyContext.isEmpty()) {
            let resume = CreateBlock()
            RouteControlExit(CurrentBlock(), resume, 0)
            currentBlock = resume
        }
        // A finally clause can replace this return, including by entering another loop.
        // Set its unwind signal only on the path that actually resumes the return.
        UpdateDelayExitSignalForReturnIfNeeded()
        let terminator = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(terminator, loc)
        if (expr.TestAttr(AstAttribute.COMPILER_ADD)) { SetSkipCheck(terminator, SkipKind.SKIP_DCE_WARNING) }
        currentBlock = CreateBlock()
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    public func Visit(expr: AstBinaryExpr): Option<IrVal> {
        if (!expr.TestAttr(AstAttribute.SIDE_EFFECT)) {
            return ProcessBinaryExpr(expr)
        }
        if (let Some(binaryRightExpr) <- expr.rightExpr) {
            let rightBinaryExpr = (binaryRightExpr as AstBinaryExpr) ?? return ProcessBinaryExpr(expr)
            var subscriptExpr: Option<AstSubscriptExpr> = None
            if (let Some(rightBinaryLeftExpr) <- rightBinaryExpr.leftExpr) {
                if (let Some(leftSubscriptExpr) <- (rightBinaryLeftExpr as AstSubscriptExpr)) {
                    subscriptExpr = Some(leftSubscriptExpr)
                }
            }
            if (subscriptExpr.isNone()) {
                if (let Some(rightBinaryRightExpr) <- rightBinaryExpr.rightExpr) {
                    if (let Some(rightSubscriptExpr) <- (rightBinaryRightExpr as AstSubscriptExpr)) {
                        subscriptExpr = Some(rightSubscriptExpr)
                    }
                }
            }
            if (let Some(subscript) <- subscriptExpr) {
                let baseExpr = TranslatorAST.RequireExpr(subscript.baseExpr, "side-effect subscript base")
                if (let Some(mapExpr) <- TranslatorAST.GetMapExpr(baseExpr)) {
                    if (TryGetExprValue(mapExpr).isNone()) {
                        let chirNode = TranslateExprArg(baseExpr)
                        SetExprValue(mapExpr, chirNode)
                    }
                }
            }
        }
        return ProcessBinaryExpr(expr)
    }

    private func ProcessBinaryExpr(expr: AstBinaryExpr): Option<IrVal> {
        EmitBinary(expr, expr.op, TranslatorAST.RequireExpr(expr.leftExpr, "binary lhs"),
            TranslatorAST.RequireExpr(expr.rightExpr, "binary rhs"), GetOperatorLoc(expr))
    }

    private func EffectiveOverflow(expr: AstExpr): OverflowStrategy {
        if (subst.isNone() || expr.overflowStrategy != OverflowStrategy.NA) { return expr.overflowStrategy }
        return if (scopeOverflow != OverflowStrategy.NA) { scopeOverflow } else { opts.overflowStrategy }
    }

    private func EmitBinary(expr: AstExpr, op: AstTokenKind, leftExpr: AstExpr, rightExpr: AstExpr,
        operatorLoc: DebugLocation): Option<IrVal> {
        let resultTy = TranslateType(expr)
        let loc = TranslateLocation(expr)
        let binaryKind = TranslatorAST.ToCHIRBinaryOp(op)
        let lhs = TranslateExprArg(leftExpr)
        if (binaryKind == ExprKind.AND) {
            return TransShortCircuitAnd(lhs, rightExpr, loc, expr.TestAttr(AstAttribute.COMPILER_ADD))
        }
        if (binaryKind == ExprKind.OR) {
            return TransShortCircuitOr(lhs, rightExpr, loc, expr.TestAttr(AstAttribute.COMPILER_ADD))
        }
        let rhs = TranslateExprArg(rightExpr)
        let mayHaveException = TranslatorAST.OperatorMayThrow(op, EffectiveOverflow(expr), resultTy)
        let locForWarning = if (RequireAstTy(leftExpr).IsNothing()) {
            TranslateLocation(rightExpr)
        } else {
            operatorLoc
        }
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let binary = emit.CreateTryBinaryExpression(resultTy, binaryKind, lhs, rhs, successBlock,
                errorBlock, CurrentBlock())

            emit.body.SetExprPayload(emit.DefExpr(binary), [UInt64(OverflowStrategyIndex(EffectiveOverflow(expr)))])
            SetExpressionLocation(binary, loc)
            SetWarning(binary, locForWarning)
            currentBlock = successBlock
            return binary
        }
        let binary = emit.CreateBinaryExpression(binaryKind, resultTy, lhs, rhs, CurrentBlock(),
            overflowStrategy: EffectiveOverflow(expr))
        SetExpressionLocation(binary, loc)
        SetWarning(binary, locForWarning)
        return binary
    }

    public func Visit(expr: AstUnaryExpr): Option<IrVal> {
        EmitUnary(expr, expr.op, TranslatorAST.RequireExpr(expr.expr, "unary operand"), GetOperatorLoc(expr))
    }

    private func EmitUnary(expr: AstExpr, op: AstTokenKind, operandExpr: AstExpr,
        operatorLoc: DebugLocation): Option<IrVal> {
        let astTy = RequireAstTy(expr)
        let resultTy = TranslateType(expr)
        let kind = if (op == AstTokenKind.NOT) {
            if (astTy.IsBoolean()) { ExprKind.NOT } else { ExprKind.BITNOT }
        } else if (op == AstTokenKind.SUB) {
            ExprKind.NEG
        } else {
            CJC_ASSERT(false)
            ExprKind.INVALID
        }
        let operand = TranslateExprArg(operandExpr)
        let loc = TranslateLocation(expr)
        let overflowStrategy = EffectiveOverflow(expr)
        let mayHaveException = TranslatorAST.OperatorMayThrow(op, EffectiveOverflow(expr), resultTy)
        let locForWarning = operatorLoc
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let unary = emit.CreateTryUnaryExpression(resultTy, kind, operand, successBlock,
                errorBlock, CurrentBlock())

            emit.body.SetExprPayload(emit.DefExpr(unary), [UInt64(OverflowStrategyIndex(overflowStrategy))])
            SetExpressionLocation(unary, loc)
            SetWarning(unary, locForWarning)
            currentBlock = successBlock
            return unary
        }
        let unary = emit.CreateUnaryExpression(kind, resultTy, operand, CurrentBlock(),
            overflowStrategy: overflowStrategy)
        SetExpressionLocation(unary, loc)
        SetWarning(unary, locForWarning)
        return unary
    }

    public func Visit(expr: AstParenExpr): Option<IrVal> {
        return Some(TranslateExprArg(TranslatorAST.RequireExpr(expr.expr, "parenthesized expression")))
    }

    public func Visit(expr: AstPointerExpr): Option<IrVal> {
        let resultTy = TranslateType(expr)
        var intrinsicKind = IntrinsicKind.CPOINTER_INIT0
        let args = ArrayList<IrVal>()
        if (let Some(arg) <- expr.arg) {
            intrinsicKind = IntrinsicKind.CPOINTER_INIT1
            var argValue: IrVal
            if (arg.withInout) {
                let argExpr = TranslatorAST.RequireFuncArgExpr(arg, "pointer argument")
                let argLeftValInfo = TranslateExprAsLeftValue(argExpr)
                argValue = argLeftValInfo.base.getOrThrow()
                if (!argLeftValInfo.path.isEmpty()) {
                    let argValueTy = argValue.ty
                    let lhsCustomType = (argValueTy.StripAllRefs() as CustomType).getOrThrow()
                    if (argValueTy.IsRef()) {
                        argValue = CreateGetElementRefWithPath(TranslateLocation(expr), argValue,
                            argLeftValInfo.path, CurrentBlock(), lhsCustomType)
                    } else {
                        let memberType = GetInstMemberTypeByName(lhsCustomType, argLeftValInfo.path, builder)
                        let getMember = emit.CreateFieldByName(memberType, argValue, argLeftValInfo.path.toArray(),
                            CurrentBlock())
                        SetExpressionLocation(getMember, TranslateLocation(expr))
                        argValue = getMember
                    }
                }
                let inoutArgs = ArrayList<IrVal>()
                inoutArgs.add(argValue)
                let createdIntrinsic1914 = emit.CreateIntrinsic(TranslateType(arg),IntrinsicKind.INOUT_PARAM, inoutArgs.toArray(), [], CurrentBlock())
                argValue = createdIntrinsic1914
            } else {
                argValue = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(arg, "pointer argument"))
            }
            args.add(GenerateLoadIfNeccessary(argValue, arg.withInout))
        }
        return emit.CreateIntrinsic(resultTy,intrinsicKind, args.toArray(), [],
            CurrentBlock())
    }

    public func Visit(expr: AstSpawnExpr): Option<IrVal> {
        let futureDecl = expr.futureObj ??
            throw IllegalStateException("faithful AST2CHIR SpawnExpr has no desugared future object")
        let futureInit = TranslatorAST.RequireExpr(futureDecl.initializer, "spawn future initializer")
        let futureObj = Translator.TranslateASTNode(futureInit, this) ??
            throw IllegalStateException("faithful AST2CHIR spawn future initializer produced no value")
        var spawnArg: Option<IrVal> = None
        if (let Some(arg) <- expr.arg) {
            if (let Some(desugar) <- arg.desugarExpr) {
                spawnArg = Translator.TranslateASTNode(desugar, this)
            }
        }
        CreateSpawnMaybeWithException(TranslateType(expr), futureObj, spawnArg)
        return futureObj
    }

    private func ResolvedMethod(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl): AstFuncDecl {
        if ((let Some(site) <- ref) && (let Some(registry) <- mono)) {
            return registry.catalog.FindResolvedMethod(site, subst ?? TypeSubst()) ?? target
        }
        return target
    }

    private func OutsideCollection(registry: ArenaMonoFunctions): Bool {
        let fn = currentAstFuncDecl ?? return false
        // CHIR also emits reusable templates and frozen imported bodies outside the GI worklist.
        return subst.isNone() && (IsInDeclWithAttribute(fn, AstAttribute.GENERIC) ||
            (fn.TestAttr(AstAttribute.IMPORTED) && !registry.catalog.usedSrcImportedDecls.contains(fn)))
    }

    private func ConcreteItem(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl, result: Option<AstTy>): Option<MonoItem> {
        let registry = mono ?? return None
        if ((let Some(site) <- ref) && (let Some(item) <- registry.catalog.FindCallee(site, subst ?? TypeSubst())) &&
            item.genericDecl == target) { return item }
        let mapping = registry.ConcreteBindings(ref, target, result, subst) ?? return None
        if (let Some(item) <- registry.FindItem(target, mapping)) { return item }
        if (!registry.policy.RequireInstantiation(target) ||
            registry.policy.IsDeferredLocalFrozenMember(target)) { return None }
        if ((let Some(owner) <- target.outerDecl) && owner.IsNominalDecl() && owner.GetGeneric().isSome() &&
            !registry.policy.RequireInstantiation(owner)) { return None }
        if (OutsideCollection(registry)) { return None }
        throw IllegalStateException("missing catalog specialization of " + target.identifier.Val() +
            " from " + shell.GetIdentifierWithoutPrefix())
    }

    private func MonoValue(item: MonoItem): IrVal {
        let registry = mono.getOrThrow()
        if (registry.IsNestedLambda(item)) { return state.localInstances[item.mangledName] }
        return External(registry.Shell(item))
    }

    private func Specialization(ref: Option<AstNameReferenceExpr>, target: AstFuncDecl, result: Option<AstTy>): Option<IrVal> {
        ConcreteItem(ref, target, result).map({ item => MonoValue(item) })
    }

    private func Specialization(call: AstCallExpr, target: AstFuncDecl): Option<IrVal> {
        Specialization(call.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), target, call.GetTy())
    }

    private func ArrayCallee(expr: AstExpr, target: AstFuncDecl): (IrVal, Bool) {
        if ((let Some(registry) <- mono) && target.TestAttr(AstAttribute.GENERIC) &&
            registry.policy.RequireInstantiation(target)) {
            let args = ArrayList<AstTy>()
            for (arg in RequireAstTy(expr).typeArgs) {
                let ty = ResolveType(arg)
                if (ty.HasGeneric()) { return (GetSymbolTable(target), false) }
                args.add(ty)
            }
            if (let Some(fn) <- registry.Find(target, GenerateTypeMapping(target, args))) {
                return (External(fn), true)
            }
            if (!OutsideCollection(registry)) {
                throw IllegalStateException("missing catalog specialization of " + target.identifier.Val())
            }
        }
        return (GetSymbolTable(target), false)
    }

    private func ProcessCallExpr(expr: AstCallExpr): Option<IrVal> {
        if (subst.isSome() && (let Some(target) <- expr.resolvedFunction) &&
            (let Some(member) <- expr.baseFunc.flatMap({ base => base as AstMemberAccess })) &&
            (let Some(receiver) <- member.baseExpr)) {
            let op = target.op
            let ty = RequireAstTy(receiver)
            if (expr.args.isEmpty() && IsBuiltinUnaryExpr(op, ty)) {
                return EmitUnary(expr, op, receiver, TranslateLocation(expr))
            }
            if (expr.args.size == 1 && (let Some(rhs) <- expr.args[0].expr) &&
                op != AstTokenKind.LSQUARE && IsBuiltinBinaryExpr(op, ty, RequireAstTy(rhs))) {
                return EmitBinary(expr, op, receiver, rhs, TranslateLocation(expr))
            }
        }
        if (let Some(intrinsicResult) <- TranslateIntrinsicCall(expr)) {
            return Some(intrinsicResult)
        }
        if (let Some(cfuncCtor) <- TranslateCFuncConstructorCall(expr)) {
            return Some(cfuncCtor)
        }
        if (let Some(cstrCtor) <- TranslateCStringCtorCall(expr)) {
            return Some(cstrCtor)
        }
        // C++: TranslateCallExpr.cpp:1145-1148 Translator::ProcessCallExpr.
        if (expr.resolvedFunction.isNone() &&
            RequireAstTy(TranslatorAST.RequireExpr(expr.baseFunc, "Nothing call base")).IsNothing()) {
            let callee = TranslateExprArg(TranslatorAST.RequireExpr(expr.baseFunc, "Nothing call base"))
            for (argument in expr.args) {
                let _ = TranslateExprArg(TranslatorAST.RequireExpr(argument.expr, "Nothing call argument"))
            }
            let loc = TranslateLocation(expr)
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), loc)
            return Some(callee)
        }
        if (let Some(funcTypeValueCall) <- TranslateFuncTypeValueCall(expr)) {
            return Some(funcTypeValueCall)
        }
        let original = expr.resolvedFunction ?? ResolveCalleeFromBase(expr)
        let calleeDecl = ResolvedMethod(expr.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), original)
        if (let Some(value) <- TranslateIntegerCountableCall(expr, calleeDecl)) {
            return value
        }
        if (calleeDecl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            return TranslateEnumCtorCall(expr, calleeDecl)
        }
        if (TranslatorAST.IsStructOrClassCtorCall(expr, calleeDecl)) {
            return TranslateStructOrClassCtorCall(expr, calleeDecl)
        }
        if (calleeDecl.IsMemberDecl() && !calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            return TranslateMemberFuncCall(expr, calleeDecl)
        }
        if (let Some(fn) <- Specialization(expr, calleeDecl)) {
            let sig = TranslatorAST.RequireFuncType(fn.ty)
            let args = ArrayList<IrVal>()
            AppendTranslatedCallArgs(expr, calleeDecl, args, sig.GetParamTypes(), ArrayList<IrVal>())
            return CreateAndAppendApplyCallFromCallExpr(sig.GetReturnType(), fn, Call(args: args), expr)
        }
        let callee = GetSymbolTable(calleeDecl)
        let argValues = ArrayList<IrVal>()
        let (expectedParamTys, resultTy) = GetMemberFuncParamAndRetInstTypes(expr)
        AppendTranslatedCallArgs(expr, calleeDecl, argValues, expectedParamTys, ArrayList<IrVal>())
        let instTypeArgs = TranslateFuncInstArgs(expr, calleeDecl)
        return CreateAndAppendApplyCallFromCallExpr(resultTy, callee, Call(args: argValues,
            instTypeArgs: instTypeArgs), expr)
    }

    private func TranslateIntegerCountableCall(expr: AstCallExpr, target: AstFuncDecl): Option<IrVal> {
        if (target.fullPackageName != "std.core") { return None }
        let advance = target.identifier.Val() == "next"
        if (!advance && target.identifier.Val() != "position") { return None }
        if (expr.args.size != (if (advance) { 1 } else { 0 })) { return None }
        let extension = target.outerDecl.flatMap({ decl => decl as AstExtendDecl }) ?? return None
        let extendedTy = extension.extendedType.flatMap({ node => node.GetTy() }) ?? return None
        if (!extendedTy.IsSignedInteger() && !extendedTy.IsUnsignedInteger()) { return None }
        if (!extension.GetSuperInterfaceTys().any({ ty =>
            let decl = ty.declPtr ?? return false
            decl.fullPackageName == "std.core" && decl.identifier.Val() == "Countable"
        })) { return None }
        let member = expr.baseFunc.flatMap({ base => base as AstMemberAccess }) ?? return None
        let receiver = member.baseExpr ?? return None
        if (RequireAstTy(receiver).kind != extendedTy.kind) { return None }
        let step: Option<AstExpr> = if (advance) {
            let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "Countable.next step")
            if (!RequireAstTy(arg).IsInteger()) { return None }
            Some(arg)
        } else { None }
        let value = GetDerefedValue(TranslateExprArg(receiver))
        // std.core's integer Countable methods use modular casts and addition,
        // including the unsigned implementations that spell negative steps as subtraction.
        let arg = step ?? return EmitWrappingIntegerCast(builder.context.GetInt64Ty(), value)
        let delta = EmitWrappingIntegerCast(value.ty, GetDerefedValue(TranslateExprArg(arg)))
        let result = emit.CreateBinaryExpression(ExprKind.ADD, value.ty, value, delta, CurrentBlock(),
            overflowStrategy: OverflowStrategy.WRAPPING)
        SetExpressionLocation(result, TranslateLocation(expr))
        return result
    }

    private func ProcessMapExpr(originExpr: AstNode, isSubScript: Bool): Unit {
        if (TranslatorAST.GetMapExpr(originExpr).isSome()) {
            let expr = (originExpr as AstExpr) ??
                throw IllegalStateException("faithful AST2CHIR map expression origin is not an expression")
            if (TryGetExprValue(expr).isSome()) {
                return
            }
            let isSuper = if (let Some(refExpr) <- (expr as AstRefExpr)) { refExpr.isSuper } else { false }
            if (!(isSubScript && isSuper)) {
                let chirNode = TranslateExprArg(expr)
                SetExprValue(expr, chirNode)
            }
        }
    }

    private func TranslateCompoundAssignmentElementRef(memberAccess: AstMemberAccess): Unit {
        let loc = TranslateLocation(memberAccess)
        let baseExpr = TranslatorAST.RequireExpr(memberAccess.baseExpr, "compound assignment member base")
        let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
        let baseLeftValuePath = baseLeftValueInfo.path
        let baseLeftValue = baseLeftValueInfo.base.getOrThrow()
        if (baseLeftValuePath.isEmpty()) {
            SetExprValue(baseExpr, baseLeftValue)
        } else {
            let baseCustomType = (baseLeftValue.ty.StripAllRefs() as CustomType).getOrThrow()
            let baseType = baseLeftValue.ty
            if (baseType.IsReferenceTypeWithRefDims(1) || baseType.IsValueOrGenericTypeWithRefDims(1)) {
                let memberRef = CreateGetElementRefWithPath(
                    loc, baseLeftValue, baseLeftValuePath, CurrentBlock(), baseCustomType)
                SetExprValue(baseExpr, memberRef)
            } else {
                let memberType = GetInstMemberTypeByName(baseCustomType, baseLeftValuePath, builder)
                CJC_ASSERT(baseType.IsValueOrGenericTypeWithRefDims(0))
                let getMember = emit.CreateFieldByName(
                    memberType, baseLeftValue, baseLeftValuePath.toArray(), CurrentBlock())
                SetExpressionLocation(getMember, loc)
                SetExprValue(baseExpr, getMember)
            }
        }
    }

    public func Visit(expr: AstCallExpr): Option<IrVal> {
        if (!expr.TestAttr(AstAttribute.SIDE_EFFECT)) {
            return ProcessCallExpr(expr)
        }
        let resolvedFunction = expr.resolvedFunction.getOrThrow()
        let baseFunc = TranslatorAST.RequireExpr(expr.baseFunc, "side-effect call base")
        if (resolvedFunction.isSetter) {
            if (let Some(memberAccess) <- (baseFunc as AstMemberAccess)) {
                let memberBase = TranslatorAST.RequireExpr(memberAccess.baseExpr, "side-effect setter member base")
                if (memberBase.mapExpr.isSome()) {
                    TranslateCompoundAssignmentElementRef(memberAccess)
                }
            } else {
                CJC_ASSERT((baseFunc as AstRefExpr).isSome())
            }
        } else if (resolvedFunction.TestAttr(AstAttribute.OPERATOR)) {
            let memberAccess = (baseFunc as AstMemberAccess).getOrThrow()
            CJC_ASSERT(TranslatorAST.RequireExpr(memberAccess.baseExpr, "side-effect operator member base").mapExpr.isSome())
            TranslateCompoundAssignmentElementRef(memberAccess)
        } else {
            CJC_ABORT()
        }
        let isSubScript = resolvedFunction.identifier.Val() == "[]"
        if (isSubScript) {
            let args = expr.desugarArgs.getOrThrow()
            CJC_ASSERT(!args.isEmpty())
            var idx: Int64 = 0
            while (idx + 1 < args.size) {
                ProcessMapExpr(TranslatorAST.RequireFuncArgExpr(args[idx].getOrThrow(), "subscript side-effect argument"), isSubScript)
                idx++
            }
        }
        return ProcessCallExpr(expr)
    }

    public func Visit(expr: AstLambdaExpr): Option<IrVal> {
        let funcBody = expr.funcBody ??
            throw IllegalStateException("faithful AST2CHIR LambdaExpr has no FuncBody")
        let astBody = funcBody.body ??
            throw IllegalStateException("faithful AST2CHIR LambdaExpr FuncBody has no body")
        let lambdaTrans = SetupContextForLambda(astBody, subst)
        if (expr.overflowStrategy != OverflowStrategy.NA) { lambdaTrans.scopeOverflow = expr.overflowStrategy }
        let funcTy = TranslatorAST.RequireFuncType(TranslateType(expr))
        let body = emit.CreateBlockGroup()
        var mangledName = LambdaIdentifier(expr)
        if (funcTy.IsCFunc()) {
            mangledName += CFFI_FUNC_SUFFIX
        }
        let lambda = emit.CreateLambda(funcTy, funcTy, body, CurrentBlock(), isLocalFunc: true,
            identifier: mangledName, srcCodeIdentifier: "$lambda")
        SetExpressionLocation(lambda, TranslateLocation(expr))
        lambdaTrans.BindLambdaParams(funcBody, lambda, funcTy)
        if (expr.TestAttr(AstAttribute.MOCK_SUPPORTED)) {
            AppendAttrs(emit.body.ReadGroup(body).value, ArenaAttr(Attribute.NO_INLINE), 0)
        }
        return lambdaTrans.TranslateLambdaBody(lambda, funcBody)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp:62-103.
    private func SetupContextForLambda(body: AstBlock, mapping: Option<TypeSubst>): Translator {
        let trans = Copy(mapping)
        let usedCapturedDecls = HashSet<AstNode>()
        AstWalker(body, localVisits: true, visitPre: { node: AstNode =>
            if (let Some(target) <- node.GetTarget()) {
                if ((target.astKind == ASTKind.VAR_DECL && target.TestAttr(AstAttribute.IS_CAPTURE)) ||
                    target.astKind == ASTKind.FUNC_DECL) {
                    usedCapturedDecls.add(target)
                }
            }
            AstVisitAction.WALK_CHILDREN
        }).Walk()
        let capturedSymbol = ArrayList<(AstNode, IrVal)>()
        for ((node, symbol) in localValSymbolTable.GetALL()) {
            if (node.astKind != ASTKind.VAR_DECL) {
                trans.SetSymbolTable(node, symbol)
                continue
            }
            let varDecl = (node as AstVarDecl).getOrThrow()
            if (!varDecl.TestAttr(AstAttribute.IS_CAPTURE) || varDecl.isVar) {
                trans.SetSymbolTable(node, symbol)
                continue
            }
            if (!usedCapturedDecls.contains(node)) {
                continue
            }
            capturedSymbol.add((node, symbol))
        }
        sort(capturedSymbol, by: { left: (AstNode, IrVal), right: (AstNode, IrVal) =>
            if (AstCompNodeByPos(left[0], right[0])) {
                Ordering.LT
            } else if (AstCompNodeByPos(right[0], left[0])) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: false)
        for ((node, symbol) in capturedSymbol) {
            trans.SetSymbolTable(node, GetDerefedValue(symbol))
        }
        for (blockGroup in blockGroupStack) {
            trans.blockGroupStack.add(blockGroup)
        }
        trans.currentBlock = currentBlock
        trans.currentFunc = currentFunc
        trans.currentAstFuncDecl = currentAstFuncDecl
        for ((nodeId, value) in exprValueTable) {
            trans.exprValueTable[nodeId] = value
        }
        return trans
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateLambdaExpr.cpp:105-124.
    private func TranslateLambdaBody(lambda: IrVal, funcBody: AstFuncBody,
        hasInitial!: Bool = false): Option<IrVal> {
        let body = emit.body.LambdaGroup(emit.DefExpr(lambda))
        blockGroupStack.add(body)
        currentLambda = lambda
        let entry = emit.CreateBlock(body)
        emit.body.SetGroupEntry(body, entry)
        currentBlock = entry
        CreateLambdaParamDebugs(funcBody, lambda, entry, hasInitial: hasInitial)
        let retType = (lambda.ty as FuncType).getOrThrow().GetReturnType()
        let retSlot = emit.CreateAllocate(builder.context.GetRefTy(retType), retType, entry)
        SetGroupReturn(body, retSlot)
        let astBody = funcBody.body.getOrThrow()
        let result = Translator.TranslateASTNode(astBody, this)
        if (TerminatorOf(entry).isNone()) {
            emit.CreateGoTo(GetBlockByAST(astBody), entry)
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            EmitImplicitLambdaExit(lambda, result)
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return lambda
    }

    private func TranslateIfCondition(expr: AstExpr, trueBlock: BlockId, falseBlock: BlockId): Unit {
        if (let Some(parenExpr) <- (expr as AstParenExpr)) {
            TranslateIfCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized if condition"), trueBlock, falseBlock)
            return
        }
        if (let Some(letPattern) <- (expr as AstLetPatternDestructor)) {
            TranslateLetPatternCondition(letPattern, trueBlock, falseBlock)
            return
        }
        if (let Some(binaryExpr) <- (expr as AstBinaryExpr)) {
            if ((binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) &&
                TranslatorAST.IfConditionHasLetPattern(binaryExpr)) {
                let group = emit.body.ReadBlock(CurrentBlock()).group
                let rightEntry = emit.CreateBlock(group)
                if (binaryExpr.op == AstTokenKind.AND) {
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if && lhs"), rightEntry, falseBlock)
                    currentBlock = rightEntry
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if && rhs"), trueBlock, falseBlock)
                } else {
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if || lhs"), trueBlock, rightEntry)
                    currentBlock = rightEntry
                    TranslateIfCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if || rhs"), trueBlock, falseBlock)
                }
                return
            }
        }
        let cond = Translator.TranslateASTNode(expr, this) ??
            throw IllegalStateException("faithful AST2CHIR if condition produced no value")
        emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
    }

    private func TranslateLetPatternCondition(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        if (CanOptimizeLetPatternToSwitch(letPattern)) {
            TranslateLetPatternConditionAsTable(letPattern, trueBlock, falseBlock)
            return
        }
        TranslateLetPatternConditionAsMatch(letPattern, trueBlock, falseBlock)
    }

    private func TranslateLetPatternConditionAsMatch(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let selector = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let originLoc = TranslateLocation(letPattern)
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        let (patternFalseBlock, patternTrueBlock) = if (letPattern.patterns.size == 1) {
            TranslateNestingCasePattern(letPattern.patterns[0], selector, originLoc, sourceExpr: SourceExpr.IF_EXPR)
        } else {
            TranslateOrPattern(letPattern.patterns, selector, originLoc)
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        emit.CreateGoTo(trueBlock, patternTrueBlock)
        emit.CreateGoTo(falseBlock, patternFalseBlock)
    }

    private func TranslateLetPatternConditionAsTable(letPattern: AstLetPatternDestructor, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let selectorVal = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        let (patternTrueBlock, patternFalseBlock) = if (let None <- enumDecl) {
            TranslateTrivialLetPatternAsTable(letPattern, selectorVal, 0)
        } else if (!enumDecl.getOrThrow().hasArguments || TranslatorAST.DoesNotHaveEnumSubpattern(letPattern)) {
            TranslateTrivialLetPatternAsTable(letPattern, GetEnumIDValue(selectorTy, selectorVal),
                enumDecl.getOrThrow().constructors.size)
        } else {
            TranslateEnumLetPatternMatchAsTable(letPattern, selectorVal)
        }
        emit.CreateGoTo(trueBlock, patternTrueBlock)
        if (let Some(block) <- patternFalseBlock) {
            emit.CreateGoTo(falseBlock, block)
        }
    }

    private func TranslateEnumLetPatternMatchAsTable(letPattern: AstLetPatternDestructor,
        enumVal: IrVal): (BlockId, Option<BlockId>) {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        var firstDefaultBlock = falseBlock
        let firstSelectorVal = GetEnumIDValue(RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer")),
            enumVal)
        let matchInfo = ArenaEnumMatchInfo()
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            isStillReachable = false
            firstDefaultBlock = trueBlock
            SetBlockLocation(firstDefaultBlock, TranslateLocation(letPattern.patterns[0]))
        }
        for (pattern in letPattern.patterns) {
            CollectEnumPatternInfo(pattern, matchInfo, 0)
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        emit.CreateMultiBranch(firstSelectorVal, firstDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumVal, firstDefaultBlock)
        if (let Some(branchBlocks) <- branchInfos.get(0)) {
            for (block in branchBlocks) {
                emit.CreateGoTo(trueBlock, block)
            }
        }
        currentBlock = falseBlock
        return (trueBlock, if (isStillReachable) { Some(falseBlock) } else { None })
    }

    private func TranslateTrivialLetPatternAsTable(letPattern: AstLetPatternDestructor, selectorVal: IrVal,
        countOfPatterns: Int64): (BlockId, Option<BlockId>) {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        var defaultBlock: Option<BlockId> = None
        var isStillReachable = true
        scopeInfo.add(-1)
        scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
        CJC_ASSERT(!letPattern.patterns.isEmpty())
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            let patternBlock = CreateBlock()
            isStillReachable = false
            defaultBlock = Some(patternBlock)
        } else {
            for (pattern in letPattern.patterns) {
                let patternVal = GetJumpablePatternVal(pattern)
                let patternBlock = CreateBlock()
                SetBlockLocation(patternBlock, TranslateLocation(pattern))
                emit.CreateGoTo(trueBlock, patternBlock)
                if (indexToBodies.contains(patternVal)) {
                    continue
                }
                indexToBodies[patternVal] = patternBlock
                if (Int64(indexToBodies.size) == countOfPatterns) {
                    isStillReachable = false
                    defaultBlock = Some(patternBlock)
                }
            }
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        if (let None <- defaultBlock) {
            defaultBlock = Some(CreateBlock())
        }
        let realDefaultBlock = defaultBlock.getOrThrow()
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer,
            "if-let initializer")) as AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedVal = TypeCastOrBoxIfNeeded(selectorVal, targetType, INVALID_LOCATION)
        let term = emit.CreateMultiBranch(castedVal, realDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetExpressionLocation(term, TranslateLocation(letPattern))
        currentBlock = realDefaultBlock
        return (trueBlock, if (isStillReachable) { Some(realDefaultBlock) } else { None })
    }

    private func TranslateCondition(cond: AstExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        if (let Some(parenExpr) <- (cond as AstParenExpr)) {
            return TranslateCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized if condition"), isRightmost, impl)
        }
        if (let Some(letPattern) <- (cond as AstLetPatternDestructor)) {
            return TranslateLetPattern(letPattern, isRightmost, impl)
        }
        if (let Some(binaryExpr) <- (cond as AstBinaryExpr)) {
            if ((binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) &&
                (AstIsCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if condition left operand")) ||
                AstIsCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if condition right operand")))) {
                return TranslateBinary(binaryExpr, isRightmost, impl)
            }
        }
        return TranslateNormalCondition(cond, isRightmost, impl)
    }

    private func TranslateNormalCondition(cond: AstExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let value = TranslateExprArg(cond)
        let loc = TranslateLocation(cond.begin, cond.end)
        let current = CurrentBlock()
        if (isRightmost) {
            let trueBlock = TranslateTrueBlock(impl)
            let falseBlock = TranslateFalseBlock(impl)
            currentBlock = current
            let branch = CreateBranch(value, current, trueBlock, falseBlock, impl)
            SetExpressionLocation(branch, TranslateLocation(GetExpr(impl)))
            return ArenaDanglingBlock()
        }
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        currentBlock = current
        let branch = CreateBranch(GetDerefedValue(value, loc), current, trueBlock, falseBlock, impl)
        SetExpressionLocation(branch, loc)
        return ArenaDanglingBlock(tb: Some(trueBlock), fb: Some(falseBlock))
    }

    private func MergeBlocks(left: Option<BlockId>, right: Option<BlockId>): Option<BlockId> {
        if (let Some(leftBlock) <- left) {
            if (let Some(rightBlock) <- right) {
                let _ = CreateGoto(rightBlock, leftBlock)
                return Some(rightBlock)
            }
            return Some(leftBlock)
        }
        return right
    }

    private func TranslateBinary(binaryExpr: AstBinaryExpr, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let left = TranslateCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "if condition left operand"), false, impl)
        let branchBlock = CreateBlock()
        currentBlock = branchBlock
        let right = TranslateCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "if condition right operand"),
            isRightmost, impl)
        let _ = TranslateLocation(binaryExpr)
        if (binaryExpr.op == AstTokenKind.AND) {
            let _ = CreateGoto(branchBlock, left.tb.getOrThrow())
            if (left.fb.isSome()) {
                right.fb = MergeBlocks(left.fb, right.fb)
            }
        } else {
            if (let Some(leftFalseBlock) <- left.fb) {
                let _ = CreateGoto(branchBlock, leftFalseBlock)
            } else {
                AppendAttrs(emit.body.ReadBlock(branchBlock).value, ArenaAttr(Attribute.UNREACHABLE), 0)
            }
            right.tb = MergeBlocks(left.tb, right.tb)
        }
        return right
    }

    private func TranslateLetPattern(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        if (CanOptimizeLetPatternToSwitch(letPattern)) {
            return TranslateLetPatternAsTable(letPattern, isRightmost, impl)
        }
        return TranslateLetPatternAsMatch(letPattern, isRightmost, impl)
    }

    private func TranslateLetPatternAsMatch(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let selectorValue = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let originLoc = TranslateLocation(letPattern)
        var result = ArenaDanglingBlock()
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let (patternFalseBlock, patternTrueBlock) = if (letPattern.patterns.size == 1) {
                TranslateNestingCasePattern(letPattern.patterns[0], selectorValue, originLoc,
                    sourceExpr: GetSourceExpr(impl))
            } else {
                TranslateOrPattern(letPattern.patterns, selectorValue, originLoc, sourceExpr: GetSourceExpr(impl))
            }
            if (isRightmost) {
                let trueBlock = TranslateTrueBlock(impl)
                let falseBlock = TranslateFalseBlock(impl)
                SetBlockLocation(patternTrueBlock, BlockLocation(trueBlock))
                SetBlockLocation(patternFalseBlock, BlockLocation(falseBlock))
                let _ = CreateGoto(trueBlock, patternTrueBlock)
                let _ = CreateGoto(falseBlock, patternFalseBlock)
            } else {
                result = ArenaDanglingBlock(tb: Some(patternTrueBlock), fb: Some(patternFalseBlock))
            }
        }
        return result
    }

    private func TranslateLetPatternAsTable(letPattern: AstLetPatternDestructor, isRightmost: Bool,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let selectorValue = TranslateExprArg(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        // TranslateIfExpr.cpp:209-222: dispatch on the selector's enum decl. The decl must be unwrapped
        // before the downcast; casting the Option itself always yields None and lowered every enum
        // selector as a raw value (ClassStaticCast enum -> UInt32) instead of reading its constructor id.
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        let result = if (let Some(decl) <- enumDecl) {
            if (!decl.hasArguments || TranslatorAST.DoesNotHaveEnumSubpattern(letPattern)) {
                TranslateTrivialPatternAsTable(letPattern, GetEnumIDValue(selectorTy, selectorValue),
                    decl.constructors.size, impl)
            } else {
                TranslateEnumPatternMatchAsTable(letPattern, selectorValue, impl)
            }
        } else {
            TranslateTrivialPatternAsTable(letPattern, selectorValue, 0, impl)
        }
        if (isRightmost) {
            let trueBlock = TranslateTrueBlock(impl)
            let falseBlock = TranslateFalseBlock(impl)
            SetBlockLocation(result.tb.getOrThrow(), BlockLocation(trueBlock))
            if (let Some(resultFalseBlock) <- result.fb) {
                SetBlockLocation(resultFalseBlock, BlockLocation(falseBlock))
            }
            let _ = CreateGoto(trueBlock, result.tb.getOrThrow())
            if (let Some(resultFalseBlock) <- result.fb) {
                let _ = CreateGoto(falseBlock, resultFalseBlock)
            }
            return ArenaDanglingBlock()
        }
        return result
    }

    // TranslateIfExpr.cpp:241-288: first-level switch on the constructor id, second-level switch on the
    // first payload field for `let C(1, _) <- e`.
    private func TranslateEnumPatternMatchAsTable(letPattern: AstLetPatternDestructor, enumValue: IrVal,
        impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let trueBlock = CreateBlock()
        let falseBlock = CreateBlock()
        var firstDefaultBlock = falseBlock
        let firstSelectorValue = GetEnumIDValue(
            RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer")), enumValue)
        let matchInfo = ArenaEnumMatchInfo()
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                isStillReachable = false
                firstDefaultBlock = trueBlock
                SetBlockLocation(firstDefaultBlock, TranslateLocation(letPattern.patterns[0]))
            }
            for (pattern in letPattern.patterns) {
                CollectEnumPatternInfo(pattern, matchInfo, 0)
            }
        }
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let term = emit.CreateMultiBranch(firstSelectorValue, firstDefaultBlock, indexes.toArray(), blocks.toArray(),
            baseBlock)
        SetBranchSource(term, GetSourceExpr(impl))
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumValue, firstDefaultBlock,
            sourceExpr: GetSourceExpr(impl))
        if (let Some(branchBlocks) <- branchInfos.get(0)) {
            for (block in branchBlocks) {
                let _ = CreateGoto(trueBlock, block)
            }
        }
        currentBlock = falseBlock
        return ArenaDanglingBlock(tb: Some(trueBlock),
            fb: if (isStillReachable) { Some(falseBlock) } else { None })
    }

    private func TranslateTrivialPatternAsTable(letPattern: AstLetPatternDestructor, value: IrVal,
        countOfPatterns: Int64, impl: ArenaTranslateCondCtrlExpr): ArenaDanglingBlock {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = currentBlock
        let trueBlock = CreateBlock()
        var defaultBlock: Option<BlockId> = None
        var isStillReachable = true
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            CJC_ASSERT(!letPattern.patterns.isEmpty())
            if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                let _ = TranslateLocation(letPattern.patterns[0])
                let patternBlock = CreateBlock()
                isStillReachable = false
                defaultBlock = Some(patternBlock)
            } else {
                for (pattern in letPattern.patterns) {
                    let patternValue = GetJumpablePatternVal(pattern)
                    let loc = TranslateLocation(pattern)
                    let patternBlock = CreateBlock()
                    SetBlockLocation(patternBlock, loc)
                    let _ = CreateGoto(trueBlock, patternBlock)
                    if (indexToBodies.contains(patternValue)) {
                        continue
                    }
                    indexToBodies[patternValue] = patternBlock
                    if (Int64(indexToBodies.size) == countOfPatterns) {
                        isStillReachable = false
                        defaultBlock = Some(patternBlock)
                    }
                }
            }
        }
        if (let None <- defaultBlock) {
            defaultBlock = Some(CreateBlock())
        }
        let realDefaultBlock = defaultBlock.getOrThrow()
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer,
            "if-let initializer")) as AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedValue = TypeCastOrBoxIfNeeded(value, targetType, DebugLocation())
        let term = emit.CreateMultiBranch(castedValue, realDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock.getOrThrow())
        SetBranchSource(term, GetSourceExpr(impl))
        SetExpressionLocation(term, TranslateLocation(letPattern))
        currentBlock = impl.endBlock
        return ArenaDanglingBlock(tb: Some(trueBlock),
            fb: if (isStillReachable) { Some(realDefaultBlock) } else { None })
    }

    private func CreateBranch(value: IrVal, current: BlockId, trueBlock: BlockId, falseBlock: BlockId,
        impl: ArenaTranslateCondCtrlExpr): ExprId {
        let result = emit.CreateBranch(value, trueBlock, falseBlock, current)
        SetBranchSource(result, GetSourceExpr(impl))
        return result
    }

    private func CreateGoto(destination: BlockId, source: BlockId): ExprId {
        return emit.CreateGoTo(destination, source)
    }

    private func GetExpr(impl: ArenaTranslateCondCtrlExpr): AstExpr {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return ifImpl.e
        }
        return (impl as ArenaTranslateWhileExpr).getOrThrow().e
    }

    private func GetSourceExpr(impl: ArenaTranslateCondCtrlExpr): SourceExpr {
        if (let Some(whileImpl) <- (impl as ArenaTranslateWhileExpr)) {
            return match (whileImpl.e.sugarKind) {
                case AstSugarKind.FOR_IN_EXPR => SourceExpr.FOR_IN_EXPR
                case _ => SourceExpr.WHILE_EXPR
            }
        }
        let ifImpl = (impl as ArenaTranslateIfExpr).getOrThrow()
        return match (ifImpl.e.sugarKind) {
            case AstSugarKind.FOR_IN_EXPR => SourceExpr.FOR_IN_EXPR
            case _ => SourceExpr.IF_EXPR
        }
    }

    private func TranslateTrueBlock(impl: ArenaTranslateCondCtrlExpr): BlockId {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return TranslateTrueBlock(ifImpl)
        }
        return TranslateTrueBlock((impl as ArenaTranslateWhileExpr).getOrThrow())
    }

    private func TranslateFalseBlock(impl: ArenaTranslateCondCtrlExpr): BlockId {
        if (let Some(ifImpl) <- (impl as ArenaTranslateIfExpr)) {
            return TranslateFalseBlock(ifImpl)
        }
        return TranslateFalseBlock((impl as ArenaTranslateWhileExpr).getOrThrow())
    }

    private func TranslateTrueBlock(impl: ArenaTranslateIfExpr): BlockId {
        CJC_ASSERT(impl.trueBlock.isNone())
        CJC_ASSERT(impl.endBlock.isNone())
        impl.endBlock = Some(CreateBlock())
        TranslateSubExprToLoc(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body"), impl.retVal)
        impl.trueBlock = Some(GetBlockByAST(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body")))
        let trueBlock = impl.trueBlock.getOrThrow()
        SetBlockLocation(trueBlock, TranslateLocation(TranslatorAST.RequireBlock(impl.e.thenBody, "if then body")))
        if (impl.e.TestAttr(AstAttribute.IMPLICIT_ADD) &&
            TranslatorAST.RequireExpr(impl.e.condExpr, "if condition").TestAttr(AstAttribute.COMPILER_ADD)) {
            if (let Some(condition) <- (TranslatorAST.RequireExpr(impl.e.condExpr, "if condition") as AstLitConstExpr)) {
                if (RequireAstTy(condition).IsBoolean() && condition.constNumValue.asBoolean) {
                    SetBlockSkip(trueBlock, SkipKind.SKIP_DCE_WARNING)
                }
            }
        }
        SetSkipCheck(CreateGoto(impl.endBlock.getOrThrow(), CurrentBlock()), SkipKind.SKIP_DCE_WARNING)
        return trueBlock
    }

    private func TranslateFalseBlock(impl: ArenaTranslateIfExpr): BlockId {
        CJC_ASSERT(impl.falseBlock.isNone())
        CJC_ASSERT(impl.endBlock.isSome())
        if (let Some(elseBody) <- impl.e.elseBody) {
            let _ = TranslateLocation(impl.e)
            if (let Some(block) <- (elseBody as AstBlock)) {
                TranslateSubExprToLoc(block, impl.retVal)
                impl.falseBlock = Some(GetBlockByAST(block))
            } else {
                impl.falseBlock = Some(CreateBlock())
                currentBlock = impl.falseBlock
                TranslateSubExprToLoc(elseBody, impl.retVal)
            }
            let falseBlock = impl.falseBlock.getOrThrow()
            SetBlockLocation(falseBlock, TranslateLocation(elseBody))
            SetSkipCheck(CreateGoto(impl.endBlock.getOrThrow(), CurrentBlock()), SkipKind.SKIP_DCE_WARNING)
        } else {
            impl.falseBlock = impl.endBlock
        }
        return impl.falseBlock.getOrThrow()
    }

    private func Translate(expr: AstIfExpr, impl: ArenaTranslateIfExpr): Option<IrVal> {
        let ifType = TranslateType(expr)
        let forceGenerateUnit = opts.enableCompileDebug && IsEmptyIf(expr)
        if ((!HasTypeOfNothing(expr) && !ifType.IsUnit()) || forceGenerateUnit) {
            let allocate = emit.CreateAllocate(builder.context.GetRefTy(ifType), ifType, CurrentBlock())
            SetExpressionLocation(allocate, TranslateLocation(expr))
            impl.retVal = Some(allocate)
        }
        let topResult = TranslateCondition(TranslatorAST.RequireExpr(impl.e.condExpr, "if condition"), true, impl)
        if (let Some(topTrueBlock) <- topResult.tb) {
            let _ = CreateGoto(impl.trueBlock.getOrThrow(), topTrueBlock)
        }
        if (let Some(topFalseBlock) <- topResult.fb) {
            let _ = CreateGoto(impl.falseBlock.getOrThrow(), topFalseBlock)
        }
        currentBlock = impl.endBlock
        if (let Some(returnLocation) <- impl.retVal) {
            var onlyBridges = true
            for (predecessor in Predecessors(CurrentBlock())) {
                if (emit.body.ReadBlock(predecessor).exprCount != 1) { onlyBridges = false }
            }
            if (onlyBridges) { return None }
            let result = GetDerefedValue(returnLocation, TranslateLocation(expr))
            if (forceGenerateUnit) {
                let localVar = result
                SetSkipCheck(localVar, SkipKind.SKIP_DCE_WARNING)
            }
            return Some(result)
        }
        return None
    }

    public func Visit(expr: AstIfExpr): Option<IrVal> {
        CJC_ASSERT(expr.thenBody.isSome())
        let impl = ArenaTranslateIfExpr(expr)
        return Translate(expr, impl)
    }

    private func HasTypeOfNothing(expr: AstIfExpr): Bool {
        let elseBody = expr.elseBody ?? return false
        return RequireAstTy(TranslatorAST.RequireBlock(expr.thenBody, "if then body")).IsNothing() &&
            RequireAstTy(elseBody).IsNothing()
    }

    private func IsEmptyIf(expr: AstIfExpr): Bool {
        if (!IsEmptyBlock(TranslatorAST.RequireBlock(expr.thenBody, "if then body"))) {
            return false
        }
        if (let Some(elseBody) <- expr.elseBody) {
            if (let Some(block) <- (elseBody as AstBlock)) {
                return IsEmptyBlock(block)
            }
            if (let Some(elseIf) <- (elseBody as AstIfExpr)) {
                return IsEmptyIf(elseIf)
            }
            return false
        }
        return true
    }

    private func IsEmptyBlock(block: AstBlock): Bool {
        if (block.body.size == 1) {
            if (let Some(literal) <- (block.body[0] as AstLitConstExpr)) {
                return RequireAstTy(literal).IsUnit()
            }
            return false
        }
        return block.body.isEmpty()
    }

    public func Visit(expr: AstAssignExpr): Option<IrVal> {
        let leftExpr = TranslatorAST.RequireExpr(expr.leftValue, "assign left value")
        let rightExpr = TranslatorAST.RequireExpr(expr.rightExpr, "assign right expression")
        if (leftExpr.astKind == ASTKind.WILDCARD_EXPR) {
            let _ = Translator.TranslateASTNode(rightExpr, this)
            return None
        }
        if (TranslatePropertySetterAssign(expr, leftExpr, rightExpr)) {
            return None
        }
        if (let Some(subscriptExpr) <- (leftExpr as AstSubscriptExpr)) {
            if (!subscriptExpr.isTupleAccess) {
                if (subscriptExpr.IsVArrayAccess()) {
                    TranslateVArrayAssign(expr, subscriptExpr, rightExpr)
                    return None
                }
                if (TranslateSubscriptSetterAssign(expr, subscriptExpr, rightExpr)) {
                    return None
                }
            }
        }
        if (TranslatorAST.IsCompoundAssignOp(expr.op)) {
            return TranslateCompoundAssign(expr, leftExpr, rightExpr)
        }
        return TranslateTrivialAssign(expr, leftExpr, rightExpr)
    }

    public func Visit(expr: AstMemberAccess): Option<IrVal> {
        let target = ResolveMemberAccessTarget(expr, "faithful AST2CHIR MemberAccess")
        if (target.TestAttr(AstAttribute.STATIC) || TranslatorAST.IsPackageMemberAccess(expr)) {
            return TranslateStaticTargetOrPackageMemberAccess(expr, target)
        }
        if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            return TranslateEnumMemberAccess(expr)
        }
        if (TranslatorAST.IsInstanceMember(target)) {
            if (let Some(propDecl) <- (target as AstPropDecl)) {
                return TranslatePropertyGetter(expr, propDecl)
            }
            if ((target as AstVarDecl).isSome()) {
                return TranslateVarMemberAccess(expr)
            }
            if (let Some(funcDecl) <- (target as AstFuncDecl)) {
                return Some(TranslateFuncMemberAccess(expr, funcDecl))
            }
        }
        InternalError("translating unsupported MemberAccess")
        return None
    }

    private func TranslateVarMemberAccess(member: AstMemberAccess): Option<IrVal> {
        let loc = TranslateLocation(member)
        let leftValueInfo = TranslateMemberAccessAsLeftValue(member)
        let base = leftValueInfo.base.getOrThrow()
        CJC_ASSERT(!leftValueInfo.path.isEmpty())
        let baseType = base.ty
        let customType = (baseType.StripAllRefs() as CustomType).getOrThrow()
        if (baseType.IsReferenceTypeWithRefDims(1) || baseType.IsValueOrGenericTypeWithRefDims(1)) {
            let memberRef = CreateGetElementRefWithPath(loc, base, leftValueInfo.path, CurrentBlock(), customType)
            let memberType = RequireRefBaseType(memberRef)
            let loadMemberValue = Load(memberType, memberRef, CurrentBlock())
            SetExpressionLocation(loadMemberValue, loc)
            return Some(loadMemberValue)
        } else if (baseType.IsValueOrGenericTypeWithRefDims(0)) {
            let memberType = GetInstMemberTypeByName(customType, leftValueInfo.path, builder)
            let getMember = emit.CreateFieldByName(memberType, base, leftValueInfo.path.toArray(), CurrentBlock())
            SetExpressionLocation(getMember, loc)
            return Some(getMember)
        }
        CJC_ABORT()
        return None
    }

    private func TranslateFuncMemberAccess(member: AstMemberAccess, source: AstFuncDecl): IrVal {
        let funcDecl = ResolvedMethod(member, source)
        let instFuncType = GetInstCalleeInfoFromMemberAccess(member, funcDecl)
        let thisVal = TranslateThisObjectForFuncMemberAccess(member, funcDecl)
        return WrapMemberMethodByLambda(funcDecl, instFuncType, Some(thisVal), ref: member)
    }

    private func GetInstCalleeInfoFromMemberAccess(member: AstMemberAccess,
        funcDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "member function reference base")
        var thisType = TranslateType(baseExpr)
        thisType = AddRefIfFuncIsMutOrClass(thisType, funcDecl)

        let thisDerefTy = thisType.StripAllRefs()
        var isVirtualFuncCall = false
        var isSuper = false
        if (let Some(base) <- (baseExpr as AstRefExpr)) {
            isSuper = base.isSuper
        }
        if (let Some(customType) <- (thisDerefTy as CustomType)) {
            if (!funcDecl.TestAttr(AstAttribute.STATIC)) {
                isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(customType.GetCustomTypeDef(), funcDecl, isSuper)
            }
        } else if (let Some(genericType) <- (thisDerefTy as GenericType)) {
            isVirtualFuncCall = true
            for (ty in genericType.GetUpperBounds()) {
                let classType = (ty.StripAllRefs() as ClassType).getOrThrow()
                isVirtualFuncCall = isVirtualFuncCall &&
                    TranslatorAST.IsVirtualFuncCall(classType.GetClassDef(), funcDecl, isSuper)
            }
        }

        return GetInstCalleeInfoInGeneral(member, funcDecl, thisType, isVirtualFuncCall)
    }

    private func GetInstCalleeInfoFromVarInit(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let thisType = TranslateMemberOwnerType(calleeDecl)
        let funcType = TranslatorAST.RequireFuncType(TranslateType(expr))
        let paramTys = ArrayList<Type>()
        for (paramTy in funcType.GetParamTypes()) {
            paramTys.add(paramTy)
        }
        let instantiatedTypeArgs = ArrayList<Type>()
        for (instTy in expr.instTys) {
            instantiatedTypeArgs.add(TranslateType(instTy))
        }
        CJC_ASSERT(calleeDecl.TestAttr(AstAttribute.STATIC))
        return FaithfulInstCalleeInfo(thisType, thisType, paramTys, funcType.GetReturnType(),
            instantiatedTypeArgs, false, calleeDecl)
    }

    // C++ TranslateMemberAccess.cpp GetInstCalleeInfoInGeneral (09/04 b6545992 / 84b82a63).
    // Virtual call stores the top-overridden decl; non-virtual stores the resolved decl.
    private func TopOverriddenDecl(funcDecl: AstFuncDecl): AstFuncDecl {
        if (let Some(resolver) <- overrideSrcFuncResolver) {
            if (let Some(top) <- resolver(funcDecl)) {
                return top
            }
        }
        return funcDecl
    }

    private func GetInstCalleeInfoInGeneral(expr: AstNameReferenceExpr, resolvedFuncDecl: AstFuncDecl, thisType: Type,
        isVirtualFuncCall: Bool): FaithfulInstCalleeInfo {
        var virtualCall = isVirtualFuncCall
        var originalFuncDecl = if (virtualCall) {
            TopOverriddenDecl(resolvedFuncDecl)
        } else {
            resolvedFuncDecl
        }
        let translatedFuncType = TranslatorAST.RequireFuncType(TranslateType(expr))
        let paramTys = ArrayList<Type>()
        for (paramTy in translatedFuncType.GetParamTypes()) {
            paramTys.add(paramTy)
        }
        var calleeFuncTy = translatedFuncType
        if (!resolvedFuncDecl.TestAttr(AstAttribute.STATIC)) {
            paramTys.add(GetThisTypeWithModal(thisType, originalFuncDecl), at: 0)
            let retTy = if (ConstructorReturnsReceiver(resolvedFuncDecl)) {
                thisType
            } else {
                translatedFuncType.GetReturnType()
            }
            calleeFuncTy = builder.context.GetFuncTy(paramTys, retTy)
        }
        let funcInstArgs = ArrayList<Type>()
        for (instTy in expr.instTys) {
            funcInstArgs.add(TranslateType(instTy))
        }
        let thisDerefTy = thisType.StripAllRefs()
        var parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, virtualCall)
        if (parentTypeOpt.isNone()) {
            CJC_ASSERT(!virtualCall)
            originalFuncDecl = TopOverriddenDecl(originalFuncDecl)
            parentTypeOpt = GetExactParentType(thisDerefTy, originalFuncDecl, calleeFuncTy, funcInstArgs, true)
            virtualCall = true
        }
        if (parentTypeOpt.isNone()) {
            throw IllegalStateException("faithful AST2CHIR GetInstCalleeInfoInGeneral failed to find parent type: " +
                "callee=${originalFuncDecl.identifier.Val()}, this=${thisType.ToString()}, thisDeref=${thisDerefTy.ToString()}, " +
                "virtual=${virtualCall}, isStatic=${originalFuncDecl.TestAttr(AstAttribute.STATIC)}")
        }
        let parentType = parentTypeOpt.getOrThrow()
        if (!originalFuncDecl.TestAttr(AstAttribute.STATIC) &&
            !(thisDerefTy.IsStruct() && originalFuncDecl.TestAttr(AstAttribute.MUT))) {
            paramTys[0] = GetThisTypeWithModal(parentType, originalFuncDecl)
            let retTy = if (ConstructorReturnsReceiver(originalFuncDecl)) {
                paramTys[0]
            } else { calleeFuncTy.GetReturnType() }
            calleeFuncTy = builder.context.GetFuncTy(paramTys, retTy)
        }
        var instThisType = thisType
        if (virtualCall && (expr as AstRefExpr).isSome()) {
            instThisType = GetThisTypeWithModal(builder.context.GetRefTy(builder.context.GetThisTy()), resolvedFuncDecl)
        }
        return FaithfulInstCalleeInfo(parentType, instThisType, paramTys, calleeFuncTy.GetReturnType(),
            funcInstArgs, virtualCall, originalFuncDecl)
    }

    private func GetInstCalleeInfoFromRefExpr(expr: AstRefExpr, calleeDecl: AstFuncDecl): FaithfulInstCalleeInfo {
        let currentFunc = CurrentFunction()
        if (currentFunc.IsGVInit() || currentFunc.IsStaticInit()) {
            return GetInstCalleeInfoFromVarInit(expr, calleeDecl)
        }

        let concreteOwner = subst.flatMap({ _ => currentAstFuncDecl.flatMap({ fn => GetOuterStructDecl(fn) })
            .flatMap({ owner => GetDeclTy(owner) }).map({ ty => TranslateType(ty) }) })
        let thisType = concreteOwner ?? currentFunc.GetParentCustomTypeOrExtendedType() ??
            throw IllegalStateException("faithful AST2CHIR expected parent custom/extended type when translating member call")
        let thisTypeRef = GetThisTypeWithModal(thisType, calleeDecl)
        var caller = currentFunc.GetParentCustomTypeDef() ??
            throw IllegalStateException("faithful AST2CHIR member call has no parent custom type def")
        if (let Some(customTy) <- (thisType as CustomType)) {
            caller = customTy.GetCustomTypeDef()
        }
        let isVirtualFuncCall = TranslatorAST.IsVirtualFuncCall(caller, calleeDecl, false)
        return GetInstCalleeInfoInGeneral(expr, calleeDecl, thisTypeRef, isVirtualFuncCall)
    }

    private func TranslateMemberAccessInstArgs(member: AstMemberAccess): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (instTy in member.instTys) {
            out.add(TranslateType(instTy))
        }
        return out
    }

    // The receiver mode is part of a method's identity (BaseMangler.MangleReceiverMode, and the vtable
    // slot key FuncSigIsMatched compares it), so it is kept even when this package is compiled without
    // --enable-local-mode: a std built with --local-mode-api declares `!=`, `!=(this @local!)` and
    // `!=(this @local?)` side by side, and erasing the mode here made all three one signature.
    // Upstream translates the mode unconditionally (src/CHIR/IR/Type/CHIRType.cpp:280,
    // src/CHIR/AST2CHIR/TranslateASTNode/TranslateMemberAccess.cpp:54 @63bf237b). NOT is a no-op.
    private func GetThisTypeWithModal(thisType: Type, decl: AstFuncDecl): Type {
        let ty = AddRefIfFuncIsMutOrClass(thisType, decl)
        return builder.WithModal(ty, ASTModal2CHIRModal(GetReceiverMode(decl)))
    }

    private func AddRefIfFuncIsMutOrClass(thisType: Type, funcDecl: AstFuncDecl): Type {
        if (thisType.IsRef()) {
            return thisType
        }
        if (thisType.IsClassOrArray() || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return builder.context.GetRefTy(thisType)
        }
        return thisType
    }

    private func TranslateThisObjectForFuncMemberAccess(member: AstMemberAccess, funcDecl: AstFuncDecl): IrVal {
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "member function reference receiver")
        if (TranslatorAST.IsThisOrSuperRef(baseExpr)) {
            return GetCurrentThisObject(funcDecl)
        }
        var thisObj = Translator.TranslateASTNode(baseExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR member function reference receiver produced no value")
        let baseTy = RequireAstTy(baseExpr)
        if (baseTy.IsClassLike()) {
            if (let Some(refTy) <- (thisObj.ty as RefType)) {
                if (refTy.GetBaseType().IsRef()) {
                    let createdLoad3006 = Load(refTy.GetBaseType(), thisObj, CurrentBlock())
                    thisObj = createdLoad3006
                }
            }
        } else if (!baseTy.IsStruct() || !funcDecl.TestAttr(AstAttribute.MUT)) {
            if (let Some(refTy) <- (thisObj.ty as RefType)) {
                if (!refTy.GetBaseType().IsRef()) {
                    let createdLoad3014 = Load(refTy.GetBaseType(), thisObj, CurrentBlock())
                    thisObj = createdLoad3014
                }
            }
        }
        return thisObj
    }

    public func WrapMemberMethodByLambda(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, ref!: Option<AstNameReferenceExpr> = None): IrVal {
        let topLevelFunc = CurrentFunction()
        let lambdaMangledName = FaithfulTranslatorGenerateLambdaFuncMangleName(topLevelFunc, lambdaWrapperCounter)
        lambdaWrapperCounter++

        let lambdaParamTypes = instFuncType.instParamTys.clone()
        if (!funcDecl.TestAttr(AstAttribute.STATIC)) {
            if (lambdaParamTypes.isEmpty()) {
                throw IllegalStateException("faithful AST2CHIR member wrapper expected receiver parameter")
            }
            lambdaParamTypes.remove(at: 0)
        }
        let lambdaType = builder.context.GetFuncTy(lambdaParamTypes, instFuncType.instRetTy)
        let lambdaBlockGroup = emit.CreateBlockGroup()
        let lambda = emit.CreateLambda(lambdaType, lambdaType, lambdaBlockGroup, CurrentBlock(), isLocalFunc: false,
            identifier: lambdaMangledName, srcCodeIdentifier: funcDecl.identifier.Val())

        let entry = emit.CreateBlock(lambdaBlockGroup)
        emit.body.SetGroupEntry(lambdaBlockGroup, entry)
        for (paramTy in lambdaParamTypes) {
            Remember(emit.CreateParameter(paramTy, INVALID_LOCATION, lambda))
        }
        let retVal = emit.CreateAllocate(builder.context.GetRefTy(instFuncType.instRetTy),
            instFuncType.instRetTy, entry)
        SetGroupReturn(lambdaBlockGroup, retVal)

        let currentBlockBackup = currentBlock
        currentBlock = entry
        let args = LambdaParamValues(lambda)
        let ret = if (instFuncType.isVirtualFuncCall) {
            CreateMemberWrapperInvoke(funcDecl, instFuncType, thisObj, args)
        } else {
            CreateMemberWrapperApply(funcDecl, instFuncType, thisObj, lambda, args, ref)
        }
        emit.CreateStore(CastValueIfNeeded(ret, RequireRefBaseType(retVal)), retVal, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        currentBlock = currentBlockBackup
        return lambda
    }

    private func LambdaParamValues(lambda: IrVal): ArrayList<IrVal> {
        let out = ArrayList<IrVal>()
        for (i in 0..Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len)) {
            out.add(Param(lambda, i))
        }
        return out
    }

    private func CreateMemberWrapperInvoke(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, args: ArrayList<IrVal>): IrVal {
        if (funcDecl.TestAttr(AstAttribute.STATIC)) {
            if (thisObj.isSome()) {
                throw IllegalStateException("faithful AST2CHIR static member wrapper unexpectedly captured receiver")
            }
            let rtti = emit.CreateGetRTTIStatic(builder.context.GetUnitTy(),
                instFuncType.thisType.StripAllRefs(), CurrentBlock())
            let invokeInfo = GenerateInvokeCallContext(instFuncType, rtti, args)
            return emit.CreateInvokeStatic(instFuncType.instRetTy, invokeInfo, CurrentBlock())
        }
        let caller = thisObj ??
            throw IllegalStateException("faithful AST2CHIR virtual member wrapper has no receiver")
        let invokeInfo = GenerateInvokeCallContext(instFuncType, caller, args)
        return emit.CreateInvoke(instFuncType.instRetTy, invokeInfo, CurrentBlock())
    }

    private func CreateMemberWrapperApply(funcDecl: AstFuncDecl, instFuncType: FaithfulInstCalleeInfo,
        thisObj: Option<IrVal>, lambda: IrVal, lambdaArgs: ArrayList<IrVal>, ref: Option<AstNameReferenceExpr>): IrVal {
        let args = lambdaArgs.clone()
        if (let Some(rawThis) <- thisObj) {
            let objExpectedType = AddRefIfFuncIsMutOrClass(instFuncType.instParentCustomTy, funcDecl)
            args.add(TransformThisType(rawThis, objExpectedType, lambda), at: 0)
        }
        if (args.size != instFuncType.instParamTys.size) {
            throw IllegalStateException("faithful AST2CHIR member wrapper argument count mismatch")
        }
        let specialized = Specialization(ref, funcDecl, None)
        let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { instFuncType.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(instFuncType.originalFuncDecl)
        return emit.CreateApply(instFuncType.instRetTy, callee, Call(args: args,
            instTypeArgs: instTypeArgs, thisType: Some(instFuncType.thisType)), CurrentBlock())
    }

    public func GenerateInvokeCallContext(instFuncType: FaithfulInstCalleeInfo, caller: IrVal,
        args: ArrayList<IrVal>, strategy!: OverflowStrategy = OverflowStrategy.THROWING
    ): ArenaInvokeContext {
        // C++ TranslateRefExpr.cpp GenerateInvokeCallContext (09/04): callee is the symbol of originalFuncDecl,
        // not GetExpectedFunc on the receiver type.
        let originalFuncDecl = instFuncType.originalFuncDecl
        let method = GetSymbolTable(originalFuncDecl)
        let overflow = if (IsOverflowOpCall(originalFuncDecl)) { strategy } else { OverflowStrategy.NA }
        return ArenaInvokeContext(method, caller, Call(args: args,
            instTypeArgs: instFuncType.instantiatedTypeArgs, thisType: Some(instFuncType.thisType)),
            overflow: overflow)
    }

    // C++ CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:829-835.
    private func IsOverflowOpCall(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if ((outerDecl as AstInterfaceDecl).isNone()) {
                return false
            }
        } else {
            return false
        }
        return IsOverflowOperator(funcDecl.identifier.Val(),
            TranslatorAST.RequireFuncType(TranslateType(FunctionSignatureNode(funcDecl))))
    }

    private func LocalDeclaredTypes(value: IrVal): ArrayList<Type> {
        let types = GetOutDefDeclaredTypes(shell)
        let outer = types.size
        var expr = emit.DefExpr(value)
        while (expr != ARENA_INVALID_ID) {
            if (let Some(list) <- state.localGenerics.get(expr)) {
                for (i in 0..list.size) { types.add(list[i], at: outer + i) }
            }
            let group = emit.body.ReadBlock(emit.body.ReadLink(expr).parent).group
            expr = emit.body.ReadGroup(group).ownerExpr
        }
        return types
    }
    private func TransformThisType(rawThis: IrVal, expectedTy: Type, curLambda: IrVal): IrVal {
        let rawThisTy = rawThis.ty
        if (rawThisTy == expectedTy) {
            return rawThis
        }
        let parentBlock = emit.body.ReadLink(emit.DefExpr(curLambda)).parent
        if (let Some(refTy) <- (rawThisTy as RefType)) {
            if (refTy.GetBaseType().IsStruct()) {
                CJC_ASSERT(refTy.GetBaseType() == expectedTy)
                let load = Load(expectedTy, rawThis, parentBlock)
                emit.InsertBefore(emit.DefExpr(curLambda), emit.DefExpr(load))
                return load
            }
        }
        return emit.CastOrBox(rawThis, expectedTy, parentBlock, INVALID_LOCATION, before: emit.DefExpr(curLambda))
    }

    private func GetExpectedFuncFromDef(def: CustomTypeDef, funcName: String, instFuncType: FuncType, isStatic: Bool,
        replaceTable: HashMap<GenericType, Type>, funcInstTypeArgs: ArrayList<Type>,
        checkAbstractMethod!: Bool = false): Option<Function> {
        if (let Some(found) <- def.GetExpectedFunc(funcName, instFuncType, isStatic, replaceTable, funcInstTypeArgs,
            builder, checkAbstractMethod)) {
            return found
        }
        return None
    }

    private func GetExactParentType(fuzzyParentType: Type, resolvedFunction: AstFuncDecl, funcType: FuncType,
        funcInstTypeArgs: ArrayList<Type>, checkAbstractMethod: Bool): Option<Type> {
        if (fuzzyParentType.IsNothing()) {
            return fuzzyParentType
        }
        let outerDecl = resolvedFunction.outerDecl.getOrThrow()
        if (outerDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let parentTy = if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
                let extendDecl = (outerDecl as AstExtendDecl).getOrThrow()
                let extendedType = extendDecl.extendedType.getOrThrow()
                TranslateType(extendedType)
            } else {
                TranslateType(outerDecl)
            }
            return parentTy.StripAllRefs()
        }
        let funcName = resolvedFunction.identifier.Val()
        let isStatic = resolvedFunction.TestAttr(AstAttribute.STATIC)
        if (let Some(genericTy) <- (fuzzyParentType as GenericType)) {
            for (upperBound in genericTy.GetUpperBounds()) {
                let upperClassType = ((upperBound as RefType).getOrThrow().GetBaseType() as ClassType).getOrThrow()
                if (let Some(exactParentType) <- GetExactParentType(upperClassType, resolvedFunction, funcType,
                    funcInstTypeArgs, checkAbstractMethod)) {
                    return exactParentType
                }
            }
            return None
        }
        if (let Some(customTy) <- (fuzzyParentType as CustomType)) {
            return GetExactParentType(customTy, funcName, funcType, isStatic, funcInstTypeArgs, checkAbstractMethod)
        }
        let classInstArgs = fuzzyParentType.GetTypeArgs()
        let extendDefs = fuzzyParentType.GetExtends(builder)
        CJC_ASSERT(!extendDefs.isEmpty())
        let replaceTable = HashMap<GenericType, Type>()
        for (extendDef in extendDefs) {
            let classGenericArgs = extendDef.GetExtendedType().getOrThrow().GetTypeArgs()
            CJC_ASSERT(classInstArgs.size == classGenericArgs.size)
            var typeIdx: Int64 = 0
            while (typeIdx < classInstArgs.size) {
                if (let Some(genericTy) <- (classGenericArgs[typeIdx] as GenericType)) {
                    if (!replaceTable.contains(genericTy)) {
                        replaceTable[genericTy] = classInstArgs[typeIdx]
                    }
                }
                typeIdx++
            }
            if (let Some(found) <- GetExpectedFuncFromDef(extendDef, funcName, funcType, isStatic, replaceTable,
                funcInstTypeArgs, checkAbstractMethod: checkAbstractMethod)) {
                if (found.GetWrappedRawMethod().isNone()) {
                    return ReplaceRawGenericArgType(extendDef.GetExtendedType().getOrThrow(), replaceTable, builder)
                }
            }
        }
        for (extendDef in extendDefs) {
            for (ty in extendDef.GetImplementedInterfaceTys()) {
                if (let Some(customTy) <- (ty as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(customTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        return None
    }

    private func GetExactParentType(customTy: CustomType, funcName: String, funcType: FuncType, isStatic: Bool,
        funcInstTypeArgs: ArrayList<Type>, checkAbstractMethod: Bool): Option<Type> {
        let replaceTable = HashMap<GenericType, Type>()
        let classInstArgs = customTy.GetTypeArgs()
        let classGenericArgs = customTy.GetCustomTypeDef().GetGenericTypeParams()
        if (!classGenericArgs.isEmpty()) {
            CJC_ASSERT(classInstArgs.size == classGenericArgs.size)
        }
        var classArgIdx: Int64 = 0
        while (classArgIdx < classGenericArgs.size) {
            replaceTable[classGenericArgs[classArgIdx]] = classInstArgs[classArgIdx]
            classArgIdx++
        }
        if (GetExpectedFuncFromDef(customTy.GetCustomTypeDef(), funcName, funcType, isStatic, replaceTable,
            funcInstTypeArgs, checkAbstractMethod: checkAbstractMethod).isSome()) {
            return customTy
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            let matchResult = TranslatorAST.CollectReplaceTableForExtendedType(extendDef.GetExtendedType().getOrThrow(), customTy,
                replaceTable)
            if (!matchResult) {
                continue
            }
            if (GetExpectedFuncFromDef(extendDef, funcName, funcType, isStatic, replaceTable, funcInstTypeArgs,
                checkAbstractMethod: checkAbstractMethod).isSome()) {
                return ReplaceRawGenericArgType(extendDef.GetExtendedType().getOrThrow(), replaceTable, builder)
            }
        }
        if (let Some(classTy) <- (customTy as ClassType)) {
            if (let Some(superTy) <- classTy.GetClassDef().GetSuperClassTy()) {
                let superClassTy = ReplaceRawGenericArgType(superTy, replaceTable, builder)
                if (let Some(superCustomTy) <- (superClassTy as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        for (ty in customTy.GetCustomTypeDef().GetImplementedInterfaceTys()) {
            let superInterfaceTy = ReplaceRawGenericArgType(ty, replaceTable, builder)
            if (let Some(superCustomTy) <- (superInterfaceTy as CustomType)) {
                if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                    funcInstTypeArgs, checkAbstractMethod)) {
                    return exactParentType
                }
            }
        }
        for (extendDef in customTy.GetCustomTypeDef().GetExtends()) {
            for (ty in extendDef.GetImplementedInterfaceTys()) {
                let superInterfaceTy = ReplaceRawGenericArgType(ty, replaceTable, builder)
                if (let Some(superCustomTy) <- (superInterfaceTy as CustomType)) {
                    if (let Some(exactParentType) <- GetExactParentType(superCustomTy, funcName, funcType, isStatic,
                        funcInstTypeArgs, checkAbstractMethod)) {
                        return exactParentType
                    }
                }
            }
        }
        return None
    }

    private func TranslatePropertyGetter(expr: AstMemberAccess, propDecl: AstPropDecl): IrVal {
        if (propDecl.getters.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR property has no getter: ${propDecl.identifier.Val()}")
        }
        let getter = propDecl.getters[0]
        let resultTy = TranslateType(expr)
        let specialized = Specialization(expr, getter, None)
        let callee = specialized ?? GetSymbolTable(getter)
        if (getter.TestAttr(AstAttribute.STATIC) || propDecl.TestAttr(AstAttribute.STATIC)) {
            let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { TranslateMemberAccessInstArgs(expr) }
            let parentTy = TranslateMemberOwnerType(getter)
            return CreateApplyMaybeWithException(resultTy, callee,
                Call(args: ArrayList<IrVal>(), instTypeArgs: instTypeArgs, thisType: parentTy))
        }
        let thisObj = TranslatePropertyGetterThisObject(expr, getter, callee)
        let args = ArrayList<IrVal>()
        args.add(thisObj)
        return CreateApplyMaybeWithException(resultTy, callee, Call(args: args, thisType: thisObj.ty))
    }

    private func TranslatePropertyGetterThisObject(expr: AstMemberAccess, getter: AstFuncDecl, callee: IrVal): IrVal {
        var thisObj: IrVal
        if (let Some(baseExpr) <- expr.baseExpr) {
            let baseTy = TranslateType(baseExpr)
            if (PropertyGetterNeedsAddress(callee)) {
                thisObj = AddressOfLeftValue(TranslateExprAsLeftValue(baseExpr), baseTy)
            } else {
                thisObj = Translator.TranslateASTNode(baseExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR property getter base produced no value")
            }
            return NormalizeThisObjectForNonStaticMemberFuncCall(thisObj, getter.TestAttr(AstAttribute.MUT))
        }
        if (let Some(_) <- getter.outerDecl) {
            thisObj = GetCurrentThisObject()
            return NormalizeThisObjectForNonStaticMemberFuncCall(thisObj, getter.TestAttr(AstAttribute.MUT))
        }
        throw IllegalStateException("faithful AST2CHIR property getter has no receiver")
    }

    private func PropertyGetterNeedsAddress(callee: IrVal): Bool {
        if (let Some(funcTy) <- (callee.ty as FuncType)) {
            return funcTy.GetNumOfParams() > 0 && funcTy.GetParamType(0).IsRef()
        }
        return false
    }

    private func TranslateConditionBlock(impl: ArenaTranslateWhileExpr): Unit {
        impl.conditionBlock = Some(CreateBlock())
        match (impl.e.sugarKind) {
            case AstSugarKind.FOR_IN_EXPR =>
                SetBlockSkip(impl.conditionBlock.getOrThrow(), SkipKind.SKIP_DCE_WARNING)
            case _ => ()
        }
        let _ = CreateGoto(impl.conditionBlock.getOrThrow(), CurrentBlock())
        currentBlock = impl.conditionBlock
    }

    private func TranslateTrueBlock(impl: ArenaTranslateWhileExpr): BlockId {
        CJC_ASSERT(impl.bodyBlock.isNone())
        loopTargets.Set(impl.e, ArenaLoopTarget(impl.conditionBlock.getOrThrow(), impl.endBlock.getOrThrow(),
            finallyContext.size))
        try (context = ScopeContext(scopeInfo)) {
            if (impl.e.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                context.close()
            } else {
                context.ScopePlus()
            }
            let body = TranslatorAST.RequireBlock(impl.e.body, "while body")
            TranslateSubExprToDiscarded(body)
            impl.bodyBlock = Some(GetBlockByAST(body))
            SetBlockLocation(impl.bodyBlock.getOrThrow(), TranslateLocation(body.begin, body.end))
        }
        let bodyBlockEnd = CurrentBlock()
        let branch = CreateGoto(impl.conditionBlock.getOrThrow(), bodyBlockEnd)
        SetExpressionLocation(branch, TranslateLocation(TranslatorAST.RequireExpr(impl.e.condExpr, "while condition")))
        SetSkipCheck(branch, SkipKind.SKIP_DCE_WARNING)
        loopTargets.Erase(impl.e)
        return impl.bodyBlock.getOrThrow()
    }

    private func TranslateFalseBlock(impl: ArenaTranslateWhileExpr): BlockId {
        return impl.endBlock.getOrThrow()
    }

    private func Translate(expr: AstWhileExpr, impl: ArenaTranslateWhileExpr): Option<IrVal> {
        TranslateConditionBlock(impl)
        try (context = ScopeContext(scopeInfo)) {
            if (expr.TestAttr(AstAttribute.IMPLICIT_ADD)) {
                context.close()
            } else {
                context.ScopePlus()
            }
            impl.endBlock = Some(CreateBlock())
            SetBlockLocation(impl.endBlock.getOrThrow(), TranslateLocation(expr))
            SetBlockSkip(impl.endBlock.getOrThrow(), SkipKind.SKIP_DCE_WARNING)
            let topResult = TranslateCondition(TranslatorAST.RequireExpr(impl.e.condExpr, "while condition"), true, impl)
            if (let Some(topTrueBlock) <- topResult.tb) {
                let _ = CreateGoto(impl.bodyBlock.getOrThrow(), topTrueBlock)
            }
            if (let Some(topFalseBlock) <- topResult.fb) {
                let _ = CreateGoto(impl.endBlock.getOrThrow(), topFalseBlock)
            }
            currentBlock = impl.endBlock
        }
        return None
    }

    public func Visit(expr: AstWhileExpr): Option<IrVal> {
        let impl = ArenaTranslateWhileExpr(expr)
        return Translate(expr, impl)
    }

    public func Visit(expr: AstDoWhileExpr): Option<IrVal> {
        let backupBlock = CurrentBlock()
        let conditionBlock = CreateBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(expr))
        loopTargets.Set(expr, ArenaLoopTarget(conditionBlock, endBlock, finallyContext.size))
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let whileLoc = TranslateLocation(TranslatorAST.RequireExpr(expr.condExpr, "do-while condition"))
            let body = TranslatorAST.RequireBlock(expr.body, "do-while body")
            TranslateSubExprToDiscarded(body)
            let trueBlock = GetBlockByAST(body)
            let gotoCondition = emit.CreateGoTo(conditionBlock, CurrentBlock())
            SetExpressionLocation(gotoCondition, whileLoc)
            SetSkipCheck(gotoCondition, SkipKind.SKIP_DCE_WARNING)
            currentBlock = conditionBlock
            let condition = TranslateExprArg(TranslatorAST.RequireExpr(expr.condExpr, "do-while condition"))
            let conditionType = condition.ty
            CJC_ASSERT(conditionType.IsBoolean() || conditionType.IsNothing() || conditionType.IsGeneric())
            let newConditionBlock = CurrentBlock()
            emit.CreateGoTo(trueBlock, backupBlock)
            let branch = emit.CreateBranch(condition, trueBlock, endBlock, newConditionBlock)
            SetExpressionLocation(branch, whileLoc)
            SetSkipCheck(branch, SkipKind.SKIP_DCE_WARNING)
            currentBlock = endBlock
        }
        return None
    }

    public func Visit(expr: AstForInExpr): Option<IrVal> {
        return match (expr.forInKind) {
            case AstForInKind.FORIN_RANGE => TranslateForInRange(expr)
            case AstForInKind.FORIN_ITER => TranslateForInIter(expr)
            case AstForInKind.FORIN_STRING => TranslateForInString(expr)
            case AstForInKind.FORIN_INVALID => TranslateForInInvalid(expr)
        }
    }

    public func Visit(expr: AstJumpExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let refLoop = expr.refLoop.getOrThrow()
        let loop = loopTargets.Get(refLoop)
        let depth = loop.finallyDepth
        let source = CurrentBlock()
        let isForIn = refLoop.astKind == ASTKind.FOR_IN_EXPR && delayExitSignal.isSome()
        let terminator = if (isForIn) {
            // EXIT belongs to the target loop's body, even for a jump out of a nested loop.
            let group = emit.body.ReadBlock(loop.onContinue).group
            if (finallyContext.size > depth || emit.body.ReadBlock(source).group != group) {
                let resume = emit.CreateBlock(group)
                RouteControlExit(source, resume, depth)
                currentBlock = resume
            }
            UpdateDelayExitSignal(if (expr.isBreak) { 1 } else { 0 })
            emit.CreateExit(None, CurrentBlock())
        } else {
            let target = if (expr.isBreak) { loop.onBreak } else { loop.onContinue }
            if (finallyContext.size > depth) {
                let resume = CreateBlock()
                RouteControlExit(source, resume, depth)
                currentBlock = resume
            }
            emit.CreateGoTo(target, CurrentBlock())
        }
        SetExpressionLocation(terminator, loc)
        currentBlock = emit.CreateBlock(emit.body.ReadBlock(source).group)
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    public func Visit(expr: AstMatchExpr): Option<IrVal> {
        let matchTy = TranslateType(expr)
        let resultLoc: Option<IrVal> = if (HasTypeOfNothing(expr) || matchTy.IsUnit() || matchTy.IsNothing()) {
            None
        } else {
            let createdAllocate3569 = emit.CreateAllocate(builder.context.GetRefTy(matchTy), matchTy, CurrentBlock())
            createdAllocate3569
        }
        if (expr.matchMode) {
            if (CanOptimizeMatchToSwitch(expr)) {
                TranslatorAST.PrintDebugMessage(opts.chirDebugOptimizer, expr)
                TranslateMatchAsTable(expr, resultLoc)
            } else {
                TranslateMatchWithSelector(expr, resultLoc)
            }
        } else {
            TranslateConditionMatches(expr, resultLoc)
        }
        if (let Some(loc) <- resultLoc) {
            return Load(matchTy, loc, CurrentBlock())
        }
        return None
    }

    public func Visit(expr: AstTryExpr): Option<IrVal> {
        if (let Some(desugar) <- expr.desugarExpr) {
            return Translator.TranslateASTNode(desugar, this)
        }
        if (!expr.resourceSpec.isEmpty()) {
            throw IllegalArgumentException(
                "faithful AST2CHIR try-with-resources reached CHIR without after-type-check desugar")
        }
        if (!expr.handlers.isEmpty()) {
            throw IllegalArgumentException(
                "faithful AST2CHIR try-handle reached CHIR without after-type-check desugar")
        }
        if (expr.catchBlocks.isEmpty() && expr.finallyBlock.isNone()) {
            throw IllegalStateException("faithful AST2CHIR TryExpr has neither catch nor finally")
        }
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let tryTy = TranslateType(expr)
        let resultLoc: Option<IrVal> = if (tryTy.IsUnit() || tryTy.IsNothing()) {
            None
        } else {
            let createdAllocate3607 = emit.CreateAllocate(builder.context.GetRefTy(tryTy), tryTy, CurrentBlock())
            createdAllocate3607
        }
        let hasFinally = expr.finallyBlock.isSome()
        var endBlock = emit.CreateBlock(group)
        SetBlockLocation(endBlock, TranslateLocation(expr))
        let continuation = if (hasFinally) {
            finallyContext.add(ArenaFinallyContext())
            CreateBlock()
        } else { endBlock }
        try (context = ScopeContext(scopeInfo)) {
            context.ScopePlus()
            let exceptionBlock = emit.CreateBlock(group)
            tryBodyContext.add(expr)
            tryCatchContext.add(exceptionBlock)
            if (expr.TestAttr(AstAttribute.MACRO_INVOKE_BODY)) {
                let pkgInit = packageInitFunc.getOrThrow()
                let initFnTy = pkgInit.GetFuncType() ??
                    throw IllegalStateException("faithful AST2CHIR package init function has no FuncType")
                let _ = CreateApplyMaybeWithException(initFnTy.GetReturnType(), External(pkgInit), ArenaCallContext())
            }
            let baseBlock = CurrentBlock()
            let tryAstBlock = TranslatorAST.RequireBlock(expr.tryBlock, "try block")
            let tryValue = TranslateExprArg(tryAstBlock)
            // C++ TranslateTryExpr.cpp:54/70 creates both try GoTos at the try location; the exit GoTo is
            // skipped by DCE so a dead fall-through after `return`/`throw` in the try body is not reported.
            let tryLoc = TranslateLocation(expr)
            if (TerminatorOf(baseBlock).isNone()) {
                let createdGoTo3631 = emit.CreateGoTo(GetBlockByAST(tryAstBlock), baseBlock)
                SetExpressionLocation(createdGoTo3631, tryLoc)
            }
            let tryValueLoc = if (AsLocal(tryValue).isSome()) { ValueLocation(tryValue) } else { TranslateLocation(tryAstBlock) }
            if (!HasTypeOfNothing(expr)) {
                StoreTryResult(resultLoc, Some(tryValue), tryValueLoc)
            }
            if (TerminatorOf(CurrentBlock()).isNone()) {
                let createdGoTo3646 = emit.CreateGoTo(endBlock, CurrentBlock())
                SetExpressionLocation(createdGoTo3646, tryLoc)
                SetSkipCheck(createdGoTo3646, SkipKind.SKIP_DCE_WARNING)
            }
            tryCatchContext.remove(at: tryCatchContext.size - 1)

            var pendingExceptionBlock: Option<BlockId> = exceptionBlock
            if (!expr.catchBlocks.isEmpty()) {
                currentBlock = exceptionBlock
                emit.body.SetCatchTypes(exceptionBlock, GetExceptionsForTry(expr).toArray().map({ ty => emit.pool.ImportType(ty) }))
                context.ScopePlus()
                pendingExceptionBlock = TranslateCatchBlocks(expr, resultLoc, endBlock)
            } else {
                emit.body.SetCatchTypes(exceptionBlock, [])
            }

            if (hasFinally) {
                context.ScopePlus()
                TranslateFinally(expr.finallyBlock.getOrThrow(), pendingExceptionBlock ?? exceptionBlock, endBlock, continuation)
                endBlock = continuation
            }

            tryBodyContext.remove(at: tryBodyContext.size - 1)
            currentBlock = endBlock
            if (HasTypeOfNothing(expr)) {
                return None
            }
            if (let Some(loc) <- resultLoc) {
                let result = Load(tryTy, loc, CurrentBlock())
                SetExpressionLocation(result, TranslateLocation(expr))
                var hasLocatedStore = false
                for (user in Users(loc)) {
                    if (ArenaKind(emit.body, user) == ExprKind.STORE && !emit.Decode(emit.body.ReadExpr(user).packedLoc).GetBeginPos().IsZero()) {
                        hasLocatedStore = true
                    }
                }
                if (!hasLocatedStore) { SetSkipCheck(result, SkipKind.SKIP_DCE_WARNING) }
                return result
            }
            return None
        }
        return None
    }

    public func Visit(expr: AstExclaveExpr): Option<IrVal> {
        let outer = CurrentBlock()
        let dest = FunctionOrLambdaReturn()
        let subgroup = emit.CreateBlockGroup()
        let ex = emit.CreateExclave(subgroup, outer)
        let loc = TranslateLocation(expr)
        SetExpressionLocation(ex, loc)
        blockGroupStack.add(subgroup)
        let entry = emit.CreateBlock(subgroup)
        emit.body.SetGroupEntry(subgroup, entry)
        let body = expr.body.getOrThrow()
        let ret = Visit(body)
        CreateGoto(GetBlockByAST(body), entry)
        if ((let Some(value) <- ret) && (let Some(slot) <- dest)) { CreateAndAppendWrappedStore(value, slot, loc) }
        let exit = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(exit, loc)
        SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        currentBlock = CreateBlock()
        emit.maybeUnreachable.add((CurrentBlock(), ex))
        return None
    }

    public func Visit(expr: AstThrowExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let thrownExpr = TranslatorAST.RequireExpr(expr.expr, "throw operand")
        let thrownValue = Translator.TranslateASTNode(thrownExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR throw operand produced no value")
        let terminator = if (let Some(exceptionBlock) <- CurrentTryCatchBlock()) {
            emit.CreateRaiseException(thrownValue, exceptionBlock, CurrentBlock())
        } else {
            emit.CreateRaiseException(thrownValue, CurrentBlock())
        }
        SetExpressionLocation(terminator, loc)
        let group = emit.body.ReadBlock(CurrentBlock()).group
        currentBlock = emit.CreateBlock(group)
        SetBlockLocation(CurrentBlock(), loc)
        emit.maybeUnreachable.add((CurrentBlock(), terminator))
        return None
    }

    public func Visit(expr: AstArrayLit): Option<IrVal> {
        let arrayTy = TranslateType(expr)
        if (arrayTy.IsVArray()) {
            let varrayTy = TranslatorAST.RequireVArrayType(arrayTy)
            let elements = ArrayList<IrVal>()
            for (child in expr.children) {
                let element = TranslateExprArg(child, varrayTy.GetElementType())
                elements.add(element)
            }
            return emit.CreateVArray(arrayTy, elements.toArray(), CurrentBlock())
        }
        if (arrayTy.IsStructArray()) {
            return TranslateStructArray(expr, TranslatorAST.RequireStructType(arrayTy))
        }
        CJC_ASSERT(false)
        return None
    }

    public func Visit(expr: AstArrayExpr): Option<IrVal> {
        let arrayTy = TranslateType(expr)
        if (expr.isValueArray) {
            CJC_ASSERT(expr.args.size == 1)
            CJC_ASSERT(!arrayTy.GetTypeArgs().isEmpty())
            return TranslateVArray(expr, TranslatorAST.RequireVArrayType(arrayTy))
        }
        let rawArrayTy = TranslatorAST.RequireRawArrayType(arrayTy.StripAllRefs())
        if (expr.args.isEmpty()) {
            let sizeValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0),
                CurrentBlock())
            let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
                rawArrayTy.GetElementType(), sizeValue)
            emit.CreateRawArrayLiteralInit(builder.context.GetUnitTy(), rawArrayRef, ArrayList<IrVal>().toArray(),
                CurrentBlock())
            return rawArrayRef
        }
        if (expr.args.size == 1) {
            return TranslateRawArrayByCollection(expr, arrayTy, rawArrayTy)
        }
        CJC_ASSERT(expr.args.size == 2)
        if (expr.initFunc.isNone()) {
            let sizeValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray size"), this) ??
                throw IllegalStateException("faithful AST2CHIR RawArray size produced no value")
            let initValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[1], "RawArray init value"), this) ??
                throw IllegalStateException("faithful AST2CHIR RawArray init value produced no value")
            let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
                rawArrayTy.GetElementType(), sizeValue)
            emit.CreateRawArrayInitByValue(builder.context.GetUnitTy(), rawArrayRef, sizeValue, initValue,
                CurrentBlock())
            return rawArrayRef
        }
        return TranslateRawArrayByLambda(expr, arrayTy, rawArrayTy)
    }

    public func Visit(expr: AstTupleLit): Option<IrVal> {
        let values = ArrayList<IrVal>()
        let tupleType = (RequireAstTy(expr) as AstTupleTy).getOrThrow()
        var idx: Int64 = 0
        while (idx < expr.children.size) {
            let value = TranslateExprArg(expr.children[idx], TranslateType(tupleType.typeArgs[idx], expr.resolvedMode))
            values.add(value)
            idx++
        }
        let tuple = emit.CreateTuple(TranslateType(expr), values.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, TranslateLocation(expr))
        return tuple
    }

    public func Visit(expr: AstSubscriptExpr): Option<IrVal> {
        if (expr.indexExprs.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR SubscriptExpr expects exactly one index")
        }
        if (expr.isTupleAccess) {
            return TranslateTupleAccess(expr)
        }
        if (expr.IsVArrayAccess()) {
            return TranslateVArrayAccess(expr)
        }
        CJC_ASSERT(false)
        return None
    }

    public func Visit(expr: AstTypeConvExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let resultTy = TranslateType(expr)
        let operandExpr = TranslatorAST.RequireExpr(expr.expr, "type conversion operand")
        let operand = TranslateExprArg(operandExpr)
        let sourceTy = RequireAstTy(operandExpr)
        let targetTy = RequireAstTy(expr)
        if (sourceTy.IsFunc() || sourceTy.IsTuple()) {
            return CreateWrappedTypeCast(loc, resultTy, operand, CurrentBlock())
        }
        let overflowStrategy = EffectiveOverflow(expr)
        let mayHaveException = !(targetTy.IsInteger() && overflowStrategy != OverflowStrategy.THROWING)
        if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
            let successBlock = CreateBlock()
            let typeCast = emit.CreateTryNumericCast(resultTy, operand, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(typeCast, loc)
            currentBlock = successBlock
            return typeCast
        }
        let typeCast = emit.CreateNumericCast(resultTy, operand, CurrentBlock(),
            overflowStrategy: overflowStrategy)
        SetExpressionLocation(typeCast, loc)
        return typeCast
    }

    public func Visit(decl: AstVarWithPatternDecl): Option<IrVal> {
        if (currentBlock.isNone()) {
            return globalSymbolTable.TryGet(decl).map({ symbol => External(symbol) })
        }
        if (localConstVars.HasElement(decl)) {
            return None
        }
        let initValue: Option<IrVal> = if (let Some(initializer) <- decl.initializer) {
            let value = TranslateExprArg(initializer)
            SetValueAnnotation(value.id, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
            Some(value)
            } else {
                None
            }
        FlattenVarWithPatternDecl(TranslatorAST.RequirePattern(decl.irrefutablePattern, "var-with-pattern pattern"), initValue)
        return None
    }

    private func TranslateNestedFunc(funcDecl: AstFuncDecl, item!: Option<MonoItem> = None): Option<IrVal> {
        if (funcDecl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ABSTRACT) || IsExternalForeign(funcDecl)) {
            return None
        }
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful AST2CHIR nested FuncDecl has no FuncBody")
        let astBody = funcBody.body ??
            throw IllegalStateException("faithful AST2CHIR nested FuncDecl has no body")
        let lambdaTrans = SetupContextForLambda(astBody, item.map({ found => found.subst }) ?? subst)
        if (funcDecl.overflowStrategy != OverflowStrategy.NA) { lambdaTrans.scopeOverflow = funcDecl.overflowStrategy }
        let funcTy = TranslatorAST.RequireFuncType(lambdaTrans.TranslateType(FunctionSignatureNode(funcDecl)))
        let body = emit.CreateBlockGroup()
        let genericTys = ArrayList<GenericType>()
        if (let Some(generic) <- funcBody.generic) {
            if (item.isNone() && funcDecl.TestAttr(AstAttribute.GENERIC)) {
                for (typeParam in generic.typeParameters) {
                    genericTys.add((TranslateType(typeParam) as GenericType).getOrThrow())
                }
            }
        }
        let identifier = if (let Some(concrete) <- item) { concrete.mangledName }
            else if (subst.isSome()) { CurrentFunction().GetIdentifierWithoutPrefix() + "$local$" + funcDecl.mangledName }
            else if (funcDecl.mangledName.isEmpty()) {
            CurrentFunction().GetIdentifierWithoutPrefix() + "$local$" + funcDecl.identifier.Val()
        } else {
            funcDecl.mangledName
        }
        let lambda = emit.CreateLambda(funcTy, funcTy, body, CurrentBlock(), isLocalFunc: true,
            identifier: identifier, srcCodeIdentifier: funcDecl.identifier.Val(), generics: Array<Type>(genericTys.size, { i => genericTys[i] }))
        SetExpressionLocation(lambda, TranslateLocation(funcDecl))
        if (!genericTys.isEmpty()) { state.localGenerics[emit.DefExpr(lambda)] = genericTys }
        if (HasLocalModifier(funcDecl, AstTokenKind.EXCLAVE)) {
            EnableExprAttr(emit.DefExpr(lambda), Attribute.EXCLAVE)
        }
        if (funcDecl.isConst) {
            SetPayloadWord(lambda, 3, emit.body.WordAt(emit.body.Payload(emit.DefExpr(lambda)), 3) | 2u64)
        }
        let lambdaValue = lambda
        // The template owns the declaration binding for local generic functions.
        if (item.isNone() || !funcDecl.TestAttr(AstAttribute.GENERIC)) {
            localValSymbolTable.Set(funcDecl, lambdaValue)
        }
        if (let Some(concrete) <- item) { state.localInstances[concrete.mangledName] = lambdaValue }
        if (item.isNone() && (let Some(registry) <- mono)) {
            for (specialized in registry.catalog.FindByGenericDecl(funcDecl) where registry.MatchesLexicalScope(specialized, subst)) {
                if (let Some(value) <- state.localInstances.get(specialized.mangledName)) {
                    SetPayloadWord(value, 6, UInt64(emit.DefExpr(lambda)))
                }
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC) && (let Some(lookup) <- clonesOf)) {
            for (inst in lookup(funcDecl)) {
                let expr = GetSymbolTable(inst)
                SetPayloadWord(expr, 6, UInt64(emit.DefExpr(lambda)))
            }
        }
        lambdaTrans.BindLambdaParams(funcBody, lambda, funcTy)
        let hostParams = funcBody.paramLists[0].params
        for (i in 0..hostParams.size) {
            let param = hostParams[i]
            if (let Some(desugarDecl) <- param.desugarDecl) {
                // C++ Translator::TranslateNestedFunc recursively translates a local function's default-parameter
                // functions and records their host lambda (TranslateFuncDecl.cpp:505-514).
                let helperItem = item.flatMap({ host => mono.getOrThrow().catalog.DefaultHelper(host, desugarDecl) })
                let defaultArgFunc = TranslateNestedFunc(desugarDecl, item: helperItem).getOrThrow()
                let host = Param(lambda, i)
                SetPayloadWord(defaultArgFunc, 5, UInt64(host.id))
                emit.body.SetParameterDefaultValue(host.id, defaultArgFunc.id)
                lambdaTrans.SetSymbolTable(desugarDecl, defaultArgFunc)
            }
        }
        lambdaTrans.SetSymbolTable(funcDecl, lambdaValue)
        return lambdaTrans.TranslateLambdaBody(lambda, funcBody,
            hasInitial: funcDecl.TestAttr(AstAttribute.HAS_INITIAL))
    }

    private func BindingFuncParam(funcDecl: AstFuncDecl, fn: Function, entry: BlockId): Unit {
        let body = funcDecl.funcBody.getOrThrow()
        let params = body.paramLists[0].params
        let offset: Int64 = if (params.size < fn.GetNumOfParams()) { 1 } else { 0 }
        CJC_ASSERT(params.size + offset == fn.GetNumOfParams())
        var idx: Int64 = 0
        for (param in params) {
            let value = RootParam(idx + offset)
            localValSymbolTable.Set(param, value)
            let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), value,
                param.identifier.GetRawText(), entry)
            SetExpressionLocation(debugInfo, TranslateLocationWithoutScope(builder.context, param.begin, param.end))
            SetWarning(debugInfo, GetDeclLoc(builder.context, param))
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
                SetSkipCheck(debugInfo, SkipKind.SKIP_DCE_WARNING)
            }
            idx++
        }
    }

    private func BindLambdaParams(funcBody: AstFuncBody, lambda: IrVal, funcTy: FuncType): Unit {
        if (funcBody.paramLists.isEmpty()) {
            return
        }
        let params = funcBody.paramLists[0].params
        let paramTys = funcTy.GetParamTypes()
        var idx: Int64 = 0
        for (param in params) {
            if (idx < paramTys.size) {
                let chirParam = emit.CreateParameter(paramTys[idx],
                    TranslateLocationWithoutScope(builder.context, param.begin, param.end), lambda)
                SetSourceName(chirParam, param.identifier.GetRawText())
                localValSymbolTable.Set(param, Remember(chirParam))
            }
            idx++
        }
    }

    private func CreateLambdaParamDebugs(funcBody: AstFuncBody, lambda: IrVal, entry: BlockId,
        hasInitial!: Bool = false): Unit {
        if (funcBody.paramLists.isEmpty()) {
            return
        }
        let params = funcBody.paramLists[0].params
        let offset: Int64 = if (params.size < Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len)) { 1 } else { 0 }
        CJC_ASSERT(params.size + offset == Int64(emit.body.LambdaParameters(emit.DefExpr(lambda)).len))
        var idx: Int64 = 0
        for (param in params) {
            let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), Param(lambda, idx + offset),
                param.identifier.GetRawText(), entry)
            SetExpressionLocation(debugInfo, TranslateLocationWithoutScope(builder.context, param.begin, param.end))
            SetWarning(debugInfo, GetDeclLoc(builder.context, param))
            if (hasInitial) {
                SetSkipCheck(debugInfo, SkipKind.SKIP_DCE_WARNING)
            }
            idx++
        }
    }

    private func LambdaIdentifier(expr: AstLambdaExpr): String {
        if (subst.isSome()) {
            let ordinal = state.nextLambda
            state.nextLambda++
            return CurrentFunction().GetIdentifierWithoutPrefix() + "$lambda$" + ordinal.toString()
        }
        if (!expr.mangledName.isEmpty()) {
            return expr.mangledName
        }
        let owner = CurrentFunction().GetIdentifierWithoutPrefix()
        let id = lambdaCounter
        lambdaCounter++
        return owner + "$lambda$" + id.toString()
    }

    private func TransShortCircuitAnd(leftValue: IrVal, rightExpr: AstExpr, loc: DebugLocation,
        isImplicitAdd: Bool): Option<IrVal> {
        let boolTy = builder.context.GetBoolTy()
        let allocate = emit.CreateAllocate(builder.context.GetRefTy(boolTy), boolTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        let resultLoc = allocate
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let thenBlock = emit.CreateBlock(parentGroup)
        let elseBlock = emit.CreateBlock(parentGroup)
        let endBlock = emit.CreateBlock(parentGroup)
        let leftType = leftValue.ty
        CJC_ASSERT(leftType.IsBoolean() || leftType.IsNothing() || leftType.IsGeneric())
        let rightLoc = TranslateLocation(rightExpr)
        CreateWrappedBranch(SourceExpr.BINARY, loc, leftValue, thenBlock, elseBlock, CurrentBlock())

        currentBlock = thenBlock
        if (!isImplicitAdd) {
            SetBlockLocation(CurrentBlock(), rightLoc)
        }
        TranslateSubExprToLoc(rightExpr, Some(resultLoc), rightLoc)
        let createdGoTo4292 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4292, loc)

        currentBlock = elseBlock
        let constantFalse = emit.CreateConstant(boolTy, BoolLiteral(false), CurrentBlock())
        SetExpressionLocation(constantFalse, loc)
        CreateAndAppendWrappedStore(constantFalse, resultLoc, CurrentBlock(), loc)
        let createdGoTo4298 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4298, loc)

        currentBlock = endBlock
        let load = Load(boolTy, resultLoc, CurrentBlock())
        SetExpressionLocation(load, loc)
        return load
    }

    private func TransShortCircuitOr(leftValue: IrVal, rightExpr: AstExpr, loc: DebugLocation,
        isImplicitAdd: Bool): Option<IrVal> {
        let boolTy = builder.context.GetBoolTy()
        let allocate = emit.CreateAllocate(builder.context.GetRefTy(boolTy), boolTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        let resultLoc = allocate
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let thenBlock = emit.CreateBlock(parentGroup)
        let elseBlock = emit.CreateBlock(parentGroup)
        let endBlock = emit.CreateBlock(parentGroup)
        let leftType = leftValue.ty
        CJC_ASSERT(leftType.IsBoolean() || leftType.IsNothing() || leftType.IsGeneric())
        let rightLoc = TranslateLocation(rightExpr)
        CreateWrappedBranch(SourceExpr.BINARY, loc, leftValue, thenBlock, elseBlock, CurrentBlock())

        currentBlock = thenBlock
        let createdConstant4323 = emit.CreateConstant(boolTy, BoolLiteral(true), CurrentBlock())
        SetExpressionLocation(createdConstant4323, loc)
        let constantTrue = createdConstant4323
        CreateAndAppendWrappedStore(constantTrue, resultLoc, CurrentBlock(), loc)
        let createdGoTo4325 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4325, loc)

        currentBlock = elseBlock
        if (!isImplicitAdd) {
            SetBlockLocation(CurrentBlock(), rightLoc)
        }
        TranslateSubExprToLoc(rightExpr, Some(resultLoc), rightLoc)
        let createdGoTo4332 = emit.CreateGoTo(endBlock, CurrentBlock())
        SetExpressionLocation(createdGoTo4332, rightLoc)

        currentBlock = endBlock
        let load = Load(boolTy, resultLoc, CurrentBlock())
        SetExpressionLocation(load, loc)
        return load
    }

    private func TranslateForInRange(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in range inExpression")
        if (inExpression.body.size < 4) {
            throw IllegalStateException("faithful AST2CHIR range ForInExpr expects desugared block with 4 nodes")
        }
        let forInRetValLocation = GenerateForInRetValLocation()
        let inductiveVar = Translator.TranslateASTNode(inExpression.body[0], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range induction var produced no value")
        ForInMark(inductiveVar)
        let stopExprVar = Translator.TranslateASTNode(inExpression.body[1], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range stop var produced no value")
        if (let Some(stopLocalVar) <- AsLocal(stopExprVar)) {
            ForInMark(stopLocalVar)
        }
        let condLoc = TranslateLocation(inExpression.body[3])
        let condition = Translator.TranslateASTNode(inExpression.body[3], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in range condition produced no value")
        ForInMark(condition)
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        SetBlockLocation(forInEntryBlock, TranslateLocation(expr.body.getOrThrow().begin, expr.body.getOrThrow().end))
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: false)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInRangeBody(expr, forIn)
        TranslateForInRangeLatch(inExpression.body[2], forIn)
        TranslateForInRangeCond(inExpression.body[3], inductiveVar, stopExprVar, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        let rangeEndBranch = emit.CreateBranch(condition, forInEntryBlock, CurrentBlock(), recordBlock)
        SetBranchSource(rangeEndBranch, SourceExpr.FOR_IN_EXPR)
        SetBlockSkip(CurrentBlock(), SkipKind.SKIP_DCE_WARNING)
        return None
    }

    private func TranslateForInString(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in string inExpression")
        if (inExpression.body.size < 3) {
            throw IllegalStateException("faithful AST2CHIR string ForInExpr expects desugared block with 3 nodes")
        }
        let forInExprBlock = CurrentBlock()
        let forInRetValLocation = GenerateForInRetValLocation()
        let _ = Translator.TranslateASTNode(inExpression, this)
        emit.CreateGoTo(GetBlockByAST(inExpression), forInExprBlock)
        let indexDecl = TranslatorAST.RequireBodyVarDecl(inExpression, 0, "for-in string induction var")
        let endDecl = TranslatorAST.RequireBodyVarDecl(inExpression, 2, "for-in string end var")
        let inductiveVar = GetSymbolTable(indexDecl)
        ForInMark(inductiveVar)
        let condLoc = TranslateLocation(inExpression.body[2])
        let stringSize = GetDerefedValue(GetSymbolTable(endDecl))
        let conditionExpr = emit.CreateBinaryExpression(ExprKind.LT, builder.context.GetBoolTy(),
            GetDerefedValue(inductiveVar), stringSize, CurrentBlock())
        SetSkipCheck(conditionExpr, SkipKind.SKIP_DCE_WARNING)
        ForInMark(conditionExpr)
        let condition = conditionExpr
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: false)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInStringBody(expr, forIn)
        TranslateForInStringLatch(inductiveVar, forIn)
        TranslateForInStringCond(inductiveVar, stringSize, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        let stringEndBranch = emit.CreateBranch(condition, forInEntryBlock, CurrentBlock(), recordBlock)
        SetSkipCheck(stringEndBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(stringEndBranch, SourceExpr.FOR_IN_EXPR)
        return None
    }

    private func TranslateForInInvalid(expr: AstForInExpr): Option<IrVal> {
        if (TranslatorAST.IsClosedRangeOne(expr)) {
            return TranslateForInClosedRangeOne(expr)
        }
        if (let Some(input) <- expr.inExpression && RequireAstTy(input).IsPrimitiveRange()) {
            return TranslateForInPrimitiveRange(expr, input)
        }
        throw IllegalArgumentException("faithful AST2CHIR unsupported ForInExpr kind FORIN_INVALID")
    }

    private func TranslateForInIter(expr: AstForInExpr): Option<IrVal> {
        let inExpression = RequireBlockExpr(expr.inExpression, "for-in iterator inExpression")
        if (inExpression.body.size < 2) {
            throw IllegalStateException("faithful AST2CHIR iterator ForInExpr expects desugared block with 2 nodes")
        }
        let forInRetValLocation = GenerateForInRetValLocation()
        let inductiveVar = Translator.TranslateASTNode(inExpression.body[0], this) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator induction var produced no value")
        let matchExpr = (inExpression.body[1] as AstMatchExpr) ??
            throw IllegalStateException("faithful AST2CHIR iterator ForInExpr expects MatchExpr as second node")
        let matchTy = TranslateType(matchExpr)
        let condLoc = TranslateLocation(inExpression.body[1])
        let iterNextLocation = emit.CreateAllocate(builder.context.GetRefTy(matchTy), matchTy,
            CurrentBlock())
        emit.CreateStore(MakeForInIterNoneValue(matchTy), iterNextLocation, CurrentBlock())
        let recordBlock = CurrentBlock()
        let parentGroup = emit.body.ReadBlock(recordBlock).group
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        InitializeDelayExitSignal(condLoc)
        let forIn = InitForInExprSkeleton(expr, inductiveVar, condVar, isIter: true)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        TranslateForInIterBody(expr, iterNextLocation, forIn)
        TranslateForInIterLatch(matchExpr, iterNextLocation, forIn)
        TranslateForInIterCondition(matchExpr, iterNextLocation, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        emit.CreateGoTo(forInEntryBlock, recordBlock)
        return None
    }

    private func TranslateForInClosedRangeOne(expr: AstForInExpr): Option<IrVal> {
        let beginValue = TranslateClosedRangeBound(expr, 0)
        let endValue = TranslateClosedRangeBound(expr, 1)
        let isIncrement = TranslatorAST.IsClosedRangeIncrement(expr)
        let preCondKind = if (isIncrement) { ExprKind.LE } else { ExprKind.GE }
        let preCond = emit.CreateBinaryExpression(preCondKind, builder.context.GetBoolTy(),
            beginValue, endValue, CurrentBlock())
        let one = emit.CreateConstant(beginValue.ty, IntLiteral(1), CurrentBlock())
        let op = if (isIncrement) { ExprKind.ADD } else { ExprKind.SUB }
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let preCondTrueBlock = emit.CreateBlock(parentGroup)
        let preCondFalseBlock = emit.CreateBlock(parentGroup)
        SetBlockSkip(preCondFalseBlock, SkipKind.SKIP_DCE_WARNING)
        let preCondBranch = emit.CreateBranch(preCond, preCondTrueBlock, preCondFalseBlock, CurrentBlock())
        SetBranchSource(preCondBranch, SourceExpr.FOR_IN_EXPR)

        currentBlock = preCondTrueBlock
        TranslateScalarForIn(expr, beginValue, endValue, op, one, preCondFalseBlock)
        return None
    }

    private func TranslateForInPrimitiveRange(expr: AstForInExpr, input: AstExpr): Option<IrVal> {
        let (beginValue, endValue, step, closed, direction) = PrimitiveRangeOperands(input)
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let run = emit.CreateBlock(parentGroup)
        let done = emit.CreateBlock(parentGroup)
        SetBlockSkip(done, SkipKind.SKIP_DCE_WARNING)
        let lastSlot = emit.CreateAllocate(builder.context.GetRefTy(beginValue.ty), beginValue.ty, CurrentBlock())
        if (let Some(increasing) <- direction) {
            PreparePrimitiveRange(beginValue, endValue, step, closed, increasing, lastSlot, run, done)
        } else {
            let forward = emit.CreateBlock(parentGroup)
            let backward = emit.CreateBlock(parentGroup)
            let zero = emit.CreateConstant(step.ty, IntLiteral(0), CurrentBlock())
            let increasing = emit.CreateBinaryExpression(ExprKind.GT, builder.context.GetBoolTy(),
                step, zero, CurrentBlock())
            emit.CreateBranch(increasing, forward, backward, CurrentBlock())
            currentBlock = forward
            PreparePrimitiveRange(beginValue, endValue, step, closed, true, lastSlot, run, done)
            currentBlock = backward
            PreparePrimitiveRange(beginValue, endValue, step, closed, false, lastSlot, run, done)
        }
        currentBlock = run
        let last = Load(beginValue.ty, lastSlot, CurrentBlock())
        let stride = EmitWrappingIntegerCast(beginValue.ty, step)
        TranslateScalarForIn(expr, beginValue, last, ExprKind.ADD, stride, done)
        return None
    }

    private func PrimitiveRangeOperands(input: AstExpr): (IrVal, IrVal, IrVal, IrVal, Option<Bool>) {
        let boolTy = builder.context.GetBoolTy()
        let stepTy = builder.context.GetInt64Ty()
        if (let Some(range) <- (input as AstRangeExpr) &&
            let Some(start) <- range.startExpr && let Some(stop) <- range.stopExpr &&
            RequireAstTy(start).IsInteger() && RequireAstTy(stop).IsInteger() &&
            let Some(stepExpr) <- range.stepExpr && stepExpr.isConst) {
            let step = stepExpr.constNumValue.asInt.`Int64`()
            if (step != 0) {
                let beginValue = GetDerefedValue(TranslateExprArg(start))
                let endValue = GetDerefedValue(TranslateExprArg(stop))
                let stepValue = emit.CreateConstant(stepTy, IntLiteral(step), CurrentBlock())
                let closed = emit.CreateConstant(boolTy, BoolLiteral(range.isClosed), CurrentBlock())
                return (beginValue, endValue, stepValue, closed, Some(step > 0))
            }
        }
        // Evaluate the complete operand once. Its constructor performs the zero-step check
        // after evaluating the bounds and step, and can unwind to the surrounding handler.
        let value = GetDerefedValue(TranslateExprArg(input))
        let elemTy = TranslateType(RequireAstTy(input).typeArgs[0])
        return (emit.CreateFieldByName(elemTy, value, ["start"], CurrentBlock()),
            emit.CreateFieldByName(elemTy, value, ["end"], CurrentBlock()),
            emit.CreateFieldByName(stepTy, value, ["step"], CurrentBlock()),
            emit.CreateFieldByName(boolTy, value, ["isClosed"], CurrentBlock()), None)
    }

    private func EmitWrappingIntegerCast(ty: Type, value: IrVal): IrVal {
        if (refEq(ty, value.ty)) { return value }
        return emit.CreateNumericCast(ty, value, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
    }

    private func PreparePrimitiveRange(beginValue: IrVal, endValue: IrVal, step: IrVal, closed: IrVal,
        increasing: Bool, lastSlot: IrVal, run: BlockId, done: BlockId): Unit {
        let boolTy = builder.context.GetBoolTy()
        let uintTy = builder.context.GetUInt64Ty()
        let earlier = if (increasing) { beginValue } else { endValue }
        let later = if (increasing) { endValue } else { beginValue }
        let earlierBits = EmitWrappingIntegerCast(uintTy, earlier)
        let laterBits = EmitWrappingIntegerCast(uintTy, later)
        let stepBits = EmitWrappingIntegerCast(uintTy, step)
        let sub = { left: IrVal, right: IrVal =>
            emit.CreateBinaryExpression(ExprKind.SUB, uintTy, left, right, CurrentBlock(),
                overflowStrategy: OverflowStrategy.WRAPPING)
        }
        let stride = if (increasing) { stepBits } else {
            sub(emit.CreateConstant(uintTy, IntLiteral(0), CurrentBlock()), stepBits)
        }
        // The ordered distance fits in UInt64, even from Int64.Min to Int64.Max.
        // Subtract one for an exclusive bound before rounding down to a stride.
        let one = emit.CreateConstant(uintTy, IntLiteral(1), CurrentBlock())
        let skipEnd = sub(one, EmitWrappingIntegerCast(uintTy, closed))
        let distance = sub(sub(laterBits, earlierBits), skipEnd)
        let remainder = if (let Some(handler) <- CurrentTryCatchBlock()) {
            let success = CreateBlock()
            let value = emit.CreateTryBinaryExpression(uintTy, ExprKind.MOD, distance, stride,
                success, handler, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
            currentBlock = success
            value
        } else {
            emit.CreateBinaryExpression(ExprKind.MOD, uintTy, distance, stride, CurrentBlock(),
                overflowStrategy: OverflowStrategy.WRAPPING)
        }
        let offset = emit.CreateBinaryExpression(ExprKind.ADD, uintTy, skipEnd, remainder,
            CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
        let endBits = if (increasing) { laterBits } else { earlierBits }
        let lastBits = emit.CreateBinaryExpression(if (increasing) { ExprKind.SUB } else { ExprKind.ADD },
            uintTy, endBits, offset, CurrentBlock(), overflowStrategy: OverflowStrategy.WRAPPING)
        emit.CreateStore(EmitWrappingIntegerCast(beginValue.ty, lastBits), lastSlot, CurrentBlock())

        let ordered = emit.CreateBinaryExpression(ExprKind.LE, boolTy, earlier, later, CurrentBlock())
        let distinct = emit.CreateBinaryExpression(ExprKind.NOTEQUAL, boolTy, earlier, later, CurrentBlock())
        let included = emit.CreateBinaryExpression(ExprKind.BITOR, boolTy, closed, distinct, CurrentBlock())
        let nonempty = emit.CreateBinaryExpression(ExprKind.BITAND, boolTy, ordered, included, CurrentBlock())
        let branch = emit.CreateBranch(nonempty, run, done, CurrentBlock())
        SetBranchSource(branch, SourceExpr.FOR_IN_EXPR)
    }

    private func TranslateScalarForIn(expr: AstForInExpr, beginValue: IrVal, lastValue: IrVal, update: ExprKind,
        step: IrVal, continuation: BlockId): Unit {
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let iterVar = CreateClosedRangeIterVar(expr, beginValue)
        let forInEntryBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(forInEntryBlock, CurrentBlock())
        currentBlock = forInEntryBlock
        let condVar = InitializeCondVar()
        let condLoc = TranslateLocation(TranslatorAST.RequireExpr(expr.inExpression, "closed-range for-in inExpression"))
        InitializeDelayExitSignal(condLoc)
        let forInRetValLocation = GenerateForInRetValLocation()
        let forIn = InitForInClosedRangeExprSkeleton(expr, iterVar, condVar)
        if (let Some(retValLocation) <- forInRetValLocation) {
            forInExprReturnMap[forIn.id] = retValLocation
        }

        let iterValue = TranslateForInClosedRangeBody(expr, iterVar, forIn)
        TranslateForInClosedRangeCond(expr, iterValue, lastValue, condVar, forIn)
        TranslateForInClosedRangeLatch(iterVar, iterValue, update, step, condVar, forIn)

        let endBlock = emit.CreateBlock(parentGroup)
        emit.CreateGoTo(endBlock, forInEntryBlock)
        currentBlock = endBlock
        UpdateDelayExitSignalInForInEnd(forIn)
        emit.CreateGoTo(continuation, CurrentBlock())
        currentBlock = continuation
    }

    private func InitForInExprSkeleton(expr: AstForInExpr, inductiveVar: IrVal, condVar: IrVal,
        isIter!: Bool): IrVal {
        let forInLoc = TranslateLocation(expr)
        let bodyBlockGroup = emit.CreateBlockGroup()
        let latchBlockGroup = emit.CreateBlockGroup()
        let condBlockGroup = emit.CreateBlockGroup()
        let groups = [bodyBlockGroup, latchBlockGroup, condBlockGroup]
        let resultTy = TranslateType(expr)
        let forIn = if (isIter) {
            let createdForInIter4534 = emit.CreateForInIter(resultTy, inductiveVar, condVar, groups, CurrentBlock())
            createdForInIter4534
        } else {
            let createdForInRange4536 = emit.CreateForInRange(resultTy, inductiveVar, condVar, groups, CurrentBlock())
            createdForInRange4536
        }
        SetExpressionLocation(forIn, forInLoc)
        let bodyEntryBlock = emit.CreateBlock(bodyBlockGroup)
        loopTargets.Set(expr, ArenaLoopTarget(bodyEntryBlock, bodyEntryBlock, finallyContext.size))
        let bodyLoc = TranslateLocation(expr.body.getOrThrow())
        SetBlockLocation(bodyEntryBlock, bodyLoc)
        emit.body.SetGroupEntry(bodyBlockGroup, bodyEntryBlock)
        let latchEntryBlock = emit.CreateBlock(latchBlockGroup)
        SetBlockLocation(latchEntryBlock, ValueLocation(inductiveVar))
        emit.body.SetGroupEntry(latchBlockGroup, latchEntryBlock)
        let condEntryBlock = emit.CreateBlock(condBlockGroup)
        emit.body.SetGroupEntry(condBlockGroup, condEntryBlock)
        SetBlockLocation(condEntryBlock, bodyLoc)
        return forIn
    }

    private func InitForInClosedRangeExprSkeleton(expr: AstForInExpr, inductiveVar: IrVal,
        condVar: IrVal): IrVal {
        let bodyBlockGroup = emit.CreateBlockGroup()
        let latchBlockGroup = emit.CreateBlockGroup()
        let condBlockGroup = emit.CreateBlockGroup()
        let groups = [bodyBlockGroup, latchBlockGroup, condBlockGroup]
        let resultTy = TranslateType(expr)
        let forIn = emit.CreateForInClosedRange(resultTy, inductiveVar, condVar, groups, CurrentBlock())
        let bodyEntryBlock = emit.CreateBlock(bodyBlockGroup)
        loopTargets.Set(expr, ArenaLoopTarget(bodyEntryBlock, bodyEntryBlock, finallyContext.size))
        emit.body.SetGroupEntry(bodyBlockGroup, bodyEntryBlock)
        emit.body.SetGroupEntry(latchBlockGroup, emit.CreateBlock(latchBlockGroup))
        let condEntryBlock = emit.CreateBlock(condBlockGroup)
        SetBlockAnnotation(condEntryBlock, CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN, 1)
        emit.body.SetGroupEntry(condBlockGroup, condEntryBlock)
        return forIn
    }

    private func TranslateForInRangePatternDecl(pattern: AstPattern): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            if (let Some(varDecl) <- varPattern.varDecl) {
                let _ = Translator.TranslateASTNode(varDecl, this)
            }
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                TranslateForInRangePatternDecl(realPattern)
                return
            }
            throw IllegalStateException("faithful AST2CHIR unresolved VarOrEnumPattern in range ForInExpr")
        }
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            HandleTupleOrEnumPatternDecl(enumPattern, enumPattern.patterns, None, isLocalPattern: true)
            return
        }
    }

    private func TranslateForInRangeBody(expr: AstForInExpr, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            TranslateForInRangePatternDecl(pattern)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterBody(expr: AstForInExpr, iterNextLocation: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            let iterNextValue = GetDerefedValue(iterNextLocation)
            BindPatternValues(pattern, iterNextValue)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringBody(expr: AstForInExpr, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string body has no entry block")
        if (let Some(pattern) <- expr.pattern) {
            TranslateForInRangePatternDecl(pattern)
        }
        TranslateForInBodyBlockGroup(expr)
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeBody(expr: AstForInExpr, iterVar: IrVal, forIn: IrVal): IrVal {
        blockGroupStack.add(Part(forIn, 0))
        currentBlock = Entry(Part(forIn, 0)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range body has no entry block")
        let iterValue = Load(RequireRefBaseType(iterVar), iterVar, CurrentBlock())
        if (let Some(pattern) <- expr.pattern) {
            if (let Some(varDecl) <- TranslatorAST.ForInPatternVarDecl(pattern)) {
                localValSymbolTable.Set(varDecl, iterValue)
            }
        }
        TranslateForInBodyBlockGroup(expr)
        if (let Some(pattern) <- expr.pattern) {
            if (let Some(varDecl) <- TranslatorAST.ForInPatternVarDecl(pattern)) {
                localValSymbolTable.Erase(varDecl)
            }
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
        return iterValue
    }

    private func TranslateForInBodyBlockGroup(expr: AstForInExpr): Unit {
        if (let Some(guardExpr) <- expr.patternGuard) {
            let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
            let bodyBlock = emit.CreateBlock(parentGroup)
            let continueBlock = emit.CreateBlock(parentGroup)
            let guardValue = Translator.TranslateASTNode(guardExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR for-in guard produced no value")
            emit.CreateBranch(guardValue, bodyBlock, continueBlock, CurrentBlock())
            currentBlock = continueBlock
            emit.CreateExit(None, CurrentBlock())
            currentBlock = bodyBlock
        }
        if (let Some(body) <- expr.body) {
            let prevBlock = CurrentBlock()
            let _ = Translator.TranslateASTNode(body, this)
            if (TerminatorOf(prevBlock).isNone()) {
                emit.CreateGoTo(GetBlockByAST(body), prevBlock)
            }
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
    }

    private func TranslateForInRangeLatch(updateNode: AstNode, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let _ = Translator.TranslateASTNode(updateNode, this)
        if (TerminatorOf(CurrentBlock()).isNone()) {
            emit.CreateExit(None, CurrentBlock())
        }
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringLatch(inductiveVar: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let inductiveValue = GetDerefedValue(inductiveVar)
        let inductiveTy = inductiveValue.ty
        let oneExpr = emit.CreateConstant(inductiveTy, IntLiteral(1), CurrentBlock())
        ForInMark(oneExpr)
        let one = oneExpr
        let plusOneExpr = emit.CreateBinaryExpression(ExprKind.ADD, inductiveTy, inductiveValue, one,
            CurrentBlock())

        ForInMark(plusOneExpr)
        let plusOne = plusOneExpr
        emit.CreateStore(plusOne, inductiveVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeLatch(iterVar: IrVal, iterValue: IrVal, op: ExprKind, step: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())
        SetSkipCheck(delayExitBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        let delayExit = emit.CreateExit(None, CurrentBlock())
        SetSkipCheck(delayExit, SkipKind.SKIP_FORIN_EXIT)
        currentBlock = falseBlock
        let updateBlock = emit.CreateBlock(Part(forIn, 1))
        let exitBlock = emit.CreateBlock(Part(forIn, 1))
        let condValue = Load(builder.context.GetBoolTy(), condVar, CurrentBlock())
        let condBranch = emit.CreateBranch(condValue, updateBlock, exitBlock, CurrentBlock())
        SetBlockSkip(updateBlock, SkipKind.SKIP_DCE_WARNING)
        SetSkipCheck(condBranch, SkipKind.SKIP_DCE_WARNING)
        SetBranchSource(condBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = updateBlock
        let iterTy = iterValue.ty
        let newValue = emit.CreateBinaryExpression(op, iterTy, iterValue, step, CurrentBlock(),
            overflowStrategy: OverflowStrategy.WRAPPING)
        emit.CreateStore(newValue, iterVar, CurrentBlock())
        emit.CreateGoTo(exitBlock, CurrentBlock())
        currentBlock = exitBlock
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterLatch(matchExpr: AstMatchExpr, iterNextLocation: IrVal, forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 1))
        currentBlock = Entry(Part(forIn, 1)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator latch has no entry block")
        let trueBlock = emit.CreateBlock(Part(forIn, 1))
        let falseBlock = emit.CreateBlock(Part(forIn, 1))
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
        let selector = Translator.TranslateASTNode(TranslatorAST.RequireExpr(matchExpr.selector, "iterator next selector"), this) ??
            throw IllegalStateException("faithful AST2CHIR iterator next selector produced no value")
        emit.CreateStore(selector, iterNextLocation, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInRangeCond(conditionNode: AstNode, inductiveVar: IrVal, stopExprVar: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        let _ = inductiveVar
        let _ = stopExprVar
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = Translator.TranslateASTNode(conditionNode, this) ??
            throw IllegalStateException("faithful AST2CHIR range condition in cond group produced no value")
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInIterCondition(matchExpr: AstMatchExpr, iterNextLocation: IrVal, condVar: IrVal,
        forIn: IrVal): Unit {
        let _ = matchExpr
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in iterator cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let tag = GetEnumTagValueFromValue(GetDerefedValue(iterNextLocation))
        let hasValue = emit.CreateUnaryExpression(ExprKind.NOT, builder.context.GetBoolTy(), tag,
            CurrentBlock())
        emit.CreateStore(hasValue, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInStringCond(inductiveVar: IrVal, stringSize: IrVal, condVar: IrVal,
        forIn: IrVal): Unit {
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in string cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = emit.CreateBinaryExpression(ExprKind.LT, builder.context.GetBoolTy(),
            GetDerefedValue(inductiveVar), stringSize, CurrentBlock())
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInClosedRangeCond(expr: AstForInExpr, iterValue: IrVal, iterEnd: IrVal,
        condVar: IrVal, forIn: IrVal): Unit {
        let _ = expr
        blockGroupStack.add(Part(forIn, 2))
        currentBlock = Entry(Part(forIn, 2)) ??
            throw IllegalStateException("faithful AST2CHIR for-in closed range cond has no entry block")
        TranslateForInCondControlFlow(condVar)
        let condition = emit.CreateBinaryExpression(ExprKind.NOTEQUAL, builder.context.GetBoolTy(),
            iterValue, iterEnd, CurrentBlock())
        emit.CreateStore(condition, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        blockGroupStack.remove(at: blockGroupStack.size - 1)
    }

    private func TranslateForInCondControlFlow(condVar: IrVal): Unit {
        let trueBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
        let falseBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        DecreaseDelayExitSignal()
        let constantFalseExpr = emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(false), CurrentBlock())
        ForInMark(constantFalseExpr)
        let constantFalse = constantFalseExpr
        emit.CreateStore(constantFalse, condVar, CurrentBlock())
        emit.CreateExit(None, CurrentBlock())
        currentBlock = falseBlock
    }

    private func UpdateDelayExitSignalInForInEnd(forIn: IrVal): Unit {
        let parentGroup = emit.body.ReadBlock(CurrentBlock()).group
        let trueBlock = emit.CreateBlock(parentGroup)
        let falseBlock = emit.CreateBlock(parentGroup)
        let delayExitBranch = emit.CreateBranch(DelayExitSignalGreaterThanZero(), trueBlock, falseBlock,
            CurrentBlock())

        SetBranchSource(delayExitBranch, SourceExpr.FOR_IN_EXPR)
        currentBlock = trueBlock
        DecreaseDelayExitSignal()
        RestoreForInRetValIfNeeded(forIn)
        let forInExit = emit.CreateExit(None, CurrentBlock())
        SetSkipCheck(forInExit, SkipKind.SKIP_FORIN_EXIT)
        currentBlock = falseBlock
    }

    private func InitializeCondVar(): IrVal {
        let condVarExpr = emit.CreateAllocate(builder.context.GetRefTy(builder.context.GetBoolTy()),
            builder.context.GetBoolTy(), CurrentBlock())

        ForInMark(condVarExpr)
        let condVar = condVarExpr
        let constantTrueExpr = emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(true), CurrentBlock())
        ForInMark(constantTrueExpr)
        let constantTrue = constantTrueExpr
        emit.CreateStore(constantTrue, condVar, CurrentBlock())
        return condVar
    }

    private func InsideForIn(): Bool {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - 1 - n]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { return false }
            if (emit.IsForIn(owner)) { return true }
        }
        return false
    }

    private func InitializeDelayExitSignal(loc: DebugLocation): Unit {
        if (!InsideForIn()) {
            let signalExpr = emit.CreateAllocate(builder.context.GetRefTy(builder.context.GetInt64Ty()),
                builder.context.GetInt64Ty(), CurrentBlock())
            SetExpressionLocation(signalExpr, loc)
            ForInMark(signalExpr)
            let signal = signalExpr
            delayExitSignal = signal
            let zero = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0), CurrentBlock())
            emit.CreateStore(zero, signal, CurrentBlock())
        }
    }

    private func DelayExitSignalGreaterThanZero(): IrVal {
        let signalLoad = Load(builder.context.GetInt64Ty(), RequireDelayExitSignal(), CurrentBlock())
        ForInMark(signalLoad)
        let signalValue = signalLoad
        let zero = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0), CurrentBlock())
        let isNeedExit = emit.CreateBinaryExpression(ExprKind.GT, builder.context.GetBoolTy(), signalValue, zero,
            CurrentBlock())
        SetSkipCheck(isNeedExit, SkipKind.SKIP_DCE_WARNING)
        ForInMark(isNeedExit)
        return isNeedExit
    }

    private func DecreaseDelayExitSignal(): Unit {
        let signal = RequireDelayExitSignal()
        let signalLoad = Load(builder.context.GetInt64Ty(), signal, CurrentBlock())
        ForInMark(signalLoad)
        let signalValue = signalLoad
        let oneExpr = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(1), CurrentBlock())
        ForInMark(oneExpr)
        let one = oneExpr
        let decreasedExpr = emit.CreateBinaryExpression(ExprKind.SUB, builder.context.GetInt64Ty(), signalValue,
            one, CurrentBlock())

        ForInMark(decreasedExpr)
        let decreased = decreasedExpr
        emit.CreateStore(decreased, signal, CurrentBlock())
    }

    private func UpdateDelayExitSignal(level: Int64): Unit {
        let levelValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(level),
            CurrentBlock())
        emit.CreateStore(levelValue, RequireDelayExitSignal(), CurrentBlock())
    }

    private func UpdateDelayExitSignalForReturnIfNeeded(): Unit {
        let level = CalculateDelayExitLevelForReturn()
        if (level > 0 && delayExitSignal.isSome()) {
            UpdateDelayExitSignal(level)
        }
    }

    private func RouteControlExit(source: BlockId, target: BlockId, depth: Int64): Unit {
        if (finallyContext.size > depth) {
            finallyContext[finallyContext.size - 1].exits.add((source, target, depth))
        } else {
            emit.CreateGoTo(target, source)
        }
    }

    private func CalculateDelayExitLevelForReturn(): Int64 {
        var level = 0i64
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner == ARENA_INVALID_ID || ArenaKind(emit.body, owner) == ExprKind.LAMBDA) { break }
            if (emit.IsForIn(owner)) { level += 2 }
        }
        return level
    }

    private func RequireDelayExitSignal(): IrVal {
        return delayExitSignal ?? throw IllegalStateException("faithful AST2CHIR for-in delay-exit signal missing")
    }

    private func TranslateClosedRangeBound(expr: AstForInExpr, argIndex: Int64): IrVal {
        let inExpr = TranslatorAST.RequireExpr(expr.inExpression, "for-in closed range inExpression")
        let boundExpr = TranslatorAST.ClosedRangeBoundExpr(inExpr, argIndex)
        let value = Translator.TranslateASTNode(boundExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR closed range bound produced no value")
        return GetDerefedValue(value)
    }

    private func CreateClosedRangeIterVar(expr: AstForInExpr, beginValue: IrVal): IrVal {
        let _ = expr
        let iterTy = beginValue.ty
        let iterVarExpr = emit.CreateAllocate(builder.context.GetRefTy(iterTy), iterTy, CurrentBlock())
        ForInMark(iterVarExpr)
        let iterVar = iterVarExpr
        emit.CreateStore(beginValue, iterVar, CurrentBlock())
        return iterVar
    }

    private func GenerateForInRetValLocation(): Option<IrVal> {
        let funcRetValLocation = GetOuterBlockGroupReturnValLocation() ?? return None
        // A constructor's receiver lives in its single return slot even across
        // delayed exits. Do not introduce a null-initialized for-in return copy.
        if (ConstructorReturnsReceiver(CurrentFunction()) &&
            GroupReturn(emit.body.RootGroup()).getOrThrow().id == funcRetValLocation.id) {
            return None
        }
        let forInType = RequireRefBaseType(funcRetValLocation)
        if (forInType.IsNothing() || forInType.IsUnit()) {
            return None
        }
        let retValExpr = emit.CreateAllocate(builder.context.GetRefTy(forInType), forInType, CurrentBlock())
        ForInMark(retValExpr)
        let retValLocation = retValExpr
        let nullVal = emit.CreateConstant(forInType, NullLiteral(), CurrentBlock())
        emit.CreateStore(nullVal, retValLocation, CurrentBlock())
        return Some(retValLocation)
    }

    private func GetOuterBlockGroupReturnValLocation(): Option<IrVal> {
        for (n in 0..blockGroupStack.size) {
            let group = blockGroupStack[blockGroupStack.size - n - 1]
            let owner = emit.body.ReadGroup(group).ownerExpr
            if (owner != ARENA_INVALID_ID && emit.IsForIn(owner)) {
                if (let Some(result) <- forInExprReturnMap.get(emit.body.ReadExpr(owner).result)) { return result }
            }
        }
        return FunctionOrLambdaReturn()
    }

    private func StoreReturnExprValueIfNeeded(expr: AstReturnExpr, value: IrVal): Unit {
        if (let Some(returnLocation) <- GetOuterBlockGroupReturnValLocation()) {
            if (ConstructorReturnsReceiver(CurrentFunction()) &&
                GroupReturn(emit.body.RootGroup()).getOrThrow().id == returnLocation.id) {
                return
            }
            if (expr.TestAttr(AstAttribute.COMPILER_ADD)) {
                CreateAndAppendWrappedStore(value, returnLocation)
            } else {
                CreateAndAppendWrappedStore(value, returnLocation, TranslateLocation(expr))
            }
        }
    }

    private func RestoreForInRetValIfNeeded(forIn: IrVal): Unit {
        let funcRetValLocation = GetOuterBlockGroupReturnValLocation() ?? return
        let forInResult = forIn
        if (!forInExprReturnMap.contains(forInResult.id)) {
            return
        }
        let forInRetValLocation = forInExprReturnMap[forInResult.id]
        let forInRetVal = Load(RequireRefBaseType(forInRetValLocation),
            forInRetValLocation, CurrentBlock())
        emit.CreateStore(CastValueIfNeeded(forInRetVal, RequireRefBaseType(funcRetValLocation)),
            funcRetValLocation, CurrentBlock())
    }

    private func MakeForInIterNoneValue(optionTy: Type): IrVal {
        let noneTag = CreateEnumSelectorConstantForName(optionTy, "None")
        let values = ArrayList<IrVal>()
        values.add(noneTag)
        return emit.CreateTuple(optionTy, values.toArray(), CurrentBlock())
    }

    private func GetEnumTagValueFromValue(value: IrVal): IrVal {
        let path = ArrayList<UInt64>()
        path.add(0u64)
        let selectorTy = GetEnumSelectorType(value.ty)
        return emit.CreateField(selectorTy, value, path.toArray(), CurrentBlock())
    }

    private func TranslateSubExprAsValue(node: AstNode): Option<IrVal> {
        let value = Translator.TranslateASTNode(node, this)
        if (let Some(result) <- value) {
            if (let Some(_) <- (node as AstExpr)) {
                return Some(GetDerefedValue(result, TranslateLocation(node)))
            }
        }
        return value
    }

    private func CurrentFunction(): Function {
        return currentFunc ?? throw IllegalStateException("faithful AST2CHIR has no current function")
    }

    private func EmitImplicitFunctionExit(fn: Function, value: Option<IrVal>): Unit {
        if (let Some(retValue) <- value) {
            StoreReturnValueIfNeeded(fn, retValue)
        }
        emit.CreateExit(None, CurrentBlock())
    }

    private func EmitImplicitLambdaExit(lambda: IrVal, value: Option<IrVal>): Unit {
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

    private func StoreTryResult(location: Option<IrVal>, value: Option<IrVal>, debugLoc: DebugLocation): Unit {
        if (let Some(resultLoc) <- location) {
            if (let Some(result) <- value) {
                CreateAndAppendWrappedStore(GetDerefedValue(result, debugLoc), resultLoc, debugLoc)
            }
        }
    }

    private func GetFirstNothingTypeArgIndex(args: Array<IrVal>): Option<Int64> {
        var index: Int64 = 0
        for (arg in args) {
            if (arg.ty.IsNothing()) {
                return Some(index)
            }
            index++
        }
        return None
    }

    private func FinalizeNothingCallArguments(call: IrVal, callLoc: DebugLocation, warningLoc: DebugLocation): Unit {
        SetWarning(call, warningLoc)
        let exit = emit.CreateExit(None, CurrentBlock())
        SetExpressionLocation(exit, callLoc)
        currentBlock = CreateBlock()
        SetBlockLocation(CurrentBlock(), callLoc)
    }

    private func HasTypeOfNothing(expr: AstTryExpr): Bool {
        if (!RequireAstTy(TranslatorAST.RequireBlock(expr.tryBlock, "try block")).IsNothing()) {
            return false
        }
        for (catchBlock in expr.catchBlocks) {
            if (!RequireAstTy(catchBlock).IsNothing()) {
                return false
            }
        }
        return true
    }

    private func CurrentTryCatchBlock(): Option<BlockId> {
        if (tryCatchContext.isEmpty()) {
            return None
        }
        return tryCatchContext[tryCatchContext.size - 1]
    }

    private func ExceptionValueTypeForTry(expr: AstTryExpr): Type {
        let _ = expr
        return BaseExceptionObjectType()
    }

    private func BaseExceptionObjectType(): Type {
        if (let Some(ty) <- baseExceptionObjectTy) {
            return ty
        }
        if (let Some(objectTy) <- builder.context.GetObjectTy()) {
            return builder.context.GetRefTy(objectTy)
        }
        if (let Some(anyTy) <- builder.context.GetAnyTy()) {
            return builder.context.GetRefTy(anyTy)
        }
        throw IllegalStateException("faithful AST2CHIR cannot determine base exception object type")
    }

    private func GetExceptionsForTry(expr: AstTryExpr): ArrayList<ClassType> {
        let allTryExprs = ArrayList<AstTryExpr>()
        for (tryExpr in tryBodyContext) {
            allTryExprs.add(tryExpr)
        }
        allTryExprs.add(expr)
        for (tryExpr in allTryExprs) {
            if (tryExpr.finallyBlock.isSome()) {
                return ArrayList<ClassType>()
            }
        }
        let exceptions = ArrayList<ClassType>()
        var tryIdx = allTryExprs.size - 1
        while (tryIdx >= 0) {
            let tryExpr2 = allTryExprs[tryIdx]
            for (pattern in tryExpr2.catchPatterns) {
                if (let Some(exceptPattern) <- (pattern as AstExceptTypePattern)) {
                    for (typeNode in exceptPattern.types) {
                        if (let Some(typeTy) <- typeNode.GetTy()) {
                            AddExceptionClassType(exceptions, typeTy)
                        }
                    }
                } else if (let Some(patternTy) <- pattern.GetTy()) {
                    AddExceptionClassType(exceptions, patternTy)
                }
            }
            tryIdx--
        }
        TranslatorAST.SortExceptionClassTypes(exceptions)
        return exceptions
    }

    private func AddExceptionClassType(exceptions: ArrayList<ClassType>, astTy: AstTy): Unit {
        if (let Some(genericTy) <- (astTy as AstGenericsTy)) {
            for (upperTy in genericTy.upperBounds) {
                if (upperTy.IsClass()) {
                    AddExceptionClassType(exceptions, upperTy)
                }
            }
            return
        }
        let translated = TranslateType(astTy).StripAllRefs()
        if (let Some(classTy) <- (translated as ClassType)) {
            for (existing in exceptions) {
                if (existing.IsEqual(classTy)) {
                    return
                }
            }
            exceptions.add(classTy)
        }
    }

    private func TranslateCatchBlocks(expr: AstTryExpr, resultLoc: Option<IrVal>, endBlock: BlockId): Option<BlockId> {
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let hasFinally = expr.finallyBlock.isSome()
        let rethrowBlock: Option<BlockId> = if (hasFinally) { emit.CreateBlock(group) } else { None }
        if (let Some(block) <- rethrowBlock) {
            tryCatchContext.add(block)
        }
        let exceptionValueTy = ExceptionValueTypeForTry(expr)
        let exception = emit.CreateGetException(exceptionValueTy, CurrentBlock())
        let beginCatchArgs = ArrayList<IrVal>()
        beginCatchArgs.add(exception)
        let beginCatch = emit.CreateIntrinsic(exceptionValueTy,IntrinsicKind.BEGIN_CATCH, beginCatchArgs.toArray(), [], CurrentBlock())
        if (expr.catchBlocks.size != expr.catchPatterns.size) {
            throw IllegalStateException("faithful AST2CHIR catch block/pattern count mismatch")
        }
        var idx: Int64 = 0
        while (idx < expr.catchPatterns.size) {
            let (falseBlock, trueBlock) = TranslateExceptionPattern(expr.catchPatterns[idx], beginCatch)
            currentBlock = trueBlock
            BindExceptionPatternValues(expr.catchPatterns[idx], beginCatch)
            let catchBlock = expr.catchBlocks[idx]
            // A Unit catch can complete an Any-valued try. Use the same
            // result conversion and reachable-exit handling as match bodies.
            let currentBody = TranslateMatchCaseBody(catchBlock, resultLoc, endBlock)
            if (TerminatorOf(trueBlock).isNone()) {
                emit.CreateGoTo(currentBody, trueBlock)
            }
            currentBlock = falseBlock
            idx++
        }
        if (TerminatorOf(CurrentBlock()).isNone()) {
            if (let Some(block2) <- rethrowBlock) {
                emit.CreateRaiseException(beginCatch, block2, CurrentBlock())
            } else if (let Some(outerBlock) <- CurrentTryCatchBlock()) {
                emit.CreateRaiseException(beginCatch, outerBlock, CurrentBlock())
            } else {
                emit.CreateRaiseException(beginCatch, CurrentBlock())
            }
        }
        if (rethrowBlock.isSome()) {
            tryCatchContext.remove(at: tryCatchContext.size - 1)
        }
        return rethrowBlock
    }

    private func TranslateExceptionPattern(pattern: AstPattern, exceptionValue: IrVal): (BlockId, BlockId) {
        let group = emit.body.ReadBlock(CurrentBlock()).group
        let trueBlock = emit.CreateBlock(group)
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            let falseBlock = emit.CreateBlock(group)
            let targetTy = if (let Some(patternTy) <- pattern.GetTy()) {
                TranslateType(patternTy)
            } else {
                exceptionValue.ty
            }
            let cond = emit.CreateInstanceOf(builder.context.GetBoolTy(), exceptionValue, targetTy,
                CurrentBlock())
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            return (falseBlock, trueBlock)
        }
        let exceptPattern = (pattern as AstExceptTypePattern).getOrThrow()
        CJC_ASSERT(exceptPattern.pattern.isSome())
        for (typeNode in exceptPattern.types) {
            let falseBlock = emit.CreateBlock(group)
            let targetTy = TranslateType(typeNode.GetTy() ??
                throw IllegalStateException("faithful AST2CHIR catch type has no Sema type"))
            let cond = emit.CreateInstanceOf(builder.context.GetBoolTy(), exceptionValue, targetTy,
                CurrentBlock())
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            currentBlock = falseBlock
        }
        return (CurrentBlock(), trueBlock)
    }

    private func BindExceptionPatternValues(pattern: AstPattern, exceptionValue: IrVal): Unit {
        if (let Some(exceptPattern) <- (pattern as AstExceptTypePattern)) {
            if (let Some(inner) <- exceptPattern.pattern) {
                BindExceptionInnerPatternValues(inner, exceptionValue)
            }
            return
        }
        BindExceptionInnerPatternValues(pattern, exceptionValue)
    }

    private func BindExceptionInnerPatternValues(pattern: AstPattern, exceptionValue: IrVal): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR catch VarPattern has no VarDecl")
            localValSymbolTable.Set(varDecl, CastValueIfNeeded(exceptionValue, TranslateType(RequireAstTy(
                varPattern))))
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                BindExceptionInnerPatternValues(realPattern, exceptionValue)
            }
            return
        }
        BindPatternValues(pattern, exceptionValue)
    }

    private func TranslateFinally(finallyBlock: AstBlock, exceptionBlock: BlockId, normalBlock: BlockId,
        continuation: BlockId): Unit {
        let exits = finallyContext.remove(at: finallyContext.size - 1).exits
        currentBlock = exceptionBlock
        emit.body.SetCatchTypes(exceptionBlock, [])
        let exceptionTy = BaseExceptionObjectType()
        let exception = emit.CreateGetException(exceptionTy, exceptionBlock)
        let caught = emit.CreateIntrinsic(exceptionTy, IntrinsicKind.BEGIN_CATCH, [exception], [], exceptionBlock)
        // Keep the original finally depth for loops and collect exits that would escape this copy.
        let rethrowContext = ArenaFinallyContext()
        finallyContext.add(rethrowContext)
        let exceptionalEnd = EmitFinallyBody(finallyBlock, exceptionBlock)
        finallyContext.remove(at: finallyContext.size - 1)
        let rethrow = CreateBlock()
        if (TerminatorOf(exceptionalEnd).isNone()) {
            emit.CreateGoTo(rethrow, exceptionalEnd)
        }
        for ((source, _, _) in rethrowContext.exits) {
            emit.CreateGoTo(rethrow, source)
        }
        if (let Some(handler) <- CurrentTryCatchBlock()) {
            emit.CreateRaiseException(caught, handler, rethrow)
        } else {
            emit.CreateRaiseException(caught, rethrow)
        }

        for ((source, target, depth) in exits) {
            let end = EmitFinallyBody(finallyBlock, source)
            SetBlockSkip(source, SkipKind.SKIP_DCE_WARNING)
            RouteControlExit(end, target, depth)
        }
        emit.CreateGoTo(continuation, EmitFinallyBody(finallyBlock, normalBlock))
        SetBlockSkip(normalBlock, SkipKind.SKIP_DCE_WARNING)
    }

    private func EmitFinallyBody(finallyBlock: AstBlock, source: BlockId): BlockId {
        // Fork the AST bindings for each copy and share the active finally frames for abrupt exits.
        let fork = CopyForFork()
        let group = blockGroupStack[blockGroupStack.size - 1]
        let before = emit.body.ReadGroup(group).blockLen
        let _ = Translator.TranslateASTNode(finallyBlock, fork)
        let blocks = emit.GroupBlockRange(group)
        for (i in before..blocks.len) {
            SetBlockSkip(emit.body.IdAt(blocks, i), SkipKind.SKIP_DCE_WARNING)
        }
        emit.CreateGoTo(fork.GetBlockByAST(finallyBlock), source)
        return fork.CurrentBlock()
    }

    private func CanOptimizeLetPatternToSwitch(letPattern: AstLetPatternDestructor): Bool {
        if (!opts.IsOptimizationExisted(OptimizationFlag.SWITCH_OPT)) {
            return false
        }
        if (letPattern.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            return false
        }
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(letPattern.initializer, "if-let initializer"))
        let validSelectorTy = TranslatorAST.IsOptimizableTy(selectorTy) || (selectorTy.IsEnum() && IsOptimizableEnumTy(selectorTy))
        if (!validSelectorTy) {
            return false
        }
        for (curPattern in letPattern.patterns) {
            CJC_ASSERT(curPattern.astKind != ASTKind.WILDCARD_PATTERN)
            if (curPattern.astKind == ASTKind.CONST_PATTERN) {
                continue
            }
            let varOrEnumPattern = curPattern as AstVarOrEnumPattern
            let realPatternKind = if (let Some(vep) <- varOrEnumPattern) {
                TranslatorAST.RequirePattern(vep.pattern, "var-or-enum pattern").astKind
            } else {
                curPattern.astKind
            }
            if (realPatternKind != ASTKind.ENUM_PATTERN) {
                return false
            } else if (varOrEnumPattern.isSome()) {
                continue
            }
            let enumPattern = (curPattern as AstEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR optimizable if-let expected enum pattern")
            if (enumPattern.patterns.isEmpty()) {
                continue
            }
            let firstParamKind = enumPattern.patterns[0].astKind
            if (firstParamKind == ASTKind.WILDCARD_PATTERN || firstParamKind == ASTKind.CONST_PATTERN) {
                continue
            }
            return false
        }
        return true
    }

    private func CanOptimizeMatchToSwitch(matchExpr: AstMatchExpr): Bool {
        if (!opts.IsOptimizationExisted(OptimizationFlag.SWITCH_OPT)) {
            return false
        }
        if (matchExpr.matchCases.size <= 1 ||
            matchExpr.matchCases[0].patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
            return false
        }
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        let validSelectorTy = TranslatorAST.IsOptimizableTy(selectorTy) || (selectorTy.IsEnum() && IsOptimizableEnumTy(selectorTy))
        if (!validSelectorTy) {
            return false
        }
        for (curCase in matchExpr.matchCases) {
            if (curCase.patternGuard.isSome()) {
                return false
            }
            for (curPattern in curCase.patterns) {
                if (curPattern.astKind == ASTKind.WILDCARD_PATTERN) {
                    return true
                }
                if (curPattern.astKind == ASTKind.CONST_PATTERN) {
                    continue
                }
                let varOrEnumPattern = curPattern as AstVarOrEnumPattern
                let realPatternKind = if (let Some(vep) <- varOrEnumPattern) {
                    TranslatorAST.RequirePattern(vep.pattern, "var-or-enum pattern").astKind
                } else {
                    curPattern.astKind
                }
                if (realPatternKind != ASTKind.ENUM_PATTERN) {
                    return false
                }
                if (varOrEnumPattern.isSome()) {
                    continue
                }
                let enumPattern = (curPattern as AstEnumPattern) ??
                    throw IllegalStateException("faithful AST2CHIR optimizable match expected enum pattern")
                if (enumPattern.patterns.isEmpty()) {
                    continue
                }
                let firstParamKind = enumPattern.patterns[0].astKind
                if (firstParamKind == ASTKind.WILDCARD_PATTERN || firstParamKind == ASTKind.CONST_PATTERN) {
                    continue
                }
                return false
            }
        }
        return true
    }

    private func HasTypeOfNothing(matchExpr: AstMatchExpr): Bool {
        if (matchExpr.matchMode) {
            for (matchCase in matchExpr.matchCases) {
                if (!RequireAstTy(matchCase).IsNothing()) {
                    return false
                }
            }
            return true
        }
        for (matchCase in matchExpr.matchCaseOthers) {
            if (!RequireAstTy(matchCase).IsNothing()) {
                return false
            }
        }
        return true
    }

    private func SetSkipDceWarning(matchCase: AstMatchCase, body: BlockId): Unit {
        if (matchCase.TestAttr(AstAttribute.UNREACHABLE)) {
            SetBlockSkip(body, SkipKind.SKIP_DCE_WARNING)
        }
    }

    private func TranslateMatchWithSelector(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let selectorVal = TranslateExprArg(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        SetSkipPrintWarning(selectorVal)
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        let caseNum = matchExpr.matchCases.size
        let needScope = match (matchExpr.sugarKind) {
            case AstSugarKind.IS | AstSugarKind.AS => false
            case _ => true
        }
        if (needScope) {
            scopeInfo.add(-1)
        }
        let originLoc = TranslateLocation(matchExpr)
        let sourceExpr = TranslatorAST.GetSourceExprByMatchExpr(matchExpr)
        var caseIdx: Int64 = 0
        while (caseIdx < caseNum) {
            if (needScope) {
                scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            }
            let current = matchExpr.matchCases[caseIdx]
            let caseSourceExpr = if (needScope && sourceExpr == SourceExpr.MATCH_EXPR && caseIdx + 1 < caseNum) {
                SourceExpr.MATCH_CASE
            } else {
                sourceExpr
            }
            let matchedBlockLoc = if (let Some(guardExpr) <- current.patternGuard) {
                Some(TranslateLocation(current.patterns[0].begin, guardExpr.end))
            } else {
                None<DebugLocation>
            }
            let patternEntry = CurrentBlock()
            let (falseBlock, matchedBlock) = if (current.patterns.size == 1) {
                TranslateNestingCasePattern(current.patterns[0], selectorVal, originLoc, sourceExpr: caseSourceExpr,
                    matchedBlockLoc: matchedBlockLoc)
            } else {
                TranslateOrPattern(current.patterns, selectorVal, originLoc, sourceExpr: caseSourceExpr)
            }
            if (sourceExpr != SourceExpr.QUEST && matchedBlockLoc.isSome() && current.patterns.size > 1) {
                SetBlockLocation(patternEntry, matchedBlockLoc.getOrThrow())
                SetBlockLocation(matchedBlock, matchedBlockLoc.getOrThrow())
            }
            let trueBlock = TranslatePatternGuard(current, falseBlock, matchedBlock, caseSourceExpr, originLoc)
            if (sourceExpr == SourceExpr.QUEST && caseIdx == 0) {
                CJC_ASSERT(caseNum == 2)
                let secondBody = TranslatorAST.RequireBlock(matchExpr.matchCases[1].exprOrDecls, "question match second body")
                if (!secondBody.body.isEmpty()) {
                    let loc1 = TranslateLocation(secondBody.body[0].begin, secondBody.body[secondBody.body.size - 1].end)
                    SetBlockLocation(falseBlock, loc1)
                }
                CJC_ASSERT(Predecessors(trueBlock).size == 1)
                let loc2 = TranslateLocation(matchExpr.matchCases[0])
                SetBlockLocation(Predecessors(trueBlock)[0], loc2)
            }
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(current.exprOrDecls, "match case body"), retVal,
                endBlock)
            SetSkipDceWarning(current, currentBody)
            emit.CreateGoTo(currentBody, trueBlock)
            if (caseIdx == caseNum - 1) {
                if (retVal.isNone() && Predecessors(endBlock).isEmpty()) {
                    let exit = emit.CreateExit(None, falseBlock)
                    SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
                } else {
                    emit.CreateGoTo(endBlock, falseBlock)
                }
                AppendAttrs(emit.body.ReadBlock(falseBlock).value, ArenaAttr(Attribute.UNREACHABLE), 0)
            } else {
                currentBlock = falseBlock
            }
            caseIdx++
        }
        if (needScope) {
            scopeInfo.remove(at: scopeInfo.size - 1)
        }
        currentBlock = endBlock
    }

    private func TranslateMatchGuardCondition(condition: AstExpr, trueBlock: BlockId, falseBlock: BlockId,
        sourceExpr: SourceExpr): Unit {
        if (condition.desugarExpr.isNone()) {
            if (let Some(parenExpr) <- (condition as AstParenExpr)) {
                TranslateMatchGuardCondition(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized match guard"), trueBlock,
                    falseBlock, sourceExpr)
                return
            }
            if (let Some(binaryExpr) <- (condition as AstBinaryExpr)) {
                if (binaryExpr.op == AstTokenKind.AND || binaryExpr.op == AstTokenKind.OR) {
                    let rightBlock = CreateBlock()
                    if (binaryExpr.op == AstTokenKind.AND) {
                        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "match guard && lhs"),
                            rightBlock, falseBlock, sourceExpr)
                    } else {
                        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.leftExpr, "match guard || lhs"),
                            trueBlock, rightBlock, SourceExpr.MATCH_EXPR)
                    }
                    currentBlock = rightBlock
                    TranslateMatchGuardCondition(TranslatorAST.RequireExpr(binaryExpr.rightExpr, "match guard rhs"), trueBlock,
                        falseBlock, sourceExpr)
                    return
                }
            }
        }
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        let cond = TranslateExprArg(condition)
        AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        CreateWrappedBranch(sourceExpr, cond, trueBlock, falseBlock, CurrentBlock())
    }

    private func TranslatePatternGuard(matchCase: AstMatchCase, falseBlock: BlockId, trueBlock: BlockId,
        sourceExpr: SourceExpr, originLoc: DebugLocation): BlockId {
        if (matchCase.patternGuard.isNone()) {
            return trueBlock
        }
        currentBlock = trueBlock
        let guardBlock = CurrentBlock()
        let newTrueBlock = CreateBlock()
        let guardLoc = TranslateLocation(TranslatorAST.RequireExpr(matchCase.patternGuard, "match pattern guard"))
        if (sourceExpr != SourceExpr.QUEST && !originLoc.IsInvalidPos()) {
            SetBlockLocation(newTrueBlock, guardLoc)
        }
        AppendAttrs(emit.body.ReadBlock(guardBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        for (predecessor in Predecessors(guardBlock)) {
            let goTo = TerminatorOf(predecessor).getOrThrow()
            if (ArenaKind(emit.body, goTo) == ExprKind.GOTO) {
                EnableExprAttr(goTo, Attribute.MATCH_PATTERN)
            }
        }
        TranslateMatchGuardCondition(TranslatorAST.RequireExpr(matchCase.patternGuard, "match pattern guard"), newTrueBlock,
            falseBlock, sourceExpr)
        return newTrueBlock
    }

    private func TranslateMatchCaseBody(caseBody: AstBlock, retVal: Option<IrVal>, endBlock: BlockId): BlockId {
        let loc = if (caseBody.rightCurlPos.IsZero()) {
            if (caseBody.body.isEmpty()) {
                TranslateLocation(caseBody.end, caseBody.end)
            } else {
                TranslateLocation(caseBody.body[caseBody.body.size - 1])
            }
        } else {
            TranslateLocation(caseBody)
        }
        TranslateSubExprToLoc(caseBody, retVal, loc)
        let currentBody = GetBlockByAST(caseBody)
        if (TerminatorOf(CurrentBlock()).isSome()) { return currentBody }
        // A handler may be reachable only through an edge that is still waiting for ForIn
        // flattening. Preserve its fall-through until the complete CFG is available to DCE.
        if (emit.HasPendingForInSuccessors() || emit.IsBlockReachable(currentBody, CurrentBlock())) {
            emit.CreateGoTo(endBlock, CurrentBlock())
        } else {
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            SetSkipCheck(exit, SkipKind.SKIP_DCE_WARNING)
        }
        return currentBody
    }

    private func GetConstPatternVal(constPattern: AstConstPattern): UInt64 {
        let litExpr = (TranslatorAST.RequireExpr(constPattern.literal, "const pattern literal") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR const pattern literal is not LitConstExpr")
        let ty = RequireAstTy(litExpr)
        if (ty.IsSignedInteger()) {
            return IntLiteral(litExpr.constNumValue.asInt.`Int64`()).GetUnsignedVal()
        }
        if (ty.IsUnsignedInteger()) {
            return litExpr.constNumValue.asInt.Uint64()
        }
        if (ty.IsRune()) {
            return UInt64(litExpr.codepoint[0])
        }
        if (ty.IsBoolean()) {
            return if (litExpr.constNumValue.asBoolean) { 1u64 } else { 0u64 }
        }
        throw IllegalArgumentException("unsupported const pattern type: ${ty.String()}")
    }

    private func TranslateOrPattern(patterns: ArrayList<AstPattern>, selectorVal: IrVal,
        originLoc: DebugLocation, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        CJC_ASSERT(patterns.size > 1)
        let patternKind = patterns[0].astKind
        if (patternKind == ASTKind.WILDCARD_PATTERN) {
            let trueBlock = CreateBlock()
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return (CreateBlock(), trueBlock)
        }
        if (patternKind == ASTKind.CONST_PATTERN) {
            let patternTy = RequireAstTy(patterns[0])
            if (patternTy.IsString() || patternTy.IsFloating()) {
                return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
            }
            if (patternTy.IsUnit()) {
                let trueBlock = CreateBlock()
                emit.CreateGoTo(trueBlock, CurrentBlock())
                return (CreateBlock(), trueBlock)
            }
            let values = TreeSet<UInt64>()
            for (pattern in patterns) {
                values.add(GetConstPatternVal((pattern as AstConstPattern) ??
                    throw IllegalStateException("faithful AST2CHIR or-pattern expected const pattern")))
            }
            let out = ArrayList<UInt64>()
            for (value in values) {
                out.add(value)
            }
            return TranslateConstantMultiOr(out, selectorVal, sourceExpr: sourceExpr)
        }
        if (patternKind == ASTKind.TUPLE_PATTERN || patternKind == ASTKind.TYPE_PATTERN) {
            return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
        }
        CJC_ASSERT(patternKind == ASTKind.VAR_OR_ENUM_PATTERN || patternKind == ASTKind.ENUM_PATTERN)
        if (TranslatorAST.IsOptimizableEnumPatterns(patterns)) {
            let values = TreeSet<UInt64>()
            for (pattern in patterns) {
                values.add(TranslatorAST.GetEnumPatternID(TranslatorAST.GetRealEnumPattern(pattern)))
            }
            let out = ArrayList<UInt64>()
            for (value in values) {
                out.add(value)
            }
            return TranslateConstantMultiOr(out, GetEnumIDValue(RequireAstTy(patterns[0]), selectorVal),
                sourceExpr: sourceExpr)
        }
        return TranslateComplicatedOrPattern(patterns, selectorVal, originLoc, sourceExpr: sourceExpr)
    }

    private func GetEnumIDValue(ty: AstTy, selectorVal: IrVal): IrVal {
        CJC_ASSERT(ty.kind == AstTypeKind.TYPE_ENUM)
        let enumDecl = ((AstTy.GetDeclOfTy(Some(ty)) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")
        let enumTy = (ty as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum selector ty is not EnumTy")
        let selectorType = GetSelectorType(enumTy)
        if (!enumDecl.hasArguments) {
            return CreateWrappedTypeCast(selectorType, GetDerefedValue(selectorVal), CurrentBlock())
        }
        let path = ArrayList<UInt64>()
        path.add(0u64)
        return emit.CreateField(selectorType, selectorVal, path.toArray(), CurrentBlock())
    }

    private func TranslateConstantMultiOr(values: ArrayList<UInt64>, value: IrVal,
        sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        let falseBlock = CreateBlock()
        let trueBlock = CreateBlock()
        let succs = ArrayList<BlockId>()
        for (_ in values) {
            succs.add(trueBlock)
        }
        if (TranslatorAST.IsMatchSource(sourceExpr)) {
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        }
        let createdMultiBranch6037 = emit.CreateMultiBranch(TypeCastOrBoxIfNeeded(value, builder.context.GetUInt64Ty(), ValueLocation(value),
            needCheck: false), falseBlock, values.toArray(), succs.toArray(), CurrentBlock())

        SetBranchSource(createdMultiBranch6037, sourceExpr)
        return (falseBlock, trueBlock)
    }

    private func TranslateComplicatedOrPattern(patterns: ArrayList<AstPattern>, selectorVal: IrVal,
        originLoc: DebugLocation, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): (BlockId, BlockId) {
        CJC_ASSERT(patterns.size > 1)
        let trueBlock = CreateBlock()
        var index: Int64 = 0
        for (pattern in patterns) {
            let patternSourceExpr = if (index + 1 == patterns.size) { sourceExpr } else { SourceExpr.MATCH_EXPR }
            let (innerFalse, innerTrue) = TranslateNestingCasePattern(pattern, selectorVal, originLoc,
                sourceExpr: patternSourceExpr)
            let createdGoTo6048 = emit.CreateGoTo(trueBlock, innerTrue)
            if (TranslatorAST.IsMatchSource(patternSourceExpr)) {
                EnableExprAttr(createdGoTo6048, Attribute.MATCH_PATTERN)
            }
            currentBlock = innerFalse
            index++
        }
        return (CurrentBlock(), trueBlock)
    }

    private func DispatchingPattern(queue: ArrayList<(AstPattern, IrVal)>, finalMatchedBlock: BlockId,
        nextConditionBlock: BlockId, originLoc: DebugLocation): Option<IrVal> {
        let (pattern, value) = queue[0]
        queue.remove(at: 0)
        if (pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN) {
            let varOrEnumPattern = (pattern as AstVarOrEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected var-or-enum pattern")
            queue.add((TranslatorAST.RequirePattern(varOrEnumPattern.pattern, "var-or-enum pattern"), value))
            return None
        }
        if (pattern.astKind == ASTKind.VAR_PATTERN) {
            HandleVarPattern((pattern as AstVarPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected var pattern"), value, finalMatchedBlock)
            return None
        }
        if (pattern.astKind == ASTKind.WILDCARD_PATTERN) {
            return None
        }
        if (pattern.astKind == ASTKind.TUPLE_PATTERN) {
            CollectingSubPatterns(RequireAstTy(pattern),
                ((pattern as AstTuplePattern) ??
                    throw IllegalStateException("faithful AST2CHIR expected tuple pattern")).patterns, value, queue)
            return None
        }
        if (pattern.astKind == ASTKind.ENUM_PATTERN) {
            return HandleEnumPattern((pattern as AstEnumPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected enum pattern"), value, queue,
                nextConditionBlock, originLoc)
        }
        if (pattern.astKind == ASTKind.TYPE_PATTERN) {
            return HandleTypePattern((pattern as AstTypePattern) ??
                throw IllegalStateException("faithful AST2CHIR expected type pattern"), value, queue)
        }
        if (pattern.astKind == ASTKind.CONST_PATTERN) {
            return HandleConstPattern((pattern as AstConstPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected const pattern"), value, originLoc)
        }
        throw IllegalArgumentException("translating unsupported pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func TranslateNestingCasePattern(pattern: AstPattern, selectorVal: IrVal, originLoc: DebugLocation,
        sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR,
        matchedBlockLoc!: Option<DebugLocation> = None): (BlockId, BlockId) {
        let falseBlock = CreateBlock()
        let trueBlock = CreateBlock()
        let queue = ArrayList<(AstPattern, IrVal)>()
        queue.add((pattern, selectorVal))
        var newBlock = CreateBlock()
        let patternLoc = if (let Some(matched) <- matchedBlockLoc) { matched } else { TranslateLocation(pattern) }
        if (sourceExpr != SourceExpr.QUEST) {
            SetBlockLocation(CurrentBlock(), patternLoc)
        }
        if (TranslatorAST.IsMatchSource(sourceExpr)) {
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
        }
        while (!queue.isEmpty()) {
            let cond = DispatchingPattern(queue, trueBlock, newBlock, originLoc)
            if (let Some(condValue) <- cond) {
                let nextBlock = if (queue.isEmpty()) { trueBlock } else { newBlock }
                if (sourceExpr != SourceExpr.QUEST) {
                    SetBlockLocation(nextBlock, patternLoc)
                }
                if (TranslatorAST.IsMatchSource(sourceExpr)) {
                    AppendAttrs(emit.body.ReadBlock(nextBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
                }
                CreateWrappedBranch(sourceExpr, GetDerefedValue(condValue), nextBlock, falseBlock, CurrentBlock())
                currentBlock = nextBlock
                if (!queue.isEmpty()) {
                    newBlock = CreateBlock()
                }
            } else if (queue.isEmpty()) {
                if (sourceExpr != SourceExpr.QUEST) {
                    SetBlockLocation(CurrentBlock(), patternLoc)
                }
                let createdGoTo6121 = emit.CreateGoTo(trueBlock, CurrentBlock())
                if (TranslatorAST.IsMatchSource(sourceExpr)) {
                    EnableExprAttr(createdGoTo6121, Attribute.MATCH_PATTERN)
                    AppendAttrs(emit.body.ReadBlock(trueBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
                }
            }
        }
        emit.body.RemoveBlock(newBlock)
        return (falseBlock, trueBlock)
    }

    private func CollectingSubPatterns(patternTy: AstTy, patterns: ArrayList<AstPattern>, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>, offset!: Int64 = 0): Unit {
        if (patterns.isEmpty()) {
            return
        }
        let indexes = ArrayList<UInt64>()
        let funcTy = patternTy as AstFuncTy
        let isEnumField = funcTy.isSome()
        let typeArgs = if (let Some(realFuncTy) <- funcTy) {
            realFuncTy.paramTys
        } else {
            patternTy.typeArgs
        }
        CJC_ASSERT(typeArgs.size == patterns.size)
        var index: Int64 = 0
        while (index < patterns.size) {
            indexes.add(UInt64(index + offset))
            collectRecursively(patterns[index], typeArgs[index], value, queue, indexes, isEnumField)
            indexes.remove(at: indexes.size - 1)
            index++
        }
    }

    private func collectRecursively(pattern: AstPattern, ty: AstTy, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>, indexes: ArrayList<UInt64>, isEnumField: Bool): Unit {
        if (pattern.astKind == ASTKind.WILDCARD_PATTERN) {
            queue.add((pattern, value))
            return
        }
        let tuplePattern = pattern as AstTuplePattern
        if (tuplePattern.isNone() || isEnumField) {
            let elementTy = TranslateType(ty)
            let elementVal = emit.CreateField(elementTy, value, indexes.toArray(), CurrentBlock())
            queue.add((pattern, elementVal))
            return
        }
        let realTuplePattern = tuplePattern.getOrThrow()
        var idx: Int64 = 0
        while (idx < realTuplePattern.patterns.size) {
            indexes.add(UInt64(idx))
            collectRecursively(realTuplePattern.patterns[idx], RequireAstTy(realTuplePattern).typeArgs[idx], value,
                queue, indexes, isEnumField)
            indexes.remove(at: indexes.size - 1)
            idx++
        }
    }

    private func HandleVarPattern(varPattern: AstVarPattern, value: IrVal, trueBlock: BlockId): Unit {
        let backupBlock = CurrentBlock()
        currentBlock = trueBlock
        var val = if (varPattern.desugarExpr.isSome()) { GetDerefedValue(value) } else { value }
        let varType = TranslateType(varPattern)
        let loc = TranslateLocation(varPattern)
        let varDecl = varPattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR VarPattern has no VarDecl")
        if (opts.enableCompileDebug || opts.enableCoverage) {
            let alloca = emit.CreateAllocate(builder.context.GetRefTy(varType), varType, trueBlock)
            if (!varDecl.TestAttr(AstAttribute.COMPILER_ADD)) {
                SetSourceName(alloca, varDecl.identifier.Val())
                let debugInfo = emit.CreateDebug(builder.context.GetUnitTy(), alloca, varDecl.identifier.Val(),
                    trueBlock)
                SetExpressionLocation(debugInfo, loc)
            }
            CreateAndAppendWrappedStore(val, alloca, trueBlock, loc)
            let createdLoad6192 = Load(varType, alloca, trueBlock)
            val = createdLoad6192
        } else {
            val = TypeCastOrBoxIfNeeded(val, varType, loc)
        }
        AppendAttrs(val.id, ArenaAttr(Attribute.READONLY), 0)
        currentBlock = backupBlock
        if (let Some(desugarExpr) <- varPattern.desugarExpr) {
            SetExprValue(desugarExpr, val)
        } else {
            SetSymbolTable(varDecl, val)
        }
    }

    private func HandleEnumPattern(enumPattern: AstEnumPattern, value: IrVal, queue: ArrayList<(AstPattern, IrVal)>,
        trueBlock: BlockId, originLoc: DebugLocation): IrVal {
        let enumIdx = GetEnumIDValue(RequireAstTy(enumPattern), value)
        let selectorTy = GetSelectorType((RequireAstTy(enumPattern) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum pattern type is not EnumTy"))
        let enumId = TranslatorAST.GetEnumPatternID(enumPattern)
        let idValue = if (selectorTy.IsBoolean()) {
            let createdConstant6212 = emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0u64), CurrentBlock())
            createdConstant6212
        } else {
            let createdConstant6214 = emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
            createdConstant6214
        }
        let cond = emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), enumIdx,
            idValue, CurrentBlock())
        SetExpressionLocation(cond, originLoc)
        let backBlock = CurrentBlock()
        currentBlock = trueBlock
        var enumValue = value
        if (!enumPattern.patterns.isEmpty()) {
            enumValue = CastEnumValueToConstructorTupleType(enumValue, enumPattern)
        }
        CollectingSubPatterns(RequireAstTy(TranslatorAST.RequireExpr(enumPattern.constructor, "enum pattern constructor")),
            enumPattern.patterns, enumValue, queue, offset: 1)
        currentBlock = backBlock
        return cond
    }

    private func GetSelectorType(ty: AstEnumTy): Type {
        let enumDecl = ty.decl ??
            throw IllegalStateException("faithful AST2CHIR enum ty has no decl")
        return if (TranslatorAST.IsOptionLikeEnumDecl(enumDecl)) {
            builder.context.GetBoolTy()
        } else {
            builder.context.GetUInt32Ty()
        }
    }

    private func HandleConstPattern(constPattern: AstConstPattern, value: IrVal, originLoc: DebugLocation): IrVal {
        if (constPattern.operatorCallExpr.isNone()) {
            let litVal = TranslateExprArg(TranslatorAST.RequireExpr(constPattern.literal, "const pattern literal"))
            SetSkipPrintWarning(litVal)
            let cond = emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), value,
                litVal, CurrentBlock())
            SetExpressionLocation(cond, originLoc)
            return cond
        }
        let operatorCallExpr = constPattern.operatorCallExpr.getOrThrow()
        let base = TranslatorAST.ConstPatternOperatorBase(operatorCallExpr)
        SetExprValue(base, value)
        return TranslateExprArg(operatorCallExpr)
    }

    private func TypePatternFlags(pattern: AstTypePattern): (Bool, Bool) {
        let original = (pattern.matchBeforeRuntime, pattern.needRuntimeTypeCheck)
        if (subst.isNone() || pattern.matchBeforeRuntime) { return original }
        let registry = mono.getOrThrow()
        let input = registry.catalog.patternInputTypes.get(pattern.objectId) ?? pattern.ctxExpr.flatMap({ e => e.GetTy() }) ?? return original
        let patternTy = pattern.typeNode.flatMap({ t => t.GetTy() }) ?? return original
        let target = ResolveType(input)
        let expected = ResolveType(patternTy)
        let matches = registry.manager.IsSubtype(target, expected, implicitBoxed: true, allowOptionBox: false)
        return (matches, !matches && IsNeedRuntimeCheck(registry.manager, target, expected))
    }

    private func HandleTypePattern(typePattern: AstTypePattern, value: IrVal,
        queue: ArrayList<(AstPattern, IrVal)>): Option<IrVal> {
        let innerPattern = TranslatorAST.RequirePattern(typePattern.pattern, "type pattern inner")
        let (matches, check) = TypePatternFlags(typePattern)
        if (matches) {
            if (let Some(desugarExpr) <- typePattern.desugarExpr) {
                let desugarVarPattern = typePattern.desugarVarPattern ??
                    throw IllegalStateException("faithful AST2CHIR type pattern missing desugar var pattern")
                let desugarVarDecl = desugarVarPattern.varDecl ??
                    throw IllegalStateException("faithful AST2CHIR type pattern missing desugar var decl")
                SetSymbolTable(desugarVarDecl, value)
                let newVal = Translator.TranslateASTNode(desugarExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR type pattern desugar produced no value")
                queue.add((innerPattern, newVal))
            } else if (innerPattern.astKind == ASTKind.VAR_PATTERN) {
                queue.add((innerPattern, value))
            }
            return None
        }
        let typeNode = typePattern.typeNode ??
            throw IllegalStateException("faithful AST2CHIR type pattern has no type node")
        let targetTy = TranslateType(typeNode)
        queue.add((innerPattern, value))
        if (check) {
            return emit.CreateInstanceOf(builder.context.GetBoolTy(), value, targetTy, CurrentBlock())
        }
        return emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(false), CurrentBlock())
    }

    private func TranslateConditionMatches(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let endBlock = CreateBlock()
        var isStillReachable = true
        let caseSize = matchExpr.matchCaseOthers.size
        scopeInfo.add(-1)
        var idx: Int64 = 0
        while (idx < caseSize) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let current = matchExpr.matchCaseOthers[idx]
            let baseBlock = CurrentBlock()
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(current.exprOrDecls, "condition match body"),
                retVal, endBlock)
            if (!isStillReachable) {
                idx++
                continue
            }
            let matchCaseExpr = TranslatorAST.RequireExpr(current.matchExpr, "condition match expr")
            if (matchCaseExpr.astKind == ASTKind.WILDCARD_EXPR) {
                emit.CreateGoTo(currentBody, baseBlock)
                isStillReachable = false
            } else {
                currentBlock = baseBlock
                let nextBlock = CreateBlock()
                let cond = Translator.TranslateASTNode(matchCaseExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR condition match case produced no value")
                emit.CreateBranch(cond, currentBody, nextBlock, CurrentBlock())
                currentBlock = nextBlock
                if (idx == caseSize - 1) {
                    AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.UNREACHABLE), 0)
                }
            }
            idx++
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        currentBlock = endBlock
    }

    private func GetJumpablePatternVal(pattern: AstPattern): UInt64 {
        CJC_ASSERT(pattern.astKind == ASTKind.CONST_PATTERN || pattern.astKind == ASTKind.VAR_OR_ENUM_PATTERN ||
            pattern.astKind == ASTKind.ENUM_PATTERN)
        if (let Some(constPattern) <- (pattern as AstConstPattern)) {
            return GetConstPatternVal(constPattern)
        }
        return TranslatorAST.GetEnumPatternID(TranslatorAST.GetRealEnumPattern(pattern))
    }

    private func IsOptimizableEnumTy(ty: AstTy): Bool {
        CJC_ASSERT(ty.IsEnum())
        let enumTy = (ty as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum ty is not EnumTy")
        if (GetSelectorType(enumTy).IsBoolean()) {
            return false
        }
        let enumDecl = ((AstTy.GetDeclOfTy(Some(ty)) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum type has no enum decl")
        if (enumDecl.hasEllipsis) {
            return false
        }
        for (ctor in enumDecl.constructors) {
            if (let Some(ctorTy) <- ctor.GetTy()) {
                if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                    CJC_ASSERT(!funcTy.paramTys.isEmpty())
                    if (!TranslatorAST.IsOptimizableTy(funcTy.paramTys[0])) {
                        return false
                    }
                }
            }
        }
        return true
    }

    private func TranslateMatchAsTable(matchExpr: AstMatchExpr, retVal: Option<IrVal>): Unit {
        let selectorTy = RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"))
        let selectorVal = Translator.TranslateASTNode(TranslatorAST.RequireExpr(matchExpr.selector, "match selector"), this) ??
            throw IllegalStateException("faithful AST2CHIR match selector produced no value")
        SetSkipPrintWarning(selectorVal)
        var enumDecl: Option<AstEnumDecl> = None
        if (let Some(decl) <- AstTy.GetDeclOfTy(Some(selectorTy))) {
            enumDecl = decl as AstEnumDecl
        }
        if (let None <- enumDecl) {
            TranslateTrivialMatchAsTable(matchExpr, selectorVal, retVal, 0)
        } else if (!enumDecl.getOrThrow().hasArguments || TranslatorAST.WithoutEnumSubPattern(matchExpr)) {
            TranslateTrivialMatchAsTable(matchExpr, GetEnumIDValue(selectorTy, selectorVal), retVal,
                enumDecl.getOrThrow().constructors.size)
        } else {
            TranslateEnumPatternMatchAsTable(matchExpr, selectorVal, retVal)
        }
    }

    private func TranslateTrivialMatchAsTable(matchExpr: AstMatchExpr, selectorVal: IrVal, retVal: Option<IrVal>,
        countOfPatterns: Int64): Unit {
        let indexToBodies = TreeMap<UInt64, BlockId>()
        let baseBlock = CurrentBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        var defaultBlock = endBlock
        var isStillReachable = true
        scopeInfo.add(-1)
        for (curCase in matchExpr.matchCases) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let currentBody = TranslateMatchCaseBody(TranslatorAST.RequireBlock(curCase.exprOrDecls, "match case body"), retVal,
                endBlock)
            SetSkipDceWarning(curCase, currentBody)
            CJC_ASSERT(!curCase.patterns.isEmpty())
            if (!isStillReachable) {
                continue
            }
            if (curCase.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                defaultBlock = currentBody
                SetBlockLocation(defaultBlock, TranslateLocation(curCase.patterns[0]))
                isStillReachable = false
                continue
            }
            for (pattern in curCase.patterns) {
                let patternVal = GetJumpablePatternVal(pattern)
                SetBlockLocation(currentBody, TranslateLocation(pattern))
                if (indexToBodies.contains(patternVal)) {
                    continue
                }
                indexToBodies[patternVal] = currentBody
                CJC_ASSERT(!indexToBodies.isEmpty())
                if (Int64(indexToBodies.size) == countOfPatterns) {
                    isStillReachable = false
                }
            }
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in indexToBodies.keys()) {
            indexes.add(key)
            blocks.add(indexToBodies.get(key).getOrThrow())
        }
        if ((defaultBlock == endBlock)) {
            defaultBlock = CreateUnreachableMatchDefaultBlock()
        }
        currentBlock = baseBlock
        let targetType = if (let Some(enumTy) <- (RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector")) as
            AstEnumTy)) {
            GetSelectorType(enumTy)
        } else {
            builder.context.GetUInt64Ty()
        }
        let castedVal = TypeCastOrBoxIfNeeded(selectorVal, targetType, ValueLocation(selectorVal),
            needCheck: false)
        let term = emit.CreateMultiBranch(castedVal, defaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetExpressionLocation(term, TranslateLocation(matchExpr))
        SetBranchSource(term, SourceExpr.MATCH_EXPR)
        currentBlock = endBlock
    }

    private func CreateUnreachableMatchDefaultBlock(): BlockId {
        let block = CreateBlock()
        emit.CreateExit(None, block)
        AppendAttrs(emit.body.ReadBlock(block).value, ArenaAttr(Attribute.UNREACHABLE), 0)
        return block
    }

    private func TranslateEnumPatternMatchAsTable(matchExpr: AstMatchExpr, enumVal: IrVal,
        retVal: Option<IrVal>): Unit {
        var isStillReachable = true
        let baseBlock = CurrentBlock()
        let endBlock = CreateBlock()
        SetBlockLocation(endBlock, TranslateLocation(matchExpr))
        var firstDefaultBlock = endBlock
        let firstSelectorVal = GetEnumIDValue(RequireAstTy(TranslatorAST.RequireExpr(matchExpr.selector, "match selector")), enumVal)
        let matchInfo = ArenaEnumMatchInfo()
        var wildcardIdx = matchExpr.matchCases.size
        scopeInfo.add(-1)
        var idx: Int64 = 0
        while (idx < matchExpr.matchCases.size) {
            scopeInfo[scopeInfo.size - 1] = scopeInfo[scopeInfo.size - 1] + 1
            let matchCase = matchExpr.matchCases[idx]
            CJC_ASSERT(!matchCase.patterns.isEmpty())
            if (!isStillReachable) {
                idx++
                continue
            }
            if (matchCase.patterns[0].astKind == ASTKind.WILDCARD_PATTERN) {
                isStillReachable = false
                firstDefaultBlock = TranslateMatchCaseBody(TranslatorAST.RequireBlock(matchCase.exprOrDecls, "match case body"),
                    retVal, endBlock)
                SetBlockLocation(firstDefaultBlock, TranslateLocation(matchCase.patterns[0].begin,
                    matchCase.patterns[0].end))
                SetSkipDceWarning(matchCase, firstDefaultBlock)
                wildcardIdx = idx
                idx++
                continue
            }
            for (pattern in matchCase.patterns) {
                CollectEnumPatternInfo(pattern, matchInfo, idx)
            }
            idx++
        }
        scopeInfo.remove(at: scopeInfo.size - 1)
        let indexes = ArrayList<UInt64>()
        let blocks = ArrayList<BlockId>()
        for (key in matchInfo.firstSwitchBlocks.keys()) {
            indexes.add(key)
            blocks.add(matchInfo.firstSwitchBlocks.get(key).getOrThrow())
        }
        if ((firstDefaultBlock == endBlock)) {
            firstDefaultBlock = CreateUnreachableMatchDefaultBlock()
        }
        currentBlock = baseBlock
        let createdMultiBranch6510 = emit.CreateMultiBranch(firstSelectorVal, firstDefaultBlock, indexes.toArray(), blocks.toArray(), baseBlock)
        SetBranchSource(createdMultiBranch6510, SourceExpr.MATCH_EXPR)
        let branchInfos = TranslateSecondLevelAsTable(matchInfo, enumVal, firstDefaultBlock,
            sourceExpr: SourceExpr.MATCH_CASE)
        var caseIdx: Int64 = 0
        while (caseIdx < matchExpr.matchCases.size) {
            if (caseIdx == wildcardIdx) {
                caseIdx++
                continue
            }
            let bodyBlock = TranslateMatchCaseBody(TranslatorAST.RequireBlock(matchExpr.matchCases[caseIdx].exprOrDecls,
                "match case body"), retVal, endBlock)
            SetSkipDceWarning(matchExpr.matchCases[caseIdx], bodyBlock)
            if (let Some(branchBlocks) <- branchInfos.get(caseIdx)) {
                for (block in branchBlocks) {
                    emit.CreateGoTo(bodyBlock, block)
                }
            }
            caseIdx++
        }
        currentBlock = endBlock
    }

    private func CollectEnumPatternInfo(pattern: AstPattern, info: ArenaEnumMatchInfo, caseId: Int64): Unit {
        let enumPattern = TranslatorAST.GetRealEnumPattern(pattern)
        let patternVal = TranslatorAST.GetEnumPatternID(enumPattern)
        if (!info.firstSwitchBlocks.contains(patternVal)) {
            let block = CreateBlock()
            SetBlockLocation(block, TranslateLocation(pattern))
            AppendAttrs(emit.body.ReadBlock(block).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            SetBlockAnnotation(block, CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64(caseId))
            info.firstSwitchBlocks[patternVal] = block
        }
        let switchInfo = SecondSwitchInfo(enumPattern, caseId, TranslateLocation(pattern))
        if (!info.indexToBodies.contains(patternVal)) {
            info.indexToBodies[patternVal] = TreeMap<UInt64, ArrayList<SecondSwitchInfo>>()
        }
        let secondSwitchMap = info.indexToBodies.get(patternVal).getOrThrow()
        if (enumPattern.patterns.isEmpty()) {
            if (!info.innerDefaultInfos.contains(patternVal)) {
                info.innerDefaultInfos[patternVal] = ArrayList<SecondSwitchInfo>()
            }
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
            return
        }
        let secondValPattern = enumPattern.patterns[0]
        if (secondValPattern.astKind == ASTKind.WILDCARD_PATTERN) {
            if (!info.innerDefaultInfos.contains(patternVal)) {
                info.innerDefaultInfos[patternVal] = ArrayList<SecondSwitchInfo>()
            }
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
        } else if (info.innerDefaultInfos.contains(patternVal)) {
            info.innerDefaultInfos.get(patternVal).getOrThrow().add(switchInfo)
        } else {
            CJC_ASSERT(secondValPattern.astKind == ASTKind.CONST_PATTERN)
            let secondVal = GetConstPatternVal((secondValPattern as AstConstPattern) ??
                throw IllegalStateException("faithful AST2CHIR expected const second pattern"))
            if (!secondSwitchMap.contains(secondVal)) {
                secondSwitchMap[secondVal] = ArrayList<SecondSwitchInfo>()
            }
            secondSwitchMap.get(secondVal).getOrThrow().add(switchInfo)
        }
    }

    private func TranslateSecondLevelAsTable(info: ArenaEnumMatchInfo, enumVal: IrVal,
        firstDefaultBlock: BlockId, sourceExpr!: SourceExpr = SourceExpr.MATCH_EXPR): HashMap<Int64, ArrayList<BlockId>> {
        let blockBranchInfos = HashMap<Int64, ArrayList<BlockId>>()
        for (firstIdx in info.indexToBodies.keys()) {
            let secondMap = info.indexToBodies.get(firstIdx).getOrThrow()
            let firstLevelBlock = info.firstSwitchBlocks.get(firstIdx).getOrThrow()
            AppendAttrs(emit.body.ReadBlock(firstLevelBlock).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            let found = info.innerDefaultInfos.get(firstIdx)
            let fallbackCaseId = if (let Some(defaults) <- found) {
                if (!defaults.isEmpty()) { Some(defaults[0].caseId) } else { None<Int64> }
            } else {
                None<Int64>
            }
            var secondDefaultBlock = firstDefaultBlock
            if (let None <- found) {
                secondDefaultBlock = firstDefaultBlock
            } else if (!found.getOrThrow().isEmpty() && found.getOrThrow()[0].ep.patterns.isEmpty()) {
                let caseId = found.getOrThrow()[0].caseId
                if (!blockBranchInfos.contains(caseId)) {
                    blockBranchInfos[caseId] = ArrayList<BlockId>()
                }
                blockBranchInfos.get(caseId).getOrThrow().add(firstLevelBlock)
            } else {
                secondDefaultBlock = if (secondMap.isEmpty()) { firstLevelBlock } else { CreateBlock() }
                TranslateSecondLevelTable(firstDefaultBlock, secondDefaultBlock, enumVal, found.getOrThrow(),
                    blockBranchInfos, sourceExpr, fallbackCaseId)
            }
            if (secondMap.isEmpty()) {
                continue
            }
            currentBlock = firstLevelBlock
            var firstSecondKey = 0u64
            var hasFirstSecondKey = false
            for (secondKey in secondMap.keys()) {
                firstSecondKey = secondKey
                hasFirstSecondKey = true
                break
            }
            CJC_ASSERT(hasFirstSecondKey)
            CJC_ASSERT(!secondMap.get(firstSecondKey).getOrThrow().isEmpty())
            let enumPattern = secondMap.get(firstSecondKey).getOrThrow()[0].ep
            CJC_ASSERT(!enumPattern.patterns.isEmpty())
            let firstPattern = enumPattern.patterns[0]
            TranslatorAST.PrintDebugMessage(opts.chirDebugOptimizer, enumPattern)
            CJC_ASSERT(RequireAstTy(firstPattern).IsInteger() || RequireAstTy(firstPattern).IsRune())
            let selectorTy = TranslateType(firstPattern)
            let enumValueTuple = CastEnumValueToConstructorTupleType(enumVal, enumPattern)
            let secondPath = ArrayList<UInt64>()
            secondPath.add(1u64)
            let secondSelectVar = emit.CreateField(selectorTy, enumValueTuple, secondPath.toArray(),
                CurrentBlock())
            let indexes = ArrayList<UInt64>()
            let blocks = ArrayList<BlockId>()
            for (index in secondMap.keys()) {
                indexes.add(index)
                let block = CreateBlock()
                blocks.add(block)
                TranslateSecondLevelTable(secondDefaultBlock, block, enumVal, secondMap.get(index).getOrThrow(),
                    blockBranchInfos, sourceExpr, fallbackCaseId)
            }
            currentBlock = firstLevelBlock
            let firstCaseId = BlockCaseId(firstLevelBlock)
            let tableSourceExpr = if (let Some(fallback) <- fallbackCaseId) {
                if (let Some(first) <- firstCaseId) {
                    if (fallback == first) { SourceExpr.MATCH_EXPR } else { sourceExpr }
                } else {
                    sourceExpr
                }
            } else {
                sourceExpr
            }
            let createdMultiBranch6624 = emit.CreateMultiBranch(TypeCastOrBoxIfNeeded(secondSelectVar, builder.context.GetUInt64Ty(),
                ValueLocation(secondSelectVar), needCheck: false), secondDefaultBlock, indexes.toArray(), blocks.toArray(),
                firstLevelBlock)

            SetBranchSource(createdMultiBranch6624, tableSourceExpr)
            EnableExprAttr(createdMultiBranch6624, Attribute.MATCH_PATTERN)
        }
        return blockBranchInfos
    }

    private func TranslateSecondLevelTable(endBlock: BlockId, tableBlock: BlockId, enumVal: IrVal,
        infos: ArrayList<SecondSwitchInfo>, blockBranchInfos: HashMap<Int64, ArrayList<BlockId>>,
        sourceExpr: SourceExpr, fallbackCaseId: Option<Int64>): Unit {
        currentBlock = tableBlock
        var hasGotoBase = false
        CJC_ASSERT(!infos.isEmpty())
        CJC_ASSERT(!infos[0].ep.patterns.isEmpty())
        let isWildcardPattern = infos[0].ep.patterns[0].astKind == ASTKind.WILDCARD_PATTERN
        var idx: Int64 = 0
        while (idx < infos.size) {
            let current = infos[idx]
            SetBlockLocation(CurrentBlock(), current.loc)
            AppendAttrs(emit.body.ReadBlock(CurrentBlock()).value, ArenaAttr(Attribute.MATCH_PATTERN), 0)
            SetBlockAnnotation(CurrentBlock(), CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64(current.caseId))
            let nextCaseId = if (idx + 1 < infos.size) { Some(infos[idx + 1].caseId) } else { fallbackCaseId }
            let patternSourceExpr = if (let Some(next) <- nextCaseId) {
                if (next == current.caseId) { SourceExpr.MATCH_EXPR } else { sourceExpr }
            } else {
                sourceExpr
            }
            let trueBlock = if (!hasGotoBase && current.ep.patterns.size == 1) { tableBlock } else { CreateBlock() }
            hasGotoBase = hasGotoBase || current.ep.patterns.size == 1
            let falseBlock = if (idx + 1 == infos.size) { endBlock } else { CreateBlock() }
            let queue = ArrayList<(AstPattern, IrVal)>()
            let elementTys = ((TranslatorAST.RequireEnumPatternConstructor(current.ep).GetTy() ??
                throw IllegalStateException("faithful AST2CHIR enum constructor has no type")) as AstFuncTy) ??
                throw IllegalStateException("faithful AST2CHIR enum constructor type is not FuncTy")
            let start: Int64 = if (isWildcardPattern &&
                current.ep.patterns[0].astKind != ASTKind.WILDCARD_PATTERN) { 0 } else { 1 }
            var patternIdx = start
            while (patternIdx < current.ep.patterns.size) {
                let elementTy = TranslateType(elementTys.paramTys[patternIdx])
                let enumValueTuple = CastEnumValueToConstructorTupleType(enumVal, current.ep)
                let path = ArrayList<UInt64>()
                path.add(UInt64(1 + patternIdx))
                let elementVal = emit.CreateField(elementTy, enumValueTuple, path.toArray(), CurrentBlock())
                queue.add((current.ep.patterns[patternIdx], elementVal))
                patternIdx++
            }
            var newBlock = CreateBlock()
            while (!queue.isEmpty()) {
                let originLoc = if (let Some(ctxExpr) <- current.ep.ctxExpr) {
                    TranslateLocation(ctxExpr.begin, ctxExpr.end)
                } else {
                    TranslateLocation(current.ep)
                }
                let cond = DispatchingPattern(queue, trueBlock, newBlock, originLoc)
                if (let Some(condValue) <- cond) {
                    let nextBlock = if (queue.isEmpty()) { trueBlock } else { newBlock }
                    CreateWrappedBranch(patternSourceExpr, condValue, nextBlock, falseBlock, CurrentBlock())
                    currentBlock = nextBlock
                } else if (queue.isEmpty()) {
                    emit.CreateGoTo(trueBlock, CurrentBlock())
                }
                if (cond.isSome() && !queue.isEmpty()) {
                    newBlock = CreateBlock()
                }
            }
            emit.body.RemoveBlock(newBlock)
            let lastExpr = emit.body.ReadBlock(CurrentBlock()).lastExpr
            if (CurrentBlock() != trueBlock && (lastExpr == ARENA_INVALID_ID || !emit.body.IsTerminator(lastExpr))) {
                emit.CreateGoTo(trueBlock, CurrentBlock())
            }
            if (!blockBranchInfos.contains(current.caseId)) {
                blockBranchInfos[current.caseId] = ArrayList<BlockId>()
            }
            blockBranchInfos.get(current.caseId).getOrThrow().add(trueBlock)
            if (idx + 1 < infos.size) {
                currentBlock = falseBlock
            }
            idx++
        }
    }

    private func TranslateSubExprToDiscarded(node: AstNode): Unit {
        let _ = Translator.TranslateASTNode(node, this)
        if (let Some(literal) <- (node as AstLitConstExpr)) {
            if (literal.kind == AstLitConstKind.UNIT) {
                let unit = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(), CurrentBlock())
                SetExpressionLocation(unit, TranslateLocation(node))
                if (literal.TestAttr(AstAttribute.COMPILER_ADD)) {
                    AppendAttrs(unit.id, ArenaAttr(Attribute.COMPILER_ADD), 0)
                }
            }
        }
    }

    private func TranslateSubExprToLoc(node: AstNode, location: Option<IrVal>): Unit {
        if (let None <- location) {
            let _ = Translator.TranslateASTNode(node, this)
            return
        }
        let loc = location.getOrThrow()
        let debugLoc = if (let Some(localVar) <- AsLocal(loc)) {
            ValueLocation(localVar)
        } else {
            ValueLocation(loc)
        }
        TranslateSubExprToLoc(node, location, debugLoc)
    }

    private func TranslateSubExprToLoc(node: AstNode, location: Option<IrVal>, debugLoc: DebugLocation): Unit {
        let value = Translator.TranslateASTNode(node, this)
        if (let None <- location) {
            return
        }
        let loc = location.getOrThrow()
        let targetTy = (loc.ty as RefType) ??
            throw IllegalStateException("faithful AST2CHIR location is not ref")
        if (targetTy.GetBaseType().IsNothing()) {
            return
        }
        var storedValue = value
        if (RequireAstTy(node).IsUnit() && !targetTy.GetBaseType().IsUnit()) {
            let createdConstant6734 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                CurrentBlock())

            storedValue = createdConstant6734
            SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
        }
        if (targetTy.GetBaseType().IsUnit() || storedValue.isNone()) {
            if (!opts.enableCompileDebug) {
                return
            }
            if (storedValue.isNone()) {
                if (RequireAstTy(node).IsUnit()) {
                    let createdConstant6744 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                        CurrentBlock())

                    storedValue = createdConstant6744
                    SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
                } else {
                    let createdConstant6748 = emit.CreateConstant(builder.context.GetNothingType(), NullLiteral(),
                        CurrentBlock())

                    storedValue = createdConstant6748
                    SetExpressionLocation(storedValue.getOrThrow(), debugLoc)
                    SetSkipPrintWarning(storedValue.getOrThrow())
                }
            }
        }
        var realValue = GetDerefedValue(storedValue.getOrThrow())
        if (realValue.ty.IsNothing()) {
            return
        }
        realValue = TypeCastOrBoxIfNeeded(realValue, targetTy.GetBaseType(), debugLoc)
        CreateAndAppendWrappedStore(realValue, loc, debugLoc)
    }

    private func CreateWrappedBranch(sourceExpr: SourceExpr, cond: IrVal, trueBlock: BlockId, falseBlock: BlockId,
        parent: BlockId): Unit {
        let branch = emit.CreateBranch(cond, trueBlock, falseBlock, parent)
        SetBranchSource(branch, sourceExpr)
    }

    private func CreateWrappedBranch(sourceExpr: SourceExpr, loc: DebugLocation, cond: IrVal, trueBlock: BlockId,
        falseBlock: BlockId, parent: BlockId): Unit {
        let branch = emit.CreateBranch(cond, trueBlock, falseBlock, parent)
        SetExpressionLocation(branch, loc)
        SetBranchSource(branch, sourceExpr)
    }

    private func CreateWrappedTypeCast(ty: Type, operand: IrVal, parent: BlockId): IrVal {
        return emit.CreateClassStaticCast(ty, operand, parent)
    }

    private func CreateWrappedTypeCast(loc: DebugLocation, ty: Type, operand: IrVal, parent: BlockId): IrVal {
        let typeCast = emit.CreateClassStaticCast(ty, operand, parent)
        SetExpressionLocation(typeCast, loc)
        return typeCast
    }

    private func SetSkipPrintWarning(value: IrVal): Unit {
        SetValueAnnotation(value.id, CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))
    }

    private func TranslateSinglePatternBranch(pattern: AstPattern, selector: IrVal, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return
        }
        if (let Some(_) <- (pattern as AstVarPattern)) {
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                TranslateSinglePatternBranch(realPattern, selector, trueBlock, falseBlock)
                return
            }
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return
        }
        if (let Some(constPattern) <- (pattern as AstConstPattern)) {
            let cond = TranslateConstPatternCondition(constPattern, selector)
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            TranslateEnumPatternBranch(enumPattern, selector, trueBlock, falseBlock)
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            TranslateTuplePatternBranch(tuplePattern, selector, trueBlock, falseBlock)
            return
        }
        if (let Some(typePattern) <- (pattern as AstTypePattern)) {
            TranslateTypePatternBranch(typePattern, selector, trueBlock, falseBlock)
            return
        }
        InternalError("translating unsupported pattern")
    }

    private func BindPatternValues(pattern: AstPattern, selector: IrVal): Unit {
        BindPatternValues(pattern, selector, CurrentBlock())
    }

    private func BindPatternValues(pattern: AstPattern, selector: IrVal, block: BlockId): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            BindVarPatternValue(varPattern, selector, block)
            return
        }
        if (let Some(varOrEnum) <- (pattern as AstVarOrEnumPattern)) {
            if (let Some(realPattern) <- varOrEnum.pattern) {
                BindPatternValues(realPattern, selector, block)
            }
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            var idx: Int64 = 0
            for (subPattern in tuplePattern.patterns) {
                let fieldValue = ExtractPatternField(selector, idx, TranslateType(subPattern))
                BindPatternValues(subPattern, fieldValue, block)
                idx++
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            let enumSelector = EnumPatternPayloadSelector(selector, enumPattern)
            let payloadTypes = EnumPatternPayloadTypes(enumPattern)
            var idx: Int64 = 0
            for (subPattern in enumPattern.patterns) {
                let fieldTy = if (idx < payloadTypes.size) {
                    payloadTypes[idx]
                } else {
                    TranslateType(subPattern)
                }
                let payloadValue = ExtractPatternField(enumSelector, idx + 1, fieldTy)
                BindPatternValues(subPattern, payloadValue, block)
                idx++
            }
            return
        }
        if (let Some(typePattern) <- (pattern as AstTypePattern)) {
            if (let Some(inner) <- typePattern.pattern) {
                BindPatternValues(inner, selector, block)
            }
            return
        }
    }

    private func BindVarPatternValue(pattern: AstVarPattern, value: IrVal, block: BlockId): Unit {
        let varDecl = pattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR match VarPattern has no VarDecl")
        let backup = currentBlock
        currentBlock = block
        let boundValue = TypeCastOrBoxIfNeeded(value, VarPatternBindingType(pattern, value), TranslateLocation(pattern))
        AppendAttrs(boundValue.id, ArenaAttr(Attribute.READONLY), 0)
        currentBlock = backup
        if (let Some(desugar) <- pattern.desugarExpr) {
            if (let Some(desugarTarget) <- desugar.GetTarget()) {
                localValSymbolTable.Set(desugarTarget, boundValue)
            }
        } else {
            localValSymbolTable.Set(varDecl, boundValue)
        }
    }

    private func VarPatternBindingType(pattern: AstVarPattern, value: IrVal): Type {
        let astTy = RequireAstTy(pattern)
        if (!astTy.IsAny()) {
            return TranslateType(astTy)
        }
        return value.ty
    }

    private func TranslateEnumPatternCondition(pattern: AstEnumPattern, selector: IrVal): IrVal {
        let tagValue = GetEnumTagValue(pattern, selector)
        let tagConst = CreateEnumSelectorConstant(TranslatorAST.RequireEnumPatternConstructor(pattern))
        return emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), tagValue,
            tagConst, CurrentBlock())
    }

    private func TranslateEnumPatternBranch(pattern: AstEnumPattern, selector: IrVal, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let cond = TranslateEnumPatternCondition(pattern, selector)
        if (pattern.patterns.isEmpty()) {
            emit.CreateBranch(cond, trueBlock, falseBlock, CurrentBlock())
            return
        }
        let payloadBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
        emit.CreateBranch(cond, payloadBlock, falseBlock, CurrentBlock())
        currentBlock = payloadBlock
        let payloadSelector = EnumPatternPayloadSelector(selector, pattern)
        TranslatePatternSequenceWithTypes(pattern.patterns, EnumPatternPayloadTypes(pattern), payloadSelector, 1,
            trueBlock, falseBlock)
    }

    private func TranslateTuplePatternBranch(pattern: AstTuplePattern, selector: IrVal, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        TranslatePatternSequence(pattern.patterns, selector, 0, trueBlock, falseBlock)
    }

    private func TranslateTypePatternBranch(pattern: AstTypePattern, selector: IrVal, trueBlock: BlockId,
        falseBlock: BlockId): Unit {
        let (matches, check) = TypePatternFlags(pattern)
        if (matches) {
            if (let Some(inner) <- pattern.pattern) {
                if (let Some(desugar) <- pattern.desugarExpr) {
                    if (let Some(varPattern) <- pattern.desugarVarPattern) {
                        BindVarPatternValue(varPattern, selector, CurrentBlock())
                    }
                    let newValue = Translator.TranslateASTNode(desugar, this) ??
                        throw IllegalStateException("faithful AST2CHIR type pattern desugar produced no value")
                    TranslateSinglePatternBranch(inner, newValue, trueBlock, falseBlock)
                } else {
                    TranslateSinglePatternBranch(inner, selector, trueBlock, falseBlock)
                }
            } else {
                emit.CreateGoTo(trueBlock, CurrentBlock())
            }
            return
        }
        if (check) {
            let typeCond = emit.CreateInstanceOf(builder.context.GetBoolTy(), selector,
                TranslateType(pattern), CurrentBlock())
            if (let Some(inner) <- pattern.pattern) {
                let innerBlock = emit.CreateBlock(emit.body.ReadBlock(CurrentBlock()).group)
                emit.CreateBranch(typeCond, innerBlock, falseBlock, CurrentBlock())
                currentBlock = innerBlock
                TranslateSinglePatternBranch(inner, selector, trueBlock, falseBlock)
            } else {
                emit.CreateBranch(typeCond, trueBlock, falseBlock, CurrentBlock())
            }
            return
        }
        let constantFalse = emit.CreateConstant(builder.context.GetBoolTy(), BoolLiteral(false),
            CurrentBlock())
        emit.CreateBranch(constantFalse, trueBlock, falseBlock, CurrentBlock())
    }

    private func TranslatePatternSequence(patterns: ArrayList<AstPattern>, selector: IrVal, fieldOffset: Int64,
        trueBlock: BlockId, falseBlock: BlockId): Unit {
        TranslatePatternSequenceWithTypes(patterns, ArrayList<Type>(), selector, fieldOffset, trueBlock, falseBlock)
    }

    private func TranslatePatternSequenceWithTypes(patterns: ArrayList<AstPattern>, fieldTys: ArrayList<Type>,
        selector: IrVal, fieldOffset: Int64, trueBlock: BlockId, falseBlock: BlockId): Unit {
        if (patterns.isEmpty()) {
            emit.CreateGoTo(trueBlock, CurrentBlock())
            return
        }
        let group = emit.body.ReadBlock(CurrentBlock()).group
        var idx: Int64 = 0
        while (idx < patterns.size) {
            let subPattern = patterns[idx]
            let nextBlock = if (idx == patterns.size - 1) { trueBlock } else { emit.CreateBlock(group) }
            let fieldTy = if (idx < fieldTys.size) {
                fieldTys[idx]
            } else {
                TranslateType(subPattern)
            }
            let fieldValue = ExtractPatternField(selector, idx + fieldOffset, fieldTy)
            TranslateSinglePatternBranch(subPattern, fieldValue, nextBlock, falseBlock)
            if (idx != patterns.size - 1) {
                currentBlock = nextBlock
            }
            idx++
        }
    }

    private func TranslateConstPatternCondition(pattern: AstConstPattern, selector: IrVal): IrVal {
        if (let Some(callExpr) <- pattern.operatorCallExpr) {
            let base = TranslatorAST.ConstPatternOperatorBase(callExpr)
            SetExprValue(base, selector)
            return Translator.TranslateASTNode(callExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR const pattern operator call produced no value")
        }
        let litValue = Translator.TranslateASTNode(TranslatorAST.RequireExpr(pattern.literal, "const pattern literal"), this) ??
            throw IllegalStateException("faithful AST2CHIR const pattern literal produced no value")
        return emit.CreateBinaryExpression(ExprKind.EQUAL, builder.context.GetBoolTy(), selector,
            litValue, CurrentBlock())
    }

    private func SetExprValue(expr: AstExpr, value: IrVal): Unit {
        exprValueTable[expr.objectId] = value
    }

    private func TryGetExprValue(expr: AstExpr): Option<IrVal> {
        return exprValueTable.get(expr.objectId)
    }

    private func EnumPatternPayloadTypes(pattern: AstEnumPattern): ArrayList<Type> {
        let out = ArrayList<Type>()
        if (let Some(funcDecl) <- (TranslatorAST.RequireEnumPatternConstructor(pattern) as AstFuncDecl)) {
            if (let Some(ctorTy) <- funcDecl.GetTy()) {
                if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                    for (paramTy in funcTy.paramTys) {
                        out.add(TranslateEnumPatternPayloadType(pattern, paramTy))
                    }
                    return out
                }
            }
        }
        if (let Some(constructorExpr) <- pattern.constructor) {
            if (let Some(constructorTy) <- constructorExpr.GetTy()) {
                if (let Some(funcTy) <- (constructorTy as AstFuncTy)) {
                    for (paramTy in funcTy.paramTys) {
                        out.add(TranslateEnumPatternPayloadType(pattern, paramTy))
                    }
                }
            }
        }
        return out
    }

    private func TranslateEnumPatternPayloadType(pattern: AstEnumPattern, paramTy: AstTy): Type {
        let translated = TranslateType(paramTy)
        if (let Some(enumTy) <- (TranslateType(pattern) as EnumType)) {
            return SubstituteGenericType(translated, enumTy.GetEnumDef().GetGenericTypeParams(),
                enumTy.GetGenericArgs())
        }
        return translated
    }

    private func ExtractPatternField(value: IrVal, index: Int64, fieldTy: Type): IrVal {
        let path = ArrayList<UInt64>()
        path.add(UInt64(index))
        return emit.CreateField(fieldTy, GetDerefedValue(value), path.toArray(), CurrentBlock())
    }

    private func EnumPatternPayloadSelector(value: IrVal, pattern: AstEnumPattern): IrVal {
        return CastEnumValueToConstructorTupleType(value, pattern)
    }

    private func CastEnumValueToConstructorTupleType(value: IrVal, pattern: AstEnumPattern): IrVal {
        let constructor = TranslatorAST.RequireEnumPatternConstructor(pattern)
        let enumDecl = ((constructor.outerDecl ?? throw IllegalStateException(
            "faithful AST2CHIR enum constructor has no outer enum")) as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum constructor outer is not enum")
        let fieldTys = ArrayList<Type>()
        fieldTys.add(GetSelectorType((RequireAstTy(enumDecl) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum decl type is not EnumTy")))
        let payloadTypes = EnumPatternPayloadTypes(pattern)
        if (!payloadTypes.isEmpty()) {
            for (payloadTy in payloadTypes) {
                fieldTys.add(payloadTy)
            }
        } else if (!pattern.patterns.isEmpty()) {
            let constructorTy = RequireAstTy(TranslatorAST.RequireExpr(pattern.constructor, "enum pattern constructor"))
            if (let Some(funcTy) <- (constructorTy as AstFuncTy)) {
                for (payloadTy in funcTy.paramTys) {
                    fieldTys.add(TranslateEnumPatternPayloadType(pattern, payloadTy))
                }
            } else {
                for (payloadTy in constructorTy.typeArgs) {
                    fieldTys.add(TranslateEnumPatternPayloadType(pattern, payloadTy))
                }
            }
        }
        let resultValue = TypeCastOrBoxIfNeeded(value, builder.context.GetTupleTy(fieldTys), ValueLocation(value))
        SetValueAnnotation(resultValue.id, CHIRFB_ANNOTATION_ENUM_CASE_INDEX, UInt64(TranslatorAST.GetEnumCtorId(constructor)))
        return resultValue
    }

    private func GetEnumTagValue(pattern: AstEnumPattern, selector: IrVal): IrVal {
        let constructor = TranslatorAST.RequireEnumPatternConstructor(pattern)
        let path = ArrayList<UInt64>()
        path.add(0u64)
        return emit.CreateField(GetEnumSelectorType(constructor), GetDerefedValue(selector), path.toArray(),
            CurrentBlock())
    }

    private func TranslateVArray(expr: AstArrayExpr, arrayTy: VArrayType): IrVal {
        if (expr.args.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR VArray expression expects one argument")
        }
        let sizeValue = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(Int64(arrayTy.size)),
            CurrentBlock())
        let argValue = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[0], "VArray init argument"))
        let argTy = argValue.ty
        if (expr.args[0].name.Empty() && argTy.IsFunc()) {
            let nullItem = emit.CreateConstant(arrayTy.GetElementType(), NullLiteral(), CurrentBlock())
            return emit.CreateVArrayBuilder(arrayTy, sizeValue, nullItem, argValue, CurrentBlock())
        }
        let fnParamTys = ArrayList<Type>()
        fnParamTys.add(builder.context.GetInt64Ty())
        let nullFnTy = builder.context.GetFuncTy(fnParamTys, arrayTy.GetElementType())
        let nullFn = emit.CreateConstant(nullFnTy, NullLiteral(), CurrentBlock())
        return emit.CreateVArrayBuilder(arrayTy, sizeValue, argValue, nullFn, CurrentBlock())
    }

    private func TranslateStructArray(expr: AstArrayLit, arrayTy: StructType): IrVal {
        let genericArgs = arrayTy.GetGenericArgs()
        if (genericArgs.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR std.core.Array type has no element type")
        }
        let elementTy = genericArgs[0]
        let elementSize = emit.CreateConstant(builder.context.GetInt64Ty(),
            IntLiteral(Int64(expr.children.size)), CurrentBlock())
        let rawArrayTy = builder.context.GetRawArrayTy(elementTy)
        let rawArrayRefTy = builder.context.GetRefTy(rawArrayTy)
        let rawArrayRef = RequireResult(TryCreate(CurrentBlock(), TranslateLocation(expr), rawArrayRefTy,
            elementTy, elementSize))
        if (TranslatorAST.IsArrayElementPrimitiveForLiteral(elementTy)) {
            let elements = ArrayList<IrVal>()
            for (child in expr.children) {
                let element = TranslateExprArg(child, elementTy)
                if (child.TestAttr(AstAttribute.NO_REFLECT_INFO)) {
                    AppendAttrs(element.id, ArenaAttr(Attribute.NO_REFLECT_INFO), 0)
                }
                elements.add(element)
            }
            emit.CreateRawArrayLiteralInit(builder.context.GetUnitTy(), rawArrayRef, elements.toArray(), CurrentBlock())
        } else {
            var idx: Int64 = 0
            for (child in expr.children) {
                let element = TranslateExprArg(child, elementTy, deref: false)
                if (child.TestAttr(AstAttribute.NO_REFLECT_INFO)) {
                    AppendAttrs(element.id, ArenaAttr(Attribute.NO_REFLECT_INFO), 0)
                }
                let path = ArrayList<UInt64>()
                path.add(UInt64(idx))
                emit.CreateStoreElementRef(element, rawArrayRef, path.toArray(), CurrentBlock())
                idx++
            }
        }
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR std.core.Array literal missing initFunc")
        let resultRefTy = builder.context.GetRefTy(arrayTy)
        let result = emit.CreateAllocate(resultRefTy, arrayTy, CurrentBlock())
        let startIndex = emit.CreateConstant(builder.context.GetInt64Ty(), IntLiteral(0),
            CurrentBlock())
        let args = ArrayList<IrVal>()
        args.add(result)
        args.add(rawArrayRef)
        args.add(startIndex)
        args.add(elementSize)
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), builder.context.GetUnitTy())
        let thisTy = result.ty
        let _ = CreateAndAppendApplyCallFromArray(ArrayCallee(expr, initFunc)[0],
            Call(args: args, thisType: thisTy), initFnTy, expr)
        return Load(arrayTy, result, CurrentBlock())
    }

    private func CreateAndAppendApplyCallFromArray(callee: IrVal, callContext: ArenaCallContext,
        instFuncTy: FuncType, array: AstExpr): IrVal {
        let funcCall = TryCreate(CurrentBlock(), instFuncTy.GetReturnType(), callee, callContext)
        SetExpressionLocation(funcCall, TranslateLocation(array))
        return funcCall
    }

    private func TryCreate(parent: BlockId, loc: DebugLocation, resultTy: Type, elementTy: Type,
        size: IrVal): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryRawArrayAllocate(resultTy, elementTy, size, successBlock, errorBlock,
                parent)
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let rawArrayAllocate = emit.CreateRawArrayAllocate(resultTy, elementTy, size, parent)
        SetExpressionLocation(rawArrayAllocate, loc)
        return rawArrayAllocate
    }

    private func TryCreate(parent: BlockId, resultTy: Type, callee: IrVal,
        callContext: ArenaCallContext): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryApply(resultTy, callee, callContext, successBlock, errorBlock, parent)
            currentBlock = successBlock
            return term
        }
        return emit.CreateApply(resultTy, callee, callContext, parent)
    }

    private func TranslateRawArrayByCollection(expr: AstArrayExpr, arrayTy: Type, rawArrayTy: RawArrayType): IrVal {
        let collection = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray collection"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray collection produced no value")
        let collectionTy = collection.ty
        let sizeTy = builder.context.GetInt64Ty()
        let originalObjType = ExactCollectionSizeReceiverType(collectionTy)
        let sizeFuncParamTys = ArrayList<Type>()
        sizeFuncParamTys.add(originalObjType)
        let sizeFuncTy = builder.context.GetFuncTy(sizeFuncParamTys, sizeTy)
        let funcInstTypeArgs = ArrayList<Type>()
        let sizeFunc = collectionTy.StripAllRefs().GetExpectedFunc("$sizeget", sizeFuncTy, false,
            funcInstTypeArgs, builder, true) ??
            throw IllegalStateException("RawArray collection $sizeget method is not available")
        let invokeCtx = ArenaInvokeContext(External(sizeFunc), collection,
            ArenaCallContext(thisType: collectionTy.StripAllRefs()))
        let sizeValue = CreateInvokeMaybeWithException(sizeTy, invokeCtx)

        let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
            rawArrayTy.GetElementType(), sizeValue)
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR RawArray(collection) missing initFunc")
        let args = ArrayList<IrVal>()
        args.add(rawArrayRef)
        args.add(collection)
        let instTypeArgs = ArrayList<Type>()
        let (helper, specialized) = ArrayCallee(expr, initFunc)
        if (!specialized && initFunc.TestAttr(AstAttribute.GENERIC)) {
            instTypeArgs.add(rawArrayTy.GetElementType())
        }
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), arrayTy)
        let _ = CreateApplyMaybeWithException(initFnTy.GetReturnType(), helper,
            Call(args: args, instTypeArgs: instTypeArgs, thisType: None))
        return rawArrayRef
    }

    private func TranslateRawArrayByLambda(expr: AstArrayExpr, arrayTy: Type, rawArrayTy: RawArrayType): IrVal {
        let sizeValue = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[0], "RawArray lambda size"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray lambda size produced no value")
        let rawArrayRef = TryCreate(CurrentBlock(), TranslateLocation(expr), arrayTy,
            rawArrayTy.GetElementType(), sizeValue)
        let userInitFn = Translator.TranslateASTNode(TranslatorAST.RequireFuncArgExpr(expr.args[1], "RawArray lambda init"), this) ??
            throw IllegalStateException("faithful AST2CHIR RawArray lambda init produced no value")
        let initFunc = expr.initFunc ??
            throw IllegalStateException("faithful AST2CHIR RawArray(size, initFunc) missing initFunc")
        let args = ArrayList<IrVal>()
        args.add(rawArrayRef)
        args.add(userInitFn)
        let instTypeArgs = ArrayList<Type>()
        let (helper, specialized) = ArrayCallee(expr, initFunc)
        if (!specialized && initFunc.TestAttr(AstAttribute.GENERIC)) {
            for (ty in rawArrayTy.GetTypeArgs()) {
                instTypeArgs.add(ty)
            }
        }
        let initFnTy = builder.context.GetFuncTy(TypesFromValues(args), arrayTy)
        let _ = CreateApplyMaybeWithException(initFnTy.GetReturnType(), helper,
            Call(args: args, instTypeArgs: instTypeArgs, thisType: None))
        return rawArrayRef
    }

    private func ExactCollectionSizeReceiverType(collectionTy: Type): Type {
        let strippedTy = collectionTy.StripAllRefs()
        if (let Some(customTy) <- (strippedTy as CustomType)) {
            if (let Some(defTy) <- customTy.GetCustomTypeDef().GetType()) {
                return builder.context.GetRefTy(defTy)
            }
        }
        return collectionTy
    }

    private func TypesFromValues(values: ArrayList<IrVal>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (value in values) {
            out.add(value.ty)
        }
        return out
    }

    private func TranslateTupleAccess(expr: AstSubscriptExpr): IrVal {
        let loc = TranslateLocation(expr)
        let path = ArrayList<UInt64>()
        var baseExpr: Option<AstExpr> = None
        var current: Option<AstSubscriptExpr> = expr
        while (let Some(subscript) <- current) {
            if (!subscript.isTupleAccess) {
                break
            }
            if (subscript.indexExprs.size != 1) {
                throw IllegalArgumentException("faithful AST2CHIR tuple access expects one index")
            }
            path.add(subscript.indexExprs[0].constNumValue.asInt.Uint64(), at: 0)
            baseExpr = subscript.baseExpr
            current = if (let Some(base) <- subscript.baseExpr) { base as AstSubscriptExpr } else { None }
        }
        let base = TranslateExprArg(TranslatorAST.RequireExpr(baseExpr, "tuple access base"))
        let baseValue = GetDerefedValue(base, loc)
        let field = emit.CreateField(TranslateType(expr), baseValue, path.toArray(), CurrentBlock())
        SetExpressionLocation(field, loc)
        if (expr.TestAttr(AstAttribute.IMPLICIT_ADD)) {
            SetSkipCheck(field, SkipKind.SKIP_DCE_WARNING)
        }
        return field
    }

    private func TranslateVArrayAccess(expr: AstSubscriptExpr): IrVal {
        let indexExprs = ArrayList<AstExpr>()
        var baseExpr: Option<AstExpr> = None
        var current: Option<AstSubscriptExpr> = expr
        while (let Some(subscript) <- current) {
            if (!subscript.IsVArrayAccess()) {
                break
            }
            if (subscript.indexExprs.size != 1) {
                throw IllegalArgumentException("faithful AST2CHIR VArray access expects one index")
            }
            indexExprs.add(subscript.indexExprs[0], at: 0)
            baseExpr = subscript.baseExpr
            current = if (let Some(base) <- subscript.baseExpr) { base as AstSubscriptExpr } else { None }
        }
        let args = ArrayList<IrVal>()
        let base = Translator.TranslateASTNode(TranslatorAST.RequireExpr(baseExpr, "VArray access base"), this) ??
            throw IllegalStateException("faithful AST2CHIR VArray base produced no value")
        args.add(base)
        for (indexExpr in indexExprs) {
            let indexValue = Translator.TranslateASTNode(indexExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR VArray index produced no value")
            args.add(GetDerefedValue(indexValue))
        }
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_GET, args: args)
        return CreateIntrinsicMaybeWithException(TranslateType(expr), callContext, loc: TranslateLocation(expr))
    }

    private func TranslateEnumCtorCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): IrVal {
        let loc = TranslateLocation(expr)
        let args = ArrayList<IrVal>()
        let selectorTy = GetEnumSelectorType(calleeDecl)
        let enumId = TranslatorAST.GetEnumCtorId(calleeDecl)
        let selector = if (selectorTy.IsBoolean()) {
            let createdConstant7397 = emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0), CurrentBlock())
            createdConstant7397
        } else {
            let createdConstant7399 = emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
            createdConstant7399
        }
        SetExpressionLocation(selector, loc)
        args.add(selector)
        let expectedParamTys = FuncParamTypes(expr, calleeDecl)
        AppendTranslatedCallArgs(expr, calleeDecl, args, expectedParamTys, ArrayList<IrVal>())
        let tuple = emit.CreateTuple(TranslateType(expr), args.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, loc)
        return tuple
    }

    private func CreateApplyMaybeWithException(resultTy: Type, callee: IrVal, callContext: ArenaCallContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryApply(resultTy, callee, callContext, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let apply = emit.CreateApply(resultTy, callee, callContext, CurrentBlock())
        SetExpressionLocation(apply, loc)
        return apply
    }

    private func CreateAndAppendApplyCallFromCallExpr(resultTy: Type, callee: IrVal, callContext: ArenaCallContext,
        expr: AstCallExpr): IrVal {
        let loc = TranslateLocation(expr)
        let firstNothing = GetFirstNothingTypeArgIndex(callContext.args)
        if (callContext.args.size == expr.args.size && firstNothing.isSome()) {
            let argumentRootLocation = BlockLocation(CurrentBlock())
            emit.CreateExit(None, CurrentBlock())
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), argumentRootLocation)
        }
        let result = CreateApplyMaybeWithException(resultTy, callee, callContext, loc: loc)
        let call = result
        if (expr.callKind == AstCallKind.CALL_SUPER_FUNCTION) {
            if (ArenaKind(emit.body, emit.DefExpr(call)) == ExprKind.APPLY) { SetPayloadWord(call, 2, 1u64) }
        }
        let warningLoc = if (let Some(base) <- expr.baseFunc) { TranslateLocation(base) } else { loc }
        if (firstNothing.isSome()) {
            FinalizeNothingCallArguments(call, loc, warningLoc)
            return result
        }
        if (resultTy.IsNothing()) {
            let exit = emit.CreateExit(None, CurrentBlock())
            SetExpressionLocation(exit, loc)
            currentBlock = CreateBlock()
            SetBlockLocation(CurrentBlock(), loc)
        }
        return result
    }

    private func CreateAllocateMaybeWithException(resultTy: Type, allocatedTy: Type,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryAllocate(resultTy, allocatedTy, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let allocate = emit.CreateAllocate(resultTy, allocatedTy, CurrentBlock())
        SetExpressionLocation(allocate, loc)
        return allocate
    }

    private func CreateSpawnMaybeWithException(resultTy: Type, futureObj: IrVal, spawnArg: Option<IrVal>): Unit {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            if (let Some(arg) <- spawnArg) {
                emit.CreateTrySpawn(resultTy, futureObj, arg, successBlock, errorBlock, CurrentBlock())
            } else {
                emit.CreateTrySpawn(resultTy, futureObj, successBlock, errorBlock, CurrentBlock())
            }
            currentBlock = successBlock
            return
        }
        if (let Some(arg) <- spawnArg) {
            emit.CreateSpawn(resultTy, futureObj, arg, CurrentBlock())
        } else {
            emit.CreateSpawn(resultTy, futureObj, CurrentBlock())
        }
    }

    internal static func ActiveCallArgs(expr: AstCallExpr): ArrayList<Option<AstFuncArg>> {
        if (let Some(desugarArgs) <- expr.desugarArgs) {
            return desugarArgs
        }
        let args = ArrayList<Option<AstFuncArg>>()
        for (arg in expr.args) {
            args.add(Some(arg))
        }
        return args
    }

    // Faithful port of Translator::TranslateIntrinsicCall
    // (cangjie_compiler/src/CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:515).
    // A CallExpr whose callKind is CALL_INTRINSIC_FUNCTION is lowered to a CHIR Intrinsic
    // expression (carrying the IntrinsicKind + args), instead of an Apply to a symbol. The
    // intrinsic func decl itself is intentionally not collected (FaithfulAST2CHIR.cj:442/606,
    // mirroring ASTPackage2CHIR.cpp:230/538), so codegen dispatches via the intrinsic kind.
    private func TranslateIntrinsicCall(expr: AstCallExpr): Option<IrVal> {
        // Conditions to check if this is a call to intrinsic
        if (expr.callKind != AstCallKind.CALL_INTRINSIC_FUNCTION) {
            return None
        }
        let base = TranslatorAST.RequireExpr(expr.baseFunc, "intrinsic call base")
        let target = base.GetTarget() ??
            throw IllegalStateException("faithful AST2CHIR intrinsic call base has no target")
        let identifier = target.identifier.Val()
        let resultTy = TranslateType(expr)

        // Get the intrinsic kind. Determine the package the intrinsic was declared in, mirroring
        // the C++ ordering: generic decl's package, else outer decl's generic package, else the
        // target's own package. Headless intrinsics are resolved first inside LookupPackageIntrinsicKind.
        let packageName = if (let Some(genericDecl) <- target.genericDecl) {
            genericDecl.fullPackageName
        } else if (let Some(outerDecl) <- target.outerDecl) {
            if (let Some(outerGenericDecl) <- outerDecl.genericDecl) {
                outerGenericDecl.fullPackageName
            } else {
                target.fullPackageName
            }
        } else {
            target.fullPackageName
        }
        // These std.core declarations are CHIR array operations, not runtime intrinsic IDs.
        if (packageName == "std.core") {
            if (identifier == "rawArrayAllocate" || identifier == "rawArrayAllocate2" ||
                identifier == "rawArrayAllocate3") {
                CJC_ASSERT(expr.args.size == 1)
                let element = (resultTy.StripAllRefs() as RawArrayType).getOrThrow().GetElementType()
                let size = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[0], "raw array allocation size"))
                return RequireResult(TryCreate(CurrentBlock(), TranslateLocation(expr), resultTy, element, size))
            }
            if (identifier == "rawArrayInitByValue") {
                let loc = TranslateLocation(expr)
                let types = TranslatorAST.RequireFuncType(TranslateType(base)).GetParamTypes()
                CJC_ASSERT(expr.args.size == 3 && types.size == 3)
                let values = ArrayList<IrVal>()
                for (i in 0..3) {
                    let arg = TranslateExprArg(TranslatorAST.RequireFuncArgExpr(expr.args[i], "raw array initialization argument"))
                    values.add(TypeCastOrBoxIfNeeded(arg, types[i], loc))
                }
                let unit = builder.context.GetUnitTy()
                let initArray = emit.CreateRawArrayInitByValue(unit, values[0], values[1], values[2], CurrentBlock())
                SetExpressionLocation(initArray, loc)
                let result = emit.CreateConstant(unit, UnitLiteral(), CurrentBlock())
                return result
            }
        }
        let intrinsicKind = LookupPackageIntrinsicKind(packageName, identifier) ?? IntrinsicKind.NOT_INTRINSIC

        // Translate arguments (mirrors TranslateFuncArgs(expr, nullptr, nullptr)): generate the
        // `this` object first for a non-static member intrinsic, then the explicit args with no
        // expected-type coercion.
        let args = ArrayList<IrVal>()
        let previousDefaultArgs = ArrayList<IrVal>()
        if (let Some(callee) <- expr.resolvedFunction) {
            if (callee.IsMemberDecl() && !callee.TestAttr(AstAttribute.CONSTRUCTOR) &&
                !callee.TestAttr(AstAttribute.STATIC)) {
                let thisObj = TranslateThisObjectForNonStaticMemberFuncCall(expr,
                    callee.TestAttr(AstAttribute.MUT))
                args.add(thisObj)
                previousDefaultArgs.add(thisObj)
            }
        }
        if (let Some(callee) <- expr.resolvedFunction) {
            AppendTranslatedCallArgs(expr, callee, args, ArrayList<Type>(), previousDefaultArgs)
        } else {
            for (arg in ActiveCallArgs(expr)) {
                args.add(TranslateTrivialArgWithNoSugar(arg.getOrThrow(), None))
            }
        }

        var retTy = resultTy
        if (intrinsicKind == IntrinsicKind.BLACK_BOX && !args.isEmpty()) {
            // intrinsic blackBox's signature is blackBox<T>(v: T): T;
            // args need to be converted into reference types to control variable lifetimes.
            BlackBoxModifyArgTypeToRef(args)
            retTy = args[0].ty
        }

        let instTypeArgs = ArrayList<Type>()
        if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
            for (instTy in nameRef.instTys) {
                instTypeArgs.add(TranslateType(instTy))
            }
        }
        let callContext = BodyIntrinsicArgs(kind: intrinsicKind, args: args, instTypeArgs: instTypeArgs)
        let intriVar = CreateIntrinsicMaybeWithException(retTy, callContext, loc: TranslateLocation(expr))

        if (RequireAstTy(expr).IsUnit()) {
            // Codegen will not generate a valid 'unit' value for intrinsic call.
            return emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(), CurrentBlock())
        }
        if (intrinsicKind == IntrinsicKind.BLACK_BOX && !refEq(retTy, resultTy)) {
            return Load(resultTy, intriVar, CurrentBlock())
        }
        return intriVar
    }

    private func CreateIntrinsicMaybeWithException(resultTy: Type, callContext: BodyIntrinsicArgs,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryIntrinsic(resultTy, callContext.kind, callContext.args, callContext.types, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let intrinsic = emit.CreateIntrinsic(resultTy, callContext.kind, callContext.args, callContext.types, CurrentBlock())
        SetExpressionLocation(intrinsic, loc)
        return intrinsic
    }

    private func TranslateExprArg(expr: AstExpr): IrVal {
        if (let Some(value) <- Translator.TranslateASTNode(expr, this)) {
            return value
        }
        if (RequireAstTy(expr).IsUnit()) {
            return emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(), CurrentBlock())
        }
        return emit.CreateConstant(builder.context.GetNothingType(), NullLiteral(), CurrentBlock())
    }

    private func TranslateExprArg(node: AstNode, targetTy: Type, deref!: Bool = true): IrVal {
        var value = Translator.TranslateASTNode(node, this)
        if (targetTy.IsUnit()) {
            return emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(), CurrentBlock())
        }
        if (RequireAstTy(node).IsNothing() || targetTy.IsNothing()) {
            return emit.CreateConstant(builder.context.GetNothingType(), NullLiteral(), CurrentBlock())
        }
        if (value.isNone()) {
            if (RequireAstTy(node).IsUnit() && !targetTy.IsUnit()) {
                let createdConstant7693 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                    CurrentBlock())

                value = Some(createdConstant7693)
            } else {
                return emit.CreateConstant(builder.context.GetNothingType(), NullLiteral(),
                    CurrentBlock())
            }
        }
        var result = value.getOrThrow()
        if (result.ty.IsNothing()) {
            return result
        }
        if (deref) {
            result = GetDerefedValue(result, TranslateLocation(node))
        }
        return TypeCastOrBoxIfNeeded(result, targetTy, TranslateLocation(node))
    }

    private func TranslateTrivialArgWithNoSugar(arg: AstFuncArg, expectedTy: Option<Type>): IrVal {
        let argExpr = TranslatorAST.RequireFuncArgExpr(arg, "call argument")
        var value = if (arg.withInout) {
            let argVal = GenerateLeftValue(TranslateExprAsLeftValue(argExpr), TranslateType(arg))
            let inoutArgs = ArrayList<IrVal>()
            inoutArgs.add(argVal)
            let createdIntrinsic7716 = emit.CreateIntrinsic(TranslateType(arg),IntrinsicKind.INOUT_PARAM, inoutArgs.toArray(), [], CurrentBlock())
            createdIntrinsic7716
        } else {
            TranslateExprArg(argExpr)
        }
        if (let Some(targetTy) <- expectedTy) {
            value = TypeCastOrBoxIfNeeded(value, targetTy, INVALID_LOCATION)
        }
        return value
    }

    private func GenerateLeftValue(info: ArenaLeftValueInfo, expectedTy: Type): IrVal {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return base
        }
        let baseTy = base.ty
        if (baseTy.IsRef()) {
            return emit.CreateGetElementByName(builder.context.GetRefTy(expectedTy), base,
                info.path.toArray(), CurrentBlock())
        }
        return emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
    }

    private func BlackBoxModifyArgTypeToRef(args: ArrayList<IrVal>): Unit {
        for (i in 0..args.size) {
            let arg = args[i]
            let expr = emit.DefExpr(arg)
            if (arg.ty.IsRef() || expr == ARENA_INVALID_ID) { continue }
            if (ArenaKind(emit.body, expr) == ExprKind.LOAD) {
                let address = emit.body.Operand(expr, 0)
                args[i] = IrVal(address, state.typesByValue[address])
                RemoveDeadLoadForBlackBox(arg)
            } else {
                let address = CreateAllocateMaybeWithException(builder.context.GetRefTy(arg.ty), arg.ty)
                emit.CreateStore(arg, address, CurrentBlock())
                args[i] = address
            }
        }
    }

    private func RemoveDeadLoadForBlackBox(load: IrVal): Unit {
        let users = Users(load)
        if (users.any({ user => ArenaKind(emit.body, user) != ExprKind.DEBUGEXPR })) { return }
        for (user in users) { emit.RemoveExpr(user) }
        emit.RemoveExpr(emit.DefExpr(load))
    }

    internal static func DefaultValueFuncDecl(calleeDecl: AstFuncDecl, idx: Int64): AstFuncDecl {
        if (let Some(body) <- calleeDecl.funcBody) {
            if (!body.paramLists.isEmpty() && idx < body.paramLists[0].params.size) {
                if (let Some(desugarDecl) <- body.paramLists[0].params[idx].desugarDecl) {
                    return desugarDecl
                }
            }
        }
        throw IllegalStateException("faithful AST2CHIR default argument has no desugared function")
    }

    private func GetMemberFuncParamAndRetInstTypes(expr: AstCallExpr): (ArrayList<Type>, Type) {
        let baseTy = RequireAstTy(TranslatorAST.RequireExpr(expr.baseFunc, "call base"))
        let funcType = if (let Some(genericTy) <- (baseTy as AstGenericsTy)) {
            CJC_ASSERT(genericTy.upperBounds.size == 1)
            TranslatorAST.RequireFuncType(TranslateType(genericTy.upperBounds[0]))
        } else {
            TranslatorAST.RequireFuncType(TranslateType(baseTy))
        }
        let resolvedFunction = expr.resolvedFunction.getOrThrow()
        let paramInstTys = funcType.GetParamTypes()
        let retInstTy = if (ConstructorReturnsReceiver(resolvedFunction)) {
            builder.context.GetRefTy(TranslateType(expr).StripAllRefs())
        } else if (resolvedFunction.TestAttr(AstAttribute.CONSTRUCTOR) || resolvedFunction.IsFinalizer()) {
            builder.context.GetUnitTy()
        } else {
            funcType.GetReturnType()
        }
        return (paramInstTys, retInstTy)
    }

    private func GetMemberFuncCallerInstType(expr: AstCallExpr, needExactTy!: Bool = true): Option<Type> {
        var callerType: Option<Type> = None
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(memAccess) <- (base as AstMemberAccess)) {
                if (!TranslatorAST.IsPackageMemberAccess(memAccess)) {
                    let baseExpr = TranslatorAST.RequireExpr(memAccess.baseExpr, "member function caller base")
                    callerType = Some(TranslateType(baseExpr))
                } else if (TranslatorAST.IsCallingConstructor(expr)) {
                    callerType = Some(TranslateType(expr))
                }
            } else if (TranslatorAST.IsCallingConstructor(expr)) {
                callerType = Some(TranslateType(expr))
            } else if (let Some(resolvedFunction) <- expr.resolvedFunction) {
                if (let Some(outerDecl) <- resolvedFunction.outerDecl) {
                    if (outerDecl.IsNominalDecl()) {
                        if (let Some(outerDef) <- CurrentFunction().GetParentCustomTypeDef()) {
                            if (let Some(extendDef) <- (outerDef as ExtendDef)) {
                                callerType = extendDef.GetExtendedType()
                            } else {
                                callerType = outerDef.GetType()
                            }
                            if (let Some(curCallerType) <- callerType) {
                                if (curCallerType.IsClassOrArray()) {
                                    callerType = Some(builder.context.GetRefTy(curCallerType))
                                }
                            }
                        } else if (TranslatorAST.IsStaticInit(resolvedFunction)) {
                            callerType = None
                        } else {
                            callerType = Some(TranslateType(outerDecl))
                        }
                    }
                }
            }
        } else if (TranslatorAST.IsCallingConstructor(expr)) {
            callerType = Some(TranslateType(expr))
        }

        if (needExactTy) {
            if (let Some(curCallerType) <- callerType) {
                if (let Some(resolvedFunction) <- expr.resolvedFunction) {
                    var (paramInstTys, retInstTy) = GetMemberFuncParamAndRetInstTypes(expr)
                    if (!resolvedFunction.TestAttr(AstAttribute.STATIC)) {
                        paramInstTys.add(curCallerType, at: 0)
                    }
                    let instFuncType = builder.context.GetFuncTy(paramInstTys, retInstTy)
                    let funcInstTypeArgs = ArrayList<Type>()
                    if (let Some(base) <- expr.baseFunc) {
                        if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
                            if (!resolvedFunction.TestAttr(AstAttribute.CONSTRUCTOR)) {
                                for (instTy in nameRef.instTys) {
                                    funcInstTypeArgs.add(TranslateType(instTy))
                                }
                            }
                        }
                    }
                    let root = if (let Some(refTy) <- (curCallerType as RefType)) {
                        refTy.GetBaseType()
                    } else {
                        curCallerType
                    }
                    var exactCallerType = GetExactParentType(root, resolvedFunction, instFuncType,
                        funcInstTypeArgs, false) ??
                        throw IllegalStateException("faithful AST2CHIR member caller has no exact parent type")
                    if (exactCallerType.IsClass()) {
                        exactCallerType = builder.context.GetRefTy(exactCallerType)
                    }
                    callerType = Some(exactCallerType)
                }
            }
        }

        if (let Some(resolvedFunction) <- expr.resolvedFunction) {
            if (TranslatorAST.IsStructMutFunction(resolvedFunction)) {
                if (let Some(curCallerType) <- callerType) {
                    callerType = Some(builder.context.GetRefTy(curCallerType))
                }
            }
        }
        return callerType
    }

    private func TranslateOneCallArg(expr: AstCallExpr, calleeDecl: AstFuncDecl, arg: AstFuncArg, idx: Int64,
        expectedTy: Option<Type>, previousDefaultArgs: ArrayList<IrVal>): IrVal {
        if (arg.TestAttr(AstAttribute.HAS_INITIAL)) {
            let helper = DefaultValueFuncDecl(calleeDecl, idx)
            let host = ConcreteItem(expr.baseFunc.flatMap({ base => base as AstNameReferenceExpr }), calleeDecl, expr.GetTy())
            let specialized = host.flatMap({ item => mono.getOrThrow().catalog.DefaultHelper(item, helper) }).map({ item => MonoValue(item) })
            let defaultFunc = specialized ?? GetSymbolTable(helper)
            let retTy = TranslateType(arg)
            let instArgs = if (specialized.isSome() || calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
                ArrayList<Type>()
            } else {
                TranslateFuncInstArgs(expr, calleeDecl)
            }
            var value = CreateApplyMaybeWithException(retTy, defaultFunc,
                Call(args: previousDefaultArgs.clone(), instTypeArgs: instArgs,
                    thisType: GetMemberFuncCallerInstType(expr)), loc: TranslateLocation(expr))
            if (let Some(targetTy) <- expectedTy) {
                value = CoerceValueForExpectedType(value, targetTy)
            }
            return value
        }
        return TranslateTrivialArgWithNoSugar(arg, expectedTy)
    }

    private func AppendTranslatedCallArgs(expr: AstCallExpr, calleeDecl: AstFuncDecl, out: ArrayList<IrVal>,
        expectedParamTys: ArrayList<Type>, previousDefaultArgs: ArrayList<IrVal>): Unit {
        let args = ActiveCallArgs(expr)
        var idx: Int64 = 0
        for (arg in args) {
            let funcArg = arg.getOrThrow()
            let value = if (idx < expectedParamTys.size) {
                TranslateOneCallArg(expr, calleeDecl, funcArg, idx, Some(expectedParamTys[idx]), previousDefaultArgs)
            } else {
                TranslateOneCallArg(expr, calleeDecl, funcArg, idx, None, previousDefaultArgs)
            }
            out.add(value)
            previousDefaultArgs.add(value)
            idx++
        }
    }

    // C++ CHIR Translator::TranslateCFuncConstructorCall (TranslateCallExpr.cpp:756): a builtin
    // `CFunc<T>(p)` constructor reinterprets its single argument as the CFunc type. The base is the
    // CFUNC builtin decl (no resolvedFunction / not a FuncDecl), so it must be handled before the
    // function-value-call path, which would otherwise try to look the `CFunc` base up in the symbol
    // table. Translate the single argument, deref it and cast it to the call's CFunc result type --
    // exactly C++ TranslateExprArg(arg, TranslateType(ce.GetTy()), /*deref=*/true).
    private func TranslateCFuncConstructorCall(expr: AstCallExpr): Option<IrVal> {
        if (!IsValidCFuncConstructorCall(expr)) {
            return None
        }
        let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "CFunc constructor argument")
        let targetTy = TranslateType(expr)
        let value = TranslateExprArg(arg, targetTy, deref: true)
        return Some(value)
    }

    // C++ CHIR Translator::TranslateCStringCtorCall (TranslateCallExpr.cpp:606): a builtin
    // `CString(p)` constructor lowers to a CSTRING_INIT intrinsic over its single argument. Its base
    // is the CSTRING builtin decl (no resolvedFunction / not a FuncDecl), so like the CFunc
    // constructor it must be handled before the function-value-call path.
    private func TranslateCStringCtorCall(expr: AstCallExpr): Option<IrVal> {
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(target) <- base.GetTarget()) {
                if (let Some(builtinDecl) <- (target as BuiltInDecl)) {
                    if (builtinDecl.IsType(BuiltInType.CSTRING)) {
                        let ty = TranslateType(expr)
                        let arg = TranslatorAST.RequireFuncArgExpr(expr.args[0], "CString constructor argument")
                        let args = ArrayList<IrVal>()
                        args.add(TranslateExprArg(arg))
                        let createdIntrinsic8003 = emit.CreateIntrinsic(ty,IntrinsicKind.CSTRING_INIT, args.toArray(), [], CurrentBlock())
                        return Some(createdIntrinsic8003)
                    }
                }
            }
        }
        return None
    }

    private func TranslateFuncTypeValueCall(expr: AstCallExpr): Option<IrVal> {
        if (expr.resolvedFunction.isSome()) {
            return None
        }
        let base = TranslatorAST.RequireExpr(expr.baseFunc, "function-value call base")
        let callee = TranslateExprArg(base)
        let funcType = TranslatorAST.RequireFuncType(callee.ty)
        let paramInstTys = funcType.GetParamTypes()
        let argValues = ArrayList<IrVal>()
        var idx: Int64 = 0
        for (arg in ActiveCallArgs(expr)) {
            let funcArg = arg.getOrThrow()
            if (funcArg.expr.isSome()) {
                let expectedTy: Option<Type> = if (idx < paramInstTys.size) { Some(paramInstTys[idx]) } else { None }
                argValues.add(TranslateTrivialArgWithNoSugar(funcArg, expectedTy))
            }
            idx++
        }
        return Some(CreateAndAppendApplyCallFromCallExpr(funcType.GetReturnType(), callee,
            Call(args: argValues), expr))
    }

    private func CreateInvokeMaybeWithException(resultTy: Type, callContext: ArenaInvokeContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryInvoke(resultTy, callContext, successBlock, errorBlock, CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let invoke = emit.CreateInvoke(resultTy, callContext, CurrentBlock())
        SetExpressionLocation(invoke, loc)
        return invoke
    }

    private func CreateInvokeStaticMaybeWithException(resultTy: Type, callContext: ArenaInvokeContext,
        loc!: DebugLocation = INVALID_LOCATION): IrVal {
        if (let Some(errorBlock) <- CurrentTryCatchBlock()) {
            let successBlock = CreateBlock()
            let term = emit.CreateTryInvokeStatic(resultTy, callContext, successBlock, errorBlock,
                CurrentBlock())
            SetExpressionLocation(term, loc)
            currentBlock = successBlock
            return term
        }
        let invoke = emit.CreateInvokeStatic(resultTy, callContext, CurrentBlock())
        SetExpressionLocation(invoke, loc)
        return invoke
    }

    private func FuncParamTypes(expr: AstCallExpr, calleeDecl: AstFuncDecl,
        thisType!: Option<Type> = None): ArrayList<Type> {
        let out = ArrayList<Type>()
        let funcTy = TranslatorAST.CallBaseFuncTy(expr, calleeDecl)
        let genericParams = TranslateFuncGenericParams(calleeDecl)
        let replacements = TranslateFuncInstArgs(expr, calleeDecl)
        AddMemberOwnerGenericReplacements(calleeDecl, thisType, genericParams, replacements)
        for (paramTy in funcTy.paramTys) {
            out.add(SubstituteGenericType(TranslateType(paramTy), genericParams, replacements))
        }
        return out
    }

    private func AddMemberOwnerGenericReplacements(calleeDecl: AstFuncDecl, thisType: Option<Type>,
        genericParams: ArrayList<GenericType>, replacements: ArrayList<Type>): Unit {
        let outer = match (calleeDecl.outerDecl) {
            case Some(value) => value
            case None => return
        }
        if (!outer.IsNominalDecl()) {
            return
        }
        let generic = match (outer.GetGeneric()) {
            case Some(value) => value
            case None => return
        }
        let receiverTy = match (thisType) {
            case Some(value2) => value2
            case None => return
        }
        let receiverCustom = match (receiverTy.StripAllRefs() as CustomType) {
            case Some(value3) => value3
            case None => return
        }
        let receiverArgs = receiverCustom.GetGenericArgs()
        var idx: Int64 = 0
        while (idx < generic.typeParameters.size && idx < receiverArgs.size) {
            match (generic.typeParameters[idx].GetTy()) {
                case Some(paramTy) =>
                    match (TranslateType(paramTy) as GenericType) {
                        case Some(genericTy) =>
                            genericParams.add(genericTy)
                            replacements.add(receiverArgs[idx])
                        case None => ()
                    }
                case None => ()
            }
            idx++
        }
    }

    private func TranslateEnumMemberAccess(member: AstMemberAccess): IrVal {
        let constructor = ResolveMemberAccessTarget(member, "faithful AST2CHIR enum member access")
        let baseExpr = TranslatorAST.RequireExpr(member.baseExpr, "enum member access base")
        let enumTy = (RequireAstTy(baseExpr) as AstEnumTy) ??
            throw IllegalStateException("faithful AST2CHIR enum member access base is not EnumTy")
        let enumDecl = enumTy.decl ??
            throw IllegalStateException("faithful AST2CHIR enum member access EnumTy has no declaration")
        let enumId = TranslatorAST.GetEnumCtorId(constructor)
        let enumType = TranslateType(enumTy)
        let loc = TranslateLocation(constructor)
        let selectorTy = GetSelectorType(enumTy)
        let selector = if (selectorTy.IsBoolean()) {
            let createdConstant8139 = emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0), CurrentBlock())
            createdConstant8139
        } else {
            let createdConstant8141 = emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
            createdConstant8141
        }
        SetExpressionLocation(selector, loc)
        let selectorValue = selector
        if (!enumDecl.hasArguments) {
            return TypeCastOrBoxIfNeeded(selectorValue, enumType, loc)
        }
        let args = ArrayList<IrVal>()
        args.add(selectorValue)
        let tuple = emit.CreateTuple(enumType, args.toArray(), CurrentBlock())
        SetExpressionLocation(tuple, TranslateLocation(member))
        return tuple
    }

    private func TranslateMemberFuncCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): IrVal {
        let loc = TranslateLocation(expr)
        let argValues = ArrayList<IrVal>()
        let calleeInfo = if (let Some(base) <- expr.baseFunc) {
            if (let Some(member) <- (base as AstMemberAccess)) {
                GetInstCalleeInfoFromMemberAccess(member, calleeDecl)
            } else if (let Some(refExpr) <- (base as AstRefExpr)) {
                GetInstCalleeInfoFromRefExpr(refExpr, calleeDecl)
            } else {
                throw IllegalStateException("faithful AST2CHIR unsupported member call base")
            }
        } else {
            throw IllegalStateException("faithful AST2CHIR member call has no base")
        }
        let resultTy = if (subst.isSome() && !ConstructorReturnsReceiver(calleeDecl)) { TranslateType(expr) } else { calleeInfo.instRetTy }
        var thisType: Option<Type> = Some(calleeInfo.thisType)
        var thisObj: Option<IrVal> = None
        var expectedThisObjTy: Option<Type> = None
        if (!calleeDecl.TestAttr(AstAttribute.STATIC)) {
            let rawObj = TranslateThisObjectForNonStaticMemberFuncCall(expr,
                calleeDecl.TestAttr(AstAttribute.MUT))
            expectedThisObjTy = if (calleeInfo.isVirtualFuncCall) {
                Some(AddRefIfFuncIsMutOrClass(calleeInfo.instParentCustomTy, calleeInfo.originalFuncDecl))
            } else {
                if (calleeInfo.instParamTys.isEmpty()) {
                    None
                } else {
                    Some(calleeInfo.instParamTys[0])
                }
            }
            thisType = expectedThisObjTy
            let obj = if (let Some(expectedTy) <- expectedThisObjTy) {
                TypeCastOrBoxIfNeeded(rawObj, expectedTy, INVALID_LOCATION)
            } else {
                rawObj
            }
            thisObj = obj
        }
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: thisType)
        let previousDefaultArgs = ArrayList<IrVal>()
        if (let Some(obj) <- thisObj) {
            previousDefaultArgs.add(obj)
        }
        AppendTranslatedCallArgs(expr, calleeDecl, argValues, expectedParamTys, previousDefaultArgs)
        if (calleeInfo.isVirtualFuncCall) {
            if (calleeDecl.TestAttr(AstAttribute.STATIC)) {
                let parentTy = thisType ?? TranslateMemberOwnerType(calleeDecl)
                let topLevelFunc = CurrentFunction()
                let rtti = if (TranslatorAST.RequireExpr(expr.baseFunc, "member call base").astKind == ASTKind.REF_EXPR &&
                    !topLevelFunc.TestAttr(Attribute.STATIC)) {
                    let createdGetRTTI8206 = emit.CreateGetRTTI(builder.context.GetUnitTy(),
                        GetCurrentThisObject(), CurrentBlock())
                    createdGetRTTI8206
                } else {
                    let createdGetRTTIStatic8209 = emit.CreateGetRTTIStatic(builder.context.GetUnitTy(),
                        parentTy.StripAllRefs(), CurrentBlock())
                    createdGetRTTIStatic8209
                }
                // C++ TranslateCallExpr.cpp:910-911 delegates overflow-name selection to GenerateInvokeCallContext.
                let invokeCtx = GenerateInvokeCallContext(calleeInfo, rtti, argValues,
                    strategy: EffectiveOverflow(expr))
                let invoke = CreateInvokeStaticMaybeWithException(resultTy, invokeCtx, loc: loc)
                if (GetFirstNothingTypeArgIndex(argValues.toArray()).isSome()) {
                    FinalizeNothingCallArguments(invoke, loc, TranslateLocation(
                        TranslatorAST.RequireExpr(expr.baseFunc, "member call base")))
                }
                return invoke
            }
            let obj = thisObj ?? throw IllegalStateException("faithful AST2CHIR virtual member call has no this object")
            // C++ TranslateCallExpr.cpp:918-919 delegates overflow-name selection to GenerateInvokeCallContext.
            let invokeCtx = GenerateInvokeCallContext(calleeInfo, obj, argValues,
                strategy: EffectiveOverflow(expr))
            let invoke = CreateInvokeMaybeWithException(resultTy, invokeCtx, loc: loc)
            if (GetFirstNothingTypeArgIndex(argValues.toArray()).isSome()) {
                FinalizeNothingCallArguments(invoke, loc, TranslateLocation(
                    TranslatorAST.RequireExpr(expr.baseFunc, "member call base")))
            }
            return invoke
        }
        if (let Some(obj) <- thisObj) {
            argValues.add(obj, at: 0)
        }
        let specialized = Specialization(expr, calleeDecl)
        let instTypeArgs = if (specialized.isSome()) { ArrayList<Type>() } else { calleeInfo.instantiatedTypeArgs }
        let callee = specialized ?? GetSymbolTable(calleeInfo.originalFuncDecl)
        return CreateAndAppendApplyCallFromCallExpr(resultTy, callee, Call(args: argValues,
            instTypeArgs: instTypeArgs, thisType: Some(calleeInfo.thisType)), expr)
    }

    private func TranslateFuncInstArgs(expr: AstCallExpr, calleeDecl: AstFuncDecl): ArrayList<Type> {
        let out = ArrayList<Type>()
        if (calleeDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            return out
        }
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(nameRef) <- (base as AstNameReferenceExpr)) {
                for (instTy in nameRef.instTys) {
                    out.add(TranslateType(instTy))
                }
            }
        }
        if (out.isEmpty() && calleeDecl.TestAttr(AstAttribute.GENERIC)) {
            // Sema can leave instTys empty for an inferred variadic call while
            // retaining the instantiated signature on the call base.
            let declared = TranslatorAST.RequireFuncType(TranslateType(calleeDecl))
            let instantiated = TranslatorAST.RequireFuncType(TranslateType(TranslatorAST.CallBaseFuncTy(expr, calleeDecl)))
            let (matched, mapping) = declared.CalculateGenericTyMapping(instantiated)
            if (matched) {
                for (param in TranslateFuncGenericParams(calleeDecl)) {
                    out.add(mapping.get(param) ?? return ArrayList<Type>())
                }
            }
        }
        return out
    }

    private func TranslateFuncGenericParams(calleeDecl: AstFuncDecl): ArrayList<GenericType> {
        let out = ArrayList<GenericType>()
        if (let Some(generic) <- calleeDecl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (TranslateType(paramTy) as GenericType)) {
                        out.add(genericTy)
                    }
                }
            }
        }
        if (out.isEmpty() && calleeDecl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            if (let Some(outer) <- calleeDecl.outerDecl) {
                if (let Some(enumDecl) <- (outer as AstEnumDecl)) {
                    if (let Some(generic) <- enumDecl.generic) {
                        for (param in generic.typeParameters) {
                            if (let Some(paramTy) <- param.GetTy()) {
                                if (let Some(genericTy) <- (TranslateType(paramTy) as GenericType)) {
                                    out.add(genericTy)
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    private func SubstituteGenericType(ty: Type, genericParams: ArrayList<GenericType>,
        replacements: ArrayList<Type>): Type {
        if (genericParams.isEmpty() || replacements.isEmpty()) {
            return ty
        }
        if (let Some(genericTy) <- (ty as GenericType)) {
            if (let Some(replacement) <- TranslatorAST.FindGenericReplacement(genericTy, genericParams, replacements)) {
                return replacement
            }
            return ty
        }
        if (let Some(refTy) <- (ty as RefType)) {
            return builder.context.GetRefTy(SubstituteGenericType(refTy.GetBaseType(), genericParams, replacements))
        }
        if (let Some(rawArrayTy) <- (ty as RawArrayType)) {
            return builder.context.GetRawArrayTy(SubstituteGenericType(rawArrayTy.GetElementType(), genericParams, replacements),
                dims: rawArrayTy.GetDims())
        }
        if (let Some(varrayTy) <- (ty as VArrayType)) {
            return builder.context.GetVArrayTy(SubstituteGenericType(varrayTy.GetElementType(), genericParams, replacements),
                varrayTy.size)
        }
        if (let Some(pointerTy) <- (ty as CPointerType)) {
            return builder.context.GetCPointerTy(SubstituteGenericType(pointerTy.GetElementType(), genericParams, replacements))
        }
        if (let Some(boxTy) <- (ty as BoxType)) {
            return builder.context.GetBoxTy(SubstituteGenericType(boxTy.GetBaseType(), genericParams, replacements))
        }
        if (let Some(tupleTy) <- (ty as TupleType)) {
            return builder.context.GetTupleTy(SubstituteGenericTypeArgs(tupleTy.GetTypeArgs(), genericParams, replacements))
        }
        if (let Some(funcTy) <- (ty as FuncType)) {
            let params = SubstituteGenericTypeArgs(funcTy.GetParamTypes(), genericParams, replacements)
            let retTy = SubstituteGenericType(funcTy.GetReturnType(), genericParams, replacements)
            return builder.context.GetFuncTy(params, retTy, hasVarLenParam: funcTy.HasVarArg(), isCFunc: funcTy.IsCFunc())
        }
        if (let Some(structTy) <- (ty as StructType)) {
            return builder.context.GetStructTy(structTy.GetStructDef(),
                SubstituteGenericTypeArgs(structTy.GetGenericArgs(), genericParams, replacements))
        }
        if (let Some(classTy) <- (ty as ClassType)) {
            return builder.context.GetClassTy(classTy.GetClassDef(),
                SubstituteGenericTypeArgs(classTy.GetGenericArgs(), genericParams, replacements))
        }
        if (let Some(enumTy) <- (ty as EnumType)) {
            return builder.context.GetEnumTy(enumTy.GetEnumDef(),
                SubstituteGenericTypeArgs(enumTy.GetGenericArgs(), genericParams, replacements))
        }
        return ty
    }

    private func SubstituteGenericTypeArgs(args: ArrayList<Type>, genericParams: ArrayList<GenericType>,
        replacements: ArrayList<Type>): ArrayList<Type> {
        let out = ArrayList<Type>()
        for (arg in args) {
            out.add(SubstituteGenericType(arg, genericParams, replacements))
        }
        return out
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.cpp:204-215.
    private func CreateGetElementRefWithPath(loc: DebugLocation, lhsBase: IrVal, path: ArrayList<String>,
        block: BlockId, customType: CustomType): IrVal {
        let (memberType, isReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(customType, path, builder)
        let memberRefType = builder.context.GetRefTy(memberType)
        let getMemberRef = emit.CreateGetElementByName(memberRefType, lhsBase, path.toArray(), block)
        SetExpressionLocation(getMemberRef, loc)
        let result = getMemberRef
        if (((emit.body.ValueAttributes(lhsBase.id)[0] & ArenaAttr(Attribute.READONLY)) != 0) || isReadOnly) {
            AppendAttrs(result.id, ArenaAttr(Attribute.READONLY), 0)
        }
        return result
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:221-294.
    private func TranslateThisObjectForNonStaticMemberFuncCall(expr: AstCallExpr,
        needsMutableThis: Bool): IrVal {
        CJC_ASSERT(expr.resolvedFunction.isSome())
        let resolved = expr.resolvedFunction.getOrThrow()
        CJC_ASSERT(TranslatorAST.IsInstanceMember(resolved))
        CJC_ASSERT(resolved.outerDecl.isSome())
        CJC_ASSERT(!IsCallRegularInit(expr))

        var thisObj: Option<IrVal> = None
        let loc = TranslateLocation(expr)
        if (let Some(baseFunc) <- expr.baseFunc) {
            if (let Some(memberAccess) <- (baseFunc as AstMemberAccess)) {
                CJC_ASSERT(memberAccess.baseExpr.isSome())
                let baseExpr = memberAccess.baseExpr.getOrThrow()
                if (TranslatorAST.IsThisOrSuperRef(baseExpr)) {
                    thisObj = Some(GetCurrentThisObject(resolved))
                } else {
                    let thisObjValueInfo = TranslateExprAsLeftValue(baseExpr)
                    thisObj = thisObjValueInfo.base
                    if (!thisObjValueInfo.path.isEmpty()) {
                        let base = thisObj.getOrThrow()
                        let baseType = base.ty
                        let lhsCustomType = (baseType.StripAllRefs() as CustomType).getOrThrow()
                        if (baseType.IsRef()) {
                            thisObj = Some(CreateGetElementRefWithPath(loc, base, thisObjValueInfo.path,
                                CurrentBlock(), lhsCustomType))
                        } else {
                            let memberType = GetInstMemberTypeByName(lhsCustomType, thisObjValueInfo.path, builder)
                            let getMember = emit.CreateFieldByName(memberType, base, thisObjValueInfo.path.toArray(),
                                CurrentBlock())
                            SetExpressionLocation(getMember, loc)
                            thisObj = Some(getMember)
                        }
                    }
                }
                if (thisObj.isNone()) {
                    let baseAstType = RequireAstTy(baseExpr)
                    if (baseAstType.IsUnit()) {
                        let createdConstant8410 = emit.CreateConstant(builder.context.GetUnitTy(), UnitLiteral(),
                            CurrentBlock())

                        thisObj = Some(createdConstant8410)
                    } else if (baseAstType.IsNothing()) {
                        let createdConstant8413 = emit.CreateConstant(builder.context.GetNothingType(),
                            NullLiteral(), CurrentBlock())

                        thisObj = Some(createdConstant8413)
                    } else {
                        CJC_ABORT()
                    }
                }
            }
        }
        if (thisObj.isNone()) {
            thisObj = Some(GetCurrentThisObject(resolved))
        }

        var result = thisObj.getOrThrow()
        let thisObjType = result.ty
        CJC_ASSERT(thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
            thisObjType.IsReferenceTypeWithRefDims(1) ||
            thisObjType.IsValueOrGenericTypeWithRefDims(1) ||
            thisObjType.IsValueOrGenericTypeWithRefDims(0))
        if (!needsMutableThis) {
            if (thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
                thisObjType.IsValueOrGenericTypeWithRefDims(1)) {
                let pureThisObjType = thisObjType.StripAllRefs()
                var targetType = pureThisObjType
                if (pureThisObjType.IsReferenceType()) {
                    targetType = builder.context.GetRefTy(pureThisObjType)
                }
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        } else {
            CJC_ASSERT(!thisObjType.IsValueOrGenericTypeWithRefDims(0))
            if (thisObjType.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                let pureThisObjType = thisObjType.StripAllRefs()
                let targetType = builder.context.GetRefTy(pureThisObjType)
                let load = Load(targetType, result, CurrentBlock())
                SetExpressionLocation(load, loc)
                result = load
            }
        }
        return result
    }

    private func NormalizeThisObjectForNonStaticMemberFuncCall(rawThisObj: IrVal, needsMutableThis: Bool): IrVal {
        let rawThisObjTy = rawThisObj.ty
        if (!(rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
            rawThisObjTy.IsReferenceTypeWithRefDims(1) ||
            rawThisObjTy.IsValueOrGenericTypeWithRefDims(1) ||
            rawThisObjTy.IsValueOrGenericTypeWithRefDims(0))) {
            throw IllegalStateException("faithful AST2CHIR unsupported this object type: ${rawThisObjTy.ToString()}")
        }
        var thisObj = rawThisObj
        if (!needsMutableThis) {
            if (rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM) ||
                rawThisObjTy.IsValueOrGenericTypeWithRefDims(1)) {
                let pureThisObjTy = rawThisObjTy.StripAllRefs()
                var targetTy = pureThisObjTy
                if (pureThisObjTy.IsReferenceType()) {
                    targetTy = builder.context.GetRefTy(pureThisObjTy)
                }
                let createdLoad8474 = Load(targetTy, rawThisObj, CurrentBlock())
                thisObj = createdLoad8474
            }
        } else {
            if (rawThisObjTy.IsValueOrGenericTypeWithRefDims(0)) {
                throw IllegalStateException("faithful AST2CHIR mutable this object is not a reference: ${rawThisObjTy.ToString()}")
            }
            if (rawThisObjTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                let pureThisObjTy = rawThisObjTy.StripAllRefs()
                let targetTy = builder.context.GetRefTy(pureThisObjTy)
                let createdLoad8483 = Load(targetTy, rawThisObj, CurrentBlock())
                thisObj = createdLoad8483
            }
        }
        return thisObj
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateCallExpr.cpp:76-94.
    private func GetCurrentThisObject(resolved: AstFuncDecl): IrVal {
        let currentFunction = CurrentFunction()
        let thisVariable = GetCurrentThisObject()
        let isThisRef = currentFunction.IsConstructor() || currentFunction.TestAttr(Attribute.MUT) ||
            currentFunction.GetFuncKind() == FuncKind.SETTER
        let needThisRef = resolved.TestAttr(AstAttribute.MUT) ||
            resolved.TestAttr(AstAttribute.CONSTRUCTOR) || resolved.isSetter
        if (IsStructOrExtendMethod(currentFunction) && isThisRef && !needThisRef) {
            let objectType = thisVariable.ty
            CJC_ASSERT(objectType.IsRef())
            let objectBaseType = (objectType as RefType).getOrThrow().GetBaseType()
            CJC_ASSERT(!objectBaseType.IsRef())
            CJC_ASSERT(objectBaseType.IsStruct())
            return Load(objectBaseType, thisVariable, CurrentBlock())
        }
        return thisVariable
    }

    private func GetCurrentThisObject(): IrVal {
        let fn = CurrentFunction()
        if (ConstructorReturnsReceiver(fn)) {
            let receiver = Load(fn.GetReturnType().getOrThrow(),
                GroupReturn(emit.body.RootGroup()).getOrThrow(), CurrentBlock())
            return receiver
        }
        if (fn.GetNumOfParams() > 0) {
            return RootParam(0)
        }
        throw IllegalStateException("faithful AST2CHIR member access requires current this object")
    }

    private func TranslateMemberOwnerType(funcDecl: AstFuncDecl): Type {
        let outer = funcDecl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR member function has no owner decl")
        return TranslateType(outer)
    }

    private func TranslateStructOrClassCtorCall(expr: AstCallExpr, calleeDecl: AstFuncDecl): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let thisTy = TranslateType(expr).StripAllRefs()
        let thisRefTy = builder.context.GetRefTy(thisTy)
        let userArgs = ArrayList<IrVal>()
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: Some(thisRefTy))
        AppendTranslatedCallArgs(expr, calleeDecl, userArgs, expectedParamTys, ArrayList<IrVal>())
        let thisObj = if (TranslatorAST.IsSuperOrThisCall(expr)) {
            CastValueIfNeeded(GetCurrentConstructorThisObject(), thisRefTy)
        } else {
            let allocated = CreateAllocateMaybeWithException(thisRefTy, thisTy, loc: loc)
            SetWarning(allocated, loc)
            allocated
        }
        let args = ArrayList<IrVal>()
        args.add(thisObj)
        for (arg in userArgs) {
            args.add(arg)
        }
        let callee = Specialization(expr, calleeDecl) ?? GetSymbolTable(calleeDecl)
        let returnsReceiver = ConstructorReturnsReceiver(calleeDecl)
        let resultType = if (returnsReceiver) { thisRefTy } else { builder.context.GetUnitTy() }
        let result = CreateAndAppendApplyCallFromCallExpr(resultType, callee,
            Call(args: args, thisType: thisRefTy), expr)
        let updatedReceiver = if (returnsReceiver) { result } else { thisObj }
        if (returnsReceiver && TranslatorAST.IsSuperOrThisCall(expr)) {
            StoreConstructorReceiver(updatedReceiver)
        }
        if (let Some(outerDecl) <- calleeDecl.outerDecl) {
            if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
                if (TranslatorAST.IsSuperOrThisCall(expr)) {
                    return None
                }
                let load = Load(thisTy, thisObj, CurrentBlock())
                SetExpressionLocation(load, loc)
                if (TranslatorAST.IsSuperOrThisCall(expr)) {
                    SetSkipCheck(load, SkipKind.SKIP_DCE_WARNING)
                }
                return Some(load)
            }
        }
        return Some(updatedReceiver)
    }

    private func GetCurrentConstructorThisObject(): IrVal {
        return GetCurrentThisObject()
    }

    private func StoreConstructorReceiver(value: IrVal): Unit {
        let fn = CurrentFunction()
        CJC_ASSERT(ConstructorReturnsReceiver(fn))
        let receiver = CastValueIfNeeded(value, fn.GetReturnType().getOrThrow())
        emit.CreateStore(receiver, GroupReturn(emit.body.RootGroup()).getOrThrow(), CurrentBlock())
    }

    private func CreateEnumSelectorConstant(constructor: AstDecl): IrVal {
        return CreateEnumSelectorConstant(GetEnumSelectorType(constructor), TranslatorAST.GetEnumCtorId(constructor))
    }

    private func CreateEnumSelectorConstantForName(enumTy: Type, ctorName: String): IrVal {
        return CreateEnumSelectorConstant(GetEnumSelectorType(enumTy), TranslatorAST.GetEnumCtorIdByName(enumTy, ctorName))
    }

    private func CreateEnumSelectorConstant(selectorTy: Type, enumId: Int64): IrVal {
        if (selectorTy.IsBoolean()) {
            return emit.CreateConstant(selectorTy, BoolLiteral(enumId != 0), CurrentBlock())
        }
        return emit.CreateConstant(selectorTy, IntLiteral(enumId), CurrentBlock())
    }

    private func GetEnumSelectorType(constructor: AstDecl): Type {
        let outer = constructor.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR enum constructor has no outer enum")
        let enumDecl = (outer as AstEnumDecl) ??
            throw IllegalStateException("faithful AST2CHIR enum constructor outer is not enum")
        return if (TranslatorAST.IsOptionLikeEnumDecl(enumDecl)) {
            builder.context.GetBoolTy()
        } else {
            builder.context.GetUInt32Ty()
        }
    }

    private func GetEnumSelectorType(ty: Type): Type {
        if (let Some(enumTy) <- (ty.StripAllRefs() as EnumType)) {
            return if (enumTy.GetEnumDef().IsOptionLike()) {
                builder.context.GetBoolTy()
            } else {
                builder.context.GetUInt32Ty()
            }
        }
        return builder.context.GetUInt32Ty()
    }

    private func FlattenVarWithPatternDecl(pattern: AstPattern, initValue: Option<IrVal>,
        isLocalPattern!: Bool = true): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            HandleVarWithVarPattern(varPattern, initValue, isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            HandleTupleOrEnumPatternDecl(tuplePattern, tuplePattern.patterns, initValue,
                isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            HandleTupleOrEnumPatternDecl(enumPattern, enumPattern.patterns, initValue, isLocalPattern: isLocalPattern)
            return
        }
        if (let Some(_) <- (pattern as AstWildcardPattern)) {
            return
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func HandleVarWithVarPattern(pattern: AstVarPattern, initValue: Option<IrVal>,
        isLocalPattern!: Bool = true): Unit {
        let varDecl = pattern.varDecl ??
            throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
        var leftValue = TranslateLeftValueOfVarDecl(varDecl, initValue.isNone(), isLocalPattern)
        if (let Some(value) <- initValue) {
            let storedValue = StoreRValueToLValue(varDecl, value, leftValue)
            leftValue = Some(storedValue)
        }
        SetSymbolTable(varDecl, leftValue ??
            throw IllegalStateException("faithful AST2CHIR var pattern has no left value"))
    }

    private func HandleTupleOrEnumPatternDecl(pattern: AstPattern, subPatterns: ArrayList<AstPattern>,
        initValue: Option<IrVal>, isLocalPattern!: Bool = true): Unit {
        let isEnumPattern = pattern.astKind == ASTKind.ENUM_PATTERN
        var leftValue: Option<IrVal> = None
        if (let Some(value) <- initValue) {
            leftValue = Some(CastValueIfNeeded(GetDerefedValue(value), TranslateType(pattern)))
        }
        var idx: Int64 = 0
        for (subPattern in subPatterns) {
            var fieldValue: Option<IrVal> = None
            if (let Some(value) <- leftValue) {
                let baseValue = if (isEnumPattern) {
                    let enumPattern = (pattern as AstEnumPattern) ??
                        throw IllegalStateException("faithful AST2CHIR enum pattern has wrong AST kind")
                    CastEnumValueToConstructorTupleType(value, enumPattern)
                } else {
                    value
                }
                let path = ArrayList<UInt64>()
                path.add(UInt64(if (isEnumPattern) { idx + 1 } else { idx }))
                let createdField8825 = emit.CreateField(TranslateType(subPattern),
                    GetDerefedValue(baseValue), path.toArray(), CurrentBlock())

                fieldValue = createdField8825
            }
            FlattenVarWithPatternDecl(subPattern, fieldValue, isLocalPattern: isLocalPattern)
            idx++
        }
    }

    private func TranslateTrivialAssign(expr: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        var rhs: IrVal
        var path = ArrayList<String>()
        var lhs: Option<IrVal> = None
        if (leftExpr.mapExpr.isSome()) {
            let info = TranslateExprAsLeftValue(leftExpr)
            lhs = info.base
            path = info.path
            if (!path.isEmpty()) {
                let base = info.base.getOrThrow()
                let memberRefExpr = emit.CreateGetElementByName(
                    builder.context.GetRefTy(TranslateType(leftExpr)), base, path.toArray(), CurrentBlock())

                let memberRef = memberRefExpr
                exprValueTable[leftExpr.objectId] = memberRef
            }
            rhs = TranslateExprArg(rightExpr)
        } else {
            rhs = TranslateExprArg(rightExpr)
            let info = TranslateExprAsLeftValue(leftExpr)
            lhs = info.base
            path = info.path
        }
        if (lhs.isNone()) {
            return None
        }
        let lhsValue = lhs.getOrThrow()
        if (!path.isEmpty()) {
            CreateAndAppendWrappedStoreElementByName(loc, rhs, lhsValue, path)
        } else {
            CreateAndAppendWrappedStore(rhs, lhsValue, loc)
        }
        return None
    }

    private func TranslateCompoundAssign(expr: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Option<IrVal> {
        let loc = TranslateLocation(expr)
        let leftValueInfo = TranslateExprAsLeftValue(leftExpr)
        let lhsValue = LoadLeftValue(leftValueInfo, TranslateType(leftExpr)) ??
            throw IllegalStateException("faithful AST2CHIR compound lhs produced no value")
        var compoundValue: IrVal
        if (expr.op == AstTokenKind.AND_ASSIGN) {
            compoundValue = TransShortCircuitAnd(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR compound &&= produced no value")
        } else if (expr.op == AstTokenKind.OR_ASSIGN) {
            compoundValue = TransShortCircuitOr(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR compound ||= produced no value")
        } else {
            let rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR compound rhs produced no value")
            let resultTy = lhsValue.ty
            let mayHaveException = TranslatorAST.OperatorMayThrow(expr.op, EffectiveOverflow(expr), resultTy)
            if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
                let successBlock = CreateBlock()
                let opResult = emit.CreateTryBinaryExpression(resultTy, TranslatorAST.ToCHIRCompoundAssignOp(expr.op),
                    lhsValue, rhsValue, successBlock, errorBlock, CurrentBlock())

                emit.body.SetExprPayload(emit.DefExpr(opResult), [UInt64(OverflowStrategyIndex(EffectiveOverflow(expr)))])
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
                currentBlock = successBlock
            } else {
                let opResult = emit.CreateBinaryExpression(TranslatorAST.ToCHIRCompoundAssignOp(expr.op), resultTy, lhsValue,
                    rhsValue, CurrentBlock(), overflowStrategy: EffectiveOverflow(expr))
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
            }
        }
        StoreToLeftValue(leftValueInfo, compoundValue)
        return None
    }

    private func TranslatePropertySetterAssign(assign: AstAssignExpr, leftExpr: AstExpr, rightExpr: AstExpr): Bool {
        if (TranslatorAST.IsCompoundAssignOp(assign.op)) {
            return false
        }
        let target = leftExpr.GetTarget() ?? return false
        let propDecl = (target as AstPropDecl) ?? return false
        if (!propDecl.isVar || propDecl.setters.isEmpty()) {
            return false
        }
        let setter = propDecl.setters[0]
        let callee = Specialization(leftExpr as AstNameReferenceExpr, setter, None) ?? GetSymbolTable(setter)
        let args = ArrayList<IrVal>()
        var thisTy: Option<Type> = None
        if (let Some(memberAccess) <- (leftExpr as AstMemberAccess)) {
            let baseExpr = TranslatorAST.RequireExpr(memberAccess.baseExpr, "property setter base")
            let baseInfo = TranslateExprAsLeftValue(baseExpr)
            let baseTy = TranslateType(baseExpr)
            let thisObj = TranslatePropertySetterThisObject(setter, callee, baseInfo, baseTy)
            thisTy = thisObj.ty
            args.add(thisObj)
        }
        var rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
            throw IllegalStateException("faithful AST2CHIR property setter rhs produced no value")
        let expectedParamTys = FuncDeclParamTypes(setter)
        if (!expectedParamTys.isEmpty() && !expectedParamTys[0].IsGeneric()) {
            rhsValue = CoerceValueForExpectedType(rhsValue, expectedParamTys[0])
        }
        args.add(rhsValue)
        let _ = CreateApplyMaybeWithException(builder.context.GetUnitTy(), callee,
            Call(args: args, thisType: thisTy))
        return true
    }

    private func TranslatePropertySetterThisObject(funcDecl: AstFuncDecl, callee: IrVal,
        baseInfo: ArenaLeftValueInfo, baseTy: Type): IrVal {
        return TranslateSubscriptSetterThisObject(funcDecl, callee, baseInfo, baseTy)
    }

    private func TranslateSubscriptSetterAssign(assign: AstAssignExpr, subscriptExpr: AstSubscriptExpr,
        rightExpr: AstExpr): Bool {
        if (TranslatorAST.IsCompoundAssignOp(assign.op)) {
            return false
        }
        if (let Some(setter) <- TranslatorAST.FindSubscriptSetter(subscriptExpr, rightExpr)) {
            let baseExpr = TranslatorAST.RequireExpr(subscriptExpr.baseExpr, "subscript setter base")
            let baseInfo = TranslateExprAsLeftValue(baseExpr)
            let baseTy = TranslateType(baseExpr)
            let callee = GetSymbolTable(setter)
            let thisObj = TranslateSubscriptSetterThisObject(setter, callee, baseInfo, baseTy)
            let thisTy = thisObj.ty
            let indexExprs = TranslatorAST.GetSubscriptIndexExprs(subscriptExpr)
            let args = ArrayList<IrVal>()
            args.add(thisObj)
            let expectedParamTys = FuncDeclParamTypes(setter)
            var idx: Int64 = 0
            for (indexExpr in indexExprs) {
                var indexValue = Translator.TranslateASTNode(indexExpr, this) ??
                    throw IllegalStateException("faithful AST2CHIR subscript setter index produced no value")
                if (idx < expectedParamTys.size && !expectedParamTys[idx].IsGeneric()) {
                    indexValue = CoerceValueForExpectedType(indexValue, expectedParamTys[idx])
                }
                args.add(indexValue)
                idx++
            }
            var rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR subscript setter rhs produced no value")
            if (idx < expectedParamTys.size && !expectedParamTys[idx].IsGeneric()) {
                rhsValue = CoerceValueForExpectedType(rhsValue, expectedParamTys[idx])
            }
            args.add(rhsValue)
            let _ = CreateApplyMaybeWithException(builder.context.GetUnitTy(), callee,
                Call(args: args, thisType: thisTy))
            return true
        }
        return false
    }

    private func TranslateSubscriptSetterThisObject(funcDecl: AstFuncDecl, callee: IrVal,
        baseInfo: ArenaLeftValueInfo, baseTy: Type): IrVal {
        let address = AddressOfLeftValue(baseInfo, baseTy)
        if (let Some(expectedTy) <- ExpectedThisParamType(funcDecl, callee, address.ty)) {
            if (expectedTy.IsClassRef()) {
                let loaded = LoadLeftValue(baseInfo, baseTy) ??
                    throw IllegalStateException("faithful AST2CHIR setter class receiver produced no value")
                return CoerceValueForExpectedType(loaded, expectedTy)
            }
            return CoerceValueForExpectedType(address, expectedTy)
        }
        if (let Some(funcTy) <- (callee.ty as FuncType)) {
            if (funcTy.GetNumOfParams() > 0 && !funcTy.GetParamType(0).IsRef()) {
                return LoadLeftValue(baseInfo, baseTy) ??
                    throw IllegalStateException("faithful AST2CHIR subscript setter base produced no value")
            }
        }
        return address
    }

    private func ExpectedThisParamType(funcDecl: AstFuncDecl, callee: IrVal, receiverTy: Type): Option<Type> {
        let calleeTy = callee.ty
        let funcTy = (calleeTy as FuncType) ?? return None
        if (funcTy.GetNumOfParams() == 0) {
            return None
        }
        let genericParams = TranslateFuncGenericParams(funcDecl)
        let replacements = ArrayList<Type>()
        AddMemberOwnerGenericReplacements(funcDecl, Some(receiverTy), genericParams, replacements)
        return Some(SubstituteGenericType(funcTy.GetParamType(0), genericParams, replacements))
    }

    private func FuncDeclParamTypes(funcDecl: AstFuncDecl): ArrayList<Type> {
        let out = ArrayList<Type>()
        if (let Some(funcTy) <- TranslatorAST.FuncDeclAstFuncTy(funcDecl)) {
            for (paramTy in funcTy.paramTys) {
                out.add(TranslateType(paramTy))
            }
        }
        return out
    }

    private func TranslateVArrayAssign(assign: AstAssignExpr, subscriptExpr: AstSubscriptExpr, rightExpr: AstExpr): Unit {
        let loc = TranslateLocation(assign)
        if (subscriptExpr.indexExprs.size != 1) {
            throw IllegalArgumentException("faithful AST2CHIR VArray assignment expects exactly one index")
        }
        let elementTy = TranslateType(subscriptExpr)
        let baseExpr = TranslatorAST.RequireExpr(subscriptExpr.baseExpr, "VArray assign base")
        let baseTy = TranslateType(baseExpr)
        if (!TranslatorAST.IsCompoundAssignOp(assign.op)) {
            let rhs = GetDerefedValue(TranslateExprArg(rightExpr))
            let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
            let lhsBase = AddressOfLeftValue(baseLeftValueInfo, baseTy)
            let index = TranslateExprArg(subscriptExpr.indexExprs[0])
            CreateAndAppendVArraySet(lhsBase, rhs, index, elementTy, loc)
            return
        }

        let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
        let lhsBase = AddressOfLeftValue(baseLeftValueInfo, baseTy)
        let loadedBase = Load(RequireRefBaseType(lhsBase), lhsBase, CurrentBlock())
        let indexValue = Translator.TranslateASTNode(subscriptExpr.indexExprs[0], this) ??
            throw IllegalStateException("faithful AST2CHIR VArray assignment index produced no value")
        let index = GetDerefedValue(indexValue)
        let args = ArrayList<IrVal>()
        args.add(loadedBase)
        args.add(index)
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_GET, args: args)
        let lhsValue = CreateIntrinsicMaybeWithException(elementTy, callContext, loc: loc)
        var compoundValue: IrVal
        if (assign.op == AstTokenKind.AND_ASSIGN) {
            compoundValue = TransShortCircuitAnd(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR VArray &&= produced no value")
        } else if (assign.op == AstTokenKind.OR_ASSIGN) {
            compoundValue = TransShortCircuitOr(lhsValue, rightExpr, loc, false) ??
                throw IllegalStateException("faithful AST2CHIR VArray ||= produced no value")
        } else {
            let rhsValue = Translator.TranslateASTNode(rightExpr, this) ??
                throw IllegalStateException("faithful AST2CHIR VArray compound rhs produced no value")
            let resultTy = lhsValue.ty
            let mayHaveException = TranslatorAST.OperatorMayThrow(assign.op, EffectiveOverflow(assign), resultTy)
            if (let Some(errorBlock) <- CurrentTryCatchBlock() && mayHaveException) {
                let successBlock = CreateBlock()
                let opResult = emit.CreateTryBinaryExpression(resultTy, TranslatorAST.ToCHIRCompoundAssignOp(assign.op),
                    lhsValue, rhsValue, successBlock, errorBlock, CurrentBlock())

                emit.body.SetExprPayload(emit.DefExpr(opResult), [UInt64(OverflowStrategyIndex(EffectiveOverflow(assign)))])
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
                currentBlock = successBlock
            } else {
                let opResult = emit.CreateBinaryExpression(TranslatorAST.ToCHIRCompoundAssignOp(assign.op), resultTy, lhsValue,
                    rhsValue, CurrentBlock(), overflowStrategy: EffectiveOverflow(assign))
                SetExpressionLocation(opResult, loc)
                compoundValue = opResult
            }
        }
        CreateAndAppendVArraySet(lhsBase, compoundValue, index, elementTy, loc)
    }

    // C++: TranslateAssignExpr.cpp:102-113 Translator::CreateAndAppendVArraySet.
    private func CreateAndAppendVArraySet(lhs: IrVal, rhs: IrVal, index: IrVal, elementTy: Type,
        loc: DebugLocation): Unit {
        let args = ArrayList<IrVal>()
        args.add(lhs)
        args.add(CastValueIfNeeded(rhs, elementTy))
        args.add(index)
        let callContext = BodyIntrinsicArgs(kind: IntrinsicKind.VARRAY_SET, args: args)
        let _ = CreateIntrinsicMaybeWithException(builder.context.GetUnitTy(), callContext, loc: loc)
    }

    private func TranslateExprAsLeftValue(expr: AstExpr): ArenaLeftValueInfo {
        var base = expr
        let backBlock = currentBlock
        let nodePtr = DesugaredNode(expr)
        if (let Some(mapExpr) <- TranslatorAST.GetMapExpr(nodePtr)) {
            base = mapExpr
        }
        if (let Some(res) <- TryGetExprValue(base)) {
            return ArenaLeftValueInfo(res, ArrayList<String>())
        }

        if (nodePtr != expr) {
            var res = ArenaLeftValueInfo(None, ArrayList<String>())
            if (let Some(desugaredExpr) <- (nodePtr as AstExpr)) {
                res = TranslateExprAsLeftValue(desugaredExpr)
            } else {
                let value = Translator.TranslateASTNode(nodePtr, this) ??
                    throw IllegalStateException("faithful AST2CHIR left value produced no value")
                res = ArenaLeftValueInfo(value, ArrayList<String>())
            }
            if (let Some(subBlock) <- (nodePtr as AstBlock)) {
                if (nodePtr != expr || nodePtr.TestAttr(AstAttribute.UNSAFE)) {
                    emit.CreateGoTo(GetBlockByAST(subBlock), backBlock.getOrThrow())
                }
            }
            return res
        }

        if (let Some(refExpr) <- (nodePtr as AstRefExpr)) {
            return TranslateRefExprAsLeftValue(refExpr)
        }
        if (let Some(member) <- (nodePtr as AstMemberAccess)) {
            return TranslateMemberAccessAsLeftValue(member)
        }
        if (let Some(parenExpr) <- (nodePtr as AstParenExpr)) {
            return TranslateExprAsLeftValue(TranslatorAST.RequireExpr(parenExpr.expr, "parenthesized left value"))
        }
        if (let Some(callExpr) <- (nodePtr as AstCallExpr)) {
            return TranslateCallExprAsLeftValue(callExpr)
        }
        let value = Translator.TranslateASTNode(expr, this)
        return ArenaLeftValueInfo(value, ArrayList<String>())
    }

    private func TranslateCallExprAsLeftValue(expr: AstCallExpr): ArenaLeftValueInfo {
        if (let Some(calleeDecl) <- expr.resolvedFunction) {
            if (TranslatorAST.IsStructOrClassCtorCall(expr, calleeDecl)) {
                return TranslateStructOrClassCtorCallAsLeftValue(expr, calleeDecl)
            }
        }
        let value = Translator.TranslateASTNode(expr, this) ??
            throw IllegalStateException("faithful AST2CHIR call left value produced no value")
        return ArenaLeftValueInfo(value, ArrayList<String>())
    }

    private func TranslateStructOrClassCtorCallAsLeftValue(expr: AstCallExpr,
        calleeDecl: AstFuncDecl): ArenaLeftValueInfo {
        let thisTy = TranslateType(expr).StripAllRefs()
        let thisRefTy = builder.context.GetRefTy(thisTy)
        let userArgs = ArrayList<IrVal>()
        let expectedParamTys = FuncParamTypes(expr, calleeDecl, thisType: Some(thisRefTy))
        AppendTranslatedCallArgs(expr, calleeDecl, userArgs, expectedParamTys, ArrayList<IrVal>())
        let thisObj = if (TranslatorAST.IsSuperOrThisCall(expr)) {
            CastValueIfNeeded(GetCurrentConstructorThisObject(), thisRefTy)
        } else {
            let loc = TranslateLocation(expr)
            let allocated = CreateAllocateMaybeWithException(thisRefTy, thisTy, loc: loc)
            SetWarning(allocated, loc)
            allocated
        }
        let args = ArrayList<IrVal>()
        args.add(thisObj)
        for (arg in userArgs) {
            args.add(arg)
        }
        let callee = Specialization(expr, calleeDecl) ?? GetSymbolTable(calleeDecl)
        let returnsReceiver = ConstructorReturnsReceiver(calleeDecl)
        let resultType = if (returnsReceiver) { thisRefTy } else { builder.context.GetUnitTy() }
        let result = CreateAndAppendApplyCallFromCallExpr(resultType, callee,
            Call(args: args, thisType: thisRefTy), expr)
        let updatedReceiver = if (returnsReceiver) { result } else { thisObj }
        if (returnsReceiver && TranslatorAST.IsSuperOrThisCall(expr)) {
            StoreConstructorReceiver(updatedReceiver)
        }
        return ArenaLeftValueInfo(updatedReceiver, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.cpp:142-147.
    private func GetImplicitThisParam(): IrVal {
        return GetCurrentThisObject()
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:18-30.
    private func TranslateThisOrSuperRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        CJC_ASSERT(refExpr.isThis || refExpr.isSuper)
        var thisParam = GetImplicitThisParam()
        if (refExpr.isSuper) {
            let superType = TranslateType(refExpr)
            thisParam = TypeCastOrBoxIfNeeded(thisParam, superType, TranslateLocation(refExpr))
        }
        return ArenaLeftValueInfo(thisParam, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:132-147. A value-typed receiver
    // held by reference (struct init, mut function, setter) is read with a located Load.
    private func TranslateThisOrSuperRef(refExpr: AstRefExpr): IrVal {
        CJC_ASSERT(refExpr.isThis || refExpr.isSuper)
        let loc = TranslateLocation(refExpr)
        let thisLeftValueInfo = TranslateThisOrSuperRefAsLeftValue(refExpr)
        CJC_ASSERT(thisLeftValueInfo.path.isEmpty())
        let thisLeftValueBase = thisLeftValueInfo.base.getOrThrow()
        let thisLeftValueBaseTy = thisLeftValueBase.ty
        if (thisLeftValueBaseTy.IsValueOrGenericTypeWithRefDims(1)) {
            let baseTy = (thisLeftValueBaseTy as RefType).getOrThrow().GetBaseType()
            let loadThis = Load(baseTy, thisLeftValueBase, CurrentBlock())
            SetExpressionLocation(loadThis, loc)
            return loadThis
        }
        return thisLeftValueBase
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:32-42.
    private func TranslateStructMemberVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.STRUCT_DECL)
        let name = (target as AstVarDecl).getOrThrow().identifier.Val()
        CJC_ASSERT(!name.isEmpty())
        let path = ArrayList<String>()
        path.add(name)
        return ArenaLeftValueInfo(GetImplicitThisParam(), path)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:44-55.
    private func TranslateClassMemberVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.CLASS_DECL)
        let implicitThis = GetImplicitThisParam()
        CJC_ASSERT(implicitThis.ty.IsReferenceTypeWithRefDims(1))
        let name = (target as AstVarDecl).getOrThrow().identifier.Val()
        CJC_ASSERT(!name.isEmpty())
        let path = ArrayList<String>()
        path.add(name)
        return ArenaLeftValueInfo(implicitThis, path)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:57-87.
    private func TranslateEnumMemberVarRef(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        CJC_ASSERT(target.outerDecl.getOrThrow().astKind == ASTKind.ENUM_DECL)
        CJC_ASSERT(target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR))
        let loc = TranslateLocation(refExpr)
        let enumType = (TranslateType(refExpr) as EnumType).getOrThrow()
        let enumId = TranslatorAST.GetEnumCtorId(target)
        let enumAstType = (RequireAstTy(refExpr) as AstEnumTy).getOrThrow()
        let selectorType = GetSelectorType(enumAstType)
        let enumDecl = enumAstType.decl.getOrThrow()
        if (enumDecl.hasArguments) {
            let args = ArrayList<IrVal>()
            if (selectorType.IsBoolean()) {
                let createdConstant9356 = emit.CreateConstant(selectorType, BoolLiteral(enumId != 0), CurrentBlock())
                args.add(createdConstant9356)
            } else {
                let createdConstant9358 = emit.CreateConstant(selectorType, IntLiteral(enumId), CurrentBlock())
                args.add(createdConstant9358)
            }
            let tupleExpr = emit.CreateTuple(enumType, args.toArray(), CurrentBlock())
            SetExpressionLocation(tupleExpr, loc)
            return ArenaLeftValueInfo(tupleExpr, ArrayList<String>())
        }
        let intExpr = emit.CreateConstant(selectorType, IntLiteral(enumId), CurrentBlock())
        SetExpressionLocation(intExpr, loc)
        let castedIntExpr = TypeCastOrBoxIfNeeded(intExpr, enumType, loc)
        return ArenaLeftValueInfo(castedIntExpr, ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:89-114.
    private func TranslateVarRefAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        let target = refExpr.ref.target.getOrThrow()
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.FUNC_PARAM)
        if (target.outerDecl.isSome() && !target.TestAttr(AstAttribute.STATIC)) {
            let outerKind = target.outerDecl.getOrThrow().astKind
            if (outerKind == ASTKind.STRUCT_DECL) {
                return TranslateStructMemberVarRefAsLeftValue(refExpr)
            }
            if (outerKind == ASTKind.CLASS_DECL) {
                return TranslateClassMemberVarRefAsLeftValue(refExpr)
            }
            if (outerKind == ASTKind.ENUM_DECL) {
                return TranslateEnumMemberVarRef(refExpr)
            }
        }
        return ArenaLeftValueInfo(GetSymbolTable(target), ArrayList<String>())
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateRefExpr.cpp:116-130.
    private func TranslateRefExprAsLeftValue(refExpr: AstRefExpr): ArenaLeftValueInfo {
        if (refExpr.isThis || refExpr.isSuper) {
            return TranslateThisOrSuperRefAsLeftValue(refExpr)
        }
        let target = refExpr.ref.target.getOrThrow()
        if (target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.FUNC_PARAM) {
            return TranslateVarRefAsLeftValue(refExpr)
        }
        CJC_ABORT()
        return ArenaLeftValueInfo(None, ArrayList<String>())
    }

    private func TranslateMemberAccessAsLeftValue(member: AstMemberAccess): ArenaLeftValueInfo {
        let target = ResolveMemberAccessTarget(member, "faithful AST2CHIR MemberAccess left value")
        CJC_ASSERT(target.astKind == ASTKind.VAR_DECL)
        let loc = TranslateLocation(member)
        if (target.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
            let value = TranslateASTNode(member, this) ??
                throw IllegalStateException("faithful AST2CHIR enum member access produced no value")
            return ArenaLeftValueInfo(value, ArrayList<String>())
        }
        if (target.TestAttr(AstAttribute.STATIC) || TranslatorAST.IsPackageMemberAccess(member)) {
            return ArenaLeftValueInfo(GetSymbolTable(target), ArrayList<String>())
        }
        if (!target.TestAttr(AstAttribute.STATIC) && target.outerDecl.isSome()) {
            var base: Option<AstExpr> = Some(member)
            var targetBaseAstTy: Option<AstTy> = None
            var targetBaseMode = ModalInfo()
            let path = ArrayList<String>()
            var readOnly = false
            while (base.isSome()) {
                let baseExpr = base.getOrThrow()
                let desugarBaseExpr = (DesugaredNode(baseExpr) as AstExpr) ??
                    throw IllegalStateException("faithful AST2CHIR member access base is not an expression")
                if (let Some(ma) <- (desugarBaseExpr as AstMemberAccess)) {
                    let maTy = RequireAstTy(ma)
                    let isTargetClassOrClassUpper = maTy.IsClassLike() || maTy.IsGeneric()
                    let maTarget = ma.target ??
                        throw IllegalStateException("faithful AST2CHIR member access target is missing")
                    if ((!isTargetClassOrClassUpper || path.isEmpty()) && !maTarget.TestAttr(AstAttribute.STATIC) &&
                        maTarget.astKind != ASTKind.PROP_DECL && !TranslatorAST.IsPackageMemberAccess(ma)) {
                        path.add((maTarget as AstVarDecl).getOrThrow().identifier.Val(), at: 0)
                        readOnly = readOnly || !(maTarget as AstVarDecl).getOrThrow().isVar
                        targetBaseAstTy = Some(RequireAstTy((maTarget.outerDecl ??
                            throw IllegalStateException("faithful AST2CHIR member target has no outer declaration"))))
                        CJC_ASSERT(targetBaseAstTy.getOrThrow().IsStruct() || targetBaseAstTy.getOrThrow().IsClass())
                        targetBaseMode = ASTModal2CHIRModal(ma.baseExpr.getOrThrow().resolvedMode)
                        base = ma.baseExpr
                        continue
                    }
                } else if (let Some(refExpr) <- (desugarBaseExpr as AstRefExpr)) {
                    let refTy = RequireAstTy(refExpr)
                    if (!refExpr.isThis && !refExpr.isSuper && !refTy.IsClassLike() && !refTy.IsGeneric()) {
                        if (let Some(refTarget) <- refExpr.ref.target) {
                            if (let Some(refTargetOuterDecl) <- refTarget.outerDecl) {
                                if ((refTargetOuterDecl.astKind == ASTKind.STRUCT_DECL ||
                                    refTargetOuterDecl.astKind == ASTKind.CLASS_DECL) &&
                                    !refTarget.TestAttr(AstAttribute.STATIC)) {
                                    path.add((refTarget as AstVarDecl).getOrThrow().identifier.Val(), at: 0)
                                    readOnly = readOnly || !(refTarget as AstVarDecl).getOrThrow().isVar
                                    targetBaseAstTy = Some(RequireAstTy(refTargetOuterDecl))
                                    CJC_ASSERT(targetBaseAstTy.getOrThrow().IsStruct() || targetBaseAstTy.getOrThrow().IsClass())
                                    base = None
                                }
                            }
                        }
                    }
                } else {
                    break
                }
                break
            }

            var baseVal: IrVal
            if (let Some(baseExpr) <- base) {
                let baseLeftValueInfo = TranslateExprAsLeftValue(baseExpr)
                var baseLeftValue = baseLeftValueInfo.base.getOrThrow()
                var baseLeftValueTy = baseLeftValue.ty
                let baseLeftValuePath = baseLeftValueInfo.path
                if (baseLeftValueTy.IsReferenceTypeWithRefDims(CLASS_REF_DIM)) {
                    let baseRefTy = RequireRefBaseType(baseLeftValue)
                    baseLeftValueTy = baseRefTy
                    let loadBaseValue = Load(baseRefTy, baseLeftValue, CurrentBlock())
                    SetExpressionLocation(loadBaseValue, loc)
                    baseLeftValue = loadBaseValue
                }
                if (!baseLeftValuePath.isEmpty()) {
                    let baseCustomType = (baseLeftValueTy.StripAllRefs() as CustomType) ??
                        throw IllegalStateException("faithful AST2CHIR member base is not custom type: ${baseLeftValueTy.ToString()}")
                    let (pathMemberTy, isReadOnly) = GetInstMemberTypeByNameCheckingReadOnly(baseCustomType, baseLeftValuePath,
                        builder)
                    CJC_ASSERT(pathMemberTy.IsReferenceTypeWithRefDims(1) ||
                        pathMemberTy.IsValueOrGenericTypeWithRefDims(0))
                    if (baseLeftValueTy.IsReferenceTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(1)) {
                        let memberRefTy = builder.context.GetRefTy(pathMemberTy)
                        let memberRefExpr = emit.CreateGetElementByName(memberRefTy, baseLeftValue,
                            baseLeftValuePath.toArray(), CurrentBlock())

                        var getMemberRef = memberRefExpr
                        SetExpressionLocation(getMemberRef, loc)
                        if (((emit.body.ValueAttributes(baseLeftValue.id)[0] & ArenaAttr(Attribute.READONLY)) != 0) || readOnly || isReadOnly) {
                            AppendAttrs(getMemberRef.id, ArenaAttr(Attribute.READONLY), 0)
                        }
                        let loadMemberValue = Load(pathMemberTy, getMemberRef, CurrentBlock())
                        SetExpressionLocation(loadMemberValue, loc)
                        baseVal = loadMemberValue
                    } else if (baseLeftValueTy.IsValueOrGenericTypeWithRefDims(0)) {
                        let fieldValue = emit.CreateFieldByName(pathMemberTy, baseLeftValue,
                            baseLeftValuePath.toArray(), CurrentBlock())
                        SetExpressionLocation(fieldValue, loc)
                        baseVal = fieldValue
                    } else {
                        throw IllegalStateException("faithful AST2CHIR unsupported member base type: ${baseLeftValueTy.ToString()}")
                    }
                } else {
                    CJC_ASSERT(baseLeftValueTy.IsReferenceTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(1) ||
                        baseLeftValueTy.IsValueOrGenericTypeWithRefDims(0))
                    baseVal = baseLeftValue
                }
            } else {
                baseVal = GetCurrentThisObject()
            }

            let baseValTy = baseVal.ty
            var baseValRefDims = baseValTy.GetRefDims()
            let strippedBaseValueTy = baseValTy.StripAllRefs()
            let instMap = HashMap<Int64, (GenericType, Type)>()
            if (let Some(baseValCustomTy) <- (strippedBaseValueTy as CustomType)) {
                baseValCustomTy.GetInstMap(instMap, builder)
            } else if (let Some(baseValGenericTy) <- (strippedBaseValueTy as GenericType)) {
                baseValGenericTy.GetInstMap(instMap, builder)
            }
            var targetBaseTy = TranslateType(targetBaseAstTy.getOrThrow())
            // TranslateMemberAccess.cpp:506,528 @63bf237b: the target base keeps its mode regardless of the
            // local-mode option. An unqualified member uses the implicit receiver; an explicit projection
            // uses its base.
            let mode = if (base.isNone()) { strippedBaseValueTy.GetModalInfo() } else { targetBaseMode }
            targetBaseTy = builder.WithModal(targetBaseTy, mode)
            if (targetBaseTy.GetRefDims() > baseValRefDims) {
                baseValRefDims = targetBaseTy.GetRefDims()
            }
            targetBaseTy = ReplaceRawGenericArgType(targetBaseTy.StripAllRefs(), instMap, builder)
            var refIdx: Int64 = 0
            while (refIdx < baseValRefDims) {
                targetBaseTy = builder.context.GetRefTy(targetBaseTy)
                refIdx++
            }
            let castedBase = TypeCastOrBoxIfNeeded(baseVal, targetBaseTy, loc)
            return ArenaLeftValueInfo(castedBase, path)
        }
        throw IllegalStateException("faithful AST2CHIR member access no instance base")
    }

    private func TranslateInstanceFieldRefAsLeftValue(varDecl: AstVarDecl): ArenaLeftValueInfo {
        let path = ArrayList<String>()
        path.add(varDecl.identifier.Val())
        return ArenaLeftValueInfo(GetCurrentThisObject(), path)
    }

    private func AddressOfLeftValue(info: ArenaLeftValueInfo, expectedTy: Type): IrVal {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return base
        }
        let baseTy = base.ty
        if (baseTy.IsRef()) {
            let refTy = builder.context.GetRefTy(expectedTy)
            return emit.CreateGetElementByName(refTy, base, info.path.toArray(), CurrentBlock())
        }
        return emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
    }

    private func LoadLeftValue(info: ArenaLeftValueInfo, expectedTy: Type,
        loc!: Option<DebugLocation> = None): Option<IrVal> {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            return GetDerefedValue(base)
        }
        let baseTy = base.ty
        if (baseTy.IsReferenceTypeWithRefDims(1) || baseTy.IsValueOrGenericTypeWithRefDims(1)) {
            let refTy = builder.context.GetRefTy(expectedTy)
            let createdGetElementByName9667 = emit.CreateGetElementByName(refTy, base, info.path.toArray(), CurrentBlock())
            let memberRef = createdGetElementByName9667
            let createdLoad9668 = Load(expectedTy, memberRef, CurrentBlock())
            if (let Some(at) <- loc) {
                SetExpressionLocation(createdGetElementByName9667, at)
                SetExpressionLocation(createdLoad9668, at)
            }
            return createdLoad9668
        }
        if (baseTy.IsValueOrGenericTypeWithRefDims(0)) {
            let createdFieldByName9671 = emit.CreateFieldByName(expectedTy, base, info.path.toArray(), CurrentBlock())
            if (let Some(at) <- loc) {
                SetExpressionLocation(createdFieldByName9671, at)
            }
            return createdFieldByName9671
        }
        throw IllegalStateException("faithful AST2CHIR unsupported member left value base type: ${baseTy.ToString()}")
    }

    private func StoreToLeftValue(info: ArenaLeftValueInfo, value: IrVal): Unit {
        let base = info.base.getOrThrow()
        if (info.path.isEmpty()) {
            emit.CreateStore(CastValueIfNeeded(value, RequireRefBaseType(base)), base, CurrentBlock())
            return
        }
        emit.CreateStoreElementByName(value, base, info.path.toArray(), CurrentBlock())
    }

    private func TranslateStaticTargetOrPackageMemberAccess(expr: AstMemberAccess, target: AstDecl): Option<IrVal> {
        if (let Some(funcDecl) <- (target as AstFuncDecl)) {
            if (funcDecl.outerDecl.isSome()) {
                return Some(WrapMemberMethodByLambda(funcDecl, GetInstCalleeInfoFromMemberAccess(expr, funcDecl), None, ref: expr))
            }
        }
        let targetNode = GetSymbolTable(target)
        if (let Some(_) <- (target as AstVarDecl)) {
            let targetTy = TranslateType(target)
            let loc = TranslateLocation(expr)
            let load = Load(targetTy, targetNode, CurrentBlock())
            SetExpressionLocation(load, loc)
            return Some(TypeCastOrBoxIfNeeded(load, TranslateType(expr), loc))
        }
        if ((target as AstFuncDecl).isSome()) {
            return targetNode
        }
        CJC_ABORT()
        return None
    }

    private func RequireRefBaseType(value: IrVal): Type {
        let ty = value.ty
        if (let Some(refTy) <- (ty as RefType)) {
            return refTy.GetBaseType()
        }
        throw IllegalStateException("faithful AST2CHIR expected ref left value, got ${ty.ToString()}")
    }

    private func CastValueIfNeeded(value: IrVal, expectedTy: Type): IrVal {
        let valueTy = value.ty
        if (valueTy.IsEqual(expectedTy)) {
            return value
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    private func CoerceValueForExpectedType(value: IrVal, expectedTy: Type): IrVal {
        let valueTy = value.ty
        if (valueTy.IsEqual(expectedTy)) {
            return value
        }
        if (expectedTy.IsGenericRelated() && !valueTy.IsGenericRelated()) {
            return emit.CreateCastToGeneric(expectedTy, value, CurrentBlock())
        }
        if (let Some(refTy) <- (valueTy as RefType)) {
            if (refTy.GetBaseType().IsEqual(expectedTy)) {
                return Load(expectedTy, value, CurrentBlock())
            }
        }
        if (let Some(expectedRefTy) <- (expectedTy as RefType)) {
            if (valueTy.IsEqual(expectedRefTy.GetBaseType())) {
                let slot = emit.CreateAllocate(expectedTy, valueTy, CurrentBlock())
                emit.CreateStore(value, slot, CurrentBlock())
                return slot
            }
        }
        return emit.CreateClassStaticCast(expectedTy, value, CurrentBlock())
    }

    private func TypeCastOrBoxIfNeeded(value: IrVal, expectedTy: Type, loc: DebugLocation,
        needCheck!: Bool = true): IrVal {
        return emit.CastOrBox(value, expectedTy, CurrentBlock(), loc, needCheck: needCheck)
    }

    private func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal, loc: DebugLocation): Unit {
        CreateAndAppendWrappedStore(rhs, lhs, CurrentBlock(), loc)
    }

    private func CreateAndAppendWrappedStoreElementByName(
        loc: DebugLocation, rhs: IrVal, lhs: IrVal, path: ArrayList<String>
    ): Unit {
        let lhsCustomType = (lhs.ty.StripAllRefs() as CustomType).getOrThrow()
        let memberType = GetInstMemberTypeByName(lhsCustomType, path, builder)
        let castedRhs = TypeCastOrBoxIfNeeded(rhs, memberType, loc)
        let store = emit.CreateStoreElementByName(castedRhs, lhs, path.toArray(), CurrentBlock())
        SetExpressionLocation(store, loc)
    }

    private func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal): Unit {
        CreateAndAppendWrappedStore(rhs, lhs, CurrentBlock(), INVALID_LOCATION)
    }

    private func CreateAndAppendWrappedStore(rhs: IrVal, lhs: IrVal, parent: BlockId, loc: DebugLocation): Unit {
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

    private func GetOperatorLoc(expr: AstBinaryExpr): DebugLocation {
        let begin = if (expr.operatorPos.line == 0 && expr.operatorPos.column == 0) {
            expr.begin
        } else {
            expr.operatorPos
        }
        return TranslateLocation(begin, begin + AstTokenKindLiteral(expr.op).size)
    }

    private func GetOperatorLoc(expr: AstUnaryExpr): DebugLocation {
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

    private func SetSymbolTable(node: AstNode, value: IrVal): Unit {
        localValSymbolTable.Set(node, value)
    }

    private func GetBlockByAST(block: AstBlock): BlockId {
        return astNodeSymbolTable.Get(block)
    }

    private func CreateBlock(): BlockId {
        if (blockGroupStack.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR CreateBlock without block group")
        }
        return emit.CreateBlock(blockGroupStack[blockGroupStack.size - 1])
    }

    private func GetSymbolTable(decl: AstDecl): IrVal {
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

    private func GetDerefedValue(value: IrVal): IrVal {
        if (let Some(refTy) <- (value.ty as RefType)) {
            let valType = refTy.GetBaseType()
            if (valType.IsClassOrArray()) {
                return value
            }
            return Load(valType, value, CurrentBlock())
        }
        return value
    }

    private func GetDerefedValue(value: IrVal, loc: DebugLocation): IrVal {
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

    private func GenerateLoadIfNeccessary(value: IrVal, isInOut: Bool): IrVal {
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

    private func CurrentBlock(): BlockId {
        return currentBlock ?? throw IllegalStateException("faithful AST2CHIR has no current block")
    }

    private func TranslateLitConstant(expr: AstLitConstExpr): LiteralValue {
        let kind = RequireAstTy(expr).kind
        return match (kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                FloatLiteral(expr.constNumValue.asFloat.value)
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                FloatLiteral(value)
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE | AstTypeKind.TYPE_INT8 |
                AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 | AstTypeKind.TYPE_INT64 |
                AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT => TranslateIntegerLiteral(expr)
            case AstTypeKind.TYPE_RUNE => RuneLiteral(Rune(expr.codepoint[0]))
            case AstTypeKind.TYPE_BOOLEAN => BoolLiteral(expr.stringValue == "true")
            case AstTypeKind.TYPE_STRUCT => StringLiteral(expr.stringValue)
            case _ => CJC_ASSERT(false); FloatLiteral(0.0)
        }
    }

    private func TranslateIntegerLiteral(expr: AstLitConstExpr): IntLiteral {
        let astTy = RequireAstTy(expr)
        let kind = astTy.kind
        if (AstTypeKindInRange(kind, AstTypeKind.TYPE_UINT8, AstTypeKind.TYPE_UINT64) ||
            kind == AstTypeKind.TYPE_UINT_NATIVE) {
            return IntLiteral(TranslatorAST.UInt64LiteralBitsToInt64(expr.constNumValue.asInt.Uint64()))
        }
        return IntLiteral(expr.constNumValue.asInt.`Int64`())
    }

    private func ResolveCalleeFromBase(expr: AstCallExpr): AstFuncDecl {
        if (let Some(base) <- expr.baseFunc) {
            if (let Some(ref) <- (base as AstRefExpr)) {
                if (let Some(target) <- ref.ref.target) {
                    if (let Some(fn) <- (target as AstFuncDecl)) {
                        return fn
                    }
                }
            }
            if (let Some(member) <- (base as AstMemberAccess)) {
                let target = ResolveMemberAccessTarget(member, "faithful AST2CHIR CallExpr member callee")
                if (let Some(fn) <- (target as AstFuncDecl)) {
                    return fn
                }
            }
        }
        throw IllegalStateException("faithful AST2CHIR CallExpr has no resolvedFunction")
    }

    private func ResolveMemberAccessTarget(member: AstMemberAccess, context: String): AstDecl {
        if (let Some(target) <- member.target) {
            return target
        }
        if (member.targets.size == 1) {
            return member.targets[0].getOrThrow()
        }
        if (let Some(target) <- ResolveMemberAccessTargetFromBase(member)) {
            return target
        }
        if (let Some(target) <- ResolveMemberTargetFromCurrentThis(member.field.Val(), false)) {
            return target
        }
        throw IllegalStateException(
            "${context} has no single Sema target: ${member.field.Val()} (${member.targets.size} candidates)")
    }

    private func ResolveMemberAccessTargetFromBase(member: AstMemberAccess): Option<AstDecl> {
        if (let Some(baseExpr) <- member.baseExpr) {
            let baseNode = DesugaredNode(baseExpr)
            if (let Some(refExpr) <- (baseNode as AstRefExpr)) {
                if (refExpr.isThis || refExpr.isSuper) {
                    return ResolveMemberTargetFromCurrentThis(member.field.Val(), refExpr.isSuper)
                }
            }
            if (let Some(desugaredBase) <- (baseNode as AstExpr)) {
                if (let Some(baseTy) <- desugaredBase.GetTy()) {
                    return TranslatorAST.ResolveMemberTargetFromAstTy(baseTy, member.field.Val())
                }
            }
        }
        return None
    }

    private func ResolveMemberTargetFromCurrentThis(fieldName: String, isSuper: Bool): Option<AstDecl> {
        if (let Some(funcDecl) <- currentAstFuncDecl) {
            if (let Some(owner) <- funcDecl.outerDecl) {
                if (isSuper) {
                    if (let Some(classDecl) <- (owner as AstClassDecl)) {
                        if (let Some(superDecl) <- classDecl.GetSuperClassDecl()) {
                            return TranslatorAST.FindClassMemberDecl(superDecl, fieldName)
                        }
                    }
                    return None
                }
                return TranslatorAST.FindMemberTargetInDecl(owner, fieldName)
            }
        }
        return None
    }

    private func RequireResult(expr: IrVal): IrVal {
        return expr
    }

    private func RequireAstTy(node: AstNode): AstTy {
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

    private func RequireBlockExpr(value: Option<AstExpr>, name: String): AstBlock {
        let expr = value ?? throw IllegalStateException("faithful AST2CHIR missing ${name}")
        return (expr as AstBlock) ?? throw IllegalStateException("faithful AST2CHIR ${name} is not a Block")
    }

}
