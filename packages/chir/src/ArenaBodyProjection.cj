package cjcj::chir

import cjcj::utils.OverflowStrategy
import std.collection.*

// Native CHIR callbacks operate on mutable objects. Project their bodies from
// validated arena rows, with all value identities reserved before linking uses.
class ColdBodyProjection {
    private let projection: ColdDeclarationProjection
    private let body: ChirFuncArena
    private let fn: Function
    private let groups = HashMap<GroupId, BlockGroup>()
    private let blocks = HashMap<BlockId, Block>()
    private let values = HashMap<ValId, Value>()
    private let lambdas = HashMap<ExprId, Lambda>()
    private let allocations = HashMap<Int64, ArrayList<Base>>()

    init(projection: ColdDeclarationProjection, body: ChirFuncArena, fn: Function) {
        this.projection = projection
        this.body = body
        this.fn = fn
    }

    func Run(): Unit {
        let root = body.RootGroup()
        for (id in 0..body.GroupCount()) {
            let row = body.ReadGroup(id)
            let group = BlockGroup(Name(row.value))
            groups[id] = group
            values[row.value] = group
            allocations[group.nodeId] = ArrayList<Base>()
            FillValue(row.value, group)
            if (id == root) { fn.InitBody(group) }
            for (blockId in ArenaGroupBlocks(body, id)) {
                let blockRow = body.ReadBlock(blockId)
                let block = Block(Name(blockRow.value), None)
                group.AddBlock(block)
                blocks[blockId] = block
                values[blockRow.value] = block
                allocations[group.nodeId].add(block)
                FillValue(blockRow.value, block)
                if ((blockRow.flags & ARENA_LANDING_PAD) != 0) {
                    let catches = body.CatchTypes(blockId)
                    block.SetExceptions(ArrayList<ClassType>(Int64(catches.len), { i =>
                        (projection.Ty(body.IdAt(catches, UInt32(i))) as ClassType).getOrThrow()
                    }))
                }
            }
            group.SetEntryBlock(blocks.get(row.entry))
        }

        let rootRow = body.ReadGroup(root)
        let params = ArenaOptParameters(body, rootRow)
        for (i in 0..params.size) { values[params[i]] = fn.GetParam(i) }
        if (rootRow.returnValue != ARENA_INVALID_ID) { fn.SetReturnValue(Local(rootRow.returnValue)) }
        for (id in 0..body.GroupCount()) {
            for (blockId in ArenaGroupBlocks(body, id)) {
                let block = blocks[blockId]
                var exprId = body.ReadBlock(blockId).firstExpr
                while (exprId != ARENA_INVALID_ID) {
                    let expr = ExpressionAt(exprId, block)
                    let row = body.ReadExpr(exprId)
                    expr.SetDebugLocation(body.DecodeLocation(row.packedLoc))
                    let (low, high) = body.ExprAttributes(exprId)
                    expr.SetAttrBits(AttributeInfoBits(low, hi: high))
                    FillAnnotations(expr, body.ExprAnnotations(exprId))
                    let owned = allocations[groups[id].nodeId]
                    owned.add(expr)
                    if (row.result != ARENA_INVALID_ID) {
                        let result = Local(row.result)
                        result.SetExpr(expr)
                        owned.add(result)
                    }
                    expr.ConnectOperandsAndGroups()
                    block.AppendExpression(expr)
                    exprId = body.ReadLink(exprId).next
                }
            }
        }
        let metadata = projection.arena.wireMetadata
        let prefix = UInt64(body.FunctionId()) << 32
        for ((id, block) in blocks) {
            if (let Some(order) <- metadata.predecessorOrder.get(prefix | UInt64(id))) {
                block.ClearPredecessorsOnly()
                for (pred in order) { block.AppendPredecessorOnly(blocks[pred]) }
            }
        }
        for ((id, lambda) in lambdas) {
            let payload = body.Payload(id)
            let host = UInt32(body.WordAt(payload, 5))
            let generic = UInt32(body.WordAt(payload, 6))
            if (host != ARENA_INVALID_ID) { lambda.SetParamDftValHostParam((ValueAt(host) as Parameter).getOrThrow()) }
            if (generic != ARENA_INVALID_ID) { lambda.SetGenericDecl(lambdas[generic]) }
        }
        projection.context.MergeAllocatedPtrInFuncOrLambdaOwned(allocations)
    }

    private func Name(id: ValId): String {
        let (name, _) = body.ValueNames(id)
        return projection.Name(name)
    }

