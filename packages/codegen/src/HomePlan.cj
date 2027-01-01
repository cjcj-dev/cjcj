package cjcj::codegen

import cjcj::chir.*
import cjcj::option.OptimizationLevel
import std.collection.{ArrayList, HashMap, HashSet}

// Where each aggregate result is constructed, decided by one forward walk of
// each block before the function is emitted. Every rule elides a copy using
// facts local to one block; a value that no rule covers keeps its own entry
// alloca, which is always sound.
//
//   DestField  the only use is an operand of a later tuple/struct construction
//              in the same block: build it in that parent's field.
//   DestPlace  the only use is a store to a local (or one of its fields) that
//              nothing touches between the first write and that store: build it
//              in the local. A return slot is such a local, which is DestSret.
//   SretLocal  the function returns one local by a whole load and store just
//              before its only exit: the local's storage is the sret argument.
//   Borrow     a whole load whose only use is a copy, with only pure reads in
//              between: read the local directly instead of a snapshot.
//
// Only aggregates without managed references take part. Reference-bearing
// aggregates keep their null-initialized stack slots, stack maps and barriers.
// TRY_* producers end their block, so they never qualify: a destination visible
// to an in-function handler is never partially overwritten.
class HomePlan {
    private let parents = HashMap<ExprId, (ExprId, Int64)>()
    private let stores = HashMap<ExprId, ExprId>()
    private let borrows = HashSet<ExprId>()
    private let roots = HashMap<ExprId, LLVMValueRef>()
    private let placed = HashSet<ExprId>()
    // Producer to its last user, for results that keep a temporary.
    private let lastUses = HashMap<ExprId, ExprId>()
    private let pendingEnds = HashMap<ExprId, ArrayList<LLVMValueRef>>()
    private var sretLocal: ExprId = ARENA_INVALID_ID
    private let cgMod: CGModule
    private let body: ArenaEmitState
    private let builder: IRBuilder2
    // Reusable block-scoped position and first-write tables indexed by ExprId.
    private let exprCount: Int64
    private let posStamp: Array<Int32>
    private let posValue: Array<Int32>
    private let firstWriteStamp: Array<Int32>
    private let firstWriteValue: Array<Int32>
    private var blockStamp: Int32 = 0
    // Memoized HomeLayout per ChirTypeId; LLVMNullType() caches a negative lookup.
    private let homeLayouts = HashMap<ChirTypeId, LLVMTypeRef>()

    init(cgMod: CGModule, body: ArenaEmitState, builder: IRBuilder2) {
        this.cgMod = cgMod
        this.body = body
        this.builder = builder
        let count = Int64(body.reader.ExprCount())
        this.exprCount = count
        this.posStamp = Array<Int32>(count, repeat: 0i32)
        this.posValue = Array<Int32>(count, repeat: 0i32)
        this.firstWriteStamp = Array<Int32>(count, repeat: 0i32)
        this.firstWriteValue = Array<Int32>(count, repeat: 0i32)
    }

    static func Create(cgMod: CGModule, body: ArenaEmitState, builder: IRBuilder2, blocks: ArrayList<BlockId>,
        cgFunc: CGFunction): Option<HomePlan> {
        let options = cgMod.GetCGContext().GetCompileOptions()
        // Debug variables are described by their own stack slots.
        if (options.optimizationLevel == OptimizationLevel.O0 || options.enableCompileDebug) { return None }
        let plan = HomePlan(cgMod, body, builder)
        for (id in blocks) { plan.PlanBlock(id) }
        if (cgFunc.IsSRet()) { plan.PlanSretLocal() }
        return Some(plan)
    }

