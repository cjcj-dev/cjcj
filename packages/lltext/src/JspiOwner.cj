package cjcj::lltext

import std.collection.*

private const FN_ATTR_IDX: UInt32 = 0xFFFFFFFF

/*
 * Pure-Cangjie port of LLVMSelfhostThreadJspiOwner (runtime_shim/cjselfhost_llvmshim.cpp).
 * Clones every definition that may reach a suspending import (directly, via
 * indirect calls / closures / vtables, or across packages) with one trailing
 * private owner parameter, emits the immutable orig->owned lookup map, and
 * tags the module with `cj.wasm.stack_switching = 1` for fiber stack-bound checks.
 */
public func ThreadJspiOwner(
    mod: LLModule,
    roots: Array<LLGlobal>,
    imports: Array<LLGlobal>,
    fibers: Array<LLGlobal>,
    legacies: Array<LLGlobal>
): Array<LLGlobal> {
    setModuleFlagOverride(mod, "cj.wasm.stack_switching", 1u64)
    let threader = JspiOwnerThreader(mod, imports, fibers, legacies)
    let outRoots = Array<LLGlobal>(roots.size, { i => threader.runRoot(roots[i]) })
    threader.materializeExportedAndAddressTaken()
    threader.finalizeMap()
    return outRoots
}

private func setModuleFlagOverride(mod: LLModule, key: String, value: UInt64): Unit {
    let ctx = mod.ctx
    let flags = mod.NamedMD("llvm.module.flags", true).getOrThrow()
    // LLVM Module::ModFlagBehavior::Override == 4.
    let entry = ctx.MDNode([
        Some(ctx.ValueMD(ctx.ConstInt(ctx.Int(32), 4u64, false))),
        Some(ctx.MDString(key)),
        Some(ctx.ValueMD(ctx.ConstInt(ctx.Int(32), value, false)))
    ])
    for (i in 0..flags.ops.size) {
        let cur = flags.ops[i]
        if (cur.kind == 1 && cur.ops.size >= 2) {
            if (let Some(k) <- cur.ops[1] && k.kind == 0 && k.str == key) {
                flags.ops[i] = entry
                return
            }
        }
    }
    flags.ops.add(entry)
}

private func copyAttrs(src: LLAttrs, dst: LLAttrs, skipFnStringAttr!: String = ""): Unit {
    for ((idx, list) in src.sets) {
        for (a in list) {
            if (idx == FN_ATTR_IDX && !skipFnStringAttr.isEmpty() && a.isString && a.key == skipFnStringAttr) {
                continue
            }
            dst.Add(idx, a)
        }
    }
}

private func copyMd(src: LLMDAttach, dst: LLMDAttach): Unit {
    for ((k, m) in src.items) {
        dst.Set(k, Some(m))
    }
}

private func stripPointerCasts(start: LLValue): LLValue {
    var v = start
    while (v.ops.size > 0 && (v.kind == VK.Inst || v.kind == VK.CExpr) &&
        (v.opcode == 41 || v.opcode == 60)) {
        v = v.Op(0)
    }
    return v
}

private func hasLocalLinkage(f: LLGlobal): Bool {
    return f.linkage == 8 || f.linkage == 9
}

private func hasAvailableExternallyLinkage(f: LLGlobal): Bool {
    return f.linkage == 1
}

private func isWeakForLinker(f: LLGlobal): Bool {
    return f.linkage == 2 || f.linkage == 3 || f.linkage == 5 || f.linkage == 6 || f.linkage == 14
}

private func hasNonUsedEscape(v: LLValue, visited: HashSet<UIntNative>): Bool {
    if (!visited.add(LLHandles.Of(v))) {
        return false
    }
    var cur = v.firstUse
    while (let Some(use) <- cur) {
        let user = use.user
        if (let Some(inst) <- (user as LLInst)) {
            if (inst.isCall && refEq(inst.ops[inst.ops.size - 1], use) && refEq(v, inst.callee)) {
                // Direct call callee is not an address-taken escape.
            } else {
                return true
            }
        } else if (let Some(g) <- (user as LLGlobal)) {
            if (g.kind == VK.Func) {
                // Personality reference on a function is not an address-taken escape.
            } else if (g.kind == VK.GVar && (g.name == "llvm.used" || g.name == "llvm.compiler.used")) {
                // Ignore llvm.used / llvm.compiler.used per IgnoreLLVMUsed=true.
            } else {
                return true
            }
        } else if (user.isConstant && !user.isGlobal) {
            if (hasNonUsedEscape(user, visited)) {
                return true
            }
        }
        cur = use.next
    }
    return false
}

