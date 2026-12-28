package cjcj::codegen

import cjcj::basic.{Diagnostic, DiagnosticEngine}
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.{ARENA_INVALID_ID, ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, Attribute,
    CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, CHIRMode, ChirArenaPackage,
    ChirFuncArena, CLOSURE_ADAPTER_FACTORY, CLOSURE_ADAPTER_SLOW_WRAPPER, DebugLocation, DefId, ExprKind, ExprKindName,
    FuncKind, INVALID_LOCATION, IntrinsicKind,
    Linkage as ChirLinkage, ModalInfo, Position, ToRangeIfNotZero}
import cjcj::chir.opt.{ArenaMarkClassHasInited, ArenaVTable}
import cjcj::option.{ParseTargetTriple, ArchType, GlobalOptions, MaybeUInt64, OptimizationLevel, OutputMode, TripleInfo}
import cjcj::utils.{HAS_INITED_IDENT, OverflowStrategy}
import std.collection.ArrayList
import std.ref.{CleanupPolicy, WeakRef}
import std.runtime.gc
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

private let fixtureName = "arena_codegen_test"

private func FixtureLocation(line: UInt32): DebugLocation {
    return DebugLocation("/fixture/arena_codegen.cj", 1u32, Position(line, 3u32), Position(line, 20u32),
        scopeInfo: ArrayList<Int64>([0, 1]))
}

private func FixtureFunction(builder: ArenaCGDeclarations, name: String, args: ArrayList<ArenaTypeRef>): ArenaFunction {
    let fn = builder.CreateFunction(builder.GetFuncTy(args, builder.GetUnitTy()),
        name, srcCodeIdentifier: name, packageName: fixtureName)
    fn.SetDebugLocation(FixtureLocation(1))
    return fn
}

private func FixtureBody(fn: ArenaFunction): CGGroup {
    let body = CGGroup(fn)
    body.Block()
    return body
}

private func BuildArenaFixture(provenAdd!: Bool = false): (ArenaCGDeclarations, ChirArenaPackage, ArenaFunction, ArenaFunction) {
    let c = CGFixture(fixtureName)
    let pkg = c.pkg
    let i64 = c.GetInt64Ty()
    let unit = c.GetUnitTy()

    // Closure conversion gives the lifted function ordinary ABI parameters,
    // including the captured values.
    let lifted = FixtureFunction(c, "lifted", ArrayList<ArenaTypeRef>([i64]))
    lifted.SetFuncKind(FuncKind.LAMBDA)
    lifted.Param(i64, FixtureLocation(2))
    let liftedEntry = FixtureBody(lifted).Entry()
    liftedEntry.Exit()

    let iface = c.CreateClassDef(fixtureName, "Dispatch", isClass: false)
    let ifaceTy = c.GetClassTy(iface, ArrayList<ArenaTypeRef>())
    iface.SetType(ifaceTy)
    let receiverTy = c.GetRefTy(ifaceTy)
    let method = FixtureFunction(c, "dispatch", ArrayList<ArenaTypeRef>([receiverTy]))
    method.EnableAttr(Attribute.ABSTRACT)
    method.EnableAttr(Attribute.VIRTUAL)
    iface.AddMethod(method)

    let heapCall = FixtureFunction(c, "heap_method", ArrayList<ArenaTypeRef>())
    heapCall.SetRawMangledName("raw_method")
    heapCall.EnableAttr(Attribute.IMPORTED)
    let localCall = heapCall.Alias("local_method")

    let fn = FixtureFunction(c, "mainFixture", ArrayList<ArenaTypeRef>([i64, receiverTy]))
    for (specialization in [lifted, fn]) { specialization.SetRawMangledName("raw_definition") }
    let n = fn.Param(i64, FixtureLocation(4))
    let receiver = fn.Param(receiverTy, FixtureLocation(4))
    let body = FixtureBody(fn)
    let entry = body.Entry()
    let check = body.Block()
    let call = body.Block()
    let dispatch = body.Block()
    let raise = body.Block()
    let unwind = body.Block()
    let done = body.Block()
    unwind.LandingPad()

    let dbg = entry.Debug(unit, n, "n")
    dbg.SetDebugLocation(FixtureLocation(5))
    let one = entry.Constant(i64, 1u64)
    let checked = entry.TryBinary(i64, ExprKind.ADD, n, one, check, unwind)
    checked.SetOverflowStrategy(OverflowStrategy.THROWING)
    if (provenAdd) { checked.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
    checked.SetDebugLocation(FixtureLocation(6))

    let debugSum = check.Debug(unit, checked, "sum")
    debugSum.SetDebugLocation(FixtureLocation(7))
    let ty = c.GetTupleTy(ArrayList<ArenaTypeRef>([i64, i64]))
    check.Tuple(ty, [checked, one])
    let record = c.CreateStructDef(fixtureName, "Record")
    pkg.definitions.add(record.id)
    record.AddField("value", i64)
    let recordTy = c.GetStructTy(record, ArrayList<ArenaTypeRef>())
    record.SetType(recordTy)
    check.Tuple(recordTy, [checked])

    let choice = c.CreateEnumDef(fixtureName, "Choice")
    pkg.definitions.add(choice.id)
    let choiceTy = c.GetEnumTy(choice, ArrayList<ArenaTypeRef>())
    choice.SetType(choiceTy)
    choice.AddCtor("Empty", ArrayList<ArenaTypeRef>())
    choice.AddCtor("Full", ArrayList<ArenaTypeRef>([i64]))
    let tag = check.BoolConstant(true)
    check.Tuple(choiceTy, [tag, checked])
    check.Intrinsic(i64, IntrinsicKind.SIZE_OF, inst: [i64])
    check.Apply(unit, lifted, args: [checked])
    check.Apply(unit, heapCall)
    check.Apply(unit, localCall)
    check.MultiBranch(checked, done, [0, 1, 2], [call, raise, call])
    call.TryApply(unit, lifted, [checked], dispatch, unwind)
    dispatch.Invoke(unit, method, receiver, receiverTy, offset: Some(0u64), successors: [done, unwind])
    raise.RaiseException(receiver, unwind)
    unwind.Exit()
    done.Exit()
    return (c, pkg, fn, lifted)
}

private func FixtureModule(arena: ChirArenaPackage,
    debug!: Bool = false, optimization!: OptimizationLevel = OptimizationLevel.O0): CGModule {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.enableCompileDebug = debug
    options.optimizationLevel = optimization
    let diag = DiagnosticEngine()
    let context = TestCodeGenContext(arena, options, false, diag)
    let part = SubCHIRPackage(1)
    for (fn in context.arenaDeclarations.GetGlobalFunctions()) {
        if (GetExecutableArenaBody(arena, fn).isSome()) { part.AddFunction(fn) }
    }
    return CGModule(part, context)
}

private func VerifiedFixtureIR(mod: CGModule): String {
    mod.FinalizeDebugInfo()
    let llvm = mod.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(llvm)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    return llvm.PrintToString()
}

private func EmitFixture(pkg: ChirArenaPackage, functions: Array<ArenaFunction>,
    debug!: Bool = false, inspect!: (LLVMModuleHandle) -> Unit = { _ => () }): String {
    let arena = FrozenPackage(pkg)
    let mod = FixtureModule(arena, debug: debug)
    try {
        for (fn in functions) {
            EmitFunctionIR(mod, fn)
        }
        let ir = VerifiedFixtureIR(mod)
        inspect(mod.GetLLVMModule().getOrThrow())
        return ir
    } finally {
        mod.Clear()
    }
}

private func EmitSomeReturn(): String {
    let c = CGFixture(fixtureName)
    let pkg = c.pkg
    let t = c.GetGenericTy("T")
    let args = ArrayList<ArenaTypeRef>([t])
    let choice = c.CreateEnumDef(fixtureName, "Choice")
    pkg.definitions.add(choice.id)
    choice.AddGenericTypeParam(t)
    choice.EnableAttr(Attribute.GENERIC)
    let ty = c.GetEnumTy(choice, args)
    choice.SetType(ty)
    choice.AddCtor("Some", args)
    choice.AddCtor("None", ArrayList<ArenaTypeRef>())
    let fn = c.CreateFunction(c.GetFuncTy(args, ty), "makeSome", packageName: fixtureName)
    fn.AddGenericTypeParam(t)
    let value = fn.Param(t, FixtureLocation(1))
    let entry = FixtureBody(fn).Entry()
    let slot = entry.Allocate(c.GetRefTy(ty), ty)
    slot.ReturnSlot()
    let tag = entry.BoolConstant(true)
    let tuple = entry.Tuple(ty, [tag, value])
    entry.Store(tuple, slot)
    entry.Exit()

    let arena = FrozenPackage(pkg)
    let mod = FixtureModule(arena, optimization: OptimizationLevel.O2)
    try {
        let reader = mod.GetFrozenBody(fn).getOrThrow()
        mod.WithArenaBody(fn, reader, { body =>
            let entry = reader.ReadBlock(body.Root().entry)
            let tuple = body.ExpressionAt(reader.ReadLink(reader.ReadLink(entry.firstExpr).next).next)
            @Assert(tuple.Kind() == ExprKind.TUPLE)
            @Assert(tuple.Result().getOrThrow().SoleUser().getOrThrow().Kind() == ExprKind.STORE)
            EmitFunctionIR(mod, fn)
        })
        let llvm = mod.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(llvm)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return llvm.PrintToString()
    } finally { mod.Clear() }
}

private func GenericReceiverStore(b: ArenaCGDeclarations, objectTy: ArenaTypeRef): ArenaFunction {
    let t = b.GetGenericTy("T")
    let item = b.CreateStructDef(fixtureName, "Item")
    item.EnableAttr(Attribute.GENERIC)
    item.AddGenericTypeParam(t)
    item.AddField("value", t)
    let itemTy = b.GetStructTy(item, ArrayList<ArenaTypeRef>([t]))
    item.SetType(itemTy)
    let holder = b.CreateClassDef(fixtureName, "Holder")
    holder.SetSuperClassTy(objectTy)
    let holderTy = b.GetClassTy(holder, ArrayList<ArenaTypeRef>())
    holder.SetType(holderTy)
    holder.AddField("item", b.GetRefTy(b.GetBoxTy(itemTy)))
    let holderRef = b.GetRefTy(holderTy)
    let fn = FixtureFunction(b, "store_this", ArrayList<ArenaTypeRef>([itemTy, holderRef]))
    item.AddMethod(fn)
    let receiver = fn.Param(itemTy, FixtureLocation(2))
    let dest = fn.Param(holderRef, FixtureLocation(2))
    let entry = FixtureBody(fn).Entry()
    entry.StoreElementRef(receiver, dest, ArrayList<UInt64>([0]))
    entry.Exit()
    return fn
}

private func ReferenceReceiverStore(b: ArenaCGDeclarations, objectTy: ArenaTypeRef): ArenaFunction {
    let reference = b.CreateClassDef("std.core", "Reference", "Reference")
    reference.SetSuperClassTy(objectTy)
    let referenceTy = b.GetClassTy(reference, ArrayList<ArenaTypeRef>())
    reference.SetType(referenceTy)
    let refTy = b.GetRefTy(referenceTy)
    reference.AddField("_value", refTy)
    let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([refTy, refTy]), refTy), "reference_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    fn.SetDebugLocation(FixtureLocation(1))
    fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    reference.AddMethod(fn)
    let receiver = fn.Param(refTy, FixtureLocation(2))
    let value = fn.Param(refTy, FixtureLocation(2))
    let entry = FixtureBody(fn).Entry()
    let slot = entry.Allocate(b.GetRefTy(refTy), refTy)
    slot.ReturnSlot()
    entry.Store(receiver, slot)
    let load = entry.Load(refTy, slot)
    let path = ArrayList<UInt64>([0])
    entry.StoreElementRef(value, receiver, path)
    entry.StoreElementRef(value, load, path)
    entry.StoreElementRef(receiver, value, path)
    entry.Exit()
    return fn
}

