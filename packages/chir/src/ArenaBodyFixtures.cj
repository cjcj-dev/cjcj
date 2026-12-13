package cjcj::chir

@When[test]
import std.collection.*

@When[test]
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

// Record emission steps so a fixture can run independent passes on fresh
// arenas after all declarations (including forward references) are complete.
@When[test]
public class FixturePlan {
    let context: CHIRContext
    let groups = ArrayList<GroupId>()
    let entries = ArrayList<BlockId>()
    let steps = ArrayList<(FixtureEmitter) -> Unit>()
    var exprCount = 0u32

    init(context: CHIRContext) { this.context = context }

    func Build(fn: Function, types: ChirTypeArena): ChirFuncArena {
        let body = ChirFuncArena(types, functionId: types.ImportFunctionDecl(fn))
        let pool = ArenaLocalInternPool(types)
        let builder = ArenaBodyBuilder(body, types, pool)
        let emit = FixtureEmitter(builder)
        for (_ in entries) { builder.CreateBlockGroup() }
        body.SetRootGroup(0)
        for (group in groups) { builder.CreateBlock(group) }
        for (i in 0..entries.size where entries[i] != ARENA_INVALID_ID) {
            body.SetGroupEntry(UInt32(i), entries[i])
        }
        for (param in fn.GetParams()) { emit.ParameterValue(param, 0) }
        for (step in steps) { step(emit) }
        body.PatchProvisionalIds(pool.CommitTo(types))
        return body
    }
}

@When[test]
public func FixtureEntry(pkg: Package, fn: Function): FixtureBlock {
    FixtureGroup(pkg.fixtureBodies[fn.nodeId], 0).Entry()
}

@When[test]
public func ReleaseFixtureBodies(pkg: Package): Unit {
    pkg.fixtureBodies.clear()
    for (fn in pkg.GetGlobalFunctionsRef()) { fn.hasPendingBody = false }
}

@When[test]
public func FixtureFunctionBody(pkg: Package, fn: Function, types: ChirTypeArena): ChirFuncArena {
    pkg.fixtureBodies[fn.nodeId].Build(fn, types)
}

@When[test]
public func FixturePackage(pkg: Package, freeze!: Bool = false, metadata!: Bool = true,
    extraTypes!: Array<Type> = []): ChirArenaPackage {
    let types = ChirTypeArena()
    types.ImportPackageDecls(pkg, distinctDefinitions: true)
    for (ty in extraTypes) { types.ImportType(ty) }
    let arena = ChirArenaPackage(types, name: pkg.GetName(), access: UInt8(AccessLevelIndex(pkg.GetPackageAccessLevel())))
    for (global in pkg.GetGlobalVarsRef()) {
        let id = types.ImportGlobal(global)
        if (arena.globals.contains(id)) { continue }
        arena.globals.add(id)
        if (global.IsSrcCodeImported()) { arena.srcCodeImportedVars.add(id) }
        if (global.TestAttr(Attribute.CONST) && let Some(initFn) <- global.GetInitFunc()) {
            let initId = types.ImportFunctionDecl(initFn)
            if (!arena.initFuncsForConstVar.contains(initId)) { arena.initFuncsForConstVar.add(initId) }
        }
    }
    for (def in pkg.GetAllCustomTypeDef()) { arena.AddDefinition(types.ImportDefinition(def)) }
    for (fn in pkg.GetGlobalFunctionsRef()) {
        let plan = pkg.fixtureBodies.get(fn.nodeId) ?? continue
        let id = types.ImportFunctionDecl(fn)
        if (arena.HasBody(id)) { continue }
        arena.RegisterFunctionId(fn, id)
        if (fn.IsSrcCodeImported()) { arena.srcCodeImportedFuncs.add(id) }
        let body = plan.Build(fn, types)
        if (freeze) { body.Freeze() }
        arena.AddFunctionBody(id, body)
    }
    if (metadata) { CaptureArenaDeclarationMetadata(arena, pkg) }
    return arena
}

@When[test]
public interface FixtureOperand {
    func Resolve(emit: FixtureEmitter): IrVal
}