private func hasAddressTaken(f: LLGlobal): Bool {
    return hasNonUsedEscape(f, HashSet<UIntNative>())
}

private func appendToGlobalCtors(mod: LLModule, ctor: LLGlobal, priority: UInt64): Unit {
    let ctx = mod.ctx
    let i32Ty = ctx.Int(32)
    let ptrTy = ctx.Ptr(0)
    let entryTy = ctx.StructOf([i32Ty, ptrTy, ptrTy], false)
    let entries = ArrayList<LLValue>()
    if (let Some(v) <- mod.symtab.Get("llvm.global_ctors") && let Some(prev) <- (v as LLGlobal) && prev.kind == VK.GVar) {
        if (!prev.isDecl) {
            let initVal = prev.Op(0)
            if (initVal.kind == VK.CAgg) {
                for (i in 0..initVal.ops.size) {
                    entries.add(initVal.Op(i))
                }
            }
        }
        mod.Delete(prev)
    }
    entries.add(ctx.ConstAggregate(entryTy, [
        ctx.ConstInt(i32Ty, priority, false),
        ctor,
        ctx.Null(ptrTy)
    ]))
    let arrTy = ctx.ArrayOf(entryTy, UInt64(entries.size))
    let g = mod.AddGlobal("llvm.global_ctors", arrTy)
    g.linkage = 7 // appending
    g.AddOp(ctx.ConstAggregate(arrTy, entries.toArray()))
}

private func cloneFunctionInto(clone: LLGlobal, orig: LLGlobal): Unit {
    let ctx = orig.mod.ctx
    clone.cc = orig.cc
    clone.gc = orig.gc
    clone.align = orig.align
    clone.section = orig.section
    clone.unnamedAddr = orig.unnamedAddr
    clone.SetPersonality(orig.personality.value)
    copyAttrs(orig.attrs, clone.attrs, skipFnStringAttr: "wasm-export-name")
    copyMd(orig.mds, clone.mds)

    let valMap = HashMap<UIntNative, LLValue>()
    for (i in 0..orig.args.size) {
        let srcArg = orig.args[i]
        let dstArg = clone.args[i]
        if (!srcArg.name.isEmpty()) {
            Rename(dstArg, srcArg.name)
        }
        valMap[LLHandles.Of(srcArg)] = dstArg
    }
    Rename(clone.args[orig.args.size], "jspi.owner")

    let origBlocks = ArrayList<LLBlock>()
    for (bv in orig.blocks.ToArray()) {
        let ob = (bv as LLBlock).getOrThrow()
        origBlocks.add(ob)
        let nb = LLBlock(ctx)
        nb.name = ob.name
        nb.Attach(clone, None)
        valMap[LLHandles.Of(ob)] = nb
    }

    let instPairs = ArrayList<(LLInst, LLInst)>()
    for (ob in origBlocks) {
        let nb = (valMap[LLHandles.Of(ob)] as LLBlock).getOrThrow()
        for (iv in ob.insts.ToArray()) {
            let oi = (iv as LLInst).getOrThrow()
            let ni = LLInst(oi.opcode, oi.ty)
            ni.name = oi.name
            ni.srcTy = oi.srcTy
            ni.fnTy = oi.fnTy
            ni.inbounds = oi.inbounds
            ni.nuw = oi.nuw
            ni.align = oi.align
            ni.volatile = oi.volatile
            ni.ordering = oi.ordering
            ni.failOrdering = oi.failOrdering
            ni.weak = oi.weak
            ni.singleThread = oi.singleThread
            ni.pred = oi.pred
            ni.tail = oi.tail
            ni.cc = oi.cc
            ni.fast = oi.fast
            ni.cleanup = oi.cleanup
            ni.index = oi.index
            copyAttrs(oi.attrs, ni.attrs)
            copyMd(oi.mds, ni.mds)
            ni.InsertAt(nb, None)
            valMap[LLHandles.Of(oi)] = ni
            instPairs.add((oi, ni))
        }
    }

    for ((oi, ni) in instPairs) {
        for (k in 0..oi.ops.size) {
            let srcOp = oi.Op(k)
            let mapped = valMap.get(LLHandles.Of(srcOp)) ?? srcOp
            ni.AddOp(mapped)
        }
        for (pb in oi.phiBlocks) {
            let mappedBB = (valMap.get(LLHandles.Of(pb)) ?? pb) as LLBlock
            ni.phiBlocks.add(mappedBB.getOrThrow())
        }
    }
}

