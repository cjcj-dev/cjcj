package cjcj::codegen

import cjcj::basic.{Diagnostic, DiagnosticEngine}
import cjcj::chir.{ARENA_INVALID_ID, ARENA_LOCAL, ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, Attribute,
    CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, ChirArenaPackage, DebugLocation, ExprKind, FuncKind, Position}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OutputMode, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaRuntimeCheckEmissionTest {
    private let pkgName = "abi_codegen_test"

    private func Loc(line: UInt32): DebugLocation {
        return DebugLocation("/fixture/abi_codegen.cj", 1u32, Position(line, 3u32), Position(line, 20u32),
            scopeInfo: ArrayList<Int64>([0, 1]))
    }

    private func SetupPkgInit(b: ArenaCGDeclarations): Unit {
        let pkg = b.pkg
        let initFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()),
            "_CGP16abi_codegen_testiiHv", srcCodeIdentifier: "_CGP16abi_codegen_testiiHv", packageName: pkgName)
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.SetDebugLocation(Loc(1))
        let group = CGGroup(initFn)
        let entry = group.Block()
        entry.Exit()
        pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = b.GetClassTy(anyDef, ArrayList<ArenaTypeRef>())
        anyDef.SetType(anyTy)
        pkg.typeArena.SetAnyDef(anyDef.id)
        let ptr = b.GetCPointerTy(b.GetUnitTy())
        let args = ArrayList<ArenaTypeRef>([b.GetRefTy(anyTy), b.GetCPointerTy(b.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(b.GetFuncTy(args, b.GetInt32Ty()), "reportResetFailureV1",
            srcCodeIdentifier: "reportResetFailureV1", packageName: "std.core")
        report.EnableAttr(Attribute.IMPORTED)
    }

    private func RunCheckersAndCodegen(pkg: ChirArenaPackage,
        level!: OptimizationLevel = OptimizationLevel.O0): (Array<Diagnostic>, String) {
        let diag = DiagnosticEngine().ForkForBody()
        let heap = ArenaNoHeapAllocChecker(diag)
        let barrier = ArenaNoWriteBarrierRecChecker(diag)
        heap.RunOnPackage(pkg)
        barrier.RunOnPackage(pkg)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.optimizationLevel = level
        let modules = GenPackageModules(options, false, pkg, heap, barrier)
        try {
            let ir = StringBuilder()
            for (m in modules) {
                @Assert(VerifyModule(m).ok)
                ir.append(m.PrintToString())
            }
            return (diag.TakeBodyEmissions(), ir.toString())
        } finally {
            ClearPackageModules(modules)
        }
    }

    @TestCase
    public func noWriteBarrierRecRejectsHeapFieldReadBarrierAndAllowsLocalStackRefLoad(): Unit {
        // 1. Positive failure: loading a managed reference field from a heap object (`b.child`)
        // emits a ZGC read barrier (`llvm.cj.gcread.ref` / `load ptr addrspace(1)`) and must be rejected.
        let b1 = CGFixture(pkgName)
        SetupPkgInit(b1)
        let nodeDef = b1.CreateClassDef(pkgName, "Node")
        b1.pkg.definitions.add(nodeDef.id)
        let nodeTy = b1.GetClassTy(nodeDef, ArrayList<ArenaTypeRef>())
        nodeDef.SetType(nodeTy)
        let nodeRefTy = b1.GetRefTy(nodeTy)
        nodeDef.AddField("child", nodeRefTy)

        let badFn = b1.CreateFunction(b1.GetFuncTy(ArrayList<ArenaTypeRef>([nodeRefTy]), b1.GetUnitTy()),
            "readHeapField", srcCodeIdentifier: "readHeapField", packageName: pkgName)
        badFn.SetDebugLocation(Loc(10))
        badFn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let param = badFn.Param(nodeRefTy, Loc(10))
        let g1 = CGGroup(badFn)
        let e1 = g1.Block()
        let slotPtr = e1.GetElementRef(b1.GetRefTy(nodeRefTy), param, ArrayList<UInt64>([0u64]))
        slotPtr.SetDebugLocation(Loc(11))
        let loadExpr = e1.Load(nodeRefTy, slotPtr)
        loadExpr.SetDebugLocation(Loc(12))
        e1.Exit()

        let (badReports, _) = RunCheckersAndCodegen(FrozenPackage(b1.pkg))
        @Assert(badReports.size, 1)
        @Expect(badReports[0].errorMessage.contains("NoWriteBarrierRec"))
        @Expect(badReports[0].errorMessage.contains("emitted read barrier while lowering 'Load'"))

        // 2. Negative control: reading a local reference parameter from a stack alloca (AS0) emits NO GC barrier.
        let b2 = CGFixture(pkgName)
        SetupPkgInit(b2)
        let itemDef = b2.CreateClassDef(pkgName, "Item")
        b2.pkg.definitions.add(itemDef.id)
        let itemTy = b2.GetClassTy(itemDef, ArrayList<ArenaTypeRef>())
        itemDef.SetType(itemTy)
        let itemRefTy = b2.GetRefTy(itemTy)

        let cleanFn = b2.CreateFunction(b2.GetFuncTy(ArrayList<ArenaTypeRef>([itemRefTy]), b2.GetUnitTy()),
            "readLocalStackSlot", srcCodeIdentifier: "readLocalStackSlot", packageName: pkgName)
        cleanFn.SetDebugLocation(Loc(20))
        cleanFn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let p2 = cleanFn.Param(itemRefTy, Loc(20))
        let g2 = CGGroup(cleanFn)
        let e2 = g2.Block()
        let _ = e2.Debug(b2.GetUnitTy(), p2, "p2")
        e2.Exit()

        let (cleanReports, _) = RunCheckersAndCodegen(FrozenPackage(b2.pkg))
        @Expect(cleanReports.isEmpty(), true)
    }

    @TestCase
    public func noHeapAllocRejectsThrowingOverflowAndAllowsWrappingOrProvenNonOverflow(): Unit {
        for (mode in ["throwing", "wrapping", "proven"]) {
            let b = CGFixture(pkgName)
            SetupPkgInit(b)
            let u64 = b.GetUInt64Ty()
            let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([u64]), b.GetUnitTy()),
                "arith_" + mode, srcCodeIdentifier: "arith_" + mode, packageName: pkgName)
            fn.SetDebugLocation(Loc(30))
            fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
            let v = fn.Param(u64, Loc(30))
            let g = CGGroup(fn)
            let entry = g.Block()
            let one = entry.Constant(u64, 1u64)
            let strategy = if (mode == "wrapping") { OverflowStrategy.WRAPPING } else { OverflowStrategy.THROWING }
            let sum = entry.Binary(ExprKind.ADD, u64, v, one, overflowStrategy: strategy)
            sum.SetDebugLocation(Loc(31))
            if (mode == "proven") {
                sum.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)
            }
            entry.Exit()

            let (reports, _) = RunCheckersAndCodegen(FrozenPackage(b.pkg))
            if (mode == "throwing") {
                @Assert(reports.size, 1)
                @Expect(reports[0].errorMessage.contains("NoHeapAlloc"))
                @Expect(reports[0].errorMessage.contains("rt$CreateOverflowException_msg"))
            } else {
                @Expect(reports.isEmpty(), true)
            }
        }
    }

    @TestCase
    public func smallIntegerPowersUseBoundedMultiplyChains(): Unit {
        let b = CGFixture(pkgName)
        SetupPkgInit(b)
        let i64 = b.GetInt64Ty()
        let u64 = b.GetUInt64Ty()
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([i64, u64]), b.GetUnitTy()),
            "powers", srcCodeIdentifier: "powers", packageName: pkgName)
        fn.SetDebugLocation(Loc(40))
        let x = fn.Param(i64, Loc(40))
        let n = fn.Param(u64, Loc(40))
        let entry = CGGroup(fn).Block()
        let cube = entry.Constant(u64, 3u64)
        let eight = entry.Constant(u64, 8u64)
        let nine = entry.Constant(u64, 9u64)
        entry.Binary(ExprKind.EXP, i64, x, cube, overflowStrategy: OverflowStrategy.THROWING)
        entry.Binary(ExprKind.EXP, i64, x, eight, overflowStrategy: OverflowStrategy.WRAPPING)
        entry.Binary(ExprKind.EXP, i64, x, nine, overflowStrategy: OverflowStrategy.WRAPPING)
        entry.Binary(ExprKind.EXP, i64, x, n, overflowStrategy: OverflowStrategy.THROWING)
        entry.Exit()

        let (_, ir) = RunCheckersAndCodegen(FrozenPackage(b.pkg))
        let body = ir.split("@powers(")[1].split("\n}")[0]
        let expanded = body.split("call i64 @fastPower_")[0]
        @Expect(expanded.split("@llvm.smul.with.overflow.i64(").size - 1, 2)
        @Expect(expanded.contains("or i1"))
        @Expect(expanded.split("mul i64 ").size - 1, 3)
        @Expect(!expanded.contains("pow.check.param"))
        @Expect(body.split("call i64 @fastPower_").size - 1, 1)
        @Expect(body.contains("pow.check.param"))
    }

    @TestCase
    public func constantNonZeroDivisorSizeOfAndMaskedShiftOmitArithmeticExceptionAtO0AndO2(): Unit {
        for (level in [OptimizationLevel.O0, OptimizationLevel.O2]) {
            let b = CGFixture(pkgName)
            SetupPkgInit(b)
            let u64 = b.GetUInt64Ty()
            let blkDef = b.CreateStructDef(pkgName, "CjwBlock")
            b.pkg.definitions.add(blkDef.id)
            let blkTy = b.GetStructTy(blkDef, ArrayList<ArenaTypeRef>())
            blkDef.SetType(blkTy)
            blkDef.AddField("a", u64)
            blkDef.AddField("b", u64)
            blkDef.AddField("c", u64)

            let sizeOfFn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), u64), "_CNat6sizeOfIG_Hv",
                srcCodeIdentifier: "sizeOf", packageName: "std.core")
            sizeOfFn.EnableAttr(Attribute.IMPORTED)

            let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([u64, u64]), b.GetUnitTy()),
                "divAndShift", srcCodeIdentifier: "divAndShift", packageName: pkgName)
            fn.SetDebugLocation(Loc(40))
            fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
            let x = fn.Param(u64, Loc(40))
            let g = fn.Param(u64, Loc(40))
            let grp = CGGroup(fn)
            let entry = grp.Block()
            let twelve = entry.Constant(u64, 12u64)
            let _ = entry.Binary(ExprKind.DIV, u64, x, twelve, overflowStrategy: OverflowStrategy.WRAPPING)
            let _ = entry.Binary(ExprKind.MOD, u64, x, twelve, overflowStrategy: OverflowStrategy.THROWING)

            // Apply std.core.sizeOf<CjwBlock>() directly (as emitted at -O0 without inlining).
            let sizeVal = grp.body.CreateValue(ARENA_LOCAL, u64.id)
            let sizeExpr = grp.body.AppendExpr(entry.id, ExprKind.APPLY, [entry.Symbol(sizeOfFn).value],
                result: sizeVal, payload: [grp.body.StoreTypeIds([blkTy.id]).Pack(), UInt64(ARENA_INVALID_ID), 0u64])
            let sizeCall = CGOperand(grp.body, sizeVal, expr: sizeExpr)
            let _ = entry.Binary(ExprKind.DIV, u64, x, sizeCall, overflowStrategy: OverflowStrategy.WRAPPING)

            // Masked shift `x >> (g & 63u64)`.
            let mask63 = entry.Constant(u64, 63u64)
            let masked = entry.Binary(ExprKind.BITAND, u64, g, mask63)
            let _ = entry.Binary(ExprKind.RSHIFT, u64, x, masked)
            entry.Exit()

            let (reports, ir) = RunCheckersAndCodegen(FrozenPackage(b.pkg), level: level)
            @Expect(reports.isEmpty(), true)
            @Expect(ir.contains("CreateArithmeticException_msg"), false)
            @Expect(ir.contains("divisorIs0"), false)
            @Expect(ir.contains("_CNat6sizeOfIG_Hv"), false)
            @Expect(ir.contains("udiv i64"), true)
            @Expect(ir.contains("24"), true)
        }
    }
}