private func EmitReceiverStores(): String {
    let b = CGFixture(fixtureName)
    let pkg = b.pkg
    let object = b.CreateClassDef("std.core", "Object", "Object")
    let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
    object.SetType(objectTy)
    return EmitFixture(pkg, [GenericReceiverStore(b, objectTy), ReferenceReceiverStore(b, objectTy)],
        inspect: { llvm => @Expect(ReferenceWriteStrengths(llvm, "reference_init"), [1u32, 1u32, 2u32]) })
}

private func EmitDelegatedReceiverStores(tryApply: Bool): String {
    let c = CGFixture(fixtureName)
    let pkg = c.pkg
    let object = c.CreateClassDef("std.core", "Object", "Object")
    let objectTy = c.GetClassTy(object, ArrayList<ArenaTypeRef>())
    object.SetType(objectTy)
    let reference = c.CreateClassDef("std.core", "Reference", "Reference")
    reference.SetSuperClassTy(objectTy)
    let referenceTy = c.GetClassTy(reference, ArrayList<ArenaTypeRef>())
    reference.SetType(referenceTy)
    let refTy = c.GetRefTy(referenceTy)
    reference.AddField("_value", refTy)

    let callee = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([refTy]), refTy), "delegated_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    callee.EnableAttr(Attribute.IMPORTED)
    callee.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    reference.AddMethod(callee)


    let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([refTy, refTy]), refTy), "delegating_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    fn.SetDebugLocation(FixtureLocation(1))
    fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    reference.AddMethod(fn)
    let receiver = fn.Param(refTy, FixtureLocation(2))
    let other = fn.Param(refTy, FixtureLocation(2))
    let body = FixtureBody(fn)
    var block = body.Entry()
    let slot = block.Allocate(c.GetRefTy(refTy), refTy)
    slot.ReturnSlot()
    block.Store(receiver, slot)
    let unwind: Option<CGBlock> = if (tryApply) {
        let handler = body.Block()
        handler.LandingPad()
        handler.Exit()
        Some(handler)
    } else { None }

    for (target in [receiver, other]) {
        let args = [target]
        let delegated: CGOperand = if (let Some(handler) <- unwind) {
            let normal = body.Block()
            let call = block.TryApply(refTy, callee, args, normal, handler)
            block = normal
            call
        } else {
            let call = block.Apply(refTy, callee, args: args)
            call
        }
        block.StoreElementRef(other, delegated, ArrayList<UInt64>([0]))
    }
    block.Exit()
    return EmitFixture(pkg, [fn], inspect: { llvm =>
        @Expect(ReferenceWriteStrengths(llvm, "delegating_init"), [1u32, 2u32])
    })
}

private func EmitOverrideUnbox(): String {
    let b = CGFixture(fixtureName)
    let pkg = b.pkg
    let i64 = b.GetInt64Ty()
    let boxed = b.GetRefTy(b.GetBoxTy(i64))
    let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>([i64, boxed]), i64), "override_unbox",
        packageName: fixtureName)
    var overrideRow = fn.row
    overrideRow.sourceSignature = b.GetFuncTy(ArrayList<ArenaTypeRef>([i64, i64]), i64).id
    pkg.typeArena.SetFunction(fn.id, overrideRow)
    fn.Param(i64, FixtureLocation(2))
    let param = fn.Param(boxed, FixtureLocation(2))
    let entry = FixtureBody(fn).Entry()
    let slot = entry.Allocate(b.GetRefTy(i64), i64)
    slot.ReturnSlot()
    let unbox = entry.UnBoxToValue(i64, param)
    entry.Store(unbox, slot)
    entry.Exit()
    return EmitFixture(pkg, [fn])
}

private func BuildSpawnExceptionFixture(b: ArenaCGDeclarations): Unit {
    let exception = b.CreateClassDef("std.core", "SpawnException")
    let exceptionTy = b.GetClassTy(exception, ArrayList<ArenaTypeRef>())
    exception.SetType(exceptionTy)
    let exceptionRef = b.GetRefTy(exceptionTy)
    let initTy = b.GetFuncTy(ArrayList<ArenaTypeRef>([exceptionRef]), exceptionRef)
    let exceptionInit = b.CreateFunction(initTy, "_CNat14SpawnException6<init>Hv", packageName: "std.core")
    exceptionInit.EnableAttr(Attribute.IMPORTED)
    exceptionInit.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    exception.AddMethod(exceptionInit)
}

private func EmitAliasedSpawn(): String {
    let b = CGFixture(fixtureName)
    let pkg = b.pkg
    let closure = b.CreateClassDef(fixtureName, "Closure")
    let closureTy = b.GetClassTy(closure, ArrayList<ArenaTypeRef>())
    closure.SetType(closureTy)
    let closureRef = b.GetRefTy(closureTy)
    let signature = ArrayList<ArenaTypeRef>([closureRef])
    let first = FixtureFunction(b, "execute_first", signature)
    let second = FixtureFunction(b, "execute_second", signature)
    for (alias in [first, second]) {
        alias.SetRawMangledName("raw_execute")
        alias.Param(closureRef, FixtureLocation(2))
        let entry = FixtureBody(alias).Entry()
        entry.Exit()
    }
    BuildSpawnExceptionFixture(b)

    let fn = FixtureFunction(b, "launch", signature)
    let object = fn.Param(closureRef, FixtureLocation(2))
    let body = FixtureBody(fn)
    let entry = body.Entry()
    let done = body.Block()
    let unwind = body.Block()
    unwind.LandingPad()
    entry.Spawn(closureRef, object, closure: second)
    entry.Spawn(closureRef, object, closure: second, successors: [done, unwind])
    for (block in [done, unwind]) { block.Exit() }
    return EmitFixture(pkg, [first, second, fn])
}

private func FixtureConstraintOperations(builder: ArenaCGDeclarations, entry: CGBlock, heapLocation!: Bool = true,
    barrierLocation!: Bool = true): Unit {
    let object = builder.CreateClassDef(fixtureName, "ObjectWithRef")
    builder.pkg.definitions.add(object.id)
    let ty = builder.GetClassTy(object, ArrayList<ArenaTypeRef>())
    object.SetType(ty)
    let refTy = builder.GetRefTy(ty)
    object.AddField("child", refTy)
    let allocation = entry.Allocate(refTy, ty)
    if (heapLocation) {
        allocation.SetDebugLocation(FixtureLocation(4))
        allocation.SetDebugLocationInfoForWarning(FixtureLocation(40))
    }
    let store = entry.StoreElementRef(allocation, allocation, ArrayList<UInt64>([0]))
    if (barrierLocation) {
        store.SetDebugLocation(FixtureLocation(6))
        store.SetDebugLocationInfoForWarning(FixtureLocation(60))
    }
}

private func SplitFixture(builder: ArenaCGDeclarations): ArenaFunction {
    let leaf = FixtureFunction(builder, "shared_leaf", ArrayList<ArenaTypeRef>())
    leaf.SetLinkTypeInfo(BasicLinkage.INTERNAL)
    leaf.EnableAttr(Attribute.NO_HEAP_ALLOC)
    leaf.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
    let entry = FixtureBody(leaf).Entry()
    FixtureConstraintOperations(builder, entry)
    entry.Exit()

    let i64 = builder.GetInt64Ty()
    for (name in ["caller_a", "caller_b", "unrelated_worker"]) {
        let fn = FixtureFunction(builder, name, ArrayList<ArenaTypeRef>())
        let block = FixtureBody(fn).Entry()
        // Keep the large callers in separate splitter clusters.
        let padding = if (name == "unrelated_worker") { 750 } else { 300 }
        for (i in 0..padding) {
            block.Constant(i64, UInt64(i))
        }
        if (name != "unrelated_worker") {
            block.Apply(builder.GetUnitTy(), leaf)
        }
        block.Exit()
    }
    return leaf
}

private func SplitContext(arena: ChirArenaPackage, diag: DiagnosticEngine): CGPkgContext {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.outputMode = OutputMode.STATIC_LIB
    options.aggressiveParallelCompile = MaybeUInt64(3)
    options.jobs = MaybeUInt64(3)
    options.optimizationLevel = OptimizationLevel.O2
    return TestCodeGenContext(arena, options, false, diag)
}

private func EmitSplitDiagnostics(): Array<Diagnostic> {
    let b = CGFixture(fixtureName)
    let pkg = b.pkg
    let leaf = SplitFixture(b)
    let diag = DiagnosticEngine().ForkForBody()
    let arena = FrozenPackage(pkg)
    let context = SplitContext(arena, diag)
    let parts = CHIRSplitter(context).SplitCHIRPackage()
    let heap = context.arenaNoHeapAllocChecker
    let barrier = context.arenaNoWriteBarrierRecChecker
    heap.BeginDeferredReports()
    barrier.BeginDeferredReports()
    try {
        for (part in parts) { context.AddCGModule(CGModule(part, context)) }
        var borrowed = false
        for (part in parts) {
            if (part.chirImportedInlineFuncs.any({ fn => fn.GetIdentifier() == leaf.GetIdentifier() })) { borrowed = true }
        }
        if (!borrowed) { throw IllegalStateException("expected a split importer") }
        context.SetArenaOwners(parts)
        for (mod in context.GetCGModules()) { GenSubCHIRPackage(mod) }
        heap.FlushDeferredReports()
        barrier.FlushDeferredReports()
        return diag.TakeBodyEmissions()
    } finally {
        context.Clear()
    }
}

@Test
public class ArenaCodeGenTest {
    @TestCase
    public func VirtualParentUsesTypedReceiverForModalGeneric(): Unit {
        CheckVirtualParentForModalGeneric(false)
    }

    @TestCase
    public func VirtualParentUsesInheritedReceiverForModalGeneric(): Unit {
        CheckVirtualParentForModalGeneric(true)
    }