private class JspiOwnerThreader {
    private let mod: LLModule
    private let ctx: LLContext
    private let ptrTy: LLType
    private let i32Ty: LLType
    private let voidTy: LLType
    private var mapHead: Option<LLGlobal> = None
    private var lookupFn: Option<LLGlobal> = None
    private let importSet: HashSet<UIntNative> = HashSet<UIntNative>()
    private let importPairs: ArrayList<(LLGlobal, LLGlobal)> = ArrayList<(LLGlobal, LLGlobal)>()
    private let clonedDefs: ArrayList<(LLGlobal, LLGlobal)> = ArrayList<(LLGlobal, LLGlobal)>()
    private let targets: HashMap<UIntNative, LLGlobal> = HashMap<UIntNative, LLGlobal>()
    private let suspending: HashSet<UIntNative> = HashSet<UIntNative>()
    private let pending: ArrayList<LLGlobal> = ArrayList<LLGlobal>()

    init(mod: LLModule, imports: Array<LLGlobal>, fibers: Array<LLGlobal>, legacies: Array<LLGlobal>) {
        this.mod = mod
        this.ctx = mod.ctx
        this.ptrTy = ctx.Ptr(0)
        this.i32Ty = ctx.Int(32)
        this.voidTy = ctx.Void()

        let work = ArrayList<LLGlobal>()
        for (i in 0..imports.size) {
            let imp = imports[i]
            let fib = fibers[i]
            let leg = legacies[i]
            importSet.add(LLHandles.Of(imp))
            targets[LLHandles.Of(imp)] = fib
            importPairs.add((leg, fib))
            work.add(imp)
        }

        // Seed functions that make indirect calls or call external cross-package
        // functions: either can dynamically reach a suspending import.
        for (fv in mod.functions.ToArray()) {
            let f = (fv as LLGlobal).getOrThrow()
            if (!isCloneableDefinition(f)) { continue }
            var mayReach = false
            for (bv in f.blocks.ToArray()) {
                if (mayReach) { break }
                let bb = (bv as LLBlock).getOrThrow()
                for (iv in bb.insts.ToArray()) {
                    let inst = (iv as LLInst).getOrThrow()
                    if (!inst.isCall || inst.callee.kind == VK.Asm) { continue }
                    let stripped = stripPointerCasts(inst.callee)
                    let calleeOpt: Option<LLGlobal> = if (stripped.kind == VK.Func) { stripped as LLGlobal } else { None }
                    let callFnTy = inst.fnTy.getOrThrow()
                    match (calleeOpt) {
                        case Some(callee) =>
                            if (!refEq(callee.valueTy, callFnTy)) {
                                if (!callFnTy.vararg) { mayReach = true; break }
                            } else if (isCrossPackageTarget(callee)) {
                                mayReach = true; break
                            }
                        case None =>
                            if (!callFnTy.vararg) { mayReach = true; break }
                    }
                }
            }
            if (mayReach && suspending.add(LLHandles.Of(f))) {
                work.add(f)
            }
        }

        while (work.size > 0) {
            let callee = work.remove(at: work.size - 1)
            var cur = callee.firstUse
            while (let Some(use) <- cur) {
                if (let Some(call) <- (use.user as LLInst) && call.isCall && refEq(call.ops[call.ops.size - 1], use)) {
                    if (let Some(bb) <- call.parent && let Some(caller) <- bb.fn) {
                        if (isCloneableDefinition(caller) && suspending.add(LLHandles.Of(caller))) {
                            work.add(caller)
                        }
                    }
                }
                cur = use.next
            }
        }
    }

    func runRoot(root: LLGlobal): LLGlobal {
        let res = owned(root)
        drainPending()
        return res ?? root
    }

    func materializeExportedAndAddressTaken(): Unit {
        let candidates = ArrayList<LLGlobal>()
        for (fv in mod.functions.ToArray()) {
            let f = (fv as LLGlobal).getOrThrow()
            let fid = LLHandles.Of(f)
            if (suspending.contains(fid) && !importSet.contains(fid)) {
                if (!hasLocalLinkage(f) || hasAddressTaken(f)) {
                    candidates.add(f)
                }
            }
        }
        for (f in candidates) {
            let _ = owned(f)
        }
        drainPending()
    }

