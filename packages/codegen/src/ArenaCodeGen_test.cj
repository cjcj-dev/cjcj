package cjcj::codegen

import cjcj::basic.{Diagnostic, DiagnosticEngine}
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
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

private func FixtureFunction(builder: CHIRBuilder, name: String, args: ArrayList<Type>): Function {
    let fn = builder.CreateFunction(builder.context.GetFuncTy(args, builder.context.GetUnitTy()),
        name, srcCodeIdentifier: name, packageName: fixtureName)
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.SetDebugLocation(FixtureLocation(1))
    return fn
}

private func FixtureBody(builder: CHIRBuilder, fn: Function): FixtureGroup {
    let body = FixtureGroup(builder, fn)
    body.Block()
    return body
}

private func BuildArenaFixture(provenAdd!: Bool = false): (CHIRBuilder, Package, Function, Function) {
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
    let liftedEntry = FixtureBody(b, lifted).Entry()
    liftedEntry.Exit()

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
    let entry = body.Entry()
    let check = body.Block()
    let call = body.Block()
    let dispatch = body.Block()
    let raise = body.Block()
    let unwind = body.Block()
    let done = body.Block()
    unwind.SetExceptions(ArrayList<ClassType>())

    let dbg = entry.Debug(unit, n, "n")
    dbg.SetDebugLocation(FixtureLocation(5))
    let one = entry.Constant(i64, IntLiteral(i64, 1u64))
    let rhs = one
    let checked = entry.TryBinary(i64, ExprKind.ADD, n, rhs, check, unwind)
    checked.SetOverflowStrategy(OverflowStrategy.THROWING)
    if (provenAdd) { checked.Annotate(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1) }
    checked.SetDebugLocation(FixtureLocation(6))
    let sum = checked

    let debugSum = check.Debug(unit, sum, "sum")
    debugSum.SetDebugLocation(FixtureLocation(7))
    let ty = c.GetTupleTy(ArrayList<Type>([i64, i64]))
    check.Tuple(ty, ArrayList<FixtureOperand>([sum, rhs]))
    let record = b.CreateStructDef(fixtureName, "Record")
    pkg.AddStruct(record)
    record.AddInstanceVar(MemberVarInfo("value", i64))
    let recordTy = c.GetStructTy(record, ArrayList<Type>())
    record.SetType(recordTy)
    check.Tuple(recordTy, ArrayList<FixtureOperand>([sum]))

    let choice = b.CreateEnumDef(fixtureName, "Choice")
    pkg.AddEnum(choice)
    let choiceTy = c.GetEnumTy(choice, ArrayList<Type>())
    choice.SetType(choiceTy)
    choice.AddCtor(EnumCtorInfo("Empty", ArrayList<Type>(), funcType: c.GetFuncTy(ArrayList<Type>(), choiceTy)))
    choice.AddCtor(EnumCtorInfo("Full", ArrayList<Type>([i64]), funcType: c.GetFuncTy(ArrayList<Type>([i64]), choiceTy)))
    let tag = check.Constant(c.GetBoolTy(), BoolLiteral(true))
    check.Tuple(choiceTy, ArrayList<FixtureOperand>([tag, sum]))
    check.Intrinsic(i64, FixtureIntrinsic(kind: IntrinsicKind.SIZE_OF, instTypeArgs: ArrayList<Type>([i64])))
    check.Apply(unit, lifted, args: ArrayList<FixtureOperand>([sum]))
    check.Apply(unit, heapCall)
    check.Apply(unit, localCall)
    check.MultiBranch(sum, done, ArrayList<UInt64>([0, 1, 2]), ArrayList<FixtureBlock>([call, raise, call]))
    call.TryApply(unit, lifted, FixtureCall(args: ArrayList<FixtureOperand>([sum])), dispatch, unwind)
    let invoke = dispatch.TryInvoke(unit, FixtureDispatch(method, receiver,
        FixtureCall(thisType: Some(receiverTy))), done, unwind)
    invoke.SetOffset(0)
    raise.RaiseException(receiver, unwind)
    unwind.Exit()
    done.Exit()
    return (b, pkg, fn, lifted)
}

