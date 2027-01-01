package cjcj::ast

import cjcj::utils.Stoi
import std.collection.*
import std.sync.AtomicOptionReference

public open class Expr <: Node {
    private static let bodyExpectedLocalMode = BodyField<Expr, Option<ASTMode>>(
        { node, value => node.storedExpectedLocalMode = value })
    private var storedExpectedLocalMode: Option<ASTMode> = None
    public mut prop expectedLocalMode: Option<ASTMode> {
        get() { return bodyExpectedLocalMode.Read(this, storedExpectedLocalMode) }
        set(value) {
            if (!bodyExpectedLocalMode.Write(this, this, value, matchesStored: value == storedExpectedLocalMode)) {
                storedExpectedLocalMode = value
            }
        }
    }
    private var storedDesugarExpr: Option<Expr> = None
    public mut prop desugarExpr: Option<Expr> {
        get() {
            if (let Some(table) <- ReadSemaTable()) { return table.FindDesugarExpr(this) ?? storedDesugarExpr }
            return storedDesugarExpr
        }
        set(value) {
            if (let Some(table) <- semaStorage) { table.SetDesugarExpr(this, value) }
            else { storedDesugarExpr = value }
        }
    }
    private var storedSourceExpr: Option<Expr> = None
    public mut prop sourceExpr: Option<Expr> {
        get() { return storedSourceExpr }
        set(value) { RequirePrivateBodySyntax(this); storedSourceExpr = value }
    }
    private var storedMapExpr: Option<Expr> = None
    public mut prop mapExpr: Option<Expr> {
        get() {
            if (let Some(table) <- ReadSemaTable()) { return table.FindMapExpr(this) ?? storedMapExpr }
            return storedMapExpr
        }
        set(value) {
            if (let Some(table) <- semaStorage) { table.SetMapExpr(this, value) }
            else { storedMapExpr = value }
        }
    }
    func SetStoredDesugarExpr(value: Option<Expr>): Unit { storedDesugarExpr = value }
    func SetStoredMapExpr(value: Option<Expr>): Unit { storedMapExpr = value }
    func SetStoredConstNumValue(value: Option<ConstNumValue>): Unit {
        synchronized(LazyFieldLock()) { constNumValueOpt.store(value) }
    }
    func SetStoredIsConst(value: Bool): Unit { storedIsConst = value }
    func SetStoredIsBaseFunc(value: Bool): Unit { storedIsBaseFunc = value }
    func SetStoredIsInFlowExpr(value: Bool): Unit { storedIsInFlowExpr = value }

    public var semiPos: Position = INVALID_POSITION
    private static let bodyConstNumValue = BodyField<Expr, Option<ConstNumValue>>(
        { node, value =>
            synchronized(node.LazyFieldLock()) { node.constNumValueOpt.store(value) }
        })
    private let constNumValueOpt = AtomicOptionReference<ConstNumValue>(None)

    private static func CopyConstNum(stored: Option<ConstNumValue>): ConstNumValue {
        let copy = ConstNumValue()
        if (let Some(value) <- stored) {
            copy.asInt.CopyBodyStateFrom(value.asInt)
            copy.asFloat.value = value.asFloat.value
            copy.asFloat.flowStatus = value.asFloat.flowStatus
            copy.asBoolean = value.asBoolean
        }
        return copy
    }

    private static func EnsureConstNum(stored: Option<ConstNumValue>): Option<ConstNumValue> {
        return Some(stored ?? ConstNumValue())
    }

    public func GetConstNumValue(): Option<ConstNumValue> {
        if (let Some(table) <- semaStorage) {
            if (table.CanRead(this) && (let Some(value) <- table.FindConstNumValue(this))) { return value }
            return constNumValueOpt.load()
        }
        return bodyConstNumValue.Read(this, constNumValueOpt.load())
    }

