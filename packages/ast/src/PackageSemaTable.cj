package cjcj::ast

import std.collection.*
import std.sync.AtomicBool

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

public struct NameRefResolution {
    private let storedInstantiationTypes: Option<Array<Ty>>
    public prop instantiationTypes: Option<ArrayList<Ty>> {
        get() { storedInstantiationTypes.map { types => ArrayList<Ty>(types) } }
    }
    public let callOrPattern: Option<Node>
    public let matchedParentTy: Option<Ty>
    public let aliasTarget: Option<TypeAliasDecl>

    public init(instantiationTypes!: Option<ArrayList<Ty>> = None, callOrPattern!: Option<Node> = None,
        matchedParentTy!: Option<Ty> = None, aliasTarget!: Option<TypeAliasDecl> = None) {
        storedInstantiationTypes = instantiationTypes.map { types => types.toArray() }
        this.callOrPattern = callOrPattern
        this.matchedParentTy = matchedParentTy
        this.aliasTarget = aliasTarget
    }
}

private class SemaBucket {
    let desugarExpr = HashMap<UInt32, Expr>(0)
    let targets = HashMap<UInt32, Decl>(0)
    let callInfo = HashMap<UInt32, CallResolution>(0)
    let nameRefInfo = HashMap<UInt32, NameRefResolution>(0)
    let constNumValues = HashMap<UInt32, ConstNumValue>(0)
    let mapExprs = HashMap<UInt32, Expr>(0)
    let symbolTargets = HashMap<UInt32, Decl>(0)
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
    private let ctx: ASTContext
    private let pkg: Package
    private let ownerSlotByNodeId: Array<Int32>
    private let slotSizes: Array<Int64>
    private let tys: Array<Option<Ty>>
    private let attrs: Array<ASTAttributeBits>
    private let resolvedModes: Array<UInt8>
    private let flags: Array<UInt16>
    private let buckets: Array<SemaBucket>
    private let serialBucket = SemaBucket()
    private let syntheticBucket = SemaBucket()
    private let syntheticTys = ArrayList<Option<Ty>>(0)
    private let syntheticAttrs = ArrayList<ASTAttributeBits>(0)
    private let syntheticModes = ArrayList<UInt8>(0)
    private let syntheticFlags = ArrayList<UInt16>(0)
    private let coordinator = Thread.currentThread.id
    private let activeSlot = ThreadLocal<Int32>()
    private let claimed: Array<AtomicBool>

    // parsedNodes is the complete AssignPackageNodeIds layout in local ID order.
    public init(ctx: ASTContext, parsedNodes: Array<Node>, ownerSlotByNodeId: Array<Int32>, slotCount: Int32) {
        pkg = ctx.nodeIdPackage ?? throw IllegalStateException("Package Sema table requires the root package context")
        this.ctx = ctx
        nodeCount = parsedNodes.size
        if (nodeCount != ownerSlotByNodeId.size || slotCount < 0) {
            throw IllegalArgumentException("Invalid package Sema layout")
        }
        this.ownerSlotByNodeId = ownerSlotByNodeId.clone()
        slotSizes = Array<Int64>(Int64(slotCount), repeat: 0)
        for (i in 0..nodeCount) {
            let slot = ownerSlotByNodeId[i]
            if (Int64(ctx.GetNodeId(parsedNodes[i]).raw) != i || slot < SERIAL_SLOT || slot >= slotCount) {
                throw IllegalArgumentException("Invalid package Sema layout at local ID ${i}")
            }
            if (slot != SERIAL_SLOT) {
                if (slotSizes[Int64(slot)] > 0 && ownerSlotByNodeId[i - 1] != slot) {
                    throw IllegalArgumentException("Non-contiguous Sema body slot ${slot}")
                }
                slotSizes[Int64(slot)]++
            }
        }
        tys = Array<Option<Ty>>(nodeCount, repeat: None)
        attrs = Array<ASTAttributeBits>(nodeCount, { i => parsedNodes[i].GetAttrs().GetBits() })
        resolvedModes = Array<UInt8>(nodeCount, repeat: 0)
        flags = Array<UInt16>(nodeCount, repeat: 0)
        buckets = Array<SemaBucket>(Int64(slotCount), { _ => SemaBucket() })
        claimed = Array<AtomicBool>(Int64(slotCount), { _ => AtomicBool(false) })
    }

