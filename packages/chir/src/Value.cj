package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import cjcj::utils.{CJC_ASSERT, IsDebugAssertEnabled}
import std.collection.*
import std.sort.*
import std.sync.{AtomicInt64, Mutex}

// Independent lock stripes for metadata publication and shared use lists.
private let declarationLocks = Array<Mutex>(256, { _ => Mutex() })
private let userLocks = Array<Mutex>(256, { _ => Mutex() })

// Scoped opt-out for fallback body translation where arena.RebuildGlobalUses rebuilds
// all global/function uses directly from arena bodies.
private let skipSharedUserTrackingActive = AtomicInt64(0)
private let skipSharedUserTracking = ThreadLocal<Bool>()

internal func IsSkippingSharedUserTracking(): Bool {
    if (skipSharedUserTrackingActive.load() == 0) { return false }
    return skipSharedUserTracking.get() ?? false
}

internal func WithSkipSharedUserTracking<T>(body: () -> T): T {
    let prev = skipSharedUserTracking.get()
    skipSharedUserTrackingActive.fetchAdd(1)
    skipSharedUserTracking.set(Some(true))
    try { return body() } finally {
        skipSharedUserTracking.set(prev)
        skipSharedUserTrackingActive.fetchAdd(-1)
    }
}

public open class Value <: Base & Hashable & Equatable<Value> {
    private var ty: Option<Type>
    private var identifier: String
    private let kind: ValueKind
    private var storedUsers: Option<ArrayList<Expression>> = None
    // Shared writers hold UserListLock. Borrowers have exclusive access.
    private prop users: ArrayList<Expression> {
        get() {
            if (let Some(list) <- storedUsers) { return list }
            let list = ArrayList<Expression>(0)
            storedUsers = Some(list)
            return list
        }
    }
    private let isSharedUserList: Bool
    private var userRewrite: Option<UserRewrite> = None

    public init(ty: Option<Type>, identifier: String, kind: ValueKind) {
        super(sharedAttributes: kind == ValueKind.KIND_GLOBALVAR || kind == ValueKind.KIND_FUNC)
        let sharedGlobal = kind == ValueKind.KIND_GLOBALVAR || kind == ValueKind.KIND_FUNC
        isSharedUserList = sharedGlobal || kind == ValueKind.KIND_LITERAL
        this.ty = ty
        this.identifier = identifier
        this.kind = kind
    }

