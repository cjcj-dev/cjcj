package cjcj::codegen

import std.collection.ArrayList
import cjcj::chir.*
import cjcj::chir.Box as ArenaBox
import cjcj::chir.`VArray` as ArenaVArray
import cjcj::utils.OverflowStrategy

private let arenaBranchSources = [
    SourceExpr.IF_EXPR, SourceExpr.WHILE_EXPR, SourceExpr.DO_WHILE_EXPR, SourceExpr.MATCH_EXPR,
    SourceExpr.IF_LET_OR_WHILE_LET, SourceExpr.QUEST, SourceExpr.BINARY, SourceExpr.FOR_IN_EXPR,
    SourceExpr.MATCH_CASE, SourceExpr.OTHER
]

private let arenaOverflowStrategies = [
    OverflowStrategy.NA, OverflowStrategy.CHECKED, OverflowStrategy.WRAPPING,
    OverflowStrategy.THROWING, OverflowStrategy.SATURATING, OverflowStrategy.OVERFLOW_STRATEGY_END
]

// Decode the operand IDs once into the typed inputs used by the LLVM handlers.
private struct ArenaExpressionInput {
    let body: ArenaCodeGenBody
    let id: ExprId
    let parent: Option<Block>
    let kind: ExprKind
    let payload: ArenaSpan
    let firstSuccessor: UInt32

    init(body: ArenaCodeGenBody, id: ExprId, parent: Block) {
        this.body = body
        this.id = id
        this.parent = Some(parent)
        kind = ArenaExprKind(body.reader.ReadExpr(id).kind)
        payload = body.reader.Payload(id)
        firstSuccessor = body.reader.FirstSuccessor(id)
    }

    func Word(index: UInt32): UInt64 { body.reader.WordAt(payload, index) }

    func Operand(index: UInt32): Value { body.ValueAt(body.reader.Operand(id, index)) }

    func Args(start: UInt32): ArrayList<Value> {
        let result = ArrayList<Value>(Int64(firstSuccessor - start))
        for (i in Int64(start)..Int64(firstSuccessor)) { result.add(Operand(UInt32(i))) }
        return result
    }

    func Successor(index: UInt32): Block { Operand(firstSuccessor + index).AsBlock().getOrThrow() }

    func SuccessorCount(): UInt32 { body.reader.OperandCount(id) - firstSuccessor }

    func TypeArg(index: UInt32): Type { body.symbols.TypeAt(UInt32(Word(index))) }

    func Types(index: UInt32): ArrayList<Type> {
        let span = ArenaSpan.Unpack(Word(index))
        let result = ArrayList<Type>(Int64(span.len))
        for (i in 0..Int64(span.len)) { result.add(body.symbols.TypeAt(body.reader.IdAt(span, UInt32(i)))) }
        return result
    }

    func IndexPath(start!: UInt32 = 0): ArrayList<UInt64> {
        let result = ArrayList<UInt64>(Int64(payload.len - start))
        for (i in Int64(start)..Int64(payload.len)) { result.add(Word(UInt32(i))) }
        return result
    }

    func NamePath(): ArrayList<String> {
        let span = ArenaSpan.Unpack(Word(0))
        let result = ArrayList<String>(Int64(span.len))
        for (i in 0..Int64(span.len)) {
            result.add(ArenaCodeGenString(body.reader, body.reader.IdAt(span, UInt32(i))))
        }
        return result
    }

    func Call(start: UInt32): FuncCallContext {
        FuncCallContext(args: Args(start), instTypeArgs: Types(0), thisType: body.symbols.OptionalType(UInt32(Word(1))))
    }

    func InvokeContext(): InvokeCallContext {
        InvokeCallContext(Operand(0).AsFunction().getOrThrow(), Operand(1), Call(2),
            overflowStrategy: Overflow(index: 2))
    }

    func IntrinsicContext(): IntrisicCallContext {
        IntrisicCallContext(kind: ArenaIntrinsicKind(UInt16(Word(1))), args: Args(0), instTypeArgs: Types(0))
    }

