package cjcj::chir

import std.collection.*
import std.convert.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

public struct IrVal {
    public let id: ValId
    public let ty: ChirTypeId

    public init(id: ValId, ty: ChirTypeId) {
        this.id = id
        this.ty = ty
    }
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
    public let instTypeArgs: Array<ChirTypeId>
    public let thisType: Option<ChirTypeId>

    public init(args!: Array<IrVal> = [], instTypeArgs!: Array<ChirTypeId> = [], thisType!: Option<ChirTypeId> = None) {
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
    public var hasForIn = false
    public var inConstFunc = false
    public let maybeUnreachable = ArrayList<(BlockId, ExprId)>(0)
    private let forInSuccessors = ArrayList<(ExprId, BlockId)>(0)
    private let names: Option<ArenaBodyNames>
    private var nextLocal: Int64 = 0

    public init(body: ChirFuncArena, types: ChirTypeArena, pool: ArenaLocalInternPool,
        names!: Option<ArenaBodyNames> = None) {
        ArenaRequire(refEq((body.Types() as ChirTypeArena).getOrThrow(), types) && refEq(pool.types, types), "body and pool must share type arena")
        if (let Some(table) <- names) { ArenaRequire(refEq(table.owner, types), "wrong arena name table") }
        this.body = body
        this.types = types
        this.pool = pool
        this.names = names
        // A resumed initializer can contain sparse ordinals after editing or deserialization.
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let tag = ArenaValueTag(value)
            if (tag != ARENA_LOCAL && tag != ARENA_PARAMETER) { continue }
            let (name, _) = body.ValueNames(value)
            if (name == ARENA_INVALID_ID) { continue }
            let text = pool.ReadString(name)
            if (text.startsWith("%") && let Some(index) <- UInt32.tryParse(text[1..])) {
                nextLocal = max(nextLocal, Int64(index) + 1)
            }
        }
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

    private func NamedValue(tag: UInt8, ty: ChirTypeId, meta: UInt32, attrs: UInt64, loc: UInt64): IrVal {
        let id = body.CreateValue(tag, ty, meta: meta)
        NumberedValue(id, ty, attrs, loc, nextLocal)
        nextLocal++
        return IrVal(id, ty)
    }

    public func CreateParameter(ty: ChirTypeId, loc: DebugLocation, group: GroupId): IrVal {
        let ordinal = body.ReadGroup(group).paramLen
        let param = NamedValue(ARENA_PARAMETER, ty, ordinal, ArenaAttr(Attribute.READONLY), Encode(loc))
        body.AppendGroupParameter(group, param.id)
        return param
    }

    public func CreateParameter(ty: ChirTypeId, loc: DebugLocation, lambda: IrVal): IrVal {
        CreateParameter(ty, loc, body.LambdaGroup(DefExpr(lambda)))
    }

    public func CreateLocalVar(ty: ChirTypeId): IrVal { NamedValue(ARENA_LOCAL, ty, 0, 0, 0) }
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
            ArenaFlatForIn().FlattenBody(body, pool.GetBoolTy(), inConstFunc)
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

    public func InsertBefore(before: ExprId, kind: ExprKind, ty: ChirTypeId, operands: Array<IrVal>,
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
    private func TypeSpan(args: Array<ChirTypeId>): UInt64 { body.StoreTypeIds(args).Pack() }
    private func Names(path: Array<String>): Array<UInt64> {
        [body.StoreStringIds(path.map({ name => pool.InternString(name) })).Pack()]
    }
    private func StringOrAbsent(name: String): UInt64 {
        UInt64(if (name.isEmpty()) { ARENA_INVALID_ID } else { pool.InternString(name) })
    }

    private func Emit(kind: ExprKind, ty: ChirTypeId, block: BlockId, args: Array<ValId>,
        words!: Array<UInt64> = []): IrVal {
        let value = CreateLocalVar(ty)
        body.AppendExpr(block, kind, args, result: value.id, payload: words)
        return value
    }

    func CastOrBox(value: IrVal, target: ChirTypeId, parent: BlockId, loc: DebugLocation,
        needCheck!: Bool = true, before!: ExprId = ARENA_INVALID_ID): IrVal {
        let id = ArenaLowerCastOrBox(pool, value.id, value.ty, target, loc, { kind, ty, operand, at =>
            let words: Array<UInt64> = if (kind == ExprKind.NUMERIC_CAST) {
                [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))]
            } else { [] }
            let result = CreateLocalVar(ty)
            let expr = if (before == ARENA_INVALID_ID) {
                body.AppendExpr(parent, kind, [operand], result: result.id, payload: words, loc: Encode(at))
            } else {
                body.InsertBefore(before, kind, [operand], result: result.id, payload: words, loc: Encode(at))
            }
            if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.CLASS_STATIC_CAST) {
                body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_CAST,
                    if (needCheck) { 1u64 } else { 0u64 })])
            }
            result.id
        })
        return if (id == value.id) { value } else { IrVal(id, target) }
    }

    public func CreateIntConstant(ty: ChirTypeId, value: Int64, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternIntConstant(ty, value), parent)
    }

    public func CreateUIntConstant(ty: ChirTypeId, value: UInt64, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternUIntConstant(ty, value), parent)
    }

    public func CreateFloatConstant(ty: ChirTypeId, value: Float64, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternFloatConstant(ty, value), parent)
    }

    public func CreateBoolConstant(ty: ChirTypeId, value: Bool, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternBoolConstant(ty, value), parent)
    }

    public func CreateRuneConstant(ty: ChirTypeId, value: Rune, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternRuneConstant(ty, value), parent)
    }

    public func CreateStringConstant(ty: ChirTypeId, value: String, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternStringConstant(ty, value), parent)
    }

    public func CreateUnitConstant(ty: ChirTypeId, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternUnitConstant(ty), parent)
    }

    public func CreateNullConstant(ty: ChirTypeId, parent: BlockId): IrVal {
        CreateConstant(ty, pool.InternNullConstant(ty), parent)
    }

    public func CreateConstant(ty: ChirTypeId, constant: ConstId, parent: BlockId): IrVal {
        let value = body.CreateValue(ARENA_LITERAL, ty, meta: constant)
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

    public func CreateLambda(ty: ChirTypeId, signature: ChirTypeId, group: GroupId, parent: BlockId,
        isLocalFunc!: Bool = false, identifier!: String = "", srcCodeIdentifier!: String = "",
        generics!: Array<ChirTypeId> = [], hostParameter!: ValId = ARENA_INVALID_ID, genericDecl!: ExprId = ARENA_INVALID_ID): IrVal {
        let flags = (if (isLocalFunc) { 1u64 } else { 0u64 }) | (if (inConstFunc) { 2u64 } else { 0u64 })
        let lambda = Emit(ExprKind.LAMBDA, ty, parent, [], words: [UInt64(signature),
            StringOrAbsent(identifier), StringOrAbsent(srcCodeIdentifier), flags, TypeSpan(generics),
            UInt64(hostParameter), UInt64(genericDecl)])
        body.SetOwnedGroups(DefExpr(lambda), [group])
        return lambda
    }

    private func ForIn(kind: ExprKind, ty: ChirTypeId, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ArenaRequire(groups.size == 3, "for-in requires three block groups")
        let value = Emit(kind, ty, parent, [induction.id, cond.id])
        body.SetOwnedGroups(DefExpr(value), groups)
        hasForIn = true
        return value
    }

    private func Receiver(call: ArenaCallContext): UInt64 {
        if (let Some(ty) <- call.thisType) { return UInt64(ty) }
        return UInt64(ARENA_INVALID_ID)
    }

    private func DispatchWords(ctx: ArenaInvokeContext): Array<UInt64> {
        [TypeSpan(ctx.call.instTypeArgs), Receiver(ctx.call), UInt64(OverflowStrategyIndex(ctx.overflow)),
            if (ctx.offset.isSome()) { 1u64 } else { 0u64 }, ctx.offset ?? 0u64]
    }

    public func CreateLoad(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.LOAD, ty, parent, [value.id])
    }

    public func CreateGetRTTI(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.GET_RTTI, ty, parent, [value.id])
    }

    public func CreateClassStaticCast(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CLASS_STATIC_CAST, ty, parent, [value.id])
    }

    public func CreateBox(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.BOX, ty, parent, [value.id])
    }

    public func CreateUnBoxToValue(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.UNBOX_TO_VALUE, ty, parent, [value.id])
    }

    public func CreateUnBoxToRef(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.UNBOX_TO_REF, ty, parent, [value.id])
    }

    public func CreateCastToGeneric(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CAST_TO_GENERIC, ty, parent, [value.id])
    }

    public func CreateCastToConcrete(ty: ChirTypeId, value: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.CAST_TO_CONCRETE, ty, parent, [value.id])
    }

    public func CreateStore(value: IrVal, location: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.STORE, pool.GetUnitTy(), parent, [value.id, location.id])
    }

    public func CreateGetException(ty: ChirTypeId, parent: BlockId): IrVal {
        Emit(ExprKind.GET_EXCEPTION, ty, parent, [])
    }

    public func CreateGetRTTIStatic(ty: ChirTypeId, target: ChirTypeId, parent: BlockId): IrVal {
        Emit(ExprKind.GET_RTTI_STATIC, ty, parent, [],
            words: [UInt64(target)])
    }

    public func CreateInstanceOf(ty: ChirTypeId, value: IrVal, target: ChirTypeId, parent: BlockId): IrVal {
        Emit(ExprKind.INSTANCEOF, ty, parent, [value.id],
            words: [UInt64(target)])
    }

    public func CreateTuple(ty: ChirTypeId, values: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.TUPLE, ty, parent, Ids(values))
    }

    public func CreateVArray(ty: ChirTypeId, values: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.VARRAY, ty, parent, Ids(values))
    }

    public func CreateRawArrayLiteralInit(ty: ChirTypeId, rawArray: IrVal, elements: Array<IrVal>, parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_LITERAL_INIT, ty, parent, [rawArray.id].concat(Ids(elements)))
    }

    public func CreateRawArrayInitByValue(ty: ChirTypeId, rawArray: IrVal, size: IrVal, value: IrVal,
        parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_INIT_BY_VALUE, ty, parent, [rawArray.id, size.id, value.id])
    }

    public func CreateVArrayBuilder(ty: ChirTypeId, size: IrVal, item: IrVal, initFunc: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.VARRAY_BUILDER, ty, parent, [size.id, item.id, initFunc.id])
    }

    public func CreateGetInstantiateValue(ty: ChirTypeId, value: IrVal, inst: Array<ChirTypeId>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_INSTANTIATE_VALUE, ty, parent, [value.id],
            words: [TypeSpan(inst)])
    }

    public func CreateDebug(ty: ChirTypeId, value: IrVal, name: String, parent: BlockId): IrVal {
        Emit(ExprKind.DEBUGEXPR, ty, parent, [value.id],
            words: [StringOrAbsent(name)])
    }

    public func CreateInlineAsm(ty: ChirTypeId, inputs: Array<IrVal>, template: String, constraints: String,
        flags: UInt64, parent: BlockId): IrVal {
        Emit(ExprKind.INLINE_ASM, ty, parent, Ids(inputs),
            words: [StringOrAbsent(template), StringOrAbsent(constraints), flags])
    }

    public func CreateField(ty: ChirTypeId, value: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.FIELD, ty, parent, [value.id],
            words: path)
    }

    public func CreateGetElementRef(ty: ChirTypeId, value: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_ELEMENT_REF, ty, parent, [value.id],
            words: path)
    }

    public func CreateStoreElementRef(value: IrVal, dest: IrVal, path: Array<UInt64>, parent: BlockId): IrVal {
        Emit(ExprKind.STORE_ELEMENT_REF, pool.GetUnitTy(), parent, [value.id, dest.id],
            words: path)
    }

    public func CreateFieldByName(ty: ChirTypeId, value: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.FIELD_BY_NAME, ty, parent, [value.id],
            words: Names(path))
    }

    public func CreateGetElementByName(ty: ChirTypeId, value: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.GET_ELEMENT_BY_NAME, ty, parent, [value.id],
            words: Names(path))
    }

    public func CreateStoreElementByName(value: IrVal, dest: IrVal, path: Array<String>, parent: BlockId): IrVal {
        Emit(ExprKind.STORE_ELEMENT_BY_NAME, pool.GetUnitTy(), parent, [value.id, dest.id],
            words: Names(path))
    }

    public func CreateForInRange(ty: ChirTypeId, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_RANGE, ty, induction, cond, groups, parent)
    }

    public func CreateForInIter(ty: ChirTypeId, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_ITER, ty, induction, cond, groups, parent)
    }

    public func CreateForInClosedRange(ty: ChirTypeId, induction: IrVal, cond: IrVal, groups: Array<GroupId>,
        parent: BlockId): IrVal {
        ForIn(ExprKind.FORIN_CLOSED_RANGE, ty, induction, cond, groups, parent)
    }

    public func CreateAllocate(ty: ChirTypeId, allocated: ChirTypeId, parent: BlockId): IrVal {
        Emit(ExprKind.ALLOCATE, ty, parent, [],
            words: [UInt64(allocated)])
    }

    public func CreateRawArrayAllocate(ty: ChirTypeId, element: ChirTypeId, size: IrVal, parent: BlockId): IrVal {
        Emit(ExprKind.RAW_ARRAY_ALLOCATE, ty, parent, [size.id],
            words: [UInt64(element)])
    }

    public func CreateApply(ty: ChirTypeId, callee: IrVal, call: ArenaCallContext, parent: BlockId,
        superCall!: Bool = false): IrVal {
        Emit(ExprKind.APPLY, ty, parent, [callee.id].concat(Ids(call.args)),
            words: [TypeSpan(call.instTypeArgs), Receiver(call), if (superCall) { 1u64 } else { 0u64 }])
    }

    public func CreateInvoke(ty: ChirTypeId, ctx: ArenaInvokeContext, parent: BlockId): IrVal {
        Emit(ExprKind.INVOKE, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)),
            words: DispatchWords(ctx))
    }

    public func CreateInvokeStatic(ty: ChirTypeId, ctx: ArenaInvokeContext, parent: BlockId): IrVal {
        Emit(ExprKind.INVOKESTATIC, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)),
            words: DispatchWords(ctx))
    }

    public func CreateIntrinsic(ty: ChirTypeId, kind: IntrinsicKind, args: Array<IrVal>, inst: Array<ChirTypeId>,
        parent: BlockId): IrVal {
        Emit(ExprKind.INTRINSIC, ty, parent, Ids(args),
            words: [TypeSpan(inst), UInt64(ArenaIntrinsicOrdinal(kind))])
    }

    private func SpawnWords(closure: Option<FuncId>): Array<UInt64> {
        if (let Some(fn) <- closure) { return [UInt64(fn), UInt64(types.ReadFunction(fn).name)] }
        return [UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)]
    }

    public func CreateSpawn(ty: ChirTypeId, value: IrVal, parent: BlockId,
        closure!: Option<FuncId> = None): IrVal {
        Emit(ExprKind.SPAWN, ty, parent, [value.id],
            words: SpawnWords(closure))
    }

    public func CreateSpawn(ty: ChirTypeId, value: IrVal, arg: IrVal, parent: BlockId,
        closure!: Option<FuncId> = None): IrVal {
        Emit(ExprKind.SPAWN, ty, parent, [value.id, arg.id],
            words: SpawnWords(closure))
    }

    public func CreateUnaryExpression(kind: ExprKind, ty: ChirTypeId, operand: IrVal,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ToExprKind(ToUnaryExprKind(kind), false), ty, parent, [operand.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateBinaryExpression(kind: ExprKind, ty: ChirTypeId, left: IrVal, right: IrVal,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ToExprKind(ToBinaryExprKind(kind), false), ty, parent, [left.id, right.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateNumericCast(ty: ChirTypeId, value: IrVal, parent: BlockId,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        Emit(ExprKind.NUMERIC_CAST, ty, parent, [value.id],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    private func EmitTry(kind: ExprKind, ty: ChirTypeId, parent: BlockId, args: Array<ValId>,
        words!: Array<UInt64>): IrVal {
        let value = CreateLocalVar(ty)
        AppendControlEdge(kind, parent, args, result: value.id, words: words)
        return value
    }

    public func CreateTryAllocate(ty: ChirTypeId, allocated: ChirTypeId, success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_ALLOCATE, ty, parent, [Target(success), Target(error)],
            words: [UInt64(allocated)])
    }

    public func CreateTryRawArrayAllocate(ty: ChirTypeId, element: ChirTypeId, size: IrVal, success: BlockId,
        error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_RAW_ARRAY_ALLOCATE, ty, parent, [size.id, Target(success), Target(error)],
            words: [UInt64(element)])
    }

    public func CreateTryApply(ty: ChirTypeId, callee: IrVal, call: ArenaCallContext, success: BlockId,
        error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_APPLY, ty, parent, [callee.id].concat(Ids(call.args)).concat([Target(success), Target(error)]),
            words: [TypeSpan(call.instTypeArgs), Receiver(call), 0u64])
    }

    public func CreateTryInvoke(ty: ChirTypeId, ctx: ArenaInvokeContext, success: BlockId, error: BlockId,
        parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INVOKE, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)).concat([Target(success), Target(error)]),
            words: DispatchWords(ctx))
    }

    public func CreateTryInvokeStatic(ty: ChirTypeId, ctx: ArenaInvokeContext, success: BlockId, error: BlockId,
        parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INVOKESTATIC, ty, parent, [ctx.method.id, ctx.caller.id].concat(Ids(ctx.call.args)).concat([Target(success), Target(error)]),
            words: DispatchWords(ctx))
    }

    public func CreateTryIntrinsic(ty: ChirTypeId, kind: IntrinsicKind, args: Array<IrVal>, inst: Array<ChirTypeId>,
        success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_INTRINSIC, ty, parent, Ids(args).concat([Target(success), Target(error)]),
            words: [TypeSpan(inst), UInt64(ArenaIntrinsicOrdinal(kind))])
    }

    public func CreateTrySpawn(ty: ChirTypeId, value: IrVal, success: BlockId, error: BlockId, parent: BlockId,
        closure!: Option<FuncId> = None): IrVal {
        EmitTry(ExprKind.TRY_SPAWN, ty, parent, [value.id, Target(success), Target(error)],
            words: SpawnWords(closure))
    }

    public func CreateTrySpawn(ty: ChirTypeId, value: IrVal, arg: IrVal, success: BlockId, error: BlockId,
        parent: BlockId,
        closure!: Option<FuncId> = None): IrVal {
        EmitTry(ExprKind.TRY_SPAWN, ty, parent, [value.id, arg.id, Target(success), Target(error)],
            words: SpawnWords(closure))
    }

    public func CreateTryUnaryExpression(ty: ChirTypeId, kind: ExprKind, operand: IrVal, success: BlockId, error: BlockId,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        EmitTry(ToExprKind(ToUnaryExprKind(kind), true), ty, parent, [operand.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateTryBinaryExpression(ty: ChirTypeId, kind: ExprKind, left: IrVal, right: IrVal,
        success: BlockId, error: BlockId,
        parent: BlockId, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        EmitTry(ToExprKind(ToBinaryExprKind(kind), true), ty, parent, [left.id, right.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    public func CreateTryNumericCast(ty: ChirTypeId, value: IrVal, success: BlockId, error: BlockId, parent: BlockId): IrVal {
        EmitTry(ExprKind.TRY_NUMERIC_CAST, ty, parent, [value.id, Target(success), Target(error)],
            words: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
    }
}

public func ArenaTypeCastOrBoxIfNeeded(value: IrVal, expected: ChirTypeId, builder: ArenaBodyBuilder, parent: BlockId,
    needCheck!: Bool = true): IrVal {
    ArenaTypeCastOrBoxIfNeeded(value, expected, builder, parent, INVALID_LOCATION, needCheck: needCheck)
}

public func ArenaTypeCastOrBoxIfNeeded(value: IrVal, expected: ChirTypeId, builder: ArenaBodyBuilder, parent: BlockId,
    loc: DebugLocation, needCheck!: Bool = true): IrVal {
    builder.CastOrBox(value, expected, parent, loc, needCheck: needCheck)
}
