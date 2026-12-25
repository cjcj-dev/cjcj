package cjcj::ast

import std.collection.*
import std.sync.{AtomicBool, AtomicInt64, AtomicOptionReference, AtomicUInt64, Mutex}

// Keep invalid and combined masks out of the single-flag API.
public struct SemaFlag {
    let mask: UInt16
    private init(mask: UInt16) { this.mask = mask }

    public static let isConst = SemaFlag(1 << 0)
    public static let isBaseFunc = SemaFlag(1 << 1)
    public static let isInFlowExpr = SemaFlag(1 << 2)
    public static let isTupleAccess = SemaFlag(1 << 3)
    public static let isAlone = SemaFlag(1 << 4)
    public static let compilerAddedTyArgs = SemaFlag(1 << 5)
    public static let isExposedAccess = SemaFlag(1 << 6)
    public static let isPattern = SemaFlag(1 << 7)
    public static let isThis = SemaFlag(1 << 8)
    public static let isSuper = SemaFlag(1 << 9)
    public static let needRuntimeTypeCheck = SemaFlag(1 << 10)
    public static let matchBeforeRuntime = SemaFlag(1 << 11)
}

public struct CallResolution {
    public let resolvedFunction: Option<FuncDecl>
    public let callKind: CallKind

    public init(resolvedFunction: Option<FuncDecl>, callKind: CallKind) {
        this.resolvedFunction = resolvedFunction
        this.callKind = callKind
    }
}

// The bucket remains stable after Sema. Downstream readers may still call a
// lazy AST property, which can initialize this value without editing the map.
// Atomic publication keeps reads completely lock-free in all phases while
// still guaranteeing single-instance lazy creation under concurrent readers.
class SemaLazyValue<T> where T <: Object {
    private let value: AtomicOptionReference<T>
    private let lock: Mutex

    init(value: Option<T>, lock: Mutex) {
        this.value = AtomicOptionReference<T>(value)
        this.lock = lock
    }

    func Get(): Option<T> { value.load() }

    func GetOrCreate(create: () -> T): T {
        if (let Some(existing) <- value.load()) { return existing }
        synchronized(lock) {
            if (let Some(existing) <- value.load()) { return existing }
            let created = create()
            value.store(Some(created))
            return created
        }
    }

    func WithValue(value: Option<T>): SemaLazyValue<T> { SemaLazyValue(value, lock) }
}

private let nameRefLazyLocks = Array<Mutex>(64, { _ => Mutex() })
private let nextNameRefLockStripe = AtomicUInt64(0)

private func NextNameRefLazyLock(): Mutex {
    let stripe = nextNameRefLockStripe.fetchAdd(1)
    return nameRefLazyLocks[Int64(stripe & 63)]
}

public struct NameRefResolution {
    private let types: SemaLazyValue<ArrayList<Ty>>
    func GetStoredInstantiationTypes(): Option<ArrayList<Ty>> {
        return types.Get()
    }
    let typesEdited: Bool
    let typesCleared: Bool
    public prop instantiationTypes: Option<ArrayList<Ty>> {
        get() { types.Get().map { types => ArrayList<Ty>(types.toArray()) } }
    }
    public let callOrPattern: Option<Node>
    public let matchedParentTy: Option<Ty>
    public let aliasTarget: Option<TypeAliasDecl>

    public init(instantiationTypes!: Option<ArrayList<Ty>> = None, callOrPattern!: Option<Node> = None,
        matchedParentTy!: Option<Ty> = None, aliasTarget!: Option<TypeAliasDecl> = None) {
        this(SemaLazyValue(instantiationTypes.map { types => ArrayList<Ty>(types.toArray()) }, NextNameRefLazyLock()),
            (callOrPattern, matchedParentTy, aliasTarget))
    }

    init(types: SemaLazyValue<ArrayList<Ty>>, facts: (Option<Node>, Option<Ty>, Option<TypeAliasDecl>),
        typesEdited!: Bool = false, typesCleared!: Bool = false) {
        this.types = types
        this.typesEdited = typesEdited
        this.typesCleared = typesCleared
        let (call, parent, alias) = facts
        callOrPattern = call
        matchedParentTy = parent
        aliasTarget = alias
    }

    func WithTypes(types: Option<ArrayList<Ty>>, cleared!: Bool = false): NameRefResolution {
        return NameRefResolution(this.types.WithValue(types), (callOrPattern, matchedParentTy, aliasTarget),
            typesEdited: true, typesCleared: typesCleared || cleared)
    }

    func WithFacts(facts: (Option<Node>, Option<Ty>, Option<TypeAliasDecl>)): NameRefResolution {
        return NameRefResolution(types, facts, typesEdited: typesEdited, typesCleared: typesCleared)
    }

    func EnsureInstantiationTypes(): ArrayList<Ty> {
        return types.GetOrCreate({ => ArrayList<Ty>(0) })
    }
}

private let desugarExprBit: UInt16 = 1
private let targetBit: UInt16 = 2
private let constNumBit: UInt16 = 4
private let mapExprBit: UInt16 = 8
private let symbolBit: UInt16 = 16
private let symbolTargetBit: UInt16 = 32
private let callInfoBit: UInt16 = 64
private let nameRefInfoBit: UInt16 = 128
private let aliasTyBit: UInt16 = 256
private let initializerBit: UInt16 = 512
private let symbolBindingBit: UInt16 = 1024