    public mut prop constNumValue: ConstNumValue {
        get() {
            if (let Some(table) <- semaStorage) {
                if (!(table.IsBodyPhaseActive() || IsBodySemaWorker())) {
                    if (let Some(stored) <- table.FindConstNumStorage(this)) {
                        return stored.GetOrCreate({ => ConstNumValue() })
                    }
                } else {
                    table.CheckWrite(this)
                    let number = match (table.FindConstNumValue(this)) {
                        case Some(Some(value)) => return value
                        case Some(None) => ConstNumValue()
                        case None => CopyConstNum(constNumValueOpt.load())
                    }
                    table.SetConstNumValue(this, Some(number))
                    return number
                }
            } else if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(value) <- bodyConstNumValue.Edit(results, this, this,
                    { => synchronized(LazyFieldLock()) { Some(CopyConstNum(constNumValueOpt.load())) } },
                    EnsureConstNum))) { return value.getOrThrow() }
            if (let Some(value) <- constNumValueOpt.load()) {
                return value
            }
            return synchronized(LazyFieldLock()) {
                if (let Some(value) <- constNumValueOpt.load()) {
                    value
                } else {
                    let value = ConstNumValue()
                    constNumValueOpt.store(Some(value))
                    value
                }
            }
        }
        set(value) {
            if (let Some(table) <- semaStorage) {
                table.SetConstNumValue(this, Some(value))
                return
            }
            if (bodyConstNumValue.Write(this, this, Some(value))) { return }
            synchronized(LazyFieldLock()) { constNumValueOpt.store(Some(value)) }
        }
    }

    public func CopyConstNumValueFrom(source: Expr): Unit {
        if (let Some(value) <- source.GetConstNumValue()) {
            let dest = constNumValue
            dest.asInt.Assign(value.asInt)
            dest.asFloat.value = value.asFloat.value
            dest.asFloat.flowStatus = value.asFloat.flowStatus
            dest.asBoolean = value.asBoolean
        } else if (let Some(table) <- semaStorage) {
            table.SetConstNumValue(this, None)
        } else if (!bodyConstNumValue.Write(this, this, None)) {
            synchronized(LazyFieldLock()) { constNumValueOpt.store(None) }
        }
    }
    private var storedOverflowStrategy: OverflowStrategy = OverflowStrategy.NA
    public mut prop overflowStrategy: OverflowStrategy {
        get() { return storedOverflowStrategy }
        set(value) { RequirePrivateBodySyntax(this); storedOverflowStrategy = value }
    }
    private var storedIsConst: Bool = false
    public mut prop isConst: Bool {
        get() { return ReadSemaFlag(SemaFlag.isConst, storedIsConst) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isConst, value)) { storedIsConst = value } }
    }
    private var storedIsBaseFunc: Bool = false
    public mut prop isBaseFunc: Bool {
        get() { return ReadSemaFlag(SemaFlag.isBaseFunc, storedIsBaseFunc) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isBaseFunc, value)) { storedIsBaseFunc = value } }
    }
    private var storedIsInFlowExpr: Bool = false
    public mut prop isInFlowExpr: Bool {
        get() { return ReadSemaFlag(SemaFlag.isInFlowExpr, storedIsInFlowExpr) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isInFlowExpr, value)) { storedIsInFlowExpr = value } }
    }
    public var hasSemi: Bool = false
    public var hasQuestSuffix: Bool = false

    public init() {
        super(ASTKind.EXPR, 1u8)
    }

    public init(kind: ASTKind) {
        super(kind, 1u8)
    }

    public open func GetTypeArgs(): ArrayList<Type> {
        return ArrayList<Type>(0)
    }

    public func IsReferenceExpr(): Bool {
        return astKind == ASTKind.REF_EXPR || astKind == ASTKind.MEMBER_ACCESS
    }
}

public enum FlowStatus {
    | NORMAL
    | OVER
    | UNDER
}

public enum SugarKind {
    | QUEST
    | IF_LET
    | WHILE_LET
    | FOR_IN_EXPR
    | IS
    | AS
    | TOKEN_CALL
    | NO_SUGAR
}

public class FloatLiteralValue {
    public var value: Float64 = 0.0
    public var flowStatus: FlowStatus = FlowStatus.NORMAL
    public init() {}
}