    private func CheckVirtualParentForModalGeneric(inherited: Bool): Unit {
        let context = CGFixture("dispatch")
        let pkg = context.pkg
        let unit = context.GetUnitTy()
        let owner = context.CreateClassDef("dispatch", "Equal", isClass: false)
        owner.EnableAttr(Attribute.GENERIC)
        let formal = context.GetGenericTy("Equal.T", "T")
        let declaration = context.GetClassTy(owner, ArrayList<ArenaTypeRef>([formal]))
        owner.AddGenericTypeParam(formal)
        owner.SetType(declaration)
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let methodType = context.GetFuncTy(ArrayList<ArenaTypeRef>([
            context.GetRefTy(context.WithModal(declaration, maybe)), context.WithModal(formal, maybe)]), unit)
        let method = context.CreateFunction(methodType, "_CNEqual", srcCodeIdentifier: "equal",
            packageName: "dispatch")
        owner.AddMethod(method)

        let actual = context.GetGenericTy("Array.T", "T")
        let modalActual = context.GetGenericTy("Array.T", "T", modal: maybe)
        let instantiated = context.GetClassTy(owner, ArrayList<ArenaTypeRef>([actual]))
        let receiverClass = if (inherited) {
            let child = context.CreateClassDef("dispatch", "Equatable", isClass: false)
            child.EnableAttr(Attribute.GENERIC)
            let childFormal = context.GetGenericTy("Equatable.T", "T")
            child.AddGenericTypeParam(childFormal)
            child.SetType(context.GetClassTy(child, ArrayList<ArenaTypeRef>([childFormal])))
            child.AddImplementedInterfaceTy(context.GetClassTy(owner, ArrayList<ArenaTypeRef>([childFormal])))
            context.GetClassTy(child, ArrayList<ArenaTypeRef>([actual]), modal: maybe)
        } else {
            instantiated
        }
        let receiver = context.GetRefTy(receiverClass)
        let callerType = context.GetFuncTy(ArrayList<ArenaTypeRef>([receiver, actual]), unit)
        let caller = context.CreateFunction(callerType, "_CNcaller", packageName: "dispatch")
        let group = CGGroup(caller)
        let block = group.Block()
        let object = caller.Param(receiver, INVALID_LOCATION)
        let arg = caller.Param(actual, INVALID_LOCATION)
        let invoke = block.Invoke(unit, method, object, modalActual, args: [arg])
        block.Exit()
        let arena = FrozenPackage(pkg)
        let body = arena.GetBody(caller.id).getOrThrow()
        let decls = ArenaCGDeclarations(arena)
        let state = ArenaEmitState(body, decls.FunctionReference(body.FunctionId()), decls)
        let parent = state.ExpressionAt(invoke.id).GetOuterType(decls)
        @Expect(parent.GetClassDef().id, owner.id)
        let args = parent.GetTypeArgs()
        @Assert(args.size, 1)
        @Expect(args[0].GetDataType(decls).id == actual.id)
    }

    @TestCase
    public func landingPadAttachesPersonalityToRetainedImport(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let mod = FixtureModule(FrozenPackage(pkg))
        try {
            try (irBuilder = IRBuilder2(mod)) {
                let fnTy = unsafe {
                    LLVMFunctionType(LLVMVoidTypeInContext(mod.GetLLVMContext().raw), CPointer<LLVMTypeRef>(), 0u32, 0)
                }
                let callee = mod.GetOrInsertFunction("may_throw", fnTy)
                let function = mod.GetOrInsertFunction("retained_import", fnTy)
                AddLinkageTypeMetadata(function, LLVMLinkage.AvailableExternally, false)
                irBuilder.SetInsertPoint(irBuilder.CreateEntryBasicBlock(function, "entry"))
                let normal = irBuilder.CreateBasicBlockAtEnd(function, "normal")
                let unwind = irBuilder.CreateBasicBlockAtEnd(function, "unwind")
                irBuilder.CreateInvoke(callee, fnTy, normal, unwind, ArrayList<LLVMValueRef>())
                irBuilder.SetInsertPoint(normal)
                irBuilder.CreateRetVoid()
                irBuilder.SetInsertPoint(unwind)

                @Assert(!mod.HasPersonalityFunction(function))
                let pad = irBuilder.CreateLandingPad(0u32)
                irBuilder.SetLandingPadCleanup(pad, true)
                irBuilder.CreateResume(pad)

                let personality = mod.GetPersonalityFunction(function)
                @Assert(!personality.isNull())
                @Expect(LLVMCStringToString(unsafe { LLVMGetValueName(personality) }).getOrThrow(),
                    "__cj_personality_v0$")
            }
            let _ = VerifiedFixtureIR(mod)
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func overshiftEmitsArithmeticExceptionMessage(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let i64 = b.GetInt64Ty()
        let fn = FixtureFunction(b, "overshift", ArrayList<ArenaTypeRef>([i64, i64]))
        let lhs = fn.Param(i64, FixtureLocation(2))
        let rhs = fn.Param(i64, FixtureLocation(2))
        let entry = FixtureBody(fn).Entry()
        entry.Binary(ExprKind.LSHIFT, i64, lhs, rhs)
        entry.Exit()

        let arena = FrozenPackage(pkg)
        let mod = FixtureModule(arena)
        try {
            EmitFunctionIR(mod, fn)
            @Assert(VerifiedFixtureIR(mod).contains("rt$CreateArithmeticException_msg"))
            let messages = ArrayList<String>()
            for ((_, message) in mod.GetCGContext().GetCJStringsRef()
                where message.contains("width of left operand")) {
                messages.add(message)
            }
            @Assert(messages.size, 1)
            @Expect(messages[0].contains("Overshift: Value of right operand"), true)
            @Expect(messages[0].contains("ArenaVal"), false)
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func projectedFinalizerFieldAppearsInClassDebugInfo(): Unit {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let object = c.CreateClassDef("std.core", "Object", "Object")
        let objectTy = c.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        pkg.typeArena.SetObjectDef(object.id)
        object.EnableAttr(Attribute.IMPORTED)
        pkg.definitions.add(object.id)
        let base = c.CreateClassDef(fixtureName, "Resource", "Resource")
        let baseTy = c.GetClassTy(base, ArrayList<ArenaTypeRef>())
        base.SetType(baseTy)
        base.SetSuperClassTy(objectTy)
        base.AddField("descriptor", c.GetInt64Ty())
        pkg.definitions.add(base.id)
        let file = c.CreateClassDef(fixtureName, "File", "File")
        let fileTy = c.GetClassTy(file, ArrayList<ArenaTypeRef>())
        file.SetType(fileTy)
        file.SetSuperClassTy(baseTy)
        file.AddField("closed", c.GetBoolTy())
        pkg.definitions.add(file.id)

        let refTy = c.GetRefTy(fileTy)
        let finalizer = FixtureFunction(c, "finalizeFile", ArrayList<ArenaTypeRef>([refTy]))
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        file.AddMethod(finalizer)

        let method = FixtureFunction(c, "inspectFile", ArrayList<ArenaTypeRef>([refTy]))
        file.AddMethod(method)
        method.Param(refTy, FixtureLocation(4))
        let entry = FixtureBody(method).Entry()
        entry.Exit()

        @Assert(fileTy.GetInstantiatedMemberTys(c).size, 2)
        ArenaMarkClassHasInited().RunOnPackage(pkg)
        @Assert(file.GetType().getOrThrow() == fileTy)
        @Assert(file.GetDirectInstanceVarNum(), 2)
        let mod = FixtureModule(pkg, debug: true)
        try {
            EmitFunctionIR(mod, method)
            let ir = VerifiedFixtureIR(mod)
            for (name in ["descriptor", "closed", HAS_INITED_IDENT]) {
                @Expect(ir.contains("DW_TAG_member, name: \"" + name + "\""))
            }
        } finally { mod.Clear() }
    }

    private func EmitControlFlow(): String {
        let (_, pkg, fn, lifted) = BuildArenaFixture()
        return EmitFixture(pkg, [lifted, fn], debug: true)
    }

    @TestCase
    public func frozenEmitterPreservesControlFlowAndDebugLocations(): Unit {
        let ir = EmitControlFlow()
        @Expect(ir.contains("switch i64"), true)
        @Expect(ir.contains("llvm.sadd.with.overflow"), true)
        @Expect(ir.contains("extractvalue { i64, i1 }"))
        @Expect(!ir.contains("alloca { i64, i1 }"))
        @Expect(ir.contains("invoke"), true)
        @Expect(ir.contains("landingpad"), true)
        @Expect(ir.contains("!DILocation"), true)
        @Expect(ir.contains("store i64 %sum, i64* %sum.debug") || ir.contains("store i64 %sum, ptr %sum.debug"))
        @Expect(ir.contains("@heap_method"), true)
        @Expect(ir.contains("@local_method"), true)
    }

    @TestCase
    public func provenTryAddUsesPlainAddition(): Unit {
        let (_, pkg, fn, lifted) = BuildArenaFixture(provenAdd: true)
        let ir = EmitFixture(pkg, [lifted, fn])
        @Expect(ir.contains("add i64"))
        @Expect(!ir.contains("llvm.sadd.with.overflow"))
        @Expect(!ir.contains("CreateOverflowException_msg.cold."))
    }

    @TestCase
    public func provenIntegerDivisionAndRemainderUsePlainOperations(): Unit {
        for (op in [ExprKind.DIV, ExprKind.MOD]) {
            for (proven in [true, false]) {
                let b = CGFixture(fixtureName)
                let pkg = b.pkg
                let ty = if (op == ExprKind.DIV) { b.GetInt64Ty() } else { b.GetUInt64Ty() }
                let fn = FixtureFunction(b, "divide", ArrayList<ArenaTypeRef>([ty, ty]))
                let left = fn.Param(ty, FixtureLocation(2))
                let right = fn.Param(ty, FixtureLocation(2))
                let body = FixtureBody(fn)
                let entry = body.Entry()
                let success = body.Block()
                let unwind = body.Block()
                unwind.LandingPad()
                let div = entry.TryBinary(ty, op, left, right, success, unwind)
                div.SetOverflowStrategy(OverflowStrategy.THROWING)
                if (proven) { div.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
                success.Exit()
                unwind.Exit()
                let ir = EmitFixture(pkg, [fn])
                @Expect(ir.contains(if (op == ExprKind.DIV) { "sdiv i64" } else { "urem i64" }))
                @Expect(ir.contains("CreateArithmeticException_msg.cold."), !proven)
                @Expect(ir.contains("div.neg.one"), op == ExprKind.DIV && !proven)
            }
        }
    }

    private func EmitSignedRemainder(level: OptimizationLevel, constant!: Bool = false): String {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let ty = b.GetInt64Ty()
        let fn = FixtureFunction(b, "remainder", ArrayList<ArenaTypeRef>([ty, ty]))
        let left = fn.Param(ty, FixtureLocation(2))
        let divisor = fn.Param(ty, FixtureLocation(2))
        let body = FixtureBody(fn)
        let entry = body.Entry()
        let right: CGOperand = if (constant) {
            let literal = entry.Constant(ty, 7u64)
            literal
        } else { divisor }
        let success = body.Block()
        let unwind = body.Block()
        unwind.LandingPad()
        let rem = entry.TryBinary(ty, ExprKind.MOD, left, right, success, unwind)
        rem.SetOverflowStrategy(OverflowStrategy.THROWING)
        success.Exit()
        unwind.Exit()
        let mod = FixtureModule(FrozenPackage(pkg), optimization: level)
        try {
            EmitFunctionIR(mod, fn)
            return VerifiedFixtureIR(mod)
        } finally { mod.Clear() }
    }

    @TestCase
    public func variableRemainderGuardsRangeAndPowerOfTwoFastPaths(): Unit {
        let ir = EmitSignedRemainder(OptimizationLevel.O2)
        @Expect(ir.contains("icmp sge i64"))
        @Expect(ir.contains("icmp slt i64"))
        @Expect(ir.contains("br i1 %rem.in.range"))
        @Expect(ir.contains("icmp sgt i64"))
        @Expect(ir.contains("rem.mask = sub i64"))
        @Expect(ir.contains("and i64"))
        @Expect(ir.contains("srem i64"))
        @Expect(ir.contains("div.neg.one"))
        @Expect(ir.contains("CreateArithmeticException_msg"))
    }

    @TestCase
    public func constantAndUnoptimizedRemaindersKeepDirectLowering(): Unit {
        for (ir in [EmitSignedRemainder(OptimizationLevel.O0),
            EmitSignedRemainder(OptimizationLevel.O2, constant: true)]) {
            @Expect(ir.contains("srem i64"))
            @Expect(!ir.contains("rem.in.range"))
            @Expect(!ir.contains("rem.mask"))
        }
    }

    private func EmitNegation(proven: Bool): String {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let ty = c.GetInt64Ty()
        let fn = FixtureFunction(c, "negate", ArrayList<ArenaTypeRef>([ty]))
        let input = fn.Param(ty, FixtureLocation(1))
        let body = FixtureBody(fn)
        let entry = body.Entry()
        let success = body.Block()
        let unwind = body.Block()
        unwind.LandingPad()
        let neg = entry.TryUnary(ty, ExprKind.NEG, input, success, unwind)
        if (proven) { neg.SetOverflowStrategy(OverflowStrategy.THROWING) }
        neg.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, if (proven) { 1u64 } else { 0u64 })
        success.Exit()
        unwind.Exit()
        return EmitFixture(pkg, [fn])
    }

    @TestCase
    public func provenTryNegUsesPlainNegation(): Unit {
        let proven = EmitNegation(true)
        @Expect(proven.contains("sub i64 0,"))
        @Expect(!proven.contains("llvm.ssub.with.overflow"))
        @Expect(EmitNegation(false).contains("llvm.ssub.with.overflow"))
    }

    private func EmitVArrayGet(check: Bool): String {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let ty = c.GetInt64Ty()
        let arrayTy = c.GetRefTy(c.GetVArrayTy(ty, 4))
        let fn = FixtureFunction(c, "getVArrayElement", ArrayList<ArenaTypeRef>([arrayTy, ty]))
        let array = fn.Param(arrayTy, FixtureLocation(1))
        let index = fn.Param(ty, FixtureLocation(1))
        let entry = FixtureBody(fn).Entry()
        let get = entry.Intrinsic(ty, IntrinsicKind.VARRAY_GET, args: [array, index])
        get.Annotate(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, if (check) { 1u64 } else { 0u64 })
        entry.Exit()

        let name = "_CNat25IndexOutOfBoundsException6<init>Hv"
        let def = c.CreateClassDef(fixtureName, "IndexOutOfBoundsException")
        let exTy = c.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(exTy)
        pkg.definitions.add(def.id)
        let exRef = c.GetRefTy(exTy)
        let _ = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([exRef]), exRef), name, packageName: fixtureName)
        let arena = FrozenPackage(pkg)
        let mod = FixtureModule(arena)
        try {
            try (args = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
                let llvm = mod.GetLLVMContext()
                let ref = ArenaCGType.GetRefType(llvm)
                let ctor = unsafe {
                    args.value.write(ref)
                    (args.value + 1).write(ArenaCGType.GetOrCreateTypeInfoPtrType(llvm))
                    LLVMFunctionType(ref, args.value, 2u32, 0)
                }
                let _ = mod.GetOrInsertFunction(name, ctor)
            }
            EmitFunctionIR(mod, fn)
            return VerifiedFixtureIR(mod)
        } finally { mod.Clear() }
    }

    @TestCase
    public func varrayGetOmitsOnlyProvenBoundsCheck(): Unit {
        let unchecked = EmitVArrayGet(false)
        @Expect(unchecked.contains("varr.idx.get.gep"))
        @Expect(!unchecked.contains("arr.idx.throw"))
        let checked = EmitVArrayGet(true)
        @Expect(checked.contains("varr.idx.get.gep"))
        @Expect(checked.contains("arr.idx.throw"))
    }

    @TestCase
    public func nonzeroConstantDivisorNeedsNoExceptionHelper(): Unit {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let ty = c.GetInt8Ty()
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([ty]), ty), "divideBySeven", packageName: fixtureName)
        let input = fn.Param(ty, FixtureLocation(1))
        let entry = FixtureBody(fn).Entry()
        let slot = entry.Allocate(c.GetRefTy(ty), ty)
        slot.ReturnSlot()
        let seven = entry.Constant(ty, 7u64)
        let quotient = entry.Binary(ExprKind.DIV, ty, input, seven, overflowStrategy: OverflowStrategy.THROWING)
        entry.Store(quotient, slot)
        entry.Exit()
        let ir = EmitFixture(pkg, [fn])
        @Expect(ir.contains("sdiv i8"))
        @Expect(!ir.contains("CreateArithmeticException_msg.cold."))
        @Expect(!ir.contains("CreateOverflowException_msg.cold."))
    }