    func finalizeMap(): Unit {
        let pairs = ArrayList<(LLGlobal, LLGlobal)>()
        for (p in importPairs) {
            pairs.add(p)
        }
        for ((orig, clone) in clonedDefs) {
            if (!hasLocalLinkage(orig) || hasAddressTaken(orig)) {
                pairs.add((orig, clone))
            }
        }
        if (pairs.isEmpty() && lookupFn.isNone()) { return }

        let head = getOrCreateMapHead()
        if (lookupFn.isSome()) {
            let _ = getOrCreateLookupFn()
        }
        if (pairs.isEmpty()) { return }

        let pairTy = ctx.StructOf([ptrTy, ptrTy], false)
        let nodeTy = getMapNodeType()
        let entries = ArrayList<LLValue>()
        for ((orig, ownedFn) in pairs) {
            entries.add(ctx.ConstAggregate(pairTy, [orig, ownedFn]))
        }
        let arrTy = ctx.ArrayOf(pairTy, UInt64(entries.size))
        let pairsGV = mod.AddGlobal(".cj.wasm.jspi.pairs", arrTy)
        pairsGV.isConst = true
        pairsGV.linkage = 8 // internal
        pairsGV.AddOp(ctx.ConstAggregate(arrTy, entries.toArray()))

        let nodeInit = ctx.ConstAggregate(nodeTy, [
            ctx.Null(ptrTy),
            pairsGV,
            ctx.ConstInt(i32Ty, UInt64(entries.size), false),
            ctx.ConstInt(i32Ty, 0u64, false)
        ])
        let nodeGV = mod.AddGlobal(".cj.wasm.jspi.node", nodeTy)
        nodeGV.isConst = false
        nodeGV.linkage = 8 // internal
        nodeGV.AddOp(nodeInit)

        let ctorTy = ctx.FuncOf(voidTy, Array<LLType>(), false)
        let ctor = mod.AddFunction(".cj.wasm.jspi.register_map", ctorTy)
        ctor.linkage = 8 // internal
        ctor.attrs.Add(FN_ATTR_IDX, ctx.StringAttr("cj-wasm-frameless", ""))
        let entryBB = makeBB(ctor, "entry", None)
        let regBB = makeBB(ctor, "register", None)
        let doneBB = makeBB(ctor, "done", None)

        let b = LLBuilder(ctx)
        b.block = Some(entryBB)
        let flagPtr = b.StructGEP(nodeTy, nodeGV, 3u32, "")
        let registered = b.Emit(OP_LOAD, i32Ty, [flagPtr], "")
        let already = b.Cmp(OP_ICMP, 33, registered, ctx.ConstInt(i32Ty, 0u64, false), "")
        b.Emit(OP_CONDBR, voidTy, [already, regBB, doneBB], "")

        b.block = Some(regBB)
        b.Emit(OP_STORE, voidTy, [ctx.ConstInt(i32Ty, 1u64, false), flagPtr], "")
        let prev = b.Emit(OP_LOAD, ptrTy, [head], "")
        let nextPtr = b.StructGEP(nodeTy, nodeGV, 0u32, "")
        b.Emit(OP_STORE, voidTy, [prev, nextPtr], "")
        b.Emit(OP_STORE, voidTy, [nodeGV, head], "")
        b.Emit(OP_BR, voidTy, [doneBB], "")

        b.block = Some(doneBB)
        b.Emit(OP_RET, voidTy, Array<LLValue>(), "")

        appendToGlobalCtors(mod, ctor, 65535u64)
    }

    private static func isRuntimeOrIntrinsic(f: LLGlobal): Bool {
        let name = f.name
        if (name.startsWith("cjw_") || name.startsWith("CJ_MCC_") || name.startsWith("CJ_MRT_") ||
            name.startsWith("__cjw_") || name.startsWith("__wasm_") || name.startsWith("llvm.") ||
            name.startsWith(".cj.") || name.contains(".jspi")) {
            return true
        }
        return name == "malloc" || name == "free" || name == "calloc" || name == "realloc" ||
            name == "memcpy" || name == "memmove" || name == "memset" ||
            name == "abort" || name == "exit" || name == "_exit"
    }

    private func isNonSuspendingWasmImport(f: LLGlobal): Bool {
        return f.attrs.Find(FN_ATTR_IDX, "wasm-import-module", true).isSome() && !importSet.contains(LLHandles.Of(f))
    }

    private func isCrossPackageTarget(f: LLGlobal): Bool {
        return (f.isDecl || hasAvailableExternallyLinkage(f)) && !f.valueTy.vararg &&
            !isRuntimeOrIntrinsic(f) && !isNonSuspendingWasmImport(f) && !importSet.contains(LLHandles.Of(f))
    }

