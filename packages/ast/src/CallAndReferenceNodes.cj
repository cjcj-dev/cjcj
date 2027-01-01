package cjcj::ast

import std.collection.*
import std.sync.AtomicOptionReference

public class FuncArg <: Node {
    private static let bodyCheckedMode = BodyField<FuncArg, Option<ASTMode>>(
        { node, value => node.storedCheckedMode = value })
    private var storedCheckedMode: Option<ASTMode> = None
    public mut prop checkedMode: Option<ASTMode> {
        get() { return bodyCheckedMode.Read(this, storedCheckedMode) }
        set(value) {
            // With local mode disabled, cache hits and argument checks both write None.
            if (!bodyCheckedMode.Write(this, this, value, matchesStored: value == storedCheckedMode)) {
                storedCheckedMode = value
            }
        }
    }
    public var name: SrcIdentifier = SrcIdentifier()
    public var colonPos: Position = INVALID_POSITION
    private static let bodyExpr = BodyField<FuncArg, Option<Expr>>(
        { node, value => node.storedExpr = value })
    private var storedExpr: Option<Expr> = None
    public mut prop expr: Option<Expr> {
        get() { return bodyExpr.Read(this, storedExpr) }
        set(value) { if (!bodyExpr.Write(this, this, value)) { storedExpr = value } }
    }
    public var commaPos: Position = INVALID_POSITION
    public var withInout: Bool = false
    public var inoutPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.FUNC_ARG)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func Clear(): Unit {
        super.Clear()
        if (let Some(value) <- expr) {
            value.Clear()
        }
        checkedMode = None
        DisableAttr(Attribute.HAS_INITIAL)
    }

    public override func ToString(): String {
        if (!name.Empty()) {
            if (let Some(value) <- expr) {
                let inoutText = if (withInout) { "inout " } else { "" }
                return name.Val() + ": " + inoutText + value.ToString()
            }
            return name.Val() + ":"
        }
        if (let Some(value) <- expr) {
            let inoutText = if (withInout) { "inout " } else { "" }
            return inoutText + value.ToString()
        }
        return ""
    }
}

public enum CallKind {
    | CALL_INVALID
    | CALL_DECLARED_FUNCTION
    | CALL_OBJECT_CREATION
    | CALL_FUNCTION_PTR
    | CALL_STRUCT_CREATION
    | CALL_SUPER_FUNCTION
    | CALL_VARIADIC_FUNCTION
    | CALL_ANNOTATION
    | CALL_BUILTIN_FUNCTION
    | CALL_INTRINSIC_FUNCTION
}

private func CallKindIndex(kind: CallKind): Int64 {
    return match (kind) {
        case CallKind.CALL_INVALID => 0
        case CallKind.CALL_DECLARED_FUNCTION => 1
        case CallKind.CALL_OBJECT_CREATION => 2
        case CallKind.CALL_FUNCTION_PTR => 3
        case CallKind.CALL_STRUCT_CREATION => 4
        case CallKind.CALL_SUPER_FUNCTION => 5
        case CallKind.CALL_VARIADIC_FUNCTION => 6
        case CallKind.CALL_ANNOTATION => 7
        case CallKind.CALL_BUILTIN_FUNCTION => 8
        case CallKind.CALL_INTRINSIC_FUNCTION => 9
    }
}

extend CallKind <: Equatable<CallKind> {
    public operator func ==(right: CallKind): Bool {
        return CallKindIndex(this) == CallKindIndex(right)
    }

    public operator func !=(right: CallKind): Bool {
        return !(this == right)
    }
}