@When[test]
extend Value <: FixtureOperand {
    public func Resolve(emit: FixtureEmitter): IrVal { emit.Symbol(this) }
}

@When[test]
public class FixtureEmitter {
    public let b: ArenaBodyBuilder
    private let symbols = HashMap<Int64, IrVal>()
    private let results = ArrayList<Option<IrVal>>()

    init(b: ArenaBodyBuilder) { this.b = b }

    func Add(value: Option<IrVal>): Unit { results.add(value) }

    func Result(id: ExprId): IrVal { results[Int64(id)].getOrThrow() }

    public func V(value: FixtureOperand): IrVal { value.Resolve(this) }

    public func Values(values: ArrayList<FixtureOperand>): Array<IrVal> {
        values.toArray().map({ v => V(v) })
    }

    func ParameterValue(param: Parameter, group: GroupId): Unit {
        let value = b.CreateParameter(b.pool.ImportType(param.GetType().getOrThrow()), param.GetDebugLocation(), group)
        Remember(param, value)
        if (let Some(helper) <- param.paramDftValFunc) { b.body.SetParameterDefaultValue(value.id, V(helper).id) }
    }

    func Symbol(symbol: Value): IrVal {
        if (let Some(value) <- symbols.get(symbol.nodeId)) { return value }
        let (tag, meta) = match (symbol) {
            case fn: Function => (ARENA_FUNCTION, b.types.ImportFunctionDecl(fn))
            case global: GlobalVar => (ARENA_GLOBAL, b.types.ImportGlobal(global))
            case lit: LiteralValue => (ARENA_LITERAL, b.types.ImportConstant(lit))
            case _ => throw IllegalArgumentException("missing fixture symbol " + symbol.GetIdentifier())
        }
        let ty = symbol.GetType().getOrThrow()
        let value = IrVal(b.body.CreateValue(tag, b.types.ImportType(ty), meta: meta), b.types.ImportType(ty))
        Remember(symbol, value)
        return value
    }

    private func Remember(symbol: Value, value: IrVal): Unit {
        symbols[symbol.nodeId] = value
        let attrs = symbol.SnapshotAttrs()
        let src = symbol.GetSrcCodeIdentifier()
        b.body.SetValueMetadata(value.id, b.body.ReadValue(value.id).typeId, attrs.GetRawAttrs(), attrs.GetHiAttrs(),
            name: b.pool.InternString(symbol.GetIdentifier()),
            sourceName: if (src.isEmpty()) { ARENA_INVALID_ID } else { b.pool.InternString(src) },
            loc: b.Encode(symbol.GetDebugLocation()))
        if (let Some(entries) <- symbol.GetAnnotations()) {
            let encoder = ArenaAnnotationEncoder({ loc => b.Encode(loc) }, { ty => b.types.ImportType(ty) },
                { fn => b.types.ImportFunctionDecl(fn) }, { gv => b.types.ImportGlobal(gv) }, { ids => b.body.StoreIds(ids) })
            b.body.SetValueAnnotations(value.id, encoder.Encode(entries))
        }
    }
}

@When[test]
public struct FixtureInst <: FixtureOperand {
    public let id: ExprId
    private let group: FixtureGroup
    private prop plan: FixturePlan { get() { group.plan } }

    init(group: FixtureGroup) {
        this.group = group
        let plan = group.plan
        id = plan.exprCount
        plan.exprCount++
    }

    public func Resolve(emit: FixtureEmitter): IrVal { emit.Result(id) }

    public func ReturnSlot(): Unit { group.ReturnSlot(this) }

    public func SetOverflowStrategy(strategy: OverflowStrategy): Unit {
        Edit({ body, expr => body.SetExprPayload(expr, [UInt64(OverflowStrategyIndex(strategy))]) })
    }

