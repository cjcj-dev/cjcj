package cjcj::chir.ser

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRInterpreter, BCHIRLinker, CHIR2BCHIR, IResult}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::flatbuffers.{DetachedBuffer, FlatBufferBuilder, ReadScalar, VerifierTemplate}
import cjcj::utils.{FileUtil, OverflowStrategy}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func WireBytes(buffer: DetachedBuffer): Array<UInt8> {
    try {
        return Array<UInt8>(buffer.size, { i => unsafe { buffer.GetBufferPointer().read(i) } })
    } finally { buffer.close() }
}

private func WireValuePos(pkg: PackageFormat_CHIRPackage, tag: UInt8): Int64 {
    let tags = pkg.GetValues_type().getOrThrow()
    for (i in 0..tags.size()) {
        if (tags.Get(i, 0u8) == tag) { return (pkg.GetValues().getOrThrow().Get(i) as Int64).getOrThrow() }
    }
    throw IllegalStateException("missing fixture value")
}

private func WireAllocateCount(pkg: BCHIR, name: String): Int64 {
    for (fn in pkg.GetFunctions()) {
        let code = fn.definition
        for (i in 0..code.Size()) {
            if (code.Get(i) == OpCodeIndex(OpCode.ALLOCATE_CLASS) && code.GetMangledNameAnnotation(i) == name) {
                return code.Get(i + 2)
            }
        }
    }
    throw IllegalStateException("missing class allocation")
}

private class WireFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage
    let intTy: ChirTypeId
    let sig: ChirTypeId
    let fn: FuncId
    let run: SerBody
    let b: ArenaBodyBuilder
    let entry: BlockId

    init() {
        pkg = ChirArenaPackage(types, name: "wire")
        intTy = types.GetInt64Ty()
        sig = types.GetFuncTy([], intTy)
        fn = SerFunction(pkg, "run", sig)
        run = SerBody(pkg, fn)
        b = run.b
        entry = run.entry
        types.SetPackageInitFuncIds(fn, fn)
    }

    func Number(block: BlockId, n: Int64): IrVal { b.CreateIntConstant(intTy, n, block) }

    func RetSlot(): IrVal {
        let slot = b.CreateAllocate(types.GetRefTy(intTy), intTy, entry)
        run.body.SetGroupParameters(run.group, [], returnValue: slot.id)
        return slot
    }

    func Return(block: BlockId, value: IrVal, ret: IrVal): Unit {
        b.CreateStore(value, ret, block)
        b.CreateExit(None, block)
    }

    func Fields(owner: DefId, names: Array<String>): Unit {
        var row = types.ReadDefinition(owner)
        row.members = types.StoreDeclarationIds(names.map({ name =>
            var member = ArenaMemberSlot()
            member.name = types.InternString(name)
            member.linkageName = types.InternString("")
            member.typeId = intTy
            member.owner = owner
            types.AddMember(member)
        }))
        types.SetDefinition(owner, row)
    }

    func DerivedClass(): DefId {
        let parent = SerNominal(pkg, CustomDefKind.TYPE_CLASS, "Parent")
        Fields(parent, ["inherited"])
        let child = SerNominal(pkg, CustomDefKind.TYPE_CLASS, "Child")
        var row = types.ReadDefinition(child)
        row.superClass = types.ReadDefinition(parent).typeId
        row.parents = types.StoreDeclarationIds([row.superClass])
        types.SetDefinition(child, row)
        return child
    }

    func ConstInitializer(): Unit {
        var row = types.ReadFunction(fn)
        row.attrBits |= ArenaAttr(Attribute.CONST)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        types.SetFunction(fn, row)
    }

    func Decode(): ChirArenaWirePackage {
        return ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(Native())))
    }

    func Native(): ChirArenaWirePackage {
        run.Finish()
        return ArenaPhase5BWirePackage(pkg)
    }

    func Differential(decoded: ChirArenaWirePackage): ChirArenaWirePackage {
        let actual = WireBytes(ChirArenaSerializer.Serialize(decoded))
        let restored = ChirArenaDeserializer.BuildPackage(Decode())
        let expected = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(restored)))
        @Expect(actual == expected, true)
        return ChirArenaDeserializer.Deserialize(actual)
    }

    func Execution(): (Int64, Int64) {
        let sm = BasicSourceManager()
        let decoded = BCHIR()
        CHIR2BCHIR.CompilePackage(Decode(), decoded, sm)
        let direct = BCHIR()
        let native = Native()
        CHIR2BCHIR.CompilePackage(native, direct, sm)
        return (Execute(decoded), Execute(direct))
    }

    func Execute(code: BCHIR): Int64 {
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
        let cells = linked.GetLinkedByteCode()
        for (i in 0..cells.Size()) {
            if (cells.GetMangledNameAnnotation(i) == "run" && cells.Get(i) == OpCodeIndex(OpCode.FRAME)) {
                let result = BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: i)
                if (let ISuccess(value) <- result) { return value.GetInt() }
                throw IllegalStateException("interpreter failed")
            }
        }
        throw IllegalStateException("entry frame not linked")
    }
}

@Test
class ChirArenaWireBchirTest {
    @TestCase
    func NominalGenericParametersRoundTrip(): Unit {
        let f = WireFixture()
        // Each nominal definition owns distinct binders with the same source names.
        for ((kind, name) in [(CustomDefKind.TYPE_STRUCT, "Record"), (CustomDefKind.TYPE_CLASS, "Node"),
            (CustomDefKind.TYPE_ENUM, "Choice")]) {
            let args = [f.types.InternGenericType(name + "_T", "T"), f.types.InternGenericType(name + "_R", "R")]
            SerNominal(f.pkg, kind, name, args: args)
        }
        f.b.CreateExit(None, f.entry)
        let native = f.Native()
        let decoded = f.Decode()
        let rebuilt = ArenaPhase5BWirePackage(ChirArenaDeserializer.BuildPackage(decoded))
        for (pkg in [native, decoded, rebuilt]) {
            let types = pkg.types
            @Assert(pkg.definitions.size, 3)
            for (id in pkg.definitions) {
                let row = types.ReadDefinition(id)
                @Expect(row.genericParams.len, 2u32)
                for (i in 0..row.genericParams.len) {
                    let binder = types.DeclarationIdAt(row.genericParams, i)
                    @Expect(binder, types.TypeArgument(row.typeId, i))
                    @Expect(types.ReadString(UInt32(types.ReadType(binder).auxBits)), ["T", "R"][Int64(i)])
                }
            }
        }
    }