    // The layout of a sized, reference-free tuple or struct.
    private func HomeLayout(ty: Option<ArenaTypeRef>): Option<LLVMTypeRef> {
        let valueTy = ty ?? return None
        if (let Some(cached) <- homeLayouts.get(valueTy.id)) {
            return if (cached.isNull()) { None } else { Some(cached) }
        }
        var result = LLVMNullType()
        if (!valueTy.IsRef() && (valueTy.IsTuple() || valueTy.IsStruct())) {
            let cgType = cgMod.GetArenaCGType(valueTy)
            if ((cgType.GetSize() ?? 0) > 0) {
                let layout = cgType.GetLLVMType()
                if (!layout.isNull() && unsafe { LLVMGetTypeKind(layout) } == BUILDER_LLVM_STRUCT_TYPE_KIND &&
                    unsafe { LLVMIsOpaqueStruct(layout) } == 0 && !builder.IsTypeContainsRef(layout)) {
                    result = layout
                }
            }
        }
        homeLayouts[valueTy.id] = result
        return if (result.isNull()) { None } else { Some(result) }
    }

    private func SameLayout(left: Option<LLVMTypeRef>, right: Option<LLVMTypeRef>): Bool {
        let l = left ?? return false
        let r = right ?? return false
        return l.toUIntNative() == r.toUIntNative()
    }

    private func UserCount(value: ArenaVal): Int64 { Int64(body.reader.ReadValue(value.id).userLen) }
    private func UserAt(value: ArenaVal, index: Int64): ArenaExpr {
        body.ExpressionAt(body.reader.User(value.id, UInt32(index)))
    }

    private func SoleUser(value: ArenaVal): Option<ArenaExpr> {
        if (UserCount(value) != 1) { return None }
        let user = UserAt(value, 0)
        var seen = 0
        for (i in 0..user.OperandCount()) {
            if (user.Operand(i).id == value.id) { seen++ }
        }
        return if (seen == 1) { Some(user) } else { None }
    }

    private func LocalOf(address: ArenaVal): Option<ArenaExpr> {
        (address.DefExpr() ?? return None).OfKind(ExprKind.ALLOCATE)
    }

    // The local is only loaded or stored whole or by constant field path, so
    // no pointer into it exists outside those expressions.
    private func IsUnaliased(address: ArenaVal): Bool {
        for (i in 0..UserCount(address)) {
            let user = UserAt(address, i)
            match (user.Kind()) {
                case ExprKind.LOAD => ()
                case ExprKind.STORE | ExprKind.STORE_ELEMENT_REF =>
                    if (user.Operand(0).id == address.id) { return false }
                case _ => return false
            }
        }
        return true
    }

    private func FieldLayout(parent: ArenaExpr, index: Int64): Option<LLVMTypeRef> {
        if (index < 0) { return None }
        let cgType = cgMod.GetArenaCGType(parent.ResultType() ?? return None)
        return cgType.TryGetContainedTypeAt(UInt64(index)).map({ field => field.GetLLVMType() })
    }

    private func PositionInBlock(exprId: ExprId): Int32 {
        let idx = Int64(exprId)
        return if (idx < exprCount && posStamp[idx] == blockStamp) { posValue[idx] } else { -1i32 }
    }

    private func FirstWriteInBlock(exprId: ExprId, fallback: Int32): Int32 {
        let idx = Int64(exprId)
        return if (idx < exprCount && firstWriteStamp[idx] == blockStamp) { firstWriteValue[idx] } else { fallback }
    }

    private func RecordFirstWrite(exprId: ExprId, pos: Int32): Unit {
        let idx = Int64(exprId)
        if (idx >= exprCount) { return }
        if (firstWriteStamp[idx] != blockStamp || pos < firstWriteValue[idx]) {
            firstWriteStamp[idx] = blockStamp
            firstWriteValue[idx] = pos
        }
    }