private func FixtureModule(pkg: Package, arena: ChirArenaPackage,
    debug!: Bool = false, optimization!: OptimizationLevel = OptimizationLevel.O0): CGModule {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.enableCompileDebug = debug
    options.optimizationLevel = optimization
    let diag = DiagnosticEngine()
    let context = TestCodeGenContext(pkg, options, false, diag, arenaPackage: Some(arena))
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

private func EmitFixture(pkg: Package, functions: Array<Function>,
    debug!: Bool = false): String {
    let arena = FixturePackage(pkg, freeze: true, metadata: false)
    let mod = FixtureModule(pkg, arena, debug: debug)
    try {
        for (fn in functions) {
            EmitFunctionIR(mod, fn)
        }
        return VerifiedFixtureIR(mod)
    } finally {
        mod.Clear()
    }
}

private func EmitSomeReturn(): String {
    let c = CHIRContext()
    let b = CHIRBuilder(c)
    let pkg = b.CreatePackage(fixtureName)
    let t = c.GetGenericTy("T")
    let args = ArrayList<Type>([t])
    let choice = b.CreateEnumDef(fixtureName, "Choice")
    pkg.AddEnum(choice)
    choice.AddGenericTypeParam(t)
    choice.EnableAttr(Attribute.GENERIC)
    let ty = c.GetEnumTy(choice, args)
    choice.SetType(ty)
    choice.AddCtor(EnumCtorInfo("Some", args, funcType: c.GetFuncTy(args, ty)))
    choice.AddCtor(EnumCtorInfo("None", ArrayList<Type>(), funcType: c.GetFuncTy(ArrayList<Type>(), ty)))
    let fn = b.CreateFunction(c.GetFuncTy(args, ty), "makeSome", packageName: fixtureName)
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.AddGenericTypeParam(t)
    let value = b.CreateParameter(t, FixtureLocation(1), fn)
    let entry = FixtureBody(b, fn).Entry()
    let slot = entry.Allocate(c.GetRefTy(ty), ty)
    let ret = slot
    ret.ReturnSlot()
    let tag = entry.Constant(c.GetBoolTy(), BoolLiteral(true))
    let tuple = entry.Tuple(ty, ArrayList<FixtureOperand>([tag, value]))
    entry.Store(tuple, ret)
    entry.Exit()

    let arena = FixturePackage(pkg, freeze: true, metadata: false)
    let mod = FixtureModule(pkg, arena, optimization: OptimizationLevel.O2)
    try {
        let reader = mod.GetFrozenBody(mod.FixtureFunction(fn)).getOrThrow()
        mod.WithArenaBody(mod.FixtureFunction(fn), reader, { body =>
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

private func GenericReceiverStore(b: CHIRBuilder, objectTy: ClassType): Function {
    let c = b.context
    let t = c.GetGenericTy("T")
    let item = b.CreateStructDef(fixtureName, "Item")
    item.EnableAttr(Attribute.GENERIC)
    item.AddGenericTypeParam(t)
    item.AddInstanceVar(MemberVarInfo("value", t))
    let itemTy = c.GetStructTy(item, ArrayList<Type>([t]))
    item.SetType(itemTy)
    let holder = b.CreateClassDef(fixtureName, "Holder")
    holder.SetSuperClassTy(objectTy)
    let holderTy = c.GetClassTy(holder, ArrayList<Type>())
    holder.SetType(holderTy)
    holder.AddInstanceVar(MemberVarInfo("item", c.GetRefTy(c.GetBoxTy(itemTy))))
    let holderRef = c.GetRefTy(holderTy)
    let fn = FixtureFunction(b, "store_this", ArrayList<Type>([itemTy, holderRef]))
    item.AddMethod(fn)
    fn.SetOuterDeclaredOrExtendedDef(item)
    let receiver = b.CreateParameter(itemTy, FixtureLocation(2), fn)
    let dest = b.CreateParameter(holderRef, FixtureLocation(2), fn)
    let entry = FixtureBody(b, fn).Entry()
    entry.StoreElementRef(receiver, dest, ArrayList<UInt64>([0]))
    entry.Exit()
    return fn
}

private func ReferenceReceiverStore(b: CHIRBuilder, objectTy: ClassType): Function {
    let c = b.context
    let reference = b.CreateClassDef("std.core", "Reference", "Reference")
    reference.SetSuperClassTy(objectTy)
    let referenceTy = c.GetClassTy(reference, ArrayList<Type>())
    reference.SetType(referenceTy)
    let refTy = c.GetRefTy(referenceTy)
    reference.AddInstanceVar(MemberVarInfo("_value", refTy))
    let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([refTy, refTy]), refTy), "reference_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    fn.SetDebugLocation(FixtureLocation(1))
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    fn.SetOuterDeclaredOrExtendedDef(reference)
    reference.AddMethod(fn)
    let receiver = b.CreateParameter(refTy, FixtureLocation(2), fn)
    let value = b.CreateParameter(refTy, FixtureLocation(2), fn)
    let entry = FixtureBody(b, fn).Entry()
    let slot = entry.Allocate(c.GetRefTy(refTy), refTy)
    let ret = slot
    ret.ReturnSlot()
    entry.Store(receiver, ret)
    let load = entry.Load(refTy, ret)
    let path = ArrayList<UInt64>([0])
    entry.StoreElementRef(value, receiver, path)
    entry.StoreElementRef(value, load, path)
    entry.StoreElementRef(receiver, value, path)
    entry.Exit()
    return fn
}

private func EmitReceiverStores(): String {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let object = b.CreateClassDef("std.core", "Object", "Object")
    let objectTy = b.context.GetClassTy(object, ArrayList<Type>())
    object.SetType(objectTy)
    return EmitFixture(pkg, [GenericReceiverStore(b, objectTy), ReferenceReceiverStore(b, objectTy)])
}

private func EmitDelegatedReceiverStores(tryApply: Bool): String {
    let c = CHIRContext()
    let b = CHIRBuilder(c)
    let pkg = b.CreatePackage(fixtureName)
    let object = b.CreateClassDef("std.core", "Object", "Object")
    let objectTy = c.GetClassTy(object, ArrayList<Type>())
    object.SetType(objectTy)
    let reference = b.CreateClassDef("std.core", "Reference", "Reference")
    reference.SetSuperClassTy(objectTy)
    let referenceTy = c.GetClassTy(reference, ArrayList<Type>())
    reference.SetType(referenceTy)
    let refTy = c.GetRefTy(referenceTy)
    reference.AddInstanceVar(MemberVarInfo("_value", refTy))

    let callee = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([refTy]), refTy), "delegated_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    callee.EnableAttr(Attribute.IMPORTED)
    callee.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    callee.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    callee.SetOuterDeclaredOrExtendedDef(reference)
    reference.AddMethod(callee)
    b.CreateParameter(refTy, FixtureLocation(2), callee)

    let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([refTy, refTy]), refTy), "delegating_init",
        srcCodeIdentifier: "init", packageName: fixtureName)
    fn.SetDebugLocation(FixtureLocation(1))
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    fn.SetOuterDeclaredOrExtendedDef(reference)
    reference.AddMethod(fn)
    let receiver = b.CreateParameter(refTy, FixtureLocation(2), fn)
    let other = b.CreateParameter(refTy, FixtureLocation(2), fn)
    let body = FixtureBody(b, fn)
    var block = body.Entry()
    let slot = block.Allocate(c.GetRefTy(refTy), refTy)
    let ret = slot
    ret.ReturnSlot()
    block.Store(receiver, ret)
    let unwind: Option<FixtureBlock> = if (tryApply) {
        let handler = body.Block()
        handler.SetExceptions(ArrayList<ClassType>())
        handler.Exit()
        Some(handler)
    } else { None }

    for (target in [receiver, other]) {
        let args = FixtureCall(args: ArrayList<FixtureOperand>([target]))
        let delegated: FixtureInst = if (let Some(handler) <- unwind) {
            let normal = body.Block()
            let call = block.TryApply(refTy, callee, args, normal, handler)
            block = normal
            call
        } else {
            let call = block.Apply(refTy, callee, args)
            call
        }
        block.StoreElementRef(other, delegated, ArrayList<UInt64>([0]))
    }
    block.Exit()
    return EmitFixture(pkg, [fn])
}

private func EmitOverrideUnbox(): String {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let c = b.context
    let i64 = c.GetInt64Ty()
    let boxed = c.GetRefTy(c.GetBoxTy(i64))
    let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([i64, boxed]), i64), "override_unbox",
        packageName: fixtureName)
    fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    fn.SetOverrideSrcFuncType(c.GetFuncTy(ArrayList<Type>([i64, i64]), i64))
    b.CreateParameter(i64, FixtureLocation(2), fn)
    let param = b.CreateParameter(boxed, FixtureLocation(2), fn)
    let entry = FixtureBody(b, fn).Entry()
    let slot = entry.Allocate(c.GetRefTy(i64), i64)
    let ret = slot
    ret.ReturnSlot()
    let unbox = entry.UnBoxToValue(i64, param)
    entry.Store(unbox, ret)
    entry.Exit()
    return EmitFixture(pkg, [fn])
}

