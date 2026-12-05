package cjcj::ast

import cjcj::utils.CJC_ASSERT
import cjcj::utils.CJC_NULLPTR_CHECK
import std.collection.*
import std.sync.AtomicOptionReference

private func NextSpan(str: String, begin: Position, end: Position, offset!: Int64 = 0): String {
    let numNewLine = end.line - begin.line
    let width = (if (numNewLine > 0) { end.column - 1 } else { end.column - begin.column }) + offset
    let builder = StringBuilder()
    for (_ in 0..numNewLine) {
        builder.append("\n")
    }
    if (width > str.size) {
        for (_ in 0..(width - str.size)) {
            builder.append(" ")
        }
    }
    builder.append(str)
    return builder.toString()
}

public open class Type <: Node {
    public var commaPos: Position = INVALID_POSITION
    public var bitAndPos: Position = INVALID_POSITION
    public var colonPos: Position = INVALID_POSITION
    public var typePos: Position = INVALID_POSITION
    public var typeParameterName: String = ""
    public var typeParameterNameIsRawId: Bool = false
    public var modal: Option<ASTModalInfo> = None
    private static let bodyAliasTy = BodyField<Type, Option<Ty>>(
        { node, value => node.storedAliasTy = value }, index: 44,
        sema: ({ table, node => table.FindAliasTy(node) }, { table, node, value => table.SetAliasTy(node, value) }))
    private var storedAliasTy: Option<Ty> = Ty.GetInitialTy()
    func SetStoredAliasTy(value: Option<Ty>): Unit { storedAliasTy = value }
    public mut prop aliasTy: Option<Ty> {
        get() { return bodyAliasTy.Read(this, storedAliasTy) }
        set(value) { if (!bodyAliasTy.Write(this, this, value)) { storedAliasTy = value } }
    }

    public init() {
        super(ASTKind.TYPE)
    }

    public init(kind: ASTKind) {
        super(kind)
    }

    public open override func Clear(): Unit {
        super.Clear()
    }

    public open func GetTypeArgs(): ArrayList<Type> {
        return ArrayList<Type>()
    }

    public func GetTypeParameterNameRawText(): String {
        return if (typeParameterNameIsRawId) { "`" + typeParameterName + "`" } else { typeParameterName }
    }
}

public class InvalidType <: Type {
    public init(pos: Position) {
        super(ASTKind.INVALID_TYPE)
        EnableAttr(Attribute.IS_BROKEN)
        begin = pos
        end = pos
    }

    public override func ToString(): String {
        return "<invalid>"
    }
}

public class RefType <: Type {
    private var storedRef: Reference = Reference()
    public mut prop ref: Reference {
        get() { return storedRef }
        set(value) {
            RequirePrivateBodySyntax(this)
            value.SetOwner(this, replacing: storedRef)
            storedRef = value
        }
    }
    public var leftAnglePos: Position = INVALID_POSITION
    private static let bodyTypeArguments = BodyField<RefType, Option<ArrayList<Type>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTypeArguments.store(ApplyBodyList(node.storedTypeArguments.load(), value, cleared))
            }
        }, index: 45)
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
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyTypeArguments.Find(results, this))) { return value }
        return storedTypeArguments.load()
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

    public init() {
        super(ASTKind.REF_TYPE)
        storedRef.SetOwner(this)
    }

    public init(id: SrcIdentifier) {
        super(ASTKind.REF_TYPE)
        storedRef.SetOwner(this)
        ref = Reference(id)
        begin = id.Begin()
        end = id.End()
    }

    public init(name: String) {
        super(ASTKind.REF_TYPE)
        storedRef.SetOwner(this)
        ref = Reference(name)
    }

    public override func Clear(): Unit {
        super.Clear()
        ref.target = None
        ref.ClearTargets()
    }

    public override func GetTypeArgs(): ArrayList<Type> {
        return typeArguments
    }

    public func IsGenericThisType(): Bool {
        if (let Some(target) <- ref.target) {
            if (let Some(classDecl) <- (target as ClassDecl)) {
                if (let Some(generic) <- classDecl.generic) {
                    if (!generic.typeParameters.isEmpty() && ref.identifier == "This") {
                        return true
                    }
                }
            }
        }
        return false
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public override func ToString(): String {
        let args = GetTypeArgumentsOrNone()
        if (args.isNone()) { return ref.identifier.Val() }
        let typeArgs = args.getOrThrow()
        if (typeArgs.isEmpty()) { return ref.identifier.Val() }
        let builder = StringBuilder(ref.identifier.Val())
        var curSpanBegin = ref.identifier.End()
        builder.append(NextSpan("<", curSpanBegin, leftAnglePos, offset: 1))
        curSpanBegin = leftAnglePos + Position(0, 0, 1)
        for (arg in typeArgs) {
            builder.append(NextSpan(arg.ToString(), curSpanBegin, arg.end))
            curSpanBegin = arg.end
        }
        builder.append(NextSpan(">", curSpanBegin, rightAnglePos, offset: 1))
        return builder.toString()
    }
}