public class ConstNumValue {
    public var asInt: IntLiteral = IntLiteral()
    public var asFloat: FloatLiteralValue = FloatLiteralValue()
    public var asBoolean: Bool = true
    public init() {}
}

public class WildcardExpr <: Expr {
    public init() {
        super(ASTKind.WILDCARD_EXPR)
    }

    public init(begin: Position) {
        super(ASTKind.WILDCARD_EXPR)
        this.begin = begin
        end = begin + Len(TokenKind.WILDCARD)
    }
}

public open class OverloadableExpr <: Expr {
    private var storedOp: TokenKind = TokenKind.ILLEGAL
    public mut prop op: TokenKind {
        get() { return storedOp }
        set(value) { RequirePrivateBodySyntax(this); storedOp = value }
    }
    public init(kind: ASTKind) { super(kind) }
}

public class AssignExpr <: OverloadableExpr {
    private var storedLeftValue: Option<Expr> = None
    public mut prop leftValue: Option<Expr> {
        get() { return storedLeftValue }
        set(value) { RequirePrivateBodySyntax(this); storedLeftValue = value }
    }
    public var assignPos: Position = INVALID_POSITION
    private var storedRightExpr: Option<Expr> = None
    public mut prop rightExpr: Option<Expr> {
        get() { return storedRightExpr }
        set(value) { RequirePrivateBodySyntax(this); storedRightExpr = value }
    }
    public var isCompound: Bool = false
    public init() { super(ASTKind.ASSIGN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftValue) { out.add(left) }
        if (let Some(right) <- rightExpr) { out.add(right) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToAssignExpr(this)
        super.Clear()
    }
}

public class IncOrDecExpr <: OverloadableExpr {
    public var operatorPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.INC_OR_DEC_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }
}

