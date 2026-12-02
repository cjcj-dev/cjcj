package cjcj::chir

import std.collection.*
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, IsDebugAssertEnabled, OverflowStrategy, StaticCast}
import std.sync.AtomicInt64

private let gLambdaClonedIdx = AtomicInt64(0)

private func GetAllSuperClassDefs(def: ClassDef, allSuperDefs: HashSet<CustomTypeDef>): Unit {
    for (parent in def.GetImplementedInterfaceDefs()) {
        allSuperDefs.add(parent)
        GetAllSuperClassDefs(parent, allSuperDefs)
    }
    if (let Some(superClass) <- def.GetSuperClassDef()) {
        allSuperDefs.add(superClass)
        GetAllSuperClassDefs(superClass, allSuperDefs)
    }
    for (extendDef in def.GetExtends()) {
        for (parent in extendDef.GetImplementedInterfaceDefs()) {
            allSuperDefs.add(parent)
            GetAllSuperClassDefs(parent, allSuperDefs)
        }
    }
}

public open class Expression <: Base & Hashable & Equatable<Expression> {
    private let kind: ExprKind
    // Successors share the operand index space. Only indices >= 2 use the spill list.
    private var op0: Option<Value> = None
    private var op1: Option<Value> = None
    private var extraOps: Option<ArrayList<Value>> = None
    private var opCount: Int64 = 0
    private var firstSuccessorIdx: Int64 = 0
    private var blockGroupsOpt: Option<ArrayList<BlockGroup>> = None
    private var parent: Option<Block> = None
    private var inBlock: Bool = false
    private var result: Option<LocalVar> = None
    private var operandsAndGroupsConnected: Bool = false

    public init(kind: ExprKind, parent: Option<Block>) {
        super()
        this.kind = kind
        this.parent = parent
    }

    public init(kind: ExprKind, operand: Value, parent: Option<Block>) {
        this(kind, parent)
        op0 = operand
        opCount = 1
        firstSuccessorIdx = if (operand.IsBlock()) { 0 } else { 1 }
    }

    public init(kind: ExprKind, first: Value, second: Value, parent: Option<Block>) {
        this(kind, first, parent)
        op1 = second
        opCount = 2
        if (firstSuccessorIdx == 1 && !second.IsBlock()) { firstSuccessorIdx++ }
    }

    protected init(kind: ExprKind, first: Value, second: Value, third: Value, parent: Option<Block>) {
        this(kind, first, second, parent)
        let spill = ArrayList<Value>(1)
        spill.add(third)
        extraOps = spill
        opCount = 3
        if (firstSuccessorIdx == 2 && !third.IsBlock()) { firstSuccessorIdx++ }
    }

    protected init(kind: ExprKind, first: Value, second: Value, successBlock: Block, errorBlock: Block,
        parent: Option<Block>) {
        this(kind, first, second, parent)
        let spill = ArrayList<Value>(2)
        spill.add(successBlock)
        spill.add(errorBlock)
        extraOps = spill
        opCount = 4
    }

    public init(kind: ExprKind, operands: ArrayList<Value>, blockGroups: ArrayList<BlockGroup>,
        parent: Option<Block>) {
        this(kind, operands, parent)
        if (!blockGroups.isEmpty()) { blockGroupsOpt = ArrayList<BlockGroup>(blockGroups) }
    }

    // The variable-length forms share one pass and allocate exactly the suffix.
    protected init(kind: ExprKind, parent: Option<Block>, values!: Option<ArrayList<Value>>, first!: Option<Value> = None,
        second!: Option<Value> = None,
        successors!: Option<ArrayList<Block>> = None) {
        super()
        this.kind = kind
        this.parent = parent
        let prefix: Int64 = if (second.isSome()) { 2 } else if (first.isSome()) { 1 } else { 0 }
        let valueEnd = prefix + (values?.size ?? 0)
        opCount = valueEnd + (successors?.size ?? 0)
        if (opCount > 2) { extraOps = ArrayList<Value>(opCount - 2) }
        for (i in 0..opCount) {
            let operand: Value = if (i < prefix) {
                if (i == 0) { first.getOrThrow() } else { second.getOrThrow() }
            } else if (i < valueEnd) {
                values.getOrThrow()[i - prefix]
            } else {
                successors.getOrThrow()[i - valueEnd]
            }
            if (i == 0) {
                op0 = operand
            } else if (i == 1) {
                op1 = operand
            } else {
                extraOps.getOrThrow().add(operand)
            }
            if (firstSuccessorIdx == i && !operand.IsBlock()) { firstSuccessorIdx++ }
        }
    }

    public init(kind: ExprKind, operands: ArrayList<Value>, parent: Option<Block>) {
        this(kind, parent, values: operands)
    }

    private func StoreOperand(value: Value): Unit {
        if (opCount == 0) {
            op0 = Some(value)
        } else if (opCount == 1) {
            op1 = Some(value)
        } else if (let Some(ops) <- extraOps) {
            ops.add(value)
        } else {
            let ops = ArrayList<Value>(1)
            ops.add(value)
            extraOps = Some(ops)
        }
        opCount++
    }

    private func SetStoredOperand(index: Int64, value: Value): Unit {
        if (index == 0) {
            op0 = Some(value)
        } else if (index == 1) {
            op1 = Some(value)
        } else {
            extraOps.getOrThrow()[index - 2] = value
        }
    }

