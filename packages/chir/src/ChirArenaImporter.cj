package cjcj::chir

import std.collection.*
import cjcj::utils.OverflowStrategyIndex
import cjcj::basic.LinkageToInt as BasicLinkageIndex

// AnnoFactoryInfo is arena-only and has no CHIRFB union arm.
let ARENA_ANNOTATION_FACTORY_INFO: UInt8 = 15

private let PREP_KIND_TYPE: UInt8 = 1
private let PREP_KIND_FUNC: UInt8 = 2
private let PREP_KIND_GLOBAL: UInt8 = 3
private let PREP_KIND_CONST: UInt8 = 4
private let PREP_KIND_STRING: UInt8 = 5

class PreparedDelta {
    let kinds = ArrayList<UInt8>()
    let types = ArrayList<Type>()
    let funcs = ArrayList<Function>()
    let globals = ArrayList<GlobalVar>()
    let consts = ArrayList<LiteralValue>()
    let strings = ArrayList<String>()
}

public class ChirArenaImporter {
    public static func ImportFunction(fn: Function, typeArena: ChirTypeArena): ChirFuncArena {
        return ChirLegacyBodyImport(typeArena, fn).Run(fn)
    }

    public static func ImportFunction(fn: Function, pkg: ChirArenaPackage): ChirFuncArena {
        return ChirLegacyBodyImport(pkg.typeArena, fn, pkg: Some(pkg)).Run(fn)
    }

    static func PrepareFunction(fn: Function, pkg: ChirArenaPackage): Unit {
        ChirLegacyBodyImport(pkg.typeArena, fn, pkg: Some(pkg), preparing: true).Prepare(fn)
    }

    static func ScanForPrepare(fn: Function, pkg: ChirArenaPackage, knownStrings: HashSet<String>): PreparedDelta {
        let delta = PreparedDelta()
        let scanner = ChirLegacyBodyImport(pkg.typeArena, fn, pkg: Some(pkg), preparing: true,
            delta: Some(delta), knownStrings: Some(knownStrings))
        scanner.ScanPrepare(fn)
        return delta
    }

    static func CommitPreparedDelta(delta: PreparedDelta, pkg: ChirArenaPackage, knownStrings: HashSet<String>): Unit {
        let types = pkg.typeArena
        var ti: Int64 = 0
        var fi: Int64 = 0
        var gi: Int64 = 0
        var ci: Int64 = 0
        var si: Int64 = 0
        for (kind in delta.kinds) {
            if (kind == PREP_KIND_TYPE) {
                let _ = types.ImportType(delta.types[ti])
                ti++
            } else if (kind == PREP_KIND_FUNC) {
                let fn = delta.funcs[fi]
                fi++
                if (pkg.FindFunctionId(fn).isNone()) { let _ = types.ImportFunctionDecl(fn) }
            } else if (kind == PREP_KIND_GLOBAL) {
                let _ = types.ImportGlobal(delta.globals[gi])
                gi++
            } else if (kind == PREP_KIND_CONST) {
                let _ = types.ImportConstant(delta.consts[ci])
                ci++
            } else if (kind == PREP_KIND_STRING) {
                let s = delta.strings[si]
                si++
                let _ = types.strings.Intern(s)
                knownStrings.add(s)
            }
        }
    }

    static func ImportPreparedFunction(fn: Function, pkg: ChirArenaPackage,
        skipSharedUserOrder!: Bool = false): ChirFuncArena {
        ChirLegacyBodyImport(pkg.typeArena, fn, pkg: Some(pkg), prepared: true,
            skipSharedUserOrder: skipSharedUserOrder).Run(fn)
    }

    static func ReleaseLegacyBody(fn: Function, context: Option<CHIRContext>): Unit {
        if (let Some(group) <- fn.GetBody()) {
            ReleaseLegacyGroup(group, context)
            fn.DestroyFuncBody()
        }
    }

    private static func ReleaseLegacyGroup(group: BlockGroup, context: Option<CHIRContext>): Unit {
        for (block in group.GetBlocksRef()) {
            for (expr in block.GetExpressionsRef()) {
                if (let Some(children) <- expr.GetBlockGroupsRef()) {
                    for (child in children) { ReleaseLegacyGroup(child, context) }
                }
            }
        }
        group.ClearBlockGroup()
        // Clear the context allocation lists after removing the legacy edges.
        // Builders can still own unpublished allocations at this point.
        if (let Some(owner) <- context) { owner.FreeMemoryInFunc(group) }
    }

    static func ImportForMaterialization(fn: Function, types: ChirTypeArena, pkg!: Option<ChirArenaPackage> = None):
        (ChirFuncArena, Array<Value>, Array<Expression>) {
        let importBody = ChirLegacyBodyImport(types, fn, pkg: pkg)
        let arena = importBody.Run(fn)
        return (arena, importBody.LegacyValues(), importBody.LegacyExpressions())
    }

    static func ImportPreparedForMaterialization(fn: Function, pkg: ChirArenaPackage,
        skipSharedUserOrder!: Bool = false): (ChirFuncArena, Array<Value>, Array<Expression>) {
        let importBody = ChirLegacyBodyImport(pkg.typeArena, fn, pkg: Some(pkg), prepared: true,
            skipSharedUserOrder: skipSharedUserOrder)
        let arena = importBody.Run(fn)
        return (arena, importBody.LegacyValues(), importBody.LegacyExpressions())
    }
}

private func ImportArenaFunctionDecl(types: ChirTypeArena, pkg: Option<ChirArenaPackage>, fn: Function,
    prepared: Bool): FuncId {
    if (let Some(owner) <- pkg && let Some(id) <- owner.FindFunctionId(fn)) { return id }
    return if (prepared) { types.PreparedFunction(fn) } else { types.ImportFunctionDecl(fn) }
}

// These maps and the worklist are discarded after import. Arena identity is
// assigned by source traversal, never by legacy node IDs or map iteration.
private class ChirLegacyBodyImport {
    private let types: ChirTypeArena
    private let pkg: Option<ChirArenaPackage>
    private let arena: ChirFuncArena
    private let values = HashMap<Int64, ValId>()
    private let legacyValues = ArrayList<(Value, ValId)>()
    private let groups = HashMap<Int64, GroupId>()
    private let expressions = HashMap<Int64, ExprId>()
    private let pending = ArrayList<(BlockId, Expression)>()
    private let defaultParameters = ArrayList<(ValId, Value)>()

    private let preparing: Bool
    private let prepared: Bool
    private let skipSharedUserOrder: Bool
    private let preparedValues = HashSet<Int64>()
    private let delta: Option<PreparedDelta>
    private let knownStrings: Option<HashSet<String>>
    private let scannedTypes = HashSet<Int64>()
    private let scannedFuncs = HashSet<Int64>()
    private let scannedGlobals = HashSet<Int64>()
    private let scannedConsts = HashSet<Int64>()
    private let scannedStrings = HashSet<String>()

