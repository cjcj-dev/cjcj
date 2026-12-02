package cjcj::chir

import std.collection.*
import cjcj::utils.CJC_ASSERT

public class ReachingDefinitionDomain <: AbstractDomain<ReachingDefinitionDomain> {
    private let reachingDefs: ArrayList<ExpressionFlatSet> = ArrayList<ExpressionFlatSet>()
    private let reachingLoadDefs: ArrayList<ExpressionFlatSet> = ArrayList<ExpressionFlatSet>()
    private let allocateIdxMap: HashMap<Int64, Int64>

    public init(allocateIdxMap: HashMap<Int64, Int64>) {
        super()
        this.allocateIdxMap = allocateIdxMap
        var idx: Int64 = 0
        while (idx < allocateIdxMap.size) {
            reachingDefs.add(ExpressionFlatSet())
            reachingLoadDefs.add(ExpressionFlatSet())
            idx++
        }
    }

    public init(allocateIdxMap: HashMap<Int64, Int64>, reachingDefs: ArrayList<ExpressionFlatSet>,
        reachingLoadDefs: ArrayList<ExpressionFlatSet>, kind: ReachableKind) {
        super()
        this.allocateIdxMap = allocateIdxMap
        for (slot in reachingDefs) {
            this.reachingDefs.add(slot.Clone())
        }
        for (slot in reachingLoadDefs) {
            this.reachingLoadDefs.add(slot.Clone())
        }
        this.kind = kind
    }

    public override func Clone(): ReachingDefinitionDomain {
        return ReachingDefinitionDomain(allocateIdxMap, reachingDefs, reachingLoadDefs, kind)
    }

    public override func CopyFrom(rhs: ReachingDefinitionDomain): Unit {
        kind = rhs.kind
        var idx: Int64 = 0
        while (idx < rhs.reachingDefs.size) {
            if (idx < reachingDefs.size) {
                reachingDefs[idx].CopyFrom(rhs.reachingDefs[idx])
                reachingLoadDefs[idx].CopyFrom(rhs.reachingLoadDefs[idx])
            } else {
                reachingDefs.add(rhs.reachingDefs[idx].Clone())
                reachingLoadDefs.add(rhs.reachingLoadDefs[idx].Clone())
            }
            idx++
        }
        while (reachingDefs.size > rhs.reachingDefs.size) {
            reachingDefs.remove(at: reachingDefs.size - 1)
            reachingLoadDefs.remove(at: reachingLoadDefs.size - 1)
        }
    }

    public func IsReachable(): Bool {
        return !IsBottom()
    }

    public func SetReachable(value: Bool): Unit {
        kind = if (value) { ReachableKind.REACHABLE } else { ReachableKind.UNREACHABLE }
    }

    public func SetAllTrackedToTop(): Unit {
        var idx: Int64 = 0
        while (idx < reachingDefs.size) {
            reachingDefs[idx].SetToBound(isTop: true)
            reachingLoadDefs[idx].SetToBound(isTop: true)
            idx++
        }
    }

    public override func Join(rhs: ReachingDefinitionDomain): Bool {
        kind = ReachableKind.REACHABLE
        var changed = false
        var idx: Int64 = 0
        while (idx < reachingDefs.size && idx < rhs.reachingDefs.size) {
            let defChanged = reachingDefs[idx].Join(rhs.reachingDefs[idx])
            let loadChanged = reachingLoadDefs[idx].Join(rhs.reachingLoadDefs[idx])
            changed = changed || defChanged || loadChanged
            idx++
        }
        return changed
    }

    public func CheckReachingDef(location: Value): Option<Expression> {
        if (let Some(idx) <- allocateIdxMap.get(location.nodeId)) {
            if (idx >= 0 && idx < reachingDefs.size) {
                let maybeExpr = reachingDefs[idx].GetElem()
                if (let Some(expr) <- maybeExpr) {
                    if (expr.GetExprKind() == ExprKind.STORE) {
                        return expr
                    }
                }
            }
        }
        return None
    }

    public func CheckReachingLoadDef(location: Value): Option<Expression> {
        if (let Some(idx) <- allocateIdxMap.get(location.nodeId)) {
            if (idx >= 0 && idx < reachingLoadDefs.size) {
                let maybeExpr = reachingLoadDefs[idx].GetElem()
                if (let Some(expr) <- maybeExpr) {
                    if (expr.GetExprKind() == ExprKind.LOAD) {
                        return expr
                    }
                }
            }
        }
        return None
    }

