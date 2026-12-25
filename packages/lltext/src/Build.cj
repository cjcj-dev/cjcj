package cjcj::lltext

import std.collection.*

public class LLMDEntries <: LLObj {
    public LLMDEntries(public let items: Array<(UInt32, LLMD)>) {}
}

public class LLComdat <: LLObj {
    public LLComdat(public let name: String) {}
}

public class LLDIBuilder <: LLObj {
    public var unit: Option<LLMD> = None

    public LLDIBuilder(public let mod: LLModule) {}
}

public func ElementType(ty: LLType, index: Int64): LLType {
    return if (ty.kind == TK_STRUCT) { ty.elems[index] } else { ty.elem.getOrThrow() }
}

public func IndexedType(src: LLType, idx: Array<LLValue>): LLType {
    var t = src
    for (i in 1..idx.size) {
        t = ElementType(t, Int64(idx[i].intBits))
    }
    return t
}

public func Rename(v: LLValue, name: String): Unit {
    let table: Option<LLSymtab> = match (v) {
        case g: LLGlobal => Some(g.mod.symtab)
        case a: LLArg => Some(a.fn.symtab)
        case b: LLBlock => b.fn?.symtab
        case i: LLInst => i.parent?.fn?.symtab
        case _ => None
    }
    if (let Some(t) <- table) {
        t.Remove(v)
        v.name = name
        t.Add(v)
    } else {
        v.name = name
    }
}

public func StripInBounds(start: LLValue): LLValue {
    var v = start
    while (v.ops.size > 0 && (v.kind == VK.Inst || v.kind == VK.CExpr)) {
        let strip = v.opcode == 41 || v.opcode == 60 || (v.opcode == OP_GEP && v.inbounds)
        if (!strip) {
            break
        }
        v = v.Op(0)
    }
    return v
}

