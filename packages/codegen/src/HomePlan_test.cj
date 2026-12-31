package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, Attribute}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private let HOME_PACKAGE = "home_plan"

// One function under test plus external producers of a five-word tuple.
private class HomeFixture {
    let c = CGFixture(HOME_PACKAGE)
    let i64: ArenaTypeRef
    let big: ArenaTypeRef
    let make: ArenaFunction

    init(managed!: Bool = false) {
        i64 = c.GetInt64Ty()
        let first = if (managed) {
            let node = c.CreateClassDef(HOME_PACKAGE, "Node")
            let nodeTy = c.GetClassTy(node, ArrayList<ArenaTypeRef>())
            node.SetType(nodeTy)
            c.pkg.definitions.add(node.id)
            c.GetRefTy(nodeTy)
        } else {
            i64
        }
        big = c.GetTupleTy(ArrayList<ArenaTypeRef>([first, i64, i64, i64, i64]))
        make = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([i64]), big), "make", srcCodeIdentifier: "make",
            packageName: HOME_PACKAGE)
        make.EnableAttr(Attribute.IMPORTED)
    }

    func Function(name: String, params: Array<ArenaTypeRef>, result: ArenaTypeRef): ArenaFunction {
        c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(params), result), name, srcCodeIdentifier: name,
            packageName: HOME_PACKAGE)
    }

    func Local(block: CGBlock, ty: ArenaTypeRef): CGOperand { block.Allocate(c.GetRefTy(ty), ty) }

    func Return(block: CGBlock, ty: ArenaTypeRef): CGOperand {
        let slot = Local(block, ty)
        slot.ReturnSlot()
        slot
    }

    func Emit(fn: ArenaFunction, level!: OptimizationLevel = OptimizationLevel.O2): String {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = level
        let arena = FrozenPackage(c.pkg)
        let part = SubCHIRPackage(1)
        part.AddFunction(fn)
        let mod = CGModule(part, TestCodeGenContext(arena, options, false, DiagnosticEngine()))
        try {
            EmitFunctionIR(mod, fn)
            let llvm = mod.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(llvm)
            @Expect(verified.message, "")
            @Assert(verified.ok)
            let ir = llvm.PrintToString()
            let start = ir.indexOf("define ").getOrThrow()
            return ir[start..(ir.indexOf("\n}", start).getOrThrow())]
        } finally {
            mod.Clear()
        }
    }
}

private func Count(ir: String, text: String): Int64 { ir.split(text).size - 1 }
private func Allocas(ir: String): Int64 { Count(ir, " = alloca ") }
// Copies are either leaf loads or the reference-free aggregate intrinsic.
private func Copies(ir: String): Int64 {
    Count(ir, "call void @llvm.cj.copy.no.ref.struct") + Count(ir, "call void @llvm.memcpy") + Count(ir, " = load i64")
}

@Test
public class HomePlanTest {
    private func Nested(f: HomeFixture): ArenaFunction {
        let pair = f.c.GetTupleTy(ArrayList<ArenaTypeRef>([f.big, f.i64]))
        let whole = f.c.GetTupleTy(ArrayList<ArenaTypeRef>([pair, f.big]))
        let fn = f.Function("nested", [f.i64], whole)
        let x = fn.Param(f.i64, FixtureLocation(1))
        let entry = FixtureBody(fn).Entry()
        let ret = f.Return(entry, whole)
        let left = entry.Apply(f.big, f.make, args: [x])
        let inner = entry.Tuple(pair, [left, x])
        let right = entry.Apply(f.big, f.make, args: [x])
        entry.Store(entry.Tuple(whole, [inner, right]), ret)
        entry.Exit()
        fn
    }