    public func SetDebugLocationInfoForWarning(loc: DebugLocation): Unit {
        Edit({ body, expr =>
            body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
                body.EncodeLocation(loc))])
        })
    }

    public func SetOffset(offset: UInt64): Unit {
        Edit({ body, expr =>
            let words = ArenaExprWords(body, expr)
            words[3] = 1
            words[4] = offset
            body.SetExprPayload(expr, words)
        })
    }

    public func Edit(action: (ChirFuncArena, ExprId) -> Unit): Unit {
        let index = id
        plan.steps.add({ emit => action(emit.b.body, index) })
    }

    public func SetDebugLocation(loc: DebugLocation): Unit {
        Edit({ body, expr => body.SetExprLocation(expr, body.EncodeLocation(loc)) })
    }

    public func MarkResult(attr: Attribute): Unit {
        Edit({ body, expr =>
            let result = body.ReadExpr(expr).result
            let bit = ArenaAttr(attr)
            let high = AttributeIndex(attr) >= 64
            body.SetValueMetadata(result, body.ReadValue(result).typeId,
                if (high) { 0u64 } else { bit }, if (high) { bit } else { 0u64 }, name: body.ValueNames(result)[0])
        })
    }

    public func Annotate(kind: UInt8, bits: UInt64): Unit {
        Edit({ body, expr => body.SetExprAnnotations(expr, [ArenaAnnotationSlot(kind, bits)]) })
    }
}

@When[test]
public struct FixtureGroup {
    let plan: FixturePlan
    public let id: GroupId

    public init(builder: CHIRBuilder, fn: Function) {
        let pkg = builder.context.GetCurPackage().getOrThrow()
        let recipe = pkg.fixtureBodies.get(fn.nodeId) ?? FixturePlan(builder.context)
        pkg.fixtureBodies[fn.nodeId] = recipe
        fn.hasPendingBody = true
        plan = recipe
        id = UInt32(recipe.entries.size)
        recipe.entries.add(ARENA_INVALID_ID)
    }

    init(plan: FixturePlan, id: GroupId) {
        this.plan = plan
        this.id = id
    }

    public func Block(): FixtureBlock {
        let block = UInt32(plan.groups.size)
        plan.groups.add(id)
        if (plan.entries[Int64(id)] == ARENA_INVALID_ID) { plan.entries[Int64(id)] = block }
        return FixtureBlock(this, block)
    }

    public func Entry(): FixtureBlock { FixtureBlock(this, plan.entries[Int64(id)]) }

    public func SetEntryBlock(block: FixtureBlock): Unit { plan.entries[Int64(id)] = block.id }

    public func ParameterOf(ty: Type, loc: DebugLocation): Parameter {
        let param = Parameter(ty, "%arg", None)
        param.SetDebugLocation(loc)
        param.EnableAttr(Attribute.READONLY)
        let group = id
        plan.steps.add({ emit => emit.ParameterValue(param, group) })
        return param
    }

    public func ReturnSlot(value: FixtureOperand): Unit {
        let group = id
        plan.steps.add({ emit =>
            let body = emit.b.body
            let row = body.ReadGroup(group)
            let params = Array<ValId>(Int64(row.paramLen), { i => body.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), UInt32(i)) })
            body.SetGroupParameters(group, params, returnValue: emit.V(value).id)
        })
    }
}

@When[test]
public struct FixtureBlock {
    public let group: FixtureGroup
    public let id: BlockId

    init(group: FixtureGroup, id: BlockId) {
        this.group = group
        this.id = id
    }

    public func Emit(action: (FixtureEmitter, BlockId) -> IrVal): FixtureInst {
        let inst = FixtureInst(group)
        let block = id
        group.plan.steps.add({ emit => emit.Add(Some(action(emit, block))) })
        return inst
    }

    public func Term(action: (FixtureEmitter, BlockId) -> ExprId): FixtureInst {
        let inst = FixtureInst(group)
        let block = id
        group.plan.steps.add({ emit =>
            ArenaRequire(action(emit, block) == inst.id, "fixture terminator ID mismatch")
            emit.Add(None)
        })
        return inst
    }