    public func UpdateStore(location: Value, storeExpr: Expression): Bool {
        if (let Some(idx) <- allocateIdxMap.get(location.nodeId)) {
            if (idx >= 0 && idx < reachingDefs.size) {
                reachingDefs[idx].UpdateElem(storeExpr)
                reachingLoadDefs[idx].SetToBound(isTop: true)
                return true
            }
        }
        return false
    }

    public func UpdateLoad(location: Value, loadExpr: Expression): Bool {
        if (let Some(idx) <- allocateIdxMap.get(location.nodeId)) {
            if (idx >= 0 && idx < reachingLoadDefs.size && reachingLoadDefs[idx].IsTop()) {
                reachingLoadDefs[idx].UpdateElem(loadExpr)
                return true
            }
        }
        return false
    }

    public func Invalidate(location: Value): Bool {
        if (let Some(idx) <- allocateIdxMap.get(location.nodeId)) {
            if (idx >= 0 && idx < reachingDefs.size) {
                reachingDefs[idx].SetToBound(isTop: true)
                reachingLoadDefs[idx].SetToBound(isTop: true)
                return true
            }
        }
        return false
    }

    public override func ToString(): String {
        if (IsBottom()) {
            return "Unreachable"
        }
        let defParts = ArrayList<String>()
        let loadParts = ArrayList<String>()
        for (slot in reachingDefs) {
            defParts.add(slot.ToString())
        }
        for (slot in reachingLoadDefs) {
            loadParts.add(slot.ToString())
        }
        return "{ " + JoinStrings(defParts, ", ") + " } { " + JoinStrings(loadParts, ", ") + " }"
    }
}

public class ReachingDefinitionResult {
    public let functionValue: Function
    private let trackedAllocations: ArrayList<Value> = ArrayList<Value>()
    private let allocateIdxMap: HashMap<Int64, Int64>
    private let entryStates: HashMap<Int64, ReachingDefinitionDomain> = HashMap<Int64, ReachingDefinitionDomain>()
    private let exitStates: HashMap<Int64, ReachingDefinitionDomain> = HashMap<Int64, ReachingDefinitionDomain>()

    public init(functionValue: Function, allocateIdxMap: HashMap<Int64, Int64>, trackedAllocations: ArrayList<Value>) {
        this.functionValue = functionValue
        this.allocateIdxMap = allocateIdxMap
        for (allocation in trackedAllocations) {
            this.trackedAllocations.add(allocation)
        }
    }

    public func GetTrackedAllocations(): ArrayList<Value> {
        let out = ArrayList<Value>()
        for (allocation in trackedAllocations) {
            out.add(allocation)
        }
        return out
    }

    public func GetTrackedAllocationIndex(value: Value): Option<Int64> {
        return allocateIdxMap.get(value.nodeId)
    }

    public func GetEntryState(block: Block): Option<ReachingDefinitionDomain> {
        if (let Some(state) <- entryStates.get(block.nodeId)) {
            return state.Clone()
        }
        return None
    }

    public func GetExitState(block: Block): Option<ReachingDefinitionDomain> {
        if (let Some(state) <- exitStates.get(block.nodeId)) {
            return state.Clone()
        }
        return None
    }

    public func SetEntryState(block: Block, state: ReachingDefinitionDomain): Unit {
        entryStates[block.nodeId] = state.Clone()
    }

    public func SetExitState(block: Block, state: ReachingDefinitionDomain): Unit {
        exitStates[block.nodeId] = state.Clone()
    }
}

public class ReachingDefinitionAnalysis <: Analysis<ReachingDefinitionDomain> {
    private let functionValue: Function
    private let allocateIdxMap: HashMap<Int64, Int64> = HashMap<Int64, Int64>()
    private let trackedAllocations: ArrayList<Value> = ArrayList<Value>()
    private let aliasedAllocations: ArrayList<Value> = ArrayList<Value>()

    public init(functionValue: Function) {
        super(functionValue)
        this.functionValue = functionValue
        CollectTrackedAllocations()
    }

