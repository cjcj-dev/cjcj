package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.unittest.*
import std.unittest.testmacro.*

private let fixtureName = "arena_codegen_test"

private func FixtureLocation(line: UInt32): DebugLocation {
    return DebugLocation("/fixture/arena_codegen.cj", 1u32, Position(line, 3u32), Position(line, 20u32),
        scopeInfo: ArrayList<Int64>([0, 1]))
}

private func FixtureFunction(builder: CHIRBuilder, name: String, args: ArrayList<Type>): Function {
    let fn = builder.CreateFunction(builder.context.GetFuncTy(args, builder.context.GetUnitTy()),
        name, srcCodeIdentifier: name, packageName: fixtureName)
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.SetDebugLocation(FixtureLocation(1))
    return fn
}

private func FixtureBody(builder: CHIRBuilder, fn: Function): BlockGroup {
    let body = builder.CreateBlockGroup(fn)
    fn.InitBody(body)
    builder.CreateBlock(body)
    return body
}

private func BuildArenaFixture(): (CHIRBuilder, Package, Function, Function) {
    let c = CHIRContext()
    let b = CHIRBuilder(c)
    let pkg = b.CreatePackage(fixtureName)
    let i64 = c.GetInt64Ty()
    let unit = c.GetUnitTy()

    // Closure conversion gives the lifted function ordinary ABI parameters,
    // including the captured values.
    let lifted = FixtureFunction(b, "lifted", ArrayList<Type>([i64]))
    lifted.SetFuncKind(FuncKind.LAMBDA)
    b.CreateParameter(i64, FixtureLocation(2), lifted)
    let liftedEntry = FixtureBody(b, lifted).GetEntryBlock().getOrThrow()
    liftedEntry.AppendTerminator(b.CreateExit(None, liftedEntry))

    let iface = b.CreateClassDef(fixtureName, "Dispatch", isClass: false)
    let ifaceTy = c.GetClassTy(iface, ArrayList<Type>())
    iface.SetType(ifaceTy)
    let receiverTy = c.GetRefTy(ifaceTy)
    let method = FixtureFunction(b, "dispatch", ArrayList<Type>([receiverTy]))
    method.EnableAttr(Attribute.ABSTRACT)
    method.EnableAttr(Attribute.VIRTUAL)
    iface.AddMethod(method)
    method.SetOuterDeclaredOrExtendedDef(iface)
    b.CreateParameter(receiverTy, FixtureLocation(3), method)

    let heapCall = FixtureFunction(b, "heap_method", ArrayList<Type>())
    let localCall = FixtureFunction(b, "local_method", ArrayList<Type>())
    for (alias in [heapCall, localCall]) {
        alias.SetRawMangledName("raw_method")
        alias.EnableAttr(Attribute.IMPORTED)
    }

    let fn = FixtureFunction(b, "mainFixture", ArrayList<Type>([i64, receiverTy]))
    for (specialization in [lifted, fn]) { specialization.SetRawMangledName("raw_definition") }
    let n = b.CreateParameter(i64, FixtureLocation(4), fn)
    let receiver = b.CreateParameter(receiverTy, FixtureLocation(4), fn)
    let body = FixtureBody(b, fn)
    let entry = body.GetEntryBlock().getOrThrow()
    let check = b.CreateBlock(body)
    let call = b.CreateBlock(body)
    let dispatch = b.CreateBlock(body)
    let raise = b.CreateBlock(body)
    let unwind = b.CreateBlock(body)
    let done = b.CreateBlock(body)
    unwind.SetExceptions(ArrayList<ClassType>())

    let dbg = b.CreateDebug(unit, n, "n", entry)
    dbg.SetDebugLocation(FixtureLocation(5))
    entry.AppendNonTerminatorExpression(dbg)
    let one = b.CreateConstant(i64, IntLiteral(i64, 1u64), entry)
    entry.AppendNonTerminatorExpression(one)
    let rhs = one.GetResult().getOrThrow()
    let checked = b.CreateTryBinaryExpression(i64, ExprKind.ADD, n, rhs, check, unwind, entry)
    checked.SetOverflowStrategy(OverflowStrategy.THROWING)
    checked.SetDebugLocation(FixtureLocation(6))
    entry.AppendTerminator(checked)
    let sum = checked.GetResult().getOrThrow()

    let ty = c.GetTupleTy(ArrayList<Type>([i64, i64]))
    check.AppendNonTerminatorExpression(b.CreateTuple(ty, ArrayList<Value>([sum, rhs]), check))
    let record = b.CreateStructDef(fixtureName, "Record")
    record.AddInstanceVar(MemberVarInfo("value", i64))
    let recordTy = c.GetStructTy(record, ArrayList<Type>())
    record.SetType(recordTy)
    check.AppendNonTerminatorExpression(b.CreateTuple(recordTy, ArrayList<Value>([sum]), check))

    let choice = b.CreateEnumDef(fixtureName, "Choice")
    let choiceTy = c.GetEnumTy(choice, ArrayList<Type>())
    choice.SetType(choiceTy)
    choice.AddCtor(EnumCtorInfo("Empty", ArrayList<Type>(), funcType: c.GetFuncTy(ArrayList<Type>(), choiceTy)))
    choice.AddCtor(EnumCtorInfo("Full", ArrayList<Type>([i64]), funcType: c.GetFuncTy(ArrayList<Type>([i64]), choiceTy)))
    let tag = b.CreateConstant(c.GetBoolTy(), BoolLiteral(true), check)
    check.AppendNonTerminatorExpression(tag)
    check.AppendNonTerminatorExpression(b.CreateTuple(choiceTy, ArrayList<Value>([tag.GetResult().getOrThrow(), sum]),
        check))
    check.AppendNonTerminatorExpression(b.CreateIntrinsic(i64,
        IntrisicCallContext(kind: IntrinsicKind.SIZE_OF, instTypeArgs: ArrayList<Type>([i64])), check))
    check.AppendNonTerminatorExpression(b.CreateApply(unit, lifted, FuncCallContext(args: ArrayList<Value>([sum])),
        check))
    check.AppendNonTerminatorExpression(b.CreateApply(unit, heapCall, FuncCallContext(), check))
    check.AppendNonTerminatorExpression(b.CreateApply(unit, localCall, FuncCallContext(), check))
    check.AppendTerminator(b.CreateMultiBranch(sum, done, ArrayList<UInt64>([0, 1, 2]),
        ArrayList<Block>([call, raise, call]), check))
    call.AppendTerminator(b.CreateTryApply(unit, lifted, FuncCallContext(args: ArrayList<Value>([sum])),
        dispatch, unwind, call))
    let invoke = b.CreateTryInvoke(unit, InvokeCallContext(method, receiver,
        FuncCallContext(thisType: Some(receiverTy))), done, unwind, dispatch)
    invoke.SetVirtualMethodOffset(0)
    dispatch.AppendTerminator(invoke)
    raise.AppendTerminator(b.CreateRaiseException(receiver, unwind, raise))
    unwind.AppendTerminator(b.CreateExit(None, unwind))
    done.AppendTerminator(b.CreateExit(None, done))
    return (b, pkg, fn, lifted)
}