    func Overflow(index!: UInt32 = 0): OverflowStrategy { arenaOverflowStrategies[Int64(Word(index))] }
}

func DecodeArenaCodeGenExpression(body: ArenaCodeGenBody, id: ExprId, block: Block): Expression {
    let input = ArenaExpressionInput(body, id, block)
    let expr = DecodeArenaOpcode(input)
    if (input.kind != ExprKind.LAMBDA) {
        let groups = body.reader.OwnedGroups(id)
        for (i in 0..Int64(groups.len)) { expr.AppendBlockGroup(body.GroupAt(body.reader.IdAt(groups, UInt32(i)))) }
    }
    expr.AppendAttributeInfo(DecodeArenaCodeGenAttributes(body.reader.ExprAttributes(id)))
    expr.SetDebugLocation(body.reader.DecodeLocation(body.reader.ReadExpr(id).packedLoc))
    ApplyArenaCodeGenAnnotations(expr, body.reader, body.reader.ExprAnnotations(id))
    // Some legacy constructors eagerly add reverse uses. Function-scoped
    // operands get their exact use order from the arena. Shared declarations
    // must never retain a projected use.
    if (input.kind == ExprKind.APPLY || input.kind == ExprKind.INVOKE || input.kind == ExprKind.INVOKESTATIC ||
        input.kind == ExprKind.RAW_ARRAY_LITERAL_INIT || input.kind == ExprKind.LAMBDA) {
        for (i in 0..Int64(input.firstSuccessor)) {
            let operand = input.Operand(UInt32(i))
            if (operand.IsGlobal()) { operand.RemoveUserOccurrenceOnly(expr) }
        }
    }
    return expr
}