    @TestCase
    public func arenaCodeGenSucceedsAfterReleasingFixture(): Unit {
        let (b, pkg, fn, lifted) = BuildArenaFixture()
        let arena = TakeFixture(pkg)
        let i64 = b.GetInt64Ty()
        let tuple = b.GetTupleTy(ArrayList<ArenaTypeRef>([i64, i64]))
        let tupleId = tuple.id

        let mod = FixtureModule(arena)
        try {
            let symbols = mod.GetCGContext().GetCGPkgContext().arenaDeclarations
            @Assert(symbols.TypeAt(tupleId).IsTuple())
            for (definition in [lifted, fn]) { EmitFunctionIR(mod, definition) }
            let ir = VerifiedFixtureIR(mod)
            @Expect(ir.contains("landingpad token"), true)
            @Expect(ir.contains("__cj_personality_v0$"), true)
            @Expect(ir.contains("@heap_method") && ir.contains("@local_method"))
        } finally { mod.Clear() }
    }

    private func ProductionFixtureIR(detach: Bool): String {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        for (name in ["productionFirst", "productionSecond"]) {
            let fn = FixtureFunction(b, name, ArrayList<ArenaTypeRef>())
            let entry = FixtureBody(fn).Entry()
            let exit = entry.Exit()
            exit.SetDebugLocation(FixtureLocation(7))
        }
        BuildPackageInitFixture(b)
        let frozen = if (detach) { TakeFixture(pkg) } else { FrozenPackage(pkg) }
        let defined = ArenaCGDeclarations(frozen).GetGlobalFunctions().filter({ fn => fn.row.defined })
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.enableCompileDebug = true
        let diag = DiagnosticEngine()
        let modules = TestGenPackageModules(frozen, options, false, diag)
        try {
            @Assert(modules.size, 1)
            let mod = modules[0]
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            var emitted = 0
            for (fn in defined) {
                try (name = unsafe { LibC.mallocCString(fn.GetIdentifierWithoutPrefix()) }.asResource()) {
                    let raw = unsafe { LLVMGetNamedFunction(mod.raw, name.value) }
                    if (!raw.isNull() && unsafe { LLVMIsDeclaration(raw) } == 0) {
                        @Assert(!unsafe { LLVMGetSubprogram(raw) }.isNull())
                        emitted++
                    }
                }
            }
            @Assert(defined.size > 0)
            @Assert(emitted, defined.size)
            return mod.PrintToString()
        } finally { ClearPackageModules(modules) }
    }

    @TestCase
    public func WasmPackageMetadata(): Unit {
        for (target in ["wasm32-wasi", "wasm32-js", "x86_64-unknown-linux-gnu"]) {
            let b = CGFixture(fixtureName)
            let pkg = b.pkg
            BuildPackageInitFixture(b)
            let record = b.CreateStructDef(fixtureName, "MetadataRecord")
            record.AddField("value", b.GetInt64Ty())
            record.SetType(b.GetStructTy(record, ArrayList<ArenaTypeRef>()))
            pkg.definitions.add(record.id)
            let ty = b.GetRefTy(b.TypeAt(pkg.typeArena.GetAnyTy()))
            let root = b.CreateGlobalVar(b.GetRefTy(ty), "retained_root", srcCodeIdentifier: "retained_root")
            var gv = root.row
            gv.initializer = pkg.initFunc
            gv.initializerKind = 2
            pkg.typeArena.SetGlobal(root.id, gv)
            let options = GlobalOptions()
            @Assert(ParseTargetTriple(options, target))
            options.outputMode = OutputMode.STATIC_LIB
            let modules = TestGenPackageModules(FrozenPackage(pkg), options, false, DiagnosticEngine())
            try {
                @Assert(modules.size, 1)
                let ir = modules[0].PrintToString()
                let wasm = target.startsWith("wasm")
                if (wasm) {
                    let os = if (target == "wasm32-js") { "unknown" } else { "wasi" }
                    @Expect(ir.contains("target triple = \"wasm32-unknown-" + os + "\""))
                }
                @Expect(ir.contains("section \"cjmetadata_globalinitfunc\""), wasm)
                @Expect(ir.contains("section \"cjmetadata_gcroots\""), wasm)
                @Expect(ir.contains("section \"cjmetadata_typeinfo\""), wasm)
                @Expect(ir.contains("section \"cjmetadata_type_fields\""), wasm)
                @Expect(ir.contains("@retained_root"))
                @Expect(VerifyModule(modules[0]).ok)
            } finally { ClearPackageModules(modules) }
        }
    }

    private func BuildPackageInitFixture(b: ArenaCGDeclarations): Unit {
        let pkg = b.pkg
        let initFn = FixtureFunction(b, "_CGP18arena_codegen_testiiHv", ArrayList<ArenaTypeRef>())
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let initEntry = FixtureBody(initFn).Entry()
        initFn.SetType(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy()))
        initEntry.Exit()
        pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

