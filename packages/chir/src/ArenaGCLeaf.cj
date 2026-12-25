package cjcj::chir

import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import std.collection.*

// A gc-leaf-function gets no safepoint poll and no stack check, and its callers
// emit no statepoint. The annotations alone do not justify that: arithmetic can
// throw, and a throw allocates. The body must also be proven, and any operation
// that is not listed here is treated as a possible safepoint.
class ArenaGCLeafProver {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeReader
    private let results = HashMap<FuncId, Bool>()

    init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
    }

    func Run(): HashSet<FuncId> {
        let leaves = HashSet<FuncId>()
        for (id in 0..pkg.FunctionCount() where IsLeaf(id)) { leaves.add(id) }
        return leaves
    }

    private func IsLeaf(id: FuncId): Bool {
        if (let Some(known) <- results.get(id)) { return known }
        // A recursive call reads this entry, so recursion is never a leaf.
        results[id] = false
        let row = types.ReadFunction(id)
        let has = { attr: Attribute => ArenaOptAttr(row.attrBits, row.attrHigh, attr) }
        if (!has(Attribute.RUNTIME_FN) || !has(Attribute.NO_HEAP_ALLOC) || !has(Attribute.NO_STACK_GROW) ||
            has(Attribute.FOREIGN) || has(Attribute.IMPORTED) || has(Attribute.GENERIC) ||
            row.genericParams.len != 0 || row.genericDecl != ARENA_INVALID_ID ||
            HasGenericOwner(row.owner) || HasUnsizedGenericType(row.signature)) { return false }
        let body = pkg.GetBody(id) ?? return false
        if (body.RootGroup() == ARENA_INVALID_ID) { return false }
        let blocks = ArenaGroupBlocks(body, body.RootGroup())
        let proven = blocks.all({ block => IsLeafBlock(body, block) }) && IsAcyclic(body, blocks)
        results[id] = proven
        return proven
    }

    private func IsLeafBlock(body: ChirBodyReader, block: BlockId): Bool {
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (!IsLeafExpr(body, expr)) { return false }
            expr = body.ReadLink(expr).next
        }
        return true
    }

    private func IsLeafExpr(body: ChirBodyReader, expr: ExprId): Bool {
        let row = body.ReadExpr(expr)
        if (body.OwnedGroups(expr).len != 0) { return false }
        if (row.result != ARENA_INVALID_ID && !IsRawType(body.ReadValue(row.result).typeId)) { return false }
        let kind = ArenaExprKind(row.kind)
        // A successor operand is a block. The callee is checked on its own.
        let firstValue = if (kind == ExprKind.APPLY) { 1u32 } else { 0u32 }
        for (i in firstValue..body.FirstSuccessor(expr)) {
            if (!IsRawType(body.ReadValue(body.Operand(expr, i)).typeId)) { return false }
        }
        return match (kind) {
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT |
                ExprKind.CONSTANT | ExprKind.DEBUGEXPR | ExprKind.LOAD | ExprKind.STORE |
                ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR => true
            // Only a class goes to the heap. IsRawType accepts the result only for a scalar slot.
            case ExprKind.ALLOCATE => true
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL =>
                body.WordAt(body.Payload(expr), 0) == UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))
            case ExprKind.INTRINSIC =>
                match (ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(expr), 1)))) {
                    case IntrinsicKind.CPOINTER_READ | IntrinsicKind.CPOINTER_WRITE | IntrinsicKind.CPOINTER_ADD |
                        IntrinsicKind.CPOINTER_GET_POINTER_ADDRESS | IntrinsicKind.CPOINTER_INIT0 |
                        IntrinsicKind.CPOINTER_INIT1 => true
                    case _ => false
                }
            case ExprKind.APPLY => IsLeafCallee(body, body.Operand(expr, 0))
            case _ => false
        }
    }

    private func IsLeafCallee(body: ChirBodyReader, callee: ValId): Bool {
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return false }
        let id = body.ReadValue(callee).meta
        let row = types.ReadFunction(id)
        // Code generation marks a foreign @FastNative declaration as a leaf by contract.
        if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.FOREIGN)) {
            return ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.FAST_NATIVE)
        }
        return IsLeaf(id)
    }

    private func HasGenericOwner(owner: DefId): Bool {
        if (owner == ARENA_INVALID_ID) { return false }
        let def = types.ReadDefinition(owner)
        return ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.GENERIC) ||
            def.genericParams.len != 0 ||
            HasUnsizedGenericType(def.typeId) ||
            HasUnsizedGenericType(def.extendedType)
    }

    private func HasUnsizedGenericType(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(id)
        let kind = row.typeKind
        if (kind == TypeKind.TYPE_GENERIC || kind == TypeKind.TYPE_THIS || kind == TypeKind.TYPE_INVALID) {
            return true
        }
        for (i in 0..row.argLen) {
            if (HasUnsizedGenericType(types.TypeArgument(id, i))) { return true }
        }
        return false
    }

    // Raw values need no GC barrier and hold no reference that a collector must find.
    private func IsRawType(id: ChirTypeId): Bool {
        if (IsScalar(id)) { return true }
        return ArenaOptKind(types, id, TypeKind.TYPE_REFTYPE) && IsScalar(types.TypeArgument(id, 0))
    }

    private func IsScalar(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(id)
        return match (row.typeKind) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 |
                TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 |
                TypeKind.TYPE_FLOAT64 | TypeKind.TYPE_RUNE | TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_UNIT => true
            case TypeKind.TYPE_CPOINTER =>
                row.argLen == 1 && !HasUnsizedGenericType(types.TypeArgument(id, 0))
            case _ => false
        }
    }

    // A loop without a poll can delay a collection without limit.
    private func IsAcyclic(body: ChirBodyReader, blocks: Array<BlockId>): Bool {
        let active = HashSet<BlockId>()
        let done = HashSet<BlockId>()
        return blocks.all({ block => VisitBlock(body, block, active, done) })
    }

    private func VisitBlock(body: ChirBodyReader, block: BlockId, active: HashSet<BlockId>,
        done: HashSet<BlockId>): Bool {
        if (done.contains(block)) { return true }
        if (!active.add(block)) { return false }
        let last = body.ReadBlock(block).lastExpr
        if (last != ARENA_INVALID_ID) {
            for (i in body.FirstSuccessor(last)..body.OperandCount(last)) {
                if (!VisitBlock(body, body.ReadValue(body.Operand(last, i)).meta, active, done)) { return false }
            }
        }
        active.remove(block)
        done.add(block)
        return true
    }
}