    public operator func ==(right: Value): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Value): Bool {
        return nodeId != right.nodeId
    }

    public override func hashCode(): Int64 {
        return nodeId.hashCode()
    }

    public func IsBlock(): Bool { return kind == ValueKind.KIND_BLOCK }
    public func IsGlobal(): Bool { return kind == ValueKind.KIND_GLOBALVAR || kind == ValueKind.KIND_FUNC }
    public func IsLiteral(): Bool { return kind == ValueKind.KIND_LITERAL }
    public func IsLocalVar(): Bool { return kind == ValueKind.KIND_LOCALVAR }
    public func IsFuncWithBody(): Bool {
        if (let Some(fn) <- AsFunction()) {
            return fn.GetBody().isSome()
        }
        return false
    }

    public func IsGlobalVarWithInitializer(): Bool {
        if (let Some(globalVar) <- AsGlobalVar()) {
            return globalVar.GetInitializerValue().isSome() || globalVar.GetInitFunc().isSome()
        }
        return false
    }

    public func GetType(): Option<Type> {
        return ty
    }

    public func SetType(newType: Type): Unit {
        ty = newType
    }

    public open func GetSrcCodeIdentifier(): String {
        return ""
    }

    public func GetIdentifier(): String {
        return identifier
    }

    public func SetIdentifier(newIdentifier: String): Unit {
        identifier = newIdentifier
    }

    public func GetIdentifierWithoutPrefix(): String {
        if (identifier.size > 0) {
            return identifier[1..]
        }
        return identifier
    }

    @When[test]
    func GetUserMutex(): Option<Mutex> {
        return if (IsGlobal()) { UserListLock() } else { None }
    }

    internal func IsSharedUserList(): Bool {
        return isSharedUserList
    }

    private func UserListLock(): Option<Mutex> {
        if (!isSharedUserList) { return None }
        return Some(userLocks[nodeId % userLocks.size])
    }

    public func GetUsers(): ArrayList<Expression> {
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { return storedUsers?.clone() ?? ArrayList<Expression>(0) }
        }
        return storedUsers?.clone() ?? ArrayList<Expression>(0)
    }

    public func GetUsersCount(): Int64 {
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { return storedUsers?.size ?? 0 }
        }
        return storedUsers?.size ?? 0
    }

    // Borrowed list for callers that own the value or have joined all workers.
    public func GetUsersRef(): ArrayList<Expression> {
        if (let Some(mutex) <- UserListLock()) { synchronized(mutex) { return users } }
        return users
    }

    public func AddUserOnly(expr: Expression): Unit {
        if (isSharedUserList) {
            if (IsSkippingSharedUserTracking()) { return }
            let mutex = userLocks[nodeId % userLocks.size]
            synchronized(mutex) { users.add(expr) }
        } else { users.add(expr) }
    }

    public func RemoveUserOnly(expr: Expression): Unit {
        RemoveMatchingUsers(expr, true)
    }

    // Ordinary values have one user entry per operand occurrence.  This
    // path removes exactly one entry; callers use it for index replacement,
    // counted bulk replacement, and per-operand erasure.  Block CFG edges
    // continue to use RemovePredecessor and the all-match RemoveUserOnly API.
    public func RemoveUserOccurrenceOnly(expr: Expression): Unit {
        RemoveMatchingUsers(expr, false)
    }

    private func RemoveMatchingUsers(expr: Expression, removeAll: Bool): Unit {
        if (isSharedUserList) {
            if (IsSkippingSharedUserTracking()) { return }
            let mutex = userLocks[nodeId % userLocks.size]
            synchronized(mutex) { RemoveMatchingUsersUnderOwner(expr, removeAll) }
        } else { RemoveMatchingUsersUnderOwner(expr, removeAll) }
    }

    private func RemoveMatchingUsersUnderOwner(expr: Expression, removeAll: Bool): Unit {
        if (let Some(rewrite) <- userRewrite) {
            if (rewrite.threadId == Thread.currentThread.id && rewrite.RecordRemoval(expr, removeAll)) {
                return
            }
        }
        for (idx in 0..users.size) {
            if (users[idx].nodeId == expr.nodeId) {
                if (removeAll) {
                    CompactMatchingUsers(expr.nodeId, idx)
                } else {
                    users.remove(at: idx)
                }
                return
            }
        }
    }

    // The slot at first is already known to match. Keep the list object and survivor order.
    private func CompactMatchingUsers(id: Int64, first: Int64): Int64 {
        let size = users.size
        var next = first
        for (idx in first + 1..size) {
            let user = users[idx]
            if (user.nodeId != id) {
                users[next] = user
                next++
            }
        }
        users.remove(next..size)
        return size - next
    }

    // After lowering has joined, restore serial function order without disturbing each worker's
    // append order (including repeated operands and remove/re-add operations).
    public func OrderNewUsers(prefixSize: Int64, ownerOrder: HashMap<Int64, Int64>): Unit {
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { OrderNewUsersUnderOwner(prefixSize, ownerOrder) }
        } else { OrderNewUsersUnderOwner(prefixSize, ownerOrder) }
    }

    private func OrderNewUsersUnderOwner(prefixSize: Int64, ownerOrder: HashMap<Int64, Int64>): Unit {
        if ((storedUsers?.size ?? 0) - prefixSize <= 1) { return }
        let appended = ArrayList<Expression>(users.size - prefixSize)
        for (idx in prefixSize..users.size) { appended.add(users[idx]) }
        let rank = { expr: Expression =>
            let fn = expr.GetTopLevelFunc().getOrThrow()
            ownerOrder.get(fn.nodeId).getOrThrow()
        }
        sort(appended, by: { left: Expression, right: Expression =>
            let a = rank(left)
            let b = rank(right)
            if (a < b) { Ordering.LT } else if (a > b) { Ordering.GT } else { Ordering.EQ }
        }, stable: true)
        for (idx in 0..appended.size) { users[prefixSize + idx] = appended[idx] }
    }

    // Moves every occurrence of expr to the end of the list, keeping the occurrence count.
    public func MoveUserToTail(expr: Expression): Unit {
        if (isSharedUserList) {
            if (IsSkippingSharedUserTracking()) { return }
            let mutex = userLocks[nodeId % userLocks.size]
            synchronized(mutex) { MoveUserToTailUnderOwner(expr) }
        } else { MoveUserToTailUnderOwner(expr) }
    }

    private func MoveUserToTailUnderOwner(expr: Expression): Unit {
        for (idx in 0..users.size) {
            if (users[idx].nodeId == expr.nodeId) {
                let moved = CompactMatchingUsers(expr.nodeId, idx)
                for (_ in 0..moved) { users.add(expr) }
                return
            }
        }
    }

    public func ClearUsersOnly(): Unit {
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { storedUsers?.clear() }
        } else { storedUsers?.clear() }
    }

    internal func RemoveUsersByIds(deadIds: HashSet<Int64>): Unit {
        if (deadIds.isEmpty()) {
            return
        }
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { RemoveUsersByIdsUnderOwner(deadIds) }
        } else { RemoveUsersByIdsUnderOwner(deadIds) }
    }

    private func RemoveUsersByIdsUnderOwner(deadIds: HashSet<Int64>): Unit {
        let size = users.size
        if (size == 0) {
            return
        }
        var next: Int64 = 0
        var idx: Int64 = 0
        while (idx < size) {
            let user = users[idx]
            if (!deadIds.contains(user.nodeId)) {
                if (next != idx) {
                    users[next] = user
                }
                next++
            }
            idx++
        }
        if (next < size) {
            users.remove(next..size)
        }
    }

    public func ReplaceWith(newValue: Value): Unit {
        ReplaceWith(newValue, None)
    }

    public func ReplaceWith(newValue: Value, scope: Option<BlockGroup>): Unit {
        let oldUsers = GetUsers()
        let rewrite: Option<UserRewrite> =
            if (oldUsers.size >= 16 && nodeId != newValue.nodeId) { BeginUserRewrite() } else { None }
        try {
            for (user in oldUsers) {
                if (user.GetParentBlock().isNone()) { continue }
                if (let Some(scopeGroup) <- scope) {
                    if (!IsNestedBlockOf(user.GetParentBlockGroup(), scopeGroup)) { continue }
                }
                if (let Some(batch) <- rewrite) {
                    if (!batch.BeginUser(user)) { continue }
                }
                // Keep polymorphic operand replacement, including CFG and Invoke bookkeeping.
                user.ReplaceOperand(this, newValue)
            }
        } finally {
            if (let Some(batch) <- rewrite) {
                if (let Some(mutex) <- UserListLock()) {
                    synchronized(mutex) { FinishUserRewrite(batch) }
                } else { FinishUserRewrite(batch) }
            }
        }
    }

    private func BeginUserRewrite(): Option<UserRewrite> {
        if (let Some(mutex) <- UserListLock()) {
            synchronized(mutex) { return BeginUserRewriteUnderOwner() }
        }
        return BeginUserRewriteUnderOwner()
    }

    private func BeginUserRewriteUnderOwner(): Option<UserRewrite> {
        if (userRewrite.isSome()) { return None }
        let batch = UserRewrite()
        userRewrite = Some(batch)
        return batch
    }

    private func FinishUserRewrite(batch: UserRewrite): Unit {
        userRewrite = None
        let size = users.size
        var next: Int64 = 0
        for (idx in 0..size) {
            let user = users[idx]
            if (!batch.ConsumeRemoval(user)) {
                if (idx != next) { users[next] = user }
                next++
            }
        }
        if (next < size) { users.remove(next..size) }
    }

    public func IsCompileTimeValue(): Bool {
        if (IsLiteral()) {
            return true
        }
        if (let Some(local) <- AsLocalVar()) {
            if (let Some(expr) <- local.GetExpr()) {
                return expr.IsConstant()
            }
        }
        return TestAttr(Attribute.CONST)
    }

    public open func ToString(indent: Int64): String {
        let typeText = if (let Some(valueTy) <- ty) { valueTy.ToString() } else { "<none>" }
        return IndentToString(indent) + identifier + ": " + typeText
    }

    public open func AsParameter(): Option<Parameter> { return None }
    public open func AsLocalVar(): Option<LocalVar> { return None }
    public open func AsBlock(): Option<Block> { return None }
    public open func AsBlockGroup(): Option<BlockGroup> { return None }
    public open func AsFunction(): Option<Function> { return None }
    public open func AsGlobalVar(): Option<GlobalVar> { return None }
}

// A large ReplaceWith records the removals requested by Expression.ReplaceOperand and
// compacts once. Other threads still use normal list operations; no lock is nested
// with the replacement value's mutex. As before, the caller owns the operand mutations.
private class UserRewrite {
    let threadId = Thread.currentThread.id
    private let removals = HashMap<Int64, Int64>()

    func BeginUser(user: Expression): Bool {
        if (removals.contains(user.nodeId)) { return false }
        removals[user.nodeId] = 0
        return true
    }

    func RecordRemoval(user: Expression, removeAll: Bool): Bool {
        let count = removals.get(user.nodeId) ?? return false
        if (count >= 0) { removals[user.nodeId] = if (removeAll) { -1 } else { count + 1 } }
        return true
    }

    func ConsumeRemoval(user: Expression): Bool {
        let count = removals.get(user.nodeId) ?? return false
        if (count > 0) { removals[user.nodeId] = count - 1 }
        return count != 0
    }
}

public class Parameter <: Value {
    public var paramDftValFunc: Option<Value> = None
    private var ownerFunc: Option<Function> = None
    private var ownerLambda: Option<Lambda> = None
    private var srcCodeIdentifier: String = ""
    private var annoInfo: Option<AnnoInfo> = None

