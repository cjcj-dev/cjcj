package cjcj::chir

import std.collection.*
import cjcj::utils.{CJC_ASSERT, OverflowStrategy, OverflowStrategyIndex}

public struct IrVal {
    public let id: ValId
    public let ty: Type

    public init(id: ValId, ty: Type) {
        this.id = id
        this.ty = ty
    }

    public func GetType(): Option<Type> { Some(ty) }
}

// Source-order numbering is body-local. Preparing this immutable table once at
// the declaration barrier makes the common IDs a pair of indexed reads.
private let arenaLocalNames = Array<String>(1024, { i => "%" + i.toString() })
private let arenaBlockNames = Array<String>(256, { i => "#" + i.toString() })

public class ArenaBodyNames {
    let owner: ChirTypeArena
    let locals: Array<StrId>
    let blocks: Array<StrId>

    public init(types: ChirTypeArena) {
        owner = types
        locals = arenaLocalNames.map({ name => types.strings.Intern(name) })
        blocks = arenaBlockNames.map({ name => types.strings.Intern(name) })
    }
}

public struct ArenaCallContext {
    public let args: Array<IrVal>
    public let instTypeArgs: Array<Type>
    public let thisType: Option<Type>

    public init(args!: Array<IrVal> = [], instTypeArgs!: Array<Type> = [], thisType!: Option<Type> = None) {
        this.args = args
        this.instTypeArgs = instTypeArgs
        this.thisType = thisType
    }
}

public struct ArenaInvokeContext {
    public let method: IrVal
    public let caller: IrVal
    public let call: ArenaCallContext
    public let overflow: OverflowStrategy
    public let offset: Option<UInt64>

    public init(method: IrVal, caller: IrVal, call: ArenaCallContext,
        overflow!: OverflowStrategy = OverflowStrategy.NA, offset!: Option<UInt64> = None) {
        this.method = method
        this.caller = caller
        this.call = call
        this.overflow = overflow
        this.offset = offset
    }
}

public class ArenaBodyBuilder {
    public let body: ChirFuncArena
    public let types: ChirTypeArena
    public let pool: ArenaLocalInternPool
    public let context: CHIRContext
    public var hasForIn = false
    public var inConstFunc = false
    public let maybeUnreachable = ArrayList<(BlockId, ExprId)>(0)
    private let forInSuccessors = ArrayList<(ExprId, BlockId)>(0)
    private let names: Option<ArenaBodyNames>
    private var nextLocal: Int64 = 0

    public init(body: ChirFuncArena, types: ChirTypeArena, pool: ArenaLocalInternPool, context: CHIRContext,
        names!: Option<ArenaBodyNames> = None) {
        ArenaRequire(refEq((body.Types() as ChirTypeArena).getOrThrow(), types) && refEq(pool.types, types), "body and pool must share type arena")
        if (let Some(table) <- names) { ArenaRequire(refEq(table.owner, types), "wrong arena name table") }
        this.body = body
        this.types = types
        this.pool = pool
        this.context = context
        this.names = names
    }

    private func NumberedValue(id: ValId, ty: ChirTypeId, attrs: UInt64, loc: UInt64, index: Int64): Unit {
        let local = ArenaValueTag(id) != ARENA_BLOCK
        let table = if (local) { arenaLocalNames } else { arenaBlockNames }
        if (index < table.size && let Some(ids) <- names) {
            body.SetValueMetadata(id, ty, attrs, 0, loc: loc)
            body.SetNumberedName(id, ids, UInt32(index))
            return
        }
        let text = if (index < table.size) { table[index] } else {
            (if (local) { "%" } else { "#" }) + index.toString()
        }
        body.SetValueMetadata(id, ty, attrs, 0, name: pool.InternString(text), loc: loc)
    }

    public func Encode(loc: DebugLocation): UInt64 {
        if (loc == INVALID_LOCATION) { return 0 }
        return body.EncodeLocationWithPath(loc, pool.InternString(loc.GetAbsPath()))
    }

    func Decode(packed: UInt64): DebugLocation { body.DecodeWorkerLocation(packed, pool) }

    public func CreateBlockGroup(): GroupId {
        let group = body.CreateGroup()
        body.SetValueMetadata(body.ReadGroup(group).value, ARENA_INVALID_ID, 0, 0,
            name: pool.InternString(group.toString()))
        return group
    }

