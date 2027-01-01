package cjcj::codegen

import cjcj::chir.{Attribute, CHIRMode, CLOSURE_ADAPTER_FACTORY, CLOSURE_ADAPTER_SLOW_WRAPPER, FuncKind,
    INVALID_LOCATION, Linkage as ChirLinkage, ModalInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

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

@Test
public class ArenaReceiverAndClosureTest {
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