private class SemaBucket {
    var desugarExpr: Option<HashMap<UInt32, Option<Expr>>> = None
    var targets: Option<HashMap<UInt32, Option<Decl>>> = None
    var callInfo: Option<HashMap<UInt32, CallResolution>> = None
    var nameRefInfo: Option<HashMap<UInt32, NameRefResolution>> = None
    var retainedTypeLists: Option<HashMap<UInt32, ArrayList<Ty>>> = None
    var constNumValues: Option<HashMap<UInt32, SemaLazyValue<ConstNumValue>>> = None
    var mapExprs: Option<HashMap<UInt32, Option<Expr>>> = None
    var symbols: Option<HashMap<UInt32, Option<Symbol>>> = None
    var bindings: Option<HashMap<UInt64, (Symbol, Option<Decl>)>> = None
    var aliasTys: Option<HashMap<UInt32, Option<Ty>>> = None
    var initializers: Option<HashMap<UInt32, Option<Expr>>> = None
    var symbolTargets: Option<HashMap<UInt32, Option<Decl>>> = None

    func EnsureDesugarExpr(): HashMap<UInt32, Option<Expr>> {
        if (let Some(map) <- desugarExpr) { return map }
        let map = HashMap<UInt32, Option<Expr>>(2)
        desugarExpr = Some(map)
        return map
    }

    func EnsureTargets(): HashMap<UInt32, Option<Decl>> {
        if (let Some(map) <- targets) { return map }
        let map = HashMap<UInt32, Option<Decl>>(4)
        targets = Some(map)
        return map
    }

    func EnsureCallInfo(): HashMap<UInt32, CallResolution> {
        if (let Some(map) <- callInfo) { return map }
        let map = HashMap<UInt32, CallResolution>(4)
        callInfo = Some(map)
        return map
    }

    func EnsureNameRefInfo(): HashMap<UInt32, NameRefResolution> {
        if (let Some(map) <- nameRefInfo) { return map }
        let map = HashMap<UInt32, NameRefResolution>(4)
        nameRefInfo = Some(map)
        return map
    }

    func EnsureRetainedTypeLists(): HashMap<UInt32, ArrayList<Ty>> {
        if (let Some(map) <- retainedTypeLists) { return map }
        let map = HashMap<UInt32, ArrayList<Ty>>(2)
        retainedTypeLists = Some(map)
        return map
    }

    func EnsureConstNumValues(): HashMap<UInt32, SemaLazyValue<ConstNumValue>> {
        if (let Some(map) <- constNumValues) { return map }
        let map = HashMap<UInt32, SemaLazyValue<ConstNumValue>>(2)
        constNumValues = Some(map)
        return map
    }

    func EnsureMapExprs(): HashMap<UInt32, Option<Expr>> {
        if (let Some(map) <- mapExprs) { return map }
        let map = HashMap<UInt32, Option<Expr>>(2)
        mapExprs = Some(map)
        return map
    }

    func EnsureSymbols(): HashMap<UInt32, Option<Symbol>> {
        if (let Some(map) <- symbols) { return map }
        let map = HashMap<UInt32, Option<Symbol>>(2)
        symbols = Some(map)
        return map
    }

    func EnsureBindings(): HashMap<UInt64, (Symbol, Option<Decl>)> {
        if (let Some(map) <- bindings) { return map }
        let map = HashMap<UInt64, (Symbol, Option<Decl>)>(2)
        bindings = Some(map)
        return map
    }

    func EnsureAliasTys(): HashMap<UInt32, Option<Ty>> {
        if (let Some(map) <- aliasTys) { return map }
        let map = HashMap<UInt32, Option<Ty>>(2)
        aliasTys = Some(map)
        return map
    }

    func EnsureInitializers(): HashMap<UInt32, Option<Expr>> {
        if (let Some(map) <- initializers) { return map }
        let map = HashMap<UInt32, Option<Expr>>(2)
        initializers = Some(map)
        return map
    }

    func EnsureSymbolTargets(): HashMap<UInt32, Option<Decl>> {
        if (let Some(map) <- symbolTargets) { return map }
        let map = HashMap<UInt32, Option<Decl>>(2)
        symbolTargets = Some(map)
        return map
    }

    func Clear(): Unit {
        desugarExpr = None
        targets = None
        callInfo = None
        nameRefInfo = None
        retainedTypeLists = None
        constNumValues = None
        mapExprs = None
        symbols = None
        bindings = None
        aliasTys = None
        initializers = None
        symbolTargets = None
    }
}

public class WriteGuard <: Resource {
    private let release: () -> Unit
    private let threadId = Thread.currentThread.id
    private var closed = false

    init(release: () -> Unit) { this.release = release }

    public func close(): Unit {
        if (Thread.currentThread.id != threadId) { throw IllegalStateException("WriteGuard belongs to another thread") }
        if (!closed) {
            release()
            closed = true
        }
    }

    public func isClosed(): Bool { closed }
}

