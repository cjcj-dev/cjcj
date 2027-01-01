package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{CompilerDiagnosticHandler, DiagCategory, SourceManager as BasicSourceManager}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

@Test
class ArenaRuntimeChecksHardeningTest {
    private func MakeSourcesAndLoc(): (BasicSourceManager, DebugLocation) {
        let sources = BasicSourceManager()
        let path = "arena_runtime_checks.cj"
        let file = UInt32(sources.AddSource(path, "constrained()\n"))
        let loc = DebugLocation(path, file, Position(1, 1), Position(1, 14))
        return (sources, loc)
    }

    private func StampLocation(fn: OptFn, loc: DebugLocation): Unit {
        fn.SetLocation(loc)
        var row = fn.types.ReadFunction(fn.id)
        row.propLoc = fn.types.EncodeFunctionLocation(loc)
        fn.types.SetFunction(fn.id, row)
    }

    private func RunHeapChecker(pkg: ChirArenaPackage, sources: BasicSourceManager): ArrayList<String> {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(sources)
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)
        let checker = ArenaNoHeapAllocChecker(diag)
        checker.RunOnPackage(pkg)
        checker.BeginDeferredReports()
        checker.FlushDeferredReports()
        let out = ArrayList<String>()
        for (d in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            out.add(d.errorMessage)
        }
        return out
    }

    private func RunBarrierChecker(pkg: ChirArenaPackage, sources: BasicSourceManager,
        readFn!: Option<FuncId> = None, readExpr!: Option<ExprId> = None): ArrayList<String> {
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(sources)
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)
        let checker = ArenaNoWriteBarrierRecChecker(diag)
        checker.RunOnPackage(pkg)
        checker.BeginDeferredReports()
        if (let Some(fn) <- readFn) {
            checker.CheckReadBarrier(fn, readExpr)
        }
        checker.FlushDeferredReports()
        let out = ArrayList<String>()
        for (d in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            out.add(d.errorMessage)
        }
        return out
    }

    @TestCase
    public func rejectsInterfaceAndVirtualInvokeUnderNoHeapAllocAndNoWriteBarrierRec(): Unit {
        let (sources, loc) = MakeSourcesAndLoc()
        let b = OptIR("runtime_invoke")
        let types = b.types
        let unit = types.GetUnitTy()
        let ifaceDef = b.Nominal(CustomDefKind.TYPE_CLASS, "runtime_invoke", "Doer", source: "Doer", isClass: false)
        let ifaceTy = types.GetClassTy(ifaceDef, [])
        b.SetNominalType(ifaceDef, ifaceTy)
        let refIfaceTy = types.GetRefTy(ifaceTy)

        let methodSig = types.GetFuncTy([refIfaceTy], unit)
        let method = b.Declare(methodSig, "run", srcCodeIdentifier: "run", packageName: "runtime_invoke")
        method.SetOwner(ifaceDef)
        method.EnableAttr(Attribute.ABSTRACT)
        method.EnableAttr(Attribute.VIRTUAL)

        let root = b.Declare(types.GetFuncTy([refIfaceTy], unit), "viaIface", srcCodeIdentifier: "viaIface")
        root.EnableAttr(Attribute.NO_HEAP_ALLOC)
        root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        StampLocation(root, loc)
        let entry = root.Group().Block()
        let receiver = root.Param(0)
        let inv = entry.emit.CreateInvoke(unit,
            ArenaInvokeContext(root.Ref(method), receiver, ArenaCallContext(thisType: Some(refIfaceTy))),
            entry.id)
        entry.Locate(inv, loc)
        entry.Exit()
        b.Finish()

        let heapMsgs = RunHeapChecker(b.pkg, sources)
        @Assert(heapMsgs.size, 1)
        @Expect(heapMsgs[0].contains("NoHeapAlloc"))
        @Expect(heapMsgs[0].contains("contains indirect call 'Invoke'"))

        let barrierMsgs = RunBarrierChecker(b.pkg, sources)
        @Assert(barrierMsgs.size, 1)
        @Expect(barrierMsgs[0].contains("NoWriteBarrierRec"))
        @Expect(barrierMsgs[0].contains("contains indirect call 'Invoke'"))
    }

    @TestCase
    public func rejectsIndirectManagedClosureApplyButAllowsIndirectCFuncApply(): Unit {
        for (isCFunc in [false, true]) {
            let (sources, loc) = MakeSourcesAndLoc()
            let b = OptIR("runtime_indirect")
            let types = b.types
            let i64 = types.GetInt64Ty()
            let fnTy = types.GetFuncTy([i64], i64, isCFunc: isCFunc)
            let root = b.Declare(types.GetFuncTy([fnTy, i64], i64), "callPtr", srcCodeIdentifier: "callPtr")
            root.EnableAttr(Attribute.NO_HEAP_ALLOC)
            root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            StampLocation(root, loc)
            let group = root.Group()
            let fnParam = root.Param(0)
            let argParam = root.Param(1)
            let entry = group.Block()
            let retSlot = entry.Allocate(types.GetRefTy(i64), i64)
            group.ReturnSlot(retSlot)
            let res = entry.emit.CreateApply(i64, fnParam, ArenaCallContext(args: [argParam]), entry.id)
            entry.Locate(res, loc)
            let _ = entry.Store(res, retSlot)
            entry.Exit()
            b.Finish()

            let heapMsgs = RunHeapChecker(b.pkg, sources)
            let barrierMsgs = RunBarrierChecker(b.pkg, sources)
            if (isCFunc) {
                @Expect(heapMsgs.isEmpty(), true)
                @Expect(barrierMsgs.isEmpty(), true)
            } else {
                @Assert(heapMsgs.size, 1)
                @Expect(heapMsgs[0].contains("contains indirect call 'Apply'"))
                @Assert(barrierMsgs.size, 1)
                @Expect(barrierMsgs[0].contains("contains indirect call 'Apply'"))
            }
        }
    }

    @TestCase
    public func enforcesAnnotationsOnExternalManagedCalleesAndAllowsForeignAndStdCoreLeaves(): Unit {
        let (sources, loc) = MakeSourcesAndLoc()
        let b = OptIR("runtime_ext")
        let types = b.types
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)

        let badExt = b.Declare(sig, "opaqueManaged", srcCodeIdentifier: "opaqueManaged", packageName: "other.pkg")
        let goodAnnotated = b.Declare(sig, "annotatedLeaf", srcCodeIdentifier: "annotatedLeaf", packageName: "other.pkg")
        goodAnnotated.EnableAttr(Attribute.NO_HEAP_ALLOC)
        goodAnnotated.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let goodForeign = b.Declare(sig, "c_leaf", srcCodeIdentifier: "c_leaf", packageName: "runtime_ext")
        goodForeign.EnableAttr(Attribute.FOREIGN)
        let goodSizeOf = b.Declare(types.GetFuncTy([], types.GetUInt64Ty()), "_CNat6sizeOfIG_Hv",
            srcCodeIdentifier: "sizeOf", packageName: "std.core")

        let rootGood = b.Declare(sig, "goodCaller", srcCodeIdentifier: "goodCaller")
        rootGood.EnableAttr(Attribute.NO_HEAP_ALLOC)
        rootGood.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        StampLocation(rootGood, loc)
        let goodEntry = rootGood.Group().Block()
        let _ = goodEntry.Apply(unit, goodAnnotated)
        let _ = goodEntry.Apply(unit, goodForeign)
        let _ = goodEntry.Apply(types.GetUInt64Ty(), goodSizeOf)
        goodEntry.Exit()

        let rootBad = b.Declare(sig, "badCaller", srcCodeIdentifier: "badCaller")
        rootBad.EnableAttr(Attribute.NO_HEAP_ALLOC)
        rootBad.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        StampLocation(rootBad, loc)
        let badEntry = rootBad.Group().Block()
        let badCall = badEntry.Apply(unit, badExt)
        badEntry.Locate(badCall, loc)
        badEntry.Exit()
        b.Finish()

        let heapMsgs = RunHeapChecker(b.pkg, sources)
        @Assert(heapMsgs.size, 1)
        @Expect(heapMsgs[0].contains("calls unannotated external function 'opaqueManaged'"))

        let barrierMsgs = RunBarrierChecker(b.pkg, sources)
        @Assert(barrierMsgs.size, 1)
        @Expect(barrierMsgs[0].contains("calls unannotated external function 'opaqueManaged'"))
    }

    @TestCase
    public func nonRecursiveNoWriteBarrierDoesNotRejectExternalCallee(): Unit {
        let (sources, loc) = MakeSourcesAndLoc()
        let b = OptIR("runtime_local_wb")
        let types = b.types
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)
        let extHelper = b.Declare(sig, "writeHelper", srcCodeIdentifier: "writeHelper", packageName: "other.pkg")
        let localRoot = b.Declare(sig, "localScope", srcCodeIdentifier: "localScope")
        localRoot.EnableAttr(Attribute.NO_WRITE_BARRIER)
        StampLocation(localRoot, loc)
        let entry = localRoot.Group().Block()
        let call = entry.Apply(unit, extHelper)
        entry.Locate(call, loc)
        entry.Exit()
        b.Finish()

        // Without direct barrier inside localScope, external callee is permitted under @NoWriteBarrier.
        @Expect(RunBarrierChecker(b.pkg, sources).isEmpty(), true)
        // Direct read barrier inside localScope itself is rejected under @NoWriteBarrier.
        let applyExpr = localRoot.body.ReadBlock(entry.id).firstExpr
        let directRead = RunBarrierChecker(b.pkg, sources, readFn: Some(localRoot.id), readExpr: Some(applyExpr))
        @Assert(directRead.size, 1)
        @Expect(directRead[0].contains("NoWriteBarrier"))
        @Expect(directRead[0].contains("emitted read barrier while lowering 'Apply'"))
    }
}