    init(types: ChirTypeArena, fn: Function, pkg!: Option<ChirArenaPackage> = None,
        preparing!: Bool = false, prepared!: Bool = false, skipSharedUserOrder!: Bool = false,
        delta!: Option<PreparedDelta> = None, knownStrings!: Option<HashSet<String>> = None) {
        this.types = types
        this.pkg = pkg
        this.preparing = preparing
        this.prepared = prepared
        this.skipSharedUserOrder = skipSharedUserOrder
        this.delta = delta
        this.knownStrings = knownStrings
        let id = if (delta.isSome()) { ARENA_INVALID_ID } else { ImportArenaFunctionDecl(types, pkg, fn, prepared) }
        arena = ChirFuncArena(types, functionId: id)
    }

    func ScanPrepare(fn: Function): Unit {
        let _ = FunctionDecl(fn)
        Prepare(fn)
    }

    // Walk metadata in package order. The worker phase only builds body-local
    // rows and reads these shared IDs.
    func Prepare(fn: Function): Unit {
        for (param in fn.GetParams()) { PrepareValue(param) }
        if (let Some(result) <- fn.GetReturnValue()) { PrepareValue(result) }
        if (let Some(body) <- fn.GetBody()) { PrepareGroup(body) }
    }

    private func PrepareGroup(group: BlockGroup): Unit {
        ArenaRequire(!groups.contains(group.nodeId), "legacy body contains a shared or cyclic group")
        groups[group.nodeId] = ARENA_INVALID_ID
        PrepareValue(group)
        for (block in group.GetBlocksRef()) {
            PrepareValue(block)
            if (block.IsLandingPadBlock()) {
                for (ty in block.GetExceptions()) { TypeId(ty) }
            }
            for (expr in block.GetExpressionsRef()) {
                for (i in 0..expr.GetNumOfOperands()) { PrepareValue(expr.GetOperand(i)) }
                if (let Some(result) <- expr.GetResult()) { PrepareValue(result) }
                ImportPayload(expr)
                EncodeLocation(GetDebugLocation(expr))
                if (let Some(entries) <- expr.GetAnnotations()) { ImportAnnotations(entries) }
                if (let Some(lambda) <- (expr as Lambda)) {
                    for (param in lambda.GetParams()) { PrepareValue(param) }
                    if (let Some(result) <- lambda.GetReturnValue()) { PrepareValue(result) }
                }
                if (let Some(children) <- expr.GetBlockGroupsRef()) {
                    for (child in children) { PrepareGroup(child) }
                }
            }
        }
    }

    private func PrepareValue(value: Value): Unit {
        if (preparedValues.contains(value.nodeId)) { return }
        preparedValues.add(value.nodeId)
        OptionalTypeId(value.GetType())
        match (value) {
            case fn: Function =>
                FunctionDecl(fn)
                ()
            case global: GlobalVar =>
                GlobalDecl(global)
                ()
            case literal: LiteralValue =>
                Constant(literal)
                ()
            case param: Parameter =>
                if (let Some(helper) <- param.paramDftValFunc) { PrepareValue(helper) }
            case _ => ()
        }
        StringOrAbsent(value.GetIdentifier())
        StringOrAbsent(value.GetSrcCodeIdentifier())
        EncodeLocation(GetDebugLocation(value))
        if (let Some(entries) <- value.GetAnnotations()) { ImportAnnotations(entries) }
    }

    private func TypeId(ty: Type): ChirTypeId {
        if (let Some(d) <- delta) {
            if (types.BoundType(ty).isNone() && scannedTypes.add(ty.objectId)) {
                d.kinds.add(PREP_KIND_TYPE)
                d.types.add(ty)
            }
            return ARENA_INVALID_ID
        }
        if (prepared) { types.PreparedType(ty) } else { types.ImportType(ty) }
    }

    private func OptionalTypeId(ty: Option<Type>): ChirTypeId {
        if (let Some(value) <- ty) { TypeId(value) } else { ARENA_INVALID_ID }
    }

    private func FunctionDecl(fn: Function): FuncId {
        if (let Some(d) <- delta) {
            if ((let Some(owner) <- pkg) && owner.FindFunctionId(fn).isSome()) { return ARENA_INVALID_ID }
            if (types.BoundFunction(fn).isNone() && scannedFuncs.add(fn.nodeId)) {
                d.kinds.add(PREP_KIND_FUNC)
                d.funcs.add(fn)
            }
            return ARENA_INVALID_ID
        }
        return ImportArenaFunctionDecl(types, pkg, fn, prepared)
    }

    private func GlobalDecl(global: GlobalVar): GlobalId {
        if (let Some(d) <- delta) {
            if (types.BoundGlobal(global).isNone() && scannedGlobals.add(global.nodeId)) {
                d.kinds.add(PREP_KIND_GLOBAL)
                d.globals.add(global)
            }
            return ARENA_INVALID_ID
        }
        if (prepared) { types.PreparedGlobal(global) } else { types.ImportGlobal(global) }
    }

    private func Constant(literal: LiteralValue): ConstId {
        if (let Some(d) <- delta) {
            if (scannedConsts.add(literal.nodeId)) {
                d.kinds.add(PREP_KIND_CONST)
                d.consts.add(literal)
            }
            return ARENA_INVALID_ID
        }
        if (prepared) { types.PreparedConstant(literal) } else { types.ImportConstant(literal) }
    }

    private func StringId(text: String): StrId {
        if (let Some(d) <- delta) {
            let known = if (let Some(ks) <- knownStrings) { ks.contains(text) } else { false }
            if (!known && scannedStrings.add(text)) {
                d.kinds.add(PREP_KIND_STRING)
                d.strings.add(text)
            }
            return ARENA_INVALID_ID
        }
        if (prepared) { types.strings.PreparedId(text) } else { types.strings.Intern(text) }
    }

    private func EncodeLocation(loc: DebugLocation): UInt64 {
        if (loc == INVALID_LOCATION) { return 0 }
        let path = StringId(loc.GetAbsPath())
        if (preparing) { 0 } else { arena.EncodeLocationWithPath(loc, path) }
    }

    private func StoreIds(ids: Array<UInt32>): ArenaSpan {
        if (preparing) { ArenaSpan() } else { arena.StoreIds(ids) }
    }

    func Run(fn: Function): ChirFuncArena {
        if (let Some(body) <- fn.GetBody()) {
            let root = ReserveGroup(body)
            arena.SetRootGroup(root)
            ImportGroupParameters(root, fn.GetParams(), fn.GetReturnValue())
        } else {
            let params = fn.GetParams()
            for (i in 0..params.size) { ImportParameter(params[i], UInt32(i)) }
        }
        for ((block, expr) in pending) { ImportExpression(block, expr) }
        for ((param, helper) in defaultParameters) { arena.SetParameterDefaultValue(param, ImportValue(helper)) }
        for ((value, id) in legacyValues) { ImportUserOrder(value, id) }
        if (!prepared && (let Some(owner) <- pkg) && fn.IsFuncWithBody()) {
            owner.RecordDefinedDeclaration(arena.FunctionId(), fn)
        }
        return arena
    }

    func LegacyValues(): Array<Value> {
        return Array<Value>(legacyValues.size, { i =>
            let (value, id) = legacyValues[i]
            ArenaRequire(Int64(ArenaValueIndex(id)) == i, "legacy value reservation differs")
            value
        })
    }

    func LegacyExpressions(): Array<Expression> {
        return Array<Expression>(pending.size, { i => pending[i][1] })
    }