    private func isCloneableDefinition(f: LLGlobal): Bool {
        return !f.isDecl && !hasAvailableExternallyLinkage(f) && !f.valueTy.vararg &&
            !isRuntimeOrIntrinsic(f) && f.attrs.Find(FN_ATTR_IDX, "wasm-export-name", true).isNone() &&
            f.attrs.Find(FN_ATTR_IDX, "cj-wasm-frameless", true).isNone()
    }

    private func makeBB(fn: LLGlobal, name: String, before: Option<LLValue>): LLBlock {
        let bb = LLBlock(ctx)
        bb.name = name
        bb.Attach(fn, before)
        return bb
    }

    private func drainPending(): Unit {
        while (pending.size > 0) {
            let fn = pending.remove(at: pending.size - 1)
            rewrite(fn)
        }
    }

    private func getMapNodeType(): LLType {
        return ctx.StructOf([ptrTy, ptrTy, i32Ty, i32Ty], false)
    }

    private func getOrCreateMapHead(): LLGlobal {
        if (let Some(h) <- mapHead) { return h }
        if (let Some(v) <- mod.symtab.Get("__cjw_jspi_map_head") && let Some(g) <- (v as LLGlobal) && g.kind == VK.GVar) {
            mapHead = Some(g)
            return g
        }
        let g = mod.AddGlobal("__cjw_jspi_map_head", ptrTy)
        g.isConst = false
        g.linkage = 3 // linkonce_odr
        g.AddOp(ctx.Null(ptrTy))
        mapHead = Some(g)
        return g
    }

    private func getOrCreateLookupFn(): LLGlobal {
        if (let Some(f) <- lookupFn) { return f }
        if (let Some(v) <- mod.symtab.Get("__cjw_jspi_lookup_owned") && let Some(g) <- (v as LLGlobal) && g.kind == VK.Func) {
            lookupFn = Some(g)
            return g
        }
        let fnTy = ctx.FuncOf(ptrTy, [ptrTy], false)
        let fn = mod.AddFunction("__cjw_jspi_lookup_owned", fnTy)
        fn.linkage = 3 // linkonce_odr
        fn.attrs.Add(FN_ATTR_IDX, ctx.StringAttr("cj-wasm-frameless", ""))
        lookupFn = Some(fn)

        let head = getOrCreateMapHead()
        let pairTy = ctx.StructOf([ptrTy, ptrTy], false)
        let nodeTy = getMapNodeType()

        let entryBB = makeBB(fn, "entry", None)
        let nodeLoop = makeBB(fn, "node.loop", None)
        let nodeBody = makeBB(fn, "node.body", None)
        let pairLoop = makeBB(fn, "pair.loop", None)
        let pairCheck = makeBB(fn, "pair.check", None)
        let foundBB = makeBB(fn, "found", None)
        let pairNext = makeBB(fn, "pair.next", None)
        let nodeNext = makeBB(fn, "node.next", None)
        let notFoundBB = makeBB(fn, "not.found", None)

        let fp = fn.args[0]
        Rename(fp, "fp")

        let b = LLBuilder(ctx)
        b.block = Some(entryBB)
        let first = b.Emit(OP_LOAD, ptrTy, [head], "")
        b.Emit(OP_BR, voidTy, [nodeLoop], "")

        b.block = Some(nodeLoop)
        let nodePhi = b.Emit(OP_PHI, ptrTy, Array<LLValue>(), "node")
        nodePhi.AddOp(first)
        nodePhi.phiBlocks.add(entryBB)
        let isNull = b.Cmp(OP_ICMP, 32, nodePhi, ctx.Null(ptrTy), "")
        b.Emit(OP_CONDBR, voidTy, [isNull, nodeBody, notFoundBB], "")

        b.block = Some(nodeBody)
        let pairsPtr = b.StructGEP(nodeTy, nodePhi, 1u32, "")
        let pairs = b.Emit(OP_LOAD, ptrTy, [pairsPtr], "")
        let countPtr = b.StructGEP(nodeTy, nodePhi, 2u32, "")
        let count = b.Emit(OP_LOAD, i32Ty, [countPtr], "")
        b.Emit(OP_BR, voidTy, [pairLoop], "")

        b.block = Some(pairLoop)
        let idxPhi = b.Emit(OP_PHI, i32Ty, Array<LLValue>(), "idx")
        idxPhi.AddOp(ctx.ConstInt(i32Ty, 0u64, false))
        idxPhi.phiBlocks.add(nodeBody)
        let donePairs = b.Cmp(OP_ICMP, 32, idxPhi, count, "")
        b.Emit(OP_CONDBR, voidTy, [donePairs, pairCheck, nodeNext], "")

        b.block = Some(pairCheck)
        let origPtr = b.GEP(pairTy, pairs, [idxPhi, ctx.ConstInt(i32Ty, 0u64, false)], true, false, "")
        let orig = b.Emit(OP_LOAD, ptrTy, [origPtr], "")
        let matched = b.Cmp(OP_ICMP, 32, orig, fp, "")
        b.Emit(OP_CONDBR, voidTy, [matched, pairNext, foundBB], "")

        b.block = Some(foundBB)
        let ownedPtr = b.GEP(pairTy, pairs, [idxPhi, ctx.ConstInt(i32Ty, 1u64, false)], true, false, "")
        let ownedVal = b.Emit(OP_LOAD, ptrTy, [ownedPtr], "")
        b.Emit(OP_RET, voidTy, [ownedVal], "")

        b.block = Some(pairNext)
        let nextIdx = b.Bin(8, idxPhi, ctx.ConstInt(i32Ty, 1u64, false), "")
        idxPhi.AddOp(nextIdx)
        idxPhi.phiBlocks.add(pairNext)
        b.Emit(OP_BR, voidTy, [pairLoop], "")

        b.block = Some(nodeNext)
        let nextNodePtr = b.StructGEP(nodeTy, nodePhi, 0u32, "")
        let nextNode = b.Emit(OP_LOAD, ptrTy, [nextNodePtr], "")
        nodePhi.AddOp(nextNode)
        nodePhi.phiBlocks.add(nodeNext)
        b.Emit(OP_BR, voidTy, [nodeLoop], "")

        b.block = Some(notFoundBB)
        b.Emit(OP_RET, voidTy, [ctx.Null(ptrTy)], "")

        return fn
    }

