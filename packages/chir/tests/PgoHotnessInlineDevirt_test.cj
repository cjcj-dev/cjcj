// Build with src/opt/ArenaOptTestHelper_test.cj in the chir.opt test package.
package cjcj::chir.opt

import cjcj::chir.*
import cjcj::option.OptimizationLevel
import std.collection.*

private func buildMediumCallee(ir: OptIR, name: String, int: ChirTypeId, steps: Int64): OptFn {
    // Non-numeric receiver class ensures the static numeric-loop boost does not apply.
    let boxDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "Box_" + name)
    let boxTy = ir.types.GetClassTy(boxDef, [])
    ir.SetNominalType(boxDef, boxTy)
    ir.Field(boxDef, "v", int)
    let boxRef = ir.types.GetRefTy(boxTy)
    let fn = ir.Declare(ir.types.GetFuncTy([boxRef, int], int), name)
    let b = fn.Group().Block()
    var acc = b.emit.CreateField(int, fn.Param(0), [0], b.id)
    for (_ in 0..steps) {
        acc = b.Binary(ExprKind.ADD, int, acc, fn.Param(1))
    }
    b.Exit(value: Some(acc))
    return fn
}

private func addVTable(ir: OptIR, ownerDef: DefId, parentTy: ChirTypeId, methodFn: OptFn, retTy: ChirTypeId): Unit {
    let row = ir.types.ReadFunction(methodFn.id)
    var slot = ArenaVirtualMethodSlot()
    slot.attrBits = row.attrBits
    slot.attrHigh = row.attrHigh
    slot.name = row.sourceName
    slot.signature = row.signature
    slot.originalType = row.signature
    slot.parent = ir.types.ReadDefinition(ownerDef).typeId
    slot.returnType = retTy
    slot.implementation = methodFn.id
    var table = ArenaVTableSlot()
    table.parent = parentTy
    table.methods = ir.types.StoreDeclarationIds([ir.types.AddVirtualMethod(slot)])
    ir.types.UpdateDefVTable(ownerDef, [ir.types.AddVTable(table)])
}

private func emitInvoke(b: OptBlock, retTy: ChirTypeId, methodFn: OptFn, recv: IrVal, arg: IrVal,
    recvTy: ChirTypeId): IrVal {
    let ctx = ArenaInvokeContext(
        b.group.fn.Ref(methodFn),
        recv,
        ArenaCallContext(args: [arg], thisType: Some(recvTy)),
        offset: Some(0u64)
    )
    return b.emit.CreateInvoke(retTy, ctx, b.id)
}

private func countAppliesTo(body: ChirFuncArena, target: FuncId): Int64 {
    var count = 0i64
    for (expr in 0..body.ExprCount()) {
        if (body.IsDeleted(expr)) { continue }
        if (ArenaKind(body, expr) != ExprKind.APPLY) { continue }
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) == ARENA_FUNCTION && body.ReadValue(callee).meta == target) {
            count++
        }
    }
    return count
}

@Test
class PgoHotnessInlineDevirtTest {
    @TestCase
    func profileHotCalleeExceedsDefaultInlineThreshold(): Unit {
        for (markHot in [false, true]) {
            let ir = OptIR("pgo")
            let int = ir.types.GetInt64Ty()
            // 28 expressions: above default multi-caller (20) and single-caller (24) thresholds,
            // but well within profile-hot threshold (48).
            let callee = buildMediumCallee(ir, "medium", int, 26)
            let boxRef = ir.types.TypeArgument(ir.types.ReadFunction(callee.id).signature, 0)
            let caller = ir.Declare(ir.types.GetFuncTy([boxRef, int], int), "caller")
            let entry = caller.Group().Block()
            let r1 = entry.Apply(int, callee, args: [caller.Param(0), caller.Param(1)])
            let r2 = entry.Apply(int, callee, args: [caller.Param(0), r1])
            entry.Exit(value: Some(r2))
            let pkg = ir.Finish()
            let policy = if (markHot) {
                ArenaInlinePolicy(optimizationLevel: OptimizationLevel.O2, hotFuncs: [callee.id])
            } else {
                ArenaInlinePolicy(optimizationLevel: OptimizationLevel.O2)
            }
            let inlined = ArenaFunctionInline(pkg, policy: policy).RunOnPackage()
            caller.Verify()
            @Expect(inlined, if (markHot) { 2 } else { 0 })
        }
    }