    private func ReserveGroup(group: BlockGroup): GroupId {
        ArenaRequire(!groups.contains(group.nodeId), "legacy body contains a shared or cyclic group")
        let id = arena.CreateGroup()
        groups[group.nodeId] = id
        RegisterValue(group, arena.ReadGroup(id).value)
        let blocks = group.GetBlocksRef()
        for (block in blocks) {
            let blockId = arena.CreateBlock(id)
            RegisterValue(block, arena.ReadBlock(blockId).value)
            if (block.IsLandingPadBlock()) {
                let caught = block.GetExceptions()
                arena.SetCatchTypes(blockId, Array<ChirTypeId>(caught.size, { i => TypeId(caught[i]) }))
            }
        }
        if (let Some(entry) <- group.GetEntryBlock()) {
            arena.SetGroupEntry(id, arena.ReadValue(values.get(entry.nodeId).getOrThrow()).meta)
        }
        for (block in blocks) {
            let blockId = arena.ReadValue(values.get(block.nodeId).getOrThrow()).meta
            for (expr in block.GetExpressionsRef()) {
                ArenaRequire(!expressions.contains(expr.nodeId), "legacy body contains a shared expression")
                expressions[expr.nodeId] = UInt32(pending.size)
                pending.add((blockId, expr))
                if (let Some(children) <- expr.GetBlockGroupsRef()) {
                    for (child in children) { ReserveGroup(child) }
                }
            }
        }
        return id
    }

    private func ImportGroupParameters(id: GroupId, params: ArrayList<Parameter>, ret: Option<LocalVar>): Unit {
        let ids = Array<ValId>(params.size, { i => ImportParameter(params[i], UInt32(i)) })
        let result = if (let Some(value) <- ret) { ImportValue(value) } else { ARENA_INVALID_ID }
        arena.SetGroupParameters(id, ids, returnValue: result)
    }

    private func ImportParameter(param: Parameter, ordinal: UInt32): ValId {
        if (let Some(id) <- values.get(param.nodeId)) { return id }
        let id = arena.CreateValue(ARENA_PARAMETER, OptionalTypeId(param.GetType()), meta: ordinal)
        RegisterValue(param, id)
        if (let Some(helper) <- param.paramDftValFunc) { defaultParameters.add((id, helper)) }
        return id
    }

    private func StringOrAbsent(name: String): StrId {
        if (name.isEmpty()) { return ARENA_INVALID_ID }
        return StringId(name)
    }

    private func RegisterValue(legacy: Value, id: ValId): Unit {
        values[legacy.nodeId] = id
        legacyValues.add((legacy, id))
        let attrs = legacy.SnapshotAttrs()
        arena.SetValueMetadata(id, OptionalTypeId(legacy.GetType()), attrs.GetRawAttrs(), attrs.GetHiAttrs(),
            name: StringOrAbsent(legacy.GetIdentifier()), sourceName: StringOrAbsent(legacy.GetSrcCodeIdentifier()),
            loc: EncodeLocation(GetDebugLocation(legacy)))
        if (let Some(entries) <- legacy.GetAnnotations()) { arena.SetValueAnnotations(id, ImportAnnotations(entries)) }
    }

    private func ImportUserOrder(value: Value, id: ValId): Unit {
        if (skipSharedUserOrder && value.IsSharedUserList()) { return }
        let count = arena.ReadValue(id).userLen
        if (count < 2) { return }
        let ordered = ArrayList<ExprId>(Int64(count))
        let users = if (value.IsSharedUserList()) { value.GetUsers() } else { value.GetUsersRef() }
        for (user in users) {
            if (let Some(expr) <- expressions.get(user.nodeId)) { ordered.add(expr) }
        }
        if (ArenaValueTag(id) == ARENA_BLOCK) {
            arena.RestoreImportedUserOrder(id, MatchSuccessorOccurrences(id, count, ordered))
        } else {
            arena.RestoreImportedUserOrder(id, ordered)
        }
    }

    // Legacy predecessor maintenance can coalesce repeated edges or add a user
    // independently of the operand list. Keep its order and use the edge counts.
    private func MatchSuccessorOccurrences(id: ValId, count: UInt32, ordered: ArrayList<ExprId>): ArrayList<ExprId> {
        let remaining = HashMap<ExprId, UInt32>()
        for (i in 0..Int64(count)) {
            let expr = arena.User(id, UInt32(i))
            remaining[expr] = (remaining.get(expr) ?? 0u32) + 1
        }
        let last = HashMap<ExprId, Int64>()
        for (i in 0..ordered.size) { last[ordered[i]] = i }
        let matched = ArrayList<ExprId>(Int64(count))
        for (i in 0..ordered.size) {
            let expr = ordered[i]
            let left = remaining.get(expr) ?? 0u32
            if (left == 0) { continue }
            let copies = if (last[expr] == i) { left } else { 1u32 }
            for (_ in 0..Int64(copies)) { matched.add(expr) }
            remaining[expr] = left - copies
        }
        return matched
    }

    private func ImportValue(value: Value): ValId {
        if (let Some(id) <- values.get(value.nodeId)) { return id }
        let ty = OptionalTypeId(value.GetType())
        let id = match (value) {
            case param: Parameter => return ImportParameter(param, ARENA_INVALID_ID)
            case local: LocalVar =>
                arena.CreateValue(ARENA_LOCAL, ty, meta: if (local.IsRetValue()) { 1u32 } else { 0u32 })
            case literal: LiteralValue => arena.CreateValue(ARENA_LITERAL, ty, meta: Constant(literal))
            case global: GlobalVar => arena.CreateValue(ARENA_GLOBAL, ty, meta: GlobalDecl(global))
            case fn: Function => arena.CreateValue(ARENA_FUNCTION, ty, meta: FunctionDecl(fn))
            case _ => throw IllegalArgumentException("legacy operand belongs to another body")
        }
        RegisterValue(value, id)
        return id
    }

    private func ImportExpression(block: BlockId, expr: Expression): Unit {
        let operands = Array<ValId>(expr.GetNumOfOperands(), { i => ImportValue(expr.GetOperand(i)) })
        let result = if (let Some(value) <- expr.GetResult()) { ImportValue(value) } else { ARENA_INVALID_ID }
        let id = arena.AppendExpr(block, expr.GetExprKind(), operands, result: result, payload: ImportPayload(expr),
            loc: EncodeLocation(GetDebugLocation(expr)))
        ArenaRequire(id == expressions.get(expr.nodeId).getOrThrow(), "legacy expression reservation differs")
        let attrs = expr.SnapshotAttrs()
        arena.SetExprAttributes(id, attrs.GetRawAttrs(), attrs.GetHiAttrs())
        if (let Some(entries) <- expr.GetAnnotations()) { arena.SetExprAnnotations(id, ImportAnnotations(entries)) }
        if (let Some(children) <- expr.GetBlockGroupsRef()) {
            arena.SetOwnedGroups(id, Array<GroupId>(children.size, { i => groups.get(children[i].nodeId).getOrThrow() }))
        }
        if ((let Some(lambda) <- (expr as Lambda)) && (let Some(body) <- lambda.GetBody())) {
            ImportGroupParameters(groups.get(body.nodeId).getOrThrow(), lambda.GetParams(), lambda.GetReturnValue())
        }
    }