extend LLBuilder {
    public func Emit(op: Int32, ty: LLType, ops: Array<LLValue>, name: String): LLInst {
        let i = LLInst(op, ty)
        for (v in ops) {
            i.AddOp(v)
        }
        return Insert(i, name)
    }

    public func Bin(op: Int32, a: LLValue, b: LLValue, name: String): LLValue {
        if (let Some(v) <- ctx.FoldBinary(op, a, b)) {
            return v
        }
        let i = Emit(op, a.ty, [a, b], name)
        i.fast = fast && (op == 9 || op == 11 || op == 13 || op == 16 || op == 19)
        return i
    }

    public func FNeg(v: LLValue, name: String): LLValue {
        let i = Emit(OP_FNEG, v.ty, [v], name)
        i.fast = fast
        return i
    }

    public func Cast(op: Int32, v: LLValue, ty: LLType, name: String): LLValue {
        if (refEq(v.ty, ty)) {
            return v
        }
        return ctx.FoldCast(op, v, ty) ?? Emit(op, ty, [v], name)
    }

    public func PointerCast(v: LLValue, ty: LLType, name: String): LLValue {
        let op: Int32 = if (v.ty.kind == TK_PTR && ty.kind == TK_INT) {
            39
        } else if (v.ty.kind == TK_INT) {
            40
        } else if (v.ty.bits != ty.bits) {
            60
        } else {
            41
        }
        return Cast(op, v, ty, name)
    }

    public func Cmp(op: Int32, pred: Int32, a: LLValue, b: LLValue, name: String): LLValue {
        if (op == OP_ICMP && let Some(v) <- ctx.FoldICmp(pred, a, b)) {
            return v
        }
        let bit = ctx.Int(1)
        let ty = if (a.ty.kind == TK_VECTOR) { ctx.VectorOf(bit, a.ty.count) } else { bit }
        let i = Emit(op, ty, [a, b], name)
        i.pred = pred
        i.fast = fast && op == OP_FCMP
        return i
    }

    public func GEP(src: LLType, base: LLValue, idx: Array<LLValue>, inbounds: Bool, nuw: Bool, name: String): LLValue {
        var constant = base.isConstant
        for (v in idx) {
            constant = constant && v.isConstant
        }
        if (constant) {
            return ctx.ConstGEP(src, base, idx, inbounds)
        }
        let i = Emit(OP_GEP, base.ty, [base], name)
        for (v in idx) {
            i.AddOp(v)
        }
        i.srcTy = Some(src)
        i.inbounds = inbounds
        i.nuw = nuw
        return i
    }

    public func StructGEP(src: LLType, base: LLValue, index: UInt32, name: String): LLValue {
        let i32 = ctx.Int(32)
        return GEP(src, base, [ctx.ConstInt(i32, 0, false), ctx.ConstInt(i32, UInt64(index), false)], true, true, name)
    }

    public func Call(fnTy: LLType, callee: LLValue, args: Array<LLValue>, name: String): LLInst {
        let i = LLInst(OP_CALL, fnTy.elem.getOrThrow())
        for (a in args) {
            i.AddOp(a)
        }
        i.AddOp(callee)
        i.fnTy = Some(fnTy)
        i.fast = fast && (i.ty.kind == TK_HALF || i.ty.kind == TK_FLOAT || i.ty.kind == TK_DOUBLE)
        return Insert(i, name)
    }

    public func Invoke(fnTy: LLType, callee: LLValue, args: Array<LLValue>, normal: LLBlock, unwind: LLBlock,
        name: String): LLInst {
        let i = LLInst(OP_INVOKE, fnTy.elem.getOrThrow())
        for (a in args) {
            i.AddOp(a)
        }
        i.AddOp(normal)
        i.AddOp(unwind)
        i.AddOp(callee)
        i.fnTy = Some(fnTy)
        return Insert(i, name)
    }

    public func CallIntrinsic(mod: LLModule, intrinsic: String, overloads: Array<LLType>, args: Array<LLValue>): LLInst {
        let f = LLIntrinsics.Declare(mod, LLIntrinsics.Lookup(intrinsic), overloads)
        return Call(f.valueTy, f, args, "")
    }

    public func MemTransfer(intrinsic: String, dst: LLValue, dstAlign: UInt32, src: LLValue, srcAlign: UInt32,
        size: LLValue): LLInst {
        let mod = block.getOrThrow().fn.getOrThrow().mod
        let volatile = ctx.ConstInt(ctx.Int(1), 0, false)
        let i = CallIntrinsic(mod, intrinsic, [dst.ty, src.ty, size.ty], [dst, src, size, volatile])
        let align = LLNames.Id("align")
        if (dstAlign > 0) {
            i.attrs.Add(1, ctx.EnumAttr(align, UInt64(dstAlign), None))
        }
        if (srcAlign > 0) {
            i.attrs.Add(2, ctx.EnumAttr(align, UInt64(srcAlign), None))
        }
        return i
    }

    public func MemSet(dst: LLValue, value: LLValue, size: LLValue, align: UInt32): LLInst {
        let mod = block.getOrThrow().fn.getOrThrow().mod
        let volatile = ctx.ConstInt(ctx.Int(1), 0, false)
        let i = CallIntrinsic(mod, "llvm.memset", [dst.ty, size.ty], [dst, value, size, volatile])
        if (align > 0) {
            i.attrs.Add(1, ctx.EnumAttr(LLNames.Id("align"), UInt64(align), None))
        }
        return i
    }

    public func ExtractValue(agg: LLValue, index: UInt32, name: String): LLValue {
        let ty = ElementType(agg.ty, Int64(index))
        match (agg.kind) {
            case CAgg => return agg.Op(Int64(index))
            case CNull => return ctx.Null(ty)
            case CUndef => return ctx.Undef(ty)
            case CPoison => return ctx.Poison(ty)
            case _ => ()
        }
        let i = Emit(OP_EXTRACTVALUE, ty, [agg], name)
        i.index = index
        return i
    }

    public func InsertValue(agg: LLValue, v: LLValue, index: UInt32, name: String): LLValue {
        if (agg.isConstant && v.isConstant && agg.ty.IsAggregate() && agg.kind != VK.CStr) {
            let count = if (agg.ty.kind == TK_STRUCT) { agg.ty.elems.size } else { Int64(agg.ty.count) }
            let elems = Array<LLValue>(count, {n =>
                if (n == Int64(index)) { v } else { ExtractValue(agg, UInt32(n), "") }
            })
            return ctx.ConstAggregate(agg.ty, elems)
        }
        let i = Emit(OP_INSERTVALUE, agg.ty, [agg, v], name)
        i.index = index
        return i
    }

    public func Select(c: LLValue, a: LLValue, b: LLValue, name: String): LLValue {
        if (c.kind == VK.CInt && a.isConstant && b.isConstant) {
            return if (c.intBits != 0) { a } else { b }
        }
        return Emit(OP_SELECT, a.ty, [c, a, b], name)
    }

    /*
     * Static-aggregate GC barriers and the reference-free struct copy. The
     * overload is the size type, and pointer arguments are cast to the
     * intrinsic's own parameter types.
     */
    public func StaticAggregate(mod: LLModule, intrinsic: String, dst: LLValue, src: LLValue, size: LLValue,
        sizeTy: LLType, viaInteger: Bool): Option<LLInst> {
        let amount = if (size.ty.bits > sizeTy.bits) {
            Cast(30, size, sizeTy, "")
        } else {
            Cast(31, size, sizeTy, "")
        }
        let f = LLIntrinsics.Declare(mod, LLIntrinsics.Lookup(intrinsic), [sizeTy])
        let convert = {v: LLValue, ty: LLType =>
            if (viaInteger && v.ty.bits != ty.bits) {
                Cast(40, Cast(39, v, ctx.Int(64), ""), ty, "")
            } else {
                PointerCast(v, ty, "")
            }
        }
        let i = Call(f.valueTy, f, [convert(dst, f.valueTy.elems[0]), convert(src, f.valueTy.elems[1]), amount], "")
        return Some(i)
    }
}