    // The one atomic claim per body prevents two workers from sharing a bucket.
    // Writes inside the guard check the slot without locking. The coordinator can
    // write serial and synthetic nodes directly, and claim a deferred body for retry.
    public func BeginSlotWrite(slot: Int32): WriteGuard {
        if (slot < SERIAL_SLOT || Int64(slot) >= buckets.size || activeSlot.get().isSome()) {
            throw IllegalStateException("Invalid or nested Sema write slot")
        }
        if (slot == SERIAL_SLOT) {
            RequireCoordinator()
        } else if (!claimed[Int64(slot)].compareAndSwap(false, true)) {
            throw IllegalStateException("Sema slot already has a writer")
        }
        activeSlot.set(slot)
        return WriteGuard({ =>
            activeSlot.set(None)
            if (slot != SERIAL_SLOT) { claimed[Int64(slot)].store(false) }
        })
    }

    private func RequireCoordinator(): Unit {
        if (Thread.currentThread.id != coordinator) { throw IllegalStateException("Coordinator write required") }
    }

    private func RequireSlot(slot: Int32): Unit {
        if (let Some(active) <- activeSlot.get()) {
            if (active == slot) { return }
        } else if (slot == SERIAL_SLOT) {
            RequireCoordinator()
            return
        }
        throw IllegalStateException("Write outside assigned Sema slot ${slot}")
    }

    private func Index(node: Node): Int64 {
        let id = ctx.GetNodeId(node)
        let i = Int64(id.raw)
        if (id.raw == NodeId.INVALID.raw || (i >= nodeCount && i - nodeCount >= syntheticTys.size)) {
            throw IllegalStateException("Unassigned, foreign or out-of-range Sema node")
        }
        return i
    }

    private func WriteIndex(node: Node): Int64 {
        let i = Index(node)
        RequireSlot(if (i < nodeCount) { ownerSlotByNodeId[i] } else { SERIAL_SLOT })
        return i
    }

    private func Bucket(i: Int64): SemaBucket {
        if (i >= nodeCount) { return syntheticBucket }
        let slot = ownerSlotByNodeId[i]
        if (slot == SERIAL_SLOT) { return serialBucket }
        return buckets[Int64(slot)]
    }