    private func ImportAnnotations(entries: Array<(TypeIndex, AnnotationBase)>): Array<ArenaAnnotationSlot> {
        let encoder = ArenaAnnotationEncoder({ loc => EncodeLocation(loc) }, { ty => TypeId(ty) },
            { fn => FunctionDecl(fn) }, { gv => GlobalDecl(gv) }, { ids => StoreIds(ids) })
        return encoder.Encode(entries)
    }

    private func ImportTypeSpan(list: ArrayList<Type>): UInt64 {
        StoreIds(Array<ChirTypeId>(list.size, { i => TypeId(list[i]) })).Pack()
    }

    private func ImportNamePath(names: ArrayList<String>): Array<UInt64> {
        return [StoreIds(Array<StrId>(names.size, { i => StringId(names[i]) })).Pack()]
    }

    private func ImportLambda(lambda: Lambda): Array<UInt64> {
        let signature = if (let Some(ty) <- lambda.GetFuncType()) { TypeId(ty) } else { ARENA_INVALID_ID }
        let flags = (if (lambda.IsLocalFunc()) { 1u64 } else { 0u64 }) |
            (if (lambda.IsCompileTimeValue()) { 2u64 } else { 0u64 })
        let generics = lambda.GetGenericTypeParams()
        var host = ARENA_INVALID_ID
        if (let Some(param) <- lambda.GetParamDftValHostParam()) {
            if (preparing) { PrepareValue(param) } else { host = ImportValue(param) }
        }
        let decl = if (!preparing && (let Some(legacy) <- lambda.GetGenericDecl())) {
            expressions.get(legacy.nodeId).getOrThrow()
        } else { ARENA_INVALID_ID }
        return [UInt64(signature), UInt64(StringOrAbsent(lambda.GetIdentifier())),
            UInt64(StringOrAbsent(lambda.GetSrcCodeIdentifier())), flags,
            StoreIds(Array<ChirTypeId>(generics.size, { i => TypeId(generics[i]) })).Pack(),
            UInt64(host), UInt64(decl)]
    }

    private func DispatchPayload(inst: ArrayList<Type>, thisType: Option<Type>, overflow: UInt64,
        offset: Option<UInt64>): Array<UInt64> {
        return [ImportTypeSpan(inst), UInt64(OptionalTypeId(thisType)), overflow,
            if (offset.isSome()) { 1u64 } else { 0u64 }, offset ?? 0u64]
    }

    // Word layouts are shared by the legacy bridge and native producers.
    // Arrays of words represent numeric paths or switch case values directly.
    // Other spans refer to the body ID pool and use ArenaSpan.Pack.
    private func ImportPayload(expr: Expression): Array<UInt64> {
        return match (expr) {
            case obj: UnaryExpressionBase => [UInt64(OverflowStrategyIndex(obj.GetOverflowStrategy()))]
            case obj: BinaryExpressionBase => [UInt64(OverflowStrategyIndex(obj.GetOverflowStrategy()))]
            case obj: NumericCastBase => [UInt64(OverflowStrategyIndex(obj.GetOverflowStrategy()))]
            case obj: AllocateBase => [UInt64(TypeId(obj.GetType()))]
            case obj: RawArrayAllocateBase => [UInt64(TypeId(obj.GetElementType()))]
            case obj: InstanceOf => [UInt64(TypeId(obj.GetType()))]
            case obj: GetRTTIStatic => [UInt64(TypeId(obj.GetRTTIType()))]
            case obj: GetElementRef => obj.GetPath().toArray()
            case obj: StoreElementRef => obj.GetPath().toArray()
            case obj: Field => obj.GetPath().toArray()
            case obj: GetElementByName => ImportNamePath(obj.GetNames())
            case obj: StoreElementByName => ImportNamePath(obj.GetNames())
            case obj: FieldByName => ImportNamePath(obj.GetNames())
            case obj: Apply => [ImportTypeSpan(obj.GetInstantiatedTypeArgs()), UInt64(OptionalTypeId(obj.GetThisType())),
                if (obj.IsSuperCall()) { 1u64 } else { 0u64 }]
            case obj: TryApply => [ImportTypeSpan(obj.GetInstantiatedTypeArgs()), UInt64(OptionalTypeId(obj.GetThisType())), 0u64]
            case obj: DynamicDispatch => DispatchPayload(obj.GetInstantiatedTypeArgs(), obj.GetThisType(),
                UInt64(OverflowStrategyIndex(obj.overflowStrategy)), obj.GetStoredVirMethodOffset())
            case obj: DynamicDispatchWithException => DispatchPayload(obj.GetInstantiatedTypeArgs(), obj.GetThisType(),
                UInt64(OverflowStrategyIndex(obj.overflowStrategy)), obj.GetStoredVirMethodOffset())
            case obj: Intrinsic => [ImportTypeSpan(obj.GetInstantiatedTypeArgs()), UInt64(ArenaIntrinsicOrdinal(obj.GetIntrinsicKind()))]
            case obj: TryIntrinsic => [ImportTypeSpan(obj.GetInstantiatedTypeArgs()), UInt64(ArenaIntrinsicOrdinal(obj.GetIntrinsicKind()))]
            case obj: SpawnBase =>
                if (let Some(fn) <- obj.GetExecuteClosure()) {
                    [UInt64(FunctionDecl(fn)), UInt64(StringOrAbsent(fn.GetIdentifier()))]
                } else {
                    [UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)]
                }
            case obj: Branch => [UInt64(SourceExprIndex(obj.GetSourceExpr()))]
            case obj: MultiBranch =>
                let cases = obj.GetCaseVals()
                Array<UInt64>(cases.size + 1, { i => if (i == 0) { UInt64(SourceExprIndex(obj.GetSourceExpr())) }
                    else { cases[i - 1] } })
            case obj: GetInstantiateValue => [ImportTypeSpan(obj.GetInstantiateTypesRef())]
            case obj: Debug => [UInt64(StringOrAbsent(obj.GetSrcCodeIdentifier()))]
            case obj: Lambda => ImportLambda(obj)
            case _ => []
        }
    }
}

