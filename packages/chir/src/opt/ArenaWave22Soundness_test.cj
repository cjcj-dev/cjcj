package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaWave22SoundnessTest {
    private func RunRangeReachability(kind: ExprKind, strategy: OverflowStrategy, lhs: UInt64,
        rhs: UInt64): (Bool, Bool) {
        let f = OptPackageFixture()
        let fn = f.Fn("tryRange")
        let body = fn.body
        let int8 = f.Ty(TypeKind.TYPE_INT8)
        let ok = fn.Block()
        let unwind = fn.Block()
        let result = fn.Value(int8)
        let inputs = if (kind == ExprKind.TRY_NUMERIC_CAST) {
            [ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: lhs)]
        } else {
            [ArenaOptLiteral(body, int8, LiteralKind.INT, bits: lhs),
                ArenaOptLiteral(body, int8, LiteralKind.INT, bits: rhs)]
        }
        body.AppendExpr(fn.entry, kind, inputs.concat([fn.Target(ok), fn.Target(unwind)]),
            result: result, payload: [UInt64(OverflowStrategyIndex(strategy))])
        let okExit = fn.Exit(ok)
        let unwindExit = fn.Exit(unwind)
        fn.Verify()

        let analysis = ArenaRangeAnalysis(body, refine: true)
        let reached = [false, false]
        analysis.Visit({ e =>
            if (e == okExit) { reached[0] = true }
            if (e == unwindExit) { reached[1] = true }
        })
        return (reached[0], reached[1])
    }

    @TestCase
    func rangeExceptionalTargetKeepsCatchReachableForNaAndCheckedOverflow(): Unit {
        // Overflowing TRY_NUMERIC_CAST (Int64(128) -> Int8) under NA and CHECKED must keep catch reachable.
        let (castNaOk, castNaUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.NA, 128u64, 0u64)
        @Expect(castNaOk, true)
        @Expect(castNaUnwind, true)

        let (castCheckedOk, castCheckedUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.CHECKED, 128u64, 0u64)
        @Expect(castCheckedOk, true)
        @Expect(castCheckedUnwind, true)

        // Overflowing TRY_ADD (Int8(127) + Int8(1)) under NA and CHECKED must keep catch reachable.
        let (addNaOk, addNaUnwind) = RunRangeReachability(ExprKind.TRY_ADD, OverflowStrategy.NA, 127u64, 1u64)
        @Expect(addNaOk, true)
        @Expect(addNaUnwind, true)

        let (addCheckedOk, addCheckedUnwind) = RunRangeReachability(ExprKind.TRY_ADD, OverflowStrategy.CHECKED, 127u64, 1u64)
        @Expect(addCheckedOk, true)
        @Expect(addCheckedUnwind, true)

        // Positive controls: WRAPPING/SATURATING and non-overflowing casts/ops still prune catch;
        // THROWING overflowing ops still select the catch edge.
        let (castWrapOk, castWrapUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.WRAPPING, 128u64, 0u64)
        @Expect(castWrapOk, true)
        @Expect(castWrapUnwind, false)

        let (castSatOk, castSatUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.SATURATING, 128u64, 0u64)
        @Expect(castSatOk, true)
        @Expect(castSatUnwind, false)

        let (castSafeNaOk, castSafeNaUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.NA, 42u64, 0u64)
        @Expect(castSafeNaOk, true)
        @Expect(castSafeNaUnwind, false)

        let (castThrowOk, castThrowUnwind) = RunRangeReachability(ExprKind.TRY_NUMERIC_CAST, OverflowStrategy.THROWING, 128u64, 0u64)
        @Expect(castThrowOk, false)
        @Expect(castThrowUnwind, true)

        let (addWrapOk, addWrapUnwind) = RunRangeReachability(ExprKind.TRY_ADD, OverflowStrategy.WRAPPING, 127u64, 1u64)
        @Expect(addWrapOk, true)
        @Expect(addWrapUnwind, false)

        let (addThrowOk, addThrowUnwind) = RunRangeReachability(ExprKind.TRY_ADD, OverflowStrategy.THROWING, 127u64, 1u64)
        @Expect(addThrowOk, false)
        @Expect(addThrowUnwind, true)
    }

    @TestCase
    func cfgSimplifyDcePreservesShiftAndRuneNumericCastEvenWithNeverOverflow(): Unit {
        let f = OptPackageFixture()
        let runeTy = f.Ty(TypeKind.TYPE_RUNE)
        let int32Ty = f.Ty(TypeKind.TYPE_INT32)
        let uint32Ty = f.Ty(TypeKind.TYPE_UINT32)
        let fn = f.Fn("dceChecks", params: [f.int, f.int, uint32Ty], ret: f.unit)
        let body = fn.body

        let lshift = body.AppendExpr(fn.entry, ExprKind.LSHIFT, [fn.params[0], fn.params[1]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        ArenaSetExprAnnotation(body, lshift, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)

        let rshift = body.AppendExpr(fn.entry, ExprKind.RSHIFT, [fn.params[0], fn.params[1]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        ArenaSetExprAnnotation(body, rshift, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)

        let runeCast = body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, [fn.params[2]],
            result: fn.Value(runeTy), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        ArenaSetExprAnnotation(body, runeCast, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)

        // Positive controls: non-Rune NUMERIC_CAST and DIV with NEVER_OVERFLOW_INFO are still dead.
        let intCast = body.AppendExpr(fn.entry, ExprKind.NUMERIC_CAST, [fn.params[0]],
            result: fn.Value(int32Ty), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        ArenaSetExprAnnotation(body, intCast, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)

        let safeDiv = body.AppendExpr(fn.entry, ExprKind.DIV, [fn.params[0], fn.params[1]],
            result: fn.Value(f.int), payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))])
        ArenaSetExprAnnotation(body, safeDiv, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)

        fn.Exit(fn.entry)
        fn.Verify()
        body.Unfreeze()

        @Expect(ArenaCFGSimplify.RunDCE(body), 2)
        @Expect(body.IsDeleted(lshift), false)
        @Expect(body.IsDeleted(rshift), false)
        @Expect(body.IsDeleted(runeCast), false)
        @Expect(body.IsDeleted(intCast), true)
        @Expect(body.IsDeleted(safeDiv), true)
        fn.Verify()
    }

    private func MakeStdOption(f: OptPackageFixture): (DefId, ChirTypeId) {
        let optTy = f.Nominal("Option", pkgName: "std.core", kind: TypeKind.TYPE_ENUM)
        let optDef = f.types.ReadType(optTy).defId
        var def = f.types.ReadDefinition(optDef)
        def.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM))
        f.types.SetDefinition(optDef, def)
        return (optDef, optTy)
    }

    @TestCase
    func redundantGetOrThrowInvalidatesMutableOnInlineAsmAndStoreElementByName(): Unit {
        // 1) Non-readonly, non-nomem INLINE_ASM must invalidate mutable Option receiver.
        let f1 = OptPackageFixture()
        let (optDef1, optTy1) = MakeStdOption(f1)
        let optRef1 = ArenaOptRef(f1.types, optTy1)
        let getOrThrow1 = f1.Decl("getOrThrow", [optRef1], f1.int, pkgName: "std.core", owner: optDef1)
        let fn1 = f1.Fn("asmInvalidates", params: [optRef1], ret: f1.int)
        let body1 = fn1.body
        let first1 = fn1.Value(f1.int)
        fn1.Apply(fn1.entry, getOrThrow1, args: [fn1.params[0]], result: first1)
        let tpl1 = f1.types.strings.Intern("nop")
        let con1 = f1.types.strings.Intern("~{memory}")
        body1.AppendExpr(fn1.entry, ExprKind.INLINE_ASM, [], result: fn1.Value(f1.unit),
            payload: [UInt64(tpl1), UInt64(con1), INLINE_ASM_FLAG_SIDE_EFFECT])
        let second1 = fn1.Value(f1.int)
        let secondCall1 = fn1.Apply(fn1.entry, getOrThrow1, args: [fn1.params[0]], result: second1)
        fn1.Exit(fn1.entry, args: [second1])
        fn1.Verify()
        body1.Unfreeze()
        @Expect(ArenaRedundantGetOrThrowElimination.Run(body1), 0)
        @Expect(body1.IsDeleted(secondCall1), false)
        fn1.Verify()

        // 2) STORE_ELEMENT_BY_NAME must invalidate mutable Option receiver.
        let f2 = OptPackageFixture()
        let (optDef2, optTy2) = MakeStdOption(f2)
        let optRef2 = ArenaOptRef(f2.types, optTy2)
        let boxTy2 = f2.Nominal("Box", kind: TypeKind.TYPE_CLASS)
        f2.Member(boxTy2, "val", optTy2)
        let boxRef2 = ArenaOptRef(f2.types, boxTy2)
        let getOrThrow2 = f2.Decl("getOrThrow", [optRef2], f2.int, pkgName: "std.core", owner: optDef2)
        let fn2 = f2.Fn("storeByNameInvalidates", params: [optRef2, boxRef2, optTy2], ret: f2.int)
        let body2 = fn2.body
        let first2 = fn2.Value(f2.int)
        fn2.Apply(fn2.entry, getOrThrow2, args: [fn2.params[0]], result: first2)
        let fieldName = f2.types.strings.Intern("val")
        body2.AppendExpr(fn2.entry, ExprKind.STORE_ELEMENT_BY_NAME, [fn2.params[2], fn2.params[1]],
            result: fn2.Value(f2.unit), payload: [body2.StoreIds([fieldName]).Pack()])
        let second2 = fn2.Value(f2.int)
        let secondCall2 = fn2.Apply(fn2.entry, getOrThrow2, args: [fn2.params[0]], result: second2)
        fn2.Exit(fn2.entry, args: [second2])
        fn2.Verify()
        body2.Unfreeze()
        @Expect(ArenaRedundantGetOrThrowElimination.Run(body2), 0)
        @Expect(body2.IsDeleted(secondCall2), false)
        fn2.Verify()

        // 3) Positive control: readonly/nomem INLINE_ASM does NOT block redundant getOrThrow elimination.
        let f3 = OptPackageFixture()
        let (optDef3, optTy3) = MakeStdOption(f3)
        let optRef3 = ArenaOptRef(f3.types, optTy3)
        let getOrThrow3 = f3.Decl("getOrThrow", [optRef3], f3.int, pkgName: "std.core", owner: optDef3)
        let fn3 = f3.Fn("readonlyAsmPreservesFact", params: [optRef3], ret: f3.int)
        let body3 = fn3.body
        let first3 = fn3.Value(f3.int)
        fn3.Apply(fn3.entry, getOrThrow3, args: [fn3.params[0]], result: first3)
        let tpl3 = f3.types.strings.Intern("nop")
        let con3 = f3.types.strings.Intern("")
        body3.AppendExpr(fn3.entry, ExprKind.INLINE_ASM, [], result: fn3.Value(f3.unit),
            payload: [UInt64(tpl3), UInt64(con3), INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_READONLY])
        let second3 = fn3.Value(f3.int)
        let secondCall3 = fn3.Apply(fn3.entry, getOrThrow3, args: [fn3.params[0]], result: second3)
        let exit3 = fn3.Exit(fn3.entry, args: [second3])
        fn3.Verify()
        body3.Unfreeze()
        @Expect(ArenaRedundantGetOrThrowElimination.Run(body3), 1)
        @Expect(body3.IsDeleted(secondCall3), true)
        @Expect(body3.Operand(exit3, 0), first3)
        fn3.Verify()
    }

    @TestCase
    func uselessAllocateFailsClosedOnImportedAndForeignClasses(): Unit {
        let f = OptPackageFixture()
        let objectTy = f.Nominal("Object", pkgName: "std.core", attrs: ArenaAttr(Attribute.IMPORTED))
        let importedCls = f.Nominal("ExtResource", pkgName: "ext.pkg", attrs: ArenaAttr(Attribute.IMPORTED))
        let foreignCls = f.Nominal("ForeignResource", pkgName: "ext.pkg", attrs: ArenaAttr(Attribute.FOREIGN))
        let subOfImported = f.Nominal("LocalSubImported")
        let subOfImportedDef = f.types.ReadType(subOfImported).defId
        var subImpRow = f.types.ReadDefinition(subOfImportedDef)
        subImpRow.superClass = importedCls
        f.types.SetDefinition(subOfImportedDef, subImpRow)

        let subOfForeign = f.Nominal("LocalSubForeign")
        let subOfForeignDef = f.types.ReadType(subOfForeign).defId
        var subForRow = f.types.ReadDefinition(subOfForeignDef)
        subForRow.superClass = foreignCls
        f.types.SetDefinition(subOfForeignDef, subForRow)

        let localOfObject = f.Nominal("LocalPlain")
        let localDef = f.types.ReadType(localOfObject).defId
        var localRow = f.types.ReadDefinition(localDef)
        localRow.superClass = objectTy
        f.types.SetDefinition(localDef, localRow)

        for ((name, ty, shouldEliminate) in [
            ("imported", importedCls, false),
            ("foreign", foreignCls, false),
            ("subImported", subOfImported, false),
            ("subForeign", subOfForeign, false),
            ("localObject", localOfObject, true)
        ]) {
            let fn = f.Fn(name, params: [f.int], ret: f.int)
            let body = fn.body
            let obj = fn.Value(ArenaOptRef(f.types, ty))
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: obj, payload: [UInt64(ty)])
            fn.Exit(fn.entry, args: [fn.params[0]])
            fn.Verify()
            body.Unfreeze()
            let expectedRemoved = if (shouldEliminate) { 1i64 } else { 0i64 }
            let expectedRemaining = if (shouldEliminate) { 0i64 } else { 1i64 }
            @Expect(ArenaUselessAllocateElimination.Run(body), expectedRemoved)
            @Expect(fn.Count(ExprKind.ALLOCATE), expectedRemaining)
            fn.Verify()
        }
    }
}