    public func UnBoxToValue(ty: Type, value: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateUnBoxToValue(e.b.pool.ImportType(ty), e.V(value), at) })
    }

    public func Box(ty: Type, value: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateBox(e.b.pool.ImportType(ty), e.V(value), at) })
    }

    public func EnableAttr(attr: Attribute): Unit {
        let block = id
        group.plan.steps.add({ e => e.b.body.SetBlockAttributes(block, ArenaAttr(attr), 0) })
    }

    public func Exit(value: Option<FixtureOperand>): FixtureInst {
        Term({ e, at => e.b.CreateExit(value.map({ v => e.V(v) }), at) })
    }

    public func Lambda(child: FixtureGroup, ty: Type, signature: FuncType, identifier!: String = "",
        srcCodeIdentifier!: String = "", isLocalFunc!: Bool = false,
        genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>()): FixtureInst {
        Emit({ e, at => e.b.CreateLambda(e.b.pool.ImportType(ty), e.b.pool.ImportType(signature), child.id, at, identifier: identifier,
            srcCodeIdentifier: srcCodeIdentifier, isLocalFunc: isLocalFunc,
            generics: Array<ChirTypeId>(genericTypeParams.size, { i => e.b.pool.ImportType(genericTypeParams[i]) })) })
    }

    public func Exit(): FixtureInst { Term({ e, at => e.b.CreateExit(None, at) }) }

    public func Jump(target: FixtureBlock): FixtureInst {
        Term({ e, at => e.b.CreateGoTo(target.id, at) })
    }

    public func Branch(cond: FixtureOperand, yes: FixtureBlock, no: FixtureBlock,
        source!: SourceExpr = SourceExpr.OTHER): FixtureInst {
        Term({ e, at => e.b.CreateBranch(e.V(cond), yes.id, no.id, at, source: source) })
    }

    public func Constant(ty: Type, literal: LiteralValue): FixtureInst {
        Emit({ e, at => e.b.CreateConstant(e.b.pool.ImportType(ty), e.b.pool.ImportConstant(literal, ty), at) })
    }

    public func Allocate(ty: Type, allocated: Type): FixtureInst {
        Emit({ e, at => e.b.CreateAllocate(e.b.pool.ImportType(ty), e.b.pool.ImportType(allocated), at) })
    }

    public func Load(ty: Type, ptr: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateLoad(e.b.pool.ImportType(ty), e.V(ptr), at) })
    }

    public func Store(value: FixtureOperand, dest: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateStore(e.V(value), e.V(dest), at) })
    }

    public func Debug(ty: Type, value: FixtureOperand, name: String): FixtureInst {
        Emit({ e, at => e.b.CreateDebug(e.b.pool.ImportType(ty), e.V(value), name, at) })
    }

    public func Binary(kind: ExprKind, ty: Type, lhs: FixtureOperand, rhs: FixtureOperand,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): FixtureInst {
        Emit({ e, at => e.b.CreateBinaryExpression(kind, e.b.pool.ImportType(ty), e.V(lhs), e.V(rhs), at, overflowStrategy: overflowStrategy) })
    }

    public func Apply(ty: Type, callee: FixtureOperand, args!: ArrayList<FixtureOperand> = ArrayList<FixtureOperand>(),
        instTypeArgs!: ArrayList<Type> = ArrayList<Type>(), thisType!: Option<Type> = None): FixtureInst {
        Emit({ e, at => e.b.CreateApply(e.b.pool.ImportType(ty), e.V(callee), ArenaCallContext(args: e.Values(args),
            instTypeArgs: instTypeArgs.toArray().map({ t => e.b.pool.ImportType(t) }), thisType: thisType.map({ t => e.b.pool.ImportType(t) })), at) })
    }

    public func SetExceptions(types: ArrayList<ClassType>): Unit {
        let block = id
        group.plan.steps.add({ e => e.b.body.SetCatchTypes(block, types.toArray().map({ ty => e.b.types.ImportType(ty) })) })
    }

    public func SetDebugLocation(loc: DebugLocation): Unit {
        let block = id
        group.plan.steps.add({ e =>
            let body = e.b.body
            let value = body.ReadBlock(block).value
            body.SetValueMetadata(value, ARENA_INVALID_ID, 0, 0, name: body.ValueNames(value)[0],
                loc: body.EncodeLocation(loc))
        })
    }

    public func MultiBranch(cond: FixtureOperand, fallback: FixtureBlock,
        cases: ArrayList<UInt64>, targets: ArrayList<FixtureBlock>,
        source!: SourceExpr = SourceExpr.OTHER): FixtureInst {
        Term({ e, at => e.b.CreateMultiBranch(e.V(cond), fallback.id, cases.toArray(),
        targets.toArray().map({ target => target.id }), at, source: source) })
    }

    public func RaiseException(value: FixtureOperand): FixtureInst {
        Term({ e, at => e.b.CreateRaiseException(e.V(value), at) })
    }

    public func RaiseException(value: FixtureOperand, handler: FixtureBlock): FixtureInst {
        Term({ e, at => e.b.CreateRaiseException(e.V(value), handler.id, at) })
    }

    public func ClassStaticCast(ty: Type, value: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateClassStaticCast(e.b.pool.ImportType(ty), e.V(value), at) })
    }

    public func GetException(ty: Type): FixtureInst {
        Emit({ e, at => e.b.CreateGetException(e.b.pool.ImportType(ty), at) })
    }

    public func GetRTTIStatic(ty: Type, target: Type): FixtureInst {
        Emit({ e, at => e.b.CreateGetRTTIStatic(e.b.pool.ImportType(ty), e.b.pool.ImportType(target), at) })
    }

    public func InstanceOf(ty: Type, value: FixtureOperand, target: Type): FixtureInst {
        Emit({ e, at => e.b.CreateInstanceOf(e.b.pool.ImportType(ty), e.V(value), e.b.pool.ImportType(target), at) })
    }

    public func Tuple(ty: Type, values: ArrayList<FixtureOperand>): FixtureInst {
        Emit({ e, at => e.b.CreateTuple(e.b.pool.ImportType(ty), e.Values(values), at) })
    }

    public func ArrayValue(ty: Type, values: ArrayList<FixtureOperand>): FixtureInst {
        Emit({ e, at => e.b.CreateVArray(e.b.pool.ImportType(ty), e.Values(values), at) })
    }

    public func RawArrayLiteralInit(ty: Type, rawArray: FixtureOperand,
        elements: ArrayList<FixtureOperand>): FixtureInst {
        Emit({ e, at => e.b.CreateRawArrayLiteralInit(e.b.pool.ImportType(ty), e.V(rawArray), e.Values(elements), at) })
    }

    public func VArrayBuilder(ty: Type, size: FixtureOperand, item: FixtureOperand,
        initFunc: FixtureOperand): FixtureInst {
        Emit({ e, at => e.b.CreateVArrayBuilder(e.b.pool.ImportType(ty), e.V(size), e.V(item), e.V(initFunc), at) })
    }

    public func GetInstantiateValue(ty: Type, value: FixtureOperand, inst: ArrayList<Type>): FixtureInst {
        Emit({ e, at => e.b.CreateGetInstantiateValue(e.b.pool.ImportType(ty), e.V(value), inst.toArray().map({ t => e.b.pool.ImportType(t) }), at) })
    }

    public func Field(ty: Type, value: FixtureOperand, path: ArrayList<UInt64>): FixtureInst {
        Emit({ e, at => e.b.CreateField(e.b.pool.ImportType(ty), e.V(value), path.toArray(), at) })
    }

    public func GetElementRef(ty: Type, value: FixtureOperand, path: ArrayList<UInt64>): FixtureInst {
        Emit({ e, at => e.b.CreateGetElementRef(e.b.pool.ImportType(ty), e.V(value), path.toArray(), at) })
    }

    public func StoreElementRef(value: FixtureOperand, dest: FixtureOperand,
        path: ArrayList<UInt64>): FixtureInst {
        Emit({ e, at => e.b.CreateStoreElementRef(e.V(value), e.V(dest), path.toArray(), at) })
    }

    public func FieldByName(ty: Type, value: FixtureOperand, path: ArrayList<String>): FixtureInst {
        Emit({ e, at => e.b.CreateFieldByName(e.b.pool.ImportType(ty), e.V(value), path.toArray(), at) })
    }

    public func GetElementByName(ty: Type, value: FixtureOperand, path: ArrayList<String>): FixtureInst {
        Emit({ e, at => e.b.CreateGetElementByName(e.b.pool.ImportType(ty), e.V(value), path.toArray(), at) })
    }

    public func StoreElementByName(value: FixtureOperand, dest: FixtureOperand,
        path: ArrayList<String>): FixtureInst {
        Emit({ e, at => e.b.CreateStoreElementByName(e.V(value), e.V(dest), path.toArray(), at) })
    }

    public func Invoke(ty: Type, ctx: FixtureDispatch): FixtureInst {
        Emit({ e, at => e.b.CreateInvoke(e.b.pool.ImportType(ty), ctx.Resolve(e), at) })
    }

    public func InvokeStatic(ty: Type, ctx: FixtureDispatch): FixtureInst {
        Emit({ e, at => e.b.CreateInvokeStatic(e.b.pool.ImportType(ty), ctx.Resolve(e), at) })
    }

    public func Spawn(ty: Type, value: FixtureOperand, closure!: Option<Function> = None): FixtureInst {
        Emit({ e, at => e.b.CreateSpawn(e.b.pool.ImportType(ty), e.V(value), at, closure: closure.map({ fn => e.b.types.ImportFunctionDecl(fn) })) })
    }

    public func NumericCast(ty: Type, value: FixtureOperand,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): FixtureInst {
        Emit({ e, at => e.b.CreateNumericCast(e.b.pool.ImportType(ty), e.V(value), at, overflowStrategy: overflowStrategy) })
    }

    public func TryAllocate(ty: Type, allocated: Type, success: FixtureBlock, error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryAllocate(e.b.pool.ImportType(ty), e.b.pool.ImportType(allocated), success.id, error.id, at) })
    }

    public func TryApply(ty: Type, callee: FixtureOperand, call: FixtureCall,
        success: FixtureBlock, error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryApply(e.b.pool.ImportType(ty), e.V(callee), call.Resolve(e), success.id, error.id, at) })
    }

    public func TryInvoke(ty: Type, ctx: FixtureDispatch, success: FixtureBlock,
        error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryInvoke(e.b.pool.ImportType(ty), ctx.Resolve(e), success.id, error.id, at) })
    }

    public func TryInvokeStatic(ty: Type, ctx: FixtureDispatch, success: FixtureBlock,
        error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryInvokeStatic(e.b.pool.ImportType(ty), ctx.Resolve(e), success.id, error.id, at) })
    }

    public func TrySpawn(ty: Type, value: FixtureOperand, success: FixtureBlock,
        error: FixtureBlock, closure!: Option<Function> = None): FixtureInst {
        Emit({ e, at => e.b.CreateTrySpawn(e.b.pool.ImportType(ty), e.V(value), success.id, error.id, at, closure: closure.map({ fn => e.b.types.ImportFunctionDecl(fn) })) })
    }

    public func TryUnary(ty: Type, kind: ExprKind, operand: FixtureOperand, success: FixtureBlock,
        error: FixtureBlock, overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): FixtureInst {
        Emit({ e, at => e.b.CreateTryUnaryExpression(e.b.pool.ImportType(ty), kind, e.V(operand), success.id, error.id, at,
        overflowStrategy: overflowStrategy) })
    }

    public func TryBinary(ty: Type, kind: ExprKind, left: FixtureOperand, right: FixtureOperand,
        success: FixtureBlock, error: FixtureBlock,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): FixtureInst {
        Emit({ e, at => e.b.CreateTryBinaryExpression(e.b.pool.ImportType(ty), kind, e.V(left), e.V(right), success.id,
        error.id, at, overflowStrategy: overflowStrategy) })
    }

    public func TryNumericCast(ty: Type, value: FixtureOperand, success: FixtureBlock,
        error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryNumericCast(e.b.pool.ImportType(ty), e.V(value), success.id, error.id, at) })
    }

    public func Apply(ty: Type, callee: FixtureOperand, call: FixtureCall): FixtureInst {
        Emit({ e, at => e.b.CreateApply(e.b.pool.ImportType(ty), e.V(callee), call.Resolve(e), at) })
    }

    public func Intrinsic(ty: Type, call: FixtureIntrinsic): FixtureInst {
        Emit({ e, at => e.b.CreateIntrinsic(e.b.pool.ImportType(ty), call.kind, e.Values(call.args), call.inst.toArray().map({ t => e.b.pool.ImportType(t) }), at) })
    }

    public func TryIntrinsic(ty: Type, call: FixtureIntrinsic, success: FixtureBlock, error: FixtureBlock): FixtureInst {
        Emit({ e, at => e.b.CreateTryIntrinsic(e.b.pool.ImportType(ty), call.kind, e.Values(call.args), call.inst.toArray().map({ t => e.b.pool.ImportType(t) }),
            success.id, error.id, at) })
    }
}