    private func FillAnnotations(base: Base, span: ArenaSpan): Unit {
        for (i in 0..span.len) {
            projection.SetAnnotation(base, body.ReadAnnotation(span, i), { loc => body.DecodeLocation(loc) },
                { ids, j => body.IdAt(ids, j) })
        }
    }

    private func FillValue(id: ValId, value: Value): Unit {
        let (low, high) = body.ValueAttributes(id)
        value.SetAttrBits(AttributeInfoBits(low, hi: high))
        value.SetDebugLocation(body.DecodeLocation(body.ValueLocation(id)))
        FillAnnotations(value, body.ValueAnnotations(id))
    }

    private func Local(id: ValId): LocalVar { (ValueAt(id) as LocalVar).getOrThrow() }

    private func ValueAt(id: ValId): Value {
        if (let Some(value) <- values.get(id)) { return value }
        let row = body.ReadValue(id)
        let (name, source) = body.ValueNames(id)
        let value: Value = match (ArenaValueTag(id)) {
            case tag where tag == ARENA_FUNCTION => projection.funcs[row.meta]
            case tag where tag == ARENA_GLOBAL => projection.globals[row.meta]
            case tag where tag == ARENA_LITERAL => projection.Literal(projection.types.ReadConstant(row.meta))
            case tag where tag == ARENA_LOCAL =>
                let local = LocalVar(projection.Ty(row.typeId), projection.Name(name), None)
                local.SetSrcCodeIdentifier(projection.Name(source))
                local.SetRetValue(row.meta == 1)
                FillValue(id, local)
                local
            case tag where tag == ARENA_PARAMETER =>
                let param = Parameter(projection.Ty(row.typeId), projection.Name(name), None)
                param.SetSrcCodeIdentifier(projection.Name(source))
                FillValue(id, param)
                let key = (UInt64(body.FunctionId()) << 32) | UInt64(id)
                let metadata = projection.arena.wireMetadata
                param.SetAnnoInfo(metadata.Anno(projection.types, metadata.params.get(key) ?? WireDeclExtra()))
                param
            case _ => throw IllegalArgumentException("unknown arena body value")
        }
        values[id] = value
        return value
    }