    public init(ty: Type, id: String, ownerFunc: Option<Function>) {
        super(ty, id, ValueKind.KIND_PARAMETER)
        this.ownerFunc = ownerFunc
        if (let Some(fn) <- ownerFunc) {
            if (!fn.TestAttr(Attribute.PREVIOUSLY_DESERIALIZED)) {
                fn.AddParam(this)
            }
        }
    }

    public init(ty: Type, id: String, ownerLambda: Lambda) {
        super(ty, id, ValueKind.KIND_PARAMETER)
        this.ownerLambda = ownerLambda
        ownerLambda.AddParam(this)
    }

    public override func AsParameter(): Option<Parameter> { return this }

    public override func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(newName: String): Unit {
        srcCodeIdentifier = newName
    }

    public func GetOwnerFunc(): Option<Function> {
        return ownerFunc
    }

    public func SetOwnerFunc(owner: Function): Unit {
        ownerFunc = owner
        ownerLambda = None
    }

    public func GetOwnerLambda(): Option<Lambda> {
        return ownerLambda
    }

    public func SetOwnerLambda(owner: Lambda): Unit {
        ownerLambda = owner
        ownerFunc = None
    }

    public func GetTopLevelFunc(): Option<Function> {
        if (ownerFunc.isSome()) {
            return ownerFunc
        }
        if (let Some(lambdaExpr) <- ownerLambda) {
            return lambdaExpr.GetTopLevelFunc()
        }
        return None
    }

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { return annoInfo }
    }

    public func GetAnnoInfo(): AnnoInfo {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (annoInfo.isNone()) { annoInfo = Some(AnnoInfo()) }
            return annoInfo.getOrThrow()
        }
    }

    public func SetAnnoInfo(info: AnnoInfo): Unit {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { annoInfo = Some(info) }
    }

    public override func ToString(indent: Int64): String {
        let typeText = if (let Some(valueTy) <- GetType()) { valueTy.ToString() } else { "<none>" }
        var out = GetAnnoInfoIfPresent()?.ToString(indent: indent) ?? ""
        if (!out.isEmpty()) {
            out += "\n"
        }
        out += IndentToString(indent) + GetAttributeInfo().ToString() + GetIdentifier()
        if (!srcCodeIdentifier.isEmpty()) {
            out += "[" + srcCodeIdentifier + "]"
        }
        return out + ": " + typeText
    }
}

public class LocalVar <: Value {
    private var expr: Option<Expression> = None
    private var isRetValue: Bool = false
    private var srcCodeIdentifier: String = ""

    public init(ty: Type, indexStr: String, expr: Option<Expression>) {
        super(ty, indexStr, ValueKind.KIND_LOCALVAR)
        this.expr = expr
        if (let Some(ownerExpr) <- expr) {
            ownerExpr.SetResult(this)
        }
    }

    public override func AsLocalVar(): Option<LocalVar> { return this }

    public func GetExpr(): Option<Expression> {
        return expr
    }

    public func SetExpr(newExpr: Expression): Unit {
        expr = newExpr
        newExpr.SetResult(this)
    }

    public override func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(newName: String): Unit {
        srcCodeIdentifier = newName
    }

    public override func GetDebugLocation(): DebugLocation {
        if (let Some(ownerExpr) <- expr) {
            return ownerExpr.GetDebugLocation()
        }
        return super.GetDebugLocation()
    }

    public func GetDebugExpr(): Option<Debug> {
        var idx = GetUsersRef().size - 1
        while (idx >= 0) {
            if (let Some(debugExpr) <- (GetUsersRef()[idx] as Debug)) {
                return debugExpr
            }
            idx--
        }
        return None
    }

    public func IsRetValue(): Bool {
        return isRetValue
    }

    public func SetRetValue(flag: Bool): Unit {
        isRetValue = flag
    }

    public func GetOwnerBlockGroup(): Option<BlockGroup> {
        if (let Some(ownerExpr) <- expr) {
            return ownerExpr.GetParentBlockGroup()
        }
        return None
    }

    public func GetTopLevelFunc(): Option<Function> {
        if (let Some(ownerExpr) <- expr) {
            return ownerExpr.GetTopLevelFunc()
        }
        return None
    }

    public override func ToString(indent: Int64): String {
        let typeText = if (let Some(valueTy) <- GetType()) { valueTy.ToString() } else { "<none>" }
        var out = IndentToString(indent) + GetAttributeInfo().ToString() + GetIdentifier()
        if (!srcCodeIdentifier.isEmpty()) {
            out += "[" + srcCodeIdentifier + "]"
        }
        return out + ": " + typeText
    }
}

public class Block <: Value & Hashable & Equatable<Block> {
    private var parentGroup: Option<BlockGroup> = None
    private let exprs: ArrayList<Expression> = ArrayList<Expression>(0)
    private let predecessors: ArrayList<Block> = ArrayList<Block>(0)
    private var exceptions: Option<ArrayList<ClassType>> = None

    public init(identifier: String, parentGroup: Option<BlockGroup>) {
        super(None, identifier, ValueKind.KIND_BLOCK)
        this.parentGroup = parentGroup
        if (let Some(group) <- parentGroup) {
            group.AddBlock(this)
        }
    }