public class CallExpr <: Expr {
    private static let bodyBaseFunc = BodyField<CallExpr, Option<Expr>>(
        { node, value => node.storedBaseFunc = value })
    private var storedBaseFunc: Option<Expr> = None
    public mut prop baseFunc: Option<Expr> {
        get() { return bodyBaseFunc.Read(this, storedBaseFunc) }
        set(value) { if (!bodyBaseFunc.Write(this, this, value)) { storedBaseFunc = value } }
    }
    public var leftParenPos: Position = INVALID_POSITION
    public let args: ArrayList<FuncArg> = ArrayList<FuncArg>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public var modal: Option<ASTModalInfo> = None
    private var storedResolvedFunction: Option<FuncDecl> = None
    public mut prop resolvedFunction: Option<FuncDecl> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetCallInfo(this))) { return info.resolvedFunction }
                return storedResolvedFunction
            }
            return storedResolvedFunction
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.CheckWrite(this)
                table.SetCallInfo(this, CallResolution(value, callKind))
            } else { storedResolvedFunction = value }
        }
    }
    private var storedCallKind: CallKind = CallKind.CALL_INVALID
    public mut prop callKind: CallKind {
        get() {
            if (let Some(table) <- semaStorage) {
                if (table.CanRead(this) && (let Some(info) <- table.GetCallInfo(this))) { return info.callKind }
                return storedCallKind
            }
            return storedCallKind
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.CheckWrite(this)
                table.SetCallInfo(this, CallResolution(resolvedFunction, value))
            } else { storedCallKind = value }
        }
    }
    func SetStoredCallInfo(info: CallResolution): Unit {
        storedResolvedFunction = info.resolvedFunction
        storedCallKind = info.callKind
    }

    private static let bodyDesugarArgs = BodyField<CallExpr, Option<ArrayList<Option<FuncArg>>>>(
        { node, value => node.storedDesugarArgs = value })
    private var storedDesugarArgs: Option<ArrayList<Option<FuncArg>>> = None
    public mut prop desugarArgs: Option<ArrayList<Option<FuncArg>>> {
        get() { return bodyDesugarArgs.Read(this, storedDesugarArgs) }
        set(value) { if (!bodyDesugarArgs.Write(this, this, value)) { storedDesugarArgs = value } }
    }
    private static let bodyDefaultArgs = BodyField<CallExpr, Option<ArrayList<FuncArg>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedDefaultArgs.store(ApplyBodyList(node.storedDefaultArgs.load(), value, cleared))
            }
        })
    private let storedDefaultArgs = AtomicOptionReference<ArrayList<FuncArg>>(None)
    public prop defaultArgs: ArrayList<FuncArg> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyDefaultArgs.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedDefaultArgs.load()) } },
                    EnsureBodyList<FuncArg>))) { return value.getOrThrow() }
            if (let Some(value) <- storedDefaultArgs.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedDefaultArgs.load()) {
                    value
                } else {
                    let value = ArrayList<FuncArg>(0)
                    storedDefaultArgs.store(Some(value))
                    value
                }
            }
        }
    }

    public func HasDefaultArgs(): Bool { GetDefaultArgsOrNone().isSome() }

    public func HasNonEmptyDefaultArgs(): Bool {
        if (let Some(value) <- GetDefaultArgsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetDefaultArgsOrNone(): Option<ArrayList<FuncArg>> {
        return bodyDefaultArgs.Read(this, storedDefaultArgs.load())
    }

    public func ClearDefaultArgs(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyDefaultArgs.Clear(results, this, this, None, ClearBodyList<FuncArg>)) { return }
        synchronized(LazyFieldLock()) {
            let old = storedDefaultArgs.load()
            storedDefaultArgs.store(None)
            ClearBodyList(old)
        }
    }

    private var storedNeedCheckToTokens: Bool = false
    public mut prop needCheckToTokens: Bool {
        get() { return storedNeedCheckToTokens }
        set(value) { RequirePrivateBodySyntax(this); storedNeedCheckToTokens = value }
    }
    private var storedSugarKind: SugarKind = SugarKind.NO_SUGAR
    public mut prop sugarKind: SugarKind {
        get() { return storedSugarKind }
        set(value) { RequirePrivateBodySyntax(this); storedSugarKind = value }
    }

    public init() {
        super(ASTKind.CALL_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseFunc) { out.add(base) }
        for (arg in args) { out.add(arg) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToCallExpr(this)
        super.Clear()
        if (let Some(base) <- baseFunc) {
            base.Clear()
        }
        callKind = CallKind.CALL_INVALID
        resolvedFunction = None
    }

    public override func ToString(): String {
        let parts = ArrayList<String>(0)
        for (arg in args) {
            parts.add(arg.ToString())
        }
        let base = if (let Some(value) <- baseFunc) { value.ToString() } else { "" }
        return base + "(" + JoinStrings(parts, ", ") + ")"
    }
}

public open class NameReferenceExpr <: Expr {
    public var leftAnglePos: Position = INVALID_POSITION
    private static let bodyTypeArguments = BodyField<NameReferenceExpr, Option<ArrayList<Type>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTypeArguments.store(ApplyBodyList(node.storedTypeArguments.load(), value, cleared))
            }
        })
    private let storedTypeArguments = AtomicOptionReference<ArrayList<Type>>(None)
    public prop typeArguments: ArrayList<Type> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyTypeArguments.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedTypeArguments.load()) } },
                    EnsureBodyList<Type>))) { return value.getOrThrow() }
            if (let Some(value) <- storedTypeArguments.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedTypeArguments.load()) {
                    value
                } else {
                    let value = ArrayList<Type>(0)
                    storedTypeArguments.store(Some(value))
                    value
                }
            }
        }
    }

    public func HasTypeArguments(): Bool { GetTypeArgumentsOrNone().isSome() }

    public func HasNonEmptyTypeArguments(): Bool {
        if (let Some(value) <- GetTypeArgumentsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetTypeArgumentsOrNone(): Option<ArrayList<Type>> {
        return bodyTypeArguments.Read(this, storedTypeArguments.load())
    }

    public func ClearTypeArguments(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyTypeArguments.Clear(results, this, this, None, ClearBodyList<Type>)) { return }
        synchronized(LazyFieldLock()) {
            let old = storedTypeArguments.load()
            storedTypeArguments.store(None)
            ClearBodyList(old)
        }
    }

    public var rightAnglePos: Position = INVALID_POSITION
    private let storedInstantiationTypes = AtomicOptionReference<ArrayList<Ty>>(None)
    private func EditNameRef(table: PackageSemaTable): NameRefResolution {
        table.CheckWrite(this)
        if (let Some(info) <- table.GetNameRefInfo(this)) { return info }
        let types = SemaLazyValue(storedInstantiationTypes.load(), LazyFieldLock())
        return NameRefResolution(types, (storedCallOrPattern, storedMatchedParentTy, storedAliasTarget))
    }

    public prop instantiationTypes: ArrayList<Ty> {
        get() {
            if (let Some(table) <- semaStorage) {
                if (!(table.IsBodyPhaseActive() || IsBodySemaWorker())) {
                    if (let Some(info) <- table.GetNameRefInfo(this)) { return info.EnsureInstantiationTypes() }
                } else {
                    let info = EditNameRef(table)
                    let types = if (let Some(existing) <- info.GetStoredInstantiationTypes()) {
                        if (info.typesEdited) { return existing }
                        table.RememberTypeList(this, existing)
                        ArrayList<Ty>(existing.toArray())
                    } else {
                        ArrayList<Ty>(0)
                    }
                    table.SetNameRefInfo(this, info.WithTypes(Some(types)))
                    return types
                }
            }
            if (let Some(value) <- storedInstantiationTypes.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedInstantiationTypes.load()) {
                    value
                } else {
                    let value = ArrayList<Ty>(0)
                    storedInstantiationTypes.store(Some(value))
                    value
                }
            }
        }
    }

    public func HasInstantiationTypes(): Bool { GetInstantiationTypesOrNone().isSome() }

    public func HasNonEmptyInstantiationTypes(): Bool {
        if (let Some(value) <- GetInstantiationTypesOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetInstantiationTypesOrNone(): Option<ArrayList<Ty>> {
        if (let Some(table) <- semaStorage) {
            if (table.CanRead(this) && (let Some(info) <- table.GetNameRefInfo(this))) {
                return info.GetStoredInstantiationTypes()
            }
            return storedInstantiationTypes.load()
        }
        return storedInstantiationTypes.load()
    }

    public func ClearInstantiationTypes(): Unit {
        if (let Some(table) <- semaStorage) {
            let info = EditNameRef(table)
            if (info.typesEdited || !table.IsBodyPhaseActive()) {
                ClearBodyList(info.GetStoredInstantiationTypes())
            } else if (let Some(original) <- info.GetStoredInstantiationTypes()) {
                table.RememberTypeList(this, original)
            }
            table.SetNameRefInfo(this, info.WithTypes(None, cleared: true))
            return
        }
        synchronized(LazyFieldLock()) {
            let old = storedInstantiationTypes.load()
            storedInstantiationTypes.store(None)
            ClearBodyList(old)
        }
    }

    func SetStoredNameRefInfo(types: Option<ArrayList<Ty>>, callOrPattern: Option<Node>,
        matchedParentTy: Option<Ty>, aliasTarget: Option<TypeAliasDecl>): Unit {
        synchronized(LazyFieldLock()) { storedInstantiationTypes.store(types) }
        storedCallOrPattern = callOrPattern
        storedMatchedParentTy = matchedParentTy
        storedAliasTarget = aliasTarget
    }

    func SetStoredIsAlone(value: Bool): Unit { storedIsAlone = value }
    func SetStoredCompilerAddedTyArgs(value: Bool): Unit { storedCompilerAddedTyArgs = value }

    public prop instTys: ArrayList<Ty> {
        get() { return instantiationTypes }
    }
    private var storedCallOrPattern: Option<Node> = None
    public mut prop callOrPattern: Option<Node> {
        get() {
            if ((let Some(table) <- ReadSemaTable()) && (let Some(info) <- table.GetNameRefInfo(this))) {
                return info.callOrPattern
            }
            return storedCallOrPattern
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((value, info.matchedParentTy, info.aliasTarget)))
            } else {
                RequirePrivateBodySyntax(this)
                storedCallOrPattern = value
            }
        }
    }
    private var storedMatchedParentTy: Option<Ty> = None
    public mut prop matchedParentTy: Option<Ty> {
        get() {
            if ((let Some(table) <- ReadSemaTable()) && (let Some(info) <- table.GetNameRefInfo(this))) {
                return info.matchedParentTy
            }
            return storedMatchedParentTy
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((info.callOrPattern, value, info.aliasTarget)))
            } else {
                RequirePrivateBodySyntax(this)
                storedMatchedParentTy = value
            }
        }
    }
    private var storedAliasTarget: Option<TypeAliasDecl> = None
    public mut prop aliasTarget: Option<TypeAliasDecl> {
        get() {
            if ((let Some(table) <- ReadSemaTable()) && (let Some(info) <- table.GetNameRefInfo(this))) {
                return info.aliasTarget
            }
            return storedAliasTarget
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                let info = EditNameRef(table)
                table.SetNameRefInfo(this, info.WithFacts((info.callOrPattern, info.matchedParentTy, value)))
            } else {
                RequirePrivateBodySyntax(this)
                storedAliasTarget = value
            }
        }
    }
    private var storedIsAlone: Bool = true
    public mut prop isAlone: Bool {
        get() { return ReadSemaFlag(SemaFlag.isAlone, storedIsAlone) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isAlone, value)) { storedIsAlone = value } }
    }
    private var storedCompilerAddedTyArgs: Bool = false
    public mut prop compilerAddedTyArgs: Bool {
        get() { return ReadSemaFlag(SemaFlag.compilerAddedTyArgs, storedCompilerAddedTyArgs) }
        set(value) { if (!WriteSemaFlag(SemaFlag.compilerAddedTyArgs, value)) { storedCompilerAddedTyArgs = value } }
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public override func GetTypeArgs(): ArrayList<Type> {
        return typeArguments
    }

    public func OuterArgSize(): Int64 {
        if (let Some(node) <- callOrPattern) {
            if (let Some(call) <- (node as CallExpr)) {
                return call.args.size
            }
            if (let Some(pattern) <- (node as EnumPattern)) {
                return pattern.patterns.size
            }
        }
        return 0
    }
}