        // The package reset wrapper calls this implicit std.core declaration.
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

    private func EmitArenaConstraintDiagnostics(constraints: Array<Attribute>, callsLeaf: Bool,
        synthesizedLeaf!: Bool = false, rootHasLocation!: Bool = true): Array<Diagnostic> {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        BuildPackageInitFixture(b)
        let leaf = FixtureFunction(b, "arena_constraint_leaf", ArrayList<ArenaTypeRef>())
        if (synthesizedLeaf) { leaf.SetDebugLocation(DebugLocation()) }
        let entry = FixtureBody(leaf).Entry()
        FixtureConstraintOperations(b, entry, heapLocation: !synthesizedLeaf)
        entry.Exit()
        let root = FixtureFunction(b, "arena_constraint_root", ArrayList<ArenaTypeRef>())
        if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
        for (attr in constraints) { root.EnableAttr(attr) }
        let rootEntry = FixtureBody(root).Entry()
        if (callsLeaf) {
            rootEntry.Apply(b.GetUnitTy(), leaf)
        }
        rootEntry.Exit()
        let arena = TakeFixture(pkg)
        let leafId = leaf.id
        @Assert(arena.HasBody(leafId))

        let diag = DiagnosticEngine().ForkForBody()
        let heap = ArenaNoHeapAllocChecker(diag)
        let barrier = ArenaNoWriteBarrierRecChecker(diag)
        heap.RunOnPackage(arena)
        barrier.RunOnPackage(arena)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        let modules = GenPackageModules(options, false, arena, heap, barrier)
        try {
            @Expect(arena.HasBody(leafId), false)
            return diag.TakeBodyEmissions()
        } finally { ClearPackageModules(modules) }
    }

    private func RuntimeFunctionFixture(strategy: OverflowStrategy, attrs: Array<Attribute>): (ArenaCGDeclarations,
        ArenaFunction, ArenaFunction) {
        let b = CGFixture(fixtureName)
        let i64 = b.GetInt64Ty()
        let callee = FixtureFunction(b, "runtime_callee", ArrayList<ArenaTypeRef>([i64]))
        for (attr in attrs) { callee.EnableAttr(attr) }
        let value = callee.Param(i64, FixtureLocation(1))
        let entry = FixtureBody(callee).Entry()
        entry.Binary(ExprKind.ADD, i64, value, value, overflowStrategy: strategy)
        entry.Exit()
        let caller = FixtureFunction(b, "runtime_caller", ArrayList<ArenaTypeRef>([i64]))
        let argument = caller.Param(i64, FixtureLocation(1))
        let callerEntry = FixtureBody(caller).Entry()
        callerEntry.Apply(b.GetUnitTy(), callee, args: [argument])
        callerEntry.Exit()
        return (b, callee, caller)
    }

    private func RuntimeCalleeAttributes(strategy: OverflowStrategy, attrs: Array<Attribute>): Array<Bool> {
        let (b, callee, _) = RuntimeFunctionFixture(strategy, attrs)
        let mod = FixtureModule(FrozenPackage(b.pkg))
        try {
            let raw = mod.GetOrInsertCGFunction(callee).GetRawFunction()
            return [FAST_NATIVE_ATTR, NO_STACK_GROW_ATTR, CJ2C_ATTR].map({ attr =>
                HasAttributeAtIndex(raw, UInt32.Max, attr)
            })
        } finally { mod.Clear() }
    }

    @TestCase
    public func runtimeFunctionIsMarkedLeafOnlyWhenItsBodyIsProven(): Unit {
        let all = [Attribute.RUNTIME_FN, Attribute.NO_HEAP_ALLOC, Attribute.NO_STACK_GROW]
        @Expect(RuntimeCalleeAttributes(OverflowStrategy.WRAPPING, all), [true, true, false])
        // The overflow path allocates an exception, so callers must keep their statepoint.
        @Expect(RuntimeCalleeAttributes(OverflowStrategy.THROWING, all), [false, true, false])
        @Expect(RuntimeCalleeAttributes(OverflowStrategy.WRAPPING, [Attribute.NO_HEAP_ALLOC, Attribute.NO_STACK_GROW]),
            [false, true, false])
        @Expect(RuntimeCalleeAttributes(OverflowStrategy.WRAPPING, []), [false, false, false])
    }

    @TestCase
    public func runtimeFunctionCallMatchesAnOrdinaryManagedCall(): Unit {
        let callLines = { attrs: Array<Attribute> =>
            let (b, callee, caller) = RuntimeFunctionFixture(OverflowStrategy.WRAPPING, attrs)
            let ir = EmitFixture(b.pkg, [callee, caller])
            @Expect(!ir.contains(CJ2C_ATTR))
            let calls = ArrayList<String>()
            for (line in ir.split("\n") where line.contains("call ") && line.contains("@runtime_callee(")) {
                calls.add(line.split(" #")[0].split(", !")[0])
            }
            calls.toArray()
        }
        let runtimeCalls = callLines([Attribute.RUNTIME_FN, Attribute.NO_HEAP_ALLOC, Attribute.NO_STACK_GROW])
        @Assert(runtimeCalls.size, 1)
        @Expect(runtimeCalls, callLines([]))
    }