    private func owned(f: LLGlobal): Option<LLGlobal> {
        let fid = LLHandles.Of(f)
        if (let Some(known) <- targets.get(fid)) { return Some(known) }
        if (!suspending.contains(fid) || f.valueTy.vararg) { return None }
        let params = ArrayList<LLType>(f.valueTy.elems)
        params.add(ptrTy)
        let linkage: Int32 = if (hasLocalLinkage(f)) { 8 } else if (isWeakForLinker(f)) { 6 } else { 0 }
        let cloneTy = ctx.FuncOf(f.valueTy.elem.getOrThrow(), params.toArray(), false)
        let clone = mod.AddFunction(f.name + ".jspi", cloneTy)
        cloneFunctionInto(clone, f)
        clone.visibility = 0
        clone.dllStorage = 0
        clone.linkage = linkage
        clone.comdat = ""
        clone.attrs.Remove(FN_ATTR_IDX, "wasm-export-name", true)
        targets[fid] = clone
        clonedDefs.add((f, clone))
        pending.add(clone)
        return Some(clone)
    }

    private func getOrCreateCrossPackageStub(callee: LLGlobal): LLGlobal {
        let cid = LLHandles.Of(callee)
        if (let Some(known) <- targets.get(cid)) { return known }
        let params = ArrayList<LLType>(callee.valueTy.elems)
        params.add(ptrTy)
        let stubTy = ctx.FuncOf(callee.valueTy.elem.getOrThrow(), params.toArray(), false)
        let stub = mod.AddFunction(callee.name + ".jspi", stubTy)
        stub.linkage = 5 // weak
        stub.cc = callee.cc
        stub.attrs.Add(FN_ATTR_IDX, ctx.EnumAttr(LLNames.Id("noinline"), 0u64, None))
        for (a in callee.attrs.At(0u32)) {
            stub.attrs.Add(0u32, a)
        }
        for (i in 0..callee.args.size) {
            let pidx = UInt32(i + 1)
            for (a in callee.attrs.At(pidx)) {
                stub.attrs.Add(pidx, a)
            }
        }
        let bb = makeBB(stub, "entry", None)
        let b = LLBuilder(ctx)
        b.block = Some(bb)
        let args = Array<LLValue>(callee.args.size, { i => stub.args[i] })
        let fwd = b.Call(callee.valueTy, callee, args, "")
        fwd.cc = callee.cc
        copyAttrs(callee.attrs, fwd.attrs)
        if (callee.valueTy.elem.getOrThrow().kind == TK_VOID) {
            b.Emit(OP_RET, voidTy, Array<LLValue>(), "")
        } else {
            b.Emit(OP_RET, voidTy, [fwd], "")
        }
        targets[cid] = stub
        return stub
    }