public func SplitBlock(block: LLBlock, before: LLInst, name: String): LLBlock {
    let f = block.fn.getOrThrow()
    let tail = LLBlock(f.mod.ctx)
    tail.name = name
    tail.Attach(f, block.next)
    var cur: Option<LLValue> = Some(before)
    while (let Some(v) <- cur) {
        cur = v.next
        block.insts.Remove(v)
        tail.insts.InsertBefore(v, None)
        let moved = (v as LLInst).getOrThrow()
        moved.parent = Some(tail)
    }
    for (s in tail.Successors()) {
        RetargetPhis(s, block, Some(tail))
    }
    let br = LLInst(OP_BR, f.mod.ctx.Void())
    br.AddOp(tail)
    br.dbg = before.dbg
    br.InsertAt(block, None)
    return tail
}

// Renames the incoming edge from `from`, or drops it when `to` is None.
func RetargetPhis(block: LLBlock, from: LLBlock, to: Option<LLBlock>): Unit {
    for (v in block.insts.ToArray()) {
        let phi = (v as LLInst).getOrThrow()
        if (phi.opcode != OP_PHI) {
            return
        }
        var n = 0
        while (n < phi.phiBlocks.size) {
            if (refEq(phi.phiBlocks[n], from)) {
                if (let Some(t) <- to) {
                    phi.phiBlocks[n] = t
                } else {
                    phi.ops[n].Set(None)
                    phi.ops.remove(at: n)
                    phi.phiBlocks.remove(at: n)
                    continue
                }
            }
            n++
        }
    }
}