public class UnaryExpr <: OverloadableExpr {
    public var expr: Option<Expr> = None
    public var operatorPos: Position = INVALID_POSITION
    public init() { super(ASTKind.UNARY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func Clear(): Unit {
        RecoverToUnaryExpr(this)
        super.Clear()
        if (let Some(value) <- expr) {
            value.Clear()
        }
    }
}

public class BinaryExpr <: OverloadableExpr {
    public var leftExpr: Option<Expr> = None
    public var rightExpr: Option<Expr> = None
    public var operatorPos: Position = INVALID_POSITION
    public init() { super(ASTKind.BINARY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(right) <- rightExpr) { out.add(right) }
        return out
    }

    public func ClearForOperandCheck(): Unit {
        RecoverToBinaryExpr(this)
        super.Clear()
    }

    public override func Clear(): Unit {
        ClearForOperandCheck()
        if (let Some(left) <- leftExpr) {
            left.Clear()
        }
        if (let Some(right) <- rightExpr) {
            right.Clear()
        }
    }
}

public class IsExpr <: Expr {
    public var leftExpr: Option<Expr> = None
    public var isType: Option<Type> = None
    public var isPos: Position = INVALID_POSITION
    public init() { super(ASTKind.IS_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(ty) <- isType) { out.add(ty) }
        return out
    }

    public override func ToString(): String {
        return requireSyntax(leftExpr).ToString() + " is " + requireSyntax(isType).ToString()
    }
}

public class AsExpr <: Expr {
    public var leftExpr: Option<Expr> = None
    public var asType: Option<Type> = None
    public var asPos: Position = INVALID_POSITION
    public init() { super(ASTKind.AS_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(left) <- leftExpr) { out.add(left) }
        if (let Some(ty) <- asType) { out.add(ty) }
        return out
    }

    public override func ToString(): String {
        return requireSyntax(leftExpr).ToString() + " as " + requireSyntax(asType).ToString()
    }
}

public class RangeExpr <: Expr {
    public var startExpr: Option<Expr> = None
    public var rangePos: Position = INVALID_POSITION
    public var stopExpr: Option<Expr> = None
    public var colonPos: Position = INVALID_POSITION
    public var stepExpr: Option<Expr> = None
    public var decl: Option<StructDecl> = None
    public var isClosed: Bool = true
    public init() { super(ASTKind.RANGE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(start) <- startExpr) { out.add(start) }
        if (let Some(stop) <- stopExpr) { out.add(stop) }
        if (let Some(step) <- stepExpr) { out.add(step) }
        return out
    }
}

public class SubscriptExpr <: OverloadableExpr {
    public var baseExpr: Option<Expr> = None
    public var leftParenPos: Position = INVALID_POSITION
    public let indexExprs: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPos: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    private var storedIsTupleAccess: Bool = false
    func SetStoredIsTupleAccess(value: Bool): Unit { storedIsTupleAccess = value }
    public mut prop isTupleAccess: Bool {
        get() { return ReadSemaFlag(SemaFlag.isTupleAccess, storedIsTupleAccess) }
        set(value) { if (!WriteSemaFlag(SemaFlag.isTupleAccess, value)) { storedIsTupleAccess = value } }
    }

    public init() {
        super(ASTKind.SUBSCRIPT_EXPR)
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        for (expr in indexExprs) { out.add(expr) }
        return out
    }

    public func IsVArrayAccess(): Bool {
        if (let Some(base) <- baseExpr) {
            return base.TyKind() == TypeKind.TYPE_VARRAY
        }
        return false
    }

    public override func Clear(): Unit {
        RecoverToSubscriptExpr(this)
        if (let Some(base) <- baseExpr) {
            base.Clear()
        }
        for (indexExpr in indexExprs) {
            indexExpr.Clear()
        }
        // Comma positions belong to the parsed index list across retries.
        super.Clear()
    }
}

public class InterpolationExpr <: Expr {
    public var rawString: String = ""
    public var dollarPos: Position = INVALID_POSITION
    public var block: Option<Block> = None
    public init() { super(ASTKind.INTERPOLATION_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(value) <- block) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        return rawString
    }
}

public class StrInterpolationExpr <: Expr {
    public var rawString: String = ""
    public let strParts: ArrayList<StringPart> = ArrayList<StringPart>(0)
    public let strPartExprs: ArrayList<Expr> = ArrayList<Expr>(0)
    public init() { super(ASTKind.STR_INTERPOLATION_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (expr in strPartExprs) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        return rawString
    }
}

public enum LitConstKind {
    | INTEGER
    | RUNE_BYTE
    | FLOAT
    | RUNE
    | STRING
    | JSTRING
    | BOOL
    | UNIT
    | NONE
}

public func LitConstKindIndex(kind: LitConstKind): Int64 {
    return match (kind) {
        case LitConstKind.INTEGER => 0
        case LitConstKind.RUNE_BYTE => 1
        case LitConstKind.FLOAT => 2
        case LitConstKind.RUNE => 3
        case LitConstKind.STRING => 4
        case LitConstKind.JSTRING => 5
        case LitConstKind.BOOL => 6
        case LitConstKind.UNIT => 7
        case LitConstKind.NONE => 8
    }
}

extend LitConstKind <: Equatable<LitConstKind> {
    public operator func ==(right: LitConstKind): Bool {
        return LitConstKindIndex(this) == LitConstKindIndex(right)
    }

    public operator func !=(right: LitConstKind): Bool {
        return !(this == right)
    }
}

public class LitConstExpr <: Expr {
    private static let bodyRef = BodyField<LitConstExpr, Option<RefType>>(
        { node, value => node.storedRef = value })
    private var storedRef: Option<RefType> = None
    public mut prop ref: Option<RefType> {
        get() { return bodyRef.Read(this, storedRef) }
        set(value) { if (!bodyRef.Write(this, this, value)) { storedRef = value } }
    }
    public var rawString: String = ""
    public var siExpr: Option<StrInterpolationExpr> = None
    public var stringValue: String = ""
    public let codepoint: ArrayList<UInt32> = ArrayList<UInt32>(0)
    public var kind: LitConstKind = LitConstKind.NONE
    public var stringKind: StringKind = StringKind.NORMAL
    public var isSingleQuote: Bool = false
    public var delimiterNum: UInt64 = 1

    public init() {
        super(ASTKind.LIT_CONST_EXPR)
    }

    public init(kind: LitConstKind, str: String) {
        super(ASTKind.LIT_CONST_EXPR)
        this.kind = kind
        stringValue = str
    }

    public init(kind: LitConstKind, token: Token) {
        super(ASTKind.LIT_CONST_EXPR)
        this.kind = kind
        stringValue = token.Value()
        rawString = token.Value()
        begin = token.Begin()
        end = token.End()
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- siExpr) { out.add(expr) }
        return out
    }

    public func LitKindToString(): String {
        return match (kind) {
            case LitConstKind.INTEGER => "Integer"
            case LitConstKind.RUNE_BYTE => "RuneByte"
            case LitConstKind.FLOAT => "Float"
            case LitConstKind.RUNE => "Rune"
            case LitConstKind.STRING => "String"
            case LitConstKind.JSTRING => "JString"
            case LitConstKind.BOOL => "Bool"
            case LitConstKind.UNIT => "Unit"
            case LitConstKind.NONE => "None"
        }
    }

    public override func ToString(): String {
        return if (kind == LitConstKind.STRING) { "\"" + stringValue + "\"" } else { stringValue }
    }

    public func GetNumLitTypeKind(): TypeKind {
        var suffixWidth: Int64 = 0
        if (kind == LitConstKind.RUNE_BYTE) {
            return TypeKind.TYPE_UINT8
        }
        if (kind == LitConstKind.INTEGER) {
            var suffixStart = stringValue.size
            var idx: Int64 = 0
            while (idx < stringValue.size) {
                let c = stringValue[idx]
                if (c == b'i' || c == b'u') {
                    suffixStart = idx
                    break
                }
                idx++
            }
            let suffix = stringValue[suffixStart..]
            if (suffix.isEmpty()) {
                return TypeKind.TYPE_IDEAL_INT
            } else {
                if (let Some(suffixWid) <- Stoi(suffix[1..])) {
                    suffixWidth = suffixWid
                } else {
                    return TypeKind.TYPE_INVALID
                }
                var suffixWidthValue = suffixWidth
                var powerBase2: Int64 = 0
                while (suffixWidthValue != 0 && suffixWidthValue % 2 == 0) {
                    powerBase2++
                    suffixWidthValue /= 2
                }
                let signedness = suffix[0]
                if (signedness == b'i' || signedness == b'u') {
                    let leastPowerBase2: Int64 = 3
                    let tk = if (signedness == b'i') { TypeKind.TYPE_INT8 } else { TypeKind.TYPE_UINT8 }
                    let typeKindIndex = powerBase2 - leastPowerBase2 + TypeKindIndex(tk)
                    return match (typeKindIndex) {
                        case 2 => TypeKind.TYPE_INT8
                        case 3 => TypeKind.TYPE_INT16
                        case 4 => TypeKind.TYPE_INT32
                        case 5 => TypeKind.TYPE_INT64
                        case 6 => TypeKind.TYPE_INT_NATIVE
                        case 8 => TypeKind.TYPE_UINT8
                        case 9 => TypeKind.TYPE_UINT16
                        case 10 => TypeKind.TYPE_UINT32
                        case 11 => TypeKind.TYPE_UINT64
                        case 12 => TypeKind.TYPE_UINT_NATIVE
                        case _ => TypeKind.TYPE_INVALID
                    }
                } else {
                    return TypeKind.TYPE_INVALID
                }
            }
        }
        if (kind == LitConstKind.FLOAT) {
            let isNegative = !stringValue.isEmpty() && stringValue[0] == b'-'
            let prefixStart: Int64 = if (isNegative) { 1 } else { 0 }
            let prefixEnd = if (stringValue.size < prefixStart + 2) { stringValue.size } else { prefixStart + 2 }
            let prefix = stringValue[prefixStart..prefixEnd]
            if (prefix == "0x" || prefix == "0X") {
                return TypeKind.TYPE_IDEAL_FLOAT
            }
            var suffixStart = stringValue.size
            var idx: Int64 = 0
            while (idx < stringValue.size) {
                if (stringValue[idx] == b'f') {
                    suffixStart = idx
                    break
                }
                idx++
            }
            let suffix = stringValue[suffixStart..]
            if (suffix.isEmpty()) {
                return TypeKind.TYPE_IDEAL_FLOAT
            } else {
                if (let Some(suffixWid) <- Stoi(suffix[1..])) {
                    suffixWidth = suffixWid
                } else {
                    return TypeKind.TYPE_INVALID
                }
                var suffixWidthValue = suffixWidth
                var powerBase2: Int64 = 0
                while (suffixWidthValue != 0 && suffixWidthValue % 2 == 0) {
                    powerBase2++
                    suffixWidthValue /= 2
                }
                let leastPowerBase2: Int64 = 4
                let typeKindIndex = powerBase2 - leastPowerBase2 + TypeKindIndex(TypeKind.TYPE_FLOAT16)
                return match (typeKindIndex) {
                    case 13 => TypeKind.TYPE_FLOAT16
                    case 14 => TypeKind.TYPE_FLOAT32
                    case 15 => TypeKind.TYPE_FLOAT64
                    case 16 => TypeKind.TYPE_IDEAL_FLOAT
                    case _ => TypeKind.TYPE_INVALID
                }
            }
        }
        return TypeKind.TYPE_INVALID
    }
}

public class ParenExpr <: Expr {
    public var leftParenPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.PAREN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        return "(" + requireSyntax(expr).ToString() + ")"
    }
}

public class LambdaExpr <: Expr {
    public var funcBody: Option<FuncBody> = None
    public var mangledName: String = ""