@When[test]
public struct FixtureIntrinsic {
    let kind: IntrinsicKind
    let args: ArrayList<FixtureOperand>
    let inst: ArrayList<Type>

    public init(kind!: IntrinsicKind, args!: ArrayList<FixtureOperand> = ArrayList<FixtureOperand>(),
        instTypeArgs!: ArrayList<Type> = ArrayList<Type>()) {
        this.kind = kind
        this.args = args
        inst = instTypeArgs
    }
}

@When[test]
public struct FixtureCall {
    let args: ArrayList<FixtureOperand>
    let inst: ArrayList<Type>
    let receiver: Option<Type>

    public init(args!: ArrayList<FixtureOperand> = ArrayList<FixtureOperand>(),
        instTypeArgs!: ArrayList<Type> = ArrayList<Type>(), thisType!: Option<Type> = None) {
        this.args = args
        inst = instTypeArgs
        receiver = thisType
    }

    func Resolve(e: FixtureEmitter): ArenaCallContext {
        ArenaCallContext(args: e.Values(args), instTypeArgs: inst.toArray().map({ t => e.b.pool.ImportType(t) }), thisType: receiver.map({ t => e.b.pool.ImportType(t) }))
    }
}

@When[test]
public struct FixtureDispatch {
    let method: Function
    let caller: FixtureOperand
    let call: FixtureCall
    let overflow: OverflowStrategy