    @TestCase
    public func nestedFieldsAndReturnUseTheSretArgument(): Unit {
        let baselineFixture = HomeFixture()
        let baseline = baselineFixture.Emit(Nested(baselineFixture), level: OptimizationLevel.O0)
        let f = HomeFixture()
        let ir = f.Emit(Nested(f))
        @Expect(Allocas(baseline), 4)
        @Expect(Copies(baseline) > 0)
        @Expect(Allocas(ir), 0)
        @Expect(Copies(ir), 0)
        @Expect(Count(ir, "call void @"), 2)
    }

    @TestCase
    public func bothBranchesConstructTheReturnedLocalInPlace(): Unit {
        let f = HomeFixture()
        let fn = f.Function("branches", [f.i64], f.big)
        let x = fn.Param(f.i64, FixtureLocation(1))
        let group = FixtureBody(fn)
        let entry = group.Entry()
        let (left, right, done) = (group.Block(), group.Block(), group.Block())
        let ret = f.Return(entry, f.big)
        let local = f.Local(entry, f.big)
        entry.MultiBranch(x, left, [1], [right])
        left.Store(left.Apply(f.big, f.make, args: [x]), local)
        left.Jump(done)
        right.Store(right.Apply(f.big, f.make, args: [x]), local)
        right.Jump(done)
        done.Store(done.Load(f.big, local), ret)
        done.Exit()
        let ir = f.Emit(fn)
        @Expect(Allocas(ir), 0)
        @Expect(Copies(ir), 0)
    }

    // Two uses force a temporary. The instantiated tuple is reference-free,
    // but the generic ABI passes a slot containing the managed result box.
    @TestCase
    public func genericSretKeepsItsInitializedBox(): Unit {
        let f = HomeFixture()
        let t = f.c.GetGenericTy("T")
        let make = f.Function("makeGeneric", [], t)
        make.AddGenericTypeParam(t)
        make.EnableAttr(Attribute.IMPORTED)
        let fn = f.Function("generic_sret", [], f.big)
        let entry = FixtureBody(fn).Entry()
        let ret = f.Return(entry, f.big)
        let local = f.Local(entry, f.big)
        let value = entry.Apply(f.big, make)
        let types = value.body.StoreTypeIds([f.big.id])
        value.body.SetExprPayload(value.id, [types.Pack(), UInt64(ARENA_INVALID_ID), 0u64])
        entry.Store(value, local)
        entry.Store(value, ret)
        entry.Exit()
        let ir = f.Emit(fn)
        @Assert(ir.contains("%sret.generic = call ptr addrspace(1) @llvm.cj.alloca.generic("))
        @Assert(ir.contains("store ptr addrspace(1) %sret.generic, ptr %call.sret,"))
        @Expect(!ir.contains("@llvm.lifetime.start.p0(ptr %call.sret)"))
        @Expect(!ir.contains("@llvm.lifetime.end.p0(ptr %call.sret)"))
    }

    // The old value is copied before the call that may overwrite the local.
    @TestCase
    public func destinationReadBeforeStoreKeepsATemporary(): Unit {
        let f = HomeFixture()
        let fn = f.Function("read_between", [f.i64], f.big)
        let x = fn.Param(f.i64, FixtureLocation(1))
        let entry = FixtureBody(fn).Entry()
        let ret = f.Return(entry, f.big)
        let local = f.Local(entry, f.big)
        entry.Store(entry.Apply(f.big, f.make, args: [x]), local)
        let next = entry.Apply(f.big, f.make, args: [x])
        let old = entry.Load(f.big, local)
        entry.Store(next, local)
        entry.Store(old, ret)
        entry.Exit()
        let ir = f.Emit(fn)
        // `next` keeps a temporary and `old` keeps a snapshot.
        @Expect(Allocas(ir) >= 3)
        @Expect(Copies(ir) >= 3)
        let start = ir.indexOf("@llvm.lifetime.start.p0(ptr %call.sret)").getOrThrow()
        let call = ir.indexOf("call void @make(", start).getOrThrow()
        let endMarker = "@llvm.lifetime.end.p0(ptr %call.sret)"
        let end = ir.indexOf(endMarker, call).getOrThrow()
        @Expect(Count(ir[..start], "%call.sret"), 1) // Only the alloca precedes the start.
        @Expect(Copies(ir[call..end]) > 0)
        @Expect(!ir[(end + endMarker.size)..].contains("%call.sret"))
        @Expect(Count(ir, "llvm.lifetime.end"), Count(ir, "llvm.lifetime.start"))
    }