    public operator func ==(right: Block): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Block): Bool {
        return nodeId != right.nodeId
    }

    public override func AsBlock(): Option<Block> { return this }

    public func GetSuccessors(): ArrayList<Block> {
        if (let Some(term) <- GetTerminator()) {
            return term.GetSuccessors()
        }
        return ArrayList<Block>()
    }

    public func GetPredecessors(): ArrayList<Block> {
        return predecessors.clone()
    }

    public func GetPredecessorsRef(): ArrayList<Block> {
        return predecessors
    }

    public func SetExceptions(ep: ArrayList<ClassType>): Unit {
        let out = ArrayList<ClassType>()
        for (ty in ep) {
            out.add(ty)
        }
        exceptions = out
    }

    public func GetExceptions(): ArrayList<ClassType> {
        if (let Some(ep) <- exceptions) {
            let out = ArrayList<ClassType>()
            for (ty in ep) {
                out.add(ty)
            }
            return out
        }
        return ArrayList<ClassType>()
    }

    public func IsLandingPadBlock(): Bool {
        return exceptions.isSome()
    }

    public func AppendExpressions(expressions: ArrayList<Expression>): Unit {
        for (expression in expressions) {
            AppendExpression(expression)
        }
    }

    public func AppendExprOnly(expr: Expression): Unit {
        if (IsDebugAssertEnabled()) {
            CJC_ASSERT(refEq(expr.GetParentBlockGroup().getOrThrow(), GetParentBlockGroup().getOrThrow()))
        }
        exprs.add(expr)
        expr.SetInBlock(true)
    }

    public func AppendNonTerminatorExpression(expression: Expression): Unit {
        if (IsDebugAssertEnabled()) {
            CJC_ASSERT(!expression.IsTerminator())
            CJC_ASSERT(refEq(expression.GetParentBlockGroup().getOrThrow(), GetParentBlockGroup().getOrThrow()))
        }
        if (expression.IsInBlock()) {
            if (let Some(parentBlock) <- expression.GetParentBlock()) {
                parentBlock.RemoveExprOnly(expression)
            }
        }
        expression.SetParent(this)
        AppendExprOnly(expression)
    }

    public func AppendExpression(expression: Expression): Unit {
        if (let Some(term) <- expression.AsTerminator()) {
            AppendTerminator(term)
        } else {
            AppendNonTerminatorExpression(expression)
        }
    }

    public func AppendTerminator(term: Expression): Unit {
        if (IsDebugAssertEnabled()) {
            CJC_ASSERT(refEq(term.GetParentBlockGroup().getOrThrow(), GetParentBlockGroup().getOrThrow()))
        }
        if (term.IsInBlock()) {
            if (let Some(parentBlock) <- term.GetParentBlock()) {
                for (successor in term.GetSuccessors()) {
                    successor.RemovePredecessor(parentBlock)
                }
                parentBlock.RemoveExprOnly(term)
            }
        }
        term.SetParent(this)
        AppendExprOnly(term)
        for (successor in term.GetSuccessors()) {
            successor.AddPredecessor(this)
        }
    }

    public func InsertExprIntoHead(expr: Expression): Unit {
        if (IsDebugAssertEnabled()) {
            CJC_ASSERT(refEq(expr.GetParentBlockGroup().getOrThrow(), GetParentBlockGroup().getOrThrow()))
            CJC_ASSERT(!expr.IsTerminator())
        }
        if (expr.IsInBlock()) {
            if (let Some(parentBlock) <- expr.GetParentBlock()) {
                parentBlock.RemoveExprOnly(expr)
            }
        }
        exprs.add(expr, at: 0)
        expr.SetParent(this)
        expr.SetInBlock(true)
    }

    public func GetExpressionByIdx(idx: Int64): Expression {
        return exprs[idx]
    }

    public func GetExpressions(): ArrayList<Expression> {
        return exprs.clone()
    }

    public func GetExpressionsRef(): ArrayList<Expression> {
        return exprs
    }

    public func GetExpressionsNum(): Int64 {
        var res: Int64 = 0
        for (expr in exprs) {
            if (let Some(lambdaExpr) <- (expr as Lambda)) {
                let lambdaBody = lambdaExpr.GetBody().getOrThrow()
                res += lambdaBody.GetExpressionsNum()
            }
        }
        res += exprs.size
        return res
    }

    public func GetTerminator(): Option<Expression> {
        if (exprs.isEmpty()) {
            return None
        }
        return exprs[exprs.size - 1].AsTerminator()
    }

    public func GetParentBlockGroup(): Option<BlockGroup> {
        return parentGroup
    }

    public func SetParentBlockGroup(parent: BlockGroup): Unit {
        parentGroup = parent
    }

    public func ClearParentBlockGroup(): Unit {
        parentGroup = None
    }

    public func GetTopLevelFunc(): Option<Function> {
        if (let Some(group) <- parentGroup) {
            return group.GetTopLevelFunc()
        }
        return None
    }

    public func RemoveSelfFromBlockGroup(): Unit {
        if (let Some(group) <- parentGroup) {
            group.RemoveBlock(this)
            if (let Some(entry) <- group.GetEntryBlock()) {
                if (refEq(entry, this)) {
                    group.SetEntryBlock(None)
                }
            }
        }
        parentGroup = None
        ClearPredecessorsOnly()
        ClearUsersOnly()
        if (let Some(term) <- GetTerminator()) {
            term.RemoveSelfFromBlock()
        }
        let detachedExprs = exprs.clone()
        ClearExprsOnly()
        for (expr in detachedExprs) {
            expr.RemoveSelfFromBlock()
        }
    }

    public func RemoveExprOnly(expr: Expression): Unit {
        if (!expr.IsInBlock()) {
            return
        }
        let size = exprs.size
        if (size > 0 && refEq(exprs[size - 1], expr)) {
            exprs.remove(at: size - 1)
            expr.SetInBlock(false)
            return
        }
        var idx: Int64 = 0
        while (idx < size) {
            if (refEq(exprs[idx], expr)) {
                exprs.remove(at: idx)
                expr.SetInBlock(false)
                break
            }
            idx++
        }
    }

    public func AddPredecessor(block: Block): Unit {
        var hasBlock = false
        for (predecessor in predecessors) {
            if (refEq(predecessor, block)) {
                hasBlock = true
                break
            }
        }
        if (!hasBlock) {
            AppendPredecessorOnly(block)
            AddUserOnly(block.GetTerminator().getOrThrow())
        }
    }

    public func AppendPredecessorOnly(block: Block): Unit {
        predecessors.add(block)
    }

    public func RemovePredecessorOnly(block: Block): Unit {
        var idx: Int64 = 0
        while (idx < predecessors.size) {
            if (refEq(predecessors[idx], block)) {
                predecessors.remove(at: idx)
                continue
            }
            idx++
        }
    }

    public func RemovePredecessor(block: Block): Unit {
        RemovePredecessorOnly(block)
        if (let Some(term) <- block.GetTerminator()) {
            RemoveUserOnly(term)
        }
    }

    public func ClearPredecessorsOnly(): Unit {
        predecessors.clear()
    }

    public func ClearExprsOnly(): Unit {
        for (expr in exprs) {
            expr.SetInBlock(false)
        }
        exprs.clear()
    }

    public func Clone(builder: CHIRBuilder, newGroup: BlockGroup): Block {
        let newBlock = builder.CreateBlock(newGroup)
        newBlock.CopyBaseInfoFrom(this)
        if (let Some(blockExceptions) <- exceptions) {
            newBlock.SetExceptions(blockExceptions)
        }
        for (expr in exprs) {
            let newExpr = expr.Clone(builder, newBlock)
            newBlock.AppendExpression(newExpr)
            newExpr.CopyBaseInfoFrom(expr)
            if (let Some(sourceResult) <- expr.GetResult()) {
                if (let Some(clonedResult) <- newExpr.GetResult()) {
                    clonedResult.CopyBaseInfoFrom(sourceResult)
                }
            }
        }
        return newBlock
    }

    public override func ToString(indent: Int64): String {
        var out = IndentToString(indent) + GetAttributeInfo().ToString()
        out += "Block " + GetIdentifier() + ": "
        let comments = ArrayList<String>()
        if (!predecessors.isEmpty()) {
            let predecessorValues = ArrayList<Value>()
            for (predecessor in predecessors) {
                predecessorValues.add(predecessor)
            }
            comments.add("predecessors: " + ValueIdVecToString("[", predecessorValues, "]"))
        }
        let baseComment = BaseCommentToString()
        if (!baseComment.isEmpty()) {
            comments.add(baseComment)
        }
        if (IsLandingPadBlock()) {
            let exceptionText = TypeVecToString("[", GetExceptions(), "]")
            if (exceptionText.isEmpty()) {
                comments.add("exceptions: [All]")
            } else {
                comments.add(exceptionText)
            }
        }
        out += CommentToString(comments)
        for (expr in exprs) {
            out += "\n" + expr.ToString(indent + 1)
        }
        return out
    }
}

public class BlockGroup <: Value & Hashable & Equatable<BlockGroup> {
    private var entryBlock: Option<Block> = None
    private let blocks: ArrayList<Block> = ArrayList<Block>(0)
    private var ownerFunc: Option<Function> = None
    private var ownerExpression: Option<Expression> = None

