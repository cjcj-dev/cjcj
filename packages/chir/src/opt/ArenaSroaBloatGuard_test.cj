package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList

// Cross-CFG scalar replacement adds one entry-block local per accessed field.
// Narrow records still split; wide ones stay whole instead of bloating the frame.
@Test
class ArenaSroaBloatGuardTest {
    private func Allocates(caller: OptFn): Int64 {
        let body = caller.body
        var count = 0i64
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr) && ArenaKind(body, expr) == ExprKind.ALLOCATE) {
            count++
        }
        return count
    }

    // One record of `width` Int64 fields, written on one arm and read at the join.
    private func Diamond(width: Int64): (OptIR, OptFn) {
        let ir = OptIR("sroa_guard")
        let int = ir.types.GetInt64Ty()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, ir.pkg.name, "Wide", source: "Wide")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        for (i in 0..width) { ir.Field(def, "field" + i.toString(), int) }
        let caller = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy(), int], int), "join")
        let root = caller.Group()
        let entry = root.Block()
        let left = root.Block()
        let right = root.Block()
        let join = root.Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.Branch(caller.Param(0), left, right)
        for (i in 0..width) {
            left.emit.CreateStoreElementRef(caller.Param(1), slot, [UInt64(i)], left.id)
        }
        left.Jump(join)
        right.Jump(join)
        var last = join.emit.CreateField(int, slot, [0], join.id)
        for (i in 1..width) { last = join.emit.CreateField(int, slot, [UInt64(i)], join.id) }
        join.Exit(value: Some(last))
        ir.Finish()
        return (ir, caller)
    }

    @TestCase
    func NarrowRecordStillSplitsAcrossBlocks(): Unit {
        let (ir, caller) = Diamond(ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION)
        @Assert(ArenaScalarReplacement.RunOnPackage(ir.pkg), 1)
        caller.Verify()
        @Expect(Allocates(caller), ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION)
    }

    @TestCase
    func WideRecordStaysWhole(): Unit {
        let (ir, caller) = Diamond(ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION + 1)
        caller.Verify()
        let epoch = caller.body.MutationEpoch()
        @Expect(ArenaScalarReplacement.RunOnPackage(ir.pkg), 0)
        caller.Verify()
        @Expect(caller.body.MutationEpoch(), epoch)
        @Expect(Allocates(caller), 1)
    }
}