    private func ExpressionAt(id: ExprId, block: Block): Expression {
        let kind = ArenaKind(body, id)
        let count = body.FirstSuccessor(id)
        let args = { start: UInt32 => ArrayList<Value>(Int64(count - start), { i => ValueAt(body.Operand(id, start + UInt32(i))) }) }
        let arg = { i: UInt32 => ValueAt(body.Operand(id, i)) }
        let successor = { i: UInt32 => (arg(count + i) as Block).getOrThrow() }
        let payload = body.Payload(id)
        let word = { i: UInt32 => body.WordAt(payload, i) }
        let readType = { i: UInt32 => projection.Ty(UInt32(word(i))) }
        let indices = { => ArrayList<UInt64>(Int64(payload.len), { i => word(UInt32(i)) }) }
        let names = { =>
            let span = ArenaSpan.Unpack(word(0))
            ArrayList<String>(Int64(span.len), { i => projection.Name(body.IdAt(span, UInt32(i))) })
        }
        let typeArgs = { index: UInt32 =>
            let span = ArenaSpan.Unpack(word(index))
            ArrayList<Type>(Int64(span.len), { i => projection.Ty(body.IdAt(span, UInt32(i))) })
        }
        let call = { start: UInt32 =>
            let receiver = UInt32(word(1))
            FuncCallContext(args: args(start), instTypeArgs: typeArgs(0),
                thisType: if (receiver == ARENA_INVALID_ID) { None } else { Some(projection.Ty(receiver)) })
        }
        let parent = Some(block)
        return match (kind) {
            case ExprKind.ALLOCATE => Allocate(readType(0), parent)
            case ExprKind.TRY_ALLOCATE => TryAllocate(readType(0), successor(0), successor(1), parent)
            case ExprKind.LOAD => Load(arg(0), parent)
            case ExprKind.STORE => Store(arg(0), arg(1), parent)
            case ExprKind.CONSTANT => Constant((arg(0) as LiteralValue).getOrThrow(), parent)
            case ExprKind.GET_ELEMENT_REF => GetElementRef(arg(0), indices(), parent)
            case ExprKind.GET_ELEMENT_BY_NAME => GetElementByName(arg(0), names(), parent)
            case ExprKind.STORE_ELEMENT_REF => StoreElementRef(arg(0), arg(1), indices(), parent)
            case ExprKind.STORE_ELEMENT_BY_NAME => StoreElementByName(arg(0), arg(1), names(), parent)
            case ExprKind.FIELD => Field(arg(0), indices(), parent)
            case ExprKind.FIELD_BY_NAME => FieldByName(arg(0), names(), parent)
            case ExprKind.TUPLE => Tuple(args(0), parent)
            case ExprKind.CLASS_STATIC_CAST => ClassStaticCast(arg(0), parent)
            case ExprKind.NUMERIC_CAST => NumericCast(arg(0), parent, overflowStrategy: ProjectOverflow(word(0)))
            case ExprKind.TRY_NUMERIC_CAST => TryNumericCast(arg(0), successor(0), successor(1), parent)
            case ExprKind.BOX => Box(arg(0), parent)
            case ExprKind.UNBOX_TO_VALUE => UnBoxToValue(arg(0), parent)
            case ExprKind.UNBOX_TO_REF => UnBoxToRef(arg(0), parent)
            case ExprKind.CAST_TO_GENERIC => CastToGeneric(arg(0), parent)
            case ExprKind.CAST_TO_CONCRETE => CastToConcrete(arg(0), parent)
            case ExprKind.INSTANCEOF => InstanceOf(arg(0), readType(0), parent)
            case ExprKind.GET_RTTI => GetRTTI(arg(0), parent)
            case ExprKind.GET_RTTI_STATIC => GetRTTIStatic(readType(0), parent)
            case ExprKind.RAW_ARRAY_ALLOCATE => RawArrayAllocate(readType(0), arg(0), parent)
            case ExprKind.TRY_RAW_ARRAY_ALLOCATE => TryRawArrayAllocate(readType(0), arg(0), successor(0), successor(1), parent)
            case ExprKind.RAW_ARRAY_LITERAL_INIT => RawArrayLiteralInit(arg(0), args(1), parent)
            case ExprKind.RAW_ARRAY_INIT_BY_VALUE => RawArrayInitByValue(arg(0), arg(1), arg(2), parent)
            case ExprKind.VARRAY => `VArray`(args(0), parent)
            case ExprKind.VARRAY_BUILDER => VArrayBuilder(arg(0), arg(1), arg(2), parent)
            case ExprKind.GET_EXCEPTION => GetException(parent)
            case ExprKind.GET_INSTANTIATE_VALUE => GetInstantiateValue(arg(0), typeArgs(0), parent)
            case ExprKind.DEBUGEXPR => Debug(arg(0), projection.Name(UInt32(word(0))), parent)
            case ExprKind.GOTO => GoTo(successor(0), parent)
            case ExprKind.EXIT => Exit(if (count == 0) { None } else { Some(arg(0)) }, parent)
            case ExprKind.BRANCH =>
                let branch = Branch(arg(0), successor(0), successor(1), parent)
                branch.SetSourceExpr(CHIRSourceExprFromIndex(Int64(word(0))))
                branch
            case ExprKind.MULTIBRANCH =>
                let cases = ArrayList<UInt64>(Int64(payload.len) - 1, { i => word(UInt32(i) + 1) })
                let targets = ArrayList<Block>(cases.size, { i => successor(UInt32(i) + 1) })
                let branch = MultiBranch(arg(0), successor(0), cases, targets, parent)
                branch.SetSourceExpr(CHIRSourceExprFromIndex(Int64(word(0))))
                branch
            case ExprKind.RAISE_EXCEPTION =>
                if (body.OperandCount(id) == count) { RaiseException(arg(0), parent) }
                else { RaiseException(arg(0), successor(0), parent) }
            case ExprKind.START_REGION | ExprKind.END_REGION => Expression(kind, parent)
            case ExprKind.EXCLAVE =>
                let expr = Exclave(block)
                expr.ConnectOperandsAndGroups()
                expr.AppendBlockGroup(groups[body.IdAt(body.OwnedGroups(id), 0)])
                expr
            case ExprKind.APPLY =>
                let expr = Apply(arg(0), call(1), parent)
                if (word(2) != 0) { expr.SetSuperCall() }
                expr
            case ExprKind.TRY_APPLY => TryApply(arg(0), call(1), successor(0), successor(1), parent)
            case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
                let invoke = InvokeCallContext((arg(0) as Function).getOrThrow(), arg(1), call(2),
                    overflowStrategy: ProjectOverflow(word(2)))
                match (kind) {
                    case ExprKind.INVOKE => Invoke(invoke, parent)
                    case ExprKind.INVOKESTATIC => InvokeStatic(invoke, parent)
                    case ExprKind.TRY_INVOKE => TryInvoke(invoke, successor(0), successor(1), parent)
                    case _ => TryInvokeStatic(invoke, successor(0), successor(1), parent)
                }
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                let intrinsic = IntrisicCallContext(kind: ArenaIntrinsicKind(UInt16(word(1))), args: args(0),
                    instTypeArgs: typeArgs(0))
                if (kind == ExprKind.INTRINSIC) { Intrinsic(intrinsic, parent) }
                else { TryIntrinsic(intrinsic, successor(0), successor(1), parent) }
            case ExprKind.SPAWN | ExprKind.TRY_SPAWN =>
                let spawnExpr: SpawnBase = if (kind == ExprKind.SPAWN) {
                    if (count == 1) { Spawn(arg(0), parent) } else { Spawn(arg(0), arg(1), parent) }
                } else {
                    if (count == 1) { TrySpawn(arg(0), successor(0), successor(1), parent) }
                    else { TrySpawn(arg(0), arg(1), successor(0), successor(1), parent) }
                }
                if (let Some(closure) <- projection.funcs.get(UInt32(word(0)))) { spawnExpr.SetExecuteClosure(closure) }
                spawnExpr
            case ExprKind.LAMBDA => MakeLambda(id, args(0), typeArgs(4), parent)
            case ExprKind.TRY_NEG =>
                TryUnaryExpression(ToUnaryExprKind(kind), arg(0), successor(0), successor(1), parent,
                    overflowStrategy: ProjectOverflow(word(0)))
            case _ =>
                let opcode = ExprKindIndex(kind)
                if (opcode >= ExprKindIndex(ExprKind.TRY_ADD) && opcode <= ExprKindIndex(ExprKind.TRY_RSHIFT)) {
                    TryBinaryExpression(ToBinaryExprKind(kind), arg(0), arg(1), successor(0), successor(1), parent,
                        overflowStrategy: ProjectOverflow(word(0)))
                } else if (ExprKindMajor(kind) == ExprMajorKind.UNARY_EXPR) {
                    UnaryExpression(kind, arg(0), parent, overflowStrategy: ProjectOverflow(word(0)))
                } else if (ExprKindMajor(kind) == ExprMajorKind.BINARY_EXPR) {
                    BinaryExpression(kind, arg(0), arg(1), parent, overflowStrategy: ProjectOverflow(word(0)))
                } else {
                    throw IllegalArgumentException("cannot project arena expression " + ExprKindName(kind))
                }
        }
    }