private func FixtureModule(b: CHIRBuilder, pkg: Package, arena: Option<ChirArenaPackage>): CGModule {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.enableCompileDebug = true
    options.optimizationLevel = OptimizationLevel.O0
    let diag = DiagnosticEngine()
    let context = CGPkgContext(CHIRData(b.context, pkg), options, false, NoHeapAllocChecker(diag),
        NoWriteBarrierRecChecker(diag), CachedMangleMap(), arenaPackage: arena)
    let part = SubCHIRPackage(1)
    for (fn in pkg.GetGlobalFuncsWithBody()) { part.AddFunction(fn) }
    return CGModule(part, context)
}

@Test
public class ArenaCodeGenTest {
    private func EmitFixture(useArena: Bool): String {
        let (builder, pkg, fn, lifted) = BuildArenaFixture()
        let arena: Option<ChirArenaPackage> = if (useArena) { Some(ChirArenaPackage.BuildFromLegacyPackage(pkg)) } else { None }
        let mod = FixtureModule(builder, pkg, arena)
        try {
            if (useArena) {
                // Leave the definition shells available for linkage, and
                // remove their instructions before entering CodeGen.
                for (item in [lifted, fn]) { builder.context.FreeMemoryInFunc(item.GetBody().getOrThrow()) }
            }
            EmitFunctionIR(mod, lifted)
            EmitFunctionIR(mod, fn)
            mod.FinalizeDebugInfo()
            let llvm = mod.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(llvm)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            return llvm.PrintToString()
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func frozenEmitterMatchesLegacy(): Unit {
        let legacy = EmitFixture(false)
        @Expect(legacy.contains("switch i64"), true)
        @Expect(legacy.contains("llvm.sadd.with.overflow"), true)
        @Expect(legacy.contains("invoke"), true)
        @Expect(legacy.contains("landingpad"), true)
        @Expect(legacy.contains("!DILocation"), true)
        @Expect(legacy.contains("@heap_method"), true)
        @Expect(legacy.contains("@local_method"), true)
        @Expect(EmitFixture(true), legacy)
    }

    private func ObserveBody(arena: ChirArenaPackage, fn: Function): WeakRef<ChirFuncArena> {
        return WeakRef(arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow(), CleanupPolicy.EAGER)
    }

    @TestCase
    public func bodyIsDetachedAndReclaimableWithModuleAlive(): Unit {
        let (builder, pkg, fn, lifted) = BuildArenaFixture()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let id = arena.FindFunctionId(lifted).getOrThrow()
        let mod = FixtureModule(builder, pkg, Some(arena))
        try {
            let observed = ObserveBody(arena, lifted)
            @Assert(arena.HasBody(id))
            EmitFunctionIR(mod, lifted)
            @Expect(arena.HasBody(id), false)
            for (_ in 0..3) { gc(heavy: true) }
            @Expect(observed.value.isNone(), true)
            @Expect(arena.HasBody(arena.FindFunctionId(fn).getOrThrow()), true)
            @Expect(mod.GetLLVMModule().getOrThrow().PrintToString().contains("@lifted"), true)
        } finally {
            mod.Clear()
        }
    }
}