private func DecodeArenaOpcode(input: ArenaExpressionInput): Expression {
    let kind = input.kind
    let parent = input.parent
    let operand = { i: UInt32 => input.Operand(i) }
    let successor = { i: UInt32 => input.Successor(i) }
    if (ExprKindMajor(kind) == ExprMajorKind.UNARY_EXPR) {
        return UnaryExpression(kind, operand(0), parent, overflowStrategy: input.Overflow())
    }
    if (ExprKindMajor(kind) == ExprMajorKind.BINARY_EXPR) {
        return BinaryExpression(kind, operand(0), operand(1), parent, overflowStrategy: input.Overflow())
    }
    return match (kind) {
        case ExprKind.TRY_NEG =>
            TryUnaryExpression(ToUnaryExprKind(kind), operand(0), successor(0), successor(1), parent,
                overflowStrategy: input.Overflow())
        case ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL | ExprKind.TRY_DIV | ExprKind.TRY_MOD |
            ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT =>
            TryBinaryExpression(ToBinaryExprKind(kind), operand(0), operand(1), successor(0), successor(1), parent,
                overflowStrategy: input.Overflow())
        case ExprKind.GOTO => GoTo(successor(0), parent)
        case ExprKind.BRANCH =>
            let branch = Branch(operand(0), successor(0), successor(1), parent)
            branch.SetSourceExpr(arenaBranchSources[Int64(input.Word(0))])
            branch
        case ExprKind.MULTIBRANCH =>
            let cases = ArrayList<Block>(Int64(input.SuccessorCount() - 1))
            for (i in 1..Int64(input.SuccessorCount())) { cases.add(successor(UInt32(i))) }
            let branch = MultiBranch(operand(0), successor(0), input.IndexPath(start: 1), cases, parent)
            branch.SetSourceExpr(arenaBranchSources[Int64(input.Word(0))])
            branch
        case ExprKind.EXIT => Exit(if (input.firstSuccessor == 0) { None } else { Some(operand(0)) }, parent)
        case ExprKind.RAISE_EXCEPTION =>
            if (input.firstSuccessor == 0) { Terminator(kind, parent) }
            else if (input.SuccessorCount() == 0) { RaiseException(operand(0), parent) }
            else { RaiseException(operand(0), successor(0), parent) }
        case ExprKind.TRY_APPLY => TryApply(operand(0), input.Call(1), successor(0), successor(1), parent)
        case ExprKind.APPLY =>
            let expr = Apply(operand(0), input.Call(1), parent)
            if (input.Word(2) != 0) { expr.SetSuperCall() }
            expr
        case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
            DecodeArenaInvoke(input)
        case ExprKind.INTRINSIC => Intrinsic(input.IntrinsicContext(), parent)
        case ExprKind.TRY_INTRINSIC => TryIntrinsic(input.IntrinsicContext(), successor(0), successor(1), parent)
        case ExprKind.SPAWN | ExprKind.TRY_SPAWN => DecodeArenaSpawn(input)
        case ExprKind.TRY_ALLOCATE => TryAllocate(input.TypeArg(0), successor(0), successor(1), parent)
        case ExprKind.ALLOCATE => Allocate(input.TypeArg(0), parent)
        case ExprKind.LOAD => Load(operand(0), parent)
        case ExprKind.STORE => Store(operand(0), operand(1), parent)
        case ExprKind.GET_ELEMENT_REF => GetElementRef(operand(0), input.IndexPath(), parent)
        case ExprKind.GET_ELEMENT_BY_NAME => GetElementByName(operand(0), input.NamePath(), parent)
        case ExprKind.STORE_ELEMENT_REF => StoreElementRef(operand(0), operand(1), input.IndexPath(), parent)
        case ExprKind.STORE_ELEMENT_BY_NAME => StoreElementByName(operand(0), operand(1), input.NamePath(), parent)
        case ExprKind.CONSTANT => Constant((operand(0) as LiteralValue).getOrThrow(), parent)
        case ExprKind.DEBUGEXPR => Debug(operand(0), ArenaCodeGenString(input.body.reader, UInt32(input.Word(0))), parent)
        case ExprKind.TUPLE => Tuple(input.Args(0), parent)
        case ExprKind.FIELD => Field(operand(0), input.IndexPath(), parent)
        case ExprKind.FIELD_BY_NAME => FieldByName(operand(0), input.NamePath(), parent)
        case ExprKind.INSTANCEOF => InstanceOf(operand(0), input.TypeArg(0), parent)
        case ExprKind.CLASS_STATIC_CAST => ClassStaticCast(operand(0), parent)
        case ExprKind.NUMERIC_CAST => NumericCast(operand(0), parent, overflowStrategy: input.Overflow())
        case ExprKind.TRY_NUMERIC_CAST =>
            TryNumericCast(operand(0), successor(0), successor(1), parent)
        case ExprKind.GET_EXCEPTION => GetException(parent)
        case ExprKind.RAW_ARRAY_ALLOCATE => RawArrayAllocate(input.TypeArg(0), operand(0), parent)
        case ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
            TryRawArrayAllocate(input.TypeArg(0), operand(0), successor(0), successor(1), parent)
        case ExprKind.RAW_ARRAY_LITERAL_INIT => RawArrayLiteralInit(operand(0), input.Args(1), parent)
        case ExprKind.RAW_ARRAY_INIT_BY_VALUE => RawArrayInitByValue(operand(0), operand(1), operand(2), parent)
        case ExprKind.VARRAY => ArenaVArray(input.Args(0), parent)
        case ExprKind.VARRAY_BUILDER => VArrayBuilder(operand(0), operand(1), operand(2), parent)
        case ExprKind.GET_INSTANTIATE_VALUE => GetInstantiateValue(operand(0), input.Types(0), parent)
        case ExprKind.BOX => ArenaBox(operand(0), parent)
        case ExprKind.UNBOX_TO_VALUE => UnBoxToValue(operand(0), parent)
        case ExprKind.CAST_TO_GENERIC => CastToGeneric(operand(0), parent)
        case ExprKind.CAST_TO_CONCRETE => CastToConcrete(operand(0), parent)
        case ExprKind.UNBOX_TO_REF => UnBoxToRef(operand(0), parent)
        case ExprKind.GET_RTTI => GetRTTI(operand(0), parent)
        case ExprKind.GET_RTTI_STATIC => GetRTTIStatic(input.TypeArg(0), parent)
        case ExprKind.FORIN_RANGE => ForInRange(operand(0), operand(1), parent)
        case ExprKind.FORIN_ITER => ForInIter(operand(0), operand(1), parent)
        case ExprKind.FORIN_CLOSED_RANGE => ForInClosedRange(operand(0), operand(1), parent)
        case ExprKind.LAMBDA => DecodeArenaLambda(input)
        case ExprKind.EXCLAVE => Exclave(parent.getOrThrow())
        case ExprKind.START_REGION | ExprKind.END_REGION => Expression(kind, parent)
        case _ => throw IllegalStateException("unexpected CHIR in CodeGen: " + ExprKindName(kind))
    }
}