private func BuildSpawnExceptionFixture(b: CHIRBuilder): Unit {
    let c = b.context
    let exception = b.CreateClassDef("std.core", "SpawnException")
    let exceptionTy = c.GetClassTy(exception, ArrayList<Type>())
    exception.SetType(exceptionTy)
    let exceptionRef = c.GetRefTy(exceptionTy)
    let initTy = c.GetFuncTy(ArrayList<Type>([exceptionRef]), exceptionRef)
    let exceptionInit = b.CreateFunction(initTy, "_CNat14SpawnException6<init>Hv", packageName: "std.core")
    exceptionInit.EnableAttr(Attribute.IMPORTED)
    exceptionInit.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
    exceptionInit.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
    exceptionInit.SetOuterDeclaredOrExtendedDef(exception)
    exception.AddMethod(exceptionInit)
}

private func EmitAliasedSpawn(): String {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let c = b.context
    let closure = b.CreateClassDef(fixtureName, "Closure")
    let closureTy = c.GetClassTy(closure, ArrayList<Type>())
    closure.SetType(closureTy)
    let closureRef = c.GetRefTy(closureTy)
    let signature = ArrayList<Type>([closureRef])
    let first = FixtureFunction(b, "execute_first", signature)
    let second = FixtureFunction(b, "execute_second", signature)
    for (alias in [first, second]) {
        alias.SetRawMangledName("raw_execute")
        b.CreateParameter(closureRef, FixtureLocation(2), alias)
        let entry = FixtureBody(b, alias).Entry()
        entry.Exit()
    }
    BuildSpawnExceptionFixture(b)

    let fn = FixtureFunction(b, "launch", signature)
    let object = b.CreateParameter(closureRef, FixtureLocation(2), fn)
    let body = FixtureBody(b, fn)
    let entry = body.Entry()
    let done = body.Block()
    let unwind = body.Block()
    unwind.SetExceptions(ArrayList<ClassType>())
    entry.Spawn(closureRef, object, closure: second)
    entry.TrySpawn(closureRef, object, done, unwind, closure: second)
    for (block in [done, unwind]) { block.Exit() }
    return EmitFixture(pkg, [first, second, fn])
}

private func FixtureConstraintOperations(builder: CHIRBuilder, entry: FixtureBlock, heapLocation!: Bool = true,
    barrierLocation!: Bool = true): Unit {
    let c = builder.context
    let object = builder.CreateClassDef(fixtureName, "ObjectWithRef")
    c.GetCurPackage().getOrThrow().AddClass(object)
    let ty = c.GetClassTy(object, ArrayList<Type>())
    object.SetType(ty)
    let refTy = c.GetRefTy(ty)
    object.AddInstanceVar(MemberVarInfo("child", refTy))
    let allocation = entry.Allocate(refTy, ty)
    if (heapLocation) {
        allocation.SetDebugLocation(FixtureLocation(4))
        allocation.SetDebugLocationInfoForWarning(FixtureLocation(40))
    }
    let value = allocation
    let store = entry.StoreElementRef(value, value, ArrayList<UInt64>([0]))
    if (barrierLocation) {
        store.SetDebugLocation(FixtureLocation(6))
        store.SetDebugLocationInfoForWarning(FixtureLocation(60))
    }
}

private func SplitFixture(builder: CHIRBuilder): Function {
    let c = builder.context
    let leaf = FixtureFunction(builder, "shared_leaf", ArrayList<Type>())
    leaf.SetLinkTypeInfo(BasicLinkage.INTERNAL)
    leaf.EnableAttr(Attribute.NO_HEAP_ALLOC)
    leaf.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
    let entry = FixtureBody(builder, leaf).Entry()
    FixtureConstraintOperations(builder, entry)
    entry.Exit()

    let i64 = c.GetInt64Ty()
    for (name in ["caller_a", "caller_b", "unrelated_worker"]) {
        let fn = FixtureFunction(builder, name, ArrayList<Type>())
        let block = FixtureBody(builder, fn).Entry()
        // Keep the large callers in separate splitter clusters.
        let padding = if (name == "unrelated_worker") { 750 } else { 300 }
        for (i in 0..padding) {
            block.Constant(i64, IntLiteral(i64, UInt64(i)))
        }
        if (name != "unrelated_worker") {
            block.Apply(c.GetUnitTy(), leaf)
        }
        block.Exit()
    }
    return leaf
}

private func SplitContext(pkg: Package, diag: DiagnosticEngine,
    arena: ChirArenaPackage): CGPkgContext {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.outputMode = OutputMode.STATIC_LIB
    options.aggressiveParallelCompile = MaybeUInt64(3)
    options.jobs = MaybeUInt64(3)
    options.optimizationLevel = OptimizationLevel.O2
    return TestCodeGenContext(pkg, options, false, diag, arenaPackage: Some(arena))
}