    @TestCase
    public func runtimeFunctionReportsHeapAllocation(): Unit {
        let reports = EmitArenaConstraintDiagnostics(
            [Attribute.RUNTIME_FN, Attribute.NO_HEAP_ALLOC, Attribute.NO_STACK_GROW], true)
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("'@NoHeapAlloc' not applicable"))
        @Expect(reports[0].errorMessage.contains("heap allocation"))
        @Expect(reports[0].mainHint.range.begin.line, 40)
    }

    @TestCase
    public func arenaOnlyCodeGenReportsNoHeapAllocViolation(): Unit {
        let reports = EmitArenaConstraintDiagnostics([Attribute.NO_HEAP_ALLOC], true)
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("NoHeapAlloc"))
        @Expect(reports[0].errorMessage.contains("heap allocation"))
        @Expect(reports[0].mainHint.range.begin.line, 40)
    }

    @TestCase
    public func arenaHeapDiagnosticUsesRootLocationForSynthesizedCallee(): Unit {
        let reports = EmitArenaConstraintDiagnostics([Attribute.NO_HEAP_ALLOC], true, synthesizedLeaf: true)
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("NoHeapAlloc"))
        @Expect(reports[0].mainHint.range.begin.line, 1)
    }

    @TestCase
    public func arenaHeapDiagnosticCanReportWithoutAnySourceLocation(): Unit {
        let reports = EmitArenaConstraintDiagnostics([Attribute.NO_HEAP_ALLOC], true,
            synthesizedLeaf: true, rootHasLocation: false)
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("arena_constraint_root -> arena_constraint_leaf"))
        @Expect(reports[0].mainHint.range.IsDefault())
    }

    @TestCase
    public func constraintDiagnosticsUseRootLocationOrReportWithoutPosition(): Unit {
        for (rootHasLocation in [true, false]) {
            let b = CGFixture(fixtureName)
            let pkg = b.pkg
            BuildPackageInitFixture(b)
            let leaf = FixtureFunction(b, "constraint_leaf", ArrayList<ArenaTypeRef>())
            leaf.SetDebugLocation(DebugLocation())
            let leafEntry = FixtureBody(leaf).Entry()
            FixtureConstraintOperations(b, leafEntry, heapLocation: false, barrierLocation: false)
            leafEntry.Exit()
            let root = FixtureFunction(b, "constraint_root", ArrayList<ArenaTypeRef>())
            if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
            root.EnableAttr(Attribute.NO_HEAP_ALLOC)
            root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            let rootEntry = FixtureBody(root).Entry()
            rootEntry.Apply(b.GetUnitTy(), leaf)
            rootEntry.Exit()

            let diag = DiagnosticEngine().ForkForBody()
            let arena = FrozenPackage(pkg)
            let heap = ArenaNoHeapAllocChecker(diag)
            let barrier = ArenaNoWriteBarrierRecChecker(diag)
            heap.RunOnPackage(arena)
            barrier.RunOnPackage(arena)
            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = ArchType.X86_64
            options.outputMode = OutputMode.STATIC_LIB
            ClearPackageModules(GenPackageModules(options, false, arena, heap, barrier))
            let reports = diag.TakeBodyEmissions()
            @Assert(reports.size, 2)
            @Expect(reports[0].errorMessage.contains("NoHeapAlloc"))
            @Expect(reports[1].errorMessage.contains("NoWriteBarrierRec"))
            for (report in reports) {
                if (rootHasLocation) {
                    @Expect(report.mainHint.range.begin.line, 1)
                } else {
                    @Expect(report.mainHint.range.IsDefault())
                    @Expect(report.errorMessage.contains("constraint_root -> constraint_leaf"))
                }
            }
        }
    }

    @TestCase
    public func constraintReportCleanupFlushesRemainingCheckersAfterInjectedFailure(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let fn = FixtureFunction(b, "flush_failure", ArrayList<ArenaTypeRef>())
        fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
        fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let entry = FixtureBody(fn).Entry()
        FixtureConstraintOperations(b, entry, heapLocation: false)
        entry.Exit()
        let arena = FrozenPackage(pkg)
        let id = fn.id
        let diag = DiagnosticEngine().ForkForBody()
        let arenaHeap = ArenaNoHeapAllocChecker(diag)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(diag)
        arenaHeap.RunOnPackage(arena)
        arenaBarrier.RunOnPackage(arena)
        let failure = IllegalStateException("injected flush failure")
        let checkers = ArrayList<(() -> Unit, () -> Unit)>([
            (arenaHeap.BeginDeferredReports, { => arenaHeap.FlushDeferredReports(); throw failure }),
            (arenaBarrier.BeginDeferredReports, arenaBarrier.FlushDeferredReports)
        ])
        let body = arena.GetBody(id).getOrThrow()
        let first = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).firstExpr
        var caught: Option<Exception> = None
        try {
            WithDeferredConstraintReports(checkers, { =>
                arenaHeap.CheckFunction(id, Some(first), "heap")
                arenaBarrier.CheckFunction(id, Some(body.ReadLink(first).next))
            })
        } catch (e: Exception) { caught = Some(e) }
        @Expect(refEq(caught.getOrThrow(), failure))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 2)
        for (i in 0..reports.size) {
            @Expect(reports[i].errorMessage.contains(if (i % 2 == 0) { "NoHeapAlloc" } else { "NoWriteBarrierRec" }))
        }
        // Fresh probes report immediately after the checkers leave deferred mode.
        arenaHeap.CheckFunction(id, None, "probe")
        arenaBarrier.CheckFunction(id, None)
        @Expect(diag.TakeBodyEmissions().size, 2)
    }

    @TestCase
    public func constraintReportCleanupPreservesFirstFailure(): Unit {
        let emission = IllegalStateException("emission")
        let firstFlush = IllegalStateException("first flush")
        let secondFlush = IllegalStateException("second flush")
        let flushed = ArrayList<Int64>()
        let checkers = ArrayList<(() -> Unit, () -> Unit)>([
            ({ => () }, { => flushed.add(0); throw firstFlush }),
            ({ => () }, { => flushed.add(1); throw secondFlush }),
            ({ => () }, { => flushed.add(2) })
        ])
        for (failsInEmission in [true, false]) {
            var caught: Option<Exception> = None
            try {
                WithDeferredConstraintReports(checkers, { =>
                    if (failsInEmission) { throw emission }
                })
            } catch (e: Exception) { caught = Some(e) }
            @Expect(refEq(caught.getOrThrow(), if (failsInEmission) { emission } else { firstFlush }))
            @Expect(flushed.toArray(), [0, 1, 2])
            flushed.clear()
        }
    }

    @TestCase
    public func arenaOnlyCodeGenReportsNoWriteBarrierRecViolation(): Unit {
        let reports = EmitArenaConstraintDiagnostics([Attribute.NO_WRITE_BARRIER_REC], true)
        @Assert(reports.size, 1)
        @Expect(reports[0].errorMessage.contains("NoWriteBarrierRec"))
        @Expect(reports[0].errorMessage.contains(ExprKindName(ExprKind.STORE_ELEMENT_REF)))
        @Expect(reports[0].mainHint.range.begin.line, 60)
    }

    @TestCase
    public func arenaOnlyCodeGenAcceptsCleanConstrainedFunction(): Unit {
        let reports = EmitArenaConstraintDiagnostics([Attribute.NO_HEAP_ALLOC, Attribute.NO_WRITE_BARRIER_REC], false)
        @Expect(reports.isEmpty())
    }

    @TestCase
    public func genPackageModulesProductionEntrySucceedsAfterDestroyFuncBody(): Unit {
        let attached = ProductionFixtureIR(false)
        @Expect(ProductionFixtureIR(true), attached)
    }

    private func CreateImportedVirtualWrapper(b: ArenaCGDeclarations): ArenaFunction {
        let arena = b.pkg
        let base = b.CreateClassDef("imported", "Readable", "Readable", isClass: false)
        let baseTy = b.GetClassTy(base, ArrayList<ArenaTypeRef>())
        base.SetType(baseTy)
        let record = b.CreateStructDef("imported", "_CN6ReaderE")
        let recordTy = b.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        record.AddImplementedInterfaceTy(baseTy)
        base.EnableAttr(Attribute.IMPORTED)
        record.EnableAttr(Attribute.IMPORTED)
        let abstractSig = b.GetFuncTy(ArrayList<ArenaTypeRef>([b.GetRefTy(baseTy)]), b.GetUnitTy())
        let abstractFn = b.CreateFunction(abstractSig, "baseRead", srcCodeIdentifier: "read", packageName: "imported")
        abstractFn.EnableAttr(Attribute.ABSTRACT)
        abstractFn.EnableAttr(Attribute.PUBLIC)
        abstractFn.EnableAttr(Attribute.IMPORTED)
        base.AddMethod(abstractFn)
        let rawSig = b.GetFuncTy(ArrayList<ArenaTypeRef>([recordTy]), b.GetUnitTy())
        let raw = b.CreateFunction(rawSig, "_CN4readHv", srcCodeIdentifier: "read", packageName: "imported")
        raw.EnableAttr(Attribute.PUBLIC)
        raw.EnableAttr(Attribute.IMPORTED)
        record.AddMethod(raw)
        base.SetDispatch(baseTy, [("read", abstractFn)])
        record.SetDispatch(baseTy, [("read", raw)])
        ArenaVTable(arena).CreateWrapperBodiesForDefs(ArrayList<DefId>([base.id, record.id]))
        let types = arena.typeArena
        let tables = types.ReadDefinition(record.id).vtables
        let table = types.ReadVTable(types.DeclarationIdAt(tables, 0))
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        let id = slot.implementation
        let wrapper = ArenaCGDeclarations(arena).FunctionReference(id)
        return wrapper
    }

    @TestCase
    public func genPackageModulesKeepsImportedWrapperAndForeignCFunctionAsDeclarations(): Unit {
        for (width in [1u64, 3u64]) {
            let b = CGFixture(fixtureName)
            let pkg = b.pkg
            BuildPackageInitFixture(b)
            BuildSpawnExceptionFixture(b)
            let wrapper = CreateImportedVirtualWrapper(b)
            let cDecl = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy(), isCFunc: true),
                "private_foreign", packageName: fixtureName)
            cDecl.EnableAttr(Attribute.PRIVATE)
            cDecl.EnableAttr(Attribute.FOREIGN)
            cDecl.SetLinkTypeInfo(BasicLinkage.EXTERNAL_WEAK)
            let cId = cDecl.id
            let wrapperId = wrapper.id
            @Assert(wrapper.GetWrappedRawMethod().isSome() && wrapper.TestAttr(Attribute.IMPORTED))
            @Assert(!pkg.typeArena.ReadFunction(wrapperId).defined)
            @Assert(pkg.GetBody(wrapperId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
            @Assert(pkg.GetBody(cId).isNone())
            let args = wrapper.GetFuncType().getOrThrow().GetParamTypes()
            let caller = FixtureFunction(b, "uses_declarations", args)
            let receiver = caller.Param(args[0], FixtureLocation(2))
            let entry = FixtureBody(caller).Entry()
            // Spawn materializes a function pointer without invoking the virtual receiver ABI.
            entry.Spawn(args[0], receiver, closure: wrapper)
            entry.Apply(b.GetUnitTy(), cDecl)
            entry.Exit()
            let functionCount = pkg.FunctionCount()
            pkg.GetBody(caller.id).getOrThrow().Freeze()
            let wrapperSlot = pkg.typeArena.ReadFunction(wrapperId)
            @Expect(pkg.FunctionCount(), functionCount)
            let symbols = ArenaCGDeclarations(pkg)
            @Expect(symbols.FunctionReference(wrapperId, wrapperSlot.name).GetIdentifier() == wrapper.GetIdentifier())
            @Expect(pkg.FunctionCount(), functionCount)
            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = ArchType.X86_64
            options.outputMode = OutputMode.STATIC_LIB
            options.aggressiveParallelCompile = MaybeUInt64(width)
            options.jobs = MaybeUInt64(width)
            let diag = DiagnosticEngine()
            let modules = TestGenPackageModules(pkg, options, false, diag)
            try {
                // Three requested splits are capped by the two executable CHIR functions.
                @Expect(modules.size, min(Int64(width), 2))
                @Expect(symbols.FindFunction(wrapper.GetIdentifier()).id, wrapperId)
                @Expect(symbols.FindFunction(cDecl.GetIdentifier()).id, cId)
                @Expect(pkg.HasBody(wrapperId))
                for ((decl, linkage) in [(wrapper, LLVMLinkage.External), (cDecl, LLVMLinkage.ExternalWeak)]) {
                    var emitted = false
                    for (module in modules) {
                        try (name = unsafe { LibC.mallocCString(decl.GetIdentifierWithoutPrefix()) }.asResource()) {
                            let raw = unsafe { LLVMGetNamedFunction(module.raw, name.value) }
                            if (raw.isNull()) { continue }
                            emitted = true
                            @Expect(unsafe { LLVMIsDeclaration(raw) }, 1)
                            @Expect(unsafe { LLVMGetLinkage(raw) }, LLVMLinkageValue(linkage))
                            @Expect(!HasAttributeAtIndex(raw, UInt32.Max, C2CJ_ATTR))
                            @Expect(!HasAttributeAtIndex(raw, UInt32.Max, CJSTUB_ATTR))
                        }
                    }
                    @Expect(emitted)
                }
                for (module in modules) {
                    let verified = VerifyModule(module)
                    if (!verified.ok) { throw IllegalStateException(verified.message) }
                }
            } finally { ClearPackageModules(modules) }
        }
    }

    @TestCase
    public func coalescedImportMapsOnlyOperandGenerics(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let ty = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetInt64Ty())
        let firstBinder = b.GetGenericTy("T")
        let secondBinder = b.GetGenericTy("U")
        let operand = b.GetGenericTy("AliasT")
        let canonical = b.CreateFunction(ty, "canonical", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<ArenaTypeRef>([firstBinder, secondBinder]))
        canonical.EnableAttr(Attribute.IMPORTED)
        let alias = canonical.Alias("alias")
        let id = canonical.id
        pkg.typeArena.SetFunctionAliasGenerics(id, alias.name, [operand.id])
        @Assert(alias.id, id)
        let canonicalParams = pkg.typeArena.ReadFunction(id).genericParams
        @Assert(canonicalParams.len, 2u32)
        @Expect(pkg.typeArena.DeclarationIdAt(canonicalParams, 0), firstBinder.id)
        @Expect(pkg.typeArena.DeclarationIdAt(canonicalParams, 1), secondBinder.id)
        let aliasParams = alias.GetGenericTypeParams()
        @Assert(aliasParams.size, 1i64)
        @Expect(aliasParams[0].id, operand.id)
        let mod = FixtureModule(pkg)
        try {
            let original = mod.GetOrInsertCGFunction(canonical)
            @Assert(original.genericParamsMap.size, 2i64)
            let emitted = mod.GetOrInsertCGFunction(alias)
            @Expect(emitted.signature.GetGenericParamIndices().size, 2i64)
            @Assert(emitted.genericParamsMap.size, 1i64)
            let mapped = emitted.genericParamsMap[operand.id]
            try (ir = IRBuilder2(mod)) {
                let first = unsafe { LLVMGetParam(emitted.GetRawFunction(), 0u32) }
                @Expect(mapped(ir).toUIntNative(), first.toUIntNative())
            }
        } finally { mod.Clear() }
    }

    @TestCase
    public func coalescedDefinitionPreservesEarlierImportGenerics(): Unit {
        let b = CGFixture(fixtureName)
        let param = b.GetInt64Ty()
        let ty = b.GetFuncTy(ArrayList<ArenaTypeRef>([param]), b.GetUnitTy())
        let aliasT = b.GetGenericTy("AliasT")
        let alias = b.CreateFunction(ty, "alias", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<ArenaTypeRef>([aliasT]))
        alias.EnableAttr(Attribute.IMPORTED)
        let types = b.pkg.typeArena
        let id = alias.id
        let original = types.ReadFunction(id)
        @Assert(!original.defined)
        var row = original
        row.name = types.InternString("@definition")
        row.genericParams = types.StoreDeclarationIds([b.GetGenericTy("T").id, b.GetGenericTy("U").id])
        types.SetFunction(id, row)
        let definition = b.FunctionReference(id)
        definition.Param(param, FixtureLocation(2))
        FixtureBody(definition).Entry().Exit()
        @Assert(definition.id, id)
        let current = types.ReadFunction(id)
        @Assert(current.defined && current.name != original.name)
        @Expect(types.FunctionGenericParams(id, current.name).len, 2u32)
        let preserved = types.FunctionGenericParams(id, original.name)
        @Assert(preserved.len, 1u32)
        @Expect(types.DeclarationIdAt(preserved, 0), aliasT.id)

        let mod = FixtureModule(b.pkg)
        try {
            let emitted = mod.GetOrInsertCGFunction(definition)
            @Expect(emitted.signature.GetGenericParamIndices().size, 2i64)
            @Expect(emitted.genericParamsMap.size, 2i64)
            @Expect(!emitted.genericParamsMap.contains(aliasT.id))
            let earlier = mod.GetOrInsertCGFunction(alias)
            @Expect(earlier.signature.GetGenericParamIndices().size, 2i64)
            @Expect(earlier.genericParamsMap.size, 1i64)
            @Expect(earlier.genericParamsMap.contains(aliasT.id))
            @Expect(refEq(earlier, mod.GetOrInsertCGFunction(alias)))
        } finally { mod.Clear() }
    }

    @TestCase
    public func releasedArenaDefinitionRetainsDefinitionAttributes(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy(), isCFunc: true),
            "released_definition", packageName: fixtureName)
        let entry = FixtureBody(fn).Entry()
        entry.Exit()
        let arena = FrozenPackage(pkg)
        let mod = FixtureModule(arena)
        try {
            let context = mod.GetCGContext().GetCGPkgContext()
            context.SetArenaOwners(ArrayList<SubCHIRPackage>([mod.GetCGContext().GetSubCHIRPackage()]))
            let id = fn.id
            arena.DetachBody(id)
            @Assert(mod.GetFrozenBody(fn).isNone())
            let emitted = mod.GetOrInsertCGFunction(fn)
            let raw = emitted.GetRawFunction()
            @Expect(emitted.signature.cFunc)
            @Expect(emitted.signature.LLVMType().toUIntNative(), unsafe { LLVMGlobalGetValueType(raw) }.toUIntNative())
            @Expect(unsafe { LLVMIsDeclaration(raw) }, 1)
            @Expect(HasAttributeAtIndex(raw, UInt32.Max, C2CJ_ATTR))
        } finally { mod.Clear() }
    }

    @TestCase
    public func arenaReadsUnregisteredStructAndDistinctGenericBinders(): Unit {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let record = c.CreateStructDef(fixtureName, "Record")
        record.AddField("value", c.GetInt64Ty())
        let recordTy = c.GetStructTy(record, ArrayList<ArenaTypeRef>())
        record.SetType(recordTy)
        let fn = FixtureFunction(c, "usesRecord", ArrayList<ArenaTypeRef>())
        let entry = FixtureBody(fn).Entry()
        let field = entry.Constant(c.GetInt64Ty(), 1u64)
        entry.Tuple(recordTy, [field])
        let first = c.GetGenericTy("T")
        var binder = first.row
        binder.binderId = pkg.typeArena.ReserveBinder()
        let second = c.TypeAt(pkg.typeArena.InternType(binder, []))
        let iface = c.CreateClassDef(fixtureName, "Bound", isClass: false)
        let bound = c.GetClassTy(iface, ArrayList<ArenaTypeRef>())
        iface.SetType(bound)
        second.decls.interner.SetGenericBounds(second.id, [bound.id])
        for (ty in [first, second]) {
            entry.Intrinsic(c.GetInt64Ty(), IntrinsicKind.SIZE_OF, inst: [ty])
        }
        entry.Exit()
        let arena = TakeFixture(pkg)
        let firstId = first.id
        let secondId = second.id
        let recordId = recordTy.id
        @Assert(!pkg.definitions.contains(record.id))
        @Assert(arena.typeArena.ReadType(firstId).binderId != arena.typeArena.ReadType(secondId).binderId)
        let symbols = ArenaCGDeclarations(arena)
        @Assert(symbols.TypeAt(recordId).IsStruct())
        let other = symbols.TypeAt(secondId)
        @Expect(other.GetIdentifier(), first.GetIdentifier())
        @Expect(other.row.modal, symbols.TypeAt(firstId).row.modal)
        @Assert(other != symbols.TypeAt(firstId))
        @Assert(other.GetUpperBounds()[0].id, bound.id)
    }

    @TestCase
    public func arenaTupleEmissionReadsFlatUsersWithoutValueUsers(): Unit {
        let ir = EmitSomeReturn()
        @Expect(ir.contains("sret("), true)
        @Expect(ir.split("\n").any({ line => line.contains("call ") && line.contains("@llvm.cj.alloca.generic") }), false)
    }

    @TestCase
    public func dynamicReceiverCopiesOnlyAtBodyEntry(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = b.GetClassTy(object, ArrayList<ArenaTypeRef>())
        object.SetType(objectTy)
        let fn = GenericReceiverStore(b, objectTy)
        let mod = FixtureModule(pkg)
        try {
            let id = fn.id
            let sigId = pkg.typeArena.ReadFunction(id).signature
            let emitter = mod.GetArenaLLVMDeclarations()
            let body = emitter.BuildCallSignature(sigId, declId: id)
            @Expect(body.HasHeaderedValueReceiver())
            @Expect(body.ReceiverNeedsValueCopy())
            @Expect(!body.ReceiverHasBasePtr())
            let wrapper = emitter.BuildCallSignature(sigId, declId: id, forWithTIWrapper: true)
            @Expect(wrapper.HasHeaderedValueReceiver())
            @Expect(!wrapper.ReceiverNeedsValueCopy())
            @Expect(wrapper.IsReceiverWrapper())
        } finally { mod.Clear() }
    }

    @TestCase
    public func unsizedStructArgumentUsesRuntimePayloadBarrier(): Unit {
        let b = CGFixture(fixtureName)
        let t = b.GetGenericTy("T")
        let item = b.CreateStructDef(fixtureName, "Item")
        item.EnableAttr(Attribute.GENERIC)
        item.AddGenericTypeParam(t)
        item.AddField("value", t)
        let ty = b.GetStructTy(item, ArrayList<ArenaTypeRef>([t]))
        item.SetType(ty)
        let caller = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy()), "box_item",
            packageName: fixtureName, genericTypeParams: ArrayList<ArenaTypeRef>([t]))
        let mod = FixtureModule(b.pkg)
        try {
            let fn = mod.GetOrInsertCGFunction(caller)
            let record = mod.GetArenaCGType(ty)
            @Assert(record.GetSize().isNone())
            try (ir = IRBuilder2(mod)) {
                ir.SetInsertCGFunction(fn)
                ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(fn.GetRawFunction(), "entry"))
                let raw = ir.CreateEntryAlloca(record.GetLLVMType(), name: "raw.payload")
                let _ = ir.FixFuncArg(CGValue(raw, record), record)
                ir.CreateRetVoid()
            }
            let body = mod.GetLLVMModule().getOrThrow().PrintToString().split("@box_item(")[1].split("\n}")[0]
            @Expect(body.contains("call void @llvm.cj.gcwrite.generic.payload("))
            @Expect(!body.contains("call void @llvm.memcpy"))
        } finally { mod.Clear() }
    }

    @TestCase
    public func projectedReceiverStoresPreserveBarrierKinds(): Unit {
        let ir = EmitReceiverStores()
        @Expect(ir.contains("call void @llvm.cj.gcread.generic(") ||
            ir.contains("call void @llvm.cj.assign.generic(") ||
            ir.contains("call void @llvm.cj.gcwrite.generic.payload("), true)
        // The generic receiver can publish its box using an unknown-strength intrinsic.
        let referenceIR = ir.split("@reference_init(")[1].split("\n}")[0]
        if (HasLLVMStoreCJStrength()) { @Expect(!referenceIR.contains("@llvm.cj.gcwrite.ref(")) }
    }

    @TestCase
    public func delegatedConstructorReceiverStoresUseStrongBarrier(): Unit {
        for (tryApply in [false, true]) {
            let ir = EmitDelegatedReceiverStores(tryApply)
            if (HasLLVMStoreCJStrength()) { @Expect(!ir.contains("@llvm.cj.gcwrite.ref(")) }
        }
    }

    @TestCase
    public func projectedOverrideParameterUnboxesUsingSourceSignature(): Unit {
        let ir = EmitOverrideUnbox()
        @Expect(ir.contains("define noundef i64 @override_unbox(i64 noundef %0, i64 noundef %1)"), true)
        @Expect(ir.contains("unbox.payload"), false)
    }

    @TestCase
    public func spawnUsesTheSecondExecuteClosureAlias(): Unit {
        let ir = EmitAliasedSpawn()
        var launches: Int64 = 0
        for (line in ir.split("\n") where line.contains("@CJ_MCC_NewCJThreadNoReturn(") &&
            line.contains("@execute_second")) {
            launches++
        }
        @Expect(launches, 2)
    }

    @TestCase
    public func warningLocationSurvivesProjection(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let fn = SplitFixture(b)
        let arena = FrozenPackage(pkg)
        let mod = FixtureModule(arena)
        try {
            mod.WithArenaBody(fn, mod.GetFrozenBody(fn).getOrThrow(), { body =>
                let projected = body.ExpressionAt(0)
                @Expect(projected.GetDebugLocation() == FixtureLocation(4), true)
                @Expect(ToRangeIfNotZero(projected.WarningLocation())[1], ToRangeIfNotZero(FixtureLocation(40))[1])
                @Expect(ToRangeIfNotZero(projected.WarningLocation())[1].begin.line, 40)
            })
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func runtimeConstraintsReportOnceAcrossSplitModules(): Unit {
        let frozen = EmitSplitDiagnostics()
        @Assert(frozen.size, 2)
        @Expect(frozen[0].errorMessage.contains("NoHeapAlloc"), true)
        @Expect(frozen[0].mainHint.range.begin.line, 40)
        @Expect(frozen[1].errorMessage.contains("NoWriteBarrierRec"), true)
        @Expect(frozen[1].mainHint.range.begin.line, 60)
    }

    private func ObserveBody(arena: ChirArenaPackage, fn: ArenaFunction): WeakRef<ChirFuncArena> {
        return WeakRef(arena.GetBody(fn.id).getOrThrow(), CleanupPolicy.EAGER)
    }

    @TestCase
    public func bodyIsDetachedAndReclaimableWithModuleAlive(): Unit {
        let (_, pkg, fn, lifted) = BuildArenaFixture()
        let arena = FrozenPackage(pkg)
        let id = lifted.id
        let mod = FixtureModule(arena)
        try {
            let observed = ObserveBody(arena, lifted)
            @Assert(arena.HasBody(id))
            EmitFunctionIR(mod, lifted)
            @Expect(arena.HasBody(id), false)
            for (_ in 0..3) { gc(heavy: true) }
            @Expect(observed.value.isNone(), true)
            @Expect(arena.HasBody(fn.id), true)
            @Expect(mod.GetLLVMModule().getOrThrow().PrintToString().contains("@lifted"), true)
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func importedBodyIsReclaimedBeforeOtherModuleFinishes(): Unit {
        let b = CGFixture(fixtureName)
        let pkg = b.pkg
        let leaf = SplitFixture(b)
        let arena = FrozenPackage(pkg)
        let id = leaf.id
        let observed = ObserveBody(arena, leaf)
        let context = SplitContext(arena, DiagnosticEngine())
        try {
            let parts = CHIRSplitter(context).SplitCHIRPackage()
            var ownerModule: Option<CGModule> = None
            var importerModule: Option<CGModule> = None
            var otherModule: Option<CGModule> = None
            for (part in parts) {
                let mod = CGModule(part, context)
                context.AddCGModule(mod)
                if (part.OwnsFunction(leaf)) {
                    @Assert(ownerModule.isNone())
                    ownerModule = Some(mod)
                } else if (!part.chirImportedInlineFuncs.isEmpty()) {
                    @Assert(importerModule.isNone())
                    importerModule = Some(mod)
                } else {
                    @Assert(otherModule.isNone())
                    otherModule = Some(mod)
                }
            }
            let ownerCG = ownerModule.getOrThrow()
            let importerCG = importerModule.getOrThrow()
            let otherCG = otherModule.getOrThrow()
            context.SetArenaOwners(parts)

            let started = SyncCounter(1)
            let resume = SyncCounter(1)
            let other = spawn {
                started.dec()
                resume.waitUntilZero()
                GenSubCHIRPackage(otherCG)
            }
            try {
                started.waitUntilZero()
                let owner = spawn { GenSubCHIRPackage(ownerCG) }
                owner.get()
                @Expect(arena.HasBody(id), false)
                for (_ in 0..3) { gc(heavy: true) }
                // Reading WeakRef.value creates a strong temporary. Confine it to
                // a completed worker before checking reclamation on this stack.
                let retained = spawn { observed.value.isSome() && importerCG.GetFrozenBody(leaf).isSome() }
                @Expect(retained.get(), true)
                let importer = spawn { GenSubCHIRPackage(importerCG) }
                importer.get()
                @Expect(importerCG.GetFrozenBody(leaf).isNone(), true)
                for (_ in 0..3) { gc(heavy: true) }
                @Expect(observed.value.isNone(), true)
                let pending = otherCG.GetCGContext().GetSubCHIRPackage().chirFuncs[0]
                @Expect(arena.HasBody(pending.id), true)
                let importedIR = importerCG.GetLLVMModule().getOrThrow().PrintToString()
                @Expect(importedIR.contains("define available_externally"), true)
                @Expect(importedIR.contains("@shared_leaf("), true)
            } finally {
                resume.dec()
                other.get()
            }
            context.CheckArenaEmissions()
        } finally {
            context.Clear()
        }
    }

    @TestCase
    public func closureAdapterFactoryEmitsFastPathAndColdSlowWrapper(): Unit {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let i64 = c.GetInt64Ty()

        let p0 = c.GetGenericTy("cc_p0", "cc_p0")
        let r0 = c.GetGenericTy("cc_r0", "cc_r0")
        let cgDef = c.CreateClassDef(fixtureName, "$Cg1")
        pkg.definitions.add(cgDef.id)
        cgDef.EnableAttr(Attribute.ABSTRACT)
        cgDef.AddGenericTypeParam(p0)
        cgDef.AddGenericTypeParam(r0)
        cgDef.SetType(c.GetClassTy(cgDef, ArrayList<ArenaTypeRef>([p0, r0])))
        let cgConcrete = c.GetClassTy(cgDef, ArrayList<ArenaTypeRef>([i64, i64]))

        let ciDef = c.CreateClassDef(fixtureName, "$CiF0llE")
        pkg.definitions.add(ciDef.id)
        ciDef.EnableAttr(Attribute.ABSTRACT)
        ciDef.SetSuperClassTy(cgConcrete)
        let ciTy = c.GetClassTy(ciDef, ArrayList<ArenaTypeRef>())
        ciDef.SetType(ciTy)

        let cwDef = c.CreateClassDef(fixtureName, "$Cw$CiF0llE")
        pkg.definitions.add(cwDef.id)
        cwDef.SetSuperClassTy(ciTy)
        cwDef.AddField("v", c.GetRefTy(cgConcrete))
        let cwTy = c.GetClassTy(cwDef, ArrayList<ArenaTypeRef>())
        cwDef.SetType(cwTy)

        let cwRef = c.GetRefTy(cwTy)
        let gMethod = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([cwRef, i64]), i64),
            "_CC$Cw$CiF0llE$g", srcCodeIdentifier: "$GenericVirtualFunc", packageName: fixtureName)
        let _ = gMethod.Param(cwRef, FixtureLocation(1))
        let gp1 = gMethod.Param(i64, FixtureLocation(1))
        let gEntry = FixtureBody(gMethod).Entry()
        let gSlot = gEntry.Allocate(c.GetRefTy(i64), i64)
        gSlot.ReturnSlot()
        gEntry.Store(gp1, gSlot)
        gEntry.Exit()
        cwDef.AddMethod(gMethod)

        let iMethod = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([cwRef, i64]), i64),
            "_CC$Cw$CiF0llE$i", srcCodeIdentifier: "$InstVirtualFunc", packageName: fixtureName)
        let _ = iMethod.Param(cwRef, FixtureLocation(2))
        let ip1 = iMethod.Param(i64, FixtureLocation(2))
        let iEntry = FixtureBody(iMethod).Entry()
        let iSlot = iEntry.Allocate(c.GetRefTy(i64), i64)
        iSlot.ReturnSlot()
        iEntry.Store(ip1, iSlot)
        iEntry.Exit()
        cwDef.AddMethod(iMethod)

        let cgRef = c.GetRefTy(cgConcrete)
        let ciRef = c.GetRefTy(ciTy)
        let slowWrap = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([cgRef]), ciRef),
            "_CC$Cw$CiF0llE$w", srcCodeIdentifier: "_CC$Cw$CiF0llE$w", packageName: fixtureName)
        slowWrap.EnableAttr(Attribute.COMPILER_ADD)
        slowWrap.EnableAttr(Attribute.NO_INLINE)
        let sParam = slowWrap.Param(cgRef, FixtureLocation(3))
        let sEntry = FixtureBody(slowWrap).Entry()
        let sRet = sEntry.Allocate(c.GetRefTy(ciRef), ciRef)
        sRet.ReturnSlot()
        let env = sEntry.Allocate(cwRef, cwTy)
        sEntry.StoreElementRef(sParam, env, ArrayList<UInt64>([0u64]))
        let sCast = sEntry.ClassStaticCast(ciRef, env)
        sEntry.Store(sCast, sRet)
        sEntry.Exit()

        let fastAdapt = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([cgRef]), ciRef),
            "_CC$Cw$CiF0llE$a", srcCodeIdentifier: "_CC$Cw$CiF0llE$a", packageName: fixtureName)
        fastAdapt.EnableAttr(Attribute.COMPILER_ADD)
        let aParam = fastAdapt.Param(cgRef, FixtureLocation(4))
        let aEntry = FixtureBody(fastAdapt).Entry()
        let aRet = aEntry.Allocate(c.GetRefTy(ciRef), ciRef)
        aRet.ReturnSlot()
        let slowCall = aEntry.Apply(ciRef, slowWrap, args: [aParam])
        aEntry.Store(slowCall, aRet)
        aEntry.Exit()

        let annotated = WithAnnotations(pkg, env: true, linkage: ChirLinkage.INTERNAL)
        let decls = ArenaCGDeclarations(annotated)
        // Closure conversion sets these roles after loading CHIR. The wire round
        // trip above only supplies the fixture's class annotations.
        let slow = decls.FindFunction("@_CC$Cw$CiF0llE$w")
        var slowRow = slow.row
        slowRow.closureAdapterKind = CLOSURE_ADAPTER_SLOW_WRAPPER
        annotated.typeArena.SetFunction(slow.id, slowRow)
        let fast = decls.FindFunction("@_CC$Cw$CiF0llE$a")
        var fastRow = fast.row
        fastRow.closureAdapterKind = CLOSURE_ADAPTER_FACTORY
        annotated.typeArena.SetFunction(fast.id, fastRow)
        let ir = EmitFixture(annotated, [slow, fast])
        @Expect(ir.contains("adapt.entry:"))
        @Expect(ir.contains("adapt.check.ti:"))
        @Expect(ir.contains("adapt.check.slot:"))
        @Expect(ir.contains("adapt.fast:"))
        @Expect(ir.contains("Closure<(Int64)->Int64>.ti"))
        @Expect(ir.contains("inlinehint"))
        @Expect(ir.contains("cold"))
        @Expect(ir.contains("noinline"))
    }

    @TestCase
    public func genericOnlyAutoEnvExplicitlyZeroesInstSlot(): Unit {
        let c = CGFixture(fixtureName)
        let pkg = c.pkg
        let i64 = c.GetInt64Ty()
        let envDef = c.CreateClassDef(fixtureName, "$ClGenericOnly")
        pkg.definitions.add(envDef.id)
        let envTy = c.GetClassTy(envDef, ArrayList<ArenaTypeRef>())
        envDef.SetType(envTy)

        let envRef = c.GetRefTy(envTy)
        let gMethod = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([envRef, i64]), i64),
            "_CC$ClGenericOnly$g", srcCodeIdentifier: "$GenericVirtualFunc", packageName: fixtureName)
        let _ = gMethod.Param(envRef, FixtureLocation(1))
        let gp1 = gMethod.Param(i64, FixtureLocation(1))
        let gEntry = FixtureBody(gMethod).Entry()
        let gSlot = gEntry.Allocate(c.GetRefTy(i64), i64)
        gSlot.ReturnSlot()
        gEntry.Store(gp1, gSlot)
        gEntry.Exit()
        envDef.AddMethod(gMethod)

        let maker = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(), envRef),
            "makeGenericEnv", srcCodeIdentifier: "makeGenericEnv", packageName: fixtureName)
        let mEntry = FixtureBody(maker).Entry()
        let mSlot = mEntry.Allocate(c.GetRefTy(envRef), envRef)
        mSlot.ReturnSlot()
        let obj = mEntry.Allocate(envRef, envTy)
        mEntry.Store(obj, mSlot)
        mEntry.Exit()

        let annotated = WithAnnotations(pkg, env: true, linkage: ChirLinkage.INTERNAL)
        let decls = ArenaCGDeclarations(annotated)
        let funcs = [decls.FindFunction("@makeGenericEnv")]
        let ir = EmitFixture(annotated, funcs)
        @Expect(ir.contains("getelementptr inbounds ptr, ptr addrspace(1)") ||
            ir.contains("getelementptr inbounds i8*, i8* addrspace(1)*"))
        @Expect(ir.contains(", i32 1"))
        @Expect(ir.contains("store ptr null, ptr addrspace(1)") ||
            ir.contains("store i8* null, i8* addrspace(1)*"))
    }
}