// Construct on the coordinator at the declaration barrier. Body workers get one
// slot each. Read other bodies' results after join. Synthetic growth is serial.
public class PackageSemaTable {
    public static let SERIAL_SLOT: Int32 = -1
    public let nodeCount: Int64
    private let nodeIds: ASTNodeIdOwner
    private let pkg: Package
    private let ownerSlotByNodeId: Array<Int32>
    private let slotSizes: Array<Int64>
    private let tys: Array<Option<Ty>>
    private let attrs: Array<ASTAttributeBits>
    private let resolvedModes: Array<UInt8>
    private let flags: Array<UInt32>
    private let sparseFields: Array<UInt16>
    private let editedDuringWorkers: Array<AtomicUInt64>
    private let coldDuringWorkers: Array<AtomicUInt64>
    private var workersActive = false
    private let buckets: Array<SemaBucket>
    private let serialBucket = SemaBucket()
    private let syntheticBucket = SemaBucket()
    private let syntheticNodes = ArrayList<Node>(0)
    private let syntheticTys = ArrayList<Option<Ty>>(0)
    private let syntheticAttrs = ArrayList<ASTAttributeBits>(0)
    private let syntheticModes = ArrayList<UInt8>(0)
    private let syntheticFlags = ArrayList<UInt32>(0)
    private let syntheticSparseFields = ArrayList<UInt16>(0)
    private let coordinator = Thread.currentThread.id
    private let activeSlot = ThreadLocal<Int32>()
    private let activeSlotCount = AtomicInt64(0)
    private let serialSlotClaimed = AtomicBool(false)
    private let slotOwnerThreads: Array<AtomicInt64>
    private let claimed: Array<AtomicBool>

    // parsedNodes is the complete AssignPackageNodeIds layout in local ID order.
    public init(ctx: ASTContext, parsedNodes: Array<Node>, ownerSlotByNodeId: Array<Int32>, slotCount: Int32) {
        pkg = ctx.nodeIdPackage ?? throw IllegalStateException("Package Sema table requires the root package context")
        nodeIds = ctx.nodeIds
        nodeCount = parsedNodes.size
        if (nodeCount != ownerSlotByNodeId.size || slotCount < 0) {
            throw IllegalArgumentException("Invalid package Sema layout")
        }
        this.ownerSlotByNodeId = ownerSlotByNodeId.clone()
        let sizes = Array<Int64>(Int64(slotCount), repeat: 0)
        attrs = Array<ASTAttributeBits>(nodeCount, { i =>
            let slot = ownerSlotByNodeId[i]
            if (Int64(ctx.GetNodeId(parsedNodes[i]).raw) != i || slot < SERIAL_SLOT || slot >= slotCount) {
                throw IllegalArgumentException("Invalid package Sema layout at local ID ${i}")
            }
            if (slot != SERIAL_SLOT) {
                if (sizes[Int64(slot)] > 0 && ownerSlotByNodeId[i - 1] != slot) {
                    throw IllegalArgumentException("Non-contiguous Sema body slot ${slot}")
                }
                sizes[Int64(slot)]++
            }
            parsedNodes[i].AttributeBits()
        })
        slotSizes = sizes
        tys = Array<Option<Ty>>(nodeCount, repeat: None)
        resolvedModes = Array<UInt8>(nodeCount, repeat: UInt8.Max)
        flags = Array<UInt32>(nodeCount, repeat: 0)
        sparseFields = Array<UInt16>(nodeCount, repeat: 0)
        let words = (nodeCount + 63) / 64
        editedDuringWorkers = Array<AtomicUInt64>(words, { _ => AtomicUInt64(0) })
        coldDuringWorkers = Array<AtomicUInt64>(words, { _ => AtomicUInt64(0) })
        buckets = Array<SemaBucket>(Int64(slotCount), { _ => SemaBucket() })
        slotOwnerThreads = Array<AtomicInt64>(Int64(slotCount), { _ => AtomicInt64(Int64.Min) })
        claimed = Array<AtomicBool>(Int64(slotCount), { _ => AtomicBool(false) })
    }

    // The coordinator publishes the phase before starting the queue and ends it
    // after every worker has joined. Other workers use the raw barrier fields.
    public func RunBodyWorkers(run: () -> Unit): Unit {
        RequireCoordinator()
        WithParallelBodySema({ =>
            workersActive = true
            try { run() } finally { workersActive = false }
            PublishRetainedTypeLists()
        })
    }

    func IsBodyPhaseActive(): Bool { return workersActive }

    // Only lists handed out before the barrier require reconciliation. Leave
    // the rest of the name-reference facts in their original worker bucket.
    private func PublishRetainedTypeLists(): Unit {
        for (bucket in buckets) {
            if (let Some(retained) <- bucket.retainedTypeLists) {
                let nameRefs = bucket.EnsureNameRefInfo()
                for ((id, original) in retained) {
                    let info = nameRefs[id]
                    let types = ApplyBodyList(Some(original), info.GetStoredInstantiationTypes(), info.typesCleared)
                    nameRefs[id] = info.WithTypes(types)
                }
                bucket.retainedTypeLists = None
            }
        }
    }

    func RememberTypeList(node: Node, original: ArrayList<Ty>): Unit {
        if (workersActive) {
            let i = WriteIndex(node)
            Bucket(i).EnsureRetainedTypeLists()[UInt32(i)] = original
        }
    }

    func CanRead(node: Node): Bool {
        if (!workersActive) { return true }
        let i = Int64(node.nodeId.raw)
        if (i >= nodeCount) { return true }
        let slot = ownerSlotByNodeId[i]
        if (slot == SERIAL_SLOT) { return true }
        // A clear bit can always use the immutable baseline, even while an
        // owner is starting its first edit. Only the owner may read its row.
        if (!HasEdit(editedDuringWorkers, i)) { return false }
        return OwnsWorkerSlot(slot)
    }