    private func PlanBlock(blockId: BlockId): Unit {
        blockStamp++
        let stamp = blockStamp
        var id = body.reader.ReadBlock(blockId).firstExpr
        var position: Int32 = 0
        var hasCandidate = false
        while (id != ARENA_INVALID_ID) {
            let expr = body.ExpressionAt(id)
            let kind = expr.Kind()
            if (kind == ExprKind.APPLY || kind == ExprKind.TUPLE || kind == ExprKind.LOAD) {
                hasCandidate = true
            }
            let idx = Int64(id)
            if (idx < exprCount) {
                posStamp[idx] = stamp
                posValue[idx] = position
            }
            position++
            id = expr.Next()
        }
        if (!hasCandidate) { return }
        id = body.reader.ReadBlock(blockId).firstExpr
        while (id != ARENA_INVALID_ID) {
            let expr = body.ExpressionAt(id)
            id = expr.Next()
            let kind = expr.Kind()
            if (kind != ExprKind.APPLY && kind != ExprKind.TUPLE && kind != ExprKind.LOAD) { continue }
            let value = expr.Result() ?? continue
            let layout = HomeLayout(value.GetType()) ?? continue
            if (kind == ExprKind.LOAD) {
                PlanBorrow(expr, value, layout)
                continue
            }
            let exprPos = PositionInBlock(expr.id)
            let first = min(FirstWriteInBlock(expr.id, exprPos), exprPos)
            let user = match (SoleUser(value)) {
                case Some(u) => u
                case None =>
                    PlanLifetime(expr, value)
                    continue
            }
            if (PositionInBlock(user.id) < 0) { continue }
            if (user.Kind() == ExprKind.TUPLE && HomeLayout(user.ResultType()).isSome()) {
                for (i in 0..user.OperandCount() where user.Operand(i).id == value.id) {
                    if (SameLayout(FieldLayout(user, i), Some(layout))) {
                        parents[expr.id] = (user.id, i)
                        RecordFirstWrite(user.id, first)
                    }
                }
            } else if (IsPlace(user, value, layout, first)) {
                stores[expr.id] = user.id
            }
            if (!parents.contains(expr.id) && !stores.contains(expr.id)) { PlanLifetime(expr, value) }
        }
    }

    private func IsPlace(store: ArenaExpr, value: ArenaVal, layout: LLVMTypeRef, first: Int32): Bool {
        let whole = store.Kind() == ExprKind.STORE
        if ((!whole && store.Kind() != ExprKind.STORE_ELEMENT_REF) || store.Operand(0).id != value.id) { return false }
        let address = store.Operand(1)
        let local = LocalOf(address) ?? return false
        let localLayout = HomeLayout(local.TypeArg(0))
        if (localLayout.isNone() || (whole && !SameLayout(localLayout, Some(layout))) || !IsUnaliased(address)) {
            return false
        }
        let localAt = PositionInBlock(local.id)
        if (localAt >= 0 && localAt >= first) { return false }
        let end = PositionInBlock(store.id)
        for (i in 0..UserCount(address)) {
            let user = UserAt(address, i)
            if (user.id == store.id) { continue }
            let at = PositionInBlock(user.id)
            if (at >= 0 && at >= first && at < end) { return false }
        }
        return true
    }

    private func PlanBorrow(load: ArenaExpr, value: ArenaVal, layout: LLVMTypeRef): Unit {
        let source = load.Operand(0)
        let local = LocalOf(source) ?? return ()
        if (!SameLayout(HomeLayout(local.TypeArg(0)), Some(layout))) { return }
        let user = SoleUser(value) ?? return ()
        if (PositionInBlock(user.id) < 0) { return }
        match (user.Kind()) {
            case ExprKind.STORE =>
                let target = user.Operand(1)
                let targetLocal = LocalOf(target) ?? return ()
                if (target.id == source.id || !SameLayout(HomeLayout(targetLocal.TypeArg(0)), Some(layout))) { return }
            case ExprKind.TUPLE => if (HomeLayout(user.ResultType()).isNone()) { return }
            case _ => return
        }
        var id = load.Next()
        while (id != user.id) {
            let between = body.ExpressionAt(id)
            match (between.Kind()) {
                case ExprKind.LOAD | ExprKind.CONSTANT | ExprKind.FIELD | ExprKind.GET_ELEMENT_REF => ()
                case _ => return
            }
            id = between.Next()
        }
        borrows.add(load.id)
    }