    // A call that receives the destination's address may read it.
    @TestCase
    public func escapedDestinationKeepsATemporary(): Unit {
        let f = HomeFixture()
        let bigRef = f.c.GetRefTy(f.big)
        let update = f.Function("update", [bigRef], f.big)
        update.EnableAttr(Attribute.IMPORTED)
        let fn = f.Function("escaped", [f.i64], f.i64)
        let x = fn.Param(f.i64, FixtureLocation(1))
        let entry = FixtureBody(fn).Entry()
        let ret = f.Return(entry, f.i64)
        let local = f.Local(entry, f.big)
        entry.Store(entry.Apply(f.big, update, args: [local]), local)
        entry.Store(x, ret)
        entry.Exit()
        let ir = f.Emit(fn)
        @Expect(ir.contains("%call.sret"))
        @Expect(Copies(ir) >= 1)
    }

    // Swapping fields reads the snapshot, never the partially written local.
    @TestCase
    public func selfReferentialUpdateReadsASnapshot(): Unit {
        let f = HomeFixture()
        let pair = f.c.GetTupleTy(ArrayList<ArenaTypeRef>([f.big, f.big]))
        let source = f.Function("source", [], pair)
        source.EnableAttr(Attribute.IMPORTED)
        let fn = f.Function("swap", [], pair)
        let entry = FixtureBody(fn).Entry()
        let ret = f.Return(entry, pair)
        let local = f.Local(entry, pair)
        entry.Store(entry.Apply(pair, source), local)
        let old = entry.Load(pair, local)
        let first = entry.Field(f.big, old, 0)
        let second = entry.Field(f.big, old, 1)
        entry.Store(entry.Tuple(pair, [second, first]), local)
        entry.Store(entry.Load(pair, local), ret)
        entry.Exit()
        let ir = f.Emit(fn)
        // The local is the sret argument. The snapshot and the two aggregate field loads own slots.
        @Expect(Allocas(ir), 3)
        @Expect(Copies(ir) >= 1)
    }

    @TestCase
    public func referenceBearingAggregatesKeepTheirSlots(): Unit {
        let f = HomeFixture(managed: true)
        let ir = f.Emit(Nested(f))
        @Expect(Allocas(ir), 4)
        @Expect(!ir.contains("%home"))
        @Expect(!ir.contains("llvm.lifetime"))
        @Expect(Count(ir, "llvm.cj.memset") >= 4 || Count(ir, "zeroinitializer") >= 4)
    }

    // A handler can observe the destination, so a throwing call never writes it.
    @TestCase
    public func tryApplyKeepsATemporary(): Unit {
        let f = HomeFixture()
        let fn = f.Function("handled", [f.i64], f.big)
        let x = fn.Param(f.i64, FixtureLocation(1))
        let group = FixtureBody(fn)
        let entry = group.Entry()
        let (normal, unwind) = (group.Block(), group.Block())
        unwind.LandingPad()
        let ret = f.Return(entry, f.big)
        entry.Store(entry.Apply(f.big, f.make, args: [x]), ret)
        let value = entry.TryApply(f.big, f.make, [x], normal, unwind)
        normal.Store(value, ret)
        normal.Exit()
        unwind.Exit()
        let ir = f.Emit(fn)
        let invoke = ir[(ir.indexOf("invoke ").getOrThrow())..]
        @Expect(invoke[0..(invoke.indexOf("\n").getOrThrow())].contains("%call.sret"))
    }
}