    private func CurrentThreadHasActiveSlot(): Bool {
        return activeSlotCount.load() > 0 && activeSlot.get().isSome()
    }

    private func OwnsWorkerSlot(slot: Int32): Bool {
        if (slot < 0 || Int64(slot) >= claimed.size || activeSlotCount.load() == 0) { return false }
        return claimed[Int64(slot)].load() && slotOwnerThreads[Int64(slot)].load() == Thread.currentThread.id
    }

    private func HasEdit(words: Array<AtomicUInt64>, i: Int64): Bool {
        return (words[i >> 6].load() & (1u64 << (i & 63))) != 0
    }

    private func MarkEdit(words: Array<AtomicUInt64>, i: Int64): Unit {
        let word = words[i >> 6]
        let bit = 1u64 << (i & 63)
        if ((word.load() & bit) == 0) { let _ = word.fetchOr(bit) }
    }

    func MayHaveColdEdit(node: Node): Bool {
        if (!workersActive) { return false }
        let i = Int64(node.nodeId.raw)
        return i < nodeCount && HasEdit(coldDuringWorkers, i)
    }

    func MarkColdEdit(node: Node): Unit {
        if (workersActive) { MarkEdit(coldDuringWorkers, Int64(node.nodeId.raw)) }
    }

    // The one atomic claim per body prevents two workers from sharing a bucket.
    // Writes inside the guard check the slot without locking. The coordinator can
    // write serial and synthetic nodes directly, and claim a deferred body for retry.
    public func BeginSlotWrite(slot: Int32): WriteGuard {
        if (slot < SERIAL_SLOT || Int64(slot) >= buckets.size || CurrentThreadHasActiveSlot()) {
            throw IllegalStateException("Invalid or nested Sema write slot")
        }
        let tid = Thread.currentThread.id
        if (slot == SERIAL_SLOT) {
            RequireCoordinator()
            let _ = serialSlotClaimed.compareAndSwap(false, true)
        } else if (!claimed[Int64(slot)].compareAndSwap(false, true)) {
            throw IllegalStateException("Sema slot already has a writer")
        } else {
            slotOwnerThreads[Int64(slot)].store(tid)
        }
        activeSlot.set(slot)
        let _ = activeSlotCount.fetchAdd(1)
        return WriteGuard({ =>
            activeSlot.set(None)
            if (slot == SERIAL_SLOT) {
                serialSlotClaimed.store(false)
            } else {
                slotOwnerThreads[Int64(slot)].store(Int64.Min)
                claimed[Int64(slot)].store(false)
            }
            let _ = activeSlotCount.fetchSub(1)
        })
    }

    private func RequireCoordinator(): Unit {
        if (Thread.currentThread.id != coordinator) { throw IllegalStateException("Coordinator write required") }
    }

    private func RequireSlot(slot: Int32): Unit {
        if (slot >= 0 && Int64(slot) < claimed.size) {
            if (OwnsWorkerSlot(slot)) { return }
        } else if (slot == SERIAL_SLOT) {
            if (activeSlotCount.load() > 0) {
                if (Thread.currentThread.id == coordinator && serialSlotClaimed.load()) { return }
                if (CurrentThreadHasActiveSlot()) {
                    throw IllegalStateException("Write outside assigned Sema slot ${slot}")
                }
            }
            RequireCoordinator()
            return
        }
        throw IllegalStateException("Write outside assigned Sema slot ${slot}")
    }

    private func Index(node: Node): Int64 {
        let id = node.nodeId
        let i = Int64(id.raw)
        if (UInt32(node.astIdentity >> 32) != nodeIds.id || id.raw == NodeId.INVALID.raw || (i >= nodeCount && i - nodeCount >= syntheticTys.size)) {
            throw IllegalStateException("Unassigned, foreign or out-of-range Sema node")
        }
        return i
    }

    func CheckWrite(node: Node): Unit { let _ = WriteIndex(node) }

    private func WriteIndex(node: Node): Int64 {
        let i = Index(node)
        let slot = if (i < nodeCount) { ownerSlotByNodeId[i] } else { SERIAL_SLOT }
        if (workersActive) {
            if (slot == SERIAL_SLOT || !OwnsWorkerSlot(slot)) { throw ForeignBodyWriteException() }
            MarkEdit(editedDuringWorkers, i)
        } else if (let Some(results) <- CurrentBodyResults()) {
            // A worker from another package cannot edit this package.
            if (!results.Owns(node)) { throw ForeignBodyWriteException() }
            RequireSlot(slot)
        } else if (Thread.currentThread.id == coordinator && node.semaStorage.isSome() && !CurrentThreadHasActiveSlot()) {
            // Joined bodies may be rewritten by serial Sema and desugar.
        } else {
            RequireSlot(slot)
        }
        return i
    }

    private func Bucket(i: Int64): SemaBucket {
        if (i >= nodeCount) { return syntheticBucket }
        let slot = ownerSlotByNodeId[i]
        if (slot == SERIAL_SLOT) { return serialBucket }
        return buckets[Int64(slot)]
    }

    func Attach(nodes: Array<Node>): Unit {
        for (i in 0..nodes.size) {
            let node = nodes[i]
            tys[i] = node.GetTy()
            resolvedModes[i] = node.resolvedMode.WireValue()
            node.semaStorage = Some(this)
        }
    }