private func DecodeArenaInvoke(input: ArenaExpressionInput): Expression {
    let context = input.InvokeContext()
    let kind = input.kind
    if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC) {
        let expr: DynamicDispatch = if (kind == ExprKind.INVOKE) { Invoke(context, input.parent) }
            else { InvokeStatic(context, input.parent) }
        if (input.Word(3) != 0) { expr.SetVirtualMethodOffset(input.Word(4)) }
        return expr
    }
    let normal = input.Successor(0)
    let unwind = input.Successor(1)
    let expr: DynamicDispatchWithException = if (kind == ExprKind.TRY_INVOKE) {
        TryInvoke(context, normal, unwind, input.parent)
    } else {
        TryInvokeStatic(context, normal, unwind, input.parent)
    }
    if (input.Word(3) != 0) { expr.SetVirtualMethodOffset(input.Word(4)) }
    return expr
}

private func DecodeArenaSpawn(input: ArenaExpressionInput): SpawnBase {
    let value = input.Operand(0)
    let parent = input.parent
    let hasArg = input.firstSuccessor > 1
    let expr: SpawnBase = if (input.kind == ExprKind.SPAWN) {
        if (hasArg) { Spawn(value, input.Operand(1), parent) } else { Spawn(value, parent) }
    } else {
        let normal = input.Successor(0)
        let unwind = input.Successor(1)
        if (hasArg) { TrySpawn(value, input.Operand(1), normal, unwind, parent) }
        else { TrySpawn(value, normal, unwind, parent) }
    }
    let fn = UInt32(input.Word(0))
    if (fn != ARENA_INVALID_ID) {
        expr.SetExecuteClosure(input.body.symbols.FunctionReference(fn, UInt32(input.Word(1))))
    }
    return expr
}

private func DecodeArenaLambda(input: ArenaExpressionInput): Lambda {
    let body = input.body
    let reader = body.reader
    let flags = input.Word(3)
    let groups = reader.OwnedGroups(input.id)
    let signature = UInt32(input.Word(0))
    let expr = if (signature != ARENA_INVALID_ID) {
        let types = ArrayList<GenericType>()
        for (ty in input.Types(4)) { types.add((ty as GenericType).getOrThrow()) }
        let lambda = Lambda((body.symbols.TypeAt(signature) as FuncType).getOrThrow(), input.parent,
            isLocalFunc: (flags & 1) != 0, identifier: ArenaCodeGenString(reader, UInt32(input.Word(1))),
            srcCodeIdentifier: ArenaCodeGenString(reader, UInt32(input.Word(2))), genericTypeParams: types)
        for (arg in input.Args(0)) { lambda.AppendOperand(arg) }
        if (groups.len != 0) { lambda.InitBody(body.GroupAt(reader.IdAt(groups, 0))) }
        lambda
    } else {
        Lambda(input.Args(0), body.GroupAt(reader.IdAt(groups, 0)), input.parent)
    }
    if ((flags & 2) != 0) { expr.SetCompileTimeValue() }
    let params = reader.LambdaParameters(input.id)
    for (i in 0..Int64(params.len)) {
        expr.AddParam(body.ValueAt(reader.IdAt(params, UInt32(i))).AsParameter().getOrThrow())
    }
    let ret = reader.LambdaReturnValue(input.id)
    if (ret != ARENA_INVALID_ID) { expr.SetReturnValue(body.ValueAt(ret).AsLocalVar().getOrThrow()) }
    return expr
}
