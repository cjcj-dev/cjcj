package cjcj::codegen

import cjcj::basic.{DiagnosticEngine, Linkage}
import cjcj::chir.{ARENA_INVALID_ID, Attribute, INVALID_LOCATION, IntrinsicKind}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaEscapeAttributesTest {
    private var fixture = CGFixture("escapeattrs")

    @BeforeEach
    func ResetFixture(): Unit { fixture = CGFixture("escapeattrs") }

    private func Function(name: String, params: Array<ArenaTypeRef>, result: ArenaTypeRef,
        closed!: Bool = true): ArenaFunction {
        let fn = fixture.CreateFunction(fixture.GetFuncTy(ArrayList<ArenaTypeRef>(params), result), name,
            srcCodeIdentifier: name, packageName: "escapeattrs")
        if (closed) {
            fn.SetLinkTypeInfo(Linkage.INTERNAL)
            fn.EnableAttr(Attribute.PRIVATE)
            fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        } else { fn.EnableAttr(Attribute.PUBLIC) }
        return fn
    }

    private func Node(): (ArenaDefinition, ArenaTypeRef) {
        let def = fixture.CreateClassDef("escapeattrs", "Node")
        let classTy = fixture.GetClassTy(def, ArrayList<ArenaTypeRef>())
        let ref = fixture.GetRefTy(classTy)
        def.SetType(classTy)
        def.AddField("value", fixture.GetInt64Ty())
        def.AddField("next", ref)
        return (def, ref)
    }

    private func Module(def: ArenaDefinition, functions: Array<ArenaFunction>): CGModule {
        let options = GlobalOptions()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.SetOptimizationLevel(OptimizationLevel.O2)
        let context = TestCodeGenContext(FrozenPackage(fixture.pkg), options, false, DiagnosticEngine())
        let part = SubCHIRPackage(1)
        part.AddCustomDef(def)
        for (fn in functions) { part.AddFunction(fn) }
        context.SetArenaOwners(ArrayList<SubCHIRPackage>([part]))
        return CGModule(part, context)
    }

    private func Declare(module: CGModule, fn: ArenaFunction): (LLVMValueRef, ArenaCGFunctionSignature) {
        module.GetArenaLLVMDeclarations().DeclareFunction(fn.id, fn.row, ARENA_INVALID_ID, false, false).getOrThrow()
    }

    private func CapturesNone(fn: LLVMValueRef, index: UInt32): Bool {
        let attr = GetAttributeAtIndex(fn, index, "captures")
        return !attr.isNull() && unsafe { LLVMGetEnumAttributeValue(attr) } == 0u64
    }

    @TestCase
    func ClosedHelpersCarryNocaptureOnManagedObjectAndRawArrayParameters(): Unit {
        let (def, node) = Node()
        let int = fixture.GetInt64Ty()
        let array = fixture.GetRefTy(fixture.GetRawArrayTy(int))
        let unit = fixture.GetUnitTy()
        let inspect = Function("inspect", [array, node], unit, closed: false)
        inspect.SetLinkTypeInfo(Linkage.INTERNAL)
        inspect.EnableAttr(Attribute.NO_REFLECT_INFO)
        let arrayArg = inspect.Param(array, INVALID_LOCATION)
        let nodeArg = inspect.Param(node, INVALID_LOCATION)
        let reader = CGGroup(inspect).Block()
        reader.Intrinsic(int, IntrinsicKind.ARRAY_SIZE, args: [arrayArg], inst: [int])
        let field = reader.GetElementRef(fixture.GetRefTy(int), nodeArg, ArrayList<UInt64>([0]))
        reader.Load(int, field)
        reader.Exit()

        let forward = Function("forward", [array, node], unit)
        let args = [forward.Param(array, INVALID_LOCATION), forward.Param(node, INVALID_LOCATION)]
        let caller = CGGroup(forward).Block()
        caller.Apply(unit, inspect, args: args)
        caller.Exit()

        let module = Module(def, [inspect, forward])
        try {
            // Emit the caller first so its callee initially exists as a declaration.
            EmitFunctionIR(module, forward).getOrThrow()
            let helpers = [inspect, forward].map({ fn => Declare(module, fn) })
            for ((raw, signature) in helpers) {
                let indices = signature.GetRealArgIndices()
                @Assert(indices.size, 2)
                for (index in indices) {
                    let i = UInt32(index)
                    let ty = unsafe { LLVMTypeOf(LLVMGetParam(raw, i)) }
                    @Expect(unsafe { LLVMGetPointerAddressSpace(ty) }, 1u32)
                    @Expect(CapturesNone(raw, i + 1))
                }
            }
            EmitFunctionIR(module, inspect).getOrThrow()
            let rewritten = RunLLVMPasses(module.GetLLVMModule().getOrThrow(), "cj-rewrite-statepoint")
            if (!rewritten.ok) { throw IllegalStateException(rewritten.message) }
            for ((raw, signature) in helpers) {
                for (index in signature.GetRealArgIndices()) {
                    @Expect(CapturesNone(raw, UInt32(index) + 1))
                }
            }
        } finally { module.Clear() }
    }

    @TestCase
    func HeapReturnFieldAndOpenCalleeEffectsBlockNocapture(): Unit {
        let (def, node) = Node()
        let unit = fixture.GetUnitTy()
        let ref = fixture.GetRefTy(node)
        let sink = fixture.CreateGlobalVar(ref, "sink", packageName: "escapeattrs")
        let publish = Function("publish", [node], unit)
        let escaping = publish.Param(node, INVALID_LOCATION)
        let publishBlock = CGGroup(publish).Block()
        publishBlock.Store(escaping, publishBlock.Symbol(sink))
        publishBlock.Exit()

        let identity = Function("identity", [node], node)
        let returned = identity.Param(node, INVALID_LOCATION)
        let identityBlock = CGGroup(identity).Block()
        let result = identityBlock.Allocate(ref, node)
        result.ReturnSlot()
        identityBlock.Store(returned, result)
        identityBlock.Exit()

        let write = Function("write", [node, node], unit)
        let source = write.Param(node, INVALID_LOCATION)
        let dest = write.Param(node, INVALID_LOCATION)
        let writeBlock = CGGroup(write).Block()
        writeBlock.StoreElementRef(source, dest, ArrayList<UInt64>([1]))
        writeBlock.Exit()

        let open = Function("external", [node], unit, closed: false)
        open.Param(node, INVALID_LOCATION)
        CGGroup(open).Block().Exit()
        let forward = Function("forwardExternal", [node], unit)
        let forwarded = forward.Param(node, INVALID_LOCATION)
        let forwardBlock = CGGroup(forward).Block()
        forwardBlock.Apply(unit, open, args: [forwarded])
        forwardBlock.Exit()

        let module = Module(def, [publish, identity, write, open, forward])
        try {
            for (fn in [publish, identity, write, open, forward]) {
                let (raw, signature) = Declare(module, fn)
                let index = UInt32(signature.GetRealArgIndices()[0])
                let ty = unsafe { LLVMTypeOf(LLVMGetParam(raw, index)) }
                @Expect(unsafe { LLVMGetPointerAddressSpace(ty) }, 1u32)
                @Expect(!CapturesNone(raw, index + 1))
            }
        } finally { module.Clear() }
    }
}