    public init(identifier: String) {
        super(None, identifier, ValueKind.KIND_BLOCK_GROUP)
    }

    public operator func ==(right: BlockGroup): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: BlockGroup): Bool {
        return nodeId != right.nodeId
    }

    public override func AsBlockGroup(): Option<BlockGroup> { return this }

    public func GetExpressionsNum(): Int64 {
        var num: Int64 = 0
        for (block in blocks) {
            num += block.GetExpressionsNum()
        }
        return num
    }

    public func AddBlock(block: Block): Unit {
        var hasBlock = false
        for (item in blocks) {
            if (refEq(item, block)) {
                hasBlock = true
                break
            }
        }
        if (!hasBlock) {
            blocks.add(block)
        }
        block.SetParentBlockGroup(this)
        if (entryBlock.isNone()) {
            entryBlock = block
        }
    }

    public func GetBlockByIdx(idx: Int64): Block {
        return blocks[idx]
    }

    public func GetBlocks(): ArrayList<Block> {
        return blocks.clone()
    }

    public func GetBlocksRef(): ArrayList<Block> {
        return blocks
    }

    public func GetEntryBlock(): Option<Block> {
        return entryBlock
    }

    public func SetEntryBlock(block: Option<Block>): Unit {
        if (let None <- block) {
            entryBlock = None
            return
        }
        let realBlock = block.getOrThrow()
        var hasBlock = false
        for (item in blocks) {
            if (refEq(item, realBlock)) {
                hasBlock = true
                break
            }
        }
        if (!hasBlock) {
            AddBlock(realBlock)
        }
        entryBlock = realBlock
    }

    public func GetTopLevelFunc(): Option<Function> {
        if (ownerFunc.isSome()) {
            return ownerFunc
        }
        if (let Some(expr) <- ownerExpression) {
            return expr.GetTopLevelFunc()
        }
        return None
    }

    public func GetOwnerFunc(): Option<Function> {
        return ownerFunc
    }

    public func SetOwnerFunc(fn: Function): Unit {
        if (let Some(oldOwnerFunc) <- ownerFunc) {
            oldOwnerFunc.RemoveBody()
        }
        if (let Some(oldOwnerExpr) <- ownerExpression) {
            if (let Some(lambdaExpr) <- (oldOwnerExpr as Lambda)) {
                lambdaExpr.RemoveBody()
            }
        }
        if (let Some(oldOwnerExpr) <- ownerExpression) {
            RemoveUserOnly(oldOwnerExpr)
            ownerExpression = None
        }
        ownerFunc = fn
    }

    public func GetOwnerExpression(): Option<Expression> {
        return ownerExpression
    }

    public func SetOwnerExpression(expr: Expression): Unit {
        if (expr.IsLambda()) {
            CJC_ASSERT(ownerExpression.isNone() || ownerExpression.getOrThrow().IsLambda())
        } else {
            CJC_ASSERT(ownerFunc.isNone() &&
                (ownerExpression.isNone() || !ownerExpression.getOrThrow().IsLambda()))
        }
        if (expr.IsLambda()) {
            if (let Some(oldOwnerFunc) <- ownerFunc) {
                oldOwnerFunc.RemoveBody()
                ownerFunc = None
            } else if (let Some(oldOwnerExpr) <- ownerExpression) {
                if (let Some(lambdaExpr) <- (oldOwnerExpr as Lambda)) {
                    lambdaExpr.RemoveBody()
                }
            }
        }
        if (let Some(oldExpr) <- ownerExpression) {
            RemoveUserOnly(oldExpr)
        }
        ownerExpression = expr
        AddUserOnly(expr)
    }

    public func RemoveBlock(block: Block): Unit {
        var idx: Int64 = 0
        while (idx < blocks.size) {
            if (refEq(blocks[idx], block)) {
                blocks.remove(at: idx)
                continue
            }
            idx++
        }
    }

    public func ClearBlocksOnly(): Unit {
        blocks.clear()
    }

    public func ClearOwnedGroupFast(): Unit {
        for (block in blocks) {
            block.ClearParentBlockGroup()
        }
        blocks.clear()
        entryBlock = None
        ownerFunc = None
        if (let Some(expr) <- ownerExpression) {
            RemoveUserOnly(expr)
            ownerExpression = None
        }
        ClearUsersOnly()
    }

    public func SetOwnedFuncOnly(newFunc: Option<Function>): Unit {
        ownerFunc = newFunc
    }

    public func ClearBlockGroup(): Unit {
        for (block in GetBlocks()) {
            block.RemoveSelfFromBlockGroup()
        }
        ClearBlocksOnly()
        SetEntryBlock(None)
        SetOwnedFuncOnly(None)
        if (let Some(expr) <- ownerExpression) {
            RemoveUserOnly(expr)
        }
        ownerExpression = None
    }

    public func Clone(builder: CHIRBuilder, newFunc: Function): BlockGroup {
        let newGroup = builder.CreateBlockGroup(newFunc)
        newGroup.SetOwnerFunc(newFunc)
        newGroup.CopyBaseInfoFrom(this)
        CloneBlocks(builder, newGroup)
        return newGroup
    }

    public func Clone(builder: CHIRBuilder, newLambda: Lambda): BlockGroup {
        let parentFunc = newLambda.GetTopLevelFunc()
        if (parentFunc.isNone()) {
            throw IllegalArgumentException("lambda block-group clone requires a top-level function")
        }
        let ownerFunc = parentFunc.getOrThrow()
        let newGroup = builder.CreateBlockGroup(ownerFunc)
        if (newLambda.GetBody().isNone()) {
            newLambda.InitBody(newGroup)
        } else {
            newGroup.SetOwnerExpression(newLambda)
        }
        newGroup.CopyBaseInfoFrom(this)
        CloneBlocks(builder, newGroup)
        return newGroup
    }

    public func Clone(builder: CHIRBuilder, exclave: Exclave): BlockGroup {
        let group = builder.CreateBlockGroup(exclave.GetTopLevelFunc().getOrThrow())
        exclave.AppendBlockGroup(group)
        group.CopyBaseInfoFrom(this)
        CloneBlocks(builder, group)
        return group
    }

    private func CloneBlocks(builder: CHIRBuilder, target: BlockGroup): Unit {
        if (!target.GetBlocksRef().isEmpty() || target.GetEntryBlock().isSome()) {
            throw IllegalArgumentException("target block group for clone must be empty")
        }
        let blockMap = HashMap<Int64, Block>()
        for (sourceBlock in blocks) {
            let clonedBlock = sourceBlock.Clone(builder, target)
            if (let Some(entry) <- entryBlock) {
                if (entry.nodeId == sourceBlock.nodeId) {
                    target.SetEntryBlock(clonedBlock)
                }
            }
            blockMap.add(sourceBlock.nodeId, clonedBlock)
        }
        for (clonedBlock in target.GetBlocks()) {
            if (let Some(term) <- clonedBlock.GetTerminator()) {
                let successors = term.GetSuccessors()
                var idx: Int64 = 0
                while (idx < successors.size) {
                    if (let Some(mappedBlock) <- blockMap.get(successors[idx].nodeId)) {
                        term.ReplaceSuccessor(idx, mappedBlock)
                    }
                    idx++
                }
            }
        }
    }

    public override func ToString(indent: Int64): String {
        var out = IndentToString(indent) + "{ Block Group: " + GetIdentifier()
        out += CommentToString(BaseCommentToString()) + "\n"
        if (!blocks.isEmpty()) {
            let blockSet = blocks.clone()
            sort(blockSet, by: { left: Block, right: Block =>
                if (left.GetIdentifier() < right.GetIdentifier()) {
                    Ordering.LT
                } else if (left.GetIdentifier() > right.GetIdentifier()) {
                    Ordering.GT
                } else {
                    Ordering.EQ
                }
            })
            let sortedBlocks = TopologicalSort(entryBlock.getOrThrow())
            for (block in sortedBlocks) {
                out += block.ToString(indent) + "\n"
                var idx: Int64 = 0
                while (idx < blockSet.size) {
                    if (blockSet[idx] == block) {
                        blockSet.remove(at: idx)
                        break
                    }
                    idx++
                }
            }
            for (block in blockSet) {
                out += block.ToString(indent) + "\n"
            }
        }
        return out + IndentToString(indent) + "}"
    }
}

