package cjcj::chir.ser

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRInterpreter, BCHIRLinker, CHIR2BCHIR, IResult}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::flatbuffers.{DetachedBuffer, VerifierTemplate}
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
    let b = CHIRBuilder(CHIRContext())
    let pkg: Package
    let intTy: Type
    let fn: Function
    let group: FixtureGroup
    let entry: FixtureBlock

    init() {
        pkg = b.CreatePackage("wire")
        intTy = b.context.GetInt64Ty()
        fn = b.CreateFunction(b.context.GetFuncTy(ArrayList<Type>(), intTy), "run", packageName: pkg.GetName())
        group = FixtureGroup(b, fn)
        entry = group.Block()
        group.SetEntryBlock(entry)
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
    }

    func Number(block: FixtureBlock, n: Int64): FixtureInst {
        let c = block.Constant(intTy, IntLiteral(n))
        return c
    }

    func RetSlot(): FixtureInst {
        let a = entry.Allocate(b.context.GetRefTy(intTy), intTy)
        let slot = a
        slot.ReturnSlot()
        return slot
    }

    func Return(block: FixtureBlock, value: FixtureOperand, ret: FixtureOperand): Unit {
        block.Store(value, ret)
        block.Exit()
    }

    func Decode(): ChirArenaWirePackage {
        return ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(pkg)))))
    }

    func Native(): ChirArenaWirePackage {
        return ArenaPhase5BWirePackage(FixturePackage(pkg))
    }

    func Declarations(wire: ChirArenaWirePackage): Package {
        let pkg = ChirArenaDeserializer.BuildPackage(wire)
        return ChirArenaDeserializer.ProjectPluginDeclarations(pkg, CHIRBuilder(CHIRContext()))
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
        let ctx = f.b.context
        let structDef = f.b.CreateStruct(INVALID_LOCATION, "Record", "Record", "wire", false)
        let classDef = f.b.CreateClass(INVALID_LOCATION, "Node", "Node", "wire", true, false)
        let enumDef = f.b.CreateEnum(INVALID_LOCATION, "Choice", "Choice", "wire", false, false)
        let defs: Array<CustomTypeDef> = [structDef, classDef, enumDef]
        // The nominal types own their binders. Each definition has distinct binders with the same source names.
        for (def in defs) {
            let name = def.GetSrcCodeIdentifier()
            let args = ArrayList<Type>([ctx.GetGenericTy(name + "_T", "T"), ctx.GetGenericTy(name + "_R", "R")])
            def.EnableAttr(Attribute.GENERIC)
            def.SetType(match (def) {
                case s: StructDef => ctx.GetStructTy(s, args)
                case c: ClassDef => ctx.GetClassTy(c, args)
                case e: EnumDef => ctx.GetEnumTy(e, args)
                case _ => throw IllegalStateException("expected nominal test definition")
            })
        }
        f.entry.Exit()
        let native = f.Native()
        let fromShells = f.Decode()
        let fromArena = ChirArenaDeserializer.Deserialize(WireBytes(ChirArenaSerializer.Serialize(native)))
        for (pkg in [fromShells, native, fromArena]) {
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
        let callee = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "callee", packageName: "wire")
        let next = f.group.Block()
        let errorBlock = f.group.Block()
        let invokeBlock = f.group.Block()
        let exitBlock = f.group.Block()
        errorBlock.SetExceptions(ArrayList<ClassType>())
        let value = f.Number(f.entry, 42)
        f.entry.TryApply(f.intTy, callee, FixtureCall(), next, errorBlock)
        next.MultiBranch(value, exitBlock, ArrayList<UInt64>([42, 43]), ArrayList<FixtureBlock>([invokeBlock, invokeBlock]))
        let info = FixtureDispatch(callee, value, FixtureCall(thisType: f.intTy), overflowStrategy: OverflowStrategy.WRAPPING)
        invokeBlock.TryInvoke(f.intTy, info, exitBlock, errorBlock)
        errorBlock.Exit()
        exitBlock.Exit()
        let body = f.Differential(f.Decode()).functions[0]
        let sw = body.ReadBlock(next.id).firstExpr
        @Assert(ArenaKind(body, sw), ExprKind.MULTIBRANCH)
        let words = ArenaExprWords(body, sw)
        @Expect(words[1..], [42u64, 43u64])
        @Expect(body.Operand(sw, 2), body.Operand(sw, 3))
        @Expect(body.Operand(sw, 1), body.ReadBlock(exitBlock.id).value)
        @Expect(body.ReadBlock(errorBlock.id).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(body.CatchTypes(errorBlock.id).len, 0u32)
        for (block in [f.entry, invokeBlock]) {
            let term = body.ReadBlock(block.id).lastExpr
            @Expect(body.Operand(term, body.FirstSuccessor(term) + 1), body.ReadBlock(errorBlock.id).value)
        }
    }

    @TestCase
    func NestedLambdaCapturesRoundTrip(): Unit {
        let f = WireFixture()
        let captured = f.Number(f.entry, 12)
        let sig = f.fn.GetFuncType().getOrThrow()
        let group = FixtureGroup(f.b, f.fn)
        f.entry.Lambda(group, sig, sig, identifier: "nested")
        let inner = group.Block()
        group.SetEntryBlock(inner)
        inner.Debug(f.b.context.GetUnitTy(), captured, "outer")
        inner.Exit()
        f.entry.Exit()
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
        let group = FixtureGroup(f.b, f.fn)
        let sig = f.fn.GetFuncType().getOrThrow()
        let lambda = f.entry.Lambda(group, sig, sig)
        lambda.Edit({ body, id =>
            let words = ArenaExprWords(body, id)
            words[0] = UInt64(ARENA_INVALID_ID)
            body.SetExprPayload(id, words)
        })
        let inner = group.Block()
        group.SetEntryBlock(inner)
        inner.Exit()
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let body = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(body.WordAt(body.Payload(0), 0), UInt64(ARENA_INVALID_ID))
    }

    @TestCase
    func DebugAttributesAndPropertyLocation(): Unit {
        let f = WireFixture()
        let value = f.Number(f.entry, 1)
        let loc = DebugLocation("file.cj", 71, Position(7, 3), Position(9, 6), scopeInfo: ArrayList<Int64>([-4, 3]))
        let expr = value
        expr.Edit({ body, id => body.SetExprAttributes(id, ArenaAttr(Attribute.PUBLIC), 0) })
        expr.Annotate(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0)
        expr.SetDebugLocation(loc)
        f.fn.SetPropLocation(loc)
        f.fn.SetCFFIWrapper(true)
        f.fn.SetFastNative(true)
        f.entry.Exit()
        let wire = f.Differential(f.Decode())
        let restored = f.Declarations(wire).GetGlobalFunctions()[0]
        @Expect(restored.IsCFFIWrapper())
        @Expect(restored.IsFastNative())
        @Expect(restored.GetPropLocation() == loc)
        let body = wire.functions[0]
        @Expect(ArenaHasAttr(body.ExprAttributes(0), Attribute.PUBLIC))
        let annotation = body.ReadAnnotation(body.ExprAnnotations(0), 0)
        @Expect(annotation.kind, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND)
        @Expect(annotation.bits, 0u64)
        @Expect(body.DecodeLocation(body.ReadExpr(0).packedLoc) == loc)
    }

    @TestCase
    func StructLayoutRoundTrip(): Unit {
        let f = WireFixture()
        let def = f.b.CreateStruct(INVALID_LOCATION, "Packed", "Packed", "wire", false)
        def.SetType(f.b.context.GetStructTy(def, ArrayList<Type>()))
        def.SetPacked(true)
        def.SetCStruct(true)
        def.SetAlignment(Some(32))
        def.AddInstanceVar(MemberVarInfo("x", f.intTy))
        f.entry.Exit()
        let restored = f.Declarations(f.Differential(f.Decode())).GetAllStructDef()[0]
        @Expect(restored.IsPacked() && restored.IsCStruct())
        @Expect(restored.GetAlignment().getOrThrow(), 32)
        @Expect(restored.GetAllInstanceVars()[0].name, "x")
    }

    @TestCase
    func EnumFactoryArenaWireRoundTrip(): Unit {
        let f = WireFixture()
        let def = f.b.CreateEnum(INVALID_LOCATION, "Variant", "Variant", "wire", false, true)
        def.SetType(f.b.context.GetEnumTy(def, ArrayList<Type>()))
        def.AddCtor(EnumCtorInfo("Named", ArrayList<Type>(), mangledName: "_named",
            annoInfo: AnnoInfo("_factory", ArrayList<CustomAnnoInstance>([
                CustomAnnoInstance("Marker", ArrayList<String>(["one", "two"]), INVALID_LOCATION)
            ]))))
        f.entry.Exit()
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
        f.entry.Exit()
        let second = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "literal", packageName: "wire")
        f.pkg.SetPackageLiteralInitFunc(second)
        let path = "chir-arena-file-and-distinct-roots.cr01"
        try {
            ChirArenaSerializer.Serialize(f.Native(), path)
            let restored = f.Declarations(ChirArenaDeserializer.Deserialize(path))
            @Expect(restored.GetPackageInitFunc().getOrThrow().GetIdentifier(), "@run")
            @Expect(restored.GetPackageLiteralInitFunc().getOrThrow().GetIdentifier(), "@literal")
        } finally { FileUtil.Remove(path) }
    }

    @TestCase
    func IncorrectIdentifierRejected(): Unit {
        let f = WireFixture()
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
        bytes[4] = 0
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func InvalidRootOffsetRejected(): Unit {
        let f = WireFixture()
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
        for (i in 0..4) { bytes[i] = 0xffu8 }
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func MatchCaseIdBounds(): Unit {
        let f = WireFixture()
        f.entry.Exit().Edit({ body, _ =>
            body.SetValueAnnotations(body.ReadBlock(0).value, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 321)])
        })
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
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
        let constantExpr = f.entry.Constant(f.intTy, IntLiteral(42))
        constantExpr.Edit({ body, id =>
            body.SetValueAnnotations(body.Operand(id, 0), [ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, 321)])
        })
        let global = f.b.CreateGlobalVar(f.b.context.GetRefTy(f.intTy), "answer", packageName: "wire")
        global.SetInitializer(f.b.CreateLiteralValue(IntLiteral(43), f.intTy))
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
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
        let def = f.b.CreateStruct(INVALID_LOCATION, "S", "S", "wire", false)
        def.SetType(f.b.context.GetStructTy(def, ArrayList<Type>()))
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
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
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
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
        let left = f.group.Block()
        let right = f.group.Block()
        let join = f.group.Block()
        let condition = f.entry.Constant(f.b.context.GetBoolTy(), BoolLiteral(true))
        f.entry.Branch(condition, left, right)
        right.Jump(join)
        left.Jump(join)
        join.Exit()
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
        let sig = f.b.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.intTy)
        let group = FixtureGroup(f.b, f.fn)
        f.entry.Lambda(group, sig, sig, identifier: "nested")
        group.ParameterOf(f.intTy, INVALID_LOCATION)
        let inner = group.Block()
        group.SetEntryBlock(inner)
        inner.Exit()
        f.entry.Exit()
        let bytes = WireBytes(ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(f.pkg))))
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
        let child = f.b.CreateClass(INVALID_LOCATION, "Child", "Child", "wire", true, false)
        child.SetType(f.b.context.GetClassTy(child, ArrayList<Type>()))
        let iface = f.b.CreateClass(INVALID_LOCATION, "Protocol", "Protocol", "wire", false, false)
        let ifaceTy = f.b.context.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(ifaceTy)
        f.entry.Exit()
        let native = f.Native()
        let id = native.types.ImportDefinition(child)
        var row = native.types.ReadDefinition(id)
        for (invalid in [native.types.ImportType(f.intTy), native.types.ImportType(ifaceTy)]) {
            row.superClass = invalid
            native.types.SetDefinition(id, row)
            let bytes = WireBytes(ChirArenaSerializer.Serialize(native))
            @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
        }
    }

    @TestCase
    func DerivedClassAllocateParity(): Unit {
        let f = WireFixture()
        let parent = f.b.CreateClass(INVALID_LOCATION, "Parent", "Parent", "wire", true, false)
        let baseTy = f.b.context.GetClassTy(parent, ArrayList<Type>())
        parent.SetType(baseTy)
        parent.AddInstanceVar(MemberVarInfo("inherited", f.intTy))
        let child = f.b.CreateClass(INVALID_LOCATION, "Child", "Child", "wire", true, false)
        let childTy = f.b.context.GetClassTy(child, ArrayList<Type>())
        child.SetType(childTy)
        child.SetSuperClassTy(baseTy)
        child.AddInstanceVar(MemberVarInfo("own", f.intTy))
        let ret = f.RetSlot()
        let alloc = f.entry.Allocate(f.b.context.GetRefTy(childTy), childTy)
        let field = f.entry.GetElementRef(f.b.context.GetRefTy(f.intTy), alloc, ArrayList<UInt64>([1]))
        let slot = field
        f.entry.Store(f.Number(f.entry, 58), slot)
        let load = f.entry.Load(f.intTy, slot)
        f.Return(f.entry, load, ret)
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Declarations(arena).GetAllClassDef()
            let derived = restored[1]
            @Expect(derived.GetSuperClassDef().getOrThrow().GetSrcCodeIdentifier(), "Parent")
            @Expect(derived.GetImplementedInterfaceTys().size, 0)
            @Expect(derived.GetAllInstanceVarNum(), 2)
            let direct = BCHIR()
            CHIR2BCHIR.CompilePackage(arena, direct, sm)
            @Assert(WireAllocateCount(direct, "Child"), 2)
            @Expect(f.Execute(direct), 58)
        }
    }

    @TestCase
    func NominalLinkerKeyParity(): Unit {
        let f = WireFixture()
        let cls = ClassDef("wire", "_Closure", "Closure", isClass: true)
        f.pkg.AddClass(cls)
        cls.SetType(f.b.context.GetClassTy(cls, ArrayList<Type>()))
        let def = StructDef("wire", "$Record", "Record")
        f.pkg.AddStruct(def)
        def.SetType(f.b.context.GetStructTy(def, ArrayList<Type>()))
        let variant = EnumDef("wire", "_Choice", "Choice")
        f.pkg.AddEnum(variant)
        variant.SetType(f.b.context.GetEnumTy(variant, ArrayList<Type>()))
        f.entry.Exit()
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
        let iface = f.b.CreateClass(INVALID_LOCATION, "Protocol", "Protocol", "wire", false, false)
        let ifaceTy = f.b.context.GetClassTy(iface, ArrayList<Type>())
        iface.SetType(ifaceTy)
        let impl = f.b.CreateClass(INVALID_LOCATION, "Impl", "Impl", "wire", true, false)
        impl.SetType(f.b.context.GetClassTy(impl, ArrayList<Type>()))
        impl.AddImplementedInterfaceTy(ifaceTy)
        let ext = f.b.CreateExtend(INVALID_LOCATION, "Ext", "wire", false, ArrayList<GenericType>())
        ext.SetExtendedType(f.intTy)
        f.entry.Exit()
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Declarations(arena)
            @Expect(restored.GetAllClassDef()[0].IsInterface())
            @Expect(restored.GetAllClassDef()[1].GetImplementedInterfaceTys().size, 1)
            @Expect(restored.GetAllClassDef()[1].GetSuperClassTy().isNone())
            @Expect(restored.GetAllExtendDef()[0].GetExtendedType().getOrThrow().GetTypeKind(), TypeKind.TYPE_INT64)
            let direct = BCHIR()
            CHIR2BCHIR.CompilePackage(arena, direct, sm)
            @Expect(direct.GetSClass(f.intTy.ToString()).isSome())
        }
    }

    @TestCase
    func NativeOverrideSignatureParity(): Unit {
        let f = WireFixture()
        let sig = f.b.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.b.context.GetBoolTy())
        f.fn.SetOverrideSrcFuncType(sig)
        f.entry.Exit()
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Declarations(arena).GetGlobalFunctions()[0].GetOverrideSrcFuncType().getOrThrow()
            @Expect(restored.ToString(), sig.ToString())
        }
    }

    @TestCase
    func DecodedEnumConstructorPayloadTypes(): Unit {
        let f = WireFixture()
        let def = f.b.CreateEnum(INVALID_LOCATION, "Variant", "Variant", "wire", false, false)
        let ty = f.b.context.GetEnumTy(def, ArrayList<Type>())
        def.SetType(ty)
        let params = ArrayList<Type>([f.intTy, f.b.context.GetBoolTy()])
        def.AddCtor(EnumCtorInfo("Pair", params, funcType: f.b.context.GetFuncTy(params, ty)))
        f.entry.Exit()
        let arena = f.Decode()
        let types = arena.types
        let row = types.ReadDefinition(arena.definitions[0])
        let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(row.constructors, 0))
        @Assert(ctor.payloadTypes.len, UInt32(params.size))
        for (i in 0..params.size) {
            let payload = types.ReadType(types.DeclarationIdAt(ctor.payloadTypes, UInt32(i)))
            @Expect(ArenaWireTypeKind(payload.kind), params[i].GetTypeKind())
        }
    }

    @TestCase
    func ArithmeticExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let a = f.Number(f.entry, 12)
        let b = f.Number(f.entry, 7)
        let expr = f.entry.Binary(ExprKind.MUL, f.intTy, a, b, overflowStrategy: OverflowStrategy.WRAPPING)
        f.Return(f.entry, expr, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 84)
        @Expect(direct, decoded)
    }

    @TestCase
    func BranchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let yes = f.group.Block()
        let no = f.group.Block()
        let predicate = f.entry.Constant(f.b.context.GetBoolTy(), BoolLiteral(false))
        f.entry.Branch(predicate, yes, no)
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
        let miss = f.group.Block()
        let hit = f.group.Block()
        let c = f.Number(f.entry, 17)
        f.entry.MultiBranch(c, miss, ArrayList<UInt64>([33, 17, 6]), ArrayList<FixtureBlock>([miss, hit, hit]))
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
        let pairTy = f.b.context.GetTupleTy(ArrayList<Type>([f.intTy, f.intTy]))
        let pair = f.entry.Tuple(pairTy, ArrayList<FixtureOperand>([first, second]))
        let field = f.entry.Field(f.intTy, pair, ArrayList<UInt64>([1]))
        f.Return(f.entry, field, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 19)
        @Expect(direct, decoded)
    }

    @TestCase
    func CallExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let callee = f.b.CreateFunction(f.b.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.intTy), "identity")
        let group = FixtureGroup(f.b, callee)
        let param = f.b.CreateParameter(f.intTy, INVALID_LOCATION, callee)
        let entry = group.Block()
        group.SetEntryBlock(entry)
        let alloc = entry.Allocate(f.b.context.GetRefTy(f.intTy), f.intTy)
        alloc.ReturnSlot()
        f.Return(entry, param, alloc)
        let arg = f.Number(f.entry, 53)
        let call = f.entry.Apply(f.intTy, callee, args: ArrayList<FixtureOperand>([arg]))
        f.Return(f.entry, call, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 53)
        @Expect(direct, decoded)
    }

    @TestCase
    func CatchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let handler = f.group.Block()
        handler.SetExceptions(ArrayList<ClassType>())
        let raised = f.Number(f.entry, 29)
        f.entry.RaiseException(raised, handler)
        let caught = handler.GetException(f.intTy)
        f.Return(handler, caught, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 29)
        @Expect(direct, decoded)
    }

    @TestCase
    func StructMemberExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let def = f.b.CreateStruct(INVALID_LOCATION, "Pair", "Pair", "wire", false)
        let ty = f.b.context.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        def.AddInstanceVar(MemberVarInfo("first", f.intTy))
        def.AddInstanceVar(MemberVarInfo("second", f.intTy))
        let alloc = f.entry.Allocate(f.b.context.GetRefTy(ty), ty)
        let fieldRef = f.entry.GetElementRef(f.b.context.GetRefTy(f.intTy), alloc, ArrayList<UInt64>([1]))
        let slot = fieldRef
        f.entry.Store(f.Number(f.entry, 58), slot)
        let load = f.entry.Load(f.intTy, slot)
        f.Return(f.entry, load, ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 58)
        @Expect(direct, decoded)
    }


    @TestCase
    func wave5dConstBchirRetainsClassLayoutFinalizersAndVTable(): Unit {
        let f = WireFixture()
        let ctx = f.b.context
        let parent = f.b.CreateClass(INVALID_LOCATION, "Parent", "Parent", "wire", true, false)
        let base = ctx.GetClassTy(parent, ArrayList<Type>())
        parent.SetType(base)
        parent.AddInstanceVar(MemberVarInfo("inherited", f.intTy))
        let child = f.b.CreateClass(INVALID_LOCATION, "Child", "Child", "wire", true, false)
        let derived = ctx.GetClassTy(child, ArrayList<Type>())
        let receiver = ctx.GetRefTy(derived)
        child.SetType(derived)
        child.SetSuperClassTy(base)
        let signature = ctx.GetFuncTy(ArrayList<Type>([receiver]), ctx.GetUnitTy())
        let finalizer = f.b.CreateFunction(signature, "cleanup", srcCodeIdentifier: "cleanup", packageName: "wire")
        finalizer.EnableAttr(Attribute.CONST)
        finalizer.SetFuncKind(FuncKind.FINALIZER)
        f.b.CreateParameter(receiver, INVALID_LOCATION, finalizer)
        let group = FixtureGroup(f.b, finalizer)
        let entry = group.Block()
        group.SetEntryBlock(entry)
        entry.Exit()
        child.AddMethod(finalizer)
        let table = VTableInDef()
        table.AddNewItemToTypeVTable(derived, VirtualMethodInfo(FuncSigInfo(signature, funcName: "cleanup"), finalizer,
            finalizer.GetAttributeInfo(), signature, derived, ctx.GetUnitTy()))
        child.SetVTable(table)

        f.fn.EnableAttr(Attribute.CONST)
        f.fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let alloc = f.entry.Allocate(receiver, derived)
        let object = alloc
        f.entry.Intrinsic(receiver, FixtureIntrinsic(kind: IntrinsicKind.REGISTER_FINALIZER, args: ArrayList<FixtureOperand>([object])))
        let box = f.entry.Box(ctx.GetRefTy(ctx.GetBoxTy(f.intTy)), f.Number(f.entry, 11))
        let bool = ctx.GetBoolTy()
        let checks: Array<(String, FixtureOperand, Type)> = [("isBase", object, base),
            ("isBoxedInt", box, f.intTy)]
        for ((name, value, ty) in checks) {
            let global = f.b.CreateGlobalVar(ctx.GetRefTy(bool), name, packageName: "wire")
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(f.fn)
            let check = f.entry.InstanceOf(bool, value, ty)
            f.entry.Store(check, global)
        }
        f.entry.Exit()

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
        let global = f.b.CreateGlobalVar(f.b.context.GetRefTy(f.intTy), "answer", packageName: "wire")
        global.EnableAttr(Attribute.CONST)
        global.SetInitFunc(f.fn)
        f.fn.EnableAttr(Attribute.CONST)
        f.fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let c = f.Number(f.entry, 67)
        f.entry.Store(c, global)
        f.entry.Exit()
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

}