    private func createCallLike(
        orig: LLInst,
        fnTy: LLType,
        callee: LLValue,
        args: Array<LLValue>,
        normDest: Option<LLBlock>,
        unwDest: Option<LLBlock>,
        insertBB: LLBlock
    ): LLInst {
        let b = LLBuilder(ctx)
        b.block = Some(insertBB)
        let created = if (orig.opcode == OP_INVOKE) {
            b.Invoke(fnTy, callee, args, normDest.getOrThrow(), unwDest.getOrThrow(), "")
        } else {
            b.Call(fnTy, callee, args, "")
        }
        created.cc = orig.cc
        copyAttrs(orig.attrs, created.attrs)
        copyMd(orig.mds, created.mds)
        created.dbg = orig.dbg
        return created
    }

    private func rewriteIndirect(call: LLInst, owner: LLValue): Unit {
        let origFTy = call.fnTy.getOrThrow()
        if (origFTy.vararg) { return }
        let calleeOp = call.callee
        let ownedParams = ArrayList<LLType>(origFTy.elems)
        ownedParams.add(ptrTy)
        let ownedFTy = ctx.FuncOf(origFTy.elem.getOrThrow(), ownedParams.toArray(), false)

        let argN = call.argCount
        let origArgs = Array<LLValue>(argN, { i => call.Op(i) })
        let ownedArgs = Array<LLValue>(argN + 1, { i => if (i < argN) { call.Op(i) } else { owner } })

        let lookup = getOrCreateLookupFn()
        let origBB = call.parent.getOrThrow()
        let parentFn = origBB.fn.getOrThrow()
        let retTy = origFTy.elem.getOrThrow()
        let oldName = call.name

        if (call.opcode == OP_INVOKE) {
            let normDest = (call.Op(call.ops.size - 3) as LLBlock).getOrThrow()
            let unwDest = (call.Op(call.ops.size - 2) as LLBlock).getOrThrow()
            let ownedBB = makeBB(parentFn, "jspi.ind.owned", None)
            let plainBB = makeBB(parentFn, "jspi.ind.orig", None)
            let mergeBB = makeBB(parentFn, "jspi.ind.merge", None)

            let b = LLBuilder(ctx)
            b.block = Some(origBB)
            b.before = Some(call)
            let ownedFP = b.Call(lookup.valueTy, lookup, [calleeOp], "")
            let hasOwned = b.Cmp(OP_ICMP, 33, ownedFP, ctx.Null(ptrTy), "")
            b.Emit(OP_CONDBR, voidTy, [hasOwned, plainBB, ownedBB], "")

            let ownedCall = createCallLike(call, ownedFTy, ownedFP, ownedArgs, Some(mergeBB), Some(unwDest), ownedBB)
            let plainCall = createCallLike(call, origFTy, calleeOp, origArgs, Some(mergeBB), Some(unwDest), plainBB)

            let mb = LLBuilder(ctx)
            mb.block = Some(mergeBB)
            var resPhi: Option<LLInst> = None
            if (retTy.kind != TK_VOID) {
                let res = mb.Emit(OP_PHI, retTy, Array<LLValue>(), "")
                res.AddOp(ownedCall)
                res.phiBlocks.add(ownedBB)
                res.AddOp(plainCall)
                res.phiBlocks.add(plainBB)
                ctx.ReplaceAll(call, res)
                resPhi = Some(res)
            }
            mb.Emit(OP_BR, voidTy, [normDest], "")

            for (iv in normDest.insts.ToArray()) {
                let phi = (iv as LLInst).getOrThrow()
                if (phi.opcode != OP_PHI) { break }
                for (i in 0..phi.phiBlocks.size) {
                    if (refEq(phi.phiBlocks[i], origBB)) {
                        phi.phiBlocks[i] = mergeBB
                    }
                }
            }
            for (iv in unwDest.insts.ToArray()) {
                let phi = (iv as LLInst).getOrThrow()
                if (phi.opcode != OP_PHI) { break }
                var foundIdx = -1
                for (i in 0..phi.phiBlocks.size) {
                    if (refEq(phi.phiBlocks[i], origBB)) {
                        foundIdx = i
                        break
                    }
                }
                if (foundIdx >= 0) {
                    let incoming = phi.Op(foundIdx)
                    phi.ops[foundIdx].Set(None)
                    phi.ops.remove(at: foundIdx)
                    phi.phiBlocks.remove(at: foundIdx)
                    phi.AddOp(incoming)
                    phi.phiBlocks.add(ownedBB)
                    phi.AddOp(incoming)
                    phi.phiBlocks.add(plainBB)
                }
            }
            call.Erase()
            if (let Some(res) <- resPhi && !oldName.isEmpty()) {
                Rename(res, oldName)
            }
            return
        }

        let mergeBB = SplitBlock(origBB, call, "jspi.ind.merge")
        let ownedBB = makeBB(parentFn, "jspi.ind.owned", Some(mergeBB))
        let plainBB = makeBB(parentFn, "jspi.ind.orig", Some(mergeBB))
        if (let Some(term) <- origBB.terminator) {
            term.Erase()
        }
        let b = LLBuilder(ctx)
        b.block = Some(origBB)
        let ownedFP = b.Call(lookup.valueTy, lookup, [calleeOp], "")
        let hasOwned = b.Cmp(OP_ICMP, 33, ownedFP, ctx.Null(ptrTy), "")
        b.Emit(OP_CONDBR, voidTy, [hasOwned, plainBB, ownedBB], "")

        let ownedCall = createCallLike(call, ownedFTy, ownedFP, ownedArgs, None, None, ownedBB)
        b.block = Some(ownedBB)
        b.Emit(OP_BR, voidTy, [mergeBB], "")

        let plainCall = createCallLike(call, origFTy, calleeOp, origArgs, None, None, plainBB)
        b.block = Some(plainBB)
        b.Emit(OP_BR, voidTy, [mergeBB], "")

        var resPhi: Option<LLInst> = None
        if (retTy.kind != TK_VOID) {
            let mb = LLBuilder(ctx)
            mb.block = Some(mergeBB)
            mb.before = mergeBB.insts.first
            let res = mb.Emit(OP_PHI, retTy, Array<LLValue>(), "")
            res.AddOp(ownedCall)
            res.phiBlocks.add(ownedBB)
            res.AddOp(plainCall)
            res.phiBlocks.add(plainBB)
            ctx.ReplaceAll(call, res)
            resPhi = Some(res)
        }
        call.Erase()
        if (let Some(res) <- resPhi && !oldName.isEmpty()) {
            Rename(res, oldName)
        }
    }