public abstract class GlobalValue <: Value {
    private var srcCodeIdentifier: String
    private var rawMangledName: String
    private var packageName: String
    internal var declaredParent: Option<CustomTypeDef> = None
    private var storedFeatures: Option<ArrayList<String>> = None
    private var annoInfo: Option<AnnoInfo> = None
    private var linkage: Linkage = Linkage.EXTERNAL

    public init(kind: ValueKind, ty: Option<Type>, identifier: String, srcCodeIdentifier: String,
        rawMangledName: String, packageName: String) {
        super(ty, identifier, kind)
        this.srcCodeIdentifier = srcCodeIdentifier
        this.rawMangledName = rawMangledName
        this.packageName = packageName
    }

    public func GetPackageName(): String {
        return packageName
    }

    public override func GetSrcCodeIdentifier(): String {
        return srcCodeIdentifier
    }

    public func SetSrcCodeIdentifier(name: String): Unit {
        srcCodeIdentifier = name
    }

    public func GetRawMangledName(): String {
        return rawMangledName
    }

    public func SetRawMangledName(name: String): Unit {
        rawMangledName = name
    }

    public func GetFeatures(): ArrayList<String> {
        return storedFeatures?.clone() ?? ArrayList<String>(0)
    }

    public func SetFeatures(newFeatures: ArrayList<String>): Unit {
        if (newFeatures.isEmpty()) {
            storedFeatures = None
            return
        }
        let features = ArrayList<String>(newFeatures.size)
        for (feature in newFeatures) {
            if (!features.contains(feature)) { features.add(feature) }
        }
        sort(features)
        storedFeatures = Some(features)
    }

    public func AddFeature(feature: String): Unit {
        let features = storedFeatures ?? ArrayList<String>(1)
        if (!features.contains(feature)) {
            features.add(feature)
            sort(features)
            storedFeatures = Some(features)
        }
    }

    public func GetParentCustomTypeDef(): Option<CustomTypeDef> {
        return declaredParent
    }

    public func SetOuterDeclaredOrExtendedDef(def: CustomTypeDef): Unit {
        declaredParent = def
    }

    public func IsSrcCodeImported(): Bool

    func GetAnnoInfoIfPresent(): Option<AnnoInfo> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { return annoInfo }
    }

    public func GetAnnoInfo(): AnnoInfo {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (annoInfo.isNone()) { annoInfo = Some(AnnoInfo()) }
            return annoInfo.getOrThrow()
        }
    }

    public func SetAnnoInfo(info: AnnoInfo): Unit {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) { annoInfo = Some(info) }
    }

    public func SetLinkage(value: Linkage): Unit {
        linkage = value
    }

    public func GetLinkage(): Linkage {
        return linkage
    }

    public func SetLinkTypeInfo(linkType: BasicLinkage): Unit {
        Set<LinkTypeInfo, BasicLinkage>(linkType)
    }

    public func GetLinkTypeInfo(): BasicLinkage {
        return Get<LinkTypeInfo, BasicLinkage>()
    }

    public func GlobalValueCommentToString(): String {
        let result = ArrayList<String>()
        result.add(BaseCommentToString())
        if (!srcCodeIdentifier.isEmpty()) {
            result.add("srcCodeIdentifier: " + srcCodeIdentifier)
        }
        if (!rawMangledName.isEmpty()) {
            result.add("rawMangledName: " + rawMangledName)
        }
        if (!packageName.isEmpty()) {
            result.add("packageName: " + packageName)
        }
        if (let Some(parent) <- declaredParent) {
            result.add("declaredParent: " + parent.GetIdentifier())
        }
        if (let Some(features) <- storedFeatures) {
            result.add("features: {" + JoinStrings(features, ", ") + "}")
        }
        return JoinStrings(result, ", ")
    }
}

// C++ include/cangjie/CHIR/AST2CHIR/AST2CHIR.h:465 annotationTargets keys by GlobalVar* identity. The
// Equatable/Hashable view exposes that pointer identity as the inherited nodeId.
public class GlobalVar <: GlobalValue & Hashable & Equatable<GlobalVar> {
    private var initializer: Option<Value> = None

    public init(ty: Type, identifier: String, srcCodeIdentifier: String, rawMangledName: String, packageName: String) {
        super(ValueKind.KIND_GLOBALVAR, ty, identifier, srcCodeIdentifier, rawMangledName, packageName)
    }

    public operator func ==(right: GlobalVar): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: GlobalVar): Bool {
        return nodeId != right.nodeId
    }

    public override func AsGlobalVar(): Option<GlobalVar> { return this }

    public override func IsSrcCodeImported(): Bool {
        return TestAttr(Attribute.IMPORTED) && initializer.isSome()
    }

    public func IsLocalConst(): Bool {
        return TestAttr(Attribute.CONST) && TestAttr(Attribute.COMPILER_ADD)
    }

    public func GetInitializerValue(): Option<Value> {
        return initializer
    }

    public func SetInitializer(value: LiteralValue): Unit {
        initializer = value
    }

    public func GetInitializer(): Option<LiteralValue> {
        if (let Some(value) <- initializer) {
            return value as LiteralValue
        }
        return None
    }

    public func SetInitFunc(value: Function): Unit {
        initializer = value
    }

    func ClearInitializer(): Unit { initializer = None }

    public func GetInitFunc(): Option<Function> {
        if (let Some(value) <- initializer) {
            return value as Function
        }
        return None
    }

    public override func ToString(indent: Int64): String {
        var out = AddNewLineOrNot(GetAnnoInfo().ToString(indent: indent))
        out += IndentToString(indent) + GetAttributeInfo().ToString() + GetIdentifier() + ": " +
            GetType().getOrThrow().ToString()
        if (let Some(initValue) <- GetInitializer()) {
            out += " = " + initValue.ToString(0)
        } else if (let Some(fn) <- GetInitFunc()) {
            out += " = " + fn.GetIdentifier() + "()"
        }
        out += CommentToString(GlobalValueCommentToString())
        return out
    }
}