    @TestCase
    func profileHotCalleeWinsConstrainedCallerFuel(): Unit {
        let ir = OptIR("pgo")
        let int = ir.types.GetInt64Ty()
        let cold = buildMediumCallee(ir, "cold", int, 12)
        let hot = buildMediumCallee(ir, "hot", int, 12)
        let coldRef = ir.types.TypeArgument(ir.types.ReadFunction(cold.id).signature, 0)
        let hotRef = ir.types.TypeArgument(ir.types.ReadFunction(hot.id).signature, 0)
        let caller = ir.Declare(ir.types.GetFuncTy([coldRef, hotRef, int], int), "caller")
        let entry = caller.Group().Block()
        // Cold call appears BEFORE hot call; fuel only fits one callee (~15 exprs).
        let r1 = entry.Apply(int, cold, args: [caller.Param(0), caller.Param(2)])
        let r2 = entry.Apply(int, hot, args: [caller.Param(1), r1])
        entry.Exit(value: Some(r2))
        let pkg = ir.Finish()
        let policy = ArenaInlinePolicy(optimizationLevel: OptimizationLevel.O2, fuelBudget: 18,
            hotFuncs: [hot.id])
        let inlined = ArenaFunctionInline(pkg, policy: policy).RunOnPackage()
        caller.Verify()
        @Assert(inlined, 1)
        @Expect(countAppliesTo(caller.body, hot.id), 0)
        @Expect(countAppliesTo(caller.body, cold.id), 1)
    }

    @TestCase
    func profileHotGuardTargetOrderedFirst(): Unit {
        let ir = OptIR("pgo")
        let int = ir.types.GetInt64Ty()
        let baseDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "Base")
        let baseTy = ir.types.GetClassTy(baseDef, [])
        ir.SetNominalType(baseDef, baseTy)
        var baseRow = ir.types.ReadDefinition(baseDef)
        baseRow.attrBits = ArenaAttr(Attribute.PUBLIC) | ArenaAttr(Attribute.VIRTUAL)
        ir.types.SetDefinition(baseDef, baseRow)
        let baseRef = ir.types.GetRefTy(baseTy)
        let baseMethod = ir.Declare(ir.types.GetFuncTy([baseRef, int], int), "Base_work",
            srcCodeIdentifier: "work", packageName: "pgo")
        baseMethod.SetOwner(baseDef)
        baseMethod.EnableAttr(Attribute.PUBLIC)
        baseMethod.EnableAttr(Attribute.ABSTRACT)
        addVTable(ir, baseDef, baseTy, baseMethod, int)