    @TestCase
    func LinearBodyRoundTrip(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        f.Return(f.entry, f.Number(f.entry, -27), ret)
        let decoded = f.Decode()
        let body = f.Differential(decoded).functions[0]
        @Expect(body.ExprCount(), 4u32)
        @Expect(ArenaKind(body, 0), ExprKind.ALLOCATE)
        @Expect(ArenaKind(body, 1), ExprKind.CONSTANT)
        @Expect(body.Operand(2, 0), body.ReadExpr(1).result)
        @Expect(body.ReadGroup(body.RootGroup()).returnValue, body.ReadExpr(0).result)
    }

    @TestCase
    func ExceptionalSwitchWireRoundTrip(): Unit {
        let f = WireFixture()
        let callee = f.run.Callee(SerFunction(f.pkg, "callee", f.sig))
        let next = f.b.CreateBlock(f.run.group)
        let errorBlock = f.b.CreateBlock(f.run.group)
        let invokeBlock = f.b.CreateBlock(f.run.group)
        let exitBlock = f.b.CreateBlock(f.run.group)
        f.run.body.SetCatchTypes(errorBlock, [])
        let value = f.Number(f.entry, 42)
        f.b.CreateTryApply(f.intTy, callee, ArenaCallContext(), next, errorBlock, f.entry)
        f.b.CreateMultiBranch(value, exitBlock, [42, 43], [invokeBlock, invokeBlock], next)
        let info = ArenaInvokeContext(callee, value, ArenaCallContext(thisType: f.intTy), overflow: OverflowStrategy.WRAPPING)
        f.b.CreateTryInvoke(f.intTy, info, exitBlock, errorBlock, invokeBlock)
        f.b.CreateExit(None, errorBlock)
        f.b.CreateExit(None, exitBlock)
        let body = f.Differential(f.Decode()).functions[0]
        let sw = body.ReadBlock(next).firstExpr
        @Assert(ArenaKind(body, sw), ExprKind.MULTIBRANCH)
        let words = ArenaExprWords(body, sw)
        @Expect(words[1..], [42u64, 43u64])
        @Expect(body.Operand(sw, 2), body.Operand(sw, 3))
        @Expect(body.Operand(sw, 1), body.ReadBlock(exitBlock).value)
        @Expect(body.ReadBlock(errorBlock).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(body.CatchTypes(errorBlock).len, 0u32)
        for (block in [f.entry, invokeBlock]) {
            let term = body.ReadBlock(block).lastExpr
            @Expect(body.Operand(term, body.FirstSuccessor(term) + 1), body.ReadBlock(errorBlock).value)
        }
    }

    @TestCase
    func NestedLambdaCapturesRoundTrip(): Unit {
        let f = WireFixture()
        let captured = f.Number(f.entry, 12)
        let group = f.b.CreateBlockGroup()
        f.b.CreateLambda(f.sig, f.sig, group, f.entry, identifier: "nested")
        let inner = f.b.CreateBlock(group)
        f.run.body.SetGroupEntry(group, inner)
        f.b.CreateDebug(f.types.GetUnitTy(), captured, "outer", inner)
        f.b.CreateExit(None, inner)
        f.b.CreateExit(None, f.entry)
        let decoded = f.Decode()
        let body = decoded.functions[0]
        @Expect(body.GroupCount(), 2u32)
        @Expect(body.GetCapturedVariables(1), [body.ReadExpr(0).result])
        let nested = f.Differential(decoded).functions[0]
        @Expect(nested.Types().ReadString(UInt32(nested.WordAt(nested.Payload(1), 1))), "nested")
        @Expect(nested.GetCapturedVariables(1), [nested.ReadExpr(0).result])
    }

    @TestCase
    func AbsentLambdaSignatureRoundTrip(): Unit {
        let f = WireFixture()
        let group = f.b.CreateBlockGroup()
        f.b.CreateLambda(f.sig, ARENA_INVALID_ID, group, f.entry)
        let inner = f.b.CreateBlock(group)
        f.run.body.SetGroupEntry(group, inner)
        f.b.CreateExit(None, inner)
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let body = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(body.WordAt(body.Payload(0), 0), UInt64(ARENA_INVALID_ID))
    }

    @TestCase
    func DebugAttributesAndPropertyLocation(): Unit {
        let f = WireFixture()
        let value = f.Number(f.entry, 1)
        let loc = DebugLocation("file.cj", 71, Position(7, 3), Position(9, 6), scopeInfo: ArrayList<Int64>([-4, 3]))
        let expr = f.b.DefExpr(value)
        let high = ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER_REC) |
            ArenaAttr(Attribute.NO_STACK_GROW) | ArenaAttr(Attribute.SYSTEM_STACK) |
            ArenaAttr(Attribute.RUNTIME_FN) | ArenaAttr(Attribute.FAST_NATIVE)
        f.run.body.SetValueMetadata(value.id, value.ty, 0, high)
        f.run.body.SetExprAttributes(expr, ArenaAttr(Attribute.PUBLIC), high)
        f.run.body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0)])
        f.run.body.SetExprLocation(expr, f.b.Encode(loc))
        var fn = f.types.ReadFunction(f.fn)
        fn.propLoc = f.types.EncodeFunctionLocation(loc)
        fn.isCFFIWrapper = true
        fn.cffiWrapperKind = CFFI_WRAPPER_PKG_WRAPPER
        fn.attrBits = ArenaAttr(Attribute.COMPILER_ADD)
        fn.attrHigh = high
        f.types.SetFunction(f.fn, fn)
        let pubStubId = SerFunction(f.pkg, "pub_stub", f.sig)
        let pubStubBody = SerBody(f.pkg, pubStubId)
        pubStubBody.b.CreateExit(None, pubStubBody.entry)
        pubStubBody.Finish()
        var pubStub = f.types.ReadFunction(pubStubId)
        pubStub.isCFFIWrapper = true
        pubStub.cffiWrapperKind = CFFI_WRAPPER_PUBLIC_STUB
        pubStub.attrBits = ArenaAttr(Attribute.COMPILER_ADD)
        f.types.SetFunction(pubStubId, pubStub)
        f.b.CreateExit(None, f.entry)
        let wire = f.Differential(f.Decode())
        let restored = wire.types.ReadFunction(wire.functions[0].FunctionId())
        @Expect(restored.isCFFIWrapper)
        @Expect(restored.cffiWrapperKind, CFFI_WRAPPER_PKG_WRAPPER)
        let restoredPubStub = wire.types.ReadFunction(wire.functions[1].FunctionId())
        @Expect(restoredPubStub.isCFFIWrapper)
        @Expect(restoredPubStub.cffiWrapperKind, CFFI_WRAPPER_PUBLIC_STUB)
        @Expect(ArenaHasAttr((restored.attrBits, restored.attrHigh), Attribute.FAST_NATIVE))
        @Expect(restored.attrHigh, high)
        @Expect(wire.types.DecodeFunctionLocation(restored.propLoc) == loc)
        let body = wire.functions[0]
        @Expect(ArenaHasAttr(body.ExprAttributes(0), Attribute.PUBLIC))
        @Expect(body.ExprAttributes(0)[1], high)
        @Expect(body.ValueAttributes(value.id)[1], high)
        let annotation = body.ReadAnnotation(body.ExprAnnotations(0), 0)
        @Expect(annotation.kind, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND)
        @Expect(annotation.bits, 0u64)
        @Expect(body.DecodeLocation(body.ReadExpr(0).packedLoc) == loc)
    }

    @TestCase
    func MemberAndVirtualMethodHighAttributesRoundTrip(): Unit {
        CheckMemberAttributes(ArenaAttr(Attribute.NO_HEAP_ALLOC),
            ArenaAttr(Attribute.NO_STACK_GROW) | ArenaAttr(Attribute.RUNTIME_FN))
        // FlatBuffers omits zero-valued fields, as in legacy CR01 tables.
        CheckMemberAttributes(0, 0)
    }

    private func CheckMemberAttributes(fieldHigh: UInt64, methodHigh: UInt64): Unit {
        let f = WireFixture()
        let owner = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Owner")
        var row = f.types.ReadDefinition(owner)
        var field = ArenaMemberSlot()
        field.owner = owner
        field.name = f.types.InternString("value")
        field.linkageName = f.types.InternString("")
        field.typeId = f.intTy
        field.attrHigh = fieldHigh
        row.members = f.types.StoreDeclarationIds([f.types.AddMember(field)])
        var method = ArenaVirtualMethodSlot()
        method.name = f.types.ReadFunction(f.fn).sourceName
        method.signature = f.sig
        method.originalType = f.sig
        method.parent = row.typeId
        method.returnType = f.intTy
        method.implementation = f.fn
        method.attrHigh = methodHigh
        var table = ArenaVTableSlot()
        table.parent = row.typeId
        table.methods = f.types.StoreDeclarationIds([f.types.AddVirtualMethod(method)])
        row.vtables = f.types.StoreDeclarationIds([f.types.AddVTable(table)])
        f.types.SetDefinition(owner, row)
        f.b.CreateExit(None, f.entry)

        let wire = f.Decode()
        let types = wire.types
        let restored = types.ReadDefinition(wire.definitions[0])
        let member = types.ReadMember(types.DeclarationIdAt(restored.members, 0))
        let vt = types.ReadVTable(types.DeclarationIdAt(restored.vtables, 0))
        let entry = types.ReadVirtualMethod(types.DeclarationIdAt(vt.methods, 0))
        @Expect(member.attrHigh, fieldHigh)
        @Expect(entry.attrHigh, methodHigh)
    }

    @TestCase
    func LegacyFastNativeFlagMergesWithHighAttributes(): Unit {
        let f = WireFixture()
        var fn = f.types.ReadFunction(f.fn)
        let other = ArenaAttr(Attribute.NO_STACK_GROW)
        fn.attrHigh = other | ArenaAttr(Attribute.FAST_NATIVE)
        f.types.SetFunction(f.fn, fn)
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let raw = PackageFormat_Function(bytes, WireValuePos(GetCHIRPackage(bytes), CHIRFB_VALUE_ELEM_FUNCTION))
        // Leave FAST_NATIVE only in the legacy boolean while retaining the other high bit.
        let base = raw.GetBase().getOrThrow().GetBase().getOrThrow().GetBase().getOrThrow()
        let high = base.GetStruct(CHIRFB_BASE_VT_ATTRIBUTESHIGH).getOrThrow()
        for (i in 0..8) { bytes[high + i] = UInt8((other >> UInt64(8 * i)) & 0xffu64) }
        @Assert(raw.GetIsFastNative())
        @Assert(base.GetAttributesHigh(), other)
        let wire = ChirArenaDeserializer.Deserialize(bytes)
        @Expect(wire.types.ReadFunction(wire.functions[0].FunctionId()).attrHigh, fn.attrHigh)
    }

    @TestCase
    func LegacyBaseWithoutAttributesHighRemainsReadable(): Unit {
        let f = WireFixture()
        let value = f.Number(f.entry, 1)
        let expr = f.b.DefExpr(value)
        f.b.CreateExit(None, f.entry)
        // A zero high word is omitted by FlatBuffers, matching legacy CR01
        // buffers whose Base table predates attributesHigh.
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let restored = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(restored.ValueAttributes(value.id)[1], 0u64)
        @Expect(restored.ExprAttributes(expr)[1], 0u64)
    }

    @TestCase
    func StructLayoutRoundTrip(): Unit {
        let f = WireFixture()
        let def = SerNominal(f.pkg, CustomDefKind.TYPE_STRUCT, "Packed")
        var row = f.types.ReadDefinition(def)
        row.isPacked = true
        row.isCStruct = true
        row.hasAlignment = true
        row.alignment = 32
        f.types.SetDefinition(def, row)
        f.Fields(def, ["x"])
        f.b.CreateExit(None, f.entry)
        let wire = f.Differential(f.Decode())
        let restored = wire.types.ReadDefinition(wire.definitions[0])
        @Expect(restored.isPacked && restored.isCStruct)
        @Expect(restored.hasAlignment)
        @Expect(restored.alignment, 32)
        let member = wire.types.ReadMember(wire.types.DeclarationIdAt(restored.members, 0))
        @Expect(wire.types.ReadString(member.name), "x")
    }

    @TestCase
    func EnumFactoryArenaWireRoundTrip(): Unit {
        let f = WireFixture()
        let def = SerNominal(f.pkg, CustomDefKind.TYPE_ENUM, "Variant")
        var row = f.types.ReadDefinition(def)
        var ctorRow = ArenaEnumConstructorSlot()
        ctorRow.name = f.types.InternString("Named")
        ctorRow.mangledName = f.types.InternString("_named")
        let info = AnnoInfo("_factory", ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("Marker", ArrayList<String>(["one", "two"]), INVALID_LOCATION)
        ]))
        row.constructors = f.types.StoreDeclarationIds([f.types.AddEnumConstructor(ctorRow, info)])
        f.types.SetDefinition(def, row)
        f.b.CreateExit(None, f.entry)
        let native = f.Native()
        let read = ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(native)))
        let types = read.types
        let d = types.ReadDefinition(read.definitions[0])
        @Expect(d.isExhaustive, false)
        let ctor = types.DeclarationIdAt(d.constructors, 0)
        @Expect(types.ReadString(types.ReadEnumConstructor(ctor).mangledName), "_named")
        let annotation = read.EnumConstructorAnnoInfo(ctor)
        @Expect(annotation.GetAnnoFactoryFuncMangledName(), "_factory")
        @Expect(annotation.GetCustomAnnoInstances()[0].GetArgValues().toArray(), ["one", "two"])
        let again = ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(read)))
        @Expect(again.EnumConstructorAnnoInfo(ctor).GetCustomAnnoInstances()[0].GetAnnoClassName(), "Marker")
    }

    @TestCase
    func FileAndDistinctPackageRoots(): Unit {
        let f = WireFixture()
        f.b.CreateExit(None, f.entry)
        let second = SerFunction(f.pkg, "literal", f.sig)
        f.types.SetPackageInitFuncIds(f.fn, second)
        let path = "chir-arena-file-and-distinct-roots.cr01"
        try {
            ChirArenaSerializer.Serialize(f.Native(), path)
            let restored = ChirArenaDeserializer.BuildPackage(ChirArenaDeserializer.Deserialize(path))
            let types = restored.typeArena
            @Expect(types.ReadString(types.ReadFunction(restored.initFunc).name), "@run")
            @Expect(types.ReadString(types.ReadFunction(restored.literalInit).name), "@literal")
        } finally { FileUtil.Remove(path) }
    }

    @TestCase
    func IncorrectIdentifierRejected(): Unit {
        let f = WireFixture()
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        bytes[4] = 0
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func InvalidRootOffsetRejected(): Unit {
        let f = WireFixture()
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        for (i in 0..4) { bytes[i] = 0xffu8 }
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func MultiBranchSourceExprBounds(): Unit {
        for (value in [CHIRFB_SOURCE_EXPR_OTHER, 1u8]) {
            let builder = FlatBufferBuilder()
            builder.Finish(CreateMultiBranch(builder, 0u32, 0u32, value))
            let bytes = builder.GetBufferArray()
            let pos = Int64(ReadScalar(bytes, 0, 0u32))
            let branch = PackageFormat_MultiBranch(bytes, pos)
            @Assert(branch.Verify(VerifierTemplate(bytes)))
            @Expect(branch.GetSourceExpr(), value)
            if (value != CHIRFB_SOURCE_EXPR_OTHER) {
                let field = pos + Int64(branch.GetOptionalFieldOffset(CHIRFB_MULTI_BRANCH_VT_SOURCEEXPR))
                let truncated = bytes[0..field]
                @Expect(!PackageFormat_MultiBranch(truncated, pos).Verify(VerifierTemplate(truncated)))
            }
        }
    }

    @TestCase
    func MatchCaseIdBounds(): Unit {
        let f = WireFixture()
        f.b.CreateExit(None, f.entry)
        f.run.body.SetValueAnnotations(f.run.body.ReadBlock(f.entry).value,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 321)])
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let pkg = GetCHIRPackage(bytes)
        let block = PackageFormat_Block(bytes, WireValuePos(pkg, CHIRFB_VALUE_ELEM_BLOCK))
        let base = block.GetBase().getOrThrow().GetBase().getOrThrow()
        let pos = (base.GetAnnos().getOrThrow().Get(0) as Int64).getOrThrow()
        let table = PackageFormat_MatchCaseId(bytes, pos)
        let field = pos + Int64(table.GetOptionalFieldOffset(CHIRFB_MATCH_CASE_ID_VT_ID))
        @Expect(VerifyWireMatchCaseId(bytes, pos, VerifierTemplate(bytes)))
        for (end in [pos, field + 7]) {
            let truncated = bytes[0..end]
            @Expect(VerifyWireMatchCaseId(truncated, pos, VerifierTemplate(truncated)), false)
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(truncated) }))
        }
        let restored = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        let annotation = restored.ReadAnnotation(restored.ValueAnnotations(restored.ReadBlock(0).value), 0)
        @Expect(annotation.kind, CHIRFB_ANNOTATION_MATCH_CASE_ID)
        @Expect(annotation.bits, 321u64)
    }

    @TestCase
    func InvalidGlobalInitializerMatchCaseIdRejected(): Unit {
        let f = WireFixture()
        let expr = f.b.DefExpr(f.Number(f.entry, 42))
        f.run.body.SetValueAnnotations(f.run.body.Operand(expr, 0),
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 321)])
        SerGlobal(f.pkg, "answer", f.types.GetRefTy(f.intTy), constant: f.types.InternIntConstant(f.intTy, 43))
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let wire = GetCHIRPackage(bytes)
        let exprPos = (wire.GetExprs().getOrThrow().Get(0) as Int64).getOrThrow()
        let constant = PackageFormat_Expression(bytes, exprPos)
        let literalId = constant.GetOperands().getOrThrow().Get(0, 0u32)
        let pos = (wire.GetValues().getOrThrow().Get(literalId - 1) as Int64).getOrThrow()
        let value = PackageFormat_IntLiteral(bytes, pos).GetBase().getOrThrow().GetBase().getOrThrow()
        let base = value.GetBase().getOrThrow()
        @Assert(base.GetAnnos_type().getOrThrow().Get(0, 0u8), CHIRFB_ANNOTATION_MATCH_CASE_ID)
        // Global initializer constants carry no annotations in the arena writer.
        // Point the initializer at the annotated body literal to exercise that wire input.
        let globalPos = WireValuePos(wire, CHIRFB_VALUE_ELEM_GLOBAL_VAR)
        let raw = PackageFormat_GlobalVar(bytes, globalPos)
        let initializerField = globalPos + Int64(raw.GetOptionalFieldOffset(CHIRFB_GLOBAL_VAR_VT_INITIALIZER))
        for (i in 0..4) { bytes[initializerField + i] = UInt8((literalId >> UInt32(8 * i)) & 0xffu32) }
        @Assert(raw.GetInitializer(), literalId)
        @Expect(ChirArenaDeserializer.Deserialize(bytes).globals.size, 1)
        let anno = (base.GetAnnos().getOrThrow().Get(0) as Int64).getOrThrow()
        // Clear only this annotation's vtable offset.
        for (i in 0..4) { bytes[anno + i] = 0 }
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func UnknownDirectoryTagsRejected(): Unit {
        let f = WireFixture()
        SerNominal(f.pkg, CustomDefKind.TYPE_STRUCT, "S")
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let pkg = GetCHIRPackage(bytes)
        for (tags in [pkg.GetTypes_type().getOrThrow(), pkg.GetDefs_type().getOrThrow()]) {
            let unknown = bytes.clone()
            unknown[tags.Data()] = 255
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(unknown) }))
        }
    }

    @TestCase
    func InvalidFunctionTypeArgumentsRejected(): Unit {
        let f = WireFixture()
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let pkg = GetCHIRPackage(bytes)
        let tags = pkg.GetTypes_type().getOrThrow()
        for (i in 0..tags.size()) {
            if (tags.Get(i, 0u8) == CHIRFB_TYPE_ELEM_FUNC_TYPE) {
                let pos = (pkg.GetTypes().getOrThrow().Get(i) as Int64).getOrThrow()
                let base = PackageFormat_FuncType(bytes, pos).GetBase().getOrThrow()
                let length = base.GetPointer(CHIRFB_TYPE_VT_ARGTYS).getOrThrow()
                for ((at, value) in [(length, 0u8), (length + 4, 0u8), (length + 4, 255u8)]) {
                    let invalid = bytes.clone()
                    for (j in 0..4) { invalid[at + j] = value }
                    @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(invalid) }))
                }
                return
            }
        }
        throw IllegalStateException("missing fixture signature")
    }

    @TestCase
    func PredecessorReferencesAndOrder(): Unit {
        let f = WireFixture()
        let left = f.b.CreateBlock(f.run.group)
        let right = f.b.CreateBlock(f.run.group)
        let join = f.b.CreateBlock(f.run.group)
        let condition = f.b.CreateBoolConstant(f.types.GetBoolTy(), true, f.entry)
        f.b.CreateBranch(condition, left, right, f.entry)
        f.b.CreateGoTo(join, right)
        f.b.CreateGoTo(join, left)
        f.b.CreateExit(None, join)
        // Encode predecessors in the opposite order from the block directory.
        let wire = f.Native()
        let key = (UInt64(wire.functions[0].FunctionId()) << 32) | 3u64
        wire.metadata.predecessorOrder[key] = [2u32, 1u32]
        let bytes = WireBytes(ChirArenaSerializer.Serialize(wire))
        let decoded = ChirArenaDeserializer.Deserialize(bytes)
        let reencoded = WireBytes(ChirArenaSerializer.Serialize(decoded))
        for (data in [bytes, reencoded]) {
            let pkg = GetCHIRPackage(data)
            let raw = PackageFormat_Function(data, WireValuePos(pkg, CHIRFB_VALUE_ELEM_FUNCTION))
            let values = pkg.GetValues().getOrThrow()
            let group = PackageFormat_BlockGroup(data, (values.Get(raw.GetBody() - 1) as Int64).getOrThrow())
            let blocks = group.GetBlocks().getOrThrow()
            let block = PackageFormat_Block(data, (values.Get(blocks.Get(3, 0u32) - 1) as Int64).getOrThrow())
            let preds = block.GetPredecessors().getOrThrow()
            @Expect(preds.Get(0, 0u32), blocks.Get(2, 0u32))
            @Expect(preds.Get(1, 0u32), blocks.Get(1, 0u32))
            for (j in 0..4) { data[preds.Data() + j] = 255 }
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(data) }))
        }
    }

    @TestCase
    func ParameterAndLambdaOwnersRejected(): Unit {
        let f = WireFixture()
        let sig = f.types.GetFuncTy([f.intTy], f.intTy)
        let group = f.b.CreateBlockGroup()
        f.b.CreateLambda(sig, sig, group, f.entry, identifier: "nested")
        f.b.CreateParameter(f.intTy, INVALID_LOCATION, group)
        let inner = f.b.CreateBlock(group)
        f.run.body.SetGroupEntry(group, inner)
        f.b.CreateExit(None, inner)
        f.b.CreateExit(None, f.entry)
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        ChirArenaDeserializer.Deserialize(bytes)
        let pkg = GetCHIRPackage(bytes)
        let paramPos = WireValuePos(pkg, CHIRFB_VALUE_ELEM_PARAMETER)
        let param = PackageFormat_Parameter(bytes, paramPos)
        let lambdaPos = (pkg.GetExprs().getOrThrow().Get(param.GetOwnedLambda() - 1) as Int64).getOrThrow()
        let raw = PackageFormat_Lambda(bytes, lambdaPos)
        for (at in [paramPos + Int64(param.GetOptionalFieldOffset(CHIRFB_PARAMETER_VT_OWNEDLAMBDA)),
            lambdaPos + Int64(raw.GetOptionalFieldOffset(CHIRFB_LAMBDA_VT_BODY))]) {
            let invalid = bytes.clone()
            for (i in 0..4) { invalid[at + i] = 0 }
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(invalid) }))
        }
    }

    @TestCase
    func InvalidSuperclassRejected(): Unit {
        let f = WireFixture()
        let id = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Child")
        let iface = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Protocol", isInterface: true)
        let ifaceTy = f.types.ReadDefinition(iface).typeId
        f.b.CreateExit(None, f.entry)
        let native = f.Native()
        var row = native.types.ReadDefinition(id)
        for (invalid in [f.intTy, ifaceTy]) {
            row.superClass = invalid
            native.types.SetDefinition(id, row)
            let bytes = WireBytes(ChirArenaSerializer.Serialize(native))
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
        }
    }

    @TestCase
    func DerivedClassAllocateParity(): Unit {
        let f = WireFixture()
        let child = f.DerivedClass()
        f.Fields(child, ["own"])
        let childTy = f.types.ReadDefinition(child).typeId
        let ret = f.RetSlot()
        let alloc = f.b.CreateAllocate(f.types.GetRefTy(childTy), childTy, f.entry)
        let slot = f.b.CreateGetElementRef(f.types.GetRefTy(f.intTy), alloc, [1], f.entry)
        f.b.CreateStore(f.Number(f.entry, 58), slot, f.entry)
        let load = f.b.CreateLoad(f.intTy, slot, f.entry)
        f.Return(f.entry, load, ret)
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let types = arena.types
            let derived = types.ReadDefinition(arena.definitions[1])
            let base = types.ReadDefinition(types.ReadType(derived.superClass).defId)
            @Expect(types.ReadString(base.sourceName), "Parent")
            @Expect(!base.isInterface)
            @Assert(derived.parents.len, 1u32)
            @Expect(types.DeclarationIdAt(derived.parents, 0), derived.superClass)
            @Expect(derived.members.len + base.members.len, 2u32)
            @Expect(ArenaGetInstMemberTypeByPath(types, derived.typeId, [1u64]), types.GetInt64Ty())
            let direct = BCHIR()
            CHIR2BCHIR.CompilePackage(arena, direct, sm)
            @Assert(WireAllocateCount(direct, "Child"), 2)
            @Expect(f.Execute(direct), 58)
        }
    }

    @TestCase
    func NominalLinkerKeyParity(): Unit {
        let f = WireFixture()
        SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Closure")
        SerNominal(f.pkg, CustomDefKind.TYPE_STRUCT, "Record", symbol: "$Record")
        SerNominal(f.pkg, CustomDefKind.TYPE_ENUM, "Choice")
        f.b.CreateExit(None, f.entry)
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let direct = BCHIR()
            CHIR2BCHIR.CompilePackage(arena, direct, sm)
            for (key in ["Closure", "$Record", "Choice"]) {
                @Expect(direct.GetSClass(key).isSome())
            }
        }
    }

    @TestCase
    func InterfaceAndExtensionParity(): Unit {
        let f = WireFixture()
        let iface = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Protocol", isInterface: true)
        let impl = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Impl")
        var row = f.types.ReadDefinition(impl)
        row.parents = f.types.StoreDeclarationIds([f.types.ReadDefinition(iface).typeId])
        f.types.SetDefinition(impl, row)
        var ext = DefSlot()
        ext.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        ext.name = f.types.InternString("_Ext")
        ext.sourceName = f.types.InternString("Ext")
        ext.packageName = f.types.InternString(f.pkg.name)
        ext.typeId = f.intTy
        ext.extendedType = f.intTy
        f.pkg.definitions.add(f.types.ReserveDefinition(ext))
        f.b.CreateExit(None, f.entry)
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let types = arena.types
            let protocol = types.ReadDefinition(arena.definitions[0])
            let implementation = types.ReadDefinition(arena.definitions[1])
            let extension = types.ReadDefinition(arena.definitions[2])
            @Expect(protocol.isInterface)
            @Assert(implementation.parents.len, 1u32)
            @Expect(types.DeclarationIdAt(implementation.parents, 0), protocol.typeId)
            @Expect(implementation.superClass, ARENA_INVALID_ID)
            @Expect(types.ReadType(extension.extendedType).typeKind, TypeKind.TYPE_INT64)
            let direct = BCHIR()
            CHIR2BCHIR.CompilePackage(arena, direct, sm)
            @Expect(direct.GetSClass(ArenaTypeName(f.types, f.intTy)).isSome())
        }
    }

    @TestCase
    func NativeOverrideSignatureParity(): Unit {
        let f = WireFixture()
        let sig = f.types.GetFuncTy([f.intTy], f.types.GetBoolTy())
        var fn = f.types.ReadFunction(f.fn)
        fn.sourceSignature = sig
        f.types.SetFunction(f.fn, fn)
        f.b.CreateExit(None, f.entry)
        for (arena in [f.Native(), f.Decode()]) {
            let restored = arena.types.ReadFunction(arena.initFunc).sourceSignature
            @Expect(ArenaTypeName(arena.types, restored), ArenaTypeName(f.types, sig))
        }
    }

    @TestCase
    func DecodedEnumConstructorPayloadTypes(): Unit {
        let f = WireFixture()
        let def = SerNominal(f.pkg, CustomDefKind.TYPE_ENUM, "Variant")
        var variant = f.types.ReadDefinition(def)
        variant.isExhaustive = true
        let params = [f.intTy, f.types.GetBoolTy()]
        var pair = ArenaEnumConstructorSlot()
        pair.name = f.types.InternString("Pair")
        pair.mangledName = f.types.InternString("")
        pair.signature = f.types.GetFuncTy(params, variant.typeId)
        pair.payloadTypes = f.types.StoreDeclarationIds(params)
        variant.constructors = f.types.StoreDeclarationIds([f.types.AddEnumConstructor(pair)])
        f.types.SetDefinition(def, variant)
        f.b.CreateExit(None, f.entry)
        let arena = f.Decode()
        let types = arena.types
        let row = types.ReadDefinition(arena.definitions[0])
        let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(row.constructors, 0))
        @Assert(ctor.payloadTypes.len, UInt32(params.size))
        for (i in 0..params.size) {
            let payload = types.ReadType(types.DeclarationIdAt(ctor.payloadTypes, UInt32(i)))
            @Expect(ArenaWireTypeKind(payload.kind), f.types.ReadType(params[i]).typeKind)
        }
    }

    @TestCase
    func ArithmeticExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let a = f.Number(f.entry, 12)
        let b = f.Number(f.entry, 7)
        let expr = f.b.CreateBinaryExpression(ExprKind.MUL, f.intTy, a, b, f.entry,
            overflowStrategy: OverflowStrategy.WRAPPING)
        f.Return(f.entry, expr, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 84)
        @Expect(direct, decoded)
    }

    @TestCase
    func BranchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let yes = f.b.CreateBlock(f.run.group)
        let no = f.b.CreateBlock(f.run.group)
        let predicate = f.b.CreateBoolConstant(f.types.GetBoolTy(), false, f.entry)
        f.b.CreateBranch(predicate, yes, no, f.entry)
        f.Return(yes, f.Number(yes, 9), ret)
        f.Return(no, f.Number(no, 37), ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 37)
        @Expect(direct, decoded)
    }

    @TestCase
    func SwitchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let miss = f.b.CreateBlock(f.run.group)
        let hit = f.b.CreateBlock(f.run.group)
        let c = f.Number(f.entry, 17)
        f.b.CreateMultiBranch(c, miss, [33, 17, 6], [miss, hit, hit], f.entry)
        f.Return(miss, f.Number(miss, 7), ret)
        f.Return(hit, f.Number(hit, 31), ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 31)
        @Expect(direct, decoded)
    }

    @TestCase
    func TupleFieldExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let first = f.Number(f.entry, 41)
        let second = f.Number(f.entry, 19)
        let pairTy = f.types.GetTupleTy([f.intTy, f.intTy])
        let pair = f.b.CreateTuple(pairTy, [first, second], f.entry)
        let field = f.b.CreateField(f.intTy, pair, [1], f.entry)
        f.Return(f.entry, field, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 19)
        @Expect(direct, decoded)
    }

    @TestCase
    func CallExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let callee = SerFunction(f.pkg, "identity", f.types.GetFuncTy([f.intTy], f.intTy))
        let target = SerBody(f.pkg, callee)
        let param = target.b.CreateParameter(f.intTy, INVALID_LOCATION, target.group)
        let alloc = target.b.CreateAllocate(f.types.GetRefTy(f.intTy), f.intTy, target.entry)
        target.body.SetGroupParameters(target.group, [param.id], returnValue: alloc.id)
        target.b.CreateStore(param, alloc, target.entry)
        target.b.CreateExit(None, target.entry)
        target.Finish()
        let arg = f.Number(f.entry, 53)
        let call = f.b.CreateApply(f.intTy, f.run.Callee(callee), ArenaCallContext(args: [arg]), f.entry)
        f.Return(f.entry, call, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 53)
        @Expect(direct, decoded)
    }

    @TestCase
    func CatchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let handler = f.b.CreateBlock(f.run.group)
        f.run.body.SetCatchTypes(handler, [])
        let raised = f.Number(f.entry, 29)
        f.b.CreateRaiseException(raised, handler, f.entry)
        let caught = f.b.CreateGetException(f.intTy, handler)
        f.Return(handler, caught, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 29)
        @Expect(direct, decoded)
    }

    @TestCase
    func StructMemberExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let def = SerNominal(f.pkg, CustomDefKind.TYPE_STRUCT, "Pair")
        f.Fields(def, ["first", "second"])
        let ty = f.types.ReadDefinition(def).typeId
        let alloc = f.b.CreateAllocate(f.types.GetRefTy(ty), ty, f.entry)
        let slot = f.b.CreateGetElementRef(f.types.GetRefTy(f.intTy), alloc, [1], f.entry)
        f.b.CreateStore(f.Number(f.entry, 58), slot, f.entry)
        let load = f.b.CreateLoad(f.intTy, slot, f.entry)
        f.Return(f.entry, load, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 58)
        @Expect(direct, decoded)
    }


    @TestCase
    func wave5dConstBchirRetainsClassLayoutFinalizersAndVTable(): Unit {
        let f = WireFixture()
        let types = f.types
        let child = f.DerivedClass()
        let derived = types.ReadDefinition(child).typeId
        let base = types.ReadDefinition(child).superClass
        let receiver = types.GetRefTy(derived)
        let signature = types.GetFuncTy([receiver], types.GetUnitTy())
        let finalizer = SerFunction(f.pkg, "cleanup", signature)
        var fn = types.ReadFunction(finalizer)
        fn.attrBits |= ArenaAttr(Attribute.CONST)
        fn.kind = UInt8(FuncKindIndex(FuncKind.FINALIZER))
        fn.owner = child
        types.SetFunction(finalizer, fn)
        let cleanup = SerBody(f.pkg, finalizer)
        cleanup.b.CreateParameter(receiver, INVALID_LOCATION, cleanup.group)
        cleanup.b.CreateExit(None, cleanup.entry)
        cleanup.Finish()
        types.AddDefMethod(child, finalizer)
        var method = ArenaVirtualMethodSlot()
        method.name = fn.sourceName
        method.signature = signature
        method.originalType = signature
        method.parent = derived
        method.implementation = finalizer
        method.attrBits = fn.attrBits
        method.returnType = types.GetUnitTy()
        var table = ArenaVTableSlot()
        table.parent = derived
        table.methods = types.StoreDeclarationIds([types.AddVirtualMethod(method)])
        types.UpdateDefVTable(child, [types.AddVTable(table)])

        f.ConstInitializer()
        let object = f.b.CreateAllocate(receiver, derived, f.entry)
        f.b.CreateIntrinsic(receiver, IntrinsicKind.REGISTER_FINALIZER, [object], [], f.entry)
        let box = f.b.CreateBox(types.GetRefTy(types.GetBoxTy(f.intTy)), f.Number(f.entry, 11), f.entry)
        let bool = types.GetBoolTy()
        let checks = [("isBase", object, base), ("isBoxedInt", box, f.intTy)]
        for ((name, value, ty) in checks) {
            let global = SerGlobal(f.pkg, name, types.GetRefTy(bool), initFunc: f.fn)
            let check = f.b.CreateInstanceOf(bool, value, ty, f.entry)
            f.b.CreateStore(check, f.run.Global(global), f.entry)
        }
        f.b.CreateExit(None, f.entry)

        let wire = f.Native()
        let sm = BasicSourceManager()
        let normal = BCHIR()
        let constant = BCHIR()
        CHIR2BCHIR.CompilePackage(wire, normal, sm)
        CHIR2BCHIR.CompilePackage(wire, constant, sm, initFuncsForConstVar: [wire.initFunc], forConstEval: true)
        let normalClass = normal.GetSClass("Child").getOrThrow()
        let constClass = constant.GetSClass("Child").getOrThrow()
        @Assert(normalClass.vtable.size, 1)
        @Expect(constClass.vtable.size, normalClass.vtable.size)
        for ((sig, target) in normalClass.vtable) {
            @Expect(constClass.vtable.get(sig), Some(target))
        }
        @Expect(constClass.finalizerKnown)
        @Expect(constClass.finalizer, "cleanup")
        @Expect(constClass.superClasses.toArray(), ["Parent"])
        @Expect(WireAllocateCount(constant, "Child"), 1)
        let linker = BCHIRLinker()
        let variables = linker.RunForConstEval(ArrayList<BCHIR>([constant]))
        let interpreter = BCHIRInterpreter(linker.GetLinkedBCHIR(), BasicDiagnosticEngine())
        interpreter.SetGlobalVars(variables)
        let result = interpreter.Run(expectsReturn: false)
        @Expect(match (result) { case IResult.INotRun => true; case _ => false })
        @Expect(interpreter.RequiresRuntimeFinalizerRegistration())
        for (name in ["isBase", "isBoxedInt"]) {
            @Expect(interpreter.PeekValueOfGlobal(linker.GetGVARId(name)).GetBool())
        }
    }

    @TestCase
    func ConstEvalInitializerExecutionParity(): Unit {
        let f = WireFixture()
        let global = SerGlobal(f.pkg, "answer", f.types.GetRefTy(f.intTy), initFunc: f.fn)
        f.ConstInitializer()
        let c = f.Number(f.entry, 67)
        f.b.CreateStore(c, f.run.Global(global), f.entry)
        f.b.CreateExit(None, f.entry)
        let sm = BasicSourceManager()
        for (wire in [f.Native(), f.Decode()]) {
            let pkg = BCHIR()
            CHIR2BCHIR.CompilePackage(wire, pkg, sm, initFuncsForConstVar: [wire.initFunc], forConstEval: true)
            let linker = BCHIRLinker()
            let globals = linker.RunForConstEval(ArrayList<BCHIR>([pkg]))
            let interpreter = BCHIRInterpreter(linker.GetLinkedBCHIR(), BasicDiagnosticEngine())
            interpreter.SetGlobalVars(globals)
            let result = interpreter.Run(expectsReturn: false)
            @Expect(match (result) { case IResult.INotRun => true; case _ => false })
            @Expect(interpreter.PeekValueOfGlobal(linker.GetGVARId("answer")).GetInt(), 67)
        }
    }

    @TestCase
    func SpawnPayloadTwoWordRoundTripPassesVerifier(): Unit {
        let f = WireFixture()
        let execSig = f.types.GetFuncTy([], f.types.GetUnitTy())
        let execFn = SerFunction(f.pkg, "execute_closure", execSig)
        let execBody = SerBody(f.pkg, execFn)
        execBody.b.CreateExit(None, execBody.entry)
        execBody.Finish()

        let futureDef = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "Future")
        let futureTy = f.types.GetRefTy(f.types.ReadDefinition(futureDef).typeId)
        let closureVal = IrVal(f.run.body.CreateValue(ARENA_FUNCTION, execSig, meta: execFn), execSig)
        f.b.CreateSpawn(futureTy, closureVal, f.entry, closure: Some(execFn))
        f.b.CreateExit(None, f.entry)

        let wire = f.Decode()
        let restoredBody = wire.functions[0]
        ChirArenaVerifier.Verify(restoredBody)
        let spawnPayload = restoredBody.Payload(0)
        @Expect(spawnPayload.len, 2u32)
        let restoredName = ArenaSpawnIdentifier(restoredBody, spawnPayload)
        @Expect(restoredName != ARENA_INVALID_ID, true)
        @Expect(wire.types.ReadString(restoredName), "@execute_closure")
    }

    @TestCase
    func FuncSlotMetadataFlagsRoundTripAndStaticInitLegacyInference(): Unit {
        let f = WireFixture()
        var fn = f.types.ReadFunction(f.fn)
        fn.isAnnoInit = true
        fn.isStaticInit = true
        fn.isClosureConversionFunc = true
        fn.closureAdapterKind = CLOSURE_ADAPTER_SLOW_WRAPPER
        f.types.SetFunction(f.fn, fn)

        let staticInitId = SerFunction(f.pkg, "static.init", f.sig)
        let staticBody = SerBody(f.pkg, staticInitId)
        staticBody.b.CreateExit(None, staticBody.entry)
        staticBody.Finish()
        var staticRow = f.types.ReadFunction(staticInitId)
        staticRow.kind = UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR))
        staticRow.sourceName = f.types.InternString("static.init")
        staticRow.isStaticInit = false
        staticRow.closureAdapterKind = CLOSURE_ADAPTER_FACTORY
        f.types.SetFunction(staticInitId, staticRow)
        f.b.CreateExit(None, f.entry)

        let wire = f.Decode()
        let r0 = wire.types.ReadFunction(wire.functions[0].FunctionId())
        @Expect(r0.isAnnoInit, true)
        @Expect(r0.isStaticInit, true)
        @Expect(r0.isClosureConversionFunc, true)
        @Expect(r0.closureAdapterKind, CLOSURE_ADAPTER_SLOW_WRAPPER)

        let r1 = wire.types.ReadFunction(wire.functions[1].FunctionId())
        @Expect(r1.isStaticInit, true)
        @Expect(r1.closureAdapterKind, CLOSURE_ADAPTER_FACTORY)
    }

    @TestCase
    func ExtendInterfacesRebuiltOnDeserialize(): Unit {
        let f = WireFixture()
        let ifaceId = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "I", isInterface: true)
        let clsId = SerNominal(f.pkg, CustomDefKind.TYPE_CLASS, "C")
        let ifaceTy = f.types.ReadDefinition(ifaceId).typeId
        let clsTy = f.types.ReadDefinition(clsId).typeId

        var ext = DefSlot()
        ext.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        ext.name = f.types.InternString("ext_C_I")
        ext.sourceName = ext.name
        ext.packageName = f.types.InternString(f.pkg.name)
        ext.extendedType = clsTy
        ext.parents = f.types.StoreDeclarationIds([ifaceTy])
        let extId = f.types.ReserveDefinition(ext)
        f.pkg.AddDefinition(extId)
        f.b.CreateExit(None, f.entry)

        let wire = f.Decode()
        let types = wire.types
        var restoredClsId = ARENA_INVALID_ID
        var restoredIfaceTy = ARENA_INVALID_ID
        for (id in wire.definitions) {
            let row = types.ReadDefinition(id)
            if (types.ReadString(row.sourceName) == "C") { restoredClsId = id }
            if (types.ReadString(row.sourceName) == "I") { restoredIfaceTy = row.typeId }
        }
        @Assert(restoredClsId != ARENA_INVALID_ID, true)
        @Assert(restoredIfaceTy != ARENA_INVALID_ID, true)
        let restoredCls = types.ReadDefinition(restoredClsId)
        @Expect(restoredCls.extendInterfaces.len, 1u32)
        @Expect(types.DeclarationIdAt(restoredCls.extendInterfaces, 0), restoredIfaceTy)
    }

}