    private func PlanSretLocal(): Unit {
        let result = body.ReturnValue() ?? return ()
        let store = SoleUser(result) ?? return ()
        if (store.Kind() != ExprKind.STORE || store.Operand(1).id != result.id) { return }
        let load = (store.Operand(0).DefExpr() ?? return ()).OfKind(ExprKind.LOAD) ?? return ()
        if (!borrows.contains(load.id) || store.Next() == ARENA_INVALID_ID ||
            body.ExpressionAt(store.Next()).Kind() != ExprKind.EXIT) { return }
        let address = load.Operand(0)
        let local = LocalOf(address) ?? return ()
        for (i in 0..UserCount(address)) {
            match (UserAt(address, i).Kind()) {
                case ExprKind.LOAD | ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.GET_ELEMENT_REF |
                    ExprKind.APPLY | ExprKind.TRY_APPLY => ()
                case _ => return
            }
        }
        sretLocal = local.id
    }

    // A temporary whose uses all copy it, or pass it to a call, dies after the
    // last of them. A field projection may alias it, so that keeps it live.
    private func PlanLifetime(expr: ArenaExpr, value: ArenaVal): Unit {
        if (cgMod.GetCGContext().GetCompileOptions().target.IsWasm()) { return }
        var last: Int32 = -1
        var lastId: ExprId = ARENA_INVALID_ID
        for (i in 0..UserCount(value)) {
            let user = UserAt(value, i)
            let at = PositionInBlock(user.id)
            if (at < 0) { return }
            match (user.Kind()) {
                case ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.APPLY => ()
                case ExprKind.TUPLE => if (HomeLayout(user.ResultType()).isNone()) { return }
                case _ => return
            }
            if (at > last) {
                last = at
                lastId = user.id
            }
        }
        if (last >= 0) { lastUses[expr.id] = lastId }
    }

    private func RefValue(raw: LLVMValueRef, ty: ArenaTypeRef): CGValue {
        CGValue(raw, cgMod.GetArenaCGType(cgMod.GetCGContext().declarations.GetRefTy(ty)))
    }

    private func SretArgument(layout: LLVMTypeRef): Option<LLVMValueRef> {
        let function = builder.GetInsertFunction()
        let storage = GetTypeAttributeValueAtIndex(function, 1u32, "sret") ?? return None
        if (storage.toUIntNative() != layout.toUIntNative()) { return None }
        return Some(unsafe { LLVMGetParam(function, 0u32) })
    }

    // Existing address of a producer's destination, or None for a temporary.
    private func Destination(expr: ArenaExpr): Option<LLVMValueRef> {
        if (let Some((parentId, index)) <- parents.get(expr.id)) {
            let parent = body.ExpressionAt(parentId)
            return Some(FieldAddress(parent, Storage(parent), index).GetRawValue())
        }
        let store = body.ExpressionAt(stores.get(expr.id) ?? return None)
        let local = LocalOf(store.Operand(1)) ?? return None
        let localTy = local.TypeArg(0)
        let localLayout = cgMod.GetArenaCGType(localTy).GetLLVMType()
        let mapped = cgMod.GetMappedValue(store.Operand(1)) ?? return None
        let raw = mapped.GetRawValue()
        // Boxed and override-return slots do not have the local's own layout.
        let isOwnSlot = if (!unsafe { LLVMIsAAllocaInst(raw) }.isNull()) {
            unsafe { LLVMGetAllocatedType(raw) }.toUIntNative() == localLayout.toUIntNative()
        } else {
            (SretArgument(localLayout) ?? return None).toUIntNative() == raw.toUIntNative()
        }
        if (!isOwnSlot) { return None }
        if (store.Kind() == ExprKind.STORE) { return Some(raw) }
        let field = builder.CreateGEP(RefValue(raw, localTy), store.IndexPath(), name: "home.field")
        let fieldLayout = (field.GetCGType() ?? return None).GetPointeeCGType() ?? return None
        if (!SameLayout(Some(fieldLayout.GetLLVMType()), HomeLayout(expr.ResultType()))) { return None }
        return Some(field.GetRawValue())
    }