// C++ AnalysisWrapper.h:179 keys results by const Function* identity. The
// Equatable/Hashable view exposes that pointer identity as the inherited nodeId.
public class Function <: GlobalValue & Hashable & Equatable<Function> {
    private var funcKind: FuncKind = FuncKind.DEFAULT
    private var body: Option<BlockGroup> = None
    private var params: Option<ArrayList<Parameter>> = None
    private var storedGenerics: Option<ArrayList<GenericType>> = None
    private var returnValue: Option<LocalVar> = None
    var genericDecl: Option<Function> = None
    private var paramDftValHostParam: Option<Parameter> = None
    var blockId: UInt64 = 0u64
    var blockGroupId: UInt64 = 0u64
    var localId: UInt64 = 0u64
    private var propLocation: DebugLocation = DebugLocation()
    var originalLambdaInfo: Option<FuncSigInfo> = None
    private var isCFFIWrapper: Bool = false

    public init(funcType: FuncType, identifier: String, srcCodeIdentifier: String, rawMangledName: String,
        packageName: String, genericTypeParams!: ArrayList<GenericType> = ArrayList<GenericType>(0)) {
        super(ValueKind.KIND_FUNC, funcType, identifier, srcCodeIdentifier, rawMangledName, packageName)
        if (!genericTypeParams.isEmpty()) { storedGenerics = Some(genericTypeParams.clone()) }
    }

    public operator func ==(right: Function): Bool {
        return nodeId == right.nodeId
    }

    public operator func !=(right: Function): Bool {
        return nodeId != right.nodeId
    }

    public override func AsFunction(): Option<Function> { return this }

    public func IsConstructor(): Bool {
        return (funcKind == FuncKind.CLASS_CONSTRUCTOR || funcKind == FuncKind.STRUCT_CONSTRUCTOR ||
            funcKind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR || funcKind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR) &&
            !TestAttr(Attribute.STATIC)
    }

    public func IsFinalizer(): Bool { return funcKind == FuncKind.FINALIZER }
    public func IsGVInit(): Bool { return funcKind == FuncKind.GLOBALVAR_INIT }
    public func IsLambda(): Bool { return funcKind == FuncKind.LAMBDA }
    public func IsStaticInit(): Bool {
        return (funcKind == FuncKind.CLASS_CONSTRUCTOR || funcKind == FuncKind.STRUCT_CONSTRUCTOR) &&
            GetSrcCodeIdentifier() == "static.init"
    }

    public func GetFuncKind(): FuncKind { return funcKind }

    public func SetFuncKind(kind: FuncKind): Unit {
        funcKind = kind
    }

    public func GetGenericDecl(): Option<Function> { return genericDecl }
    public func SetGenericDecl(decl: Function): Unit { genericDecl = decl }

    public func AddGenericTypeParam(param: GenericType): Unit {
        GetGenericTypeParamsRef().add(param)
    }