    private func MakeLambda(id: ExprId, captures: ArrayList<Value>, args: ArrayList<Type>, parent: Option<Block>): Lambda {
        let span = body.Payload(id)
        let group = body.IdAt(body.OwnedGroups(id), 0)
        let signature = UInt32(body.WordAt(span, 0))
        let flags = body.WordAt(span, 3)
        let lambda = if (signature == ARENA_INVALID_ID) {
            Lambda(captures, groups[group], parent)
        } else {
            let generics = ArrayList<GenericType>(args.size, { i => (args[i] as GenericType).getOrThrow() })
            let result = Lambda(projection.Sig(signature), parent, isLocalFunc: (flags & 1) != 0,
                identifier: projection.Name(UInt32(body.WordAt(span, 1))),
                srcCodeIdentifier: projection.Name(UInt32(body.WordAt(span, 2))), genericTypeParams: generics)
            result.ConnectOperandsAndGroups()
            result.InitBody(groups[group])
            for (capture in captures) { result.AppendOperand(capture) }
            result
        }
        if ((flags & 2) != 0) { lambda.SetCompileTimeValue() }
        let row = body.ReadGroup(group)
        for (id in ArenaOptParameters(body, row)) {
            let param = (ValueAt(id) as Parameter).getOrThrow()
            lambda.AddParam(param)
            let helper = body.ParameterDefaultValue(id)
            if (helper != ARENA_INVALID_ID) { param.paramDftValFunc = ValueAt(helper) }
            allocations[groups[group].nodeId].add(param)
        }
        if (row.returnValue != ARENA_INVALID_ID) { lambda.SetReturnValue(Local(row.returnValue)) }
        lambdas[id] = lambda
        return lambda
    }
}

private func ProjectOverflow(value: UInt64): OverflowStrategy {
    [OverflowStrategy.NA, OverflowStrategy.CHECKED, OverflowStrategy.WRAPPING, OverflowStrategy.THROWING,
        OverflowStrategy.SATURATING][Int64(value)]
}