        let coldDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "ColdLeaf")
        let coldTy = ir.types.GetClassTy(coldDef, [])
        ir.SetNominalType(coldDef, coldTy)
        var coldRow = ir.types.ReadDefinition(coldDef)
        coldRow.superClass = baseTy
        coldRow.parents = ir.types.StoreDeclarationIds([baseTy])
        coldRow.attrBits = ArenaAttr(Attribute.PUBLIC)
        ir.types.SetDefinition(coldDef, coldRow)
        let coldRef = ir.types.GetRefTy(coldTy)
        let coldMethod = ir.Declare(ir.types.GetFuncTy([coldRef, int], int), "ColdLeaf_work",
            srcCodeIdentifier: "work", packageName: "pgo")
        coldMethod.SetOwner(coldDef)
        coldMethod.EnableAttr(Attribute.PUBLIC)
        let cb = coldMethod.Group().Block()
        cb.Exit(value: Some(cb.Binary(ExprKind.ADD, int, coldMethod.Param(1), cb.Int(int, 1))))
        addVTable(ir, coldDef, baseTy, coldMethod, int)

        let hotDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "HotLeaf")
        let hotTy = ir.types.GetClassTy(hotDef, [])
        ir.SetNominalType(hotDef, hotTy)
        var hotRow = ir.types.ReadDefinition(hotDef)
        hotRow.superClass = baseTy
        hotRow.parents = ir.types.StoreDeclarationIds([baseTy])
        hotRow.attrBits = ArenaAttr(Attribute.PUBLIC)
        ir.types.SetDefinition(hotDef, hotRow)
        let hotRef = ir.types.GetRefTy(hotTy)
        let hotMethod = ir.Declare(ir.types.GetFuncTy([hotRef, int], int), "HotLeaf_work",
            srcCodeIdentifier: "work", packageName: "pgo")
        hotMethod.SetOwner(hotDef)
        hotMethod.EnableAttr(Attribute.PUBLIC)
        let hb = hotMethod.Group().Block()
        hb.Exit(value: Some(hb.Binary(ExprKind.ADD, int, hotMethod.Param(1), hb.Int(int, 2))))
        addVTable(ir, hotDef, baseTy, hotMethod, int)

        let caller = ir.Declare(ir.types.GetFuncTy([baseRef, int], int), "dispatch", packageName: "pgo")
        let entry = caller.Group().Block()
        let res = emitInvoke(entry, int, baseMethod, caller.Param(0), caller.Param(1), baseRef)
        entry.Exit(value: Some(res))
        let pkg = ir.Finish()
        pkg.nativeTypeGuards = true

        // ColdLeaf has smaller DefId than HotLeaf, so without hotFuncs ColdLeaf would be tested first.
        // With hotFuncs: [hotMethod.id], HotLeaf must be the first GET_RTTI_STATIC guard.
        let (changed, _) = ArenaDevirtualization.RunOnPackageWithCandidates(pkg, closedWorld: true, jobs: 1,
            inlineDirect: true, optimizationLevel: OptimizationLevel.O2, hotFuncs: [hotMethod.id])
        caller.Verify()
        @Assert(changed > 0)
        var firstGuardedType = ARENA_INVALID_ID
        for (expr in 0..caller.body.ExprCount()) {
            if (!caller.body.IsDeleted(expr) && ArenaKind(caller.body, expr) == ExprKind.GET_RTTI_STATIC) {
                firstGuardedType = ArenaPayloadType(caller.body, expr)
                break
            }
        }
        @Expect(firstGuardedType, hotTy)
    }

    @TestCase
    func hotLoopDevirtSitesNotStarvedByColdSites(): Unit {
        let ir = OptIR("pgo")
        let int = ir.types.GetInt64Ty()
        let ifaceDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "Op", isClass: false)
        let ifaceTy = ir.types.GetClassTy(ifaceDef, [])
        ir.SetNominalType(ifaceDef, ifaceTy)
        var ifaceRow = ir.types.ReadDefinition(ifaceDef)
        ifaceRow.attrBits = ArenaAttr(Attribute.PUBLIC) | ArenaAttr(Attribute.ABSTRACT)
        ir.types.SetDefinition(ifaceDef, ifaceRow)
        let ifaceRef = ir.types.GetRefTy(ifaceTy)
        let slotFn = ir.Declare(ir.types.GetFuncTy([ifaceRef, int], int), "Op_eval",
            srcCodeIdentifier: "eval", packageName: "pgo")
        slotFn.SetOwner(ifaceDef)
        slotFn.EnableAttr(Attribute.PUBLIC)
        slotFn.EnableAttr(Attribute.ABSTRACT)

        for (idx in 0..2) {
            let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "pgo", "Impl${idx}")
            let ty = ir.types.GetClassTy(def, [])
            ir.SetNominalType(def, ty)
            var row = ir.types.ReadDefinition(def)
            row.parents = ir.types.StoreDeclarationIds([ifaceTy])
            row.attrBits = ArenaAttr(Attribute.PUBLIC)
            ir.types.SetDefinition(def, row)
            let m = ir.Declare(ir.types.GetFuncTy([ir.types.GetRefTy(ty), int], int), "Impl${idx}_eval",
                srcCodeIdentifier: "eval", packageName: "pgo")
            m.SetOwner(def)
            m.EnableAttr(Attribute.PUBLIC)
            let mb = m.Group().Block()
            mb.Exit(value: Some(mb.Binary(ExprKind.ADD, int, m.Param(1), mb.Int(int, idx + 1))))
            addVTable(ir, def, ifaceTy, m, int)
        }

        let caller = ir.Declare(ir.types.GetFuncTy([ifaceRef, int], int), "coldThenLoop", packageName: "pgo")
        let grp = caller.Group()
        let entry = grp.Block()
        let loopBlk = grp.Block()
        let doneBlk = grp.Block()
        // 4 cold dispatch sites in entry (4 * 2 = 8 arms) BEFORE 3 hot loop sites (3 * 2 = 6 arms).
        // Open-world armBudget is 8 for cold and 12 for hot; visiting hot sites first guarantees all
        // 3 hot loop sites are guarded (6 arms) plus 1 cold site (2 arms = 8 total).
        var acc = caller.Param(1)
        for (_ in 0..4) {
            acc = emitInvoke(entry, int, slotFn, caller.Param(0), acc, ifaceRef)
        }
        entry.Jump(loopBlk)
        var loopAcc = acc
        for (_ in 0..3) {
            loopAcc = emitInvoke(loopBlk, int, slotFn, caller.Param(0), loopAcc, ifaceRef)
        }
        let cond = loopBlk.Binary(ExprKind.LT, ir.types.GetBoolTy(), loopAcc, loopBlk.Int(int, 100))
        loopBlk.Branch(cond, loopBlk, doneBlk)
        doneBlk.Exit(value: Some(loopAcc))

        let pkg = ir.Finish()
        pkg.nativeTypeGuards = true
        let (changed, _) = ArenaDevirtualization.RunOnPackageWithCandidates(pkg, closedWorld: false, jobs: 1,
            inlineDirect: true, optimizationLevel: OptimizationLevel.O2)
        caller.Verify()
        @Assert(changed > 0)
        // Entry had 4 invokes -> only 1 cold site should be guarded (3 unguarded invokes + 1 fallback = 4 invokes total in entry?
        // Actually each guarded invoke keeps 1 fallback invoke in a new block, while unguarded invokes stay in their original block).
        // Check that NONE of the 3 hot loop sites remain unguarded in loopBlk (loopBlk gets split at the first guarded invoke,
        // and total GET_RTTI_STATIC across caller == 8 = 3 hot * 2 + 1 cold * 2; whereas without hot-first it would be 12!).
        var totalGuards = 0i64
        for (expr in 0..caller.body.ExprCount()) {
            if (!caller.body.IsDeleted(expr) && ArenaKind(caller.body, expr) == ExprKind.GET_RTTI_STATIC) {
                totalGuards++
            }
        }
        @Expect(totalGuards, 8)
    }
}