    func FieldAddress(parent: ArenaExpr, storage: LLVMValueRef, index: Int64): CGValue {
        let ty = parent.ResultType().getOrThrow()
        if (!ty.IsStruct()) {
            return builder.CreateGEP(RefValue(storage, ty), ArrayList<UInt64>([UInt64(index)]), name: "home.field")
        }
        let cgType = cgMod.GetArenaCGType(ty)
        let pointer = builder.CreateStructGEP(cgType.GetLLVMType(), storage,
            cgType.layout.PhysicalFieldIndex(UInt32(index)), name: "home.field")
        return RefValue(pointer, cgType.GetContainedTypeAt(UInt64(index)).GetOriginal())
    }

    // Storage of a tuple/struct construction. Fields are placed before their
    // parent is emitted, so the first request decides the root. Only addresses
    // that dominate the whole block are cached.
    private func Storage(expr: ArenaExpr): LLVMValueRef {
        if (let Some(root) <- roots.get(expr.id)) { return root }
        if (let Some(address) <- Destination(expr)) { return address }
        let root = builder.CreateEntryAlloca(cgMod.GetArenaCGType(expr.ResultType().getOrThrow()), name: "home")
        roots[expr.id] = root
        StartLifetime(expr, root)
        return root
    }

    // Planned storage for a construction expression.
    func TakeStorage(expr: ArenaExpr): Option<LLVMValueRef> {
        if (HomeLayout(expr.ResultType()).isNone()) { return None }
        let storage = Storage(expr)
        if (!roots.contains(expr.id)) { placed.add(expr.id) }
        return Some(storage)
    }

    // Planned sret argument for a call that returns exactly the planned layout.
    func TakeCallStorage(call: ArenaExpr, storageType: LLVMTypeRef): Option<LLVMValueRef> {
        if (call.Kind() != ExprKind.APPLY || !SameLayout(HomeLayout(call.ResultType()), Some(storageType))) {
            return None
        }
        let address = Destination(call) ?? return None
        placed.add(call.id)
        return Some(address)
    }

    func IsPlacedOperand(parent: ArenaExpr, index: Int64): Bool {
        let source = parent.Operand(index).DefExpr() ?? return false
        let (parentId, field) = parents.get(source.id) ?? return false
        return placed.contains(source.id) && parentId == parent.id && field == index
    }

    func IsPlacedStore(store: ArenaExpr): Bool {
        let source = store.Operand(0).DefExpr() ?? return false
        return placed.contains(source.id) && stores.get(source.id) == Some(store.id)
    }

    func IsBorrowed(load: ArenaExpr): Bool { borrows.contains(load.id) }

    func LocalStorage(allocate: ArenaExpr): Option<LLVMValueRef> {
        if (allocate.id != sretLocal) { return None }
        return SretArgument(HomeLayout(allocate.TypeArg(0)) ?? return None)
    }

    func StartLifetime(expr: ArenaExpr, storage: LLVMValueRef): Unit {
        let last = lastUses.get(expr.id) ?? return ()
        if (unsafe { LLVMIsAAllocaInst(storage) }.isNull()) { return }
        // A generic sret can hold an initialized box pointer even when the
        // instantiated result is reference-free. A start would kill that store.
        if (!SameLayout(HomeLayout(expr.ResultType()), Some(unsafe { LLVMGetAllocatedType(storage) }))) { return }
        EmitMarker("llvm.lifetime.start", storage)
        if (!pendingEnds.contains(last)) { pendingEnds[last] = ArrayList<LLVMValueRef>() }
        pendingEnds[last].add(storage)
    }

    func EndLifetimes(user: ArenaExpr): Unit {
        for (storage in pendingEnds.get(user.id) ?? return) { EmitMarker("llvm.lifetime.end", storage) }
        pendingEnds.remove(user.id)
    }

    private func EmitMarker(name: String, storage: LLVMValueRef): Unit {
        builder.CreateIntrinsicCallNoInvoke(name, ArrayList<LLVMTypeRef>([unsafe { LLVMTypeOf(storage) }]),
            ArrayList<LLVMValueRef>([storage]))
    }
}