    public operator func ==(right: Expression): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Expression): Bool {
        return nodeId != right.nodeId
    }

    public func GetExprKind(): ExprKind { return kind }
    public func GetExprKindName(): String { return ExprKindName(kind) }
    public func GetExprMajorKind(): ExprMajorKind { return ExprKindMajor(kind) }

    public func IsApply(): Bool { return kind == ExprKind.APPLY }
    public func IsTryApply(): Bool { return kind == ExprKind.TRY_APPLY }
    public func IsBinaryExpr(): Bool { return GetExprMajorKind() == ExprMajorKind.BINARY_EXPR }
    public func IsConstant(): Bool { return kind == ExprKind.CONSTANT }
    public func IsDebug(): Bool { return kind == ExprKind.DEBUGEXPR }
    public func IsDynamicDispatch(): Bool { return kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC }
    public func IsField(): Bool { return kind == ExprKind.FIELD }
    public func IsFuncCall(): Bool { return kind == ExprKind.APPLY || kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC }
    public func IsTryUnaryExpression(): Bool { return kind == ExprKind.TRY_NEG }
    public func IsTryBinaryExpression(): Bool {
        let index = ExprKindIndex(kind)
        return index >= ExprKindIndex(ExprKind.TRY_ADD) &&
            index <= ExprKindIndex(ExprKind.TRY_RSHIFT)
    }
    public func IsInvoke(): Bool { return kind == ExprKind.INVOKE }
    public func IsInvokeStaticBase(): Bool {
        return kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
    }
    public func IsLambda(): Bool { return kind == ExprKind.LAMBDA }
    public func IsLoad(): Bool { return kind == ExprKind.LOAD }
    public func IsTerminator(): Bool { return GetExprMajorKind() == ExprMajorKind.TERMINATOR }
    public func IsNumericCast(): Bool { return kind == ExprKind.NUMERIC_CAST }
    public func IsTypeCast(): Bool { return (this as TypeCast).isSome() }
    public func IsUnaryExpr(): Bool { return GetExprMajorKind() == ExprMajorKind.UNARY_EXPR }

    // Canonical Expression.cpp: paired successors exist only on throwing expressions.
    public func GetSuccessAndErrorBlocks(): (Option<Block>, Option<Block>) {
        if (IsTryBinaryExpression() || IsTryUnaryExpression() ||
            kind == ExprKind.TRY_APPLY || kind == ExprKind.TRY_INVOKE ||
            kind == ExprKind.TRY_INVOKESTATIC || kind == ExprKind.TRY_SPAWN ||
            kind == ExprKind.TRY_NUMERIC_CAST || kind == ExprKind.TRY_INTRINSIC ||
            kind == ExprKind.TRY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE) {
            return (Some(GetSuccessor(0)), Some(GetSuccessor(1)))
        }
        return (None, None)
    }

    public func IsConstantNull(): Bool {
        if (let Some(constant) <- (this as Constant)) {
            return constant.IsNullLit()
        }
        return false
    }

    public func IsConstantBool(): Bool {
        if (let Some(constant) <- (this as Constant)) {
            return constant.IsBoolLit()
        }
        return false
    }

    public func IsConstantInt(): Bool {
        if (let Some(constant) <- (this as Constant)) {
            return constant.IsIntLit()
        }
        return false
    }

    public func IsConstantFloat(): Bool {
        if (let Some(constant) <- (this as Constant)) {
            return constant.IsFloatLit()
        }
        return false
    }

    public func IsConstantString(): Bool {
        if (let Some(constant) <- (this as Constant)) {
            return constant.IsStringLit()
        }
        return false
    }

    public func HasExceptionBranch(): Bool {
        return kind == ExprKind.TRY_APPLY || kind == ExprKind.TRY_INVOKE ||
            kind == ExprKind.TRY_INVOKESTATIC ||
            IsTryUnaryExpression() || IsTryBinaryExpression() ||
            kind == ExprKind.TRY_SPAWN ||
            kind == ExprKind.TRY_NUMERIC_CAST || kind == ExprKind.TRY_INTRINSIC ||
            kind == ExprKind.TRY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
    }

    // Preserve the mutable snapshot API for callers that need a list.
    public func GetBlockGroups(): ArrayList<BlockGroup> {
        return GetBlockGroupsOrNone() ?? ArrayList<BlockGroup>(0)
    }

    public func GetBlockGroupsOrNone(): Option<ArrayList<BlockGroup>> {
        if (let Some(groups) <- blockGroupsOpt) {
            return Some(ArrayList<BlockGroup>(groups))
        }
        return None
    }

    internal func GetBlockGroupsRef(): Option<ArrayList<BlockGroup>> {
        return blockGroupsOpt
    }

    public func GetBlockGroup(idx: Int64): BlockGroup {
        if (let Some(groups) <- blockGroupsOpt) {
            return groups[idx]
        }
        throw IndexOutOfBoundsException("block group index ${idx} out of bounds (size 0)")
    }

    public func GetNumOfBlockGroups(): Int64 {
        if (let Some(groups) <- blockGroupsOpt) {
            return groups.size
        }
        return 0
    }

    public func AppendBlockGroup(group: BlockGroup): Unit {
        if (let Some(groups) <- blockGroupsOpt) {
            groups.add(group)
        } else {
            let groups = ArrayList<BlockGroup>(1)
            groups.add(group)
            blockGroupsOpt = Some(groups)
        }
        group.SetOwnerExpression(this)
    }

    public func ClearBlockGroups(): Unit {
        blockGroupsOpt = None
    }

    public func GetResult(): Option<LocalVar> {
        return result
    }

    public func SetResult(value: LocalVar): Unit {
        result = value
    }

    public func ConnectOperandsAndGroups(): Unit {
        if (operandsAndGroupsConnected) {
            return
        }
        operandsAndGroupsConnected = true
        var idx: Int64 = 0
        while (idx < opCount) {
            StoredOperand(idx).AddUserOnly(this)
            idx++
        }
        if (let Some(groups) <- blockGroupsOpt) {
            for (group in groups) {
                group.SetOwnerExpression(this)
            }
        }
    }

    protected func MarkOperandsAndGroupsConnected(): Unit {
        operandsAndGroupsConnected = true
    }

    public func GetResultType(): Option<Type> {
        if (let Some(value) <- result) {
            return value.GetType()
        }
        return None
    }

    public func GetParentBlock(): Option<Block> {
        return parent
    }

    public func SetParent(newParent: Block): Unit {
        parent = newParent
    }

    public func ClearParent(): Unit {
        parent = None
    }

    internal func IsInBlock(): Bool {
        return inBlock
    }

    internal func SetInBlock(attached: Bool): Unit {
        inBlock = attached
    }

    private func RecomputeFirstSuccessorIdx(): Unit {
        var first: Int64 = 0
        while (first < opCount && !StoredOperand(first).IsBlock()) {
            first++
        }
        firstSuccessorIdx = first
    }

    public func GetParentBlockGroup(): Option<BlockGroup> {
        if (let Some(parentBlock) <- parent) {
            return parentBlock.GetParentBlockGroup()
        }
        return None
    }

    public func GetFuncOrLambdaBody(): Option<BlockGroup> {
        if (let Some(lambdaExpr) <- (this as Lambda)) {
            return lambdaExpr.GetBody()
        }
        if (let Some(group) <- GetParentBlockGroup()) {
            return group.GetFuncOrLambdaBody()
        }
        return None
    }

    public func GetTopLevelFunc(): Option<Function> {
        if (let Some(group) <- GetParentBlockGroup()) {
            return group.GetTopLevelFunc()
        }
        return None
    }

    public func GetSuccessorIndex(index: Int64): Int64 {
        return firstSuccessorIdx + index
    }

    public func GetNumOfNonSuccessorOperands(): Int64 { return firstSuccessorIdx }

    public func GetNonSuccessorOperands(): ArrayList<Value> {
        let out = ArrayList<Value>(firstSuccessorIdx)
        for (i in 0..firstSuccessorIdx) { out.add(StoredOperand(i)) }
        return out
    }

    public func GetSuccessors(): ArrayList<Block> {
        let succCount = opCount - firstSuccessorIdx
        if (succCount <= 0) {
            return ArrayList<Block>(0)
        }
        let out = ArrayList<Block>(succCount)
        var index: Int64 = firstSuccessorIdx
        while (index < opCount) {
            if (let Some(block) <- StoredOperand(index).AsBlock()) { out.add(block) }
            index++
        }
        return out
    }

    public func GetNumOfSuccessor(): Int64 { return opCount - firstSuccessorIdx }
    public func GetSuccessor(index: Int64): Block { return StoredOperand(firstSuccessorIdx + index).AsBlock().getOrThrow() }

    public func ReplaceSuccessor(oldBlock: Block, newBlock: Block): Unit {
        for (index in 0..GetNumOfSuccessor()) {
            if (GetSuccessor(index).nodeId == oldBlock.nodeId) { ReplaceSuccessor(index, newBlock) }
        }
    }

    public func ReplaceSuccessor(index: Int64, newBlock: Block): Unit {
        ReplaceOperand(firstSuccessorIdx + index, newBlock)
    }

    private func UpdateSuccessorPredecessors(source: Block, adding: Bool): Unit {
        for (i in firstSuccessorIdx..opCount) {
            if (let Some(block) <- StoredOperand(i).AsBlock()) {
                if (adding) { block.AddPredecessor(source) } else { block.RemovePredecessor(source) }
            }
        }
    }

    public func SyncSuccessorPredecessors(): Unit {
        if (let Some(parentBlock) <- parent) { UpdateSuccessorPredecessors(parentBlock, true) }
    }

    public open func GetNumOfOperands(): Int64 {
        return opCount
    }

    public open func GetOperand(idx: Int64): Value {
        if (IsDebugAssertEnabled()) { CJC_ASSERT(idx < firstSuccessorIdx) }
        return StoredOperand(idx)
    }

    internal func StoredOperand(idx: Int64): Value {
        if (idx < 0 || idx >= opCount) {
            throw IndexOutOfBoundsException("operand index ${idx} out of bounds (size ${opCount})")
        }
        if (idx == 0) {
            return op0.getOrThrow()
        }
        if (idx == 1) {
            return op1.getOrThrow()
        }
        return extraOps.getOrThrow()[idx - 2]
    }

    public open func GetOperands(): ArrayList<Value> {
        let out = ArrayList<Value>(opCount)
        var idx: Int64 = 0
        while (idx < opCount) {
            out.add(StoredOperand(idx))
            idx++
        }
        return out
    }

    // FreeMemoryInFunc iterates this snapshot before clearing the inline slots.
    internal func GetOperandsRef(): ArrayList<Value> { return GetOperands() }

    internal func ClearOperandsOnly(): Unit {
        op0 = None
        op1 = None
        extraOps = None
        opCount = 0
        firstSuccessorIdx = 0
    }

    public open func ReplaceOperand(idx: Int64, newOperand: Value): Unit {
        let oldOperand = StoredOperand(idx)
        if (oldOperand.nodeId == newOperand.nodeId) {
            return
        }
        let blockChanged = oldOperand.IsBlock() != newOperand.IsBlock()
        SetStoredOperand(idx, newOperand)
        if (blockChanged) {
            RecomputeFirstSuccessorIdx()
        }
        if (let Some(newBlock) <- newOperand.AsBlock()) {
            newBlock.AddPredecessor(parent.getOrThrow())
        } else {
            newOperand.AddUserOnly(this)
        }
        var stillUsed = false
        var scanIdx: Int64 = 0
        while (scanIdx < opCount) {
            if (StoredOperand(scanIdx).nodeId == oldOperand.nodeId) {
                stillUsed = true
                break
            }
            scanIdx++
        }
        if (stillUsed) {
            if (oldOperand.IsBlock()) {
                return
            }
            oldOperand.RemoveUserOccurrenceOnly(this)
            return
        }
        if (let Some(oldBlock) <- oldOperand.AsBlock()) {
            oldBlock.RemovePredecessor(parent.getOrThrow())
        } else {
            oldOperand.RemoveUserOnly(this)
        }
    }

    public open func ReplaceOperand(oldOperand: Value, newOperand: Value): Unit {
        if (oldOperand.nodeId == newOperand.nodeId) {
            return
        }
        let blockChanged = oldOperand.IsBlock() != newOperand.IsBlock()
        var found = false
        var replacedCount: Int64 = 0
        var idx: Int64 = 0
        while (idx < opCount) {
            if (StoredOperand(idx).nodeId == oldOperand.nodeId) {
                SetStoredOperand(idx, newOperand)
                found = true
                replacedCount++
            }
            idx++
        }
        if (!found) {
            return
        }
        if (blockChanged) {
            RecomputeFirstSuccessorIdx()
        }
        if (let Some(oldBlock) <- oldOperand.AsBlock()) {
            oldBlock.RemovePredecessor(parent.getOrThrow())
        } else {
            var removedCount: Int64 = 0
            while (removedCount < replacedCount) {
                oldOperand.RemoveUserOccurrenceOnly(this)
                removedCount++
            }
        }
        if (let Some(newBlock) <- newOperand.AsBlock()) {
            newBlock.AddPredecessor(parent.getOrThrow())
        } else {
            var addedCount: Int64 = 0
            while (addedCount < replacedCount) {
                newOperand.AddUserOnly(this)
                addedCount++
            }
        }
    }

    public func AppendOperand(op: Value): Unit {
        if (firstSuccessorIdx == opCount && !op.IsBlock()) {
            firstSuccessorIdx++
        }
        StoreOperand(op)
        op.AddUserOnly(this)
    }

    internal func RemoveOperand(idx: Int64): Unit {
        if (this.IsTerminator() || (this is Terminator)) {
            throw IllegalArgumentException("RemoveOperand is not supported on Terminator")
        }
        let removed = StoredOperand(idx)
        for (i in idx..(opCount - 1)) { SetStoredOperand(i, StoredOperand(i + 1)) }
        opCount--
        if (opCount == 0) {
            op0 = None
        } else if (opCount == 1) {
            op1 = None
        } else if (opCount == 2) {
            extraOps = None
        } else {
            extraOps.getOrThrow().remove(at: opCount - 2)
        }
        RecomputeFirstSuccessorIdx()
        if (let Some(block) <- removed.AsBlock()) {
            for (i in 0..opCount) {
                if (StoredOperand(i).nodeId == removed.nodeId) { return }
            }
            if (inBlock) { block.RemovePredecessor(parent.getOrThrow()) }
            block.RemoveUserOnly(this)
        } else {
            removed.RemoveUserOccurrenceOnly(this)
        }
    }

    internal func HasOperandSpill(): Bool { return extraOps.isSome() }

    public func EraseOperands(): Unit {
        var idx: Int64 = 0
        while (idx < opCount) {
            let operand = StoredOperand(idx)
            if (operand.IsBlock()) {
                // DetachFromBlockOnly owns CFG predecessor removal; preserve
                // the all-match user cleanup for this relation.
                operand.RemoveUserOnly(this)
            } else {
                operand.RemoveUserOccurrenceOnly(this)
            }
            idx++
        }
        ClearOperandsOnly()
    }

    public func MoveAfter(expr: Expression): Unit {
        if (let Some(targetBlock) <- expr.GetParentBlock()) {
            DetachFromBlockOnly()
            let exprList = targetBlock.GetExpressionsRef()
            var idx: Int64 = 0
            while (idx < exprList.size) {
                if (exprList[idx].nodeId == expr.nodeId) {
                    exprList.add(this, at: idx + 1)
                    SetParent(targetBlock)
                    SetInBlock(true)
                    if (let Some(terminator) <- (this as Terminator)) {
                        terminator.UpdateSuccessorPredecessors(targetBlock, true)
                    }
                    return
                }
                idx++
            }
            targetBlock.AppendExpression(this)
        }
    }

    public func MoveBefore(expr: Expression): Unit {
        if (let Some(targetBlock) <- expr.GetParentBlock()) {
            DetachFromBlockOnly()
            let exprList = targetBlock.GetExpressionsRef()
            var idx: Int64 = 0
            while (idx < exprList.size) {
                if (exprList[idx].nodeId == expr.nodeId) {
                    exprList.add(this, at: idx)
                    SetParent(targetBlock)
                    SetInBlock(true)
                    return
                }
                idx++
            }
            targetBlock.InsertExprIntoHead(this)
        }
    }

    public func MoveTo(block: Block): Unit {
        let parentBlock = parent ?? throw IllegalStateException("expression has no parent block")
        if (IsDebugAssertEnabled()) {
            CJC_ASSERT(refEq(GetParentBlockGroup().getOrThrow(), block.GetParentBlockGroup().getOrThrow()))
        }
        parentBlock.RemoveExprOnly(this)
        if (let Some(term) <- AsTerminator()) {
            term.UpdateSuccessorPredecessors(parentBlock, false)
        }
        block.AppendExpression(this)
    }

    public open func DetachFromBlockOnly(): Unit {
        if (let Some(parentBlock) <- parent) {
            if (GetNumOfSuccessor() > 0) {
                UpdateSuccessorPredecessors(parentBlock, false)
            }
            if (inBlock) {
                parentBlock.RemoveExprOnly(this)
            }
        }
        parent = None
        inBlock = false
    }

    public open func RemoveSelfFromBlock(): Unit {
        DetachFromBlockOnly()
        EraseOperands()
    }

    public open func ReplaceWith(newExpr: Expression): Unit {
        if (let Some(newParent) <- newExpr.GetParentBlock()) {
            if (newExpr.IsInBlock()) {
                if (newExpr.GetNumOfSuccessor() > 0) {
                    newExpr.UpdateSuccessorPredecessors(newParent, false)
                }
                newParent.RemoveExprOnly(newExpr)
            }
            newExpr.ClearParent()
        }
        let oldParent = parent
        if (let Some(parentBlock) <- oldParent) {
            if (GetNumOfSuccessor() > 0) {
                UpdateSuccessorPredecessors(parentBlock, false)
            }
            let exprList = parentBlock.GetExpressionsRef()
            var idx: Int64 = 0
            while (idx < exprList.size) {
                if (exprList[idx].nodeId == nodeId) {
                    exprList[idx] = newExpr
                    inBlock = false
                    newExpr.SetParent(parentBlock)
                    newExpr.SetInBlock(true)
                    break
                }
                idx++
            }
            // Register new successor predecessors after installing newExpr into parentBlock
            // so Block.AddPredecessor reads newExpr from parentBlock.GetTerminator() for users.
            if (newExpr.GetNumOfSuccessor() > 0) {
                newExpr.UpdateSuccessorPredecessors(parentBlock, true)
            }
        }
        if (let Some(oldResult) <- result) {
            if (let Some(newResult) <- newExpr.GetResult()) {
                oldResult.ReplaceWith(newResult)
            }
        }
        parent = None
        inBlock = false
        EraseOperands()
    }

    public open func OperandsToString(): String {
        return ValueIdVecToString("", GetOperands(), "", hasExceptionBranch: HasExceptionBranch())
    }

    public open func AddExtraComment(): String { return "" }

    protected func CommentToString(): String {
        let comments = ArrayList<String>(0)
        let baseComment = BaseCommentToString()
        if (!baseComment.isEmpty()) {
            comments.add(baseComment)
        }
        let extra = AddExtraComment()
        if (!extra.isEmpty()) {
            comments.add(extra)
        }
        return CommentToString(comments)
    }

    public open func Clone(builder: CHIRBuilder, parent: Block): Expression {
        if (kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
            return builder.CreateRegionBoundary(kind, parent)
        }
        let clonedOperands = GetOperands()
        return builder.CreateExpression(kind, None, clonedOperands, parent)
    }

    public func AsTerminator(): Option<Expression> { return if (IsTerminator()) { Some(this) } else { None } }

    public func ToString(indent: Int64): String {
        var out = IndentToString(indent)
        if (let Some(res) <- result) {
            if (res.IsRetValue()) {
                out += "[ret] "
            }
            out += res.GetIdentifier()
            let srcName = res.GetSrcCodeIdentifier()
            if (!srcName.isEmpty()) {
                out += "[" + srcName + "]"
            }
            out += ": " + res.GetType().getOrThrow().ToString() + " = "
        }
        out += GetExprKindName()
        if (kind == ExprKind.LAMBDA) {
            out += (this as Lambda).getOrThrow().LambdaOperandsToString(indent)
        } else {
            out += "(" + OperandsToString() + ")"
        }
        out += CommentToString()
        if (let Some(groups) <- blockGroupsOpt) {
            for (group in groups) {
                out += "\n" + group.ToString(indent)
            }
        }
        return out
    }

    public func Dump(): Unit {
        println(ToString(0))
    }
}