    public func AllocSyntheticId(node: Node): NodeId {
        RequireSlot(SERIAL_SLOT)
        if (node.astIdentity != 0) { throw IllegalStateException("Synthetic node already has an identity") }
        if (ASTContext.IsForeignSyntax(pkg, node)) { throw IllegalStateException("Synthetic node belongs to another package") }
        if (nodeIds.Count() != nodeCount + syntheticTys.size) {
            throw IllegalStateException("Package NodeId layout changed after Sema table construction")
        }
        let attached = pkg.semaStorage.isSome()
        let initialAttrs = node.StoredAttributeBits()
        let initialTy: Option<Ty> = if (attached) { node.GetTy() } else { None }
        let initialMode = if (attached) { node.resolvedMode.WireValue() } else { UInt8.Max }
        node.astIdentity = nodeIds.Allocate()
        syntheticNodes.add(node)
        syntheticTys.add(initialTy)
        syntheticAttrs.add(initialAttrs)
        syntheticModes.add(initialMode)
        syntheticFlags.add(0)
        syntheticSparseFields.add(0)
        if (attached) { node.semaStorage = Some(this) }
        return node.nodeId
    }

    public func GetTy(node: Node): Option<Ty> {
        let i = Index(node)
        return if (i < nodeCount) { tys[i] } else { syntheticTys[i - nodeCount] }
    }

    public func SetTy(node: Node, ty: Option<Ty>): Unit {
        let i = WriteIndex(node)
        if (i < nodeCount) { tys[i] = ty } else { syntheticTys[i - nodeCount] = ty }
    }

    private func AttrsAt(i: Int64): ASTAttributeBits {
        return if (i < nodeCount) { attrs[i] } else { syntheticAttrs[i - nodeCount] }
    }

    public func TestAttr(node: Node, attr: Attribute): Bool { AttrsAt(Index(node)).TestAttr(attr) }
    func GetAttributeBits(node: Node): ASTAttributeBits { AttrsAt(Index(node)) }
    public func GetAttrs(node: Node): AttributePack { AttributePack(GetAttributeBits(node)) }

    func SetAttrs(node: Node, bits: ASTAttributeBits): Unit {
        StoreAttrs(WriteIndex(node), bits)
    }

    private func StoreAttrs(i: Int64, bits: ASTAttributeBits): Unit {
        if (i < nodeCount) { attrs[i] = bits } else { syntheticAttrs[i - nodeCount] = bits }
    }

    public func SetAttr(node: Node, attr: Attribute, enabled: Bool): Unit {
        let i = WriteIndex(node)
        var bits = AttrsAt(i)
        bits.SetAttr(attr, enabled)
        StoreAttrs(i, bits)
    }

    public func GetResolvedMode(node: Node): ASTMode { FindResolvedMode(node) ?? ASTMode.NOT }

    func FindResolvedMode(node: Node): Option<ASTMode> {
        let i = Index(node)
        let tag = if (i < nodeCount) { resolvedModes[i] } else { syntheticModes[i - nodeCount] }
        return if (tag == UInt8.Max) { None } else { Some(ASTMode.FromWire(tag)) }
    }

    public func SetResolvedMode(node: Node, mode: ASTMode): Unit {
        let i = WriteIndex(node)
        let tag = mode.WireValue()
        if (i < nodeCount) { resolvedModes[i] = tag } else { syntheticModes[i - nodeCount] = tag }
    }

    private func FlagsAt(i: Int64): UInt32 {
        return if (i < nodeCount) { flags[i] } else { syntheticFlags[i - nodeCount] }
    }

    public func GetFlag(node: Node, flag: SemaFlag): Bool { FindFlag(node, flag) ?? false }

    func FindFlag(node: Node, flag: SemaFlag): Option<Bool> {
        let bits = FlagsAt(Index(node))
        let mask = UInt32(flag.mask)
        return if ((bits & (mask << 16)) == 0) { None } else { Some((bits & mask) != 0) }
    }

    public func SetFlag(node: Node, flag: SemaFlag, enabled: Bool): Unit {
        let i = WriteIndex(node)
        let mask = UInt32(flag.mask)
        let old = FlagsAt(i) | (mask << 16)
        let bits = if (enabled) { old | mask } else { old & (UInt32.Max ^ mask) }
        if (i < nodeCount) { flags[i] = bits } else { syntheticFlags[i - nodeCount] = bits }
    }

    private func SparseFieldsAt(i: Int64): UInt16 {
        return if (i < nodeCount) { sparseFields[i] } else { syntheticSparseFields[i - nodeCount] }
    }

    private func MarkSparse(i: Int64, bit: UInt16): Unit {
        let mask = SparseFieldsAt(i) | bit
        if (i < nodeCount) { sparseFields[i] = mask } else { syntheticSparseFields[i - nodeCount] = mask }
    }

    public func GetDesugarExpr(node: Node): Option<Expr> { FindDesugarExpr(node) ?? None }