public func DeleteBlock(block: LLBlock): Unit {
    for (v in block.insts.ToArray()) {
        let i = (v as LLInst).getOrThrow()
        if (i.firstUse.isSome()) {
            i.ty.ctx.ReplaceAll(i, i.ty.ctx.Poison(i.ty))
        }
        i.Erase()
    }
    block.Detach()
}

class BlockOrder {
    let post: ArrayList<LLBlock> = ArrayList<LLBlock>()
    let index: HashMap<UIntNative, Int64> = HashMap<UIntNative, Int64>()

    // Iterative depth-first postorder from the entry block.
    init(f: LLGlobal) {
        let stack = ArrayList<(LLBlock, Array<LLBlock>, Int64)>()
        let seen = HashSet<UIntNative>()
        if (let Some(e) <- f.blocks.first) {
            let entry = (e as LLBlock).getOrThrow()
            seen.add(LLHandles.Of(entry))
            stack.add((entry, entry.Successors(), 0))
        }
        while (stack.size > 0) {
            let (b, succ, n) = stack[stack.size - 1]
            if (n < succ.size) {
                stack[stack.size - 1] = (b, succ, n + 1)
                if (seen.add(LLHandles.Of(succ[n]))) {
                    stack.add((succ[n], succ[n].Successors(), 0))
                }
            } else {
                stack.remove(at: stack.size - 1)
                index[LLHandles.Of(b)] = post.size
                post.add(b)
            }
        }
    }
}

public func RemoveUnreachable(f: LLGlobal): Unit {
    let order = BlockOrder(f)
    let dead = ArrayList<LLBlock>()
    for (b in f.blocks.ToArray()) {
        if (!order.index.contains(LLHandles.Of(b))) {
            dead.add((b as LLBlock).getOrThrow())
        }
    }
    for (b in dead) {
        for (s in b.Successors()) {
            RetargetPhis(s, b, None)
        }
        if (let Some(t) <- b.terminator) {
            t.Erase()
        }
    }
    for (b in dead) {
        DeleteBlock(b)
    }
}

// Cooper-Harvey-Kennedy immediate dominators over postorder numbers.
class Dominators {
    let order: BlockOrder
    let idom: Array<Int64>

    init(f: LLGlobal) {
        order = BlockOrder(f)
        let count = order.post.size
        idom = Array<Int64>(count, repeat: -1)
        if (count == 0) {
            return
        }
        idom[count - 1] = count - 1
        var changed = true
        while (changed) {
            changed = false
            for (n in (count - 2)..=0 : -1) {
                var best = -1
                for (p in order.post[n].Predecessors()) {
                    if (let Some(pi) <- order.index.get(LLHandles.Of(p)) && idom[pi] >= 0) {
                        best = if (best < 0) { pi } else { Meet(pi, best) }
                    }
                }
                if (best >= 0 && idom[n] != best) {
                    idom[n] = best
                    changed = true
                }
            }
        }
    }

    func Meet(a: Int64, b: Int64): Int64 {
        var (x, y) = (a, b)
        while (x != y) {
            while (x < y) {
                x = idom[x]
            }
            while (y < x) {
                y = idom[y]
            }
        }
        return x
    }
}

public func NearestCommonDominator(blocks: Array<LLBlock>): Option<LLBlock> {
    if (blocks.size == 0) {
        return None
    }
    let doms = Dominators(blocks[0].fn.getOrThrow())
    var cur = doms.order.index.get(LLHandles.Of(blocks[0])) ?? return None
    for (b in blocks) {
        cur = doms.Meet(cur, doms.order.index.get(LLHandles.Of(b)) ?? return None)
    }
    return doms.order.post[cur]
}

public class LLLoop <: LLObj {
    public var parent: Option<LLLoop> = None
    let members: HashSet<UIntNative> = HashSet<UIntNative>()

    LLLoop(public let header: LLBlock) {}

    public func Contains(b: LLBlock): Bool {
        return members.contains(LLHandles.Of(b))
    }