func GetOperands(expression: Expression): ArrayList<Value> {
    let operands = expression.GetOperands()
    if (let Some(constant) <- (expression as Constant)) {
        let value = constant.GetValue()
        var already = false
        for (operand in operands) {
            if (refEq(operand, value)) {
                already = true
                break
            }
        }
        if (!already) {
            operands.add(value)
        }
    }
    if (let Some(terminator) <- expression.AsTerminator()) {
        for (successor in terminator.GetSuccessors()) {
            var already = false
            for (operand in operands) {
                if (refEq(operand, successor)) {
                    already = true
                    break
                }
            }
            if (!already) {
                operands.add(successor)
            }
        }
    }
    return operands
}

public open class UnaryExpressionBase <: Expression {
    protected init(kind: ExprKind, operand: Value, parent: Option<Block>, strategy: OverflowStrategy) {
        super(kind, operand, parent)
        this.overflowStrategy = strategy
    }

    protected var overflowStrategy: OverflowStrategy

    public init(opKind: UnaryExprKind, operand: Value, successors: ArrayList<Block>, parent: Option<Block>,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA, isTry!: Bool = false) {
        super(ToExprKind(opKind, isTry), parent, values: None, first: operand, successors: successors)
        this.overflowStrategy = overflowStrategy
    }

    public func GetOpKind(): ExprKind { return PlainExprKind(GetExprKind()) }

    public func GetOverflowStrategy(): OverflowStrategy { return overflowStrategy }

    public func SetOverflowStrategy(strategy: OverflowStrategy): Unit { overflowStrategy = strategy }

    public override func AddExtraComment(): String {
        if (overflowStrategy != OverflowStrategy.NA) {
            return OverflowToString(overflowStrategy)
        }
        return ""
    }
}