public class MemberAccess <: NameReferenceExpr {
    private static let bodyBaseExpr = BodyField<MemberAccess, Option<Expr>>(
        { node, value => node.storedBaseExpr = value })
    private var storedBaseExpr: Option<Expr> = None
    public mut prop baseExpr: Option<Expr> {
        get() { return bodyBaseExpr.Read(this, storedBaseExpr) }
        set(value) { if (!bodyBaseExpr.Write(this, this, value)) { storedBaseExpr = value } }
    }
    public var dotPos: Position = INVALID_POSITION
    private var storedField: SrcIdentifier = SrcIdentifier()
    public mut prop field: SrcIdentifier {
        get() { return storedField }
        set(value) { RequirePrivateBodySyntax(this); storedField = value }
    }
    private static let bodyTargets = BodyField<MemberAccess, Option<ArrayList<Option<FuncDecl>>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTargets.store(ApplyBodyList(node.storedTargets.load(), value, cleared))
            }
        })
    private let storedTargets = AtomicOptionReference<ArrayList<Option<FuncDecl>>>(None)
    public prop targets: ArrayList<Option<FuncDecl>> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyTargets.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedTargets.load()) } },
                    EnsureBodyList<Option<FuncDecl>>))) { return value.getOrThrow() }
            if (let Some(value) <- storedTargets.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedTargets.load()) {
                    value
                } else {
                    let value = ArrayList<Option<FuncDecl>>(0)
                    storedTargets.store(Some(value))
                    value
                }
            }
        }
    }

    public func HasTargets(): Bool { GetTargetsOrNone().isSome() }

    public func HasNonEmptyTargets(): Bool {
        if (let Some(value) <- GetTargetsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetTargetsOrNone(): Option<ArrayList<Option<FuncDecl>>> {
        return bodyTargets.Read(this, storedTargets.load())
    }

    public func ClearTargets(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyTargets.Clear(results, this, this, None, ClearBodyList<Option<FuncDecl>>)) { return }
        synchronized(LazyFieldLock()) {
            let old = storedTargets.load()
            storedTargets.store(None)
            ClearBodyList(old)
        }
    }

    private var storedTarget: Option<Decl> = None
    func SetStoredTarget(value: Option<Decl>): Unit { storedTarget = value }
    public mut prop target: Option<Decl> {
        get() {
            if (let Some(table) <- ReadSemaTable()) { return table.FindTarget(this) ?? storedTarget }
            return storedTarget
        }
        set(value) {
            if (let Some(table) <- semaStorage) { table.SetTarget(this, value) }
            else { storedTarget = value }
        }
    }
    private static let bodyFoundUpperBoundMap = BodyField<MemberAccess, Option<ArrayList<(Decl, ArrayList<Ty>)>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedFoundUpperBoundMap.store(ApplyBodyList(node.storedFoundUpperBoundMap.load(), value, cleared))
            }
        })
    private let storedFoundUpperBoundMap = AtomicOptionReference<ArrayList<(Decl, ArrayList<Ty>)>>(None)
    public prop foundUpperBoundMap: ArrayList<(Decl, ArrayList<Ty>)> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyFoundUpperBoundMap.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { CopyBodyList(storedFoundUpperBoundMap.load()) } },
                    EnsureBodyList<(Decl, ArrayList<Ty>)>))) { return value.getOrThrow() }
            if (let Some(value) <- storedFoundUpperBoundMap.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- storedFoundUpperBoundMap.load()) {
                    value
                } else {
                    let value = ArrayList<(Decl, ArrayList<Ty>)>(0)
                    storedFoundUpperBoundMap.store(Some(value))
                    value
                }
            }
        }
    }

    public func HasFoundUpperBoundMap(): Bool { GetFoundUpperBoundMapOrNone().isSome() }

    public func HasNonEmptyFoundUpperBoundMap(): Bool {
        if (let Some(value) <- GetFoundUpperBoundMapOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetFoundUpperBoundMapOrNone(): Option<ArrayList<(Decl, ArrayList<Ty>)>> {
        return bodyFoundUpperBoundMap.Read(this, storedFoundUpperBoundMap.load())
    }

    public func ClearFoundUpperBoundMap(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) &&
            bodyFoundUpperBoundMap.Clear(results, this, this, None, ClearBodyList<(Decl, ArrayList<Ty>)>)) { return }
        synchronized(LazyFieldLock()) {
            let old = storedFoundUpperBoundMap.load()
            storedFoundUpperBoundMap.store(None)
            ClearBodyList(old)
        }
    }

    private var storedIsExposedAccess: Bool = false
    func SetStoredIsExposedAccess(value: Bool): Unit { storedIsExposedAccess = value }
    public mut prop isExposedAccess: Bool {
        get() { return ReadSemaFlag(SemaFlag.isExposedAccess, storedIsExposedAccess) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isExposedAccess, value)) { storedIsExposedAccess = value } }
    }
    private var storedIsPattern: Bool = false
    func SetStoredIsPattern(value: Bool): Unit { storedIsPattern = value }
    public mut prop isPattern: Bool {
        get() { return ReadSemaFlag(SemaFlag.isPattern, storedIsPattern) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isPattern, value)) { storedIsPattern = value } }
    }

    public init() {
        super(ASTKind.MEMBER_ACCESS)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public override func Clear(): Unit {
        super.Clear()
        if (let Some(base) <- baseExpr) {
            base.Clear()
        }
        ClearFoundUpperBoundMap()
        target = None
        ClearTargets()
        ClearInstantiationTypes()
        isExposedAccess = false
        matchedParentTy = None
        desugarExpr = None
    }

    public func GetFieldPos(): Position {
        return GetMacroCallPos(field.Begin())
    }

    public override func ToString(): String {
        let base = if (let Some(value) <- baseExpr) { value.ToString() + "." } else { "" }
        return base + field.GetRawText()
    }
}