public class ThisType <: Type {
    public init(pos: Position) {
        super(ASTKind.THIS_TYPE)
        begin = pos
        end = begin + Len(TokenKind.THISTYPE)
    }

    public override func ToString(): String {
        return "This"
    }
}

public class PrimitiveType <: Type {
    public var str: String = ""
    public var kind: TypeKind = TypeKind.TYPE_INVALID

    public init() {
        super(ASTKind.PRIMITIVE_TYPE)
    }

    public init(name: String) {
        super(ASTKind.PRIMITIVE_TYPE)
        str = name
        kind = TypeKindFromName(name)
    }

    public init(kind: TypeKind) {
        super(ASTKind.PRIMITIVE_TYPE)
        this.kind = kind
        str = TypeKindName(kind)
    }

    public init(name: String, begin: Position, end: Position) {
        super(ASTKind.PRIMITIVE_TYPE)
        str = name
        kind = TypeKindFromName(name)
        this.begin = begin
        this.end = end
    }

    public override func ToString(): String {
        return if (str.isEmpty()) { TypeKindName(kind) } else { str }
    }
}

public class ParenType <: Type {
    public var leftParenPos: Position = INVALID_POSITION
    public var innerType: Option<Type> = None
    public var rightParenPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.PAREN_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(child) <- innerType) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(innerType.isSome())
        return "(" + innerType.getOrThrow().ToString() + ")"
    }
}

public class QualifiedType <: Type {
    public var baseType: Option<Type> = None
    public var dotPos: Position = INVALID_POSITION
    public var field: SrcIdentifier = SrcIdentifier()
    public var leftAnglePos: Position = INVALID_POSITION
    private static let bodyTypeArguments = BodyField<QualifiedType, Option<ArrayList<Type>>>(
        { node, value, cleared =>
            synchronized(node.LazyFieldLock()) {
                node.storedTypeArguments.store(ApplyBodyList(node.storedTypeArguments.load(), value, cleared))
            }
        }, index: 46)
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
        if ((let Some(results) <- CurrentBodyResults()) &&
            (let Some(value) <- bodyTypeArguments.Find(results, this))) { return value }
        return storedTypeArguments.load()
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

    public init() {
        super(ASTKind.QUALIFIED_TYPE)
    }

    public override func Clear(): Unit {
        super.Clear()
        target = None
    }

    public override func GetTypeArgs(): ArrayList<Type> {
        return typeArguments
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(base) <- baseType) { out.add(base) }
        if (let Some(args) <- GetTypeArgumentsOrNone()) {
            for (ty in args) { out.add(ty) }
        }
        return out
    }

    public func GetFieldPos(): Position {
        return GetMacroCallPos(field.Begin())
    }

    public override func ToString(): String {
        CJC_ASSERT(baseType.isSome())
        var out = baseType.getOrThrow().ToString()
        out += "."
        out += field.GetRawText()
        if ((let Some(typeArgs) <- GetTypeArgumentsOrNone()) && !typeArgs.isEmpty()) {
            let parts = ArrayList<String>()
            for (arg in typeArgs) {
                parts.add(arg.ToString())
            }
            out += "<" + JoinStrings(parts, ", ") + ">"
        }
        return out
    }
}

public class OptionType <: Type {
    public var componentType: Option<Type> = None
    public var questNum: UInt64 = 0
    public let questVector: ArrayList<Position> = ArrayList<Position>()
    public var desugarType: Option<RefType> = None

    public init() {
        super(ASTKind.OPTION_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(child) <- componentType) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        var out = ""
        let count = if (questNum > 0u64) { questNum } else { UInt64(questVector.size) }
        var idx: UInt64 = 0u64
        while (idx < count) {
            out += "?"
            idx++
        }
        CJC_ASSERT(componentType.isSome())
        return out + componentType.getOrThrow().ToString()
    }
}