public class UnaryExpression <: UnaryExpressionBase {
    public init(kind: ExprKind, operand: Value, parent: Option<Block>,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA) {
        super(ToExprKind(ToUnaryExprKind(kind), false), operand, parent, overflowStrategy)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateUnaryExpression(GetExprKind(), GetResult().getOrThrow().GetType().getOrThrow(), GetOperand(0), parent,
            overflowStrategy: GetOverflowStrategy())
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class BinaryExpressionBase <: Expression {
    protected init(kind: ExprKind, left: Value, right: Value, parent: Option<Block>, strategy: OverflowStrategy) {
        super(kind, left, right, parent)
        this.overflowStrategy = strategy
    }

    protected var overflowStrategy: OverflowStrategy

    public init(opKind: BinaryExprKind, left: Value, right: Value, successors: ArrayList<Block>, parent: Option<Block>,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA, isTry!: Bool = false) {
        super(ToExprKind(opKind, isTry), parent, values: None, first: left, second: right, successors: successors)
        this.overflowStrategy = overflowStrategy
    }

    public func GetLHSOperand(): Value { return GetOperand(0) }

    public func GetRHSOperand(): Value { return GetOperand(1) }

    public func GetOpKind(): ExprKind { return PlainExprKind(GetExprKind()) }

    public func GetOverflowStrategy(): OverflowStrategy { return overflowStrategy }

    public func SetOverflowStrategy(strategy: OverflowStrategy): Unit { overflowStrategy = strategy }

    public override func AddExtraComment(): String {
        if (overflowStrategy != OverflowStrategy.NA) {
            return OverflowToString(overflowStrategy)
        }
        return ""
    }
}

public class BinaryExpression <: BinaryExpressionBase {
    public init(kind: ExprKind, left: Value, right: Value, parent: Option<Block>,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA) {
        super(ToExprKind(ToBinaryExprKind(kind), false), left, right, parent, overflowStrategy)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateBinaryExpression(GetExprKind(), GetResult().getOrThrow().GetType().getOrThrow(), GetOperand(0), GetOperand(1),
            parent, overflowStrategy: GetOverflowStrategy())
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Constant <: Expression {
    public init(literal: LiteralValue, parent: Option<Block>) {
        super(ExprKind.CONSTANT, literal, parent)
    }

    public func GetValue(): LiteralValue {
        CJC_ASSERT(GetOperand(0).IsLiteral())
        return StaticCast<LiteralValue>(GetOperand(0))
    }
    public func GetBoolLitVal(): Bool {
        let boolLiteral = (GetValue() as BoolLiteral) ?? throw IllegalStateException("constant is not a bool literal")
        return boolLiteral.GetVal()
    }
    public func GetFloatLitVal(): Float64 {
        let floatLiteral = (GetValue() as FloatLiteral) ?? throw IllegalStateException("constant is not a float literal")
        return floatLiteral.GetVal()
    }
    public func GetRuneLitVal(): Rune {
        let runeLiteral = (GetValue() as RuneLiteral) ?? throw IllegalStateException("constant is not a rune literal")
        return runeLiteral.GetVal()
    }
    public func GetSignedIntLitVal(): Int64 {
        let intLiteral = (GetValue() as IntLiteral) ?? throw IllegalStateException("constant is not an int literal")
        return intLiteral.GetSignedVal()
    }
    public func GetStringLitVal(): String {
        let stringLiteral = (GetValue() as StringLiteral) ?? throw IllegalStateException("constant is not a string literal")
        return stringLiteral.GetVal()
    }
    public func GetUnsignedIntLitVal(): UInt64 {
        let intLiteral = (GetValue() as IntLiteral) ?? throw IllegalStateException("constant is not an int literal")
        return intLiteral.GetUnsignedVal()
    }
    public func IsNullLit(): Bool { return GetValue().IsNullLit() }
    public func IsBoolLit(): Bool { return GetValue().IsBoolLit() }
    public func IsIntLit(): Bool { return GetValue().IsIntLit() }
    public func IsFloatLit(): Bool { return GetValue().IsFloatLit() }
    public func IsRuneLit(): Bool { return GetValue().IsRuneLit() }
    public func IsSignedIntLit(): Bool {
        if (!IsIntLit()) {
            return false
        }
        return StaticCast<IntLiteral>(GetValue()).IsSigned()
    }
    public func IsUnSignedIntLit(): Bool {
        if (!IsIntLit()) {
            return false
        }
        return !IsSignedIntLit()
    }
    public func IsStringLit(): Bool { return GetValue().IsStringLit() }
    public func IsUnitLit(): Bool { return GetValue().IsUnitLit() }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        // Literal payloads are immutable, but their Value users and type are not.
        // Each cloned constant must own its literal before CreateConstant adds a user.
        let litVal: LiteralValue = match (GetValue().literalKind) {
            case LiteralKind.NULL => NullLiteral()
            case LiteralKind.BOOL => BoolLiteral(GetBoolLitVal())
            case LiteralKind.INT => IntLiteral(GetUnsignedIntLitVal())
            case LiteralKind.FLOAT => FloatLiteral(GetFloatLitVal())
            case LiteralKind.RUNE => RuneLiteral(GetRuneLitVal())
            case LiteralKind.STRING => StringLiteral(GetStringLitVal())
            case LiteralKind.UNIT => UnitLiteral()
        }
        if (!GetValue().IsNullLit()) {
            // Preserve metadata previously retained by sharing the non-null Value.
            // Null keeps its existing fresh-value behavior.
            litVal.SetIdentifier(GetValue().GetIdentifier())
            litVal.CopyBaseInfoFrom(GetValue())
            litVal.AppendAttributeInfo(GetValue().GetAttributeInfo())
        }
        let cloned = builder.CreateConstant(GetResult().getOrThrow().GetType().getOrThrow(), litVal, parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class AllocateBase <: Expression {
    protected init(kind: ExprKind, ty: Type, parent: Option<Block>) {
        super(kind, parent)
        allocatedType = ty
    }

    private var allocatedType: Type

    protected init(kind: ExprKind, ty: Type, successors: ArrayList<Block>, parent: Option<Block>) {
        super(kind, parent, values: None, successors: successors)
        allocatedType = ty
    }

    public func GetType(): Type {
        return allocatedType
    }

    public func SetType(ty: Type): Unit {
        allocatedType = ty
    }

    public override func OperandsToString(): String {
        return allocatedType.ToString()
    }

}

public class Allocate <: AllocateBase {
    public init(ty: Type, parent: Option<Block>) {
        super(ExprKind.ALLOCATE, ty, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateAllocate(GetResult().getOrThrow().GetType().getOrThrow(), GetType(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Load <: Expression {
    public init(location: Value, parent: Option<Block>) {
        super(ExprKind.LOAD, location, parent)
    }

    public func GetLocation(): Value {
        return GetOperand(0)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateLoad(GetResult().getOrThrow().GetType().getOrThrow(), GetLocation(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Store <: Expression {
    public init(value: Value, location: Value, parent: Option<Block>) {
        super(ExprKind.STORE, value, location, parent)
    }

    public func GetValue(): Value {
        return GetOperand(0)
    }

    public func GetLocation(): Value {
        return GetOperand(1)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateStore(GetValue(), GetLocation(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetElementRef <: Expression {
    private let path: ArrayList<UInt64> = ArrayList<UInt64>(0)

    public init(location: Value, path: ArrayList<UInt64>, parent: Option<Block>) {
        super(ExprKind.GET_ELEMENT_REF, location, parent)
        for (item in path) {
            this.path.add(item)
        }
    }

    public func GetLocation(): Value {
        return GetOperand(0)
    }

    public func GetPath(): ArrayList<UInt64> {
        let out = ArrayList<UInt64>(0)
        for (item in path) {
            out.add(item)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetLocation().GetIdentifier())
        for (item in path) {
            parts.add("${item}")
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateGetElementRef(GetResult().getOrThrow().GetType().getOrThrow(), GetLocation(), GetPath(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetElementByName <: Expression {
    private let names: ArrayList<String> = ArrayList<String>(0)

    public init(location: Value, names: ArrayList<String>, parent: Option<Block>) {
        super(ExprKind.GET_ELEMENT_BY_NAME, location, parent)
        for (name in names) {
            this.names.add(name)
        }
    }

    public func GetLocation(): Value {
        return GetOperand(0)
    }

    public func GetNames(): ArrayList<String> {
        let out = ArrayList<String>(0)
        for (name in names) {
            out.add(name)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetLocation().GetIdentifier())
        for (name in names) {
            parts.add(name)
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateGetElementByName(GetResult().getOrThrow().GetType().getOrThrow(), GetLocation(), GetNames(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class StoreElementRef <: Expression {
    private let path: ArrayList<UInt64> = ArrayList<UInt64>(0)

    public init(value: Value, location: Value, path: ArrayList<UInt64>, parent: Option<Block>) {
        super(ExprKind.STORE_ELEMENT_REF, value, location, parent)
        for (item in path) {
            this.path.add(item)
        }
    }

    public func GetValue(): Value {
        return GetOperand(0)
    }

    public func GetLocation(): Value {
        return GetOperand(1)
    }

    public func GetPath(): ArrayList<UInt64> {
        let out = ArrayList<UInt64>(0)
        for (item in path) {
            out.add(item)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetValue().GetIdentifier())
        parts.add(GetLocation().GetIdentifier())
        for (item in path) {
            parts.add("${item}")
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateStoreElementRef(GetValue(), GetLocation(), GetPath(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class StoreElementByName <: Expression {
    private let names: ArrayList<String> = ArrayList<String>(0)

    public init(value: Value, location: Value, names: ArrayList<String>, parent: Option<Block>) {
        super(ExprKind.STORE_ELEMENT_BY_NAME, value, location, parent)
        for (name in names) {
            this.names.add(name)
        }
    }

    public func GetValue(): Value {
        return GetOperand(0)
    }

    public func GetLocation(): Value {
        return GetOperand(1)
    }

    public func GetNames(): ArrayList<String> {
        let out = ArrayList<String>(0)
        for (name in names) {
            out.add(name)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetValue().GetIdentifier())
        parts.add(GetLocation().GetIdentifier())
        for (name in names) {
            parts.add(name)
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateStoreElementByName(GetValue(), GetLocation(), GetNames(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class FuncCallContext {
    public let args: ArrayList<Value>
    public let instTypeArgs: ArrayList<Type>
    public var thisType: Option<Type> = None

    public init(args!: ArrayList<Value> = ArrayList<Value>(0), instTypeArgs!: ArrayList<Type> = ArrayList<Type>(0),
        thisType!: Option<Type> = None) {
        this.args = args.clone()
        this.instTypeArgs = instTypeArgs.clone()
        this.thisType = thisType
    }
}

public struct InvokeCallContext {
    public let method: Function
    public let caller: Value
    public let funcCallCtx: FuncCallContext
    public let overflowStrategy: OverflowStrategy
    public init(method: Function, caller: Value, funcCallCtx: FuncCallContext,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA) {
        this.method = method
        this.caller = caller
        this.funcCallCtx = funcCallCtx
        this.overflowStrategy = overflowStrategy
    }
}

public open class FuncCall <: Expression {
    private let instantiatedTypeArgs: ArrayList<Type> = ArrayList<Type>(0)
    private var thisType: Option<Type> = None

    public init(kind: ExprKind, funcCallCtx: FuncCallContext, parent: Option<Block>,
        operands!: ArrayList<Value> = ArrayList<Value>(0)) {
        super(kind, operands, parent)
        for (ty in funcCallCtx.instTypeArgs) {
            instantiatedTypeArgs.add(ty)
        }
        thisType = funcCallCtx.thisType
    }

    protected init(kind: ExprKind, ctx: FuncCallContext, callee: Value, parent: Option<Block>) {
        super(kind, callee, parent)
        for (ty in ctx.instTypeArgs) { instantiatedTypeArgs.add(ty) }
        thisType = ctx.thisType
    }

    public open func GetArgs(): ArrayList<Value> {
        return ArrayList<Value>(0)
    }

    public func GetThisType(): Option<Type> {
        return thisType
    }

    public func SetThisType(ty: Type): Unit {
        thisType = ty
    }

    public func ClearThisType(): Unit {
        thisType = None
    }

    public func GetInstantiatedTypeArgs(): ArrayList<Type> {
        return instantiatedTypeArgs.clone()
    }

    public func SetInstantiatedTypeArgs(args: ArrayList<Type>): Unit {
        instantiatedTypeArgs.clear()
        for (ty in args) {
            instantiatedTypeArgs.add(ty)
        }
    }

    protected func CallTargetPrefix(): String {
        if (let Some(ty) <- thisType) {
            return ty.ToString() + "->"
        }
        return ""
    }

    protected func InstantiatedTypeArgsToString(): String {
        if (instantiatedTypeArgs.isEmpty()) {
            return ""
        }
        let parts = ArrayList<String>(0)
        for (ty in instantiatedTypeArgs) {
            parts.add(ty.ToString())
        }
        return "<" + JoinStrings(parts, ",") + ">"
    }
}

public class Apply <: FuncCall {
    private var isSuperCall: Bool = false

    public init(callee: Value, callContext: FuncCallContext, parent: Option<Block>) {
        super(ExprKind.APPLY, callContext, parent)
        AppendOperand(callee)
        for (arg in callContext.args) {
            AppendOperand(arg)
        }
        MarkOperandsAndGroupsConnected()
    }

    public func GetCallee(): Value {
        return GetOperand(0)
    }

    public func GetInstParentCustomTyOfCallee(builder: CHIRBuilder): Option<Type> {
        return GetInstParentCustomTypeForApplyCallee(this, builder)
    }

    public override func GetArgs(): ArrayList<Value> {
        let count = GetNumOfOperands() - 1
        if (count <= 0) {
            return ArrayList<Value>(0)
        }
        let out = ArrayList<Value>(count)
        var idx: Int64 = 1
        while (idx < GetNumOfOperands()) {
            out.add(GetOperand(idx))
            idx++
        }
        return out
    }

    public func IsSuperCall(): Bool {
        return isSuperCall
    }

    public func SetSuperCall(): Unit {
        isSuperCall = true
    }

    public override func OperandsToString(): String {
        let operandsText = ArrayList<String>(0)
        operandsText.add(CallTargetPrefix() + GetCallee().GetIdentifier() + InstantiatedTypeArgsToString())
        operandsText.add(ValueIdVecToString("", GetArgs(), ""))
        return StringJoin(operandsText, ", ")
    }

    public override func AddExtraComment(): String {
        return if (isSuperCall) { "isSuperCall" } else { "" }
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let callContext = FuncCallContext(args: GetArgs(), instTypeArgs: GetInstantiatedTypeArgs(),
            thisType: GetThisType())
        let cloned = builder.CreateApply(GetResult().getOrThrow().GetType().getOrThrow(), GetCallee(), callContext, parent)
        if (IsSuperCall()) {
            cloned.SetSuperCall()
        }
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class DynamicDispatch <: FuncCall {
    let overflowStrategy: OverflowStrategy
    private var virtualMethodOffset: Option<UInt64> = None

    public init(kind: ExprKind, callContext: InvokeCallContext, parent: Option<Block>) {
        super(kind, callContext.funcCallCtx, callContext.method, parent)
        overflowStrategy = callContext.overflowStrategy
        CJC_ASSERT(callContext.overflowStrategy != OverflowStrategy.CHECKED)
    }

    public func GetCallee(): Function {
        return (GetOperand(0) as Function).getOrThrow()
    }

    public func GetMethodName(): String {
        let name = GetCallee().GetSrcCodeIdentifier()
        if (overflowStrategy != OverflowStrategy.NA) {
            return OverflowStrategyPrefix(overflowStrategy) + name
        }
        return name
    }

    public func GetMethodType(): FuncType {
        return GetCallee().GetFuncType().getOrThrow()
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        return GetCallee().GetGenericTypeParams()
    }

    public func SetVirtualMethodOffset(offset: UInt64): Unit {
        virtualMethodOffset = offset
    }

    public func GetStoredVirMethodOffset(): Option<UInt64> {
        return virtualMethodOffset
    }

    public func GetVirtualMethodOffset(): UInt64 {
        if (let Some(offset) <- virtualMethodOffset) {
            return offset
        }
        return ComputeUnsetVirtualMethodOffset(GetCallee(), GetMethodName())
    }

    public func GetInstSrcParentCustomTypeOfMethod(builder: CHIRBuilder): ClassType {
        // #275 AutoEnv: codegen CreateOuterTypeInfo only needs a ClassType. Keep before the 09/04 lookup.
        if (let Some(thisTy) <- GetThisType()) {
            let stripped = thisTy.StripAllRefs()
            if (stripped.IsAutoEnv()) {
                if (let Some(ct) <- (stripped as ClassType)) {
                    return ct
                }
            }
        }
        var thisTypeDeref = (GetThisType() ??
            throw IllegalStateException("dynamic dispatch thisType is missing")).StripAllRefs()
        if (thisTypeDeref.IsThis()) {
            thisTypeDeref = GetTopLevelFunc().getOrThrow().GetParentCustomTypeDef().getOrThrow().GetType().getOrThrow()
        }
        let parent = GetInstParentCustomTyOfCallee(GetCallee(), GetArgs(), Some(thisTypeDeref), builder).getOrThrow()
        return (parent as ClassType).getOrThrow()
    }

    public func GetVirtualMethodAttr(): AttributeInfo {
        return GetCallee().GetAttributeInfo()
    }

    protected func DynamicDispatchPrefix(): String {
        if (let Some(ty) <- GetThisType()) {
            return ty.ToString() + "->"
        }
        return ""
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(DynamicDispatchPrefix() + GetCallee().GetIdentifier() + InstantiatedTypeArgsToString())
        let operands = GetOperands()
        operands.remove(at: 0)
        parts.add(ValueIdsToString(operands))
        return JoinStrings(parts, ", ")
    }

    public override func AddExtraComment(): String {
        if (overflowStrategy != OverflowStrategy.NA) {
            return "methodName: " + GetMethodName()
        }
        return ""
    }
}

public class Invoke <: DynamicDispatch {
    public init(callContext: InvokeCallContext, parent: Option<Block>) {
        super(ExprKind.INVOKE, callContext, parent)
        // Open constructors cannot call instance methods; connect the inherited callee first.
        // Upstream Expression.cpp:1036-1043 appends it in DynamicDispatch.
        ConnectOperandsAndGroups()
        AppendOperand(callContext.caller)
        for (arg in callContext.funcCallCtx.args) {
            AppendOperand(arg)
        }
        MarkOperandsAndGroupsConnected()
    }

    public func GetObject(): Value {
        return GetOperand(1)
    }

    public override func GetArgs(): ArrayList<Value> {
        let operands = GetOperands()
        operands.remove(at: 0)
        return operands
    }

    public override func ReplaceOperand(idx: Int64, newOperand: Value): Unit {
        super.ReplaceOperand(idx, newOperand)
        if (idx == 1) {
            UpdateThisType()
        }
    }

    public override func ReplaceOperand(oldOperand: Value, newOperand: Value): Unit {
        let changedObject = GetObject() == oldOperand
        super.ReplaceOperand(oldOperand, newOperand)
        if (changedObject) {
            UpdateThisType()
        }
    }

    private func UpdateThisType(): Unit {
        let objType = GetObject().GetType().getOrThrow()
        let objDerefType = objType.StripAllRefs() as ClassType
        let thisDerefType = GetThisType().getOrThrow().StripAllRefs() as ClassType
        if (objDerefType.isNone() || thisDerefType.isNone()) {
            return
        }
        let actualObjDerefType = objDerefType.getOrThrow()
        let actualThisDerefType = thisDerefType.getOrThrow()
        if (actualObjDerefType == actualThisDerefType) {
            return
        }
        let parentDef = actualObjDerefType.GetClassDef()
        let allSuperDefs = HashSet<CustomTypeDef>()
        GetAllSuperClassDefs(actualThisDerefType.GetClassDef(), allSuperDefs)
        if (!allSuperDefs.contains(parentDef)) {
            SetThisType(objType)
        }
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let args = GetArgs()
        args.remove(at: 0)
        let funcContext = FuncCallContext(args: args, instTypeArgs: GetInstantiatedTypeArgs(), thisType: GetThisType())
        let invokeContext = InvokeCallContext(GetCallee(), GetObject(), funcContext,
            overflowStrategy: overflowStrategy)
        let cloned = builder.CreateInvoke(GetResult().getOrThrow().GetType().getOrThrow(), invokeContext, parent)
        if (let Some(offset) <- GetStoredVirMethodOffset()) {
            cloned.SetVirtualMethodOffset(offset)
        }
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class InvokeStatic <: DynamicDispatch {
    public init(callContext: InvokeCallContext, parent: Option<Block>) {
        super(ExprKind.INVOKESTATIC, callContext, parent)
        // Open constructors cannot call instance methods; connect the inherited callee first.
        // Upstream Expression.cpp:1036-1043 appends it in DynamicDispatch.
        ConnectOperandsAndGroups()
        AppendOperand(callContext.caller)
        for (arg in callContext.funcCallCtx.args) {
            AppendOperand(arg)
        }
        MarkOperandsAndGroupsConnected()
    }

    public func GetRTTIValue(): Value {
        return GetOperand(1)
    }

    public override func GetArgs(): ArrayList<Value> {
        let count = GetNumOfOperands() - 2
        if (count <= 0) {
            return ArrayList<Value>(0)
        }
        let out = ArrayList<Value>(count)
        var idx: Int64 = 2
        while (idx < GetNumOfOperands()) {
            out.add(GetOperand(idx))
            idx++
        }
        return out
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let funcContext = FuncCallContext(args: GetArgs(), instTypeArgs: GetInstantiatedTypeArgs(),
            thisType: GetThisType())
        let invokeContext = InvokeCallContext(GetCallee(), GetRTTIValue(), funcContext,
            overflowStrategy: overflowStrategy)
        let cloned = builder.CreateInvokeStatic(GetResult().getOrThrow().GetType().getOrThrow(), invokeContext, parent)
        if (let Some(offset) <- GetStoredVirMethodOffset()) {
            cloned.SetVirtualMethodOffset(offset)
        }
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetRTTI <: Expression {
    public init(value: Value, parent: Option<Block>) {
        super(ExprKind.GET_RTTI, value, parent)
    }

    public func GetOperand(): Value {
        return GetOperand(0)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateGetRTTI(GetResult().getOrThrow().GetType().getOrThrow(), GetOperand(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetRTTIStatic <: Expression {
    private var rttiType: Type

    public init(ty: Type, parent: Option<Block>) {
        super(ExprKind.GET_RTTI_STATIC, parent)
        rttiType = ty
    }

    public func GetRTTIType(): Type {
        return rttiType
    }

    public func SetRTTIType(ty: Type): Unit {
        rttiType = ty
    }

    public override func OperandsToString(): String {
        return rttiType.ToString()
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateGetRTTIStatic(GetResult().getOrThrow().GetType().getOrThrow(), GetRTTIType(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class TypeCast <: Expression {
    protected init(kind: ExprKind, source: Value, parent: Option<Block>) {
        super(kind, source, parent)
    }

    protected init(kind: ExprKind, source: Value, successors: ArrayList<Block>, parent: Option<Block>) {
        super(kind, parent, values: None, first: source, successors: successors)
    }

    public func GetSourceValue(): Value { return GetOperand(0) }
    public func GetSourceType(): Option<Type> { return GetSourceValue().GetType() }
    public func GetTargetType(): Option<Type> { return GetResultType() }
}

public open class NumericCastBase <: TypeCast {
    protected init(kind: ExprKind, source: Value, parent: Option<Block>, strategy: OverflowStrategy) {
        super(kind, source, parent)
        overflowStrategy = strategy
    }

    private let overflowStrategy: OverflowStrategy

    protected init(kind: ExprKind, source: Value, successors: ArrayList<Block>, parent: Option<Block>, overflowStrategy: OverflowStrategy) {
        super(kind, source, successors, parent)
        this.overflowStrategy = overflowStrategy
    }

    public func GetOverflowStrategy(): OverflowStrategy { return overflowStrategy }

    public override func AddExtraComment(): String {
        return if (overflowStrategy != OverflowStrategy.NA) { OverflowToString(overflowStrategy) } else { "" }
    }
}

public class ClassStaticCast <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.CLASS_STATIC_CAST, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateClassStaticCast(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        let resultValue = GetResult().getOrThrow()
        let clonedResult = cloned.GetResult().getOrThrow()
        clonedResult.AppendAttributeInfo(resultValue.GetAttributeInfo())
        cloned.SetNeedCheckCast(GetNeedCheckCast())
        clonedResult.SetEnumCaseIndex(resultValue.GetEnumCaseIndex())
        return cloned
    }
}

public class NumericCast <: NumericCastBase {
    public init(source: Value, parent: Option<Block>, overflowStrategy!: OverflowStrategy) {
        super(ExprKind.NUMERIC_CAST, source, parent, overflowStrategy)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateNumericCast(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent,
            overflowStrategy: GetOverflowStrategy())
        let resultValue = GetResult().getOrThrow()
        let clonedResult = cloned.GetResult().getOrThrow()
        clonedResult.AppendAttributeInfo(resultValue.GetAttributeInfo())
        cloned.SetNeedCheckCast(GetNeedCheckCast())
        clonedResult.SetEnumCaseIndex(resultValue.GetEnumCaseIndex())
        return cloned
    }
}

public class InstanceOf <: Expression {
    private var testedType: Type

    public init(value: Value, ty: Type, parent: Option<Block>) {
        super(ExprKind.INSTANCEOF, value, parent)
        testedType = ty
    }

    public func GetObject(): Value {
        return GetOperand(0)
    }

    public func GetType(): Type {
        return testedType
    }

    public func SetTestedType(ty: Type): Unit {
        testedType = ty
    }

    public override func OperandsToString(): String {
        return GetObject().GetIdentifier() + ", " + testedType.ToString()
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateInstanceOf(GetResult().getOrThrow().GetType().getOrThrow(), GetObject(), GetType(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Box <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.BOX, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateBox(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class UnBoxToValue <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.UNBOX_TO_VALUE, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateUnBoxToValue(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class CastToGeneric <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.CAST_TO_GENERIC, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateCastToGeneric(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class CastToConcrete <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.CAST_TO_CONCRETE, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateCastToConcrete(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class UnBoxToRef <: TypeCast {
    public init(source: Value, parent: Option<Block>) {
        super(ExprKind.UNBOX_TO_REF, source, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateUnBoxToRef(GetResult().getOrThrow().GetType().getOrThrow(), GetSourceValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Tuple <: Expression {
    public init(values: ArrayList<Value>, parent: Option<Block>) {
        super(ExprKind.TUPLE, values, parent)
    }

    public func GetElementValues(): ArrayList<Value> {
        return GetOperands()
    }

    public func GetElementTypes(): ArrayList<Type> {
        let out = ArrayList<Type>(0)
        for (value in GetElementValues()) {
            if (let Some(valueTy) <- value.GetType()) {
                out.add(valueTy)
            }
        }
        return out
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateTuple(GetResult().getOrThrow().GetType().getOrThrow(), GetElementValues(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Field <: Expression {
    private let path: ArrayList<UInt64> = ArrayList<UInt64>(0)

    public init(value: Value, path: ArrayList<UInt64>, parent: Option<Block>) {
        super(ExprKind.FIELD, value, parent)
        for (item in path) {
            this.path.add(item)
        }
    }

    public func GetBase(): Value {
        return GetOperand(0)
    }

    public func GetPath(): ArrayList<UInt64> {
        let out = ArrayList<UInt64>(0)
        for (item in path) {
            out.add(item)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetBase().GetIdentifier())
        for (item in path) {
            parts.add("${item}")
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateField(GetResult().getOrThrow().GetType().getOrThrow(), GetBase(), GetPath(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class FieldByName <: Expression {
    private let names: ArrayList<String> = ArrayList<String>(0)

    public init(value: Value, names: ArrayList<String>, parent: Option<Block>) {
        super(ExprKind.FIELD_BY_NAME, value, parent)
        for (name in names) {
            this.names.add(name)
        }
    }

    public func GetBase(): Value {
        return GetOperand(0)
    }

    public func GetNames(): ArrayList<String> {
        let out = ArrayList<String>(0)
        for (name in names) {
            out.add(name)
        }
        return out
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetBase().GetIdentifier())
        for (name in names) {
            parts.add(name)
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateFieldByName(GetResult().getOrThrow().GetType().getOrThrow(), GetBase(), GetNames(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class RawArrayAllocateBase <: Expression {
    protected init(kind: ExprKind, elementTy: Type, size: Value, parent: Option<Block>) {
        super(kind, size, parent)
        elementType = elementTy
    }

    private var elementType: Type

    protected init(kind: ExprKind, elementTy: Type, size: Value, successors: ArrayList<Block>, parent: Option<Block>) {
        super(kind, parent, values: None, first: size, successors: successors)
        elementType = elementTy
    }

    public func GetSize(): Value {
        return GetOperand(0)
    }

    public func GetElementType(): Type {
        return elementType
    }

    public func SetElementType(ty: Type): Unit {
        elementType = ty
    }

    public override func OperandsToString(): String {
        return elementType.ToString() + ", " + GetSize().GetIdentifier()
    }

}

public class RawArrayAllocate <: RawArrayAllocateBase {
    public init(elementTy: Type, size: Value, parent: Option<Block>) {
        super(ExprKind.RAW_ARRAY_ALLOCATE, elementTy, size, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateRawArrayAllocate(GetResult().getOrThrow().GetType().getOrThrow(), GetElementType(), GetSize(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class RawArrayLiteralInit <: Expression {
    public init(rawArray: Value, elements: ArrayList<Value>, parent: Option<Block>) {
        super(ExprKind.RAW_ARRAY_LITERAL_INIT, parent)
        AppendOperand(rawArray)
        for (element in elements) {
            AppendOperand(element)
        }
        MarkOperandsAndGroupsConnected()
    }

    public func GetRawArray(): Value {
        return GetOperand(0)
    }

    public func GetSize(): Int64 {
        return GetNumOfOperands() - 1
    }

    public func GetElements(): ArrayList<Value> {
        let count = GetNumOfOperands() - 1
        if (count <= 0) {
            return ArrayList<Value>(0)
        }
        let out = ArrayList<Value>(count)
        var idx: Int64 = 1
        while (idx < GetNumOfOperands()) {
            out.add(GetOperand(idx))
            idx++
        }
        return out
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateRawArrayLiteralInit(GetResult().getOrThrow().GetType().getOrThrow(), GetRawArray(), GetElements(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class RawArrayInitByValue <: Expression {
    public init(rawArray: Value, size: Value, initValue: Value, parent: Option<Block>) {
        super(ExprKind.RAW_ARRAY_INIT_BY_VALUE, rawArray, size, initValue, parent)
    }

    public func GetRawArray(): Value {
        return GetOperand(0)
    }

    public func GetSize(): Value {
        return GetOperand(1)
    }

    public func GetInitValue(): Value {
        return GetOperand(2)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateRawArrayInitByValue(GetResult().getOrThrow().GetType().getOrThrow(), GetRawArray(), GetSize(),
            GetInitValue(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class `VArray` <: Expression {
    public init(elements: ArrayList<Value>, parent: Option<Block>) {
        super(ExprKind.VARRAY, elements, parent)
    }

    public func GetSize(): Int64 {
        return GetNumOfOperands()
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateVArray(GetResult().getOrThrow().GetType().getOrThrow(), GetOperands(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class VArrayBuilder <: Expression {
    public init(size: Value, item: Value, initFunc: Value, parent: Option<Block>) {
        super(ExprKind.VARRAY_BUILDER, size, item, initFunc, parent)
    }

    public func GetSize(): Value {
        return GetOperand(0)
    }

    public func GetItem(): Value {
        return GetOperand(1)
    }

    public func GetInitFunc(): Value {
        return GetOperand(2)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateVArrayBuilder(GetResult().getOrThrow().GetType().getOrThrow(), GetSize(), GetItem(), GetInitFunc(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetException <: Expression {
    public init(parent: Option<Block>) {
        super(ExprKind.GET_EXCEPTION, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateGetException(GetResult().getOrThrow().GetType().getOrThrow(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public struct IntrisicCallContext {
    public var kind: IntrinsicKind
    public let args: ArrayList<Value>
    public let instTypeArgs: ArrayList<Type>

    public init(kind!: IntrinsicKind = IntrinsicKind.NOT_INTRINSIC,
        args!: ArrayList<Value> = ArrayList<Value>(0), instTypeArgs!: ArrayList<Type> = ArrayList<Type>(0)) {
        this.kind = kind
        this.args = args.clone()
        this.instTypeArgs = instTypeArgs.clone()
    }
}

public class Intrinsic <: Expression {
    private let intrinsicKind: IntrinsicKind
    private let instantiatedTypeArgs: ArrayList<Type> = ArrayList<Type>(0)

    public init(callContext: IntrisicCallContext, parent: Option<Block>) {
        super(ExprKind.INTRINSIC, callContext.args, parent)
        intrinsicKind = callContext.kind
        for (ty in callContext.instTypeArgs) {
            instantiatedTypeArgs.add(ty)
        }
    }

    public func GetIntrinsicKind(): IntrinsicKind {
        return intrinsicKind
    }

    public func GetInstantiatedTypeArgs(): ArrayList<Type> {
        return instantiatedTypeArgs.clone()
    }

    public func SetInstantiatedTypeArgs(args: ArrayList<Type>): Unit {
        instantiatedTypeArgs.clear()
        for (ty in args) {
            instantiatedTypeArgs.add(ty)
        }
    }

    public func GetArgs(): ArrayList<Value> {
        return GetOperands()
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(IntrinsicKindToString(intrinsicKind) + TypeVecToString("<", instantiatedTypeArgs, ">", delimiter: ","))
        parts.add(ValueIdsToString(GetArgs()))
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let callContext = IntrisicCallContext(kind: GetIntrinsicKind(), args: GetArgs(),
            instTypeArgs: GetInstantiatedTypeArgs())
        let cloned = builder.CreateIntrinsic(GetResult().getOrThrow().GetType().getOrThrow(), callContext, parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Debug <: Expression {
    private let srcCodeIdentifier: String

    public init(value: Value, srcCodeIdentifier: String, parent: Option<Block>) {
        super(ExprKind.DEBUGEXPR, value, parent)
        this.srcCodeIdentifier = srcCodeIdentifier
    }

    public func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func GetValue(): Value {
        return GetOperand(0)
    }

    public override func OperandsToString(): String {
        return GetValue().GetIdentifier() + ", " + srcCodeIdentifier
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = builder.CreateDebug(GetResult().getOrThrow().GetType().getOrThrow(), GetValue(), GetSrcCodeIdentifier(), parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class SpawnBase <: Expression {
    private var executeClosure: Option<Function> = None

    protected init(kind: ExprKind, operands: ArrayList<Value>, successors: ArrayList<Block>, parent: Option<Block>) {
        super(kind, parent, values: operands, successors: successors)
    }

    protected init(kind: ExprKind, value: Value, parent: Option<Block>) {
        super(kind, value, parent)
    }

    protected init(kind: ExprKind, value: Value, arg: Value, parent: Option<Block>) {
        super(kind, value, arg, parent)
    }

    protected init(kind: ExprKind, value: Value, successBlock: Block, errorBlock: Block,
        parent: Option<Block>) {
        super(kind, value, successBlock, errorBlock, parent)
    }

    protected init(kind: ExprKind, value: Value, arg: Value, successBlock: Block, errorBlock: Block,
        parent: Option<Block>) {
        super(kind, value, arg, successBlock, errorBlock, parent)
    }

    public func GetObject(): Value { return GetOperand(0) }

    public func GetSpawnArg(): Option<Value> {
        if (GetNumOfNonSuccessorOperands() > 1) {
            return GetOperand(1)
        }
        return None
    }

    public func IsExecuteClosure(): Bool {
        return executeClosure.isSome()
    }

    public func SetExecuteClosure(fn: Function): Unit {
        executeClosure = fn
    }

    public func GetFuture(): Value {
        if (IsExecuteClosure()) {
            throw IllegalStateException("spawn future is unavailable for execute closure")
        }
        return GetOperand(0)
    }

    public func GetClosure(): Value {
        if (!IsExecuteClosure()) {
            throw IllegalStateException("spawn closure is unavailable without execute closure")
        }
        return GetOperand(0)
    }

    public func GetExecuteClosure(): Option<Function> {
        return executeClosure
    }

    public override func AddExtraComment(): String {
        if (let Some(fn) <- executeClosure) {
            return "executeClosure: " + fn.GetIdentifier()
        }
        return ""
    }

}

public class Spawn <: SpawnBase {
    public init(value: Value, parent: Option<Block>) {
        super(ExprKind.SPAWN, value, parent)
    }
    public init(value: Value, arg: Value, parent: Option<Block>) {
        super(ExprKind.SPAWN, value, arg, parent)
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let cloned = if (let Some(spawnArg) <- GetSpawnArg()) {
            builder.CreateSpawn(GetResult().getOrThrow().GetType().getOrThrow(), GetObject(), spawnArg, parent)
        } else {
            builder.CreateSpawn(GetResult().getOrThrow().GetType().getOrThrow(), GetObject(), parent)
        }
        if (let Some(fn) <- GetExecuteClosure()) {
            cloned.SetExecuteClosure(fn)
        }
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class GetInstantiateValue <: Expression {
    private let instantiateTys: ArrayList<Type> = ArrayList<Type>(0)

    public init(value: Value, instantiatedTypes: ArrayList<Type>, parent: Option<Block>) {
        super(ExprKind.GET_INSTANTIATE_VALUE, value, parent)
        for (ty in instantiatedTypes) {
            instantiateTys.add(ty)
        }
    }

    public func GetInstantiateTypes(): ArrayList<Type> {
        return instantiateTys.clone()
    }

    public func GetInstantiateTypesRef(): ArrayList<Type> {
        return instantiateTys
    }

    public func GetGenericResult(): Value {
        return GetOperand(0)
    }

    public override func OperandsToString(): String {
        let parts = ArrayList<String>(0)
        parts.add(GetGenericResult().GetIdentifier())
        for (ty in instantiateTys) {
            parts.add(ty.ToString())
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let clonedTypes = if (GetGenericResult().IsLocalVar()) {
            let sourceResult = GetResult() ?? throw IllegalArgumentException("GetInstantiateValue clone requires result")
            let oldOutDefTypes = GetOutDefDeclaredTypes(sourceResult)
            let oldAllTypes = GetInstantiateTypes()
            let newAllTypes = GetOutDefDeclaredTypes(parent)
            var idx = oldOutDefTypes.size
            while (idx < oldAllTypes.size) {
                newAllTypes.add(oldAllTypes[idx])
                idx++
            }
            newAllTypes
        } else {
            GetInstantiateTypes()
        }
        let cloned = builder.CreateGetInstantiateValue(GetResult().getOrThrow().GetType().getOrThrow(), GetGenericResult(), clonedTypes, parent)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public open class ForIn <: Expression {
    public init(kind: ExprKind, inductionVar: Value, loopCondVar: Value, parent: Option<Block>) {
        super(kind, inductionVar, loopCondVar, parent)
    }

    public func GetInductionVar(): Value {
        return GetOperand(0)
    }

    public func GetLoopCondVar(): Value {
        return GetOperand(1)
    }

    public func GetBody(): BlockGroup {
        return GetBlockGroup(0)
    }

    public func GetLatch(): BlockGroup {
        return GetBlockGroup(1)
    }

    public func GetCond(): BlockGroup {
        return GetBlockGroup(2)
    }

    public func InitBlockGroups(body: BlockGroup, latch: BlockGroup, cond: BlockGroup): Unit {
        if (GetNumOfBlockGroups() != 0) {
            throw IllegalArgumentException("ForIn block groups already initialized")
        }
        AppendBlockGroup(body)
        AppendBlockGroup(latch)
        AppendBlockGroup(cond)
    }

    public open func GetExecutionOrder(): ArrayList<BlockGroup> {
        return ArrayList<BlockGroup>(0)
    }
}

public class ForInRange <: ForIn {
    public init(inductionVar: Value, loopCondVar: Value, parent: Option<Block>) {
        super(ExprKind.FORIN_RANGE, inductionVar, loopCondVar, parent)
    }

    public override func GetExecutionOrder(): ArrayList<BlockGroup> {
        return MakeForInExecutionOrder(GetCond(), GetBody(), GetLatch())
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let parentGroup = parent.GetParentBlockGroup() ??
            throw IllegalArgumentException("for-in clone requires parent block group")
        let newCond = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetCond().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetCond().Clone(builder, parentLambda)
        }
        let newBody = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetBody().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetBody().Clone(builder, parentLambda)
        }
        let newLatch = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetLatch().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetLatch().Clone(builder, parentLambda)
        }
        let cloned = builder.CreateForInRange(GetResult().getOrThrow().GetType().getOrThrow(), GetInductionVar(), GetLoopCondVar(), parent)
        cloned.InitBlockGroups(newBody, newLatch, newCond)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class ForInIter <: ForIn {
    public init(inductionVar: Value, loopCondVar: Value, parent: Option<Block>) {
        super(ExprKind.FORIN_ITER, inductionVar, loopCondVar, parent)
    }

    public override func GetExecutionOrder(): ArrayList<BlockGroup> {
        return MakeForInExecutionOrder(GetLatch(), GetCond(), GetBody())
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let parentGroup = parent.GetParentBlockGroup() ??
            throw IllegalArgumentException("for-in clone requires parent block group")
        let newCond = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetCond().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetCond().Clone(builder, parentLambda)
        }
        let newBody = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetBody().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetBody().Clone(builder, parentLambda)
        }
        let newLatch = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetLatch().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetLatch().Clone(builder, parentLambda)
        }
        let cloned = builder.CreateForInIter(GetResult().getOrThrow().GetType().getOrThrow(), GetInductionVar(), GetLoopCondVar(), parent)
        cloned.InitBlockGroups(newBody, newLatch, newCond)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class ForInClosedRange <: ForIn {
    public init(inductionVar: Value, loopCondVar: Value, parent: Option<Block>) {
        super(ExprKind.FORIN_CLOSED_RANGE, inductionVar, loopCondVar, parent)
    }

    public override func GetExecutionOrder(): ArrayList<BlockGroup> {
        return MakeForInExecutionOrder(GetBody(), GetCond(), GetLatch())
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let parentGroup = parent.GetParentBlockGroup() ??
            throw IllegalArgumentException("for-in clone requires parent block group")
        let newCond = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetCond().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetCond().Clone(builder, parentLambda)
        }
        let newBody = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetBody().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetBody().Clone(builder, parentLambda)
        }
        let newLatch = if (let Some(ownerFunc) <- parentGroup.GetOwnerFunc()) {
            GetLatch().Clone(builder, ownerFunc)
        } else {
            let ownerExpr = parentGroup.GetOwnerExpression() ??
                throw IllegalArgumentException("for-in clone requires an owner expression")
            let parentLambda = (ownerExpr as Lambda) ??
                throw IllegalArgumentException("for-in clone owner expression must be lambda")
            GetLatch().Clone(builder, parentLambda)
        }
        let cloned = builder.CreateForInClosedRange(GetResult().getOrThrow().GetType().getOrThrow(), GetInductionVar(), GetLoopCondVar(),
            parent)
        cloned.InitBlockGroups(newBody, newLatch, newCond)
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

public class Lambda <: Expression {
    private var body: Option<BlockGroup> = None
    private let params: ArrayList<Parameter> = ArrayList<Parameter>(0)
    private let genericTypeParams: ArrayList<GenericType> = ArrayList<GenericType>(0)
    private var retValue: Option<LocalVar> = None
    private var funcTy: Option<FuncType> = None
    private var identifier: String = ""
    private var srcCodeIdentifier: String = ""
    private var isLocalFunc: Bool = false
    private var paramDftValHostParam: Option<Parameter> = None
    private var genericDecl: Option<Lambda> = None
    private var isCompileTimeValue: Bool = false

    public init(operands: ArrayList<Value>, body: BlockGroup, parent: Option<Block>) {
        super(ExprKind.LAMBDA, operands, MakeLambdaGroups(body), parent)
        this.body = body
    }

    public init(funcTy: FuncType, parent: Option<Block>, isLocalFunc!: Bool = false, identifier!: String = "",
        srcCodeIdentifier!: String = "", genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>(0)) {
        super(ExprKind.LAMBDA, parent)
        this.funcTy = funcTy
        this.isLocalFunc = isLocalFunc
        this.identifier = identifier
        this.srcCodeIdentifier = srcCodeIdentifier
        for (param in genericTypeParams) {
            this.genericTypeParams.add(param)
        }
    }

    public func IsCompileTimeValue(): Bool {
        return isCompileTimeValue
    }

    public func SetCompileTimeValue(): Unit {
        isCompileTimeValue = true
    }

    public func IsLocalFunc(): Bool {
        return isLocalFunc
    }

    public func GetFuncType(): Option<FuncType> {
        return funcTy
    }

    public func SetFuncType(ty: FuncType): Unit {
        funcTy = ty
    }

    public func GetIdentifier(): String {
        return identifier
    }

    public func GetIdentifierWithoutPrefix(): String {
        return identifier
    }

    public func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetGenericDecl(decl: Lambda): Unit { genericDecl = decl }
    public func GetGenericDecl(): Option<Lambda> { return genericDecl }

    public func GetParamDftValHostParam(): Option<Parameter> { return paramDftValHostParam }

    public func SetParamDftValHostParam(param: Parameter): Unit {
        paramDftValHostParam = param
        param.paramDftValFunc = GetResult().getOrThrow()
    }

    public func GetParamDftValHostFunc(): Option<Lambda> {
        if (let Some(param) <- paramDftValHostParam) { return param.GetOwnerLambda() }
        return None
    }

    public func GetBody(): Option<BlockGroup> { return body }

    public func RemoveBody(): Unit {
        ClearBlockGroups()
        body = None
    }

    public func InitBody(newBody: BlockGroup): Unit {
        if (body.isSome() || GetNumOfBlockGroups() != 0) {
            throw IllegalArgumentException("Lambda body already initialized")
        }
        body = newBody
        AppendBlockGroup(newBody)
    }

    public func GetEntryBlock(): Option<Block> {
        if (let Some(lambdaBody) <- body) {
            return lambdaBody.GetEntryBlock()
        }
        return None
    }

    public func AddParam(param: Parameter): Unit {
        if (!ContainsParameter(params, param)) {
            params.add(param)
        }
        param.SetOwnerLambda(this)
    }

    public func GetNumOfParams(): Int64 {
        return params.size
    }

    public func GetParam(index: Int64): Parameter {
        return params[index]
    }

    public func GetParams(): ArrayList<Parameter> {
        let out = ArrayList<Parameter>(0)
        for (param in params) {
            out.add(param)
        }
        return out
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        let out = ArrayList<GenericType>(0)
        for (param in genericTypeParams) {
            out.add(param)
        }
        return out
    }

    public func SetReturnValue(ret: LocalVar): Unit {
        ret.SetRetValue(true)
        retValue = ret
    }

    public func GetReturnValue(): Option<LocalVar> {
        return retValue
    }

    public func GetReturnType(): Option<Type> {
        if (let Some(lambdaFuncTy) <- funcTy) {
            return lambdaFuncTy.GetReturnType()
        }
        return None
    }

    public override func RemoveSelfFromBlock(): Unit {
        if (let Some(lambdaBody) <- body) {
            lambdaBody.ClearBlockGroup()
        }
        body = None
        ClearBlockGroups()
        super.RemoveSelfFromBlock()
    }

    public func DetachLiftedBodyAndRemoveSelf(): Unit {
        body = None
        ClearBlockGroups()
        super.RemoveSelfFromBlock()
    }

    public func GetCapturedVariables(): ArrayList<Value> {
        let captured = ArrayList<Value>(0)
        if (let Some(lambdaBody) <- body) {
            CollectCapturedFromBlockGroup(lambdaBody, this, lambdaBody, captured)
        }
        return captured
    }

    public func LambdaOperandsToString(indent: Int64): String {
        let parts = ArrayList<String>(0)
        for (param in params) {
            parts.add("\n" + param.ToString(indent + 1))
        }
        let retText = if (let Some(retTy) <- GetReturnType()) { retTy.ToString() } else { "<none>" }
        return "[" + identifier + "]" + TypeVecToString("<", genericTypeParams, ">", delimiter: ",") + "(" +
            JoinStrings(parts, "") + "): " + retText
    }

    public override func AddExtraComment(): String {
        let parts = ArrayList<String>(0)
        if (isCompileTimeValue) {
            parts.add("compileTimeVal")
        }
        if (isLocalFunc) {
            parts.add("localFunc")
        }
        if (!srcCodeIdentifier.isEmpty()) {
            parts.add("srcCodeIdentifier: " + srcCodeIdentifier)
        }
        if (let Some(hostFunc) <- GetParamDftValHostFunc()) {
            parts.add("paramDftValHostFunc: " + hostFunc.GetIdentifier())
        }
        return JoinStrings(parts, ", ")
    }

    public override func Clone(builder: CHIRBuilder, parent: Block): Expression {
        let lambdaFuncTy = funcTy ?? throw IllegalArgumentException("lambda clone requires a function type")
        let newIdentifier = identifier + "." + gLambdaClonedIdx.fetchAdd(1).toString()
        let cloned = builder.CreateLambda(GetResult().getOrThrow().GetType().getOrThrow(), lambdaFuncTy, parent, isLocalFunc: IsLocalFunc(),
            identifier: newIdentifier, srcCodeIdentifier: GetSrcCodeIdentifier(),
            genericTypeParams: GetGenericTypeParams())
        if (IsCompileTimeValue()) {
            cloned.SetCompileTimeValue()
        }
        if (let Some(decl) <- genericDecl) { cloned.SetGenericDecl(decl) }
        cloned.paramDftValHostParam = paramDftValHostParam
        if (let Some(lambdaBody) <- body) {
            let clonedBody = lambdaBody.Clone(builder, cloned)
            for (param in GetParams()) {
                if (let Some(paramTy) <- param.GetType()) {
                    let clonedParam = builder.CreateParameter(paramTy, INVALID_LOCATION, cloned)
                    clonedParam.CopyBaseInfoFrom(param)
                    clonedParam.SetSrcCodeIdentifier(param.GetSrcCodeIdentifier())
                }
            }
            let (blockIdx, exprIdx) = GetAllocExprOfRetVal(GetBody().getOrThrow())
            let clonedRet = clonedBody.GetBlockByIdx(blockIdx).GetExpressionByIdx(exprIdx).GetResult().getOrThrow()
            cloned.SetReturnValue(clonedRet)
        }
        cloned.GetResult().getOrThrow().AppendAttributeInfo(GetResult().getOrThrow().GetAttributeInfo())
        return cloned
    }
}

private func MakeLambdaGroups(body: BlockGroup): ArrayList<BlockGroup> {
    let groups = ArrayList<BlockGroup>(0)
    groups.add(body)
    return groups
}

private func MakeForInExecutionOrder(first: BlockGroup, second: BlockGroup, third: BlockGroup): ArrayList<BlockGroup> {
    let groups = ArrayList<BlockGroup>(0)
    groups.add(first)
    groups.add(second)
    groups.add(third)
    return groups
}

private func GetAllocExprOfRetVal(body: BlockGroup): (Int64, Int64) {
    let blocks = body.GetBlocks()
    var blockIdx: Int64 = 0
    while (blockIdx < blocks.size) {
        let exprs = blocks[blockIdx].GetExpressions()
        var exprIdx: Int64 = 0
        while (exprIdx < exprs.size) {
            if (let Some(result) <- exprs[exprIdx].GetResult()) {
                if (result.IsRetValue()) {
                    return (blockIdx, exprIdx)
                }
            }
            exprIdx++
        }
        blockIdx++
    }
    CJC_ABORT()
    return (0, 0)
}

private func ContainsParameter(values: ArrayList<Parameter>, param: Parameter): Bool {
    for (value in values) {
        if (value.nodeId == param.nodeId) {
            return true
        }
    }
    return false
}

private func CollectCapturedFromBlockGroup(group: BlockGroup, lambdaExpr: Lambda, rootBody: BlockGroup,
    captured: ArrayList<Value>): Unit {
    for (block in group.GetBlocks()) {
        for (expr in block.GetExpressions()) {
            CollectCapturedFromExpressionOperands(expr, lambdaExpr, rootBody, captured)
            if (!expr.IsLambda()) {
                for (subGroup in expr.GetBlockGroups()) {
                    CollectCapturedFromBlockGroup(subGroup, lambdaExpr, rootBody, captured)
                }
            }
        }
    }
}

private func CollectCapturedFromExpressionOperands(expr: Expression, lambdaExpr: Lambda, rootBody: BlockGroup,
    captured: ArrayList<Value>): Unit {
    for (i in 0..expr.GetNumOfOperands()) {
        let operand = expr.StoredOperand(i)
        var shouldCapture = false
        if (let Some(localVar) <- operand.AsLocalVar()) {
            var isLambdaResult = false
            if (let Some(lambdaResult) <- lambdaExpr.GetResult()) {
                isLambdaResult = lambdaResult.nodeId == localVar.nodeId
            }
            if (!isLambdaResult) {
                if (let Some(ownerGroup) <- localVar.GetOwnerBlockGroup()) {
                    shouldCapture = ownerGroup.nodeId != rootBody.nodeId
                } else {
                    shouldCapture = true
                }
            }
        } else if (let Some(param) <- operand.AsParameter()) {
            if (let Some(ownerLambda) <- param.GetOwnerLambda()) {
                shouldCapture = ownerLambda.nodeId != lambdaExpr.nodeId
            } else {
                shouldCapture = true
            }
        }
        var alreadyCaptured = false
        for (capturedValue in captured) {
            if (refEq(capturedValue, operand)) {
                alreadyCaptured = true
                break
            }
        }
        if (shouldCapture && !alreadyCaptured) {
            captured.add(operand)
        }
    }
}

private func ValueIdsToString(values: ArrayList<Value>): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.GetIdentifier())
    }
    return JoinStrings(parts, ", ")
}

private func HasGenericInNonFuncScope(ty: Type): Bool {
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

private func TypeCastIfNeeded(value: Value, expectedTy: Type, builder: CHIRBuilder, parentBlock: Block,
    loc: DebugLocation, needCheck!: Bool = true): (Value, ArrayList<Expression>) {
    let valueTy = value.GetType() ?? return (value, ArrayList<Expression>())
    if (valueTy.IsNothing()) {
        return (value, ArrayList<Expression>())
    }
    if (valueTy != expectedTy) {
        let newExprs = ArrayList<Expression>()
        var tmpValue = value
        if (valueTy.StripAllRefs().IsGeneric() && valueTy.IsRef()) {
            let load = builder.CreateLoad(valueTy.StripAllRefs(), value, parentBlock)
            newExprs.add(load)
            tmpValue = load.GetResult().getOrThrow()
        }
        let ret: Expression = if (valueTy.IsNumeric() && expectedTy.IsNumeric()) {
            builder.CreateNumericCast(expectedTy, tmpValue, parentBlock, overflowStrategy: OverflowStrategy.NA)
        } else {
            builder.CreateClassStaticCast(expectedTy, tmpValue, parentBlock)
        }
        ret.SetDebugLocation(loc)
        newExprs.add(ret)
        ret.Set<NeedCheckCast, Bool>(needCheck)
        return (ret.GetResult().getOrThrow(), newExprs)
    }
    return (value, ArrayList<Expression>())
}

private func TransformGenericIfNeeded(value: Value, expectedTy: Type, builder: CHIRBuilder, parentBlock: Block,
    loc: DebugLocation, needCheck!: Bool = true): (Option<Value>, ArrayList<Expression>) {
    let valueTy = value.GetType() ?? return (None, ArrayList<Expression>())
    if (valueTy.IsEnum() && (expectedTy.IsTuple() || expectedTy.IsUnsignedInteger())) {
        return (None, ArrayList<Expression>())
    }
    if ((valueTy.IsTuple() || valueTy.IsUnsignedInteger()) && expectedTy.IsEnum()) {
        return (None, ArrayList<Expression>())
    }
    if (valueTy.IsStructArray() && expectedTy.IsStructArray()) {
        return (None, ArrayList<Expression>())
    }
    if (HasGenericInNonFuncScope(expectedTy) && !HasGenericInNonFuncScope(valueTy)) {
        let ret = builder.CreateCastToGeneric(expectedTy, value, parentBlock)
        ret.SetDebugLocation(loc)
        let _ = needCheck
        return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
    } else if (HasGenericInNonFuncScope(valueTy) && !HasGenericInNonFuncScope(expectedTy)) {
        let ret = builder.CreateCastToConcrete(expectedTy, value, parentBlock)
        ret.SetDebugLocation(loc)
        let _ = needCheck
        return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
    }
    return (None, ArrayList<Expression>())
}

private func LeftTypeIsBoxOfRightType(left: Type, right: Type): Bool {
    if (!left.IsRef()) {
        return false
    }
    let refTy = (left as RefType).getOrThrow()
    let boxType = (refTy.GetBaseType() as BoxType) ?? return false
    return right == boxType.GetBaseType()
}

private func BoxIfNeeded(value: Value, expectedTy: Type, builder: CHIRBuilder, parentBlock: Block,
    loc: DebugLocation, needCheck!: Bool = true): (Option<Value>, ArrayList<Expression>) {
    let srcTy = value.GetType() ?? return (None, ArrayList<Expression>())
    var srcIsValueTy = srcTy.IsValueType()
    if (let Some(refTy) <- (srcTy as RefType)) {
        CJC_ASSERT(!refTy.GetBaseType().IsRef())
        srcIsValueTy = refTy.GetBaseType().IsValueType()
    }
    let srcIsReferenceTy = srcTy.IsRef() && (srcTy as RefType).getOrThrow().GetBaseType().IsReferenceType()

    var dstIsValueTy = expectedTy.IsValueType()
    if (let Some(refTy) <- (expectedTy as RefType)) {
        CJC_ASSERT(!refTy.GetBaseType().IsRef())
        dstIsValueTy = refTy.GetBaseType().IsValueType()
    }
    let dstIsReferenceTy = expectedTy.IsRef() && (expectedTy as RefType).getOrThrow().GetBaseType().IsReferenceType()
    if (srcIsValueTy && dstIsReferenceTy) {
        let newExprs = ArrayList<Expression>()
        var boxSrcVal = value
        if (srcTy.IsRef()) {
            let loadSrc = builder.CreateLoad((srcTy as RefType).getOrThrow().GetBaseType(), boxSrcVal, parentBlock)
            newExprs.add(loadSrc)
            loadSrc.SetDebugLocation(loc)
            boxSrcVal = loadSrc.GetResult().getOrThrow()
        }
        let ret = builder.CreateBox(expectedTy, boxSrcVal, parentBlock)
        ret.SetDebugLocation(loc)
        let _ = needCheck
        newExprs.add(ret)
        return (Some(ret.GetResult().getOrThrow()), newExprs)
    } else if (srcIsReferenceTy && dstIsValueTy) {
        if (expectedTy.IsRef()) {
            let ret = builder.CreateUnBoxToRef(expectedTy, value, parentBlock)
            ret.SetDebugLocation(loc)
            let _ = needCheck
            return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
        } else {
            let ret = builder.CreateUnBoxToValue(expectedTy, value, parentBlock)
            ret.SetDebugLocation(loc)
            let _ = needCheck
            return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
        }
    } else if (LeftTypeIsBoxOfRightType(srcTy, expectedTy)) {
        let ret = builder.CreateUnBoxToValue(expectedTy, value, parentBlock)
        ret.SetDebugLocation(loc)
        let _ = needCheck
        return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
    } else if (LeftTypeIsBoxOfRightType(expectedTy, srcTy)) {
        let ret = builder.CreateBox(expectedTy, value, parentBlock)
        ret.SetDebugLocation(loc)
        let _ = needCheck
        return (Some(ret.GetResult().getOrThrow()), ArrayList<Expression>([ret]))
    }
    return (None, ArrayList<Expression>())
}

public func TypeCastOrBoxIfNeeded(value: Value, expectedTy: Type, builder: CHIRBuilder, parentBlock: Block,
    needCheck!: Bool = true): (Value, ArrayList<Expression>) {
    return TypeCastOrBoxIfNeeded(value, expectedTy, builder, parentBlock, INVALID_LOCATION, needCheck: needCheck)
}

public func TypeCastOrBoxIfNeeded(value: Value, expectedTy: Type, builder: CHIRBuilder, parentBlock: Block,
    loc: DebugLocation, needCheck!: Bool = true): (Value, ArrayList<Expression>) {
    var ret = BoxIfNeeded(value, expectedTy, builder, parentBlock, loc, needCheck: needCheck)
    if (let Some(result) <- ret[0]) {
        return (result, ret[1])
    }
    ret = TransformGenericIfNeeded(value, expectedTy, builder, parentBlock, loc, needCheck: needCheck)
    if (let Some(result) <- ret[0]) {
        return (result, ret[1])
    }
    return TypeCastIfNeeded(value, expectedTy, builder, parentBlock, loc, needCheck: needCheck)
}

public open class ExpressionBase {
    private let expr: Expression

    protected init(expr: Expression) {
        this.expr = expr
    }

    public func GetRawExpr(): Expression {
        return expr
    }

    public func GetResult(): Option<LocalVar> {
        return expr.GetResult()
    }

    public func GetOperands(): ArrayList<Value> {
        return expr.GetNonSuccessorOperands()
    }
}

public open class FuncCallBase <: ExpressionBase {
    private let expr: Option<FuncCall>
    private let exprE: Option<FuncCallWithException>

    public init(expression: Expression) {
        super(expression)
        if (let Some(funcCall) <- (expression as FuncCall)) {
            expr = funcCall
            exprE = None
        } else {
            expr = None
            exprE = (expression as FuncCallWithException).getOrThrow()
        }
    }

    public init(expression: FuncCall) {
        super(expression)
        expr = expression
        exprE = None
    }

    public init(expression: FuncCallWithException) {
        super(expression)
        expr = None
        exprE = expression
    }

    public func GetArgs(): ArrayList<Value> {
        if (let Some(call) <- expr) {
            return call.GetArgs()
        }
        return exprE.getOrThrow().GetArgs()
    }

    public func GetThisType(): Option<Type> {
        if (let Some(call) <- expr) {
            return call.GetThisType()
        }
        return exprE.getOrThrow().GetThisType()
    }

    public func GetInstantiatedTypeArgs(): ArrayList<Type> {
        if (let Some(call) <- expr) {
            return call.GetInstantiatedTypeArgs()
        }
        return exprE.getOrThrow().GetInstantiatedTypeArgs()
    }

    public func GetInstantiatedTypeArgsRef(): ArrayList<Type> {
        if (let Some(call) <- expr) {
            return call.GetInstantiatedTypeArgs()
        }
        return exprE.getOrThrow().GetInstantiatedTypeArgs()
    }
}

public class ApplyBase <: FuncCallBase {
    private let expr: Option<Apply>
    private let exprE: Option<TryApply>

    public init(expression: Expression) {
        super(expression)
        if (expression.GetExprKind() == ExprKind.APPLY) {
            expr = (expression as Apply).getOrThrow()
            exprE = None
        } else {
            expr = None
            exprE = (expression as TryApply).getOrThrow()
        }
    }

    public init(expression: Apply) {
        super(expression)
        expr = expression
        exprE = None
    }

    public init(expression: TryApply) {
        super(expression)
        expr = None
        exprE = expression
    }

    public func GetCallee(): Value {
        if (let Some(apply) <- expr) {
            return apply.GetCallee()
        }
        return exprE.getOrThrow().GetCallee()
    }

    public func GetInstParentCustomTyOfCallee(builder: CHIRBuilder): Option<Type> {
        if (let Some(apply) <- expr) {
            return apply.GetInstParentCustomTyOfCallee(builder)
        }
        return exprE.getOrThrow().GetInstParentCustomTyOfCallee(builder)
    }
}
