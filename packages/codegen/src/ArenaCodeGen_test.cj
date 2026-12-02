package cjcj::codegen

import cjcj::basic.{Diagnostic, DiagnosticEngine}
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, GlobalOptions, MaybeUInt64, OptimizationLevel, OutputMode, TripleInfo}
import cjcj::utils.OverflowStrategy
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
    pkg.AddStruct(record)
    record.AddInstanceVar(MemberVarInfo("value", i64))
    let recordTy = c.GetStructTy(record, ArrayList<Type>())
    record.SetType(recordTy)
    check.AppendNonTerminatorExpression(b.CreateTuple(recordTy, ArrayList<Value>([sum]), check))

    let choice = b.CreateEnumDef(fixtureName, "Choice")
    pkg.AddEnum(choice)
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

private func FixtureModule(b: CHIRBuilder, pkg: Package, arena: Option<ChirArenaPackage>,
    debug!: Bool = false, optimization!: OptimizationLevel = OptimizationLevel.O0): CGModule {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.enableCompileDebug = debug
    options.optimizationLevel = optimization
    let diag = DiagnosticEngine()
    let context = CGPkgContext(CHIRData(b.context, pkg), options, false, NoHeapAllocChecker(diag),
        NoWriteBarrierRecChecker(diag), CachedMangleMap(), arenaPackage: arena)
    let part = SubCHIRPackage(1)
    for (fn in pkg.GetGlobalFunctionsRef()) {
        if (let Some(frozen) <- arena) {
            if (frozen.FindFunctionId(fn).isSome()) { part.AddFunction(fn) }
        } else if (fn.IsFuncWithBody()) { part.AddFunction(fn) }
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

private func EmitFixture(b: CHIRBuilder, pkg: Package, functions: Array<Function>, useArena: Bool,
    debug!: Bool = false): String {
    let arena: Option<ChirArenaPackage> = if (useArena) { Some(ChirArenaPackage.BuildFromLegacyPackage(pkg)) } else { None }
    let mod = FixtureModule(b, pkg, arena, debug: debug)
    try {
        for (fn in functions) {
            if (useArena) { b.context.FreeMemoryInFunc(fn.GetBody().getOrThrow()) }
            EmitFunctionIR(mod, fn)
        }
        return VerifiedFixtureIR(mod)
    } finally {
        mod.Clear()
    }
}

private func EmitSomeReturn(useArena: Bool): String {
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
    let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
    let slot = b.CreateAllocate(c.GetRefTy(ty), ty, entry)
    let ret = slot.GetResult().getOrThrow()
    fn.SetReturnValue(ret)
    let tag = b.CreateConstant(c.GetBoolTy(), BoolLiteral(true), entry)
    let tuple = b.CreateTuple(ty, ArrayList<Value>([tag.GetResult().getOrThrow(), value]), entry)
    entry.AppendExpressions(ArrayList<Expression>([slot, tag, tuple, b.CreateStore(tuple.GetResult().getOrThrow(), ret, entry)]))
    entry.AppendTerminator(b.CreateExit(None, entry))

    let arena: Option<ChirArenaPackage> = if (useArena) { Some(ChirArenaPackage.BuildFromLegacyPackage(pkg)) } else { None }
    let mod = FixtureModule(b, pkg, arena, optimization: OptimizationLevel.O2)
    try {
        if (let Some(reader) <- mod.GetFrozenBody(fn)) {
            mod.WithArenaBody(fn, reader, { body =>
                let projected = body.BlockAt(body.Root().entry).GetExpressionsRef()[2]
                let result = projected.GetResult().getOrThrow()
                @Assert(result.GetUsers().isEmpty())
                EmitFunctionIR(mod, fn)
            })
        } else {
            EmitFunctionIR(mod, fn)
        }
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
    let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
    entry.AppendNonTerminatorExpression(b.CreateStoreElementRef(receiver, dest, ArrayList<UInt64>([0]), entry))
    entry.AppendTerminator(b.CreateExit(None, entry))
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
    let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
    let slot = b.CreateAllocate(c.GetRefTy(refTy), refTy, entry)
    let ret = slot.GetResult().getOrThrow()
    fn.SetReturnValue(ret)
    entry.AppendExpressions(ArrayList<Expression>([slot, b.CreateStore(receiver, ret, entry)]))
    let load = b.CreateLoad(refTy, ret, entry)
    entry.AppendNonTerminatorExpression(load)
    let path = ArrayList<UInt64>([0])
    entry.AppendNonTerminatorExpression(b.CreateStoreElementRef(value, receiver, path, entry))
    entry.AppendNonTerminatorExpression(b.CreateStoreElementRef(value, load.GetResult().getOrThrow(), path, entry))
    entry.AppendNonTerminatorExpression(b.CreateStoreElementRef(receiver, value, path, entry))
    entry.AppendTerminator(b.CreateExit(None, entry))
    return fn
}

private func EmitReceiverStores(useArena: Bool): String {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let object = b.CreateClassDef("std.core", "Object", "Object")
    let objectTy = b.context.GetClassTy(object, ArrayList<Type>())
    object.SetType(objectTy)
    return EmitFixture(b, pkg, [GenericReceiverStore(b, objectTy), ReferenceReceiverStore(b, objectTy)], useArena)
}

private func EmitDelegatedReceiverStores(useArena: Bool, tryApply: Bool): String {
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
    var block = body.GetEntryBlock().getOrThrow()
    let slot = b.CreateAllocate(c.GetRefTy(refTy), refTy, block)
    let ret = slot.GetResult().getOrThrow()
    fn.SetReturnValue(ret)
    block.AppendExpressions(ArrayList<Expression>([slot, b.CreateStore(receiver, ret, block)]))
    let unwind: Option<Block> = if (tryApply) {
        let handler = b.CreateBlock(body)
        handler.SetExceptions(ArrayList<ClassType>())
        handler.AppendTerminator(b.CreateExit(None, handler))
        Some(handler)
    } else { None }

    for (target in [receiver, other]) {
        let args = FuncCallContext(args: ArrayList<Value>([target]))
        let delegated: Expression = if (let Some(handler) <- unwind) {
            let normal = b.CreateBlock(body)
            let call = b.CreateTryApply(refTy, callee, args, normal, handler, block)
            block.AppendTerminator(call)
            block = normal
            call
        } else {
            let call = b.CreateApply(refTy, callee, args, block)
            block.AppendNonTerminatorExpression(call)
            call
        }
        block.AppendNonTerminatorExpression(b.CreateStoreElementRef(other, delegated.GetResult().getOrThrow(),
            ArrayList<UInt64>([0]), block))
    }
    block.AppendTerminator(b.CreateExit(None, block))
    return EmitFixture(b, pkg, [fn], useArena)
}

private func EmitOverrideUnbox(useArena: Bool): String {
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
    let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
    let slot = b.CreateAllocate(c.GetRefTy(i64), i64, entry)
    let ret = slot.GetResult().getOrThrow()
    fn.SetReturnValue(ret)
    let unbox = b.CreateUnBoxToValue(i64, param, entry)
    entry.AppendExpressions(ArrayList<Expression>([slot, unbox, b.CreateStore(unbox.GetResult().getOrThrow(), ret, entry)]))
    entry.AppendTerminator(b.CreateExit(None, entry))
    return EmitFixture(b, pkg, [fn], useArena)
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

private func EmitAliasedSpawn(useArena: Bool): String {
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
        let entry = FixtureBody(b, alias).GetEntryBlock().getOrThrow()
        entry.AppendTerminator(b.CreateExit(None, entry))
    }
    BuildSpawnExceptionFixture(b)

    let fn = FixtureFunction(b, "launch", signature)
    let object = b.CreateParameter(closureRef, FixtureLocation(2), fn)
    let body = FixtureBody(b, fn)
    let entry = body.GetEntryBlock().getOrThrow()
    let done = b.CreateBlock(body)
    let unwind = b.CreateBlock(body)
    unwind.SetExceptions(ArrayList<ClassType>())
    let spawnExpr = b.CreateSpawn(closureRef, object, entry)
    spawnExpr.SetExecuteClosure(second)
    entry.AppendNonTerminatorExpression(spawnExpr)
    let trySpawn = b.CreateTrySpawn(closureRef, object, done, unwind, entry)
    trySpawn.SetExecuteClosure(second)
    entry.AppendTerminator(trySpawn)
    for (block in [done, unwind]) { block.AppendTerminator(b.CreateExit(None, block)) }
    return EmitFixture(b, pkg, [first, second, fn], useArena)
}

private func FixtureConstraintOperations(builder: CHIRBuilder, entry: Block, heapLocation!: Bool = true,
    barrierLocation!: Bool = true): Unit {
    let c = builder.context
    let object = builder.CreateClassDef(fixtureName, "ObjectWithRef")
    c.GetCurPackage().getOrThrow().AddClass(object)
    let ty = c.GetClassTy(object, ArrayList<Type>())
    object.SetType(ty)
    let refTy = c.GetRefTy(ty)
    object.AddInstanceVar(MemberVarInfo("child", refTy))
    let allocation = builder.CreateAllocate(refTy, ty, entry)
    if (heapLocation) {
        allocation.SetDebugLocation(FixtureLocation(4))
        allocation.SetDebugLocationInfoForWarning(FixtureLocation(40))
    }
    entry.AppendNonTerminatorExpression(allocation)
    let value = allocation.GetResult().getOrThrow()
    let store = builder.CreateStoreElementRef(value, value, ArrayList<UInt64>([0]), entry)
    if (barrierLocation) {
        store.SetDebugLocation(FixtureLocation(6))
        store.SetDebugLocationInfoForWarning(FixtureLocation(60))
    }
    entry.AppendNonTerminatorExpression(store)
}

private func SplitFixture(builder: CHIRBuilder): Function {
    let c = builder.context
    let leaf = FixtureFunction(builder, "shared_leaf", ArrayList<Type>())
    leaf.SetLinkTypeInfo(BasicLinkage.INTERNAL)
    leaf.EnableAttr(Attribute.NO_HEAP_ALLOC)
    leaf.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
    let entry = FixtureBody(builder, leaf).GetEntryBlock().getOrThrow()
    FixtureConstraintOperations(builder, entry)
    entry.AppendTerminator(builder.CreateExit(None, entry))

    let i64 = c.GetInt64Ty()
    for (name in ["caller_a", "caller_b", "unrelated_worker"]) {
        let fn = FixtureFunction(builder, name, ArrayList<Type>())
        let block = FixtureBody(builder, fn).GetEntryBlock().getOrThrow()
        // Keep the large callers in separate splitter clusters.
        let padding = if (name == "unrelated_worker") { 750 } else { 300 }
        for (i in 0..padding) {
            block.AppendNonTerminatorExpression(builder.CreateConstant(i64, IntLiteral(i64, UInt64(i)), block))
        }
        if (name != "unrelated_worker") {
            block.AppendNonTerminatorExpression(builder.CreateApply(c.GetUnitTy(), leaf, FuncCallContext(), block))
        }
        block.AppendTerminator(builder.CreateExit(None, block))
    }
    return leaf
}

private func SplitContext(b: CHIRBuilder, pkg: Package, diag: DiagnosticEngine,
    arena: Option<ChirArenaPackage>): CGPkgContext {
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = ArchType.X86_64
    options.outputMode = OutputMode.STATIC_LIB
    options.aggressiveParallelCompile = MaybeUInt64(3)
    options.jobs = MaybeUInt64(3)
    options.optimizationLevel = OptimizationLevel.O2
    return CGPkgContext(CHIRData(b.context, pkg), options, false, NoHeapAllocChecker(diag),
        NoWriteBarrierRecChecker(diag), CachedMangleMap(), arenaPackage: arena)
}

private func EmitSplitDiagnostics(useArena: Bool): Array<Diagnostic> {
    let b = CHIRBuilder(CHIRContext())
    let pkg = b.CreatePackage(fixtureName)
    let leaf = SplitFixture(b)
    let diag = DiagnosticEngine().ForkForBody()
    let arena: Option<ChirArenaPackage> = if (useArena) { Some(ChirArenaPackage.BuildFromLegacyPackage(pkg)) } else { None }
    let context = SplitContext(b, pkg, diag, arena)
    let parts = CHIRSplitter(context).SplitCHIRPackage()
    let heap = context.GetNoHeapAllocChecker()
    let barrier = context.GetNoWriteBarrierRecChecker()
    heap.RunOnPackage(pkg)
    barrier.RunOnPackage(pkg)
    heap.BeginDeferredReports()
    barrier.BeginDeferredReports()
    try {
        for (part in parts) { context.AddCGModule(CGModule(part, context)) }
        if (!context.IsSharedForImport(leaf)) { throw IllegalStateException("expected a split importer") }
        if (useArena) {
            context.SetArenaOwners(parts)
            for (fn in pkg.GetGlobalFuncsWithBody()) { b.context.FreeMemoryInFunc(fn.GetBody().getOrThrow()) }
        }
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
    private func EmitControlFlow(useArena: Bool): String {
        let (b, pkg, fn, lifted) = BuildArenaFixture()
        return EmitFixture(b, pkg, [lifted, fn], useArena, debug: true)
    }

    @TestCase
    public func frozenEmitterMatchesLegacy(): Unit {
        let legacy = EmitControlFlow(false)
        @Expect(legacy.contains("switch i64"), true)
        @Expect(legacy.contains("llvm.sadd.with.overflow"), true)
        @Expect(legacy.contains("invoke"), true)
        @Expect(legacy.contains("landingpad"), true)
        @Expect(legacy.contains("!DILocation"), true)
        @Expect(legacy.contains("@heap_method"), true)
        @Expect(legacy.contains("@local_method"), true)
        @Expect(EmitControlFlow(true), legacy)
    }

    @TestCase
    public func arenaCodeGenSucceedsWithAllLegacyBodiesDetached(): Unit {
        let (legacyBuilder, legacyPkg, legacyFn, legacyLifted) = BuildArenaFixture()
        let legacy = EmitFixture(legacyBuilder, legacyPkg, [legacyLifted, legacyFn], false)
        let (b, pkg, fn, lifted) = BuildArenaFixture()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let i64 = b.context.GetInt64Ty()
        let tuple = b.context.GetTupleTy(ArrayList<Type>([i64, i64]))
        let tupleId = arena.typeArena.ImportType(tuple)
        for (decl in pkg.GetGlobalFunctionsRef()) {
            if (let Some(body) <- decl.GetBody()) { b.context.FreeMemoryInFunc(body) }
            decl.DestroyFuncBody()
            @Assert(decl.GetBody().isNone())
        }

        let mod = FixtureModule(b, pkg, Some(arena))
        try {
            let symbols = mod.GetCGContext().GetCGPkgContext().arenaSymbols.getOrThrow()
            @Assert(refEq(symbols.TypeAt(tupleId), tuple))
            for (definition in [lifted, fn]) { EmitFunctionIR(mod, definition) }
            let ir = VerifiedFixtureIR(mod)
            @Expect(ir.contains("landingpad token"), true)
            @Expect(ir.contains("__cj_personality_v0$"), true)
            @Expect(ir, legacy)
        } finally { mod.Clear() }
    }

    private func ProductionFixtureIR(detach: Bool): String {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        for (name in ["productionFirst", "productionSecond"]) {
            let fn = FixtureFunction(b, name, ArrayList<Type>())
            let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
            let exit = b.CreateExit(None, entry)
            exit.SetDebugLocation(FixtureLocation(7))
            entry.AppendTerminator(exit)
        }
        BuildPackageInitFixture(b, pkg)
        let defined = pkg.GetGlobalFuncsWithBody()
        let arena: Option<ChirArenaPackage> = if (detach) {
            let frozen = ChirArenaPackage.BuildFromLegacyPackage(pkg)
            for (fn in pkg.GetGlobalFunctionsRef()) {
                fn.DestroyFuncBody()
                @Assert(fn.GetBody().isNone())
            }
            Some(frozen)
        } else { None }
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.enableCompileDebug = true
        let diag = DiagnosticEngine()
        let modules = GenPackageModules(CHIRData(b.context, pkg), options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), arenaPackage: arena)
        try {
            @Assert(modules.size, 1)
            let mod = modules[0]
            let verified = VerifyModule(mod)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            var emitted = 0
            for (fn in defined) {
                try (name = unsafe { LibC.mallocCString(GetCodeGenGlobalName(fn)) }.asResource()) {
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

    private func BuildPackageInitFixture(b: CHIRBuilder, pkg: Package): Unit {
        let initFn = FixtureFunction(b, "_CGP18arena_codegen_testiiHv", ArrayList<Type>())
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let initEntry = FixtureBody(b, initFn).GetEntryBlock().getOrThrow()
        initFn.ReplaceReturnValue(None, b)
        initEntry.AppendTerminator(b.CreateExit(None, initEntry))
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
        let entry = FixtureBody(b, leaf).GetEntryBlock().getOrThrow()
        FixtureConstraintOperations(b, entry, heapLocation: !synthesizedLeaf)
        entry.AppendTerminator(b.CreateExit(None, entry))
        let root = FixtureFunction(b, "arena_constraint_root", ArrayList<Type>())
        if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
        for (attr in constraints) { root.EnableAttr(attr) }
        let rootEntry = FixtureBody(b, root).GetEntryBlock().getOrThrow()
        if (callsLeaf) {
            rootEntry.AppendNonTerminatorExpression(
                b.CreateApply(b.context.GetUnitTy(), leaf, FuncCallContext(), rootEntry))
        }
        rootEntry.AppendTerminator(b.CreateExit(None, rootEntry))
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        CaptureArenaDeclarationMetadata(arena, pkg)
        let leafId = arena.FindFunctionId(leaf).getOrThrow()
        @Assert(arena.HasBody(leafId))
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            b.context.FreeMemoryInFunc(fn.GetBody().getOrThrow())
            fn.DestroyFuncBody()
        }
        @Assert(leaf.GetBody().isNone() && root.GetBody().isNone())

        let diag = DiagnosticEngine().ForkForBody()
        let heap = ArenaNoHeapAllocChecker(diag)
        let barrier = ArenaNoWriteBarrierRecChecker(diag)
        heap.RunOnPackage(arena)
        barrier.RunOnPackage(arena)
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        let modules = GenPackageModules(CHIRData(b.context, pkg), options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), arenaPackage: Some(arena), arenaNoHeapAllocChecker: Some(heap),
            arenaNoWriteBarrierRecChecker: Some(barrier))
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
    public func legacyCodeGenConstraintDiagnosticsUseRootLocationOrReportWithoutPosition(): Unit {
        for (rootHasLocation in [true, false]) {
            let b = CHIRBuilder(CHIRContext())
            let pkg = b.CreatePackage(fixtureName)
            BuildPackageInitFixture(b, pkg)
            let leaf = FixtureFunction(b, "legacy_constraint_leaf", ArrayList<Type>())
            leaf.SetDebugLocation(DebugLocation())
            let leafEntry = FixtureBody(b, leaf).GetEntryBlock().getOrThrow()
            FixtureConstraintOperations(b, leafEntry, heapLocation: false, barrierLocation: false)
            leafEntry.AppendTerminator(b.CreateExit(None, leafEntry))
            let root = FixtureFunction(b, "legacy_constraint_root", ArrayList<Type>())
            if (!rootHasLocation) { root.SetDebugLocation(DebugLocation()) }
            root.EnableAttr(Attribute.NO_HEAP_ALLOC)
            root.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
            let rootEntry = FixtureBody(b, root).GetEntryBlock().getOrThrow()
            rootEntry.AppendNonTerminatorExpression(b.CreateApply(b.context.GetUnitTy(), leaf, FuncCallContext(), rootEntry))
            rootEntry.AppendTerminator(b.CreateExit(None, rootEntry))

            let diag = DiagnosticEngine().ForkForBody()
            let heap = NoHeapAllocChecker(diag)
            let barrier = NoWriteBarrierRecChecker(diag)
            heap.RunOnPackage(pkg)
            barrier.RunOnPackage(pkg)
            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = ArchType.X86_64
            options.outputMode = OutputMode.STATIC_LIB
            ClearPackageModules(GenPackageModules(CHIRData(b.context, pkg), options, false, heap, barrier))
            let reports = diag.TakeBodyEmissions()
            @Assert(reports.size, 2)
            @Expect(reports[0].errorMessage.contains("NoHeapAlloc"))
            @Expect(reports[1].errorMessage.contains("NoWriteBarrierRec"))
            for (report in reports) {
                if (rootHasLocation) {
                    @Expect(report.mainHint.range.begin.line, 1)
                } else {
                    @Expect(report.mainHint.range.IsDefault())
                    @Expect(report.errorMessage.contains("legacy_constraint_root -> legacy_constraint_leaf"))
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
        let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
        FixtureConstraintOperations(b, entry, heapLocation: false)
        entry.AppendTerminator(b.CreateExit(None, entry))
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let id = arena.FindFunctionId(fn).getOrThrow()
        let diag = DiagnosticEngine().ForkForBody()
        let heap = NoHeapAllocChecker(diag)
        let barrier = NoWriteBarrierRecChecker(diag)
        let arenaHeap = ArenaNoHeapAllocChecker(diag)
        let arenaBarrier = ArenaNoWriteBarrierRecChecker(diag)
        heap.RunOnPackage(pkg)
        barrier.RunOnPackage(pkg)
        arenaHeap.RunOnPackage(arena)
        arenaBarrier.RunOnPackage(arena)
        let failure = IllegalStateException("injected flush failure")
        let checkers = ArrayList<(() -> Unit, () -> Unit)>([
            (heap.BeginDeferredReports, { => heap.FlushDeferredReports(); throw failure }),
            (barrier.BeginDeferredReports, barrier.FlushDeferredReports),
            (arenaHeap.BeginDeferredReports, arenaHeap.FlushDeferredReports),
            (arenaBarrier.BeginDeferredReports, arenaBarrier.FlushDeferredReports)
        ])
        let body = arena.GetBody(id).getOrThrow()
        let first = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).firstExpr
        var caught: Option<Exception> = None
        try {
            WithDeferredConstraintReports(checkers, { =>
                heap.CheckFunction(fn, Some(entry.GetExpressionsRef()[0]), "heap")
                barrier.CheckFunction(fn, Some(entry.GetExpressionsRef()[1]))
                arenaHeap.CheckFunction(id, Some(first), "heap")
                arenaBarrier.CheckFunction(id, Some(body.ReadLink(first).next))
            })
        } catch (e: Exception) { caught = Some(e) }
        @Expect(refEq(caught.getOrThrow(), failure))
        let reports = diag.TakeBodyEmissions()
        @Assert(reports.size, 4)
        for (i in 0..reports.size) {
            @Expect(reports[i].errorMessage.contains(if (i % 2 == 0) { "NoHeapAlloc" } else { "NoWriteBarrierRec" }))
        }
        // Fresh probes report immediately after all four checkers leave deferred mode.
        heap.CheckFunction(fn, None, "probe")
        barrier.CheckFunction(fn, None)
        arenaHeap.CheckFunction(id, None, "probe")
        arenaBarrier.CheckFunction(id, None)
        @Expect(diag.TakeBodyEmissions().size, 4)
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
        let legacy = ProductionFixtureIR(false)
        @Expect(ProductionFixtureIR(true), legacy)
    }

    private func CreateImportedVirtualWrapper(b: CHIRBuilder, arena: ChirArenaPackage): Function {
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
        return record.GetDefVTable().GetTypeVTables()[0].GetVirtualMethods()[0].GetVirtualMethod().getOrThrow()
    }

    @TestCase
    public func genPackageModulesKeepsImportedWrapperAndForeignCFunctionAsDeclarations(): Unit {
        for (width in [1u64, 3u64]) {
            let b = CHIRBuilder(CHIRContext())
            let c = b.context
            let pkg = b.CreatePackage(fixtureName)
            BuildPackageInitFixture(b, pkg)
            BuildSpawnExceptionFixture(b)
            let cDecl = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy(), isCFunc: true),
                "private_foreign", packageName: fixtureName)
            cDecl.EnableAttr(Attribute.PRIVATE)
            cDecl.EnableAttr(Attribute.FOREIGN)
            cDecl.SetLinkTypeInfo(BasicLinkage.EXTERNAL_WEAK)
            let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1)
            let cId = arena.typeArena.ImportFunctionDecl(cDecl)
            arena.RegisterFunctionId(cDecl, cId)
            let wrapper = CreateImportedVirtualWrapper(b, arena)
            let wrapperId = arena.FindFunctionId(wrapper).getOrThrow()
            @Assert(wrapper.GetWrappedRawMethod().isSome() && wrapper.TestAttr(Attribute.IMPORTED))
            @Assert(!arena.typeArena.ReadFunction(wrapperId).defined)
            @Assert(arena.GetBody(wrapperId).getOrThrow().RootGroup(), ARENA_INVALID_ID)
            @Assert(arena.GetBody(cId).isNone())
            let args = wrapper.GetFuncType().getOrThrow().GetParamTypes()
            let caller = FixtureFunction(b, "uses_declarations", args)
            let receiver = b.CreateParameter(args[0], FixtureLocation(2), caller)
            let entry = FixtureBody(b, caller).GetEntryBlock().getOrThrow()
            // Spawn materializes a function pointer without invoking the virtual receiver ABI.
            let spawnExpr = b.CreateSpawn(args[0], receiver, entry)
            spawnExpr.SetExecuteClosure(wrapper)
            entry.AppendNonTerminatorExpression(spawnExpr)
            entry.AppendNonTerminatorExpression(b.CreateApply(c.GetUnitTy(), cDecl, FuncCallContext(), entry))
            entry.AppendTerminator(b.CreateExit(None, entry))
            let callerId = arena.typeArena.ImportFunctionDecl(caller)
            arena.RegisterFunctionId(caller, callerId)
            let functionCount = arena.FunctionCount()
            let body = ChirArenaImporter.ImportFunction(caller, arena)
            let wrapperSlot = arena.typeArena.ReadFunction(wrapperId)
            arena.AddFunctionBody(callerId, body)
            @Expect(arena.FunctionCount(), functionCount)
            let symbols = ArenaCodeGenSymbols(arena, pkg, c)
            @Expect(refEq(symbols.FunctionReference(wrapperId, wrapperSlot.name), wrapper))
            @Expect(arena.FunctionCount(), functionCount)
            let options = GlobalOptions()
            options.target = TripleInfo()
            options.target.arch = ArchType.X86_64
            options.outputMode = OutputMode.STATIC_LIB
            options.aggressiveParallelCompile = MaybeUInt64(width)
            options.jobs = MaybeUInt64(width)
            let diag = DiagnosticEngine()
            let modules = GenPackageModules(CHIRData(c, pkg), options, false, NoHeapAllocChecker(diag),
                NoWriteBarrierRecChecker(diag), arenaPackage: Some(arena))
            try {
                // Three requested splits are capped by the two executable CHIR functions.
                @Expect(modules.size, min(Int64(width), 2))
                @Expect(arena.FindFunctionId(wrapper), Some(wrapperId))
                @Expect(arena.FindFunctionId(cDecl), Some(cId))
                @Expect(arena.HasBody(wrapperId))
                for ((decl, linkage) in [(wrapper, LLVMLinkage.External), (cDecl, LLVMLinkage.ExternalWeak)]) {
                    var emitted = false
                    for (module in modules) {
                        try (name = unsafe { LibC.mallocCString(GetCodeGenGlobalName(decl)) }.asResource()) {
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
    public func releasedArenaDefinitionRetainsDefinitionAttributes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let c = b.context
        let pkg = b.CreatePackage(fixtureName)
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy(), isCFunc: true),
            "released_definition", packageName: fixtureName)
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
        entry.AppendTerminator(b.CreateExit(None, entry))
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let mod = FixtureModule(b, pkg, Some(arena))
        try {
            let context = mod.GetCGContext().GetCGPkgContext()
            context.SetArenaOwners(ArrayList<SubCHIRPackage>([mod.GetCGContext().GetSubCHIRPackage()]))
            let id = arena.FindFunctionId(fn).getOrThrow()
            arena.DetachBody(id)
            fn.DestroyFuncBody()
            @Assert(mod.GetFrozenBody(fn).isNone())
            let raw = mod.GetOrInsertCGFunction(fn).GetRawFunction()
            @Expect(unsafe { LLVMIsDeclaration(raw) }, 1)
            @Expect(HasAttributeAtIndex(raw, UInt32.Max, C2CJ_ATTR))
        } finally { mod.Clear() }
    }

    @TestCase
    public func arenaSymbolsBindUnregisteredStructAndDistinctGenericBinders(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let pkg = b.CreatePackage(fixtureName)
        let record = b.CreateStructDef(fixtureName, "Record")
        record.AddInstanceVar(MemberVarInfo("value", c.GetInt64Ty()))
        let recordTy = c.GetStructTy(record, ArrayList<Type>())
        record.SetType(recordTy)
        let fn = FixtureFunction(b, "usesRecord", ArrayList<Type>())
        let entry = FixtureBody(b, fn).GetEntryBlock().getOrThrow()
        let field = b.CreateConstant(c.GetInt64Ty(), IntLiteral(c.GetInt64Ty(), 1u64), entry)
        entry.AppendNonTerminatorExpression(field)
        entry.AppendNonTerminatorExpression(b.CreateTuple(recordTy, ArrayList<Value>([field.GetResult().getOrThrow()]), entry))
        let first = c.GetGenericTy("T")
        let second = GenericType("T")
        let iface = b.CreateClassDef(fixtureName, "Bound", isClass: false)
        let bound = c.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(bound)
        second.SetUpperBounds(ArrayList<Type>([bound]))
        for (ty in [first, second]) {
            entry.AppendNonTerminatorExpression(b.CreateIntrinsic(c.GetInt64Ty(),
                IntrisicCallContext(kind: IntrinsicKind.SIZE_OF, instTypeArgs: ArrayList<Type>([ty])), entry))
        }
        entry.AppendTerminator(b.CreateExit(None, entry))
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let firstId = arena.typeArena.ImportType(first)
        let secondId = arena.typeArena.ImportType(second)
        let recordId = arena.typeArena.ImportType(recordTy)
        fn.DestroyFuncBody()
        @Assert(pkg.GetAllStructDef().isEmpty())
        @Assert(arena.typeArena.ReadType(firstId).binderId != arena.typeArena.ReadType(secondId).binderId)
        let symbols = ArenaCodeGenSymbols(arena, pkg, c)
        @Assert(refEq(symbols.TypeAt(recordId), recordTy))
        @Assert(refEq(symbols.TypeAt(firstId), first))
        let other = (symbols.TypeAt(secondId) as GenericType).getOrThrow()
        @Expect(other.GetIdentifier(), first.GetIdentifier())
        @Expect(other.GetModalInfo(), first.GetModalInfo())
        @Assert(!refEq(other, first))
        @Assert(refEq(other.GetUpperBounds()[0], bound))
    }

    @TestCase
    public func arenaTupleEmissionReadsFlatUsersWithoutValueUsers(): Unit {
        let legacy = EmitSomeReturn(false)
        @Expect(legacy.contains("sret("), true)
        @Expect(legacy.contains("call i8 addrspace(1)* @llvm.cj.alloca.generic"), false)
        @Expect(EmitSomeReturn(true), legacy)
    }

    @TestCase
    public func projectedReceiverStoresMatchLegacy(): Unit {
        let legacy = EmitReceiverStores(false)
        @Expect(legacy.contains("call void @llvm.cj.gcread.generic(") ||
            legacy.contains("call void @llvm.cj.assign.generic(") ||
            legacy.contains("call void @llvm.cj.gcwrite.generic.payload("), true)
        var strong: Int64 = 0
        var weak: Int64 = 0
        for (line in legacy.split("\n") where line.contains("@llvm.cj.gcwrite.ref(")) {
            if (line.contains("i32 1)")) { strong++ }
            if (line.contains("i32 2)")) { weak++ }
        }
        @Expect(strong, 2)
        @Expect(weak, 1)
        @Expect(EmitReceiverStores(true), legacy)
    }

    @TestCase
    public func delegatedConstructorReceiverStoresUseStrongBarrier(): Unit {
        for (tryApply in [false, true]) {
            let legacy = EmitDelegatedReceiverStores(false, tryApply)
            let arena = EmitDelegatedReceiverStores(true, tryApply)
            for (ir in [legacy, arena]) {
                let writes = ArrayList<String>()
                for (line in ir.split("\n") where line.contains("@llvm.cj.gcwrite.ref(") &&
                    !line.startsWith("declare ")) {
                    writes.add(line)
                }
                @Assert(writes.size, 2)
                @Expect(writes[0].contains("i32 1)"), true)
                @Expect(writes[1].contains("i32 2)"), true)
            }
            @Expect(arena, legacy)
        }
    }

    @TestCase
    public func projectedOverrideParameterUnboxesUsingSourceSignature(): Unit {
        let legacy = EmitOverrideUnbox(false)
        @Expect(legacy.contains("define i64 @override_unbox(i64"), true)
        @Expect(legacy.contains("unbox.payload"), false)
        @Expect(EmitOverrideUnbox(true), legacy)
    }

    @TestCase
    public func spawnUsesTheSecondExecuteClosureAlias(): Unit {
        let legacy = EmitAliasedSpawn(false)
        var launches: Int64 = 0
        for (line in legacy.split("\n") where line.contains("@CJ_MCC_NewCJThreadNoReturn(") &&
            line.contains("@execute_second")) {
            launches++
        }
        @Expect(launches, 2)
        @Expect(EmitAliasedSpawn(true), legacy)
    }

    @TestCase
    public func warningLocationSurvivesProjection(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let fn = SplitFixture(b)
        let original = fn.GetEntryBlock().getOrThrow().GetExpressionsRef()[0]
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let mod = FixtureModule(b, pkg, Some(arena))
        try {
            mod.WithArenaBody(fn, mod.GetFrozenBody(fn).getOrThrow(), { body =>
                let projected = body.ExpressionAt(0)
                @Expect(projected.GetDebugLocation() == original.GetDebugLocation(), true)
                @Expect(GetDebugPos(projected)[1], GetDebugPos(original)[1])
                @Expect(GetDebugPos(projected)[1].begin.line, 40)
            })
        } finally {
            mod.Clear()
        }
    }

    @TestCase
    public func runtimeConstraintsReportOnceAcrossSplitModules(): Unit {
        let legacy = EmitSplitDiagnostics(false)
        let frozen = EmitSplitDiagnostics(true)
        @Assert(legacy.size, 2)
        @Assert(frozen.size, legacy.size)
        for (i in 0..legacy.size) {
            @Expect(frozen[i].mainHint.range, legacy[i].mainHint.range)
            @Expect(frozen[i].errorMessage, legacy[i].errorMessage)
        }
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

    @TestCase
    public func importedBodyIsReclaimedBeforeOtherModuleFinishes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        let pkg = b.CreatePackage(fixtureName)
        let leaf = SplitFixture(b)
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let id = arena.FindFunctionId(leaf).getOrThrow()
        let observed = ObserveBody(arena, leaf)
        let context = SplitContext(b, pkg, DiagnosticEngine(), Some(arena))
        try {
            let parts = CHIRSplitter(context).SplitCHIRPackage()
            let owners = ArrayList<CGModule>()
            let importers = ArrayList<CGModule>()
            let unrelated = ArrayList<CGModule>()
            for (part in parts) {
                let mod = CGModule(part, context)
                context.AddCGModule(mod)
                if (part.OwnsFunction(leaf)) { owners.add(mod) }
                else if (!part.chirImportedInlineFuncs.isEmpty()) { importers.add(mod) }
                else { unrelated.add(mod) }
            }
            @Assert(owners.size, 1)
            @Assert(importers.size, 1)
            @Assert(unrelated.size, 1)
            context.SetArenaOwners(parts)
            for (fn in pkg.GetGlobalFuncsWithBody()) { b.context.FreeMemoryInFunc(fn.GetBody().getOrThrow()) }

            let started = SyncCounter(1)
            let resume = SyncCounter(1)
            let other = spawn {
                started.dec()
                resume.waitUntilZero()
                GenSubCHIRPackage(unrelated[0])
            }
            try {
                started.waitUntilZero()
                let owner = spawn { GenSubCHIRPackage(owners[0]) }
                owner.get()
                @Expect(arena.HasBody(id), false)
                for (_ in 0..3) { gc(heavy: true) }
                @Expect(observed.value.isSome(), true)
                let importer = spawn { GenSubCHIRPackage(importers[0]) }
                importer.get()
                for (_ in 0..3) { gc(heavy: true) }
                @Expect(observed.value.isNone(), true)
                let pending = unrelated[0].GetCGContext().GetSubCHIRPackage().chirFuncs[0]
                @Expect(arena.HasBody(arena.FindFunctionId(pending).getOrThrow()), true)
                let importedIR = importers[0].GetLLVMModule().getOrThrow().PrintToString()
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