private func EmitSplitDiagnostics(): Array<Diagnostic> {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let leaf = SplitFixture(b)
    let diag = DiagnosticEngine().ForkForBody()
    let arena = FixturePackage(pkg, freeze: true, metadata: false)
    let context = SplitContext(pkg, diag, arena)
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("dispatch")
        let unit = context.GetUnitTy()
        let owner = builder.CreateClassDef("dispatch", "Equal", isClass: false)
        owner.EnableAttr(Attribute.GENERIC)
        let formal = context.GetGenericTy("Equal.T", "T")
        let declaration = context.GetClassTy(owner, ArrayList<Type>([formal]))
        owner.AddGenericTypeParam(formal)
        owner.SetType(declaration)
        let maybe = ModalInfo(CHIRMode.MAYBE)
        let methodType = context.GetFuncTy(ArrayList<Type>([
            context.GetRefTy(context.WithModal(declaration, maybe)), context.WithModal(formal, maybe)]), unit)
        let method = builder.CreateFunction(methodType, "_CNEqual", srcCodeIdentifier: "equal",
            packageName: "dispatch")
        method.SetOuterDeclaredOrExtendedDef(owner)
        owner.AddMethod(method)

        let actual = context.GetGenericTy("Array.T", "T")
        let modalActual = context.GetGenericTy("Array.T", "T", modal: maybe)
        let instantiated = context.GetClassTy(owner, ArrayList<Type>([actual]))
        let receiverClass = if (inherited) {
            let child = builder.CreateClassDef("dispatch", "Equatable", isClass: false)
            child.EnableAttr(Attribute.GENERIC)
            let childFormal = context.GetGenericTy("Equatable.T", "T")
            child.AddGenericTypeParam(childFormal)
            child.SetType(context.GetClassTy(child, ArrayList<Type>([childFormal])))
            child.AddImplementedInterfaceTy(context.GetClassTy(owner, ArrayList<Type>([childFormal])))
            context.GetClassTy(child, ArrayList<Type>([actual]), modal: maybe)
        } else {
            instantiated
        }
        let receiver = context.GetRefTy(receiverClass)
        let callerType = context.GetFuncTy(ArrayList<Type>([receiver, actual]), unit)
        let caller = builder.CreateFunction(callerType, "_CNcaller", packageName: "dispatch")
        let group = FixtureGroup(builder, caller)
        let block = group.Block()
        group.SetEntryBlock(block)
        let object = builder.CreateParameter(receiver, INVALID_LOCATION, caller)
        let arg = builder.CreateParameter(actual, INVALID_LOCATION, caller)
        let call = FixtureDispatch(method, object,
            FixtureCall(args: ArrayList<FixtureOperand>([arg]), thisType: Some(modalActual)))
        let invoke = block.Invoke(unit, call)
        block.Exit()
        let arena = FixturePackage(pkg, freeze: true)
        let body = arena.GetBody(arena.FindFunctionId(caller).getOrThrow()).getOrThrow()
        let decls = ArenaCGDeclarations(arena)
        let state = ArenaEmitState(body, decls.FunctionReference(body.FunctionId()), decls)
        let parent = state.ExpressionAt(invoke.id).GetOuterType(decls)
        @Expect(parent.GetClassDef().id, arena.typeArena.BoundDefinition(owner).getOrThrow())
        let args = parent.GetTypeArgs()
        @Assert(args.size, 1)
        @Expect(args[0].GetDataType(decls).id == arena.typeArena.BoundType(actual).getOrThrow())
    }

    @TestCase
    public func landingPadAttachesPersonalityToRetainedImport(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let mod = FixtureModule(pkg, FixturePackage(pkg, freeze: true, metadata: false))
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let i64 = b.context.GetInt64Ty()
        let fn = FixtureFunction(b, "overshift", ArrayList<Type>([i64, i64]))
        let lhs = b.CreateParameter(i64, FixtureLocation(2), fn)
        let rhs = b.CreateParameter(i64, FixtureLocation(2), fn)
        let entry = FixtureBody(b, fn).Entry()
        entry.Binary(ExprKind.LSHIFT, i64, lhs, rhs)
        entry.Exit()

        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let mod = FixtureModule(pkg, arena)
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
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = c.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        c.SetObjectTy(Some(objectTy))
        object.EnableAttr(Attribute.IMPORTED)
        pkg.AddImportedClass(object)
        let base = b.CreateClassDef(fixtureName, "Resource", "Resource")
        let baseTy = c.GetClassTy(base, ArrayList<Type>())
        base.SetType(baseTy)
        base.SetSuperClassTy(objectTy)
        base.AddInstanceVar(MemberVarInfo("descriptor", c.GetInt64Ty()))
        pkg.AddClass(base)
        let file = b.CreateClassDef(fixtureName, "File", "File")
        let fileTy = c.GetClassTy(file, ArrayList<Type>())
        file.SetType(fileTy)
        file.SetSuperClassTy(baseTy)
        file.SetDebugLocation(FixtureLocation(2))
        file.AddInstanceVar(MemberVarInfo("closed", c.GetBoolTy()))
        pkg.AddClass(file)

        let refTy = c.GetRefTy(fileTy)
        let finalizer = FixtureFunction(b, "finalizeFile", ArrayList<Type>([refTy]))
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        finalizer.SetOuterDeclaredOrExtendedDef(file)
        file.AddMethod(finalizer)
        b.CreateParameter(refTy, FixtureLocation(3), finalizer)
        let method = FixtureFunction(b, "inspectFile", ArrayList<Type>([refTy]))
        method.SetOuterDeclaredOrExtendedDef(file)
        file.AddMethod(method)
        b.CreateParameter(refTy, FixtureLocation(4), method)
        let entry = FixtureBody(b, method).Entry()
        entry.Exit()

        @Assert(fileTy.GetInstantiatedMemberTys(b).size, 2)
        let arena = FixturePackage(pkg)
        ArenaMarkClassHasInited().RunOnPackage(arena)
        SyncArenaDeclarationsToColdPackage(arena, pkg, b)
        @Assert(refEq(file.GetType().getOrThrow(), fileTy))
        @Assert(file.GetDirectInstanceVarNum(), 2)
        let mod = FixtureModule(pkg, arena, debug: true)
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
                let b = CHIRBuilder(CHIRContext())
                let pkg = b.CreatePackage(fixtureName)
                let ty = if (op == ExprKind.DIV) { b.context.GetInt64Ty() } else { b.context.GetUInt64Ty() }
                let fn = FixtureFunction(b, "divide", ArrayList<Type>([ty, ty]))
                let left = b.CreateParameter(ty, FixtureLocation(2), fn)
                let right = b.CreateParameter(ty, FixtureLocation(2), fn)
                let body = FixtureBody(b, fn)
                let entry = body.Entry()
                let success = body.Block()
                let unwind = body.Block()
                unwind.SetExceptions(ArrayList<ClassType>())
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let ty = b.context.GetInt64Ty()
        let fn = FixtureFunction(b, "remainder", ArrayList<Type>([ty, ty]))
        let left = b.CreateParameter(ty, FixtureLocation(2), fn)
        let divisor = b.CreateParameter(ty, FixtureLocation(2), fn)
        let body = FixtureBody(b, fn)
        let entry = body.Entry()
        let right: FixtureOperand = if (constant) {
            let literal = entry.Constant(ty, IntLiteral(ty, 7u64))
            literal
        } else { divisor }
        let success = body.Block()
        let unwind = body.Block()
        unwind.SetExceptions(ArrayList<ClassType>())
        let rem = entry.TryBinary(ty, ExprKind.MOD, left, right, success, unwind)
        rem.SetOverflowStrategy(OverflowStrategy.THROWING)
        success.Exit()
        unwind.Exit()
        let mod = FixtureModule(pkg, FixturePackage(pkg, freeze: true, metadata: false), optimization: level)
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
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let ty = c.GetInt64Ty()
        let fn = FixtureFunction(b, "negate", ArrayList<Type>([ty]))
        let input = b.CreateParameter(ty, FixtureLocation(1), fn)
        let body = FixtureBody(b, fn)
        let entry = body.Entry()
        let success = body.Block()
        let unwind = body.Block()
        unwind.SetExceptions(ArrayList<ClassType>())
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
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let ty = c.GetInt64Ty()
        let arrayTy = c.GetRefTy(c.GetVArrayTy(ty, 4))
        let fn = FixtureFunction(b, "getVArrayElement", ArrayList<Type>([arrayTy, ty]))
        let array = b.CreateParameter(arrayTy, FixtureLocation(1), fn)
        let index = b.CreateParameter(ty, FixtureLocation(1), fn)
        let entry = FixtureBody(b, fn).Entry()
        let get = entry.Intrinsic(ty, FixtureIntrinsic(kind: IntrinsicKind.VARRAY_GET,
            args: ArrayList<FixtureOperand>([array, index])))
        get.Annotate(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, if (check) { 1u64 } else { 0u64 })
        entry.Exit()

        let name = "_CNat25IndexOutOfBoundsException6<init>Hv"
        let def = b.CreateClassDef(fixtureName, "IndexOutOfBoundsException")
        let exTy = c.GetClassTy(def, ArrayList<Type>())
        def.SetType(exTy)
        pkg.AddClass(def)
        let exRef = c.GetRefTy(exTy)
        let _ = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([exRef]), exRef), name, packageName: fixtureName)
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let mod = FixtureModule(pkg, arena)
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
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let ty = c.GetInt8Ty()
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([ty]), ty), "divideBySeven", packageName: fixtureName)
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let input = b.CreateParameter(ty, FixtureLocation(1), fn)
        let entry = FixtureBody(b, fn).Entry()
        let slot = entry.Allocate(c.GetRefTy(ty), ty)
        let ret = slot
        ret.ReturnSlot()
        let seven = entry.Constant(ty, IntLiteral(ty, 7u64))
        let quotient = entry.Binary(ExprKind.DIV, ty, input, seven, overflowStrategy: OverflowStrategy.THROWING)
        entry.Store(quotient, ret)
        entry.Exit()
        let ir = EmitFixture(pkg, [fn])
        @Expect(ir.contains("sdiv i8"))
        @Expect(!ir.contains("CreateArithmeticException_msg.cold."))
        @Expect(!ir.contains("CreateOverflowException_msg.cold."))
    }

    @TestCase
    public func arenaCodeGenSucceedsAfterReleasingFixture(): Unit {
        let (b, pkg, fn, lifted) = BuildArenaFixture()
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let i64 = b.context.GetInt64Ty()
        let tuple = b.context.GetTupleTy(ArrayList<Type>([i64, i64]))
        let tupleId = arena.typeArena.ImportType(tuple)
        ReleaseFixtureBodies(pkg)

        let mod = FixtureModule(pkg, arena)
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        for (name in ["productionFirst", "productionSecond"]) {
            let fn = FixtureFunction(b, name, ArrayList<Type>())
            let entry = FixtureBody(b, fn).Entry()
            let exit = entry.Exit()
            exit.SetDebugLocation(FixtureLocation(7))
        }
        BuildPackageInitFixture(b, pkg)
        let frozen = FixturePackage(pkg, freeze: true)
        let defined = pkg.GetGlobalFunctionsRef().toArray().filter({ fn => frozen.FindFunctionId(fn).isSome() })
        if (detach) { ReleaseFixtureBodies(pkg) }
        let arena = if (detach) { Some(frozen) } else { None<ChirArenaPackage> }
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.enableCompileDebug = true
        let diag = DiagnosticEngine()
        let modules = TestGenPackageModules(pkg, options, false, diag, arenaPackage: arena)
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
            let b = CHIRBuilder(CHIRContext())
            let pkg = b.CreatePackage(fixtureName)
            BuildPackageInitFixture(b, pkg)
            let record = b.CreateStructDef(fixtureName, "MetadataRecord")
            record.AddInstanceVar(MemberVarInfo("value", b.context.GetInt64Ty()))
            record.SetType(b.context.GetStructTy(record, ArrayList<Type>()))
            pkg.AddStruct(record)
            let ty = b.context.GetRefTy(b.context.GetAnyTy().getOrThrow())
            let root = b.CreateGlobalVar(b.context.GetRefTy(ty), "retained_root", srcCodeIdentifier: "retained_root")
            root.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
            root.SetInitFunc(pkg.GetPackageInitFunc().getOrThrow())
            let options = GlobalOptions()
            @Assert(ParseTargetTriple(options, target))
            options.outputMode = OutputMode.STATIC_LIB
            let modules = TestGenPackageModules(pkg, options, false, DiagnosticEngine())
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

    private func BuildPackageInitFixture(b: CHIRBuilder, pkg: Package): Unit {
        let initFn = FixtureFunction(b, "_CGP18arena_codegen_testiiHv", ArrayList<Type>())
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let initEntry = FixtureBody(b, initFn).Entry()
        initFn.SetType(b.context.GetFuncTy(ArrayList<Type>(), b.context.GetVoidTy()))
        initEntry.Exit()
        pkg.SetPackageInitFunc(initFn)

        // The package reset wrapper calls this implicit std.core declaration.
        let c = b.context
        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = c.GetClassTy(anyDef, ArrayList<Type>())
        anyDef.SetType(anyTy)
        c.SetAnyTy(anyTy)
        let ptr = c.GetCPointerTy(c.GetUnitTy())
        let args = ArrayList<Type>([c.GetRefTy(anyTy), c.GetCPointerTy(c.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(c.GetFuncTy(args, c.GetInt32Ty()), "reportResetFailureV1",
            srcCodeIdentifier: "reportResetFailureV1", packageName: "std.core")
        report.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        report.EnableAttr(Attribute.IMPORTED)
    }

    private func EmitArenaConstraintDiagnostics(constraints: Array<Attribute>, callsLeaf: Bool,
        synthesizedLeaf!: Bool = false, rootHasLocation!: Bool = true): Array<Diagnostic> {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        BuildPackageInitFixture(b, pkg)
        let leaf = FixtureFunction(b, "arena_constraint_leaf", ArrayList<Type>())
        if (synthesizedLeaf) { leaf.SetDebugLocation(DebugLocation()) }
        let entry = FixtureBody(b, leaf).Entry()
        FixtureConstraintOperations(b, entry, heapLocation: !synthesizedLeaf)
        entry.Exit()
        let root = FixtureFunction(b, "arena_constraint_root", ArrayList<Type>())
        if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
        for (attr in constraints) { root.EnableAttr(attr) }
        let rootEntry = FixtureBody(b, root).Entry()
        if (callsLeaf) {
            rootEntry.Apply(b.context.GetUnitTy(), leaf)
        }
        rootEntry.Exit()
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        CaptureArenaDeclarationMetadata(arena, pkg)
        let leafId = arena.FindFunctionId(leaf).getOrThrow()
        @Assert(arena.HasBody(leafId))
        ReleaseFixtureBodies(pkg)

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
            let b = CHIRBuilder(CHIRContext())
            let pkg = b.CreatePackage(fixtureName)
            BuildPackageInitFixture(b, pkg)
            let leaf = FixtureFunction(b, "constraint_leaf", ArrayList<Type>())
            leaf.SetDebugLocation(DebugLocation())
            let leafEntry = FixtureBody(b, leaf).Entry()
            FixtureConstraintOperations(b, leafEntry, heapLocation: false, barrierLocation: false)
            leafEntry.Exit()
            let root = FixtureFunction(b, "constraint_root", ArrayList<Type>())
            if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
            root.EnableAttr(Attribute.NO_HEAP_ALLOC)
            root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            let rootEntry = FixtureBody(b, root).Entry()
            rootEntry.Apply(b.context.GetUnitTy(), leaf)
            rootEntry.Exit()

            let diag = DiagnosticEngine().ForkForBody()
            let arena = FixturePackage(pkg, freeze: true, metadata: false)
            CaptureArenaDeclarationMetadata(arena, pkg)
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let fn = FixtureFunction(b, "flush_failure", ArrayList<Type>())
        fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
        fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        let entry = FixtureBody(b, fn).Entry()
        FixtureConstraintOperations(b, entry, heapLocation: false)
        entry.Exit()
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let id = arena.FindFunctionId(fn).getOrThrow()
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

    private func CreateImportedVirtualWrapper(b: CHIRBuilder, pkg: Package, arena: ChirArenaPackage): Function {
        let c = b.context
        let base = b.CreateClassDef("imported", "Readable", "Readable", isClass: false)
        let baseTy = c.GetClassTy(base, ArrayList<Type>())
        base.SetType(baseTy)
        let record = b.CreateStructDef("imported", "_CN6ReaderE")
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        record.AddImplementedInterfaceTy(baseTy)
        base.EnableAttr(Attribute.IMPORTED)
        record.EnableAttr(Attribute.IMPORTED)
        let abstractSig = c.GetFuncTy(ArrayList<Type>([c.GetRefTy(baseTy)]), c.GetUnitTy())
        let abstractFn = b.CreateFunction(abstractSig, "baseRead", srcCodeIdentifier: "read", packageName: "imported")
        abstractFn.EnableAttr(Attribute.ABSTRACT)
        abstractFn.EnableAttr(Attribute.PUBLIC)
        abstractFn.EnableAttr(Attribute.IMPORTED)
        base.AddMethod(abstractFn)
        let rawSig = c.GetFuncTy(ArrayList<Type>([recordTy]), c.GetUnitTy())
        let raw = b.CreateFunction(rawSig, "_CN4readHv", srcCodeIdentifier: "read", packageName: "imported")
        raw.EnableAttr(Attribute.PUBLIC)
        raw.EnableAttr(Attribute.IMPORTED)
        record.AddMethod(raw)
        let methods: Array<(CustomTypeDef, Type, Function, FuncType)> = [
            (base, baseTy, abstractFn, abstractSig), (record, recordTy, raw, rawSig)
        ]
        for ((def, ty, fn, sig) in methods) {
            let table = VTableInDef()
            table.AddNewItemToTypeVTable(baseTy, VirtualMethodInfo(FuncSigInfo(sig, funcName: "read"), Some(fn),
                fn.GetAttributeInfo(), sig, ty, c.GetUnitTy()))
            def.SetVTable(table)
            arena.typeArena.ImportDefinition(def)
        }
        ArenaVTable(arena, b).CreateWrapperBodies(ArrayList<CustomTypeDef>([base, record]))
        let types = arena.typeArena
        let tables = types.ReadDefinition(types.ImportDefinition(record)).vtables
        let table = types.ReadVTable(types.DeclarationIdAt(tables, 0))
        let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        let id = slot.implementation
        let declaration = arena.GetBody(id).getOrThrow()
        SyncArenaDeclarationsToColdPackage(arena, pkg, b)
        let wrapper = pkg.TryGetGlobalFunc(types.ReadString(types.ReadFunction(id).name)).getOrThrow()
        // Exercise an arena containing a bodyless declaration record beside a defined caller.
        // Declaration sync discards these records when installing the canonical shells.
        arena.RegisterFunctionId(wrapper, id)
        arena.AddFunctionBody(id, declaration)
        return wrapper
    }

    @TestCase
    public func genPackageModulesKeepsImportedWrapperAndForeignCFunctionAsDeclarations(): Unit {
        for (width in [1u64, 3u64]) {
            let b = CHIRBuilder(CHIRContext())
            let c = b.context
            let pkg = b.CreatePackage(fixtureName)
            BuildPackageInitFixture(b, pkg)
            BuildSpawnExceptionFixture(b)
            let arena = FixturePackage(pkg, metadata: false)
            let wrapper = CreateImportedVirtualWrapper(b, pkg, arena)
            let cDecl = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy(), isCFunc: true),
                "private_foreign", packageName: fixtureName)
            cDecl.EnableAttr(Attribute.PRIVATE)
            cDecl.EnableAttr(Attribute.FOREIGN)
            cDecl.SetLinkTypeInfo(BasicLinkage.EXTERNAL_WEAK)
            let cId = arena.typeArena.ImportFunctionDecl(cDecl)
            arena.RegisterFunctionId(cDecl, cId)
            let wrapperId = arena.FindFunctionId(wrapper).getOrThrow()
            @Assert(wrapper.GetWrappedRawMethod().isSome() && wrapper.TestAttr(Attribute.IMPORTED))
            @Assert(!arena.typeArena.ReadFunction(wrapperId).defined)
            @Assert(arena.GetBody(wrapperId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
            @Assert(arena.GetBody(cId).isNone())
            let args = wrapper.GetFuncType().getOrThrow().GetParamTypes()
            let caller = FixtureFunction(b, "uses_declarations", args)
            let receiver = b.CreateParameter(args[0], FixtureLocation(2), caller)
            let entry = FixtureBody(b, caller).Entry()
            // Spawn materializes a function pointer without invoking the virtual receiver ABI.
            entry.Spawn(args[0], receiver, closure: wrapper)
            entry.Apply(c.GetUnitTy(), cDecl)
            entry.Exit()
            let callerId = arena.typeArena.ImportFunctionDecl(caller)
            arena.RegisterFunctionId(caller, callerId)
            let functionCount = arena.FunctionCount()
            let body = FixtureFunctionBody(pkg, caller, arena.typeArena)
            let wrapperSlot = arena.typeArena.ReadFunction(wrapperId)
            arena.AddFunctionBody(callerId, body)
            CaptureArenaDeclarationMetadata(arena, pkg)
            @Expect(arena.FunctionCount(), functionCount)
            let symbols = ArenaCGDeclarations(arena)
            @Expect(symbols.FunctionReference(wrapperId, wrapperSlot.name).GetIdentifier() == wrapper.GetIdentifier())
            @Expect(arena.FunctionCount(), functionCount)
            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = ArchType.X86_64
            options.outputMode = OutputMode.STATIC_LIB
            options.aggressiveParallelCompile = MaybeUInt64(width)
            options.jobs = MaybeUInt64(width)
            let diag = DiagnosticEngine()
            let modules = TestGenPackageModules(pkg, options, false, diag, arenaPackage: Some(arena))
            try {
                // Three requested splits are capped by the two executable CHIR functions.
                @Expect(modules.size, min(Int64(width), 2))
                @Expect(arena.FindFunctionId(wrapper), Some(wrapperId))
                @Expect(arena.FindFunctionId(cDecl), Some(cId))
                @Expect(arena.HasBody(wrapperId))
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let ty = b.context.GetFuncTy(ArrayList<Type>(), b.context.GetInt64Ty())
        let canonical = b.CreateFunction(ty, "canonical", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<GenericType>([GenericType("T"), GenericType("U")]))
        let operand = GenericType("AliasT")
        let alias = b.CreateFunction(ty, "alias", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<GenericType>([operand]))
        canonical.EnableAttr(Attribute.IMPORTED)
        alias.EnableAttr(Attribute.IMPORTED)
        let arena = FixturePackage(pkg)
        let mod = FixtureModule(pkg, arena)
        try {
            let id = arena.typeArena.BoundFunction(canonical).getOrThrow()
            @Assert(arena.typeArena.BoundFunction(alias), Some(id))
            @Assert(arena.typeArena.ReadFunction(id).genericParams.len, 2u32)
            let emitted = mod.GetOrInsertCGFunction(alias)
            @Expect(emitted.signature.GetGenericParamIndices().size, 2i64)
            @Assert(emitted.genericParamsMap.size, 1i64)
            let mapped = emitted.genericParamsMap[mod.FixtureType(operand).id]
            try (ir = IRBuilder2(mod)) {
                let first = unsafe { LLVMGetParam(emitted.GetRawFunction(), 0u32) }
                @Expect(mapped(ir).toUIntNative(), first.toUIntNative())
            }
        } finally { mod.Clear() }
    }

    @TestCase
    public func coalescedDefinitionPreservesEarlierImportGenerics(): Unit {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage(fixtureName)
        let param = b.context.GetInt64Ty()
        let ty = b.context.GetFuncTy(ArrayList<Type>([param]), b.context.GetUnitTy())
        let aliasT = GenericType("AliasT")
        let alias = b.CreateFunction(ty, "alias", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<GenericType>([aliasT]))
        alias.EnableAttr(Attribute.IMPORTED)
        b.CreateParameter(param, FixtureLocation(1), alias)
        let types = ChirTypeArena()
        let id = types.ImportFunctionDecl(alias)
        let original = types.ReadFunction(id)
        @Assert(!original.defined)

        let definition = b.CreateFunction(ty, "definition", rawMangledName: "shared", packageName: "dep",
            genericTypeParams: ArrayList<GenericType>([GenericType("T"), GenericType("U")]))
        definition.EnableAttr(Attribute.IMPORTED)
        b.CreateParameter(param, FixtureLocation(2), definition)
        FixtureBody(b, definition).Entry().Exit()
        @Assert(types.ImportFunctionDecl(definition), id)
        let current = types.ReadFunction(id)
        @Assert(current.defined && current.name != original.name)
        @Expect(types.FunctionGenericParams(id, current.name).len, 2u32)
        let preserved = types.FunctionGenericParams(id, original.name)
        @Assert(preserved.len, 1u32)
        @Expect(types.DeclarationIdAt(preserved, 0), types.BoundType(aliasT).getOrThrow())
    }

    @TestCase
    public func releasedArenaDefinitionRetainsDefinitionAttributes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage(fixtureName)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy(), isCFunc: true),
            "released_definition", packageName: fixtureName)
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let entry = FixtureBody(b, fn).Entry()
        entry.Exit()
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let mod = FixtureModule(pkg, arena)
        try {
            let context = mod.GetCGContext().GetCGPkgContext()
            context.SetArenaOwners(ArrayList<SubCHIRPackage>([mod.GetCGContext().GetSubCHIRPackage()]))
            let id = arena.FindFunctionId(fn).getOrThrow()
            arena.DetachBody(id)
            ReleaseFixtureBodies(pkg)
            @Assert(mod.GetFrozenBody(mod.FixtureFunction(fn)).isNone())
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
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let record = b.CreateStructDef(fixtureName, "Record")
        record.AddInstanceVar(MemberVarInfo("value", c.GetInt64Ty()))
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        let fn = FixtureFunction(b, "usesRecord", ArrayList<Type>())
        let entry = FixtureBody(b, fn).Entry()
        let field = entry.Constant(c.GetInt64Ty(), IntLiteral(c.GetInt64Ty(), 1u64))
        entry.Tuple(recordTy, ArrayList<FixtureOperand>([field]))
        let first = c.GetGenericTy("T")
        let second = GenericType("T")
        let iface = b.CreateClassDef(fixtureName, "Bound", isClass: false)
        let bound = c.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(bound)
        second.SetUpperBounds(ArrayList<Type>([bound]))
        for (ty in [first, second]) {
            entry.Intrinsic(c.GetInt64Ty(), FixtureIntrinsic(kind: IntrinsicKind.SIZE_OF, instTypeArgs: ArrayList<Type>([ty])))
        }
        entry.Exit()
        let arena = FixturePackage(pkg, freeze: true, metadata: false,
            extraTypes: [recordTy, first, second])
        let firstId = arena.typeArena.ImportType(first)
        let secondId = arena.typeArena.ImportType(second)
        let recordId = arena.typeArena.ImportType(recordTy)
        ReleaseFixtureBodies(pkg)
        @Assert(pkg.GetAllStructDef().isEmpty())
        @Assert(arena.typeArena.ReadType(firstId).binderId != arena.typeArena.ReadType(secondId).binderId)
        let symbols = ArenaCGDeclarations(arena)
        @Assert(symbols.TypeAt(recordId).IsStruct())
        let other = symbols.TypeAt(secondId)
        @Expect(other.GetIdentifier(), first.GetIdentifier())
        @Expect(other.row.modal, symbols.TypeAt(firstId).row.modal)
        @Assert(other != symbols.TypeAt(firstId))
        @Assert(other.GetUpperBounds()[0].id, arena.typeArena.BoundType(bound).getOrThrow())
    }

    @TestCase
    public func arenaTupleEmissionReadsFlatUsersWithoutValueUsers(): Unit {
        let ir = EmitSomeReturn()
        @Expect(ir.contains("sret("), true)
        @Expect(ir.split("\n").any({ line => line.contains("call ") && line.contains("@llvm.cj.alloca.generic") }), false)
    }

    @TestCase
    public func dynamicReceiverCopiesOnlyAtBodyEntry(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let object = b.CreateClassDef("std.core", "Object", "Object")
        let objectTy = b.context.GetClassTy(object, ArrayList<Type>())
        object.SetType(objectTy)
        let fn = GenericReceiverStore(b, objectTy)
        let arena = FixturePackage(pkg)
        let mod = FixtureModule(pkg, arena)
        try {
            let id = arena.FindFunctionId(fn).getOrThrow()
            let sigId = arena.typeArena.ReadFunction(id).signature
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
    public func projectedReceiverStoresPreserveBarrierKinds(): Unit {
        let ir = EmitReceiverStores()
        @Expect(ir.contains("call void @llvm.cj.gcread.generic(") ||
            ir.contains("call void @llvm.cj.assign.generic(") ||
            ir.contains("call void @llvm.cj.gcwrite.generic.payload("), true)
        var strong: Int64 = 0
        var weak: Int64 = 0
        for (line in ir.split("\n") where line.contains("@llvm.cj.gcwrite.ref(")) {
            if (line.contains("i32 1)")) { strong++ }
            if (line.contains("i32 2)")) { weak++ }
        }
        @Expect(strong, 2)
        @Expect(weak, 1)
    }

    @TestCase
    public func delegatedConstructorReceiverStoresUseStrongBarrier(): Unit {
        for (tryApply in [false, true]) {
            let ir = EmitDelegatedReceiverStores(tryApply)
            let writes = ArrayList<String>()
            for (line in ir.split("\n") where line.contains("@llvm.cj.gcwrite.ref(") &&
                !line.startsWith("declare ")) {
                writes.add(line)
            }
            @Assert(writes.size, 2)
            @Expect(writes[0].contains("i32 1)"), true)
            @Expect(writes[1].contains("i32 2)"), true)
        }
    }

    @TestCase
    public func projectedOverrideParameterUnboxesUsingSourceSignature(): Unit {
        let ir = EmitOverrideUnbox()
        @Expect(ir.contains("define i64 @override_unbox(i64"), true)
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
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let fn = SplitFixture(b)
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let mod = FixtureModule(pkg, arena)
        try {
            mod.WithArenaBody(mod.FixtureFunction(fn), mod.GetFrozenBody(mod.FixtureFunction(fn)).getOrThrow(), { body =>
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

    private func ObserveBody(arena: ChirArenaPackage, fn: Function): WeakRef<ChirFuncArena> {
        return WeakRef(arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow(), CleanupPolicy.EAGER)
    }

    @TestCase
    public func bodyIsDetachedAndReclaimableWithModuleAlive(): Unit {
        let (_, pkg, fn, lifted) = BuildArenaFixture()
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let id = arena.FindFunctionId(lifted).getOrThrow()
        let mod = FixtureModule(pkg, arena)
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

    @TestCase
    public func importedBodyIsReclaimedBeforeOtherModuleFinishes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let leaf = SplitFixture(b)
        let arena = FixturePackage(pkg, freeze: true, metadata: false)
        let id = arena.FindFunctionId(leaf).getOrThrow()
        let observed = ObserveBody(arena, leaf)
        let context = SplitContext(pkg, DiagnosticEngine(), arena)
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
                @Expect(observed.value.isSome(), true)
                let importer = spawn { GenSubCHIRPackage(importerCG) }
                importer.get()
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
}