    public func GetGenericTypeParams(): ArrayList<GenericType> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            return storedGenerics?.clone() ?? ArrayList<GenericType>(0)
        }
    }

    func ResetGenericTypeParams(params: ArrayList<GenericType>): Unit {
        if (params.isEmpty() && storedGenerics.isNone()) { return }
        let list = GetGenericTypeParamsRef()
        list.clear()
        list.add(all: params)
    }

    public func GetGenericTypeParamsRef(): ArrayList<GenericType> {
        synchronized(declarationLocks[nodeId % declarationLocks.size]) {
            if (storedGenerics.isNone()) { storedGenerics = Some(ArrayList<GenericType>(0)) }
            return storedGenerics.getOrThrow()
        }
    }

    public func SetOriginalLambdaInfo(info: FuncSigInfo): Unit {
        if (funcKind != FuncKind.LAMBDA) {
            throw IllegalArgumentException("original lambda info requires lambda function")
        }
        originalLambdaInfo = info
    }

    public func GetOriginalLambdaType(): Option<FuncType> {
        if (funcKind == FuncKind.LAMBDA) {
            if (let Some(info) <- originalLambdaInfo) {
                return info.funcType
            }
            return None
        }
        return GetFuncType()
    }

    public func GetOriginalGenericTypeParams(): ArrayList<GenericType> {
        if (funcKind == FuncKind.LAMBDA) {
            if (let Some(info) <- originalLambdaInfo) {
                return info.GetGenericTypeParams()
            }
            return ArrayList<GenericType>()
        }
        return GetGenericTypeParams()
    }

    public func IsFastNative(): Bool { return TestAttr(Attribute.FAST_NATIVE) }
    public func SetFastNative(fastNative: Bool): Unit {
        if (fastNative) { EnableAttr(Attribute.FAST_NATIVE) } else { DisableAttr(Attribute.FAST_NATIVE) }
    }

    public func IsCFFIWrapper(): Bool { return isCFFIWrapper }
    public func SetCFFIWrapper(isWrapper: Bool): Unit {
        isCFFIWrapper = isWrapper
    }

    public func GetParamDftValHostParam(): Option<Parameter> { return paramDftValHostParam }
    public func GetParamDftValHostFunc(): Option<Function> {
        if (let Some(param) <- paramDftValHostParam) { return param.GetOwnerFunc() }
        return None
    }
    public func SetParamDftValHostParam(param: Parameter): Unit {
        paramDftValHostParam = param
        param.paramDftValFunc = this
    }
    public func ClearParamDftValHostFunc(): Unit {
        if ((let Some(param) <- paramDftValHostParam) && (let Some(fn) <- param.paramDftValFunc) && refEq(fn, this)) {
            param.paramDftValFunc = None
        }
        paramDftValHostParam = None
    }

    public func GenerateBlockId(): UInt64 {
        let id = blockId
        blockId++
        return id
    }

    public func GenerateBlockGroupId(): UInt64 {
        let id = blockGroupId
        blockGroupId++
        return id
    }

    public func GenerateLocalId(): UInt64 {
        let id = localId
        localId++
        return id
    }

    public func GetPropLocation(): DebugLocation { return propLocation }
    public func SetPropLocation(loc: DebugLocation): Unit { propLocation = loc }

    public func GetNumOfParams(): Int64 { return params?.size ?? 0 }

    public func GetFuncType(): Option<FuncType> {
        if (let Some(ty) <- GetType()) {
            return ty as FuncType
        }
        return None
    }

    public func GetReturnType(): Option<Type> {
        if (let Some(funcTy) <- GetFuncType()) {
            return funcTy.GetReturnType()
        }
        return None
    }

    public func GetOverrideSrcFuncType(): Option<FuncType> { return Get<OverrideSrcFuncType, Option<FuncType>>() }
    public func SetOverrideSrcFuncType(funcTy: FuncType): Unit {
        Set<OverrideSrcFuncType, Option<FuncType>>(Some(funcTy))
    }
    public func ClearOverrideSrcFuncType(): Unit { Remove<OverrideSrcFuncType>() }

    public func GetWrappedRawMethod(): Option<Function> { return Get<WrappedRawMethod, Option<Function>>() }
    public func SetWrappedRawMethod(method: Function): Unit { Set<WrappedRawMethod, Option<Function>>(Some(method)) }
    public func GetBody(): Option<BlockGroup> { return body }

    public func RemoveBody(): Unit {
        body = None
    }

    public func InitBody(newBody: BlockGroup): Unit {
        if (body.isSome()) {
            throw IllegalArgumentException("function body already initialized")
        }
        body = newBody
        var updateOwner = true
        if (let Some(owner) <- newBody.GetOwnerFunc()) {
            updateOwner = owner.nodeId != nodeId
        }
        if (updateOwner) {
            newBody.SetOwnerFunc(this)
        }
    }

    public func DestroyFuncBody(): Unit {
        returnValue = None
        if (let Some(funcBody) <- body) {
            for (block in funcBody.GetBlocks()) {
                for (expr in block.GetExpressions()) {
                    expr.RemoveSelfFromBlock()
                }
            }
        }
        body = None
    }

    public func GetEntryBlock(): Option<Block> {
        if (let Some(funcBody) <- body) {
            return funcBody.GetEntryBlock()
        }
        return None
    }

    public func AddParam(param: Parameter): Unit {
        if (params.isNone()) { params = Some(ArrayList<Parameter>(1)) }
        params.getOrThrow().add(param)
        param.SetOwnerFunc(this)
    }

    public func RemoveParams(): Unit {
        params = None
    }

    public func GetParam(index: Int64): Parameter {
        return params.getOrThrow()[index]
    }

    public func GetParams(): ArrayList<Parameter> {
        return params?.clone() ?? ArrayList<Parameter>(0)
    }

    public func GetReturnValue(): Option<LocalVar> { return returnValue }
    public func SetReturnValue(ret: LocalVar): Unit {
        returnValue = ret
        ret.SetRetValue(true)
    }

    public func ReplaceReturnValue(newReturn: Option<LocalVar>, builder: CHIRBuilder): Unit {
        if (let Some(curFuncTy) <- GetFuncType()) {
            let paramTys = curFuncTy.GetParamTypes()
            let newReturnTy = if (let Some(newRet) <- newReturn) {
                if (let Some(retTy) <- newRet.GetType()) {
                    if (let Some(refTy) <- (retTy as RefType)) {
                        refTy.GetBaseType()
                    } else {
                        retTy
                    }
                } else {
                    builder.context.GetVoidTy()
                }
            } else {
                builder.context.GetVoidTy()
            }
            SetType(builder.context.GetFuncTy(paramTys, newReturnTy, hasVarLenParam: curFuncTy.HasVarArg(),
                isCFunc: curFuncTy.IsCFunc()))
        }
        if (let Some(oldRet) <- returnValue) {
            oldRet.SetRetValue(false)
        }
        returnValue = newReturn
        if (let Some(newRetValue) <- returnValue) {
            newRetValue.SetRetValue(true)
        }
    }

    public func GetExpressionsNum(): Int64 {
        if (let Some(funcBody) <- body) {
            return funcBody.GetExpressionsNum()
        }
        return 0
    }

    public func GetParentCustomTypeOrExtendedType(): Option<Type> {
        if (let Some(def) <- GetParentCustomTypeDef()) {
            return def.GetType()
        }
        return None
    }

    public func GetOuterDeclaredOrExtendedDef(): Option<CustomTypeDef> {
        let declaredParent = GetParentCustomTypeDef() ?? return None
        if (let Some(extendDef) <- (declaredParent as ExtendDef)) {
            if (let Some(extendedType) <- extendDef.GetExtendedType()) {
                if (let Some(customTy) <- (extendedType as CustomType)) {
                    return customTy.GetCustomTypeDef()
                }
            }
            return None
        }
        return declaredParent
    }

    public func IsMemberFunc(): Bool {
        return GetParentCustomTypeDef().isSome()
    }

    public func IsStructMethod(): Bool {
        if (let Some(outerDef) <- GetOuterDeclaredOrExtendedDef()) {
            return outerDef.IsStruct()
        }
        return false
    }

    public func IsInExtend(): Bool {
        if (let Some(def) <- GetParentCustomTypeDef()) {
            return def.GetCustomKind() == CustomDefKind.TYPE_EXTEND
        }
        return false
    }

    public func IsCFunc(): Bool {
        if (let Some(valueTy) <- GetType()) {
            return valueTy.IsCFunc()
        }
        return false
    }

    public func IsPureAbstract(): Bool {
        return TestAttr(Attribute.ABSTRACT) && body.isNone()
    }

    public override func IsSrcCodeImported(): Bool {
        return TestAttr(Attribute.IMPORTED) && body.isSome()
    }

    public override func ToString(indent: Int64): String {
        var out = AddNewLineOrNot(GetAnnoInfo().ToString(indent: indent))
        out += IndentToString(indent) + GetAttributeInfo().ToString()
        if (IsFastNative()) {
            out += "[fastNative] "
        }
        if (IsCFFIWrapper()) {
            out += "[CFFIWrapper] "
        }
        let genericTypeParams = GetGenericTypeParams()
        let params = GetParams()
        out += "Func " + GetIdentifier() + TypeVecToString("<", genericTypeParams, ">") + "("
        for (param in params) {
            out += "\n" + param.ToString(indent + 1)
        }
        if (!params.isEmpty()) {
            out += "\n" + IndentToString(indent)
        }
        out += "): " + GetReturnType().getOrThrow().ToString()
        let comments = ArrayList<String>()
        let globalValueComment = GlobalValueCommentToString()
        if (!globalValueComment.isEmpty()) {
            comments.add(globalValueComment)
        }
        let genericConstraints = GetGenericTypeConstaintsStr(genericTypeParams)
        if (!genericConstraints.isEmpty()) {
            comments.add(genericConstraints)
        }
        if (funcKind != FuncKind.DEFAULT) {
            comments.add("kind: " + FuncKindName(funcKind))
        }
        if (let Some(genericFunction) <- genericDecl) {
            comments.add("genericDecl: " + genericFunction.GetIdentifier())
        }
        if (let Some(hostFunction) <- GetParamDftValHostFunc()) {
            comments.add("paramDftValHostFunc: " + hostFunction.GetIdentifier())
        }
        if (funcKind == FuncKind.LAMBDA) {
            comments.add("originalLambdaInfo: " + originalLambdaInfo.getOrThrow().ToString())
        }
        if (!propLocation.IsInvalidPos()) {
            comments.add("propLoc: " + propLocation.ToString())
        }
        out += CommentToString(comments)
        if (let Some(funcBody) <- body) {
            out += "\n" + funcBody.ToString(indent)
        }
        return out
    }
}

public func IsNestedBlockOf(group: Option<BlockGroup>, scope: BlockGroup): Bool {
    if (let Some(curGroup) <- group) {
        if (curGroup.nodeId == scope.nodeId) {
            return true
        }
        if (let Some(ownerExpr) <- curGroup.GetOwnerExpression()) {
            return IsNestedBlockOf(ownerExpr.GetParentBlockGroup(), scope)
        }
    }
    return false
}
