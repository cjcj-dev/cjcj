package cjcj::chir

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
    let group: BlockGroup
    let entry: Block

    init() {
        pkg = b.CreatePackage("wire")
        intTy = b.context.GetInt64Ty()
        fn = b.CreateFunction(b.context.GetFuncTy(ArrayList<Type>(), intTy), "run", packageName: pkg.GetName())
        group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        entry = b.CreateBlock(group)
        group.SetEntryBlock(entry)
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
    }

    func Number(block: Block, n: Int64): LocalVar {
        let c = b.CreateConstant(intTy, IntLiteral(n), block)
        block.AppendExpression(c)
        return c.GetResult().getOrThrow()
    }

    func RetSlot(): LocalVar {
        let a = b.CreateAllocate(b.context.GetRefTy(intTy), intTy, entry)
        entry.AppendExpression(a)
        let slot = a.GetResult().getOrThrow()
        fn.SetReturnValue(slot)
        return slot
    }

    func Return(block: Block, value: Value, ret: Value): Unit {
        block.AppendExpression(b.CreateStore(value, ret, block))
        block.AppendExpression(b.CreateExit(None, block))
    }

    func Decode(): ChirArenaWirePackage {
        return CHIRDeserializer.DeserializeArena(WireBytes(ChirArenaSerializer.SerializeLegacyPackage(pkg)))
    }

    func Native(): ChirArenaWirePackage {
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let fns = pkg.GetGlobalFunctions()
        let defs = pkg.GetAllCustomTypeDef()
        let globals = pkg.GetGlobalVars()
        return ChirArenaWirePackage(pkg.GetName(), types,
            Array<ChirFuncArena>(fns.size, { i => ChirArenaImporter.ImportFunction(fns[i], types) }),
            globals: Array<GlobalId>(globals.size, { i => types.ImportGlobal(globals[i]) }),
            definitions: Array<DefId>(defs.size, { i => types.ImportDefinition(defs[i]) }))
    }

    func Back(decoded: ChirArenaWirePackage): Package {
        let b = CHIRBuilder(CHIRContext())
        let bytes = ChirArenaSerializer.Serialize(decoded)
        try {
            if (!CHIRDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size, b)) {
                throw IllegalStateException("legacy CR01 reader failed")
            }
        } finally { bytes.close() }
        return b.context.GetCurPackage().getOrThrow()
    }

    // Compare the legacy reader directly with the arena decode/re-encode path.
    // Re-emit both reconstructed packages to compare their wire representations.
    func Differential(decoded: ChirArenaWirePackage): Package {
        let restored = Back(decoded)
        let input = ChirArenaSerializer.SerializeLegacyPackage(pkg)
        let control = CHIRBuilder(CHIRContext())
        try {
            if (!CHIRDeserializer.Deserialize(input.GetBufferPointer(), input.size, control)) {
                throw IllegalStateException("legacy control decode failed")
            }
        } finally { input.close() }
        let expected = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(control.context.GetCurPackage().getOrThrow()))
        let actual = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(restored))
        @Expect(actual == expected, true)
        return restored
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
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
        let fn = f.Differential(decoded).GetGlobalFunctions()[0]
        let exprs = fn.GetEntryBlock().getOrThrow().GetExpressions()
        @Expect(exprs.size, 4)
        @Expect(exprs[0].GetExprKind(), ExprKind.ALLOCATE)
        @Expect(exprs[1].GetExprKind(), ExprKind.CONSTANT)
        @Expect(refEq(exprs[2].GetOperand(0), exprs[1].GetResult().getOrThrow()))
        @Expect(refEq(fn.GetReturnValue().getOrThrow(), exprs[0].GetResult().getOrThrow()))
    }

    @TestCase
    func ExceptionalSwitchWireRoundTrip(): Unit {
        let f = WireFixture()
        let callee = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "callee", packageName: "wire")
        let next = f.b.CreateBlock(f.group)
        let errorBlock = f.b.CreateBlock(f.group)
        let invokeBlock = f.b.CreateBlock(f.group)
        let exitBlock = f.b.CreateBlock(f.group)
        errorBlock.SetExceptions(ArrayList<ClassType>())
        let value = f.Number(f.entry, 42)
        let call = f.b.CreateTryApply(f.intTy, callee, FuncCallContext(), next, errorBlock, f.entry)
        f.entry.AppendExpression(call)
        next.AppendExpression(f.b.CreateMultiBranch(value, exitBlock, ArrayList<UInt64>([42, 43]),
            ArrayList<Block>([invokeBlock, invokeBlock]), next))
        let info = InvokeCallContext(callee, value, FuncCallContext(thisType: f.intTy), overflowStrategy: OverflowStrategy.WRAPPING)
        invokeBlock.AppendExpression(f.b.CreateTryInvoke(f.intTy, info, exitBlock, errorBlock, invokeBlock))
        errorBlock.AppendExpression(f.b.CreateExit(None, errorBlock))
        exitBlock.AppendExpression(f.b.CreateExit(None, exitBlock))
        let restored = f.Differential(f.Decode()).GetGlobalFunctions()[0]
        let blocks = restored.GetBody().getOrThrow().GetBlocks()
        let sw = (blocks[1].GetExpressions()[0] as MultiBranch).getOrThrow()
        @Expect(sw.GetCaseVals().toArray(), [42u64, 43u64])
        @Expect(refEq(sw.GetSuccessor(1), sw.GetSuccessor(2)))
        @Expect(refEq(sw.GetSuccessor(0), blocks[4]))
        @Expect(blocks[2].IsLandingPadBlock())
        @Expect(blocks[2].GetExceptions().size, 0)
        @Expect(refEq(blocks[0].GetExpressions()[1].GetSuccessor(1), blocks[2]))
        @Expect(refEq(blocks[3].GetExpressions()[0].GetSuccessor(1), blocks[2]))
    }

    @TestCase
    func NestedLambdaCapturesRoundTrip(): Unit {
        let f = WireFixture()
        let captured = f.Number(f.entry, 12)
        let sig = f.fn.GetFuncType().getOrThrow()
        let lambda = f.b.CreateLambda(sig, sig, f.entry, identifier: "nested")
        let group = f.b.CreateBlockGroup(f.fn)
        lambda.InitBody(group)
        let inner = f.b.CreateBlock(group)
        group.SetEntryBlock(inner)
        inner.AppendExpression(f.b.CreateDebug(f.b.context.GetUnitTy(), captured, "outer", inner))
        inner.AppendExpression(f.b.CreateExit(None, inner))
        f.entry.AppendExpression(lambda)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let decoded = f.Decode()
        let body = decoded.functions[0]
        @Expect(body.GroupCount(), 2u32)
        @Expect(body.GetCapturedVariables(1), [body.ReadExpr(0).result])
        let instr = f.Differential(decoded).GetGlobalFunctions()[0].GetEntryBlock().getOrThrow().GetExpressions()
        let nested = (instr[1] as Lambda).getOrThrow()
        @Expect(nested.GetIdentifier(), "nested")
        @Expect(refEq(nested.GetCapturedVariables()[0], instr[0].GetResult().getOrThrow()))
    }

    @TestCase
    func AbsentLambdaSignatureRoundTrip(): Unit {
        let f = WireFixture()
        let group = f.b.CreateBlockGroup(f.fn)
        let lambda = f.b.CreateLambda(f.fn.GetFuncType().getOrThrow(), ArrayList<Value>(), group, f.entry)
        let inner = f.b.CreateBlock(group)
        group.SetEntryBlock(inner)
        inner.AppendExpression(f.b.CreateExit(None, inner))
        f.entry.AppendExpression(lambda)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.Serialize(f.Native()))
        let body = ChirArenaDeserializer.Deserialize(bytes).functions[0]
        @Expect(body.WordAt(body.Payload(0), 0), UInt64(ARENA_INVALID_ID))
    }

    @TestCase
    func DebugAttributesAndPropertyLocation(): Unit {
        let f = WireFixture()
        let value = f.Number(f.entry, 1)
        let loc = DebugLocation("file.cj", 71, Position(7, 3), Position(9, 6), scopeInfo: ArrayList<Int64>([-4, 3]))
        let expr = value.GetExpr().getOrThrow()
        expr.EnableAttr(Attribute.PUBLIC)
        expr.SetNeedCheckArrayBound(false)
        expr.SetDebugLocation(loc)
        f.fn.SetPropLocation(loc)
        f.fn.SetCFFIWrapper(true)
        f.fn.SetFastNative(true)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let restored = f.Differential(f.Decode()).GetGlobalFunctions()[0]
        @Expect(restored.IsCFFIWrapper())
        @Expect(restored.IsFastNative())
        @Expect(restored.GetPropLocation() == loc)
        let c = restored.GetEntryBlock().getOrThrow().GetExpressions()[0]
        @Expect(c.TestAttr(Attribute.PUBLIC))
        @Expect(c.GetNeedCheckArrayBound(), false)
        @Expect(c.GetDebugLocation() == loc)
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let restored = f.Differential(f.Decode()).GetAllStructDef()[0]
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let second = f.b.CreateFunction(f.fn.GetFuncType().getOrThrow(), "literal", packageName: "wire")
        f.pkg.SetPackageLiteralInitFunc(second)
        let path = "chir-arena-file-and-distinct-roots.cr01"
        try {
            ChirArenaSerializer.Serialize(f.Native(), path)
            let restored = f.Back(CHIRDeserializer.DeserializeArena(path))
            @Expect(restored.GetPackageInitFunc().getOrThrow().GetIdentifier(), "@run")
            @Expect(restored.GetPackageLiteralInitFunc().getOrThrow().GetIdentifier(), "@literal")
        } finally { FileUtil.Remove(path) }
    }

    @TestCase
    func IncorrectIdentifierRejected(): Unit {
        let f = WireFixture()
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
        bytes[4] = 0
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func InvalidRootOffsetRejected(): Unit {
        let f = WireFixture()
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
        for (i in 0..4) { bytes[i] = 0xffu8 }
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = ChirArenaDeserializer.Deserialize(bytes) }))
    }

    @TestCase
    func MatchCaseIdBounds(): Unit {
        let f = WireFixture()
        f.entry.Set<MatchCaseId, Option<Int64>>(Some(321))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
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
        let restored = f.Back(ChirArenaDeserializer.Deserialize(bytes)).GetGlobalFunctions()[0]
        @Expect(restored.GetEntryBlock().getOrThrow().Get<MatchCaseId, Option<Int64>>().getOrThrow(), 321)
    }

    @TestCase
    func InvalidGlobalInitializerMatchCaseIdRejected(): Unit {
        let f = WireFixture()
        let literal = IntLiteral(42)
        literal.Set<MatchCaseId, Option<Int64>>(Some(321))
        f.entry.AppendExpression(f.b.CreateConstant(f.intTy, literal, f.entry))
        let global = f.b.CreateGlobalVar(f.b.context.GetRefTy(f.intTy), "answer", packageName: "wire")
        global.SetInitializer(f.b.CreateLiteralValue(IntLiteral(43), f.intTy))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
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
        let left = f.b.CreateBlock(f.group)
        let right = f.b.CreateBlock(f.group)
        let join = f.b.CreateBlock(f.group)
        let condition = f.b.CreateConstant(f.b.context.GetBoolTy(), BoolLiteral(true), f.entry)
        f.entry.AppendExpression(condition)
        f.entry.AppendExpression(f.b.CreateBranch(condition.GetResult().getOrThrow(), left, right, f.entry))
        right.AppendExpression(f.b.CreateGoTo(join, right))
        left.AppendExpression(f.b.CreateGoTo(join, left))
        join.AppendExpression(f.b.CreateExit(None, join))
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
        let lambda = f.b.CreateLambda(sig, sig, f.entry, identifier: "nested")
        f.b.CreateParameter(f.intTy, INVALID_LOCATION, lambda)
        let group = f.b.CreateBlockGroup(f.fn)
        lambda.InitBody(group)
        let inner = f.b.CreateBlock(group)
        group.SetEntryBlock(inner)
        inner.AppendExpression(f.b.CreateExit(None, inner))
        f.entry.AppendExpression(lambda)
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let bytes = WireBytes(ChirArenaSerializer.SerializeLegacyPackage(f.pkg))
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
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
        let alloc = f.b.CreateAllocate(f.b.context.GetRefTy(childTy), childTy, f.entry)
        f.entry.AppendExpression(alloc)
        let field = f.b.CreateGetElementRef(f.b.context.GetRefTy(f.intTy), alloc.GetResult().getOrThrow(),
            ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpression(field)
        let slot = field.GetResult().getOrThrow()
        f.entry.AppendExpression(f.b.CreateStore(f.Number(f.entry, 58), slot, f.entry))
        let load = f.b.CreateLoad(f.intTy, slot, f.entry)
        f.entry.AppendExpression(load)
        f.Return(f.entry, load.GetResult().getOrThrow(), ret)
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Back(arena).GetAllClassDef()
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let sm = BasicSourceManager()
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Back(arena)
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        for (arena in [f.Native(), f.Decode()]) {
            let restored = f.Back(arena).GetGlobalFunctions()[0].GetOverrideSrcFuncType().getOrThrow()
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
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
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
        let expr = f.b.CreateBinaryExpression(ExprKind.MUL, f.intTy, a, b, f.entry, overflowStrategy: OverflowStrategy.WRAPPING)
        f.entry.AppendExpression(expr)
        f.Return(f.entry, expr.GetResult().getOrThrow(), ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 84)
        @Expect(direct, decoded)
    }

    @TestCase
    func BranchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let yes = f.b.CreateBlock(f.group)
        let no = f.b.CreateBlock(f.group)
        let predicate = f.b.CreateConstant(f.b.context.GetBoolTy(), BoolLiteral(false), f.entry)
        f.entry.AppendExpression(predicate)
        f.entry.AppendExpression(f.b.CreateBranch(predicate.GetResult().getOrThrow(), yes, no, f.entry))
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
        let miss = f.b.CreateBlock(f.group)
        let hit = f.b.CreateBlock(f.group)
        let c = f.Number(f.entry, 17)
        f.entry.AppendExpression(f.b.CreateMultiBranch(c, miss, ArrayList<UInt64>([33, 17, 6]),
            ArrayList<Block>([miss, hit, hit]), f.entry))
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
        let pair = f.b.CreateTuple(pairTy, ArrayList<Value>([first, second]), f.entry)
        let field = f.b.CreateField(f.intTy, pair.GetResult().getOrThrow(), ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpressions(ArrayList<Expression>([pair, field]))
        f.Return(f.entry, field.GetResult().getOrThrow(), ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 19)
        @Expect(direct, decoded)
    }

    @TestCase
    func CallExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let callee = f.b.CreateFunction(f.b.context.GetFuncTy(ArrayList<Type>([f.intTy]), f.intTy), "identity")
        let group = f.b.CreateBlockGroup(callee)
        callee.InitBody(group)
        let param = f.b.CreateParameter(f.intTy, INVALID_LOCATION, callee)
        let entry = f.b.CreateBlock(group)
        group.SetEntryBlock(entry)
        let alloc = f.b.CreateAllocate(f.b.context.GetRefTy(f.intTy), f.intTy, entry)
        entry.AppendExpression(alloc)
        callee.SetReturnValue(alloc.GetResult().getOrThrow())
        f.Return(entry, param, alloc.GetResult().getOrThrow())
        let arg = f.Number(f.entry, 53)
        let call = f.b.CreateApply(f.intTy, callee, FuncCallContext(args: ArrayList<Value>([arg])), f.entry)
        f.entry.AppendExpression(call)
        f.Return(f.entry, call.GetResult().getOrThrow(), ret)
        let (decoded, direct) = f.Execution()
        @Expect(decoded, 53)
        @Expect(direct, decoded)
    }

    @TestCase
    func CatchExecutionParity(): Unit {
        let f = WireFixture()
        let ret = f.RetSlot()
        let handler = f.b.CreateBlock(f.group)
        handler.SetExceptions(ArrayList<ClassType>())
        let raised = f.Number(f.entry, 29)
        f.entry.AppendExpression(f.b.CreateRaiseException(raised, handler, f.entry))
        let caught = f.b.CreateGetException(f.intTy, handler)
        handler.AppendExpression(caught)
        f.Return(handler, caught.GetResult().getOrThrow(), ret)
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
        let alloc = f.b.CreateAllocate(f.b.context.GetRefTy(ty), ty, f.entry)
        f.entry.AppendExpression(alloc)
        let fieldRef = f.b.CreateGetElementRef(f.b.context.GetRefTy(f.intTy), alloc.GetResult().getOrThrow(),
            ArrayList<UInt64>([1]), f.entry)
        f.entry.AppendExpression(fieldRef)
        let slot = fieldRef.GetResult().getOrThrow()
        f.entry.AppendExpression(f.b.CreateStore(f.Number(f.entry, 58), slot, f.entry))
        let load = f.b.CreateLoad(f.intTy, slot, f.entry)
        f.entry.AppendExpression(load)
        f.Return(f.entry, load.GetResult().getOrThrow(), ret)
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
        let group = f.b.CreateBlockGroup(finalizer)
        finalizer.InitBody(group)
        let entry = f.b.CreateBlock(group)
        group.SetEntryBlock(entry)
        entry.AppendExpression(f.b.CreateExit(None, entry))
        child.AddMethod(finalizer)
        let table = VTableInDef()
        table.AddNewItemToTypeVTable(derived, VirtualMethodInfo(FuncSigInfo(signature, funcName: "cleanup"), finalizer,
            finalizer.GetAttributeInfo(), signature, derived, ctx.GetUnitTy()))
        child.SetVTable(table)

        f.fn.EnableAttr(Attribute.CONST)
        f.fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        let alloc = f.b.CreateAllocate(receiver, derived, f.entry)
        f.entry.AppendExpression(alloc)
        let object = alloc.GetResult().getOrThrow()
        f.entry.AppendExpression(f.b.CreateIntrinsic(receiver,
            IntrisicCallContext(kind: IntrinsicKind.REGISTER_FINALIZER, args: ArrayList<Value>([object])), f.entry))
        let box = f.b.CreateBox(ctx.GetRefTy(ctx.GetBoxTy(f.intTy)), f.Number(f.entry, 11), f.entry)
        f.entry.AppendExpression(box)
        let bool = ctx.GetBoolTy()
        let checks: Array<(String, Value, Type)> = [("isBase", object, base),
            ("isBoxedInt", box.GetResult().getOrThrow(), f.intTy)]
        for ((name, value, ty) in checks) {
            let global = f.b.CreateGlobalVar(ctx.GetRefTy(bool), name, packageName: "wire")
            global.EnableAttr(Attribute.CONST)
            global.SetInitFunc(f.fn)
            let check = f.b.CreateInstanceOf(bool, value, ty, f.entry)
            f.entry.AppendExpression(check)
            f.entry.AppendExpression(f.b.CreateStore(check.GetResult().getOrThrow(), global, f.entry))
        }
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))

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
        @Expect(match (result) { case INotRun => true; case _ => false })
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
        f.entry.AppendExpression(f.b.CreateStore(c, global, f.entry))
        f.entry.AppendExpression(f.b.CreateExit(None, f.entry))
        let sm = BasicSourceManager()
        for (wire in [f.Native(), f.Decode()]) {
            let pkg = BCHIR()
            CHIR2BCHIR.CompilePackage(wire, pkg, sm, initFuncsForConstVar: [wire.initFunc], forConstEval: true)
            let linker = BCHIRLinker()
            let globals = linker.RunForConstEval(ArrayList<BCHIR>([pkg]))
            let interpreter = BCHIRInterpreter(linker.GetLinkedBCHIR(), BasicDiagnosticEngine())
            interpreter.SetGlobalVars(globals)
            let result = interpreter.Run(expectsReturn: false)
            @Expect(match (result) { case INotRun => true; case _ => false })
            @Expect(interpreter.PeekValueOfGlobal(linker.GetGVARId("answer")).GetInt(), 67)
        }
    }

}
