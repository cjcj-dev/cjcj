package cjcj::codegen

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList

private let arenaOverflowStrategies = [
    OverflowStrategy.NA, OverflowStrategy.CHECKED, OverflowStrategy.WRAPPING,
    OverflowStrategy.THROWING, OverflowStrategy.SATURATING, OverflowStrategy.OVERFLOW_STRATEGY_END
]

public struct ArenaOperands {
    let expr: ArenaExpr
    let start: Int64
    let size: Int64

    init(expr: ArenaExpr, start: Int64) {
        this.expr = expr
        this.start = start
        size = expr.FirstSuccessor() - start
    }

    func isEmpty(): Bool { size == 0 }
    operator func [](index: Int64): ArenaVal { expr.Operand(start + index) }
}

public struct ArenaExpr <: Equatable<ArenaExpr> {
    let state: ArenaEmitState
    let id: ExprId

    init(state: ArenaEmitState, id: ExprId) {
        this.state = state
        this.id = id
    }

    public operator func ==(other: ArenaExpr): Bool { id == other.id && refEq(state, other.state) }
    func Kind(): ExprKind { ArenaExprKind(state.reader.ReadExpr(id).kind) }
    func MajorKind(): ExprMajorKind { ExprKindMajor(Kind()) }
    func OperandCount(): Int64 { Int64(state.reader.OperandCount(id)) }
    func FirstSuccessor(): Int64 { Int64(state.reader.FirstSuccessor(id)) }
    func Operand(index: Int64): ArenaVal { state.ValueAt(state.reader.Operand(id, UInt32(index))) }
    func Successor(index: Int64): BlockId { state.reader.ReadValue(Operand(FirstSuccessor() + index).id).meta }
    func Result(): Option<ArenaVal> {
        let value = state.reader.ReadExpr(id).result
        if (value == ARENA_INVALID_ID) { return None }
        return state.ValueAt(value)
    }
    func ResultType(): Option<ArenaTypeRef> { (Result() ?? return None).GetType() }
    public func Attrs(): (UInt64, UInt64) { state.reader.ExprAttributes(id) }
    func ParentBlock(): BlockId { state.reader.ReadLink(id).parent }
    public func Prev(): ExprId { state.reader.ReadLink(id).prev }
    func Next(): ExprId { state.reader.ReadLink(id).next }
    func PayloadWord(index: UInt32): UInt64 { state.reader.WordAt(state.reader.Payload(id), index) }
    func TypeArg(index: UInt32): ArenaTypeRef { state.symbols.TypeAt(UInt32(PayloadWord(index))) }
    func TypesSpan(index: UInt32): ArenaSpan { ArenaSpan.Unpack(PayloadWord(index)) }
    func IndexPath(start!: UInt32 = 0): ArrayList<UInt64> {
        let span = state.reader.Payload(id)
        let path = ArrayList<UInt64>(Int64(span.len - start))
        for (i in start..span.len) { path.add(state.reader.WordAt(span, i)) }
        return path
    }
    func NamePath(): ArrayList<String> {
        let span = TypesSpan(0)
        let path = ArrayList<String>(Int64(span.len))
        for (i in 0..span.len) { path.add(ArenaCodeGenString(state.reader, state.reader.IdAt(span, i))) }
        return path
    }
    func GetDebugLocation(): DebugLocation { state.Location(state.reader.ReadExpr(id).packedLoc) }
    func TopLevelFunc(): ArenaFunction { state.function }
    func Annotation(kind: UInt8): Option<UInt64> {
        let span = state.reader.ExprAnnotations(id)
        for (i in 0..span.len) {
            let annotation = state.reader.ReadAnnotation(span, i)
            if (annotation.kind == kind && annotation.present) { return annotation.bits }
        }
        return None
    }
    func OfKind(expected: ExprKind): Option<ArenaExpr> { if (Kind() == expected) { Some(this) } else { None } }
    func IsApply(): Bool { Kind() == ExprKind.APPLY || Kind() == ExprKind.TRY_APPLY }
    func IsInvoke(): Bool { Kind() == ExprKind.INVOKE || Kind() == ExprKind.TRY_INVOKE }
    func IsInvokeStatic(): Bool { Kind() == ExprKind.INVOKESTATIC || Kind() == ExprKind.TRY_INVOKESTATIC }
    func IsCall(): Bool { IsApply() || IsInvoke() || IsInvokeStatic() }
    func WarningLocation(): DebugLocation { state.Location(Annotation(3) ?? 0) }
    func DebugName(): String { ArenaCodeGenString(state.reader, UInt32(PayloadWord(0))) }
    func IsTryBinary(): Bool {
        let kind = ExprKindIndex(Kind())
        return kind >= ExprKindIndex(ExprKind.TRY_ADD) && kind <= ExprKindIndex(ExprKind.TRY_RSHIFT)
    }
    func GetOpKind(): ExprKind { PlainExprKind(Kind()) }
    func IsConstantNull(): Bool { Kind() == ExprKind.CONSTANT && Operand(0).ConstSlot().kind == 0 }
    func IsBoolLit(): Bool { Operand(0).ConstSlot().kind == 1 }
    func IsIntLit(): Bool { Operand(0).ConstSlot().kind == 2 }
    func IsFloatLit(): Bool { Operand(0).ConstSlot().kind == 3 }
    func IsRuneLit(): Bool { Operand(0).ConstSlot().kind == 4 }
    func IsSignedIntLit(): Bool { IsIntLit() && (Operand(0).GetType().getOrThrow()).IsSigned() }
    func IsUnSignedIntLit(): Bool { IsIntLit() && !IsSignedIntLit() }
    func GetSignedIntLitVal(): Int64 { ArenaSignedBits(Operand(0).ConstSlot().bits) }
    func GetUnsignedIntLitVal(): UInt64 { Operand(0).ConstSlot().bits }
    func GetBoolLitVal(): Bool { Operand(0).ConstSlot().bits != 0 }
    func GetFloatLitVal(): Float64 { Float64.fromBits(Operand(0).ConstSlot().bits) }
    func GetRuneLitVal(): Rune { Rune(UInt32(Operand(0).ConstSlot().bits)) }
    func GetSpawnArg(): Option<ArenaVal> { if (FirstSuccessor() > 1) { Some(Operand(1)) } else { None } }
    func AsNumericCast(): Option<ArenaExpr> {
        if (Kind() == ExprKind.NUMERIC_CAST || Kind() == ExprKind.TRY_NUMERIC_CAST) { Some(this) } else { None }
    }
    func AsTypeCast(): Option<ArenaExpr> {
        match (Kind()) {
            case ExprKind.CLASS_STATIC_CAST | ExprKind.NUMERIC_CAST | ExprKind.TRY_NUMERIC_CAST | ExprKind.BOX | ExprKind.UNBOX_TO_VALUE |
                ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE | ExprKind.UNBOX_TO_REF => Some(this)
            case _ => None
        }
    }
    func AsAllocation(): Option<ArenaExpr> {
        if (Kind() == ExprKind.ALLOCATE || Kind() == ExprKind.TRY_ALLOCATE) { Some(this) } else { None }
    }
    func AsInvoke(): Option<ArenaExpr> {
        if (IsInvoke()) { Some(this) } else { None }
    }
    func AsCall(): Option<ArenaExpr> {
        if (IsCall()) { Some(this) } else { None }
    }
    func GetArgs(): ArenaOperands {
        return Operands(if (IsApply() || IsInvoke()) { 1 } else if (IsInvokeStatic()) { 2 } else { 0 })
    }
    func Operands(start: Int64): ArenaOperands { ArenaOperands(this, start) }
    func GetInstantiatedTypeArgs(): ArrayList<ArenaTypeRef> {
        let span = TypesSpan(0)
        let types = ArrayList<ArenaTypeRef>(Int64(span.len))
        for (i in 0..span.len) { types.add(state.symbols.TypeAt(state.reader.IdAt(span, i))) }
        return types
    }
    func GetThisType(fromObj!: Bool = true): Option<ArenaTypeRef> {
        if (fromObj && IsInvoke()) { return Operand(1).GetType() }
        return state.symbols.OptionalType(UInt32(PayloadWord(1)))
    }
    func GetMethodType(): ArenaTypeRef { Operand(0).AsFunction().getOrThrow().GetFuncType().getOrThrow() }
    func GetMethodName(): String {
        let name = Operand(0).AsFunction().getOrThrow().GetSrcCodeIdentifier()
        let strategy = arenaOverflowStrategies[Int64(PayloadWord(2))]
        return if (strategy == OverflowStrategy.NA) { name } else { OverflowStrategyPrefix(strategy) + name }
    }
    func InvokeMethodOffset(): UInt64 {
        if (PayloadWord(3) != 0) { return PayloadWord(4) }
        return state.symbols.VirtualMethodOffset(Operand(0).AsFunction().getOrThrow(), GetMethodName())
    }
    func GetThisParam(): Option<ArenaVal> {
        if (IsInvoke()) { return Operand(1) }
        if (IsApply() && IsCalleeMethod() && !IsCalleeStatic()) { return Operand(1) }
        return None
    }
    func IsCalleeMethod(): Bool {
        if (!IsApply()) { return true }
        return (Operand(0).AsFunction() ?? return false).IsMemberFunc()
    }
    func IsCalleeStatic(): Bool { IsInvokeStatic() || (IsApply() && Operand(0).TestAttr(Attribute.STATIC)) }
    func IsCalleeStructInstanceMethod(): Bool {
        if (!IsApply() || !IsCalleeMethod() || IsCalleeStatic()) { return false }
        return (Operand(0).AsFunction().getOrThrow().GetOuterDeclaredOrExtendedDef() ?? return false).IsStruct()
    }
    func IsCalleeStructMutOrCtorMethod(): Bool {
        return IsCalleeStructInstanceMethod() && (Operand(0).TestAttr(Attribute.MUT) ||
            Operand(0).AsFunction().getOrThrow().IsConstructor())
    }
    func GetOuterType(builder: ArenaCGDeclarations): ArenaTypeRef {
        var receiver = GetThisType(fromObj: false)
        if (!IsApply()) {
            let ty = receiver.getOrThrow().StripAllRefs()
            if (ty.IsAutoEnv()) { return ty }
            receiver = if (ty.IsThis()) { state.function.GetParentCustomTypeDef().getOrThrow().GetType() }
                else { Some(ty) }
        }
        return ArenaInstParentType(Operand(0).AsFunction().getOrThrow(), GetArgs(), receiver, builder).getOrThrow()
    }
    public func IsSuperCall(): Bool { Kind() == ExprKind.APPLY && PayloadWord(2) != 0 }
    func GetIntrinsicKind(): IntrinsicKind { ArenaIntrinsicKind(UInt16(PayloadWord(1))) }
    func GetOverflowStrategy(): OverflowStrategy { arenaOverflowStrategies[Int64(PayloadWord(0))] }
    func GetExecuteClosure(): Option<ArenaFunction> {
        let fn = UInt32(PayloadWord(0))
        if (fn == ARENA_INVALID_ID) { return None }
        return state.symbols.FunctionReference(fn, UInt32(PayloadWord(1)))
    }
}