// Preserve the existing wire ordinals. This table also lets native readers
// decode an arena intrinsic without going through a legacy Expression.
private let arenaIntrinsicKinds: Array<IntrinsicKind> = [
    IntrinsicKind.NOT_INTRINSIC, IntrinsicKind.NOT_IMPLEMENTED, IntrinsicKind.ARRAY_INIT,
    IntrinsicKind.SIZE_OF, IntrinsicKind.ALIGN_OF, IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA,
    IntrinsicKind.ARRAY_RELEASE_RAW_DATA, IntrinsicKind.ARRAY_BUILT_IN_COPY_TO, IntrinsicKind.ARRAY_GET,
    IntrinsicKind.ARRAY_SET, IntrinsicKind.ARRAY_GET_UNCHECKED, IntrinsicKind.ARRAY_GET_REF_UNCHECKED,
    IntrinsicKind.ARRAY_SET_UNCHECKED, IntrinsicKind.ARRAY_SIZE, IntrinsicKind.ARRAY_CLONE,
    IntrinsicKind.ARRAY_SLICE_INIT, IntrinsicKind.ARRAY_SLICE, IntrinsicKind.ARRAY_SLICE_RAWARRAY,
    IntrinsicKind.ARRAY_SLICE_START, IntrinsicKind.ARRAY_SLICE_SIZE, IntrinsicKind.ARRAY_SLICE_GET_ELEMENT,
    IntrinsicKind.ARRAY_SLICE_GET_ELEMENT_UNCHECKED, IntrinsicKind.ARRAY_SLICE_SET_ELEMENT, IntrinsicKind.ARRAY_SLICE_SET_ELEMENT_UNCHECKED,
    IntrinsicKind.FILL_IN_STACK_TRACE, IntrinsicKind.DECODE_STACK_TRACE, IntrinsicKind.DUMP_CURRENT_THREAD_INFO,
    IntrinsicKind.DUMP_ALL_THREADS_INFO, IntrinsicKind.CHR, IntrinsicKind.ORD,
    IntrinsicKind.CPOINTER_GET_POINTER_ADDRESS, IntrinsicKind.CPOINTER_INIT0, IntrinsicKind.CPOINTER_INIT1,
    IntrinsicKind.CPOINTER_READ, IntrinsicKind.CPOINTER_WRITE, IntrinsicKind.CPOINTER_ADD,
    IntrinsicKind.CSTRING_INIT, IntrinsicKind.CSTRING_CONVERT_CSTR_TO_PTR, IntrinsicKind.INOUT_PARAM,
    IntrinsicKind.REGISTER_WATCHED_OBJECT, IntrinsicKind.OBJECT_REFEQ, IntrinsicKind.RAW_ARRAY_REFEQ,
    IntrinsicKind.FUNC_REFEQ, IntrinsicKind.OBJECT_ZERO_VALUE, IntrinsicKind.INVOKE_GC,
    IntrinsicKind.SET_GC_THRESHOLD, IntrinsicKind.DUMP_CJ_HEAP_DATA, IntrinsicKind.GET_GC_COUNT,
    IntrinsicKind.GET_GC_TIME_US, IntrinsicKind.GET_GC_FREED_SIZE, IntrinsicKind.START_CJ_CPU_PROFILING,
    IntrinsicKind.STOP_CJ_CPU_PROFILING, IntrinsicKind.BLACK_BOX, IntrinsicKind.GET_MAX_HEAP_SIZE,
    IntrinsicKind.GET_ALLOCATE_HEAP_SIZE, IntrinsicKind.GET_REAL_HEAP_SIZE, IntrinsicKind.GET_THREAD_NUMBER,
    IntrinsicKind.GET_BLOCKING_THREAD_NUMBER, IntrinsicKind.GET_NATIVE_THREAD_NUMBER, IntrinsicKind.VARRAY_SET,
    IntrinsicKind.VARRAY_GET, IntrinsicKind.FUTURE_INIT, IntrinsicKind.FUTURE_IS_COMPLETE,
    IntrinsicKind.FUTURE_WAIT, IntrinsicKind.FUTURE_NOTIFYALL, IntrinsicKind.IS_THREAD_OBJECT_INITED,
    IntrinsicKind.GET_THREAD_OBJECT, IntrinsicKind.SET_THREAD_OBJECT, IntrinsicKind.OVERFLOW_CHECKED_ADD,
    IntrinsicKind.OVERFLOW_CHECKED_SUB, IntrinsicKind.OVERFLOW_CHECKED_MUL, IntrinsicKind.OVERFLOW_CHECKED_DIV,
    IntrinsicKind.OVERFLOW_CHECKED_MOD, IntrinsicKind.OVERFLOW_CHECKED_POW, IntrinsicKind.OVERFLOW_CHECKED_INC,
    IntrinsicKind.OVERFLOW_CHECKED_DEC, IntrinsicKind.OVERFLOW_CHECKED_NEG, IntrinsicKind.OVERFLOW_THROWING_ADD,
    IntrinsicKind.OVERFLOW_THROWING_SUB, IntrinsicKind.OVERFLOW_THROWING_MUL, IntrinsicKind.OVERFLOW_THROWING_DIV,
    IntrinsicKind.OVERFLOW_THROWING_MOD, IntrinsicKind.OVERFLOW_THROWING_POW, IntrinsicKind.OVERFLOW_THROWING_INC,
    IntrinsicKind.OVERFLOW_THROWING_DEC, IntrinsicKind.OVERFLOW_THROWING_NEG, IntrinsicKind.OVERFLOW_SATURATING_ADD,
    IntrinsicKind.OVERFLOW_SATURATING_SUB, IntrinsicKind.OVERFLOW_SATURATING_MUL, IntrinsicKind.OVERFLOW_SATURATING_DIV,
    IntrinsicKind.OVERFLOW_SATURATING_MOD, IntrinsicKind.OVERFLOW_SATURATING_POW, IntrinsicKind.OVERFLOW_SATURATING_INC,
    IntrinsicKind.OVERFLOW_SATURATING_DEC, IntrinsicKind.OVERFLOW_SATURATING_NEG, IntrinsicKind.OVERFLOW_WRAPPING_ADD,
    IntrinsicKind.OVERFLOW_WRAPPING_SUB, IntrinsicKind.OVERFLOW_WRAPPING_MUL, IntrinsicKind.OVERFLOW_WRAPPING_DIV,
    IntrinsicKind.OVERFLOW_WRAPPING_MOD, IntrinsicKind.OVERFLOW_WRAPPING_POW, IntrinsicKind.OVERFLOW_WRAPPING_INC,
    IntrinsicKind.OVERFLOW_WRAPPING_DEC, IntrinsicKind.OVERFLOW_WRAPPING_NEG, IntrinsicKind.VECTOR_COMPARE_32,
    IntrinsicKind.VECTOR_INDEX_BYTE_32, IntrinsicKind.CJ_CORE_CAN_USE_SIMD, IntrinsicKind.CJ_TLS_DYN_SET_SESSION_CALLBACK,
    IntrinsicKind.CJ_TLS_DYN_SSL_INIT, IntrinsicKind.REFLECTION_INTRINSIC_START_FLAG, IntrinsicKind.IS_INTERFACE,
    IntrinsicKind.IS_CLASS, IntrinsicKind.IS_PRIMITIVE, IntrinsicKind.IS_STRUCT,
    IntrinsicKind.IS_GENERIC, IntrinsicKind.IS_TUPLE, IntrinsicKind.IS_FUNCTION,
    IntrinsicKind.IS_ENUM, IntrinsicKind.IS_BOX, IntrinsicKind.GET_OR_CREATE_TYPEINFO_FOR_REFLECT,
    IntrinsicKind.GET_TYPETEMPLATE, IntrinsicKind.CHECK_METHOD_ACTUAL_ARGS, IntrinsicKind.METHOD_ENTRYPOINT_IS_NULL,
    IntrinsicKind.IS_RELECT_UNSUPPORTED_TYPE, IntrinsicKind.GET_TYPE_FOR_ANY, IntrinsicKind.GET_TYPE_BY_MANGLED_NAME,
    IntrinsicKind.GET_TYPE_NAME, IntrinsicKind.GET_TYPE_BY_QUALIFIED_NAME, IntrinsicKind.GET_TYPE_QUALIFIED_NAME_LENGTH,
    IntrinsicKind.GET_TYPE_QUALIFIED_NAME, IntrinsicKind.GET_NUM_OF_INTERFACE, IntrinsicKind.GET_INTERFACE,
    IntrinsicKind.IS_SUBTYPE, IntrinsicKind.GET_TYPE_INFO_MODIFIER, IntrinsicKind.GET_TYPE_INFO_ANNOTATIONS,
    IntrinsicKind.GET_OBJ_CLASS, IntrinsicKind.GET_SUPER_TYPE_INFO, IntrinsicKind.GET_TYPE_ARGS,
    IntrinsicKind.GET_NUM_OF_INSTANCE_METHOD_INFOS, IntrinsicKind.GET_INSTANCE_METHOD_INFO, IntrinsicKind.GET_NUM_OF_STATIC_METHOD_INFOS,
    IntrinsicKind.GET_STATIC_METHOD_INFO, IntrinsicKind.GET_METHOD_NAME, IntrinsicKind.GET_METHOD_RETURN_TYPE,
    IntrinsicKind.GET_METHOD_MODIFIER, IntrinsicKind.GET_METHOD_ANNOTATIONS, IntrinsicKind.APPLY_CJ_METHOD,
    IntrinsicKind.APPLY_CJ_STATIC_METHOD, IntrinsicKind.APPLY_CJ_GENERIC_METHOD, IntrinsicKind.APPLY_CJ_GENERIC_STATIC_METHOD,
    IntrinsicKind.GET_NUM_OF_ACTUAL_PARAMETERS, IntrinsicKind.GET_NUM_OF_GENERIC_PARAMETERS, IntrinsicKind.GET_ACTUAL_PARAMETER_INFO,
    IntrinsicKind.GET_GENERIC_PARAMETER_INFO, IntrinsicKind.GET_NUM_OF_INSTANCE_FIELD_INFOS, IntrinsicKind.GET_INSTANCE_FIELD_INFO,
    IntrinsicKind.GET_NUM_OF_STATIC_FIELD_INFOS, IntrinsicKind.GET_STATIC_FIELD_INFO, IntrinsicKind.GET_STATIC_FIELD_NAME,
    IntrinsicKind.GET_STATIC_FIELD_TYPE, IntrinsicKind.GET_STATIC_FIELD_ANNOTATIONS, IntrinsicKind.GET_INSTANCE_FIELD_NAME,
    IntrinsicKind.GET_INSTANCE_FIELD_TYPE, IntrinsicKind.GET_INSTANCE_FIELD_ANNOTATIONS, IntrinsicKind.GET_INSTANCE_FIELD_MODIFIER,
    IntrinsicKind.GET_STATIC_FIELD_MODIFIER, IntrinsicKind.GET_FIELD_VALUE, IntrinsicKind.SET_FIELD_VALUE,
    IntrinsicKind.GET_STATIC_FIELD_VALUE, IntrinsicKind.SET_STATIC_FIELD_VALUE, IntrinsicKind.GET_FIELD_DECLARING_TYPE,
    IntrinsicKind.GET_PARAMETER_INDEX, IntrinsicKind.GET_PARAMETER_NAME, IntrinsicKind.GET_PARAMETER_TYPE,
    IntrinsicKind.GET_PARAMETER_ANNOTATIONS, IntrinsicKind.GET_RELATED_PACKAGE_INF, IntrinsicKind.GET_PACKAGE_NAME,
    IntrinsicKind.GET_PACKAGE_NUM_OF_TYPE_INFOS, IntrinsicKind.GET_PACKAGE_TYPE_INFO, IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_METHODS,
    IntrinsicKind.GET_PACKAGE_GLOBAL_METHOD_INFO, IntrinsicKind.GET_PACKAGE_NUM_OF_GLOBAL_FIELD_INFOS, IntrinsicKind.GET_PACKAGE_GLOBAL_FIELD_INFO,
    IntrinsicKind.LOAD_PACKAGE, IntrinsicKind.GET_PACKAGE_BY_QUALIFIEDNAME, IntrinsicKind.GET_PACKAGE_VERSION,
    IntrinsicKind.GET_SUB_PACKAGES, IntrinsicKind.GET_NUM_OF_FIELD_TYPES, IntrinsicKind.GET_FIELD_TYPES,
    IntrinsicKind.NEW_AND_INIT_OBJECT, IntrinsicKind.GET_ASSOCIATED_VALUES, IntrinsicKind.GET_NUM_OF_FUNCTION_SIGNATURETYPES,
    IntrinsicKind.GET_FUNCTION_SIGNATURE_TYPES, IntrinsicKind.GET_NUM_OF_ENUM_CONSTRUCTOR_INFOS, IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO,
    IntrinsicKind.GET_ENUM_CONSTRUCTOR_NAME, IntrinsicKind.GET_ENUM_CONSTRUCTOR_INFO_FROM_ANY, IntrinsicKind.REFLECTION_INTRINSIC_END_FLAG,
    IntrinsicKind.SLEEP, IntrinsicKind.SOURCE_FILE, IntrinsicKind.SOURCE_LINE,
    IntrinsicKind.IDENTITY_HASHCODE, IntrinsicKind.IDENTITY_HASHCODE_FOR_ARRAY, IntrinsicKind.ATOMIC_LOAD,
    IntrinsicKind.ATOMIC_STORE, IntrinsicKind.ATOMIC_SWAP, IntrinsicKind.ATOMIC_COMPARE_AND_SWAP,
    IntrinsicKind.ATOMIC_FETCH_ADD, IntrinsicKind.ATOMIC_FETCH_SUB, IntrinsicKind.ATOMIC_FETCH_AND,
    IntrinsicKind.ATOMIC_FETCH_OR, IntrinsicKind.ATOMIC_FETCH_XOR, IntrinsicKind.MUTEX_INIT,
    IntrinsicKind.CJ_MUTEX_LOCK, IntrinsicKind.MUTEX_TRY_LOCK, IntrinsicKind.MUTEX_CHECK_STATUS,
    IntrinsicKind.MUTEX_UNLOCK, IntrinsicKind.WAITQUEUE_INIT, IntrinsicKind.MONITOR_INIT,
    IntrinsicKind.MOITIOR_WAIT, IntrinsicKind.MOITIOR_NOTIFY, IntrinsicKind.MOITIOR_NOTIFY_ALL,
    IntrinsicKind.MULTICONDITION_WAIT, IntrinsicKind.MULTICONDITION_NOTIFY, IntrinsicKind.MULTICONDITION_NOTIFY_ALL,
    IntrinsicKind.CROSS_ACCESS_BARRIER, IntrinsicKind.CREATE_EXPORT_HANDLE, IntrinsicKind.GET_EXPORTED_REF,
    IntrinsicKind.REMOVE_EXPORTED_REF, IntrinsicKind.GET_JSLAMBDA_ADDR, IntrinsicKind.FFI_CJ_AST_LEX,
    IntrinsicKind.FFI_CJ_AST_PARSEEXPR, IntrinsicKind.FFI_CJ_AST_PARSEDECL, IntrinsicKind.FFI_CJ_AST_PARSE_PROPMEMBERDECL,
    IntrinsicKind.FFI_CJ_AST_PARSE_PRICONSTRUCTOR, IntrinsicKind.FFI_CJ_AST_PARSE_PATTERN, IntrinsicKind.FFI_CJ_AST_PARSE_TYPE,
    IntrinsicKind.FFI_CJ_AST_PARSETOPLEVEL, IntrinsicKind.FFI_CJ_AST_DIAGREPORT, IntrinsicKind.FFI_CJ_PARENT_CONTEXT,
    IntrinsicKind.FFI_CJ_MACRO_ITEM_INFO, IntrinsicKind.FFI_CJ_GET_CHILD_MESSAGES, IntrinsicKind.FFI_CJ_CHECK_ADD_SPACE,
    IntrinsicKind.CG_UNSAFE_BEGIN, IntrinsicKind.CG_UNSAFE_END, IntrinsicKind.STRLEN,
    IntrinsicKind.MEMCPY_S, IntrinsicKind.MEMSET_S, IntrinsicKind.FREE,
    IntrinsicKind.MALLOC, IntrinsicKind.STRCMP, IntrinsicKind.MEMCMP,
    IntrinsicKind.STRNCMP, IntrinsicKind.STRCASECMP, IntrinsicKind.ATOMIC_INT8_LOAD,
    IntrinsicKind.ATOMIC_INT8_STORE, IntrinsicKind.ATOMIC_INT8_SWAP, IntrinsicKind.ATOMIC_INT8_CAS,
    IntrinsicKind.ATOMIC_INT8_FETCH_ADD, IntrinsicKind.ATOMIC_INT8_FETCH_SUB, IntrinsicKind.ATOMIC_INT8_FETCH_AND,
    IntrinsicKind.ATOMIC_INT8_FETCH_OR, IntrinsicKind.ATOMIC_INT8_FETCH_XOR, IntrinsicKind.ATOMIC_INT16_LOAD,
    IntrinsicKind.ATOMIC_INT16_STORE, IntrinsicKind.ATOMIC_INT16_SWAP, IntrinsicKind.ATOMIC_INT16_CAS,
    IntrinsicKind.ATOMIC_INT16_FETCH_ADD, IntrinsicKind.ATOMIC_INT16_FETCH_SUB, IntrinsicKind.ATOMIC_INT16_FETCH_AND,
    IntrinsicKind.ATOMIC_INT16_FETCH_OR, IntrinsicKind.ATOMIC_INT16_FETCH_XOR, IntrinsicKind.ATOMIC_INT32_LOAD,
    IntrinsicKind.ATOMIC_INT32_STORE, IntrinsicKind.ATOMIC_INT32_SWAP, IntrinsicKind.ATOMIC_INT32_CAS,
    IntrinsicKind.ATOMIC_INT32_FETCH_ADD, IntrinsicKind.ATOMIC_INT32_FETCH_SUB, IntrinsicKind.ATOMIC_INT32_FETCH_AND,
    IntrinsicKind.ATOMIC_INT32_FETCH_OR, IntrinsicKind.ATOMIC_INT32_FETCH_XOR, IntrinsicKind.ATOMIC_INT64_LOAD,
    IntrinsicKind.ATOMIC_INT64_STORE, IntrinsicKind.ATOMIC_INT64_SWAP, IntrinsicKind.ATOMIC_INT64_CAS,
    IntrinsicKind.ATOMIC_INT64_FETCH_ADD, IntrinsicKind.ATOMIC_INT64_FETCH_SUB, IntrinsicKind.ATOMIC_INT64_FETCH_AND,
    IntrinsicKind.ATOMIC_INT64_FETCH_OR, IntrinsicKind.ATOMIC_INT64_FETCH_XOR, IntrinsicKind.ATOMIC_UINT8_LOAD,
    IntrinsicKind.ATOMIC_UINT8_STORE, IntrinsicKind.ATOMIC_UINT8_SWAP, IntrinsicKind.ATOMIC_UINT8_CAS,
    IntrinsicKind.ATOMIC_UINT8_FETCH_ADD, IntrinsicKind.ATOMIC_UINT8_FETCH_SUB, IntrinsicKind.ATOMIC_UINT8_FETCH_AND,
    IntrinsicKind.ATOMIC_UINT8_FETCH_OR, IntrinsicKind.ATOMIC_UINT8_FETCH_XOR, IntrinsicKind.ATOMIC_UINT16_LOAD,
    IntrinsicKind.ATOMIC_UINT16_STORE, IntrinsicKind.ATOMIC_UINT16_SWAP, IntrinsicKind.ATOMIC_UINT16_CAS,
    IntrinsicKind.ATOMIC_UINT16_FETCH_ADD, IntrinsicKind.ATOMIC_UINT16_FETCH_SUB, IntrinsicKind.ATOMIC_UINT16_FETCH_AND,
    IntrinsicKind.ATOMIC_UINT16_FETCH_OR, IntrinsicKind.ATOMIC_UINT16_FETCH_XOR, IntrinsicKind.ATOMIC_UINT32_LOAD,
    IntrinsicKind.ATOMIC_UINT32_STORE, IntrinsicKind.ATOMIC_UINT32_SWAP, IntrinsicKind.ATOMIC_UINT32_CAS,
    IntrinsicKind.ATOMIC_UINT32_FETCH_ADD, IntrinsicKind.ATOMIC_UINT32_FETCH_SUB, IntrinsicKind.ATOMIC_UINT32_FETCH_AND,
    IntrinsicKind.ATOMIC_UINT32_FETCH_OR, IntrinsicKind.ATOMIC_UINT32_FETCH_XOR, IntrinsicKind.ATOMIC_UINT64_LOAD,
    IntrinsicKind.ATOMIC_UINT64_STORE, IntrinsicKind.ATOMIC_UINT64_SWAP, IntrinsicKind.ATOMIC_UINT64_CAS,
    IntrinsicKind.ATOMIC_UINT64_FETCH_ADD, IntrinsicKind.ATOMIC_UINT64_FETCH_SUB, IntrinsicKind.ATOMIC_UINT64_FETCH_AND,
    IntrinsicKind.ATOMIC_UINT64_FETCH_OR, IntrinsicKind.ATOMIC_UINT64_FETCH_XOR, IntrinsicKind.ATOMIC_BOOL_LOAD,
    IntrinsicKind.ATOMIC_BOOL_STORE, IntrinsicKind.ATOMIC_BOOL_SWAP, IntrinsicKind.ATOMIC_BOOL_CAS,
    IntrinsicKind.ATOMIC_REFERENCEBASE_LOAD, IntrinsicKind.ATOMIC_REFERENCEBASE_STORE, IntrinsicKind.ATOMIC_REFERENCEBASE_SWAP,
    IntrinsicKind.ATOMIC_REFERENCEBASE_CAS, IntrinsicKind.ATOMIC_OPTIONREFERENCE_LOAD, IntrinsicKind.ATOMIC_OPTIONREFERENCE_STORE,
    IntrinsicKind.ATOMIC_OPTIONREFERENCE_SWAP, IntrinsicKind.ATOMIC_OPTIONREFERENCE_CAS, IntrinsicKind.BEGIN_CATCH,
    IntrinsicKind.ABS, IntrinsicKind.FABS, IntrinsicKind.FLOOR,
    IntrinsicKind.CEIL, IntrinsicKind.TRUNC, IntrinsicKind.SIN,
    IntrinsicKind.COS, IntrinsicKind.EXP, IntrinsicKind.EXP2,
    IntrinsicKind.LOG, IntrinsicKind.LOG2, IntrinsicKind.LOG10,
    IntrinsicKind.SQRT, IntrinsicKind.ROUND, IntrinsicKind.POW,
    IntrinsicKind.POWI, IntrinsicKind.BIT_CAST, IntrinsicKind.PREINITIALIZE,
    IntrinsicKind.OBJECT_AS, IntrinsicKind.IS_NULL, IntrinsicKind.GET_TYPE_FOR_TYPE_PARAMETER,
    IntrinsicKind.IS_SUBTYPE_TYPES, IntrinsicKind.EXCLUSIVE_SCOPE, IntrinsicKind.CANONICALIZE_STRING_BACKING,
    IntrinsicKind.REFERENCE_INVOKE_FINALIZE, IntrinsicKind.REFERENCE_WAIT_PENDING, IntrinsicKind.REFERENCE_RUNTIME_RUNNING,
    IntrinsicKind.REFERENCE_NANO_TIME, IntrinsicKind.REGISTER_FINALIZER
]