public class ConstantType <: Type {
    public var constantExpr: Option<Expr> = None
    public var dollarPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.CONSTANT_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(expr) <- constantExpr) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(constantExpr.isSome())
        return "$" + constantExpr.getOrThrow().ToString()
    }
}

public class VArrayType <: Type {
    public var varrayPos: Position = INVALID_POSITION
    public var leftAnglePos: Position = INVALID_POSITION
    public var typeArgument: Option<Type> = None
    public var constantType: Option<Type> = None
    public var rightAnglePos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.VARRAY_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(arg) <- typeArgument) { out.add(arg) }
        if (let Some(size) <- constantType) { out.add(size) }
        return out
    }

    public override func ToString(): String {
        CJC_ASSERT(typeArgument.isSome())
        var out = "VArray<" + typeArgument.getOrThrow().ToString()
        if (let Some(value) <- constantType) {
            out += ", " + value.ToString()
        }
        out += ">"
        return out
    }
}

public class FuncType <: Type {
    public var leftParenPos: Position = INVALID_POSITION
    public let paramTypes: ArrayList<Type> = ArrayList<Type>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public var arrowPos: Position = INVALID_POSITION
    public var retType: Option<Type> = None
    public var isC: Bool = false

    public init() {
        super(ASTKind.FUNC_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        for (ty in paramTypes) { out.add(ty) }
        if (let Some(ret) <- retType) { out.add(ret) }
        return out
    }

    public override func ToString(): String {
        let parts = ArrayList<String>()
        for (param in paramTypes) {
            parts.add(param.ToString())
        }
        var out = "(" + JoinStrings(parts, ", ") + ")"
        if (let Some(value) <- retType) {
            out += " -> " + value.ToString()
        }
        return out
    }
}

public class TupleType <: Type {
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION
    public let fieldTypes: ArrayList<Type> = ArrayList<Type>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>()

    public init() {
        super(ASTKind.TUPLE_TYPE)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        for (ty in fieldTypes) { out.add(ty) }
        return out
    }

    public override func ToString(): String {
        let parts = ArrayList<String>()
        for (field in fieldTypes) {
            parts.add(field.ToString())
        }
        return "(" + JoinStrings(parts, ", ") + ")"
    }
}

public enum InheritanceVisitStatus {
    | UNVISITED
    | VISITING
    | VISITED
}

public class GenericConstraint <: Node {
    public var wherePos: Position = INVALID_POSITION
    public var refType: Option<RefType> = None
    public var operatorPos: Position = INVALID_POSITION
    public let bitAndPos: ArrayList<Position> = ArrayList<Position>()
    public let upperBounds: ArrayList<Type> = ArrayList<Type>(0)
    public var commaPos: Position = INVALID_POSITION
    public var isImplicitlyIntroduced: Bool = false

    public init() {
        super(ASTKind.GENERIC_CONSTRAINT)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        if (let Some(refTy) <- refType) { out.add(refTy) }
        for (bound in upperBounds) { out.add(bound) }
        return out
    }

    public override func ToString(): String {
        let bounds = ArrayList<String>()
        for (bound in upperBounds) {
            bounds.add(bound.ToString())
        }
        CJC_NULLPTR_CHECK(refType)
        let lhs = refType.getOrThrow().ToString()
        if (bounds.isEmpty()) {
            return lhs
        }
        return lhs + " <: " + JoinStrings(bounds, " & ")
    }
}

public type TyVarEnv = HashMap<Ptr<GenericsTy>, HashSet<Ptr<Ty>>>

public class Generic <: Node {
    public var leftAnglePos: Position = INVALID_POSITION
    public let typeParameters: ArrayList<GenericParamDecl> = ArrayList<GenericParamDecl>()
    public var rightAnglePos: Position = INVALID_POSITION
    public let genericConstraints: ArrayList<GenericConstraint> = ArrayList<GenericConstraint>()
    public let assumptionCollection: TyVarEnv = TyVarEnv()

    public init() {
        super(ASTKind.GENERIC)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        for (param in typeParameters) { out.add(param) }
        for (constraint in genericConstraints) { out.add(constraint) }
        return out
    }

    public override func ToString(): String {
        if (typeParameters.isEmpty()) {
            return ""
        }
        let params = ArrayList<String>()
        for (param in typeParameters) {
            params.add(param.identifier.Val())
        }
        return "<" + JoinStrings(params, ", ") + ">"
    }
}