    private func rewrite(clone: LLGlobal): Unit {
        let calls = ArrayList<LLInst>()
        for (bv in clone.blocks.ToArray()) {
            let bb = (bv as LLBlock).getOrThrow()
            for (iv in bb.insts.ToArray()) {
                let inst = (iv as LLInst).getOrThrow()
                if (inst.isCall) { calls.add(inst) }
            }
        }
        let owner = clone.args[clone.args.size - 1]
        for (call in calls) {
            if (call.callee.kind == VK.Asm) { continue }
            let stripped = stripPointerCasts(call.callee)
            let calleeOpt: Option<LLGlobal> = if (stripped.kind == VK.Func) { stripped as LLGlobal } else { None }
            let callFnTy = call.fnTy.getOrThrow()
            let callee = match (calleeOpt) {
                case Some(c) =>
                    if (!refEq(c.valueTy, callFnTy)) {
                        rewriteIndirect(call, owner)
                        continue
                    }
                    c
                case None =>
                    rewriteIndirect(call, owner)
                    continue
            }
            var targetOpt = owned(callee)
            if (targetOpt.isNone() && isCrossPackageTarget(callee)) {
                targetOpt = Some(getOrCreateCrossPackageStub(callee))
            }
            let target = match (targetOpt) {
                case Some(t) => t
                case None => continue
            }
            let argN = call.argCount
            let args = Array<LLValue>(argN + 1, { i => if (i < argN) { call.Op(i) } else { owner } })
            let b = LLBuilder(ctx)
            b.block = call.parent
            b.before = Some(call)
            let created = if (call.opcode == OP_INVOKE) {
                let normDest = (call.Op(call.ops.size - 3) as LLBlock).getOrThrow()
                let unwDest = (call.Op(call.ops.size - 2) as LLBlock).getOrThrow()
                b.Invoke(target.valueTy, target, args, normDest, unwDest, "")
            } else {
                b.Call(target.valueTy, target, args, "")
            }
            created.cc = target.cc
            copyAttrs(call.attrs, created.attrs)
            copyMd(call.mds, created.mds)
            created.dbg = call.dbg
            let oldName = call.name
            ctx.ReplaceAll(call, created)
            call.Erase()
            if (!oldName.isEmpty() && created.ty.kind != TK_VOID) {
                Rename(created, oldName)
            }
        }
    }
}
