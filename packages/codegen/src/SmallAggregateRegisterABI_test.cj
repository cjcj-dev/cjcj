package cjcj::codegen

import cjcj::basic.{DiagnosticEngine, Linkage}
import cjcj::chir.{ARENA_LOCAL, Attribute, CustomDefKind, ExprKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class SmallAggregateRegisterABITest {
    private var fixture = CGFixture("regabi")

    @BeforeEach
    func ResetFixture(): Unit { fixture = CGFixture("regabi") }

    private func Record(name: String, fields: Array<ArenaTypeRef>, cStruct!: Bool = false): ArenaTypeRef {
        let def = fixture.CreateStructDef("regabi", name)
        let ty = fixture.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        var row = def.row
        row.isCStruct = cStruct
        fixture.pkg.typeArena.SetDefinition(def.id, row)
        for (i in 0..fields.size) { def.AddField("field" + i.toString(), fields[i]) }
        return ty
    }

    private func OptionInt64(): ArenaTypeRef {
        let def = fixture.Nominal(CustomDefKind.TYPE_ENUM, "std.core", "_CNat6Option", source: "Option")
        let generic = fixture.GetGenericTy("T")
        def.AddGenericTypeParam(generic)
        def.SetType(fixture.GetEnumTy(def, ArrayList<ArenaTypeRef>([generic])))
        def.AddCtor("Some", ArrayList<ArenaTypeRef>([generic]))
        def.AddCtor("None", ArrayList<ArenaTypeRef>())
        return fixture.GetEnumTy(def, ArrayList<ArenaTypeRef>([fixture.GetInt64Ty()]))
    }

    private func Function(name: String, params: Array<ArenaTypeRef>, result: ArenaTypeRef): ArenaFunction {
        return fixture.CreateFunction(fixture.GetFuncTy(ArrayList<ArenaTypeRef>(params), result), name,
            srcCodeIdentifier: name, packageName: "regabi")
    }

    private func MakePrivate(fn: ArenaFunction): Unit {
        fn.SetLinkTypeInfo(Linkage.INTERNAL)
        fn.EnableAttr(Attribute.PRIVATE)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
    }

    private func Field(block: CGBlock, aggregate: CGOperand, ty: ArenaTypeRef, index: UInt64): CGOperand {
        let value = aggregate.body.CreateValue(ARENA_LOCAL, ty.id)
        let expr = aggregate.body.AppendExpr(block.id, ExprKind.FIELD, [aggregate.value],
            result: value, payload: [index])
        return CGOperand(aggregate.body, value, expr: expr)
    }

    private func Definition(module: CGModule, fn: ArenaFunction): String {
        let emitted = EmitFunctionIR(module, fn).getOrThrow()
        return LLVMConsumeMessage(unsafe { LLVMPrintValueToString(emitted.GetRawFunction()) })
    }

    private func NewModule(functions: Array<ArenaFunction>, arch: ArchType, os!: OSType = OSType.LINUX): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = os
        options.optimizationLevel = OptimizationLevel.O0
        let context = TestCodeGenContext(fixture.pkg, options, false, DiagnosticEngine())
        let part = SubCHIRPackage(1)
        for (fn in functions) { part.AddFunction(fn) }
        context.SetArenaOwners(ArrayList<SubCHIRPackage>([part]))
        return CGModule(part, context)
    }

    private func Verify(module: CGModule): Unit {
        let verified = VerifyModule(module.GetLLVMModule().getOrThrow())
        if (!verified.ok) { throw IllegalStateException(verified.message) }
    }

    private func CheckDirect(aggregate: ArenaTypeRef, fieldTy: ArenaTypeRef, arch: ArchType, invoke!: Bool = false,
        publicInternal!: Bool = false): Unit {
        let make = Function("make", [], aggregate)
        if (publicInternal) {
            make.SetLinkTypeInfo(Linkage.INTERNAL)
            make.EnableAttr(Attribute.PUBLIC)
            make.EnableAttr(Attribute.NO_REFLECT_INFO)
        } else { MakePrivate(make) }
        let produce = CGGroup(make).Block()
        let result = produce.Allocate(fixture.GetRefTy(aggregate), aggregate)
        result.ReturnSlot()
        if (aggregate.IsEnum()) {
            produce.StoreElementRef(produce.BoolConstant(true), result, ArrayList<UInt64>([0u64]))
            produce.StoreElementRef(produce.Constant(fixture.GetInt64Ty(), 29u64), result, ArrayList<UInt64>([1u64]))
        } else {
            for (i in 0..2) {
                produce.StoreElementRef(produce.Constant(fieldTy, UInt64(i + 1)), result, ArrayList<UInt64>([UInt64(i)]))
            }
        }
        produce.Exit()

        let caller = Function("caller", [], fieldTy)
        let group = CGGroup(caller)
        let entry = group.Block()
        let out = entry.Allocate(fixture.GetRefTy(fieldTy), fieldTy)
        out.ReturnSlot()
        let (call, next) = if (invoke) {
            let normal = group.Block()
            let unwind = group.Block()
            unwind.LandingPad()
            unwind.Store(unwind.Constant(fieldTy, 0u64), out)
            unwind.Exit()
            (entry.TryApply(aggregate, make, [], normal, unwind), normal)
        } else {
            (entry.Apply(aggregate, make), entry)
        }
        next.Store(Field(next, call, fieldTy, 0u64), out)
        next.Exit()

        let module = NewModule([make, caller], arch)
        try {
            let typeName = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(module.GetArenaCGType(aggregate).GetLLVMType()) })
                .split(" = ")[0]
            // Emit the definition first to exercise the call after the CHIR body was released.
            let calleeIR = Definition(module, make)
            let callerIR = Definition(module, caller)
            Verify(module)
            @Expect(!calleeIR.contains("sret("), true)
            @Expect(calleeIR.contains("ret " + typeName), true)
            @Expect(callerIR.contains((if (invoke) { "invoke " } else { "call " }) + typeName + " @make()"), true)
            @Expect(callerIR.contains("extractvalue " + typeName), true)
            @Expect(!callerIR.contains("alloca " + typeName), true)
            @Expect(!callerIR.contains("sret(") && !callerIR.contains("memcpy"), true)
        } finally { module.Clear() }
    }

    @TestCase func splitIndexRejectsDuplicateNamesAndBorrowedCallers(): Unit {
        let unit = fixture.GetUnitTy()
        let direct = Function("localTarget", [], unit)
        let duplicate = Function("duplicate", [], unit)
        let shared = Function("sharedTarget", [], unit)
        for (fn in [direct, duplicate, shared]) {
            MakePrivate(fn)
            CGGroup(fn).Block().Exit()
        }
        let _ = Function("duplicate", [], unit) // A bodyless declaration still aliases the symbol.
        let caller = Function("caller", [], unit)
        let entry = CGGroup(caller).Block()
        entry.Apply(unit, direct)
        entry.Apply(unit, duplicate)
        entry.Exit()
        let borrowed = Function("borrowed", [], unit)
        let other = CGGroup(borrowed).Block()
        other.Apply(unit, shared)
        other.Exit()

        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let ctx = TestCodeGenContext(FrozenPackage(fixture.pkg), options, false, DiagnosticEngine())
        try {
            let index = ArenaOwnerIndex()
            let parts = CHIRSplitter(ctx).SplitCHIRPackage(index)
            @Assert(parts.size, 1)
            let consumer = SubCHIRPackage(2, index: 1)
            consumer.AddImportedInlineFunc(borrowed)
            parts.add(consumer)
            ctx.SetArenaOwners(parts, index: Some(index))
            @Expect(ctx.UsesSmallAggregateRegisterABI(direct.id))
            @Expect(!ctx.UsesSmallAggregateRegisterABI(duplicate.id))
            @Expect(!ctx.UsesSmallAggregateRegisterABI(shared.id))
            @Expect(ctx.IsArenaDefinition(duplicate.id))
        } finally { ctx.Clear() }
    }

    @TestCase func pairUsesDirectApplyOnX86(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckDirect(Record("Pair", [i64, i64]), i64, ArchType.X86_64)
    }

    @TestCase func unreflectedPublicNameWithInternalLinkageUsesDirectABI(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckDirect(Record("Pair", [i64, i64]), i64, ArchType.X86_64, publicInternal: true)
    }

    @TestCase func pairUsesDirectTryApplyOnAArch64(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckDirect(Record("Pair", [i64, i64]), i64, ArchType.AARCH64, invoke: true)
    }

    private func CheckTryApplyWriteback(arch: ArchType): Unit {
        let i64 = fixture.GetInt64Ty()
        let pair = Record("Pair", [i64, i64])
        let make = Function("make", [], pair)
        MakePrivate(make)
        let produce = CGGroup(make).Block()
        let result = produce.Allocate(fixture.GetRefTy(pair), pair)
        result.ReturnSlot()
        produce.StoreElementRef(produce.Constant(i64, 1u64), result, ArrayList<UInt64>([0u64]))
        produce.StoreElementRef(produce.Constant(i64, 2u64), result, ArrayList<UInt64>([1u64]))
        produce.Exit()

        // The public consumer needs the whole pair by address, unlike a FIELD use in caller.
        let consume = Function("consume", [pair], i64)
        consume.EnableAttr(Attribute.PUBLIC)
        let param = consume.Param(pair, INVALID_LOCATION)
        let body = CGGroup(consume).Block()
        let ret = body.Allocate(fixture.GetRefTy(i64), i64)
        ret.ReturnSlot()
        body.Store(Field(body, param, i64, 0u64), ret)
        body.Exit()

        let caller = Function("caller", [], i64)
        let group = CGGroup(caller)
        let entry = group.Block()
        let normal = group.Block()
        let unwind = group.Block()
        let out = entry.Allocate(fixture.GetRefTy(i64), i64)
        out.ReturnSlot()
        let call = entry.TryApply(pair, make, [], normal, unwind)
        normal.Store(normal.Apply(i64, consume, args: [call]), out)
        normal.Exit()
        unwind.LandingPad()
        unwind.Store(unwind.Constant(i64, 0u64), out)
        unwind.Exit()

        let module = NewModule([make, consume, caller], arch)
        try {
            let producer = EmitFunctionIR(module, make).getOrThrow().GetRawFunction()
            let consumer = EmitFunctionIR(module, consume).getOrThrow()
            @Assert(!consumer.signature.HasDirectAggregateParam(0))
            let fn = EmitFunctionIR(module, caller).getOrThrow().GetRawFunction()
            let useRef = unsafe { LLVMGetFirstUse(producer) }
            @Assert(!useRef.isNull())
            let invoke = unsafe { LLVMGetUser(useRef) }
            @Assert(!unsafe { LLVMIsAInvokeInst(invoke) }.isNull())
            @Assert(unsafe { LLVMTypeOf(invoke) }.toUIntNative(), module.GetArenaCGType(pair).GetLLVMType().toUIntNative())
            let dest = unsafe { LLVMGetSuccessor(invoke, 0u32) }
            let exceptional = unsafe { LLVMGetSuccessor(invoke, 1u32) }
            let pad = unsafe { LLVMGetFirstInstruction(exceptional) }
            @Assert(!pad.isNull())
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintValueToString(pad) }).contains("landingpad "))

            // The sole use must be on the normal edge, never in the landing pad or a shared successor.
            let write = unsafe { LLVMGetFirstUse(invoke) }
            @Assert(!write.isNull())
            @Expect(unsafe { LLVMGetNextUse(write) }.isNull())
            let store = unsafe { LLVMGetUser(write) }
            @Assert(unsafe { LLVMGetInstructionOpcode(store) }, 28i32) // LLVMStore
            @Expect(unsafe { LLVMGetInstructionParent(store) }.toUIntNative(), dest.toUIntNative())
            let slot = unsafe { LLVMGetOperand(store, 1u32) }
            @Assert(!unsafe { LLVMIsAAllocaInst(slot) }.isNull())
            @Expect(unsafe { LLVMGetInstructionParent(slot) }.toUIntNative(), unsafe { LLVMGetEntryBasicBlock(fn) }.toUIntNative())
            let branch = unsafe { LLVMGetBasicBlockTerminator(dest) }
            @Assert(!branch.isNull())
            @Expect(unsafe { LLVMSelfhostIsBranchInst(branch) } != 0)
            @Expect(unsafe { LLVMGetNextInstruction(store) }.toUIntNative(), branch.toUIntNative())
            Verify(module)
        } finally { module.Clear() }
    }

    @TestCase func pairTryApplyWritesBackOnlyOnNormalEdgeOnX86(): Unit {
        CheckTryApplyWriteback(ArchType.X86_64)
    }

    @TestCase func pairTryApplyWritesBackOnlyOnNormalEdgeOnAArch64(): Unit {
        CheckTryApplyWriteback(ArchType.AARCH64)
    }

    @TestCase func tupleUsesDirectReturn(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckDirect(fixture.GetTupleTy(ArrayList<ArenaTypeRef>([i64, i64])), i64, ArchType.X86_64)
    }

    @TestCase func optionUsesDirectReturn(): Unit {
        CheckDirect(OptionInt64(), fixture.GetBoolTy(), ArchType.X86_64)
    }

    @TestCase func forwardsDirectResultAsDirectParameter(): Unit {
        let i64 = fixture.GetInt64Ty()
        let pair = fixture.GetTupleTy(ArrayList<ArenaTypeRef>([i64, i64]))
        let refPair = fixture.GetRefTy(pair)
        let identity = Function("identity", [pair], pair)
        MakePrivate(identity)
        let param = identity.Param(pair, INVALID_LOCATION)
        let body = CGGroup(identity).Block()
        let ret = body.Allocate(refPair, pair)
        ret.ReturnSlot()
        body.Store(param, ret)
        body.Exit()

        let caller = Function("forward", [], pair)
        let entry = CGGroup(caller).Block()
        let out = entry.Allocate(refPair, pair)
        out.ReturnSlot()
        let source = entry.Tuple(pair, [entry.Constant(i64, 1u64), entry.Constant(i64, 2u64)])
        let first = entry.Apply(pair, identity, args: [source])
        let second = entry.Apply(pair, identity, args: [first])
        entry.Store(second, out)
        entry.Exit()

        let module = NewModule([identity, caller], ArchType.X86_64)
        try {
            let identityIR = Definition(module, identity)
            let callerIR = Definition(module, caller)
            Verify(module)
            @Expect(identityIR.contains("define") && !identityIR.contains("sret("), true)
            @Expect(!identityIR.contains("arg.addr"), true)
            @Expect(callerIR.contains("@identity(") && !callerIR.contains("call.result.addr"), true)
            @Expect(callerIR.contains("sret("), true)
            @Expect(!callerIR.contains("memcpy"), true)
        } finally { module.Clear() }
    }

    private func CheckIndirect(aggregate: ArenaTypeRef, kind: String, os!: OSType = OSType.LINUX): Unit {
        let make = Function("make", [], aggregate)
        if (kind == "public") {
            make.EnableAttr(Attribute.PUBLIC)
        } else { MakePrivate(make) }
        if (kind == "virtual") { make.EnableAttr(Attribute.VIRTUAL) }
        if (kind == "generic") { make.EnableAttr(Attribute.GENERIC) }
        let block = CGGroup(make).Block()
        block.Allocate(fixture.GetRefTy(aggregate), aggregate).ReturnSlot()
        block.Exit()
        let caller = Function("caller", [], fixture.GetUnitTy())
        let entry = CGGroup(caller).Block()
        if (kind == "address") {
            let fnTy = make.GetType().getOrThrow()
            let local = entry.Allocate(fixture.GetRefTy(fnTy), fnTy)
            entry.Store(entry.Symbol(make), local)
        }
        entry.Apply(aggregate, make)
        entry.Exit()
        let module = NewModule([make, caller], ArchType.X86_64, os: os)
        try {
            let calleeIR = Definition(module, make)
            let callerIR = Definition(module, caller)
            Verify(module)
            @Expect(calleeIR.contains("sret("), true)
            @Expect(callerIR.contains("call void @make(") && callerIR.contains("sret(") &&
                callerIR.contains("call.sret = alloca"), true)
        } finally { module.Clear() }
    }

    @TestCase func exportedKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Pair", [i64, i64]), "public")
    }

    @TestCase func virtualKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Pair", [i64, i64]), "virtual")
    }

    @TestCase func largeRecordKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Large", [i64, i64, i64]), "large")
    }

    @TestCase func referenceBearingRecordKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("WithRefs", [fixture.GetRefTy(fixture.GetRawArrayTy(i64)), i64]), "reference")
    }

    @TestCase func rawArrayLayoutPlaceholderKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("WithRefs", [fixture.GetRawArrayTy(i64), i64]), "reference")
    }

    @TestCase func cStructKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("CPair", [i64, i64], cStruct: true), "cstruct")
    }

    @TestCase func addressTakenKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Pair", [i64, i64]), "address")
    }

    @TestCase func windowsKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Pair", [i64, i64]), "windows", os: OSType.WINDOWS)
    }

    @TestCase func genericKeepsSRet(): Unit {
        let i64 = fixture.GetInt64Ty()
        CheckIndirect(Record("Pair", [i64, i64]), "generic")
    }
}