    public init() {
        super(ASTKind.LAMBDA_EXPR)
    }

    public init(body: FuncBody) {
        super(ASTKind.LAMBDA_EXPR)
        funcBody = body
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(body) <- funcBody) { out.add(body) }
        return out
    }

    public override func ToString(): String {
        return "{ " + requireSyntax(funcBody).ToString() + " }"
    }
}

public class TrailingClosureExpr <: Expr {
    public var leftLambda: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var lambda: Option<LambdaExpr> = None
    public var rightLambda: Position = INVALID_POSITION
    public init() { super(ASTKind.TRAIL_CLOSURE_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- expr) { out.add(base) }
        if (let Some(value) <- lambda) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        var out = requireSyntax(expr).ToString()
        if (let Some(value) <- lambda) {
            out += " " + value.ToString()
        }
        return out
    }
}

public class OptionalExpr <: Expr {
    public var baseExpr: Option<Expr> = None
    public var questPos: Position = INVALID_POSITION
    public init() { super(ASTKind.OPTIONAL_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(base) <- baseExpr) { out.add(base) }
        return out
    }

    public override func ToString(): String {
        return requireSyntax(baseExpr).ToString() + "?"
    }
}

public class OptionalChainExpr <: Expr {
    public var expr: Option<Expr> = None
    public init() { super(ASTKind.OPTIONAL_CHAIN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        return requireSyntax(expr).ToString()
    }
}

public class ArrayLit <: Expr {
    public var leftSquarePos: Position = INVALID_POSITION
    public let children: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightSquarePos: Position = INVALID_POSITION
    private static let bodyInitFunc = BodyField<ArrayLit, Option<FuncDecl>>(
        { node, value => node.storedInitFunc = value })
    private var storedInitFunc: Option<FuncDecl> = None
    public mut prop initFunc: Option<FuncDecl> {
        get() { return bodyInitFunc.Read(this, storedInitFunc) }
        set(value) { if (!bodyInitFunc.Write(this, this, value)) { storedInitFunc = value } }
    }
    public init() { super(ASTKind.ARRAY_LIT) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (child in children) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        return "[" + joinSyntax(children, ", ") + "]"
    }
}

public class ArrayExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var leftParenPos: Position = INVALID_POSITION
    public let args: ArrayList<FuncArg> = ArrayList<FuncArg>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    private static let bodyInitFunc = BodyField<ArrayExpr, Option<FuncDecl>>(
        { node, value => node.storedInitFunc = value })
    private var storedInitFunc: Option<FuncDecl> = None
    public mut prop initFunc: Option<FuncDecl> {
        get() { return bodyInitFunc.Read(this, storedInitFunc) }
        set(value) { if (!bodyInitFunc.Write(this, this, value)) { storedInitFunc = value } }
    }
    public var isValueArray: Bool = false
    public init() { super(ASTKind.ARRAY_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        for (arg in args) { out.add(arg) }
        return out
    }

    public override func ToString(): String {
        let typeText = if (let Some(value) <- typeNode) { value.ToString() } else { "" }
        return typeText + "(" + joinSyntax(args, ", ") + ")"
    }
}

public class PointerExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var arg: Option<FuncArg> = None
    public init() { super(ASTKind.POINTER_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        if (let Some(value) <- arg) { out.add(value) }
        return out
    }

    public override func ToString(): String {
        var pointee = ""
        if (let Some(semTy) <- GetTy()) {
            if (!semTy.typeArgs.isEmpty()) {
                pointee = Ty.ToString(semTy.typeArgs[0])
            }
        }
        let argText = if (let Some(value) <- arg) { value.ToString() } else { "" }
        return "CPointer<" + pointee + ">(" + argText + ")"
    }
}

public class TupleLit <: Expr {
    public var leftParenPos: Position = INVALID_POSITION
    public let children: ArrayList<Expr> = ArrayList<Expr>(0)
    public let commaPosVector: ArrayList<Position> = ArrayList<Position>(0)
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.TUPLE_LIT) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        for (child in children) { out.add(child) }
        return out
    }
}