    public func Preheader(): Option<LLBlock> {
        var found: Option<LLBlock> = None
        for (p in header.Predecessors()) {
            if (Contains(p)) {
                continue
            }
            if (let Some(other) <- found && !refEq(other, p)) {
                return None
            }
            found = Some(p)
        }
        let p = found ?? return None
        return if (p.Successors().size == 1) { Some(p) } else { None }
    }
}

public class LLLoopInfo <: LLObj {
    private let loops: ArrayList<LLLoop> = ArrayList<LLLoop>()

    public init(f: LLGlobal) {
        let doms = Dominators(f)
        // Postorder visits inner headers before the headers that dominate them.
        for (n in 0..doms.order.post.size) {
            let header = doms.order.post[n]
            let work = ArrayList<LLBlock>()
            for (p in header.Predecessors()) {
                if (let Some(pi) <- doms.order.index.get(LLHandles.Of(p)) && doms.Meet(pi, n) == n) {
                    work.add(p)
                }
            }
            if (work.size == 0) {
                continue
            }
            let loop = LLLoop(header)
            loop.members.add(LLHandles.Of(header))
            while (work.size > 0) {
                let b = work.remove(at: work.size - 1)
                if (doms.order.index.contains(LLHandles.Of(b)) && loop.members.add(LLHandles.Of(b))) {
                    work.add(all: b.Predecessors())
                }
            }
            for (inner in loops) {
                if (inner.parent.isNone() && loop.Contains(inner.header)) {
                    inner.parent = Some(loop)
                }
            }
            loops.add(loop)
        }
    }

    public func LoopFor(b: LLBlock): Option<LLLoop> {
        for (l in loops) {
            if (l.Contains(b)) {
                return Some(l)
            }
        }
        return None
    }
}

/*
 * Tags the package initializer and the local functions only reachable from it
 * with "cjinit", so the backend can place them in the init section.
 */
public func MarkPackageInit(root: LLGlobal): Unit {
    let picked = HashMap<UIntNative, LLGlobal>()
    let work = ArrayList<LLGlobal>()
    picked[LLHandles.Of(root)] = root
    work.add(root)
    while (work.size > 0) {
        let f = work.remove(at: work.size - 1)
        for (b in f.blocks.ToArray()) {
            for (v in (b as LLBlock).getOrThrow().insts.ToArray()) {
                let i = (v as LLInst).getOrThrow()
                if (i.isCall && let Some(callee) <- (i.callee as LLGlobal) && !callee.isDecl &&
                    (callee.linkage == 8 || callee.linkage == 9) && Callers(callee).isSome() &&
                    !picked.contains(LLHandles.Of(callee))) {
                    picked[LLHandles.Of(callee)] = callee
                    work.add(callee)
                }
            }
        }
    }
    var changed = true
    while (changed) {
        changed = false
        for (f in picked.values() |> collectArray) {
            if (refEq(f, root)) {
                continue
            }
            for (caller in Callers(f) ?? Array<LLGlobal>()) {
                if (!picked.contains(LLHandles.Of(caller))) {
                    picked.remove(LLHandles.Of(f))
                    changed = true
                    break
                }
            }
        }
    }
    for (f in picked.values() |> collectArray) {
        if (f.section.isEmpty()) {
            f.attrs.Add(0xFFFFFFFF, f.mod.ctx.StringAttr("cjinit", ""))
        }
    }
}

// The calling functions, or None when the function's address escapes.
func Callers(f: LLGlobal): Option<Array<LLGlobal>> {
    let out = ArrayList<LLGlobal>()
    var cur = f.firstUse
    while (let Some(use) <- cur) {
        let i = (use.user as LLInst) ?? return None
        if (!i.isCall || !refEq(i.ops[i.ops.size - 1], use)) {
            return None
        }
        out.add(i.parent.getOrThrow().fn.getOrThrow())
        cur = use.next
    }
    return Some(out.toArray())
}