    func FindDesugarExpr(node: Node): Option<Option<Expr>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & desugarExprBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).desugarExpr) { return map.get(UInt32(i)) }
        return None
    }

    public func SetDesugarExpr(node: Node, value: Option<Expr>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureDesugarExpr()[UInt32(i)] = value
        MarkSparse(i, desugarExprBit)
    }

    public func GetTarget(node: Node): Option<Decl> { FindTarget(node) ?? None }

    func FindTarget(node: Node): Option<Option<Decl>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & targetBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).targets) { return map.get(UInt32(i)) }
        return None
    }

    public func SetTarget(node: Node, value: Option<Decl>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureTargets()[UInt32(i)] = value
        MarkSparse(i, targetBit)
    }

    public func GetConstNumValue(node: Node): Option<ConstNumValue> { FindConstNumValue(node) ?? None }

    func FindConstNumValue(node: Node): Option<Option<ConstNumValue>> {
        return FindConstNumStorage(node).map { stored => stored.Get() }
    }

    func FindConstNumStorage(node: Node): Option<SemaLazyValue<ConstNumValue>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & constNumBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).constNumValues) { return map.get(UInt32(i)) }
        return None
    }

    public func SetConstNumValue(node: Node, value: Option<ConstNumValue>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureConstNumValues()[UInt32(i)] = SemaLazyValue(value, node.LazyFieldLock())
        MarkSparse(i, constNumBit)
    }

    public func GetMapExpr(node: Node): Option<Expr> { FindMapExpr(node) ?? None }

    func FindMapExpr(node: Node): Option<Option<Expr>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & mapExprBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).mapExprs) { return map.get(UInt32(i)) }
        return None
    }

    public func SetMapExpr(node: Node, value: Option<Expr>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureMapExprs()[UInt32(i)] = value
        MarkSparse(i, mapExprBit)
    }

    public func GetSymbol(node: Node): Option<Symbol> { FindSymbol(node) ?? None }

    func FindSymbol(node: Node): Option<Option<Symbol>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & symbolBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).symbols) { return map.get(UInt32(i)) }
        return None
    }

    public func SetSymbol(node: Node, value: Option<Symbol>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureSymbols()[UInt32(i)] = value
        MarkSparse(i, symbolBit)
    }

    public func GetSymbolTarget(node: Node): Option<Decl> {
        if (let Some(symbol) <- node.symbol) {
            if (let Some(value) <- FindSymbolBinding(node, symbol)) { return value }
            if (let Some(value) <- FindSymbolTarget(node)) { return value }
            return symbol.target
        }
        return FindSymbolTarget(node) ?? None
    }

    func FindSymbolTarget(node: Node): Option<Option<Decl>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & symbolTargetBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).symbolTargets) { return map.get(UInt32(i)) }
        return None
    }

    public func SetSymbolTarget(node: Node, value: Option<Decl>): Unit {
        if (let Some(symbol) <- node.symbol) {
            SetSymbolBinding(node, symbol, value)
            return
        }
        let i = WriteIndex(node)
        Bucket(i).EnsureSymbolTargets()[UInt32(i)] = value
        MarkSparse(i, symbolTargetBit)
    }

    public func GetCallInfo(node: Node): Option<CallResolution> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & callInfoBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).callInfo) { return map.get(UInt32(i)) }
        return None
    }

    public func SetCallInfo(node: Node, value: Option<CallResolution>): Unit {
        let i = WriteIndex(node)
        if (let Some(entry) <- value) {
            Bucket(i).EnsureCallInfo()[UInt32(i)] = entry
            MarkSparse(i, callInfoBit)
        } else if (let Some(map) <- Bucket(i).callInfo) {
            map.remove(UInt32(i))
        }
    }

    public func GetNameRefInfo(node: Node): Option<NameRefResolution> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & nameRefInfoBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).nameRefInfo) { return map.get(UInt32(i)) }
        return None
    }

    public func SetNameRefInfo(node: Node, value: Option<NameRefResolution>): Unit {
        let i = WriteIndex(node)
        if (let Some(entry) <- value) {
            Bucket(i).EnsureNameRefInfo()[UInt32(i)] = entry
            MarkSparse(i, nameRefInfoBit)
        } else if (let Some(map) <- Bucket(i).nameRefInfo) {
            map.remove(UInt32(i))
        }
    }

    func FindSymbolBinding(node: Node, symbol: Symbol): Option<Option<Decl>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & symbolBindingBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).bindings) {
            if (let Some(entry) <- map.get((UInt64(i) << 32) | UInt64(symbol.symbolId.raw))) {
                return Some(entry[1])
            }
        }
        return None
    }

    func SetSymbolBinding(node: Node, symbol: Symbol, value: Option<Decl>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureBindings()[(UInt64(i) << 32) | UInt64(symbol.symbolId.raw)] = (symbol, value)
        MarkSparse(i, symbolBindingBit)
    }

    func FindAliasTy(node: Node): Option<Option<Ty>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & aliasTyBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).aliasTys) { return map.get(UInt32(i)) }
        return None
    }

    func SetAliasTy(node: Node, value: Option<Ty>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureAliasTys()[UInt32(i)] = value
        MarkSparse(i, aliasTyBit)
    }

    func FindInitializer(node: Node): Option<Option<Expr>> {
        let i = Index(node)
        if ((SparseFieldsAt(i) & initializerBit) == 0) { return None }
        if (let Some(map) <- Bucket(i).initializers) { return map.get(UInt32(i)) }
        return None
    }

    func SetInitializer(node: Node, value: Option<Expr>): Unit {
        let i = WriteIndex(node)
        Bucket(i).EnsureInitializers()[UInt32(i)] = value
        MarkSparse(i, initializerBit)
    }

    // The baseline comes from immutable syntax nodes in ID order.
    // Validate the whole request before changing a row or dropping the slot's maps.
    public func ClearRange(slot: Int32, baseId: Int64, count: Int64, origAttrs: Array<Node>, nodeOffset!: Int64 = 0): Unit {
        if (slot < 0 || Int64(slot) >= buckets.size || count != slotSizes[Int64(slot)] ||
            baseId < 0 || count > nodeCount || baseId > nodeCount - count ||
            nodeOffset < 0 || nodeOffset > origAttrs.size - count) {
            throw IllegalStateException("Invalid Sema rollback range")
        }
        if (!CurrentThreadHasActiveSlot()) {
            RequireCoordinator()
            try (guard = BeginSlotWrite(slot)) { ClearOwnedRange(slot, baseId, count, origAttrs, nodeOffset) }
        } else {
            RequireSlot(slot)
            ClearOwnedRange(slot, baseId, count, origAttrs, nodeOffset)
        }
    }

    private func ClearOwnedRange(slot: Int32, baseId: Int64, count: Int64, nodes: Array<Node>, nodeOffset: Int64): Unit {
        for (offset in 0..count) {
            let i = baseId + offset
            if (ownerSlotByNodeId[i] != slot || Index(nodes[nodeOffset + offset]) != i) {
                throw IllegalStateException("Rollback crosses Sema body boundary")
            }
        }
        for (offset in 0..count) {
            let i = baseId + offset
            let node = nodes[nodeOffset + offset]
            tys[i] = if (node.semaStorage.isSome()) { node.StoredTy() } else { None }
            attrs[i] = node.StoredAttributeBits()
            resolvedModes[i] = if (node.semaStorage.isSome()) { node.StoredResolvedMode().WireValue() } else { UInt8.Max }
            flags[i] = 0
            sparseFields[i] = 0
        }
        buckets[Int64(slot)] = SemaBucket()
    }

    private static func FlushFlags(node: Node, flagBits: UInt32): Unit {
        let written = flagBits >> 16
        if ((written & 0x7u32) != 0u32) {
            if (let Some(expr) <- (node as Expr)) {
                if ((written & (1u32 << 0)) != 0u32) { expr.SetStoredIsConst((flagBits & (1u32 << 0)) != 0u32) }
                if ((written & (1u32 << 1)) != 0u32) { expr.SetStoredIsBaseFunc((flagBits & (1u32 << 1)) != 0u32) }
                if ((written & (1u32 << 2)) != 0u32) { expr.SetStoredIsInFlowExpr((flagBits & (1u32 << 2)) != 0u32) }
            }
        }
        if ((written & (1u32 << 3)) != 0u32) {
            if (let Some(sub) <- (node as SubscriptExpr)) {
                sub.SetStoredIsTupleAccess((flagBits & (1u32 << 3)) != 0u32)
            }
        }
        if ((written & ((1u32 << 4) | (1u32 << 5))) != 0u32) {
            if (let Some(nre) <- (node as NameReferenceExpr)) {
                if ((written & (1u32 << 4)) != 0u32) { nre.SetStoredIsAlone((flagBits & (1u32 << 4)) != 0u32) }
                if ((written & (1u32 << 5)) != 0u32) {
                    nre.SetStoredCompilerAddedTyArgs((flagBits & (1u32 << 5)) != 0u32)
                }
            }
        }
        if ((written & ((1u32 << 6) | (1u32 << 7))) != 0u32) {
            if (let Some(ma) <- (node as MemberAccess)) {
                if ((written & (1u32 << 6)) != 0u32) { ma.SetStoredIsExposedAccess((flagBits & (1u32 << 6)) != 0u32) }
                if ((written & (1u32 << 7)) != 0u32) { ma.SetStoredIsPattern((flagBits & (1u32 << 7)) != 0u32) }
            }
        }
        if ((written & ((1u32 << 8) | (1u32 << 9))) != 0u32) {
            if (let Some(re) <- (node as RefExpr)) {
                if ((written & (1u32 << 8)) != 0u32) { re.SetStoredIsThis((flagBits & (1u32 << 8)) != 0u32) }
                if ((written & (1u32 << 9)) != 0u32) { re.SetStoredIsSuper((flagBits & (1u32 << 9)) != 0u32) }
            }
        }
        if ((written & ((1u32 << 10) | (1u32 << 11))) != 0u32) {
            if (let Some(tp) <- (node as TypePattern)) {
                if ((written & (1u32 << 10)) != 0u32) {
                    tp.SetStoredNeedRuntimeTypeCheck((flagBits & (1u32 << 10)) != 0u32)
                }
                if ((written & (1u32 << 11)) != 0u32) {
                    tp.SetStoredMatchBeforeRuntime((flagBits & (1u32 << 11)) != 0u32)
                }
            }
        }
    }

    private func FlushNode(node: Node, i: Int64): Unit {
        let ty = if (i < nodeCount) { tys[i] } else { syntheticTys[i - nodeCount] }
        node.SetStoredTy(ty)
        node.SetStoredAttributeBits(AttrsAt(i))
        let modeTag = if (i < nodeCount) { resolvedModes[i] } else { syntheticModes[i - nodeCount] }
        if (modeTag != UInt8.Max) {
            node.SetStoredResolvedMode(ASTMode.FromWire(modeTag))
        }
        let flagBits = FlagsAt(i)
        if (flagBits != 0u32) {
            FlushFlags(node, flagBits)
        }
        let sparse = SparseFieldsAt(i)
        if (sparse != 0u16) {
            let bucket = Bucket(i)
            let key = UInt32(i)
            if ((sparse & desugarExprBit) != 0u16) {
                if ((let Some(map) <- bucket.desugarExpr) && (let Some(val) <- map.get(key))) {
                    if (let Some(expr) <- (node as Expr)) {
                        expr.SetStoredDesugarExpr(val)
                    } else if (let Some(vp) <- (node as VarPattern)) {
                        vp.SetStoredDesugarExpr(val)
                    } else if (let Some(tp) <- (node as TypePattern)) {
                        tp.SetStoredDesugarExpr(val)
                    }
                }
            }
            if ((sparse & targetBit) != 0u16) {
                if ((let Some(map) <- bucket.targets) && (let Some(val) <- map.get(key))) {
                    match (node) {
                        case r: RefExpr => r.ref.SetStoredTarget(val)
                        case r: RefType => r.ref.SetStoredTarget(val)
                        case m: MemberAccess => m.SetStoredTarget(val)
                        case q: QualifiedType => q.SetStoredTarget(val)
                        case _ => ()
                    }
                }
            }
            if ((sparse & constNumBit) != 0u16) {
                if ((let Some(map) <- bucket.constNumValues) && (let Some(lazyVal) <- map.get(key))) {
                    if (let Some(expr) <- (node as Expr)) {
                        expr.SetStoredConstNumValue(lazyVal.Get())
                    }
                }
            }
            if ((sparse & mapExprBit) != 0u16) {
                if ((let Some(map) <- bucket.mapExprs) && (let Some(val) <- map.get(key))) {
                    if (let Some(expr) <- (node as Expr)) {
                        expr.SetStoredMapExpr(val)
                    }
                }
            }
            if ((sparse & symbolBit) != 0u16) {
                if ((let Some(map) <- bucket.symbols) && (let Some(val) <- map.get(key))) {
                    node.SetStoredSymbol(val)
                }
            }
            if ((sparse & callInfoBit) != 0u16) {
                if ((let Some(map) <- bucket.callInfo) && (let Some(info) <- map.get(key))) {
                    if (let Some(call) <- (node as CallExpr)) {
                        call.SetStoredCallInfo(info)
                    }
                }
            }
            if ((sparse & nameRefInfoBit) != 0u16) {
                if ((let Some(map) <- bucket.nameRefInfo) && (let Some(info) <- map.get(key))) {
                    if (let Some(nre) <- (node as NameReferenceExpr)) {
                        nre.SetStoredNameRefInfo(info.GetStoredInstantiationTypes(),
                            info.callOrPattern, info.matchedParentTy, info.aliasTarget)
                    }
                }
            }
            if ((sparse & aliasTyBit) != 0u16) {
                if ((let Some(map) <- bucket.aliasTys) && (let Some(val) <- map.get(key))) {
                    if (let Some(tyNode) <- (node as Type)) {
                        tyNode.SetStoredAliasTy(val)
                    }
                }
            }
            if ((sparse & initializerBit) != 0u16) {
                if ((let Some(map) <- bucket.initializers) && (let Some(val) <- map.get(key))) {
                    if (let Some(vd) <- (node as VarDeclAbstract)) {
                        vd.SetStoredInitializer(val)
                    }
                }
            }
            node.semaStorage = None
            if ((sparse & symbolTargetBit) != 0u16) {
                if ((let Some(map) <- bucket.symbolTargets) && (let Some(val) <- map.get(key))) {
                    if (let Some(sym) <- node.symbol) {
                        sym.SetStoredTarget(val)
                    }
                }
            }
            return
        }
        node.semaStorage = None
    }

    private func FlushBucketBindings(bucket: SemaBucket): Unit {
        if (let Some(map) <- bucket.bindings) {
            for ((key, entry) in map) {
                let (sym, target) = entry
                if (let Some(owner) <- sym.node) {
                    if (UInt32(owner.astIdentity >> 32) == nodeIds.id &&
                        (key >> 32) == UInt64(owner.nodeId.raw)) {
                        sym.SetStoredTarget(target)
                    }
                }
            }
        }
    }

    // Materialize all table-backed Sema facts back into direct AST fields and
    // detach every node so downstream passes read direct fields and GC can
    // reclaim the side tables immediately after body checking.
    public func Detach(nodes: Array<Node>): Unit {
        RequireCoordinator()
        if (workersActive) {
            throw IllegalStateException("Cannot detach PackageSemaTable while body workers are active")
        }
        if (nodes.size != nodeCount) {
            throw IllegalArgumentException("Invalid node array for PackageSemaTable detach")
        }
        for (i in 0..nodeCount) {
            FlushNode(nodes[i], i)
        }
        for (offset in 0..syntheticNodes.size) {
            FlushNode(syntheticNodes[offset], nodeCount + offset)
        }
        FlushBucketBindings(serialBucket)
        FlushBucketBindings(syntheticBucket)
        for (bucket in buckets) {
            FlushBucketBindings(bucket)
            bucket.Clear()
        }
        serialBucket.Clear()
        syntheticBucket.Clear()
        syntheticNodes.clear()
        syntheticTys.clear()
        syntheticAttrs.clear()
        syntheticModes.clear()
        syntheticFlags.clear()
        syntheticSparseFields.clear()
    }
}