public class RefExpr <: NameReferenceExpr {
    private var storedRef: Reference
    public mut prop ref: Reference {
        get() { return storedRef }
        set(value) {
            RequirePrivateBodySyntax(this)
            value.SetOwner(this, replacing: storedRef)
            storedRef = value
        }
    }
    private var storedIsThis: Bool = false
    func SetStoredIsThis(value: Bool): Unit { storedIsThis = value }
    public mut prop isThis: Bool {
        get() { return ReadSemaFlag(SemaFlag.isThis, storedIsThis) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isThis, value)) { storedIsThis = value } }
    }
    private var storedIsSuper: Bool = false
    func SetStoredIsSuper(value: Bool): Unit { storedIsSuper = value }
    public mut prop isSuper: Bool {
        get() { return ReadSemaFlag(SemaFlag.isSuper, storedIsSuper) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isSuper, value)) { storedIsSuper = value } }
    }
    public var isQuoteDollar: Bool = false

    public init() {
        super(ASTKind.REF_EXPR)
        storedRef = Reference()
        storedRef.SetOwner(this)
    }

    public init(identifier: SrcIdentifier) {
        super(ASTKind.REF_EXPR)
        storedRef = Reference(identifier)
        storedRef.SetOwner(this)
        if (!identifier.IsRaw()) {
            isThis = identifier == "this"
            isSuper = identifier == "super"
        }
        begin = identifier.Begin()
        end = identifier.End()
    }

    public override func Clear(): Unit {
        super.Clear()
        ref.target = None
        ref.ClearTargets()
        ClearInstantiationTypes()
        matchedParentTy = None
    }

    public func GetIdentifierPos(): Position {
        return GetMacroCallPos(ref.identifier.Begin())
    }

    public override func ToString(): String {
        return ref.identifier.Val()
    }
}