    public override func Bottom(): ReachingDefinitionDomain {
        return ReachingDefinitionDomain(allocateIdxMap)
    }

    public func Run(): ReachingDefinitionResult {
        let result = ReachingDefinitionResult(functionValue, allocateIdxMap, trackedAllocations)
        if (let Some(body) <- functionValue.GetBody()) {
            RunOnBody(body, result)
        }
        return result
    }

    public override func InitializeFuncEntryState(state: ReachingDefinitionDomain): Unit {
        state.SetReachable(true)
        state.SetAllTrackedToTop()
    }

    public override func PropagateExpressionEffect(state: ReachingDefinitionDomain, expression: Expression): Unit {
        let kind = expression.GetExprKind()
        if (kind == ExprKind.STORE) {
            HandleStoreExpr(state, expression)
        } else if (kind == ExprKind.LOAD) {
            HandleLoadExpr(state, expression)
        } else if (kind == ExprKind.GET_ELEMENT_REF) {
            HandleGetElemRefExpr(state, expression)
        } else if (kind == ExprKind.STORE_ELEMENT_REF) {
            HandleStoreElemRefExpr(state, expression)
        } else if (kind == ExprKind.APPLY) {
            HandleApplyExpr(state, expression)
        } else if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC || kind == ExprKind.SPAWN ||
            kind == ExprKind.VARRAY_BUILDER) {
            InvalidateAliasedAllocations(state)
        } else if (kind == ExprKind.INTRINSIC) {
            HandleIntrinsicExpr(state, expression)
        }
    }

    public override func PropagateTerminatorEffect(state: ReachingDefinitionDomain, terminator: Expression): Option<Block> {
        let kind = terminator.GetExprKind()
        if (kind == ExprKind.TRY_APPLY) {
            HandleApplyExpr(state, terminator)
        } else if (kind == ExprKind.TRY_INTRINSIC) {
            HandleIntrinsicExpr(state, terminator)
        } else if (kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC ||
            kind == ExprKind.TRY_SPAWN) {
            InvalidateAliasedAllocations(state)
        }
        return None
    }

    public override func HandleVarStateCapturedByLambda(state: ReachingDefinitionDomain, lambda: Lambda): Unit {
        for (captured in GetLambdaCapturedVarsRecursively(lambda)) {
            state.Invalidate(captured)
        }
    }

    private func CollectTrackedAllocations(): Unit {
        if (let Some(body) <- functionValue.GetBody()) {
            let blocks = CollectBlocksRecursively(body)
            for (block in blocks) {
                for (expr in block.GetExpressionsRef()) {
                    if (expr.GetExprKind() == ExprKind.ALLOCATE || expr.GetExprKind() == ExprKind.TRY_ALLOCATE) {
                        if (let Some(result) <- expr.GetResult()) {
                            let allocatedTy: Option<Type> = (expr as AllocateBase).getOrThrow().GetType()
                            if (let Some(ty) <- allocatedTy) {
                                if (CanTrackAllocation(ty)) {
                                    allocateIdxMap[result.nodeId] = trackedAllocations.size
                                    trackedAllocations.add(result)
                                }
                            }
                        }
                    }
                }
            }
            for (allocation in trackedAllocations) {
                let definition = allocation.AsLocalVar().getOrThrow().GetExpr().getOrThrow()
                let group = definition.GetParentBlockGroup().getOrThrow()
                for (user in allocation.GetUsers()) {
                    // A closure can access the slot even when it is passed to an opaque callee.
                    if (let Some(userGroup) <- user.GetParentBlockGroup() && userGroup != group) {
                        aliasedAllocations.add(allocation)
                        break
                    }
                    let kind = user.GetExprKind()
                    if (kind == ExprKind.LOAD || kind == ExprKind.DEBUGEXPR) {
                        continue
                    }
                    if (kind == ExprKind.STORE && user.GetOperand(0).nodeId != allocation.nodeId) {
                        continue
                    }
                    // Writing a field does not publish its base address. The write itself
                    // still invalidates the reaching definitions of the tracked root.
                    if (kind == ExprKind.STORE_ELEMENT_REF &&
                        user.GetOperand(0).nodeId != allocation.nodeId) {
                        continue
                    }
                    // A field reference that is only read (or used by Debug) cannot let
                    // unrelated calls write through it. Keep the normal GetElementRef
                    // invalidation at the point where a mutable field address is formed.
                    if (kind == ExprKind.GET_ELEMENT_REF && IsReadOnlyFieldRefUse(user, group)) {
                        continue
                    }
                    aliasedAllocations.add(allocation)
                    break
                }
            }
        }
    }

    private func IsReadOnlyFieldRefUse(fieldRef: Expression, group: BlockGroup): Bool {
        let result = fieldRef.GetResult() ?? return false
        for (user in result.GetUsers()) {
            if (let Some(userGroup) <- user.GetParentBlockGroup() && userGroup != group) {
                return false
            }
            if (user.GetExprKind() != ExprKind.LOAD && user.GetExprKind() != ExprKind.DEBUGEXPR) {
                return false
            }
        }
        return true
    }

    private func InvalidateAliasedAllocations(state: ReachingDefinitionDomain): Unit {
        // A later direct store does not revoke an escaped address.
        // Keep forwarding local stores, but kill them whenever an alias may write.
        for (allocation in aliasedAllocations) {
            state.Invalidate(allocation)
        }
    }

    private func RunOnBody(body: BlockGroup, result: ReachingDefinitionResult): Unit {
        if (let Some(entryBlock) <- body.GetEntryBlock()) {
            let entryState = Bottom()
            InitializeFuncEntryState(entryState)
            result.SetEntryState(entryBlock, entryState)
            let worklist = ArrayList<Block>()
            worklist.add(entryBlock)
            var worklistIdx: Int64 = 0
            while (worklistIdx < worklist.size) {
                let block = worklist[worklistIdx]
                worklistIdx++
                let state = if (let Some(existing) <- result.GetEntryState(block)) { existing } else { Bottom() }
                for (expr in block.GetExpressionsRef()) {
                    if (let Some(term) <- expr.AsTerminator()) {
                        PropagateTerminatorEffect(state, term)
                    } else {
                        PropagateExpressionEffect(state, expr)
                    }
                }
                result.SetExitState(block, state)
                for (successor in block.GetSuccessors()) {
                    let successorState = if (let Some(oldState) <- result.GetEntryState(successor)) {
                        oldState
                    } else {
                        Bottom()
                    }
                    if (successorState.Join(state)) {
                        result.SetEntryState(successor, successorState)
                        worklist.add(successor)
                    }
                }
            }
        }
        for (block in body.GetBlocksRef()) {
            for (expr in block.GetExpressionsRef()) {
                if (let Some(lambdaExpr) <- (expr as Lambda)) {
                    if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                        RunOnBody(lambdaBody, result)
                    }
                }
            }
        }
    }

    private func HandleStoreExpr(state: ReachingDefinitionDomain, store: Expression): Unit {
        if (store.GetNumOfNonSuccessorOperands() >= 2) {
            if (!allocateIdxMap.contains(store.GetOperand(1).nodeId)) {
                InvalidateAliasedAllocations(state)
            }
            state.UpdateStore(store.GetOperand(1), store)
        }
    }

    private func HandleLoadExpr(state: ReachingDefinitionDomain, load: Expression): Unit {
        if (load.GetNumOfNonSuccessorOperands() >= 1) {
            state.UpdateLoad(load.GetOperand(0), load)
        }
    }

    private func GetRootRefLocation(value: Value): Value {
        var location = value
        while (let Some(local) <- (location as LocalVar)) {
            if (let Some(expr) <- local.GetExpr()) {
                if (let Some(field) <- (expr as GetElementRef)) {
                    location = field.GetLocation()
                    continue
                }
                if (let Some(field) <- (expr as GetElementByName)) {
                    location = field.GetLocation()
                    continue
                }
            }
            break
        }
        return location
    }

    private func IsPathToReadOnlyMember(baseTy: Type, path: ArrayList<UInt64>): Bool {
        let pureTy = baseTy.StripAllRefs()
        if (!pureTy.IsNominal() || path.isEmpty()) {
            return false
        }
        var def = (pureTy as CustomType).getOrThrow().GetCustomTypeDef()
        var i: Int64 = 0
        while (i < path.size) {
            let members = def.GetAllInstanceVars()
            CJC_ASSERT(path[i] < UInt64(members.size))
            let member = members[Int64(path[i])]
            if (member.IsImmutable()) {
                return true
            }
            if (i + 1 == path.size) {
                break
            }
            let memberTy = member.ty.StripAllRefs()
            if (!memberTy.IsNominal()) {
                return false
            }
            def = (memberTy as CustomType).getOrThrow().GetCustomTypeDef()
            i++
        }
        return false
    }

    private func KillTrackedStructReachingDefs(state: ReachingDefinitionDomain, location: Value): Unit {
        if (IsTrackedStructRef(location)) {
            state.Invalidate(location)
        }
    }

    private func HandleGetElemRefExpr(state: ReachingDefinitionDomain, expression: Expression): Unit {
        let field = (expression as GetElementRef).getOrThrow()
        // A readonly receiver does not make a mutable field immutable.
        if (IsPathToReadOnlyMember(field.GetLocation().GetType().getOrThrow(), field.GetPath())) {
            return
        }
        KillTrackedStructReachingDefs(state, GetRootRefLocation(field.GetLocation()))
    }

    private func HandleStoreElemRefExpr(state: ReachingDefinitionDomain, storeElemRef: Expression): Unit {
        // Preserve the existing escaped-address invalidation in addition to canonical root tracking.
        InvalidateAliasedAllocations(state)
        state.Invalidate(GetRootRefLocation(storeElemRef.GetOperand(1)))
    }

    private func HandleApplyExpr(state: ReachingDefinitionDomain, apply: Expression): Unit {
        InvalidateAliasedAllocations(state)
        if (let Some(callee) <- (apply.GetOperand(0) as Function)) {
            if (callee.IsMemberFunc() && !callee.TestAttr(Attribute.STATIC)) {
                CJC_ASSERT(apply.GetNumOfNonSuccessorOperands() > 1)
                KillTrackedStructReachingDefs(state, GetRootRefLocation(apply.GetOperand(1)))
            }
        }
    }

    private func HandleIntrinsicExpr(state: ReachingDefinitionDomain, intrinsic: Expression): Unit {
        InvalidateAliasedAllocations(state)
        if (GetIntrinsicKind(intrinsic) == IntrinsicKind.INOUT_PARAM) {
            CJC_ASSERT(intrinsic.GetNumOfNonSuccessorOperands() == 1)
            state.Invalidate(GetRootRefLocation(intrinsic.GetOperand(0)))
        }
    }

    private func CanTrackAllocation(allocatedTy: Type): Bool {
        if (allocatedTy.IsClass() || allocatedTy.IsVArray() || allocatedTy.IsGeneric()) {
            return false
        }
        if (let Some(structTy) <- (allocatedTy as StructType)) {
            if (structTy.GetStructDef().IsCStruct()) {
                return false
            }
        }
        return true
    }

    private func IsTrackedStructRef(value: Value): Bool {
        if (!allocateIdxMap.contains(value.nodeId)) {
            return false
        }
        if (let Some(valueTy) <- value.GetType()) {
            return valueTy.StripAllRefs().IsStruct()
        }
        return false
    }
}

private func GetIntrinsicKind(expr: Expression): IntrinsicKind {
    if (let Some(intrinsic) <- (expr as Intrinsic)) {
        return intrinsic.GetIntrinsicKind()
    }
    if (let Some(tryIntrinsic) <- (expr as TryIntrinsic)) {
        return tryIntrinsic.GetIntrinsicKind()
    }
    return IntrinsicKind.NOT_INTRINSIC
}

private func CollectBlocksRecursively(body: BlockGroup): ArrayList<Block> {
    let out = ArrayList<Block>()
    CollectBlocksRecursively(body, out)
    return out
}

private func CollectBlocksRecursively(body: BlockGroup, out: ArrayList<Block>): Unit {
    for (block in body.GetBlocksRef()) {
        var hasBlock = false
        for (item in out) {
            if (refEq(item, block)) {
                hasBlock = true
                break
            }
        }
        if (!hasBlock) {
            out.add(block)
        }
        for (expr in block.GetExpressionsRef()) {
            if (let Some(lambdaExpr) <- (expr as Lambda)) {
                if (let Some(lambdaBody) <- lambdaExpr.GetBody()) {
                    CollectBlocksRecursively(lambdaBody, out)
                }
            }
        }
    }
}
