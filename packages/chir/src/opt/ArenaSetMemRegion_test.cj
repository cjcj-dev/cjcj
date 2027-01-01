package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaSetMemRegionTest {
    private func HasRegion(body: ChirFuncArena): Bool {
        for (block in ArenaGroupBlocks(body, body.RootGroup())) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.START_REGION) { return true }
                expr = body.ReadLink(expr).next
            }
        }
        return false
    }

    private func RunApplyCall(build: (OptIR) -> (ChirTypeId, ChirTypeId, Array<ChirTypeId>)): Bool {
        let ir = OptIR("region_test")
        let (declared, actual, generics) = build(ir)
        let i64 = ir.types.GetInt64Ty()
        let callee = ir.Declare(ir.types.GetFuncTy([declared], i64), "callee", generics: generics)
        let caller = ir.Declare(ir.types.GetFuncTy([actual], i64), "caller")
        let entry = caller.Group().Block()
        entry.Apply(i64, callee, args: [caller.Param(0)])
        entry.Exit()
        let pkg = ir.Finish()
        ArenaSetMemRegion().RunOnPackage(pkg)
        return HasRegion(caller.body)
    }

    private func RunInvokeCall(kind: ExprKind, methodHasReceiver: Bool,
        build: (OptIR) -> (ChirTypeId, ChirTypeId, ChirTypeId, Array<ChirTypeId>)): Bool {
        let ir = OptIR("region_invoke")
        let (receiverTy, declaredParam, actualArg, generics) = build(ir)
        let i64 = ir.types.GetInt64Ty()
        let sigParams = if (methodHasReceiver) { [receiverTy, declaredParam] } else { [declaredParam] }
        let method = ir.Declare(ir.types.GetFuncTy(sigParams, i64), "method", generics: generics)
        let caller = ir.Declare(ir.types.GetFuncTy([receiverTy, actualArg], i64), "caller")
        let group = caller.Group()
        let entry = group.Block()
        let ctx = ArenaInvokeContext(caller.Ref(method), caller.Param(0), ArenaCallContext(args: [caller.Param(1)]))
        match (kind) {
            case ExprKind.INVOKE =>
                entry.emit.CreateInvoke(i64, ctx, entry.id)
                entry.Exit()
            case ExprKind.INVOKESTATIC =>
                entry.emit.CreateInvokeStatic(i64, ctx, entry.id)
                entry.Exit()
            case ExprKind.TRY_INVOKESTATIC =>
                let ok = group.Block()
                let err = group.Block()
                entry.emit.CreateTryInvokeStatic(i64, ctx, ok.id, err.id, entry.id)
                ok.Exit()
                err.Exit()
            case _ => throw IllegalArgumentException("unsupported kind")
        }
        let pkg = ir.Finish()
        ArenaSetMemRegion().RunOnPackage(pkg)
        return HasRegion(caller.body)
    }

    @TestCase
    func hasGenericValueLayoutMatchesCodegenSizeRules(): Unit {
        let types = ChirTypeArena()
        let t = types.InternGenericType("T", "T")
        let i64 = types.GetInt64Ty()
        let enumDef = types.ReserveDefinition(DefSlot())
        let structDef = types.ReserveDefinition(DefSlot())
        let classDef = types.ReserveDefinition(DefSlot())
        var ifaceRow = DefSlot()
        ifaceRow.isInterface = true
        let ifaceDef = types.ReserveDefinition(ifaceRow)

        let optT = types.GetEnumTy(enumDef, [t])
        let wrapT = types.GetStructTy(structDef, [t])
        let tupT = types.GetTupleTy([t, i64])
        let varrT = types.GetVArrayTy(t, 4)
        let classT = types.GetClassTy(classDef, [t])
        let classRefT = types.GetRefTy(classT)
        let ifaceT = types.GetClassTy(ifaceDef, [t])
        let rawArrT = types.GetRawArrayTy(t, 1)
        let funcT = types.GetFuncTy([t], i64)
        let cptrT = types.GetCPointerTy(t)

        @Expect(ArenaHasGenericValueLayout(types, t), true)
        @Expect(ArenaHasGenericValueLayout(types, optT), true)
        @Expect(ArenaHasGenericValueLayout(types, wrapT), true)
        @Expect(ArenaHasGenericValueLayout(types, tupT), true)
        @Expect(ArenaHasGenericValueLayout(types, varrT), true)
        @Expect(ArenaHasGenericValueLayout(types, types.GetEnumTy(enumDef, [wrapT])), true)
        @Expect(ArenaHasGenericValueLayout(types, types.GetEnumTy(enumDef, [varrT])), true)
        @Expect(ArenaHasGenericValueLayout(types, types.GetTupleTy([optT, i64])), true)

        @Expect(ArenaHasGenericValueLayout(types, classT), false)
        @Expect(ArenaHasGenericValueLayout(types, ifaceT), false)
        @Expect(ArenaHasGenericValueLayout(types, rawArrT), false)
        @Expect(ArenaHasGenericValueLayout(types, funcT), false)
        @Expect(ArenaHasGenericValueLayout(types, cptrT), false)
        @Expect(ArenaHasGenericValueLayout(types, types.GetEnumTy(enumDef, [classRefT])), false)
        @Expect(ArenaHasGenericValueLayout(types, types.GetTupleTy([classRefT, i64])), false)
        @Expect(ArenaHasGenericValueLayout(types, types.GetEnumTy(enumDef, [i64])), false)
        @Expect(ArenaHasGenericValueLayout(types, types.GetStructTy(structDef, [i64])), false)
        @Expect(ArenaHasGenericValueLayout(types, i64), false)
        @Expect(ArenaHasGenericValueLayout(types, ARENA_INVALID_ID), false)
    }

    @TestCase
    func invokeStaticBoxesLocalArgumentUsesOffsetTwo(): Unit {
        // INVOKESTATIC: operand 1 is RTTI, operand 2 is signature param 0 (`T @local?`).
        let runStatic = { kind: ExprKind, rttiNonCopy: Bool, argNonCopy: Bool =>
            RunInvokeCall(kind, false, { ir =>
                let tp = ir.types.InternGenericType("T", "T")
                let i64 = ir.types.GetInt64Ty()
                let enumDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Opt")
                let nonCopy = ir.types.GetEnumTy(enumDef, [i64])
                let rtti = if (rttiNonCopy) { nonCopy } else { ir.types.GetUInt8Ty() }
                let arg = if (argNonCopy) { nonCopy } else { i64 }
                (rtti, ir.types.WithModal(tp, 1), arg, [tp])
            })
        }
        @Expect(runStatic(ExprKind.INVOKESTATIC, false, true), true)
        @Expect(runStatic(ExprKind.TRY_INVOKESTATIC, false, true), true)
        @Expect(runStatic(ExprKind.INVOKESTATIC, false, false), false)
        // Operand 1 being non-Copyable must NOT fool INVOKESTATIC when actual arg (operand 2) is Copyable.
        @Expect(runStatic(ExprKind.INVOKESTATIC, true, false), false)

        // INVOKE keeps offset 1: operand 1 is `this` (param 0), operand 2 is param 1 (`T @local?`).
        @Expect(RunInvokeCall(ExprKind.INVOKE, true, { ir =>
            let tp = ir.types.InternGenericType("T", "T")
            let clsDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "p", "C")
            let clsRef = ir.types.GetRefTy(ir.types.GetClassTy(clsDef, []))
            let enumDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Opt")
            let optI64 = ir.types.GetEnumTy(enumDef, [ir.types.GetInt64Ty()])
            (clsRef, ir.types.WithModal(tp, 1), optI64, [tp])
        }), true)
        @Expect(RunInvokeCall(ExprKind.INVOKE, true, { ir =>
            let tp = ir.types.InternGenericType("T", "T")
            let clsDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "p", "C")
            let clsRef = ir.types.GetRefTy(ir.types.GetClassTy(clsDef, []))
            (clsRef, ir.types.WithModal(tp, 1), ir.types.GetInt64Ty(), [tp])
        }), false)
    }

    @TestCase
    func genericLocalTupleNeedsBackingRegion(): Unit {
        let ir = OptIR("region_tuple")
        let t = ir.types.InternGenericType("T", "T")
        let pair = ir.types.WithModal(ir.types.GetTupleTy([t, t]), 1)
        let caller = ir.Declare(ir.types.GetFuncTy([t], ir.types.GetUnitTy()), "caller")
        let entry = caller.Group().Block()
        entry.emit.CreateTuple(pair, [caller.Param(0), caller.Param(0)], entry.id)
        entry.Exit()
        ArenaSetMemRegion().RunOnPackage(ir.Finish())
        @Expect(HasRegion(caller.body))
    }

    @TestCase
    func genericAggregateHalfLocalParamOpensRegion(): Unit {
        // Option<T> @local? passed Option<Int64>
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let optDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Option")
            let declared = ir.types.WithModal(ir.types.GetEnumTy(optDef, [t]), 1)
            let actual = ir.types.GetEnumTy(optDef, [ir.types.GetInt64Ty()])
            (declared, actual, [t])
        }), true)

        // Wrap<T> @local? (struct) passed Wrap<Int64>
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let wrapDef = ir.Nominal(CustomDefKind.TYPE_STRUCT, "p", "Wrap")
            let declared = ir.types.WithModal(ir.types.GetStructTy(wrapDef, [t]), 1)
            let actual = ir.types.GetStructTy(wrapDef, [ir.types.GetInt64Ty()])
            (declared, actual, [t])
        }), true)

        // (T, S) @local? (tuple) passed (Int64, S)
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let sDef = ir.Nominal(CustomDefKind.TYPE_STRUCT, "p", "NonCopy")
            let sTy = ir.types.GetStructTy(sDef, [])
            let declared = ir.types.WithModal(ir.types.GetTupleTy([t, sTy]), 1)
            let actual = ir.types.GetTupleTy([ir.types.GetInt64Ty(), sTy])
            (declared, actual, [t])
        }), true)

        // Option<VArray<T, $4>> @local? passed Option<VArray<Int64, $4>>
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let optDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Option")
            let declared = ir.types.WithModal(ir.types.GetEnumTy(optDef, [ir.types.GetVArrayTy(t, 4)]), 1)
            let actual = ir.types.GetEnumTy(optDef, [ir.types.GetVArrayTy(ir.types.GetInt64Ty(), 4)])
            (declared, actual, [t])
        }), true)

        // Class Ref<Box<T> @local?> has known pointer size and must NOT open a region.
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let boxDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "p", "Box")
            let declared = ir.types.GetRefTy(ir.types.WithModal(ir.types.GetClassTy(boxDef, [t]), 1))
            let actual = ir.types.GetRefTy(ir.types.GetClassTy(boxDef, [ir.types.GetInt64Ty()]))
            (declared, actual, [t])
        }), false)

        // Concrete Option<Int64> @local? has known size and must NOT open a region.
        @Expect(RunApplyCall({ ir =>
            let optDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Option")
            let concrete = ir.types.GetEnumTy(optDef, [ir.types.GetInt64Ty()])
            (ir.types.WithModal(concrete, 1), concrete, [])
        }), false)
    }

    @TestCase
    func refToValueTypeBoxesLocalArgument(): Unit {
        // Ref<Struct> passed to T @local? opens a region.
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let sDef = ir.Nominal(CustomDefKind.TYPE_STRUCT, "p", "NonCopy")
            let declared = ir.types.WithModal(t, 1)
            let actual = ir.types.GetRefTy(ir.types.GetStructTy(sDef, []))
            (declared, actual, [t])
        }), true)

        // Ref<Option<Int64>> passed to Option<T> @local? opens a region.
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let optDef = ir.Nominal(CustomDefKind.TYPE_ENUM, "p", "Option")
            let declared = ir.types.WithModal(ir.types.GetEnumTy(optDef, [t]), 1)
            let actual = ir.types.GetRefTy(ir.types.GetEnumTy(optDef, [ir.types.GetInt64Ty()]))
            (declared, actual, [t])
        }), true)

        // Ref<Int64> (Copyable) passed to T @local? does NOT open a region.
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let declared = ir.types.WithModal(t, 1)
            let actual = ir.types.GetRefTy(ir.types.GetInt64Ty())
            (declared, actual, [t])
        }), false)

        // Ref<Class> passed to T @local? does NOT open a region.
        @Expect(RunApplyCall({ ir =>
            let t = ir.types.InternGenericType("T", "T")
            let cDef = ir.Nominal(CustomDefKind.TYPE_CLASS, "p", "Obj")
            let declared = ir.types.WithModal(t, 1)
            let actual = ir.types.GetRefTy(ir.types.GetClassTy(cDef, []))
            (declared, actual, [t])
        }), false)
    }

    @TestCase
    func boxOfNothingNeedsNoRegion(): Unit {
        func boxNeedsRegion(operandTy: (OptIR) -> ChirTypeId): Bool {
            let ir = OptIR("region_box")
            let i64 = ir.types.GetInt64Ty()
            let target = ir.types.GetClassTy(ir.Nominal(CustomDefKind.TYPE_CLASS, "p", "I"), [])
            let boxTy = ir.types.GetRefTy(ir.types.WithModal(target, 1))
            let caller = ir.Declare(ir.types.GetFuncTy([operandTy(ir)], i64), "caller")
            let entry = caller.Group().Block()
            let _ = entry.emit.CreateBox(boxTy, caller.Param(0), entry.id)
            entry.Exit()
            let pkg = ir.Finish()
            ArenaSetMemRegion().RunOnPackage(pkg)
            return HasRegion(caller.body)
        }
        @Expect(boxNeedsRegion({ ir => ir.types.GetInt64Ty() }), true)
        @Expect(boxNeedsRegion({ ir => ir.types.GetNothingTy() }), false)
    }
}