public class TypeConvExpr <: Expr {
    public var typeNode: Option<Type> = None
    public var leftParenPos: Position = INVALID_POSITION
    public var expr: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.TYPE_CONV_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(ty) <- typeNode) { out.add(ty) }
        if (let Some(child) <- expr) { out.add(child) }
        return out
    }

    public override func ToString(): String {
        return requireSyntax(typeNode).ToString() + "(" + requireSyntax(expr).ToString() + ")"
    }
}

public class PrimitiveTypeExpr <: Expr {
    public var typeKind: TypeKind = TypeKind.TYPE_INVALID

    public init(typeKind: TypeKind) {
        super(ASTKind.PRIMITIVE_TYPE_EXPR)
        this.typeKind = typeKind
    }

    public override func ToString(): String {
        return TypeKindName(typeKind)
    }
}

public class InvalidExpr <: Expr {
    public var value: String = ""

    public init() {
        super(ASTKind.INVALID_EXPR)
        EnableAttr(Attribute.IS_BROKEN)
    }

    public init(pos: Position) {
        super(ASTKind.INVALID_EXPR)
        EnableAttr(Attribute.IS_BROKEN)
        begin = pos
        end = pos
    }

    public override func ToString(): String {
        return if (value.isEmpty()) { "<invalid>" } else { value }
    }
}

public class SpawnExpr <: Expr {
    public var spawnPos: Position = INVALID_POSITION
    public var futureObj: Option<VarDecl> = None
    public var task: Option<Expr> = None
    public var arg: Option<Expr> = None
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION
    public init() { super(ASTKind.SPAWN_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- arg) { out.add(expr) }
        if (let Some(expr) <- task) { out.add(expr) }
        return out
    }

    public override func ToString(): String {
        var out = "spawn"
        if (let Some(value) <- arg) {
            out += "(" + value.ToString() + ")"
        }
        out += " " + requireSyntax(task).ToString()
        return out
    }
}

public class SynchronizedExpr <: Expr {
    public var syncPos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var mutex: Option<Expr> = None
    public var rightParenPos: Position = INVALID_POSITION
    public var body: Option<Block> = None
    public init() { super(ASTKind.SYNCHRONIZED_EXPR) }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>(0)
        if (let Some(expr) <- mutex) { out.add(expr) }
        if (let Some(block) <- body) { out.add(block) }
        return out
    }

    public override func ToString(): String {
        return "synchronized (" + requireSyntax(mutex).ToString() + ") " + requireSyntax(body).ToString()
    }
}