private func BuildArenaIntrinsicOrdinals(): HashMap<String, UInt16> {
    let ordinals = HashMap<String, UInt16>()
    for (i in 0..arenaIntrinsicKinds.size) { ordinals[IntrinsicKindName(arenaIntrinsicKinds[i])] = UInt16(i) }
    return ordinals
}

private let arenaIntrinsicOrdinals = BuildArenaIntrinsicOrdinals()

public func ArenaIntrinsicOrdinal(kind: IntrinsicKind): UInt16 {
    arenaIntrinsicOrdinals[IntrinsicKindName(kind)]
}

public func ArenaIntrinsicKind(ordinal: UInt16): IntrinsicKind {
    arenaIntrinsicKinds[ArenaIndex(UInt32(ordinal), UInt32(arenaIntrinsicKinds.size))]
}

internal class ArenaAnnotationEncoder {
    ArenaAnnotationEncoder(private let EncodeLocation: (DebugLocation) -> UInt64, private let TypeId: (Type) -> ChirTypeId,
        private let FunctionDecl: (Function) -> FuncId, private let GlobalDecl: (GlobalVar) -> GlobalId,
        private let StoreIds: (Array<UInt32>) -> ArenaSpan) {}

    func Encode(entries: Array<(TypeIndex, AnnotationBase)>): Array<ArenaAnnotationSlot> {
        let annotations = HashMap<TypeIndex, AnnotationBase>(entries.size)
        for ((kind, annotation) in entries) { annotations[kind] = annotation }
        let order = [
            NeedCheckArrayBound.GetTypeIndex(), NeedCheckCast.GetTypeIndex(),
            DebugLocationInfoForWarning.GetTypeIndex(), GeneratedFromForIn.GetTypeIndex(),
            IsAutoEnvClass.GetTypeIndex(), IsCapturedClassInCC.GetTypeIndex(), LinkTypeInfo.GetTypeIndex(),
            SkipCheck.GetTypeIndex(), NeverOverflowInfo.GetTypeIndex(), EnumCaseIndex.GetTypeIndex(),
            VirMethodOffset.GetTypeIndex(), WrappedRawMethod.GetTypeIndex(), OverrideSrcFuncType.GetTypeIndex(),
            MatchCaseId.GetTypeIndex(), AnnoFactoryInfo.GetTypeIndex()
        ]
        let rows = ArrayList<ArenaAnnotationSlot>(entries.size)
        for (kind in order) {
            if ((let Some(annotation) <- annotations.get(kind)) && (let Some(row) <- ImportAnnotation(annotation))) {
                rows.add(row)
            }
        }
        return rows.toArray()
    }