    public func CreateBlock(group: GroupId): BlockId {
        let block = body.CreateBlock(group)
        NumberedValue(Target(block), ARENA_INVALID_ID, if (inConstFunc) { ArenaAttr(Attribute.CONST) } else { 0 },
            0, Int64(block))
        return block
    }

    private func NamedValue(tag: UInt8, ty: Type, meta: UInt32, attrs: UInt64, loc: UInt64): IrVal {
        let typeId = pool.ImportType(ty)
        let id = body.CreateValue(tag, typeId, meta: meta)
        NumberedValue(id, typeId, attrs, loc, nextLocal)
        nextLocal++
        return IrVal(id, ty)
    }

    public func CreateParameter(ty: Type, loc: DebugLocation, group: GroupId): IrVal {
        let ordinal = body.ReadGroup(group).paramLen
        let param = NamedValue(ARENA_PARAMETER, ty, ordinal, ArenaAttr(Attribute.READONLY), Encode(loc))
        body.AppendGroupParameter(group, param.id)
        return param
    }

    public func CreateParameter(ty: Type, loc: DebugLocation, lambda: IrVal): IrVal {
        CreateParameter(ty, loc, body.LambdaGroup(DefExpr(lambda)))
    }

    public func CreateLocalVar(ty: Type): IrVal { NamedValue(ARENA_LOCAL, ty, 0, 0, 0) }
    public func DefExpr(value: IrVal): ExprId { body.ReadValue(value.id).defExpr }
    public func UserCount(value: IrVal): UInt32 { body.ReadValue(value.id).userLen }
    public func UserAt(value: IrVal, i: UInt32): ExprId { body.User(value.id, i) }
    public func PredCount(block: BlockId): UInt32 { body.ReadBlock(block).predLen }
    public func PredAt(block: BlockId, i: UInt32): BlockId { body.Predecessor(block, i) }
    public func GroupBlockRange(group: GroupId): ArenaSpan {
        let row = body.ReadGroup(group)
        return ArenaSpan(start: row.blockStart, len: row.blockLen)
    }

    func HasPendingForInSuccessors(): Bool { !forInSuccessors.isEmpty() }