    public init(method: Function, caller: FixtureOperand, call: FixtureCall,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA) {
        this.method = method
        this.caller = caller
        this.call = call
        overflow = overflowStrategy
    }

    func Resolve(e: FixtureEmitter): ArenaInvokeContext {
        ArenaInvokeContext(e.V(method), e.V(caller), call.Resolve(e), overflow: overflow)
    }
}

@When[test]
public func FixtureDeclarations(pkg: ChirArenaPackage, builder: CHIRBuilder): Package {
    ArenaRequire(pkg.literalInit != ARENA_INVALID_ID, "missing CHIR literal initializer")
    builder.WithReplacementAllocations({ =>
        builder.context.WithPackageReplacement({ =>
            let cold = builder.CreatePackage(pkg.name)
            RefreshDeclarations(pkg, cold, builder)
            true
        })
    })
    return builder.context.GetCurPackage().getOrThrow()
}

@When[test]
private func RefreshDeclarations(pkg: ChirArenaPackage, cold: Package, builder: CHIRBuilder): Unit {
    SyncArenaDeclarationsToColdPackage(pkg, cold, builder)
    // Signature-only declarations may carry fewer explicit parameter rows.
    for (fn in cold.GetGlobalFunctionsRef()) {
        let id = pkg.typeArena.BoundFunction(fn) ?? continue
        let stored = pkg.wireMetadata.declarationParams.get(id) ?? continue
        if (stored.size < fn.GetNumOfParams()) {
            let params = fn.GetParams()
            fn.RemoveParams()
            for (i in 0..stored.size) { fn.AddParam(params[i]) }
        }
    }
    builder.UpdateTypeInCorePackage()
}