    public func AllocSyntheticId(node: Node): NodeId {
        RequireSlot(SERIAL_SLOT)
        if (node.astIdentity != 0) { throw IllegalStateException("Synthetic node already has an identity") }
        if (ctx.IsForeignSyntax(pkg, node)) { throw IllegalStateException("Synthetic node belongs to another package") }
        if (ctx.GetAssignedNodeCount() != nodeCount + syntheticTys.size) {
            throw IllegalStateException("Package NodeId layout changed after Sema table construction")
        }
        let initialAttrs = node.GetAttrs().GetBits()
        ctx.AssignNodeId(node)
        syntheticTys.add(None)
        syntheticAttrs.add(initialAttrs)
        syntheticModes.add(0)
        syntheticFlags.add(0)
        return ctx.GetNodeId(node)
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
    public func GetAttrs(node: Node): AttributePack { AttributePack(AttrsAt(Index(node))) }

    public func SetAttr(node: Node, attr: Attribute, enabled: Bool): Unit {
        let i = WriteIndex(node)
        var bits = AttrsAt(i)
        bits.SetAttr(attr, enabled)
        if (i < nodeCount) { attrs[i] = bits } else { syntheticAttrs[i - nodeCount] = bits }
    }

    public func GetResolvedMode(node: Node): ASTMode {
        let i = Index(node)
        let tag = if (i < nodeCount) { resolvedModes[i] } else { syntheticModes[i - nodeCount] }
        return ASTMode.FromWire(tag)
    }

    public func SetResolvedMode(node: Node, mode: ASTMode): Unit {
        let i = WriteIndex(node)
        let tag = mode.WireValue()
        if (i < nodeCount) { resolvedModes[i] = tag } else { syntheticModes[i - nodeCount] = tag }
    }

    private func FlagsAt(i: Int64): UInt16 {
        return if (i < nodeCount) { flags[i] } else { syntheticFlags[i - nodeCount] }
    }

    public func GetFlag(node: Node, flag: SemaFlag): Bool { (FlagsAt(Index(node)) & flag.mask) != 0 }

    public func SetFlag(node: Node, flag: SemaFlag, enabled: Bool): Unit {
        let i = WriteIndex(node)
        let old = FlagsAt(i)
        let bits = if (enabled) { old | flag.mask } else { old & (UInt16.Max ^ flag.mask) }
        if (i < nodeCount) { flags[i] = bits } else { syntheticFlags[i - nodeCount] = bits }
    }

    public func GetDesugarExpr(node: Node): Option<Expr> {
        let i = Index(node)
        return Bucket(i).desugarExpr.get(UInt32(i))
    }

    public func SetDesugarExpr(node: Node, value: Option<Expr>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).desugarExpr, UInt32(i), value)
    }

    public func GetTarget(node: Node): Option<Decl> {
        let i = Index(node)
        return Bucket(i).targets.get(UInt32(i))
    }

    public func SetTarget(node: Node, value: Option<Decl>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).targets, UInt32(i), value)
    }

    public func GetCallInfo(node: Node): Option<CallResolution> {
        let i = Index(node)
        return Bucket(i).callInfo.get(UInt32(i))
    }

    public func SetCallInfo(node: Node, value: Option<CallResolution>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).callInfo, UInt32(i), value)
    }

    public func GetNameRefInfo(node: Node): Option<NameRefResolution> {
        let i = Index(node)
        return Bucket(i).nameRefInfo.get(UInt32(i))
    }

    public func SetNameRefInfo(node: Node, value: Option<NameRefResolution>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).nameRefInfo, UInt32(i), value)
    }

    public func GetConstNumValue(node: Node): Option<ConstNumValue> {
        let i = Index(node)
        return Bucket(i).constNumValues.get(UInt32(i))
    }

    public func SetConstNumValue(node: Node, value: Option<ConstNumValue>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).constNumValues, UInt32(i), value)
    }

    public func GetMapExpr(node: Node): Option<Expr> {
        let i = Index(node)
        return Bucket(i).mapExprs.get(UInt32(i))
    }

    public func SetMapExpr(node: Node, value: Option<Expr>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).mapExprs, UInt32(i), value)
    }

    public func GetSymbolTarget(node: Node): Option<Decl> {
        let i = Index(node)
        return Bucket(i).symbolTargets.get(UInt32(i))
    }

    public func SetSymbolTarget(node: Node, value: Option<Decl>): Unit {
        let i = WriteIndex(node)
        SetEntry(Bucket(i).symbolTargets, UInt32(i), value)
    }

    private func SetEntry<T>(map: HashMap<UInt32, T>, key: UInt32, value: Option<T>): Unit {
        if (let Some(entry) <- value) { map[key] = entry } else { map.remove(key) }
    }

    // origAttrs is a body-local slice of immutable syntax nodes in ID order.
    // Validate the whole request before changing a row or dropping the slot's maps.
    public func ClearRange(slot: Int32, baseId: Int64, count: Int64, origAttrs: Array<Node>): Unit {
        if (slot < 0 || Int64(slot) >= buckets.size || count != slotSizes[Int64(slot)] ||
            baseId < 0 || count > nodeCount || baseId > nodeCount - count || origAttrs.size != count) {
            throw IllegalStateException("Invalid Sema rollback range")
        }
        if (activeSlot.get().isNone()) {
            RequireCoordinator()
            try (guard = BeginSlotWrite(slot)) { ClearOwnedRange(slot, baseId, origAttrs) }
        } else {
            RequireSlot(slot)
            ClearOwnedRange(slot, baseId, origAttrs)
        }
    }

    private func ClearOwnedRange(slot: Int32, baseId: Int64, origAttrs: Array<Node>): Unit {
        for (offset in 0..origAttrs.size) {
            let i = baseId + offset
            if (ownerSlotByNodeId[i] != slot || Int64(ctx.GetNodeId(origAttrs[offset]).raw) != i) {
                throw IllegalStateException("Rollback crosses Sema body boundary")
            }
        }
        for (offset in 0..origAttrs.size) {
            let i = baseId + offset
            tys[i] = None
            attrs[i] = origAttrs[offset].GetAttrs().GetBits()
            resolvedModes[i] = 0
            flags[i] = 0
        }
        buckets[Int64(slot)] = SemaBucket()
    }
}