    public func IsBlockReachable(start: BlockId, dest: BlockId): Bool {
        let seen = HashSet<BlockId>([start])
        let queue = ArrayList<BlockId>([start])
        var i = 0i64
        while (i < queue.size) {
            let block = queue[i]
            i++
            if (block == dest) { return true }
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID) { continue }
            for (j in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let next = body.ReadValue(body.Operand(term, j)).meta
                if (seen.add(next)) { queue.add(next) }
            }
        }
        return false
    }

    public func FlattenForIn(): Unit {
        if (hasForIn) {
            ArenaFlatForIn().FlattenBody(body, pool.ImportType(context.GetBoolTy()), inConstFunc)
            for ((term, target) in forInSuccessors) {
                body.ReplaceOperand(term, body.OperandCount(term) - 1, Target(target))
            }
            forInSuccessors.clear()
            hasForIn = false
        }
    }

    public func InsertBefore(before: ExprId, expr: ExprId): Unit {
        body.MoveExpr(expr, body.ReadLink(before).parent, before: before)
    }

    public func InsertBefore(before: ExprId, kind: ExprKind, ty: Type, operands: Array<IrVal>,
        payload!: Array<UInt64> = []): IrVal {
        let value = CreateLocalVar(ty)
        let words = if (kind == ExprKind.LAMBDA && inConstFunc) {
            let copy = Array<UInt64>(payload.size, { i => payload[i] })
            copy[3] |= 2u64
            copy
        } else { payload }
        body.InsertBefore(before, kind, Ids(operands), result: value.id, payload: words)
        if (kind == ExprKind.FORIN_RANGE || kind == ExprKind.FORIN_ITER || kind == ExprKind.FORIN_CLOSED_RANGE) {
            hasForIn = true
        }
        return value
    }

    public func RemoveExpr(expr: ExprId): Unit { body.RemoveExpr(expr) }

    private func Ids(args: Array<IrVal>): Array<ValId> { args.map({ v => v.id }) }
    private func Target(block: BlockId): ValId { body.ReadBlock(block).value }
    private func TypeSpan(args: Array<Type>): UInt64 { body.StoreTypeIds(args.map({ ty => pool.ImportType(ty) })).Pack() }
    private func Names(path: Array<String>): Array<UInt64> {
        [body.StoreStringIds(path.map({ name => pool.InternString(name) })).Pack()]
    }
    private func StringOrAbsent(name: String): UInt64 {
        UInt64(if (name.isEmpty()) { ARENA_INVALID_ID } else { pool.InternString(name) })
    }

    private func Emit(kind: ExprKind, ty: Type, block: BlockId, args: Array<ValId>,
        words!: Array<UInt64> = []): IrVal {
        let value = CreateLocalVar(ty)
        body.AppendExpr(block, kind, args, result: value.id, payload: words)
        return value
    }

    func CastOrBox(value: IrVal, target: Type, parent: BlockId, loc: DebugLocation,
        needCheck!: Bool = true, before!: ExprId = ARENA_INVALID_ID): IrVal {
        return LowerCastOrBox(value, target, loc, { kind, ty, operand, at =>
            let words: Array<UInt64> = if (kind == ExprKind.NUMERIC_CAST) {
                [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))]
            } else { [] }
            let result = CreateLocalVar(ty)
            let expr = if (before == ARENA_INVALID_ID) {
                body.AppendExpr(parent, kind, [operand.id], result: result.id, payload: words, loc: Encode(at))
            } else {
                body.InsertBefore(before, kind, [operand.id], result: result.id, payload: words, loc: Encode(at))
            }
            if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.CLASS_STATIC_CAST) {
                body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_CAST,
                    if (needCheck) { 1u64 } else { 0u64 })])
            }
            result
        })
    }

    public func CreateConstant(ty: Type, literal: LiteralValue, parent: BlockId): IrVal {
        CreateConstant(ty, pool.ImportConstant(literal, ty), parent)
    }

    public func CreateConstant(ty: Type, constant: ConstId, parent: BlockId): IrVal {
        let value = body.CreateValue(ARENA_LITERAL, pool.ImportType(ty), meta: constant)
        return Emit(ExprKind.CONSTANT, ty, parent, [value])
    }

    func IsForIn(expr: ExprId): Bool {
        let kind = ArenaKind(body, expr)
        return kind == ExprKind.FORIN_RANGE || kind == ExprKind.FORIN_ITER || kind == ExprKind.FORIN_CLOSED_RANGE
    }

    private func FlattenedGroup(block: BlockId): GroupId {
        var group = body.ReadBlock(block).group
        var owner = body.ReadGroup(group).ownerExpr
        while (owner != ARENA_INVALID_ID && IsForIn(owner)) {
            group = body.ReadBlock(body.ReadLink(owner).parent).group
            owner = body.ReadGroup(group).ownerExpr
        }
        return group
    }

    // GOTO, handled RAISE_EXCEPTION and Try* all carry their non-local destination
    // in the last operand. ForIn groups disappear before the body is published.
    // Use a local successor until then and follow the terminator ID across block splits.
    private func AppendControlEdge(kind: ExprKind, parent: BlockId, args: Array<ValId>,
        result!: ValId = ARENA_INVALID_ID, words!: Array<UInt64> = []): ExprId {
        if (!hasForIn) { return body.AppendExpr(parent, kind, args, result: result, payload: words) }
        let target = body.ReadValue(args[args.size - 1]).meta
        if (body.ReadBlock(parent).group == body.ReadBlock(target).group) {
            return body.AppendExpr(parent, kind, args, result: result, payload: words)
        }
        ArenaRequire(FlattenedGroup(parent) == FlattenedGroup(target), "control flow leaves its function or region")
        args[args.size - 1] = Target(parent)
        let term = body.AppendExpr(parent, kind, args, result: result, payload: words)
        forInSuccessors.add((term, target))
        return term
    }

    public func CreateGoTo(target: BlockId, parent: BlockId): ExprId {
        AppendControlEdge(ExprKind.GOTO, parent, [Target(target)])
    }

    public func CreateBranch(cond: IrVal, yes: BlockId, no: BlockId, parent: BlockId,
        source!: SourceExpr = SourceExpr.OTHER): ExprId {
        body.AppendExpr(parent, ExprKind.BRANCH, [cond.id, Target(yes), Target(no)],
            payload: [UInt64(SourceExprIndex(source))])
    }

    public func CreateMultiBranch(cond: IrVal, fallback: BlockId, cases: Array<UInt64>, targets: Array<BlockId>,
        parent: BlockId, source!: SourceExpr = SourceExpr.OTHER): ExprId {
        ArenaRequire(cases.size == targets.size, "switch case/target count mismatch")
        return body.AppendExpr(parent, ExprKind.MULTIBRANCH, [cond.id, Target(fallback)].concat(targets.map({ b => Target(b) })),
            payload: [UInt64(SourceExprIndex(source))].concat(cases))
    }

    public func CreateExit(value: Option<IrVal>, parent: BlockId): ExprId {
        body.AppendExpr(parent, ExprKind.EXIT, if (let Some(v) <- value) { [v.id] } else { [] })
    }

    public func CreateRaiseException(value: IrVal, parent: BlockId): ExprId {
        body.AppendExpr(parent, ExprKind.RAISE_EXCEPTION, [value.id])
    }

    public func CreateRaiseException(value: IrVal, handler: BlockId, parent: BlockId): ExprId {
        AppendControlEdge(ExprKind.RAISE_EXCEPTION, parent, [value.id, Target(handler)])
    }

    public func CreateExclave(group: GroupId, parent: BlockId): ExprId {
        let expr = body.AppendExpr(parent, ExprKind.EXCLAVE, [])
        body.SetOwnedGroups(expr, [group])
        return expr
    }

    public func CreateLambda(ty: Type, signature: FuncType, group: GroupId, parent: BlockId,
        isLocalFunc!: Bool = false, identifier!: String = "", srcCodeIdentifier!: String = "",
        generics!: Array<Type> = [], hostParameter!: ValId = ARENA_INVALID_ID, genericDecl!: ExprId = ARENA_INVALID_ID): IrVal {
        let flags = (if (isLocalFunc) { 1u64 } else { 0u64 }) | (if (inConstFunc) { 2u64 } else { 0u64 })
        let lambda = Emit(ExprKind.LAMBDA, ty, parent, [], words: [UInt64(pool.ImportType(signature)),
            StringOrAbsent(identifier), StringOrAbsent(srcCodeIdentifier), flags, TypeSpan(generics),
            UInt64(hostParameter), UInt64(genericDecl)])
        body.SetOwnedGroups(DefExpr(lambda), [group])
        return lambda
    }

    private func ForIn(kind: ExprKind, ty: Type, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ArenaRequire(groups.size == 3, "for-in requires three block groups")
        let value = Emit(kind, ty, parent, [induction.id, cond.id])
        body.SetOwnedGroups(DefExpr(value), groups)
        hasForIn = true
        return value
    }

    private func Receiver(call: ArenaCallContext): UInt64 {
        if (let Some(ty) <- call.thisType) { return UInt64(pool.ImportType(ty)) }
        return UInt64(ARENA_INVALID_ID)
    }

    private func DispatchWords(ctx: ArenaInvokeContext): Array<UInt64> {
        [TypeSpan(ctx.call.instTypeArgs), Receiver(ctx.call), UInt64(OverflowStrategyIndex(ctx.overflow)),
            if (ctx.offset.isSome()) { 1u64 } else { 0u64 }, ctx.offset ?? 0u64]
    }

    public func CreateLoad(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.LOAD, ty, parent, [value.id])
    }

    public func CreateGetRTTI(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.GET_RTTI, ty, parent, [value.id])
    }

    public func CreateClassStaticCast(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CLASS_STATIC_CAST, ty, parent, [value.id])
    }

    public func CreateBox(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.BOX, ty, parent, [value.id])
    }

    public func CreateUnBoxToValue(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.UNBOX_TO_VALUE, ty, parent, [value.id])
    }

    public func CreateUnBoxToRef(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.UNBOX_TO_REF, ty, parent, [value.id])
    }

    public func CreateCastToGeneric(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CAST_TO_GENERIC, ty, parent, [value.id])
    }

    public func CreateCastToConcrete(ty: Type, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CAST_TO_CONCRETE, ty, parent, [value.id])
    }

    public func CreateStore(value: IrVal, location: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.STORE, context.GetUnitTy(), parent, [value.id, location.id])
    }

    public func CreateGetException(ty: Type, parent: BlockId): IrVal {
        Emit(ExprKind.GET_EXCEPTION, ty, parent, [])
    }

    public func CreateGetRTTIStatic(ty: Type, target: Type, parent: BlockId): IrVal {
        Emit(ExprKind.GET_RTTI_STATIC, ty, parent, [],
            words: [UInt64(pool.ImportType(target))])
    }

    public func CreateInstanceOf(ty: Type, value: IrVal, target: Type, parent: BlockId): IrVal {
        Emit(ExprKind.INSTANCEOF, ty, parent, [value.id],
            words: [UInt64(pool.ImportType(target))])
    }

    public func CreateTuple(ty: Type, values: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.TUPLE, ty, parent, Ids(values))
    }

    public func CreateVArray(ty: Type, values: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.VARRAY, ty, parent, Ids(values))
    }

    public func CreateRawArrayLiteralInit(ty: Type, rawArray: IrVal, elements: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_LITERAL_INIT, ty, parent, [rawArray.id].concat(Ids(elements)))
    }

    public func CreateRawArrayInitByValue(ty: Type, rawArray: IrVal, size: IrVal, value: IrVal,
        parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_INIT_BY_VALUE, ty, parent, [rawArray.id, size.id, value.id])
    }

    public func CreateVArrayBuilder(ty: Type, size: IrVal, item: IrVal, initFunc: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.VARRAY_BUILDER, ty, parent, [size.id, item.id, initFunc.id])
    }

    public func CreateGetInstantiateValue(ty: Type, value: IrVal, inst: Array<Type>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_INSTANTIATE_VALUE, ty, parent, [value.id],
            words: [TypeSpan(inst)])
    }

    public func CreateDebug(ty: Type, value: IrVal, name: String, parent: BlockId): IrVal {
        Emit(ExprKind.DEBUGEXPR, ty, parent, [value.id],
            words: [StringOrAbsent(name)])
    }

    public func CreateField(ty: Type, value: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.FIELD, ty, parent, [value.id],
            words: path)
    }

    public func CreateGetElementRef(ty: Type, value: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_ELEMENT_REF, ty, parent, [value.id],
            words: path)
    }

    public func CreateStoreElementRef(value: IrVal, dest: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.STORE_ELEMENT_REF, context.GetUnitTy(), parent, [value.id, dest.id],
            words: path)
    }

    public func CreateFieldByName(ty: Type, value: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.FIELD_BY_NAME, ty, parent, [value.id],
            words: Names(path))
    }

    public func CreateGetElementByName(ty: Type, value: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_ELEMENT_BY_NAME, ty, parent, [value.id],
            words: Names(path))
    }

    public func CreateStoreElementByName(value: IrVal, dest: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.STORE_ELEMENT_BY_NAME, context.GetUnitTy(), parent, [value.id, dest.id],
            words: Names(path))
    }

    public func CreateForInRange(ty: Type, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_RANGE, ty, induction, cond, groups, parent)
    }

    public func CreateForInIter(ty: Type, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_ITER, ty, induction, cond, groups, parent)
    }

    public func CreateForInClosedRange(ty: Type, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_CLOSED_RANGE, ty, induction, cond, groups, parent)
    }

    public func CreateAllocate(ty: Type, allocated: Type, parent: BlockId): IrVal {
        Emit(ExprKind.ALLOCATE, ty, parent, [],
            words: [UInt64(pool.ImportType(allocated))])
    }

    public func CreateRawArrayAllocate(ty: Type, element: Type, size: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_ALLOCATE, ty, parent, [size.id],
            words: [UInt64(pool.ImportType(element))])
    }

    public func CreateApply(ty: Type, callee: IrVal, call: ArenaCallContext, parent: BlockId,
        superCall!: Bool = false): IrVal {
        Emit(ExprKind.APPLY, ty, parent, [callee.id].concat(Ids(call.args)),
            words: [TypeSpan(call.instTypeArgs), Receiver(call), if (superCall) { 1u64 } else { 0u64 }])
    }

    public func CreateInvoke(ty: Type, ctx: ArenaInvokeContext, parent: BlockId): IrVal {
        Emit(ExprKind.INVOKE, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)),
            words: DispatchWords(ctx))
    }

    public func CreateInvokeStatic(ty: Type, ctx: ArenaInvokeContext, parent: BlockId): IrVal {
        Emit(ExprKind.INVOKESTATIC, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)),
            words: DispatchWords(ctx))
    }

    public func CreateIntrinsic(ty: Type, kind: IntrinsicKind, args: Array<IrVal>, inst: Array<Type>,
        parent: BlockId): IrVal {
        Emit(ExprKind.INTRINSIC, ty, parent, Ids(args),
            words: [TypeSpan(inst), UInt64(ArenaIntrinsicOrdinal(kind))])
    }

    private func SpawnWords(closure: Option<Function>): Array<UInt64> {
        if (let Some(fn) <- closure) { return [UInt64(pool.LookupFunction(fn)), StringOrAbsent(fn.GetIdentifier())] }
        return [UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)]
    }

    public func CreateSpawn(ty: Type, value: IrVal, parent: BlockId,
        closure!: Option<Function> = None): IrVal {
        Emit(ExprKind.SPAWN, ty, parent, [value.id],
            words: SpawnWords(closure))
    }

    public func CreateSpawn(ty: Type, value: IrVal, arg: IrVal, parent: BlockId,
        closure!: Option<Function> = None): IrVal {
        Emit(ExprKind.SPAWN, ty, parent, [value.id, arg.id],
            words: SpawnWords(closure))
    }

    public func CreateUnaryExpression(kind: ExprKind, ty: Type, operand: IrVal,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ToExprKind(ToUnaryExprKind(kind), false), ty, parent, [operand.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateBinaryExpression(kind: ExprKind, ty: Type, left: IrVal, right: IrVal,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ToExprKind(ToBinaryExprKind(kind), false), ty, parent, [left.id, right.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateNumericCast(ty: Type, value: IrVal, parent: BlockId,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ExprKind.NUMERIC_CAST, ty, parent, [value.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    private func EmitTry(kind: ExprKind, ty: Type, parent: BlockId, args: Array<ValId>,
        words!: Array<UInt64>): IrVal {
        let value = CreateLocalVar(ty)
        AppendControlEdge(kind, parent, args, result: value.id, words: words)
        return value
    }

    public func CreateTryAllocate(ty: Type, allocated: Type, success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_ALLOCATE, ty, parent, [Target(success), Target(error)],
            words: [UInt64(pool.ImportType(allocated))])
    }

    public func CreateTryRawArrayAllocate(ty: Type, element: Type, size: IrVal, success: BlockId,
        error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_RAW_ARRAY_ALLOCATE, ty, parent, [size.id, Target(success), Target(error)],
            words: [UInt64(pool.ImportType(element))])
    }

    public func CreateTryApply(ty: Type, callee: IrVal, call: ArenaCallContext, success: BlockId,
        error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_APPLY, ty, parent, [callee.id].concat(Ids(call.args)).concat([Target(success), Target(error)]),
            words: [TypeSpan(call.instTypeArgs), Receiver(call), 0u64])
    }

    public func CreateTryInvoke(ty: Type, ctx: ArenaInvokeContext, success: BlockId, error: BlockId,
        parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INVOKE, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)).concat([Target(success), Target(error)]),
            words: DispatchWords(ctx))
    }

    public func CreateTryInvokeStatic(ty: Type, ctx: ArenaInvokeContext, success: BlockId, error: BlockId,
        parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INVOKESTATIC, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)).concat([Target(success), Target(error)]),
            words: DispatchWords(ctx))
    }

    public func CreateTryIntrinsic(ty: Type, kind: IntrinsicKind, args: Array<IrVal>, inst: Array<Type>,
        success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INTRINSIC, ty, parent, Ids(args).concat([Target(success), Target(error)]),
            words: [TypeSpan(inst), UInt64(ArenaIntrinsicOrdinal(kind))])
    }

    public func CreateTrySpawn(ty: Type, value: IrVal, success: BlockId, error: BlockId, parent: BlockId,
        closure!: Option<Function> = None): IrVal {
        EmitTry(ExprKind.TRY_SPAWN, ty, parent, [value.id, Target(success), Target(error)],
            words: SpawnWords(closure))
    }

    public func CreateTrySpawn(ty: Type, value: IrVal, arg: IrVal, success: BlockId, error: BlockId,
        parent: BlockId,
        closure!: Option<Function> = None): IrVal {
        EmitTry(ExprKind.TRY_SPAWN, ty, parent, [value.id, arg.id, Target(success), Target(error)],
            words: SpawnWords(closure))
    }

    public func CreateTryUnaryExpression(ty: Type, kind: ExprKind, operand: IrVal, success: BlockId, error: BlockId,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        EmitTry(ToExprKind(ToUnaryExprKind(kind), true), ty, parent, [operand.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateTryBinaryExpression(ty: Type, kind: ExprKind, left: IrVal, right: IrVal,
        success: BlockId, error: BlockId,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        EmitTry(ToExprKind(ToBinaryExprKind(kind), true), ty, parent, [left.id, right.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateTryNumericCast(ty: Type, value: IrVal, success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_NUMERIC_CAST, ty, parent, [value.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
    }
}

public func ArenaTypeCastOrBoxIfNeeded(value: IrVal, expected: Type, builder: ArenaBodyBuilder, parent: BlockId,
    needCheck!: Bool = true): IrVal {
    ArenaTypeCastOrBoxIfNeeded(value, expected, builder, parent, INVALID_LOCATION, needCheck: needCheck)
}

public func ArenaTypeCastOrBoxIfNeeded(value: IrVal, expected: Type, builder: ArenaBodyBuilder, parent: BlockId,
    loc: DebugLocation, needCheck!: Bool = true): IrVal {
    builder.CastOrBox(value, expected, parent, loc, needCheck: needCheck)
}

func HasGenericInNonFuncScope(ty: Type): Bool {
    let hasGenericInNonFuncScope = ArrayList<Bool>()
    hasGenericInNonFuncScope.add(false)
    ty.VisitTypeRecursively({ current: Type =>
        if (current.IsFunc()) {
            return false
        }
        if (current.IsGeneric()) {
            hasGenericInNonFuncScope[0] = true
        }
        return true
    })
    return hasGenericInNonFuncScope[0]
}

func LeftTypeIsBoxOfRightType(left: Type, right: Type): Bool {
    if (!left.IsRef()) {
        return false
    }
    let refTy = (left as RefType).getOrThrow()
    let boxType = (refTy.GetBaseType() as BoxType) ?? return false
    return right == boxType.GetBaseType()
}

private func LowerCastOrBox(value: IrVal, dst: Type, loc: DebugLocation,
    emit: (ExprKind, Type, IrVal, DebugLocation) -> IrVal): IrVal {
    let src = value.ty
    let srcBase = if (let Some(refTy) <- (src as RefType)) { refTy.GetBaseType() } else { src }
    let dstBase = if (let Some(refTy) <- (dst as RefType)) { refTy.GetBaseType() } else { dst }
    CJC_ASSERT(!srcBase.IsRef() && !dstBase.IsRef())
    if (srcBase.IsValueType() && dst.IsRef() && dstBase.IsReferenceType()) {
        let operand = if (src.IsRef()) { emit(ExprKind.LOAD, srcBase, value, loc) } else { value }
        return emit(ExprKind.BOX, dst, operand, loc)
    }
    if (src.IsRef() && srcBase.IsReferenceType() && dstBase.IsValueType()) {
        return emit(if (dst.IsRef()) { ExprKind.UNBOX_TO_REF } else { ExprKind.UNBOX_TO_VALUE }, dst, value, loc)
    }
    if (LeftTypeIsBoxOfRightType(src, dst)) { return emit(ExprKind.UNBOX_TO_VALUE, dst, value, loc) }
    if (LeftTypeIsBoxOfRightType(dst, src)) { return emit(ExprKind.BOX, dst, value, loc) }
    let enumRepresentation = (src.IsEnum() && (dst.IsTuple() || dst.IsUnsignedInteger())) ||
        ((src.IsTuple() || src.IsUnsignedInteger()) && dst.IsEnum())
    if (!enumRepresentation && !(src.IsStructArray() && dst.IsStructArray())) {
        let fromGeneric = HasGenericInNonFuncScope(src)
        let toGeneric = HasGenericInNonFuncScope(dst)
        if (toGeneric && !fromGeneric) { return emit(ExprKind.CAST_TO_GENERIC, dst, value, loc) }
        if (fromGeneric && !toGeneric) { return emit(ExprKind.CAST_TO_CONCRETE, dst, value, loc) }
    }
    if (src.IsNothing() || src == dst) { return value }
    let operand = if (src.IsRef() && src.StripAllRefs().IsGeneric()) {
        emit(ExprKind.LOAD, src.StripAllRefs(), value, INVALID_LOCATION)
    } else { value }
    let kind = if (src.IsNumeric() && dst.IsNumeric()) { ExprKind.NUMERIC_CAST } else { ExprKind.CLASS_STATIC_CAST }
    return emit(kind, dst, operand, loc)
}