    private func BoolAnnotation(kind: UInt8, value: Bool): ArenaAnnotationSlot {
        ArenaAnnotationSlot(kind, if (value) { 1u64 } else { 0u64 })
    }

    private func IntegerAnnotation(kind: UInt8, value: Option<Int64>): ArenaAnnotationSlot {
        if (let Some(number) <- value) {
            let sign = if (number < 0) { 1u64 << 63 } else { 0u64 }
            return ArenaAnnotationSlot(kind, UInt64(number & Int64.Max) | sign)
        }
        return ArenaAnnotationSlot(kind, 0, present: false)
    }

    private func ImportAnnotation(annotation: AnnotationBase): Option<ArenaAnnotationSlot> {
        return match (annotation) {
            case val: NeedCheckArrayBound => BoolAnnotation(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND,
                NeedCheckArrayBound.Extract(val))
            case val: NeedCheckCast => BoolAnnotation(CHIRFB_ANNOTATION_NEED_CHECK_CAST, NeedCheckCast.Extract(val))
            case val: DebugLocationInfoForWarning => ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
                EncodeLocation(DebugLocationInfoForWarning.Extract(val)))
            case val: GeneratedFromForIn => BoolAnnotation(CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN,
                GeneratedFromForIn.Extract(val))
            case val: IsAutoEnvClass => BoolAnnotation(CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS, IsAutoEnvClass.Extract(val))
            case val: IsCapturedClassInCC => BoolAnnotation(CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC,
                IsCapturedClassInCC.Extract(val))
            case val: LinkTypeInfo => ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO,
                UInt64(BasicLinkageIndex(LinkTypeInfo.Extract(val))))
            case val: SkipCheck => ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK,
                UInt64(SkipKindIndex(SkipCheck.Extract(val))))
            case val: NeverOverflowInfo => BoolAnnotation(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO,
                NeverOverflowInfo.Extract(val))
            case val: EnumCaseIndex => IntegerAnnotation(CHIRFB_ANNOTATION_ENUM_CASE_INDEX, EnumCaseIndex.Extract(val))
            case val: VirMethodOffset => IntegerAnnotation(CHIRFB_ANNOTATION_VIR_METHOD_OFFSET, VirMethodOffset.Extract(val))
            case val: MatchCaseId => IntegerAnnotation(CHIRFB_ANNOTATION_MATCH_CASE_ID, MatchCaseId.Extract(val))
            case val: WrappedRawMethod =>
                let method = WrappedRawMethod.Extract(val)
                let id = if (let Some(fn) <- method) { FunctionDecl(fn) } else { ARENA_INVALID_ID }
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(id), present: method.isSome())
            case val: OverrideSrcFuncType =>
                let ty = OverrideSrcFuncType.Extract(val)
                let id = if (let Some(sig) <- ty) { TypeId(sig) } else { ARENA_INVALID_ID }
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE, UInt64(id), present: ty.isSome())
            case val: AnnoFactoryInfo =>
                let globals = AnnoFactoryInfo.Extract(val)
                ArenaAnnotationSlot(ARENA_ANNOTATION_FACTORY_INFO,
                    StoreIds(Array<GlobalId>(globals.size, { i => GlobalDecl(globals[i]) })).Pack())
            case _ => None
        }
    }
}
