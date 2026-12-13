package cjcj::chir

import std.collection.*
import std.sync.SyncCounter
import cjcj::utils.OverflowStrategy
import std.unittest.*
import std.unittest.testmacro.*

private class ArenaFixture {
    let types = ChirTypeArena()
    let arena: ChirFuncArena
    let group: GroupId
    let entry: BlockId
    let intType: ChirTypeId

    init() {
        arena = ChirFuncArena(types)
        group = arena.CreateGroup()
        entry = arena.CreateBlock(group)
        arena.SetRootGroup(group)
        arena.SetGroupEntry(group, entry)
        intType = types.ImportType(CHIRContext().GetInt64Ty())
    }

    func NewValue(): ValId { arena.CreateValue(ARENA_LOCAL, intType) }
}

@C
private struct ArenaTypeInfoPrefix {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var instanceSize: UInt32 = 0
    var bitmap: UIntNative = 0
}

@Test
class ChirArenaTest {
    @TestCase
    func StructuralKeysAndRealInvalidRow(): Unit {
        let ctx = CHIRContext()
        let arena = ChirTypeArena()
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let args = ArrayList<Type>([intTy, unit])
        let tuple = ctx.GetTupleTy(args)
        let canonical = arena.ImportType(tuple)
        @Expect(arena.ImportType(TupleType(args)), canonical)
        @Expect(arena.TypeArgument(canonical, 0), arena.ImportType(intTy))
        @Expect(arena.TypeArgument(canonical, 1), arena.ImportType(unit))
        @Expect(arena.ImportType(ctx.GetInvalidTy()), 0u32)
        @Expect(arena.ReadType(0).kind, UInt8(TypeKindIndex(TypeKind.TYPE_INVALID)))
        let cj = arena.ImportType(ctx.GetFuncTy(args, intTy))
        let c = arena.ImportType(ctx.GetFuncTy(args, intTy, isCFunc: true, hasVarLenParam: true))
        @Expect(cj != c)
        @Expect(arena.ReadType(cj).flags, 0u16)
        @Expect(arena.ReadType(c).flags, 3u16)
        @Expect(arena.TypeArgument(c, 2), arena.ImportType(intTy))
        @Expect(arena.ReadType(arena.ImportType(ctx.GetRawArrayTy(intTy, dims: 3))).auxBits, 3u64)
        @Expect(arena.ReadType(arena.ImportType(ctx.GetVArrayTy(intTy, 100))).auxBits, 100u64)
    }

    @TestCase
    func ModalTypeKeysStayDistinct(): Unit {
        let ctx = CHIRContext()
        let arena = ChirTypeArena()
        let args = ArrayList<Type>([ctx.GetInt64Ty()])
        let plain = ctx.GetTupleTy(args)
        let maybe = ctx.GetTupleTy(args, modal: ModalInfo(CHIRMode.MAYBE))
        let must = ctx.GetTupleTy(args, modal: ModalInfo(CHIRMode.MUST))
        let a = arena.ImportType(plain)
        let b = arena.ImportType(maybe)
        let c = arena.ImportType(must)
        @Assert(a != b && b != c && a != c)
        @Expect(arena.ReadType(b).modal, 1u8)
        @Expect(arena.ReadType(c).modal, 2u8)
        @Expect(arena.ImportType(ctx.GetTupleTy(args, modal: ModalInfo(CHIRMode.MAYBE))), b)
        @Expect(MangleType(plain) != MangleType(must))
    }

    @TestCase
    func DistinctGenericBindersAndRecursiveNominals(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let packageDecl = builder.CreatePackage("arena.types")
        let node = builder.CreateClass(DebugLocation(), "Node", "_CN4NodeE", "arena.types", true, false)
        let nodeType = ctx.GetClassTy(node, ArrayList<Type>())
        node.SetType(nodeType)
        node.AddInstanceVar(MemberVarInfo("next", ctx.GetRefTy(nodeType), rawMangledName: "_next"))
        let upper = ArrayList<Type>([nodeType])
        let t = ctx.GetGenericTy("arena.first.T", "T")
        let u = ctx.GetGenericTy("arena.second.T", "T")
        t.SetUpperBounds(upper)
        let arena = ChirTypeArena()
        arena.ImportPackageDecls(packageDecl)
        let a = arena.ImportType(t)
        let b = arena.ImportType(u)
        @Expect(a != b)
        @Expect(arena.ReadType(a).binderId != arena.ReadType(b).binderId)
        @Expect(arena.ReadType(a).auxBits, arena.ReadType(b).auxBits)
        @Expect(arena.ImportType(ctx.GetGenericTy("arena.first.T", "T")), a)
        let nominal = arena.ImportType(nodeType)
        @Expect(arena.TypeAuxiliary(a, 0), nominal)
        let id = arena.ReadType(nominal).defId
        let def = arena.ReadDefinition(id)
        @Expect(def.typeId, nominal)
        @Expect(arena.ReadString(def.sourceName), "Node")
        @Expect(def.members.len, 1u32)
        let member = arena.ReadMember(arena.DeclarationIdAt(def.members, 0))
        @Expect(arena.ReadString(member.name), "next")
        @Expect(arena.TypeArgument(member.typeId, 0), nominal)
    }

    @TestCase
    func StringAndConstantPoolsKeepExactBytesAndBits(): Unit {
        let arena = ChirTypeArena()
        let id = arena.strings.Intern("é\u{0}𐐀")
        @Expect(id, 0u32)
        @Expect(arena.ReadString(id), "é\u{0}𐐀")
        @Expect(arena.strings.Intern("é\u{0}𐐀"), id)
        @Expect(arena.strings.Intern("é\u{0}𐐁") != id)
        let bits = 0x7FF8_0000_0000_0042u64
        let nan = arena.ImportConstant(FloatLiteral(Float64.fromBits(bits)))
        @Expect(arena.ReadConstant(nan).bits, bits)
        @Expect(arena.ImportConstant(FloatLiteral(Float64.fromBits(bits))), nan)
    }

    @TestCase
    func ReplacingDuplicateOperandRetainsOneUse(): Unit {
        let f = ArenaFixture()
        let original = f.NewValue()
        let replacement = f.NewValue()
        let expr = f.arena.AppendExpr(f.entry, ExprKind.TUPLE, [original, original])
        f.arena.ReplaceOperand(expr, 0, replacement)
        @Assert(f.arena.ReadValue(original).userLen, 1u32)
        @Expect(f.arena.User(original, 0), expr)
        @Expect(f.arena.ReadValue(replacement).userLen, 1u32)
        @Expect(f.arena.Operand(expr, 1), original)
        ChirArenaVerifier.Verify(f.arena)
    }

    @TestCase
    func ReplacingSingleOperandRemovesItsUse(): Unit {
        let f = ArenaFixture()
        let original = f.NewValue()
        let replacement = f.NewValue()
        let expr = f.arena.AppendExpr(f.entry, ExprKind.NEG, [original], payload: [0u64])
        f.arena.ReplaceOperand(expr, 0, replacement)
        @Expect(f.arena.ReadValue(original).userLen, 0u32)
        @Expect(f.arena.User(replacement, 0), expr)
        ChirArenaVerifier.Verify(f.arena)
    }

    @TestCase
    func RepeatedSwitchTargetsKeepPredecessorsUntilLastEdge(): Unit {
        let f = ArenaFixture()
        let target = f.arena.CreateBlock(f.group)
        let replacement = f.arena.CreateBlock(f.group)
        let a = f.arena.ReadBlock(target).value
        let b = f.arena.ReadBlock(replacement).value
        let expr = f.arena.AppendExpr(f.entry, ExprKind.MULTIBRANCH, [f.NewValue(), a, a, b], payload: [0u64, 3, 5])
        @Expect(f.arena.ReadBlock(target).predLen, 1u32)
        f.arena.ReplaceSuccessor(expr, 0, replacement)
        @Expect(f.arena.ReadBlock(target).predLen, 1u32)
        @Expect(f.arena.ReadValue(a).userLen, 1u32)
        @Expect(f.arena.ReadBlock(replacement).predLen, 1u32)
        ChirArenaVerifier.Verify(f.arena)
        f.arena.ReplaceUses(a, b)
        @Expect(f.arena.ReadBlock(target).predLen, 0u32)
        @Expect(f.arena.Predecessor(replacement, 0), f.entry)
        @Expect(f.arena.ReadValue(b).userLen, 3u32)
        ChirArenaVerifier.Verify(f.arena)
    }

    @TestCase
    func WideOperandsKeepExactCountsAndPayloadOffsets(): Unit {
        let f = ArenaFixture()
        let operand = f.NewValue()
        let unaryOperand = f.NewValue()
        for (n in [65534i64, 65535i64, 65536i64]) {
            let expr = f.arena.AppendExpr(f.entry, ExprKind.TUPLE, Array<ValId>(n, repeat: operand))
            let unary = f.arena.AppendExpr(f.entry, ExprKind.NEG, [unaryOperand], payload: [0u64])
            @Expect(f.arena.OperandCount(expr), UInt32(n))
            @Expect(f.arena.FirstSuccessor(expr), UInt32(n))
            @Expect(f.arena.Operand(expr, UInt32(n - 1)), operand)
            @Expect(f.arena.ReadValue(operand).userLen, UInt32(n))
            @Expect(f.arena.Payload(expr).len, 0u32)
            @Expect(f.arena.WordAt(f.arena.Payload(unary), 0), 0u64)
            @Expect((f.arena.ReadExpr(expr).flags & ARENA_WIDE) != 0, n >= 65535)
            ChirArenaVerifier.Verify(f.arena)
            f.arena.RemoveExpr(expr)
            f.arena.RemoveExpr(unary)
            @Expect(f.arena.ReadValue(operand).userLen, 0u32)
        }
        ChirArenaVerifier.Verify(f.arena)
    }

    @TestCase
    func LayoutEditsAndFreezeKeepStableIds(): Unit {
        let f = ArenaFixture()
        let destination = f.arena.CreateBlock(f.group)
        let input = f.NewValue()
        let result = f.NewValue()
        let def = f.arena.AppendExpr(f.entry, ExprKind.NEG, [input], result: result, payload: [0u64])
        let exit = f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
        let use = f.arena.InsertBefore(exit, ExprKind.TUPLE, [result, result])
        let targetExit = f.arena.AppendExpr(destination, ExprKind.EXIT, [])
        f.arena.MoveExpr(use, destination, before: targetExit)
        @Expect(f.arena.ReadLink(def).next, exit)
        @Expect(f.arena.ReadLink(use).parent, destination)
        @Expect(f.arena.ReadLink(targetExit).prev, use)
        @Expect(f.arena.ReadValue(result).defExpr, def)
        var rejected = false
        try { f.arena.RemoveExpr(def) } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        f.arena.ReplaceUses(result, input)
        @Expect(f.arena.ReadValue(input).userLen, 3u32)
        f.arena.RemoveExpr(def)
        @Expect(f.arena.IsDeleted(def))
        @Expect(f.arena.ReadValue(result).defExpr, ARENA_INVALID_ID)
        @Expect(f.arena.ReadBlock(f.entry).firstExpr, exit)
        let reader = f.arena.Freeze()
        @Expect(reader.ReadBlock(destination).firstExpr, use)
        var frozen = false
        try { f.arena.RemoveExpr(use) } catch (_: IllegalStateException) { frozen = true }
        @Expect(frozen)
        ChirArenaVerifier.Verify(reader)
    }

    @TestCase
    func LocationsAndHighAttributeWordsRoundTrip(): Unit {
        let f = ArenaFixture()
        let value = f.NewValue()
        let expr = f.arena.AppendExpr(f.entry, ExprKind.NEG, [value], payload: [0u64])
        let high = 1u64 << UInt64(AttributeIndex(Attribute.SYSTEM_STACK) - 64)
        f.arena.SetValueMetadata(value, f.intType, 2u64, high)
        f.arena.SetExprAttributes(expr, 4u64, high)
        @Expect(f.arena.ValueAttributes(value)[1], high)
        @Expect(f.arena.ExprAttributes(expr)[1], high)
        let compact = DebugLocation("unit.cj", 8, Position(2, 3), Position(2, 5))
        let overridePath = DebugLocation("other.cj", 8, Position(2, 3), Position(2, 5))
        let full = DebugLocation("unit.cj", UInt32.Max, Position(2, 3), Position(UInt32.Max, 5000),
            scopeInfo: ArrayList<Int64>([Int64.Min, Int64.Max]))
        let absent = f.arena.EncodeLocation(INVALID_LOCATION)
        @Expect(absent, 0u64)
        @Expect(f.arena.DecodeLocation(absent) == INVALID_LOCATION)
        let packed = f.arena.EncodeLocation(compact)
        @Expect(packed >> 62, 1u64)
        @Expect(f.arena.DecodeLocation(packed) == compact)
        for (location in [overridePath, full]) {
            let encoded = f.arena.EncodeLocation(location)
            @Expect(encoded >> 62, 2u64)
            @Expect(f.arena.DecodeLocation(encoded) == location)
        }
    }

    @TestCase
    func ClassifiesEachOpcodeAndExceptionalTerminator(): Unit {
        for (i in 0..86) {
            let ordinal = UInt8(i)
            let kind = ArenaExprKind(ordinal)
            @Expect(ExprKindIndex(kind), i)
            @Expect(ArenaOpcodeIsTerminator(ordinal), ExprKindMajor(kind) == ExprMajorKind.TERMINATOR)
        }
    }

    @TestCase
    func BuildBodyWithCallsSwitchNestedCaptureAndCatch(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.body")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>(), unit)
        let fn = builder.CreateFunction(sig, "main", packageName: pkg.GetName())
        let callee = builder.CreateFunction(sig, "callee", packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        let success = body.Block()
        let error = body.Block()
        let exit = body.Block()
        body.SetEntryBlock(entry)
        error.SetExceptions(ArrayList<ClassType>())
        let con = entry.Constant(intTy, IntLiteral(42))
        let value = con
        value.MarkResult(Attribute.SYSTEM_STACK)
        let loc = DebugLocation("nested.cj", 9, Position(3, 4), Position(4, 5), scopeInfo: ArrayList<Int64>([2, -3]))
        con.SetDebugLocation(loc)
        con.Annotate(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0)
        let lambdaBody = FixtureGroup(builder, fn)
        entry.Lambda(lambdaBody, sig, sig, identifier: "nested")
        let inner = lambdaBody.Block()
        lambdaBody.SetEntryBlock(inner)
        inner.Debug(unit, value, "captured")
        inner.Exit()
        entry.Apply(unit, callee, args: ArrayList<FixtureOperand>())
        entry.TryBinary(intTy, ExprKind.ADD, value, value, success, error)
        success.MultiBranch(value, exit, ArrayList<UInt64>([42, 43]), ArrayList<FixtureBlock>([exit, exit]))
        error.Jump(exit)
        exit.Exit()

        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let first = FixtureFunctionBody(pkg, fn, types)
        let second = FixtureFunctionBody(pkg, fn, types)
        ChirArenaVerifier.Verify(first)
        ChirArenaVerifier.Verify(second)
        @Expect(first.GroupCount(), 2u32)
        @Expect(first.BlockCount(), 5u32)
        @Expect(first.ExprCount(), 9u32)
        @Expect(first.ReadBlock(3).predLen, 2u32)
        @Expect(first.ReadBlock(2).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(first.CatchTypes(2).len, 0u32)
        @Expect(first.DecodeLocation(first.ReadExpr(0).packedLoc) == loc)
        let annotation = first.ReadAnnotation(first.ExprAnnotations(0), 0)
        @Expect(annotation.kind, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND)
        @Expect(annotation.bits, 0u64)
        let imported = first.ReadExpr(0).result
        let literal = first.Operand(0, 0)
        @Expect(types.ReadConstant(first.ReadValue(literal).meta).bits, 42u64)
        @Expect(first.ValueAttributes(imported)[1] != 0)
        let nested = first.IdAt(first.OwnedGroups(1), 0)
        @Expect(first.ReadGroup(nested).ownerExpr, 1u32)
        let captures = first.GetCapturedVariables(1)
        @Assert(captures.size, 1)
        @Expect(captures[0], imported)
        for (i in 0..Int64(first.ExprCount())) {
            let id = UInt32(i)
            @Expect(first.ReadExpr(id).kind, second.ReadExpr(id).kind)
            @Expect(first.ReadLink(id).parent, second.ReadLink(id).parent)
            @Expect(first.ReadExpr(id).result, second.ReadExpr(id).result)
            for (op in 0..Int64(first.OperandCount(id))) {
                @Expect(first.Operand(id, UInt32(op)), second.Operand(id, UInt32(op)))
            }
        }
        first.Freeze()
    }

    @TestCase
    func CodeGenRetentionFlagsAreIndependent(): Unit {
        for (flags in 0..16) {
            let functions = (flags & 1) != 0
            let locations = (flags & 2) != 0
            let originals = (flags & 4) != 0
            let reflection = (flags & 8) != 0
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types)
            pkg.wireMetadata.captureWire = false
            let id = types.AddFunction(FuncSlot())
            let ctor = types.AddEnumConstructor(ArenaEnumConstructorSlot())
            let member = types.AddMember(ArenaMemberSlot())
            let global = types.AddGlobal(GlobalSlot())
            let def = types.ReserveDefinition(DefSlot())
            let ctx = CHIRContext()
            let ty = types.ImportType(ctx.GetInt64Ty())
            let loc = DebugLocation("test.cj", 1u32, Position(4, 2), Position(4, 8))
            var data = WireDeclExtra()
            data.loc = types.EncodeFunctionLocation(loc)
            pkg.wireMetadata.globals[global] = data
            pkg.wireMetadata.ctors[ctor] = data
            data.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC, 1u64)])
            pkg.wireMetadata.defs[def] = data
            data.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, data.loc)])
            data.originalName = types.strings.Intern("lambda")
            data.originalSig = types.ImportType(ctx.GetFuncTy(ArrayList<Type>([ctx.GetInt64Ty()]), ctx.GetUnitTy()))
            data.originalGenerics = types.StoreDeclarationIds([ty])
            pkg.wireMetadata.funcs[id] = data
            data.factory = types.strings.Intern("factory")
            pkg.wireMetadata.members[member] = data

            let body = ChirFuncArena(types, functionId: id)
            let root = body.CreateGroup()
            body.SetRootGroup(root)
            let param = body.CreateValue(ARENA_PARAMETER, ty)
            body.SetValueMetadata(param, ty, 0, 0, sourceName: types.strings.Intern("arg"))
            body.SetGroupParameters(root, [param])
            pkg.AddFunctionBody(id, body)
            pkg.wireMetadata.params[(UInt64(id) << 32) | UInt64(param)] = data

            pkg.ReleaseWireMetadataForCodeGen(keepFuncLocations: functions, keepLocations: locations,
                keepDebugOriginals: originals, keepReflection: reflection)
            pkg.DetachBody(id)
            @Expect(pkg.FunctionLocation(id) == loc, locations || functions)
            let retained = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
            @Expect(retained.annotations.len, 0u32)
            @Expect(pkg.ConstructorLocation(ctor) == loc, locations)
            @Expect(pkg.GlobalLocation(global) == loc, locations)
            @Expect(pkg.DefinitionLocation(def) == loc, locations)
            @Expect(pkg.IsCapturedClass(def), locations || originals)
            @Expect(pkg.MemberLocation(member) == loc, locations)
            @Expect(pkg.FunctionOriginalName(id), if (originals) { data.originalName } else { ARENA_INVALID_ID })
            @Expect(pkg.FunctionOriginalSignature(id), if (originals) { data.originalSig } else { ARENA_INVALID_ID })
            let generics = pkg.FunctionOriginalGenerics(id)
            @Expect(generics.len, if (originals) { 1u32 } else { 0u32 })
            if (originals) { @Expect(types.DeclarationIdAt(generics, 0), ty) }
            @Expect(pkg.MemberAnnotationFactory(member), if (reflection) { "factory" } else { "none" })
            @Expect(pkg.wireMetadata.params.isEmpty())
            @Expect(pkg.wireMetadata.members.isEmpty(), !locations && !reflection)
            let params = pkg.FunctionParameters(id)
            if (reflection) {
                @Assert(params.size, 1)
                @Expect(params[0].sourceName, "arg")
                @Expect(params[0].typeId, ty)
                @Expect(params[0].factory, data.factory)
            } else {
                @Expect(params.isEmpty())
            }
        }
    }

    @TestCase
    func ReflectionSkipsDetachedDefinitions(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types)
        pkg.wireMetadata.captureWire = false
        var row = FuncSlot()
        row.defined = true
        let id = types.AddFunction(row)
        pkg.AddFunctionBody(id, ChirFuncArena(types, functionId: id))
        pkg.DetachBody(id)
        @Assert(types.ReadFunction(id).defined)
        pkg.ReleaseWireMetadataForCodeGen(keepReflection: true)
        @Expect(pkg.FunctionParameters(id).isEmpty())
    }

    @TestCase
    func ReleasingReflectionHidesParametersInFullWirePackages(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types)
        let id = types.AddFunction(FuncSlot())
        let body = ChirFuncArena(types, functionId: id)
        let ty = types.ImportType(CHIRContext().GetInt64Ty())
        let param = body.CreateValue(ARENA_PARAMETER, ty)
        body.SetValueMetadata(param, ty, 0, 0, sourceName: types.strings.Intern("arg"))
        pkg.AddFunctionBody(id, body)
        @Assert(pkg.FunctionParameters(id)[0].sourceName, "arg")
        pkg.ReleaseWireMetadataForCodeGen(keepReflection: false)
        @Expect(pkg.FunctionParameters(id).isEmpty())
        @Expect(pkg.ToWirePackage().functions[0].ReadValue(param).typeId, ty)
    }

    @TestCase
    func CodeGenReusesDetachedDeclarationParametersUntilReleased(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types)
        pkg.wireMetadata.captureWire = false
        let id = types.AddFunction(FuncSlot())
        let parameters = HashMap<FuncId, Array<ArenaParameterMetadata>>()
        parameters[id] = [ArenaParameterMetadata("declared", types.ImportType(CHIRContext().GetInt64Ty()),
            ARENA_INVALID_ID)]
        pkg.BindReflectionParameters(parameters)
        pkg.ReleaseWireMetadataForCodeGen(keepReflection: true)
        @Expect(pkg.FunctionParameters(id)[0].sourceName, "declared")
        pkg.ReleaseWireMetadataForCodeGen()
        @Expect(pkg.FunctionParameters(id).isEmpty())
    }

    @TestCase
    func RecapturingClearedParameterAnnotationsRemovesEmptyMetadata(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let pkg = builder.CreatePackage("recapture")
        let signature = ctx.GetFuncTy(ArrayList<Type>([ctx.GetInt64Ty()]), ctx.GetUnitTy())
        let fn = builder.CreateFunction(signature, "declared", packageName: pkg.GetName())
        fn.EnableAttr(Attribute.IMPORTED)
        let param = builder.CreateParameter(ctx.GetInt64Ty(), INVALID_LOCATION, fn)
        param.GetAnnoInfo().Add("ParameterAnnotation")
        let arena = FixturePackage(pkg)
        @Assert(arena.wireMetadata.params.size, 1)

        param.SetAnnoInfo(AnnoInfo())
        CaptureArenaDeclarationMetadata(arena, pkg)
        @Expect(arena.wireMetadata.params.isEmpty())
    }

    @TestCase
    func DeclarationRowsPreserveAbiAndVTableOrder(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.symbols")
        let owner = builder.CreateClass(DebugLocation(), "Owner", "_CN5OwnerE", pkg.GetName(), true, false)
        let ownerTy = ctx.GetClassTy(owner, ArrayList<Type>())
        owner.SetType(ownerTy)
        let ref = ctx.GetRefTy(ownerTy)
        let result = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>([ref]), result, isCFunc: true)
        let first = builder.CreateFunction(sig, "first", srcCodeIdentifier: "first", rawMangledName: "_first",
            packageName: pkg.GetName())
        let second = builder.CreateFunction(sig, "second", srcCodeIdentifier: "second", rawMangledName: "_second",
            packageName: pkg.GetName())
        owner.AddMethod(first)
        owner.AddMethod(second)
        let secondMethod = VirtualMethodInfo(FuncSigInfo(sig, funcName: "second"), second,
            AttributeInfo(), sig, ownerTy, result)
        let firstMethod = VirtualMethodInfo(FuncSigInfo(sig, funcName: "first"), first,
            AttributeInfo(), sig, ownerTy, result)
        owner.GetModifiableDefVTable().AddNewItemToTypeVTable(ownerTy,
            ArrayList<VirtualMethodInfo>([secondMethod, firstMethod]))
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let ownerId = types.ImportDefinition(owner)
        let slot = types.ReadDefinition(ownerId)
        let table = types.ReadVTable(types.DeclarationIdAt(slot.vtables, 0))
        @Expect(table.parent, types.ImportType(ownerTy))
        @Expect(table.methods.len, 2u32)
        let virtual0 = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        let virtual1 = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 1))
        @Expect(virtual0.implementation, types.ImportFunctionDecl(second))
        @Expect(virtual1.implementation, types.ImportFunctionDecl(first))
        let symbol = types.ReadFunction(virtual1.implementation)
        @Expect(symbol.signature, virtual1.signature)
        @Expect(types.ReadType(symbol.signature).flags, 2u16)
        @Expect(types.ReadString(symbol.linkageName), "_first")
        @Expect(types.ReadString(symbol.packageName), pkg.GetName())
    }

    @TestCase
    func ImportInvokeVirtualOffsetAndExceptionalEdges(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.dispatch")
        let intTy = ctx.GetInt64Ty()
        let sig = ctx.GetFuncTy(ArrayList<Type>([intTy]), intTy)
        let host = builder.CreateFunction(sig, "host", packageName: pkg.GetName())
        let method = builder.CreateFunction(sig, "method", packageName: pkg.GetName())
        let body = FixtureGroup(builder, host)
        let entry = body.Block()
        let normal = body.Block()
        let error = body.Block()
        body.SetEntryBlock(entry)
        let param = builder.CreateParameter(intTy, INVALID_LOCATION, host)
        let call = FixtureDispatch(method, param,
            FixtureCall(instTypeArgs: ArrayList<Type>([intTy]), thisType: intTy),
            overflowStrategy: OverflowStrategy.WRAPPING)
        let invoke = entry.Invoke(intTy, call)
        invoke.SetOffset(0)
        let tryInvoke = entry.TryInvoke(intTy, call, normal, error)
        tryInvoke.SetOffset(7)
        normal.Exit(invoke)
        error.Exit()
        let types = ChirTypeArena()
        let arena = FixtureFunctionBody(pkg, host, types)
        ChirArenaVerifier.Verify(arena)
        @Expect(arena.IsTerminator(1))
        @Expect(arena.FirstSuccessor(1), 2u32)
        @Expect(arena.ReadValue(arena.Operand(1, 2)).meta, 1u32)
        @Expect(arena.ReadValue(arena.Operand(1, 3)).meta, 2u32)
        let payload = arena.Payload(0)
        @Expect(arena.WordAt(payload, 3), 1u64)
        @Expect(arena.WordAt(payload, 4), 0u64)
        @Expect(arena.WordAt(arena.Payload(1), 4), 7u64)
        let typeArgs = ArenaSpan.Unpack(arena.WordAt(payload, 0))
        @Expect(arena.IdAt(typeArgs, 0), types.ImportType(intTy))
        @Expect(arena.WordAt(payload, 1), UInt64(types.ImportType(intTy)))
    }

    @TestCase
    func ImportPreservesStructEnumAndFunctionMetadata(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.wire")
        let name = pkg.GetName()
        let packed = builder.CreateStruct(INVALID_LOCATION, "Packed", "_Packed", name, false)
        packed.SetCStruct(true)
        packed.SetPacked(true)
        packed.SetAlignment(Some(32i64))
        let unspecified = builder.CreateStruct(INVALID_LOCATION, "Plain", "_Plain", name, false)
        let variants = builder.CreateEnum(INVALID_LOCATION, "Variants", "_Variants", name, false, true)
        let intTy = ctx.GetInt64Ty()
        let signature = ctx.GetFuncTy(ArrayList<Type>([intTy]), ctx.GetUnitTy())
        variants.AddCtor(EnumCtorInfo("One", ArrayList<Type>([intTy]), mangledName: "_one", funcType: Some(signature)))
        variants.AddCtor(EnumCtorInfo("Empty", ArrayList<Type>(), mangledName: "_empty"))
        let exhaustive = builder.CreateEnum(INVALID_LOCATION, "Closed", "_Closed", name, false, false)
        let wrapper = builder.CreateFunction(signature, "wrapper", packageName: name)
        wrapper.SetCFFIWrapper(true)
        wrapper.SetPropLocation(DebugLocation("props.cj", UInt32.Max, Position(8, 3), Position(9, 6),
            scopeInfo: ArrayList<Int64>([-7, 6000])))
        let regular = builder.CreateFunction(signature, "regular", packageName: name)
        regular.SetPropLocation(DebugLocation("props.cj", 11, Position(12, 9), Position(12, 14)))

        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let reader: ChirTypeReader = types
        let layout = reader.ReadDefinition(types.ImportDefinition(packed))
        @Expect(layout.isCStruct, packed.IsCStruct())
        @Expect(layout.isPacked, packed.IsPacked())
        @Expect(layout.hasAlignment)
        @Expect(layout.alignment, packed.GetAlignment().getOrThrow())
        let ordinary = reader.ReadDefinition(types.ImportDefinition(unspecified))
        @Expect(!ordinary.hasAlignment && !ordinary.isPacked && !ordinary.isCStruct)
        let variant = reader.ReadDefinition(types.ImportDefinition(variants))
        @Expect(variant.isExhaustive, variants.IsExhaustive())
        @Expect(reader.ReadDefinition(types.ImportDefinition(exhaustive)).isExhaustive)
        let declaredCtors = variants.GetCtors()
        @Assert(variant.constructors.len, UInt32(declaredCtors.size))
        for (i in 0..declaredCtors.size) {
            let expected = declaredCtors[i]
            let actual = reader.ReadEnumConstructor(reader.DeclarationIdAt(variant.constructors, UInt32(i)))
            @Expect(reader.ReadString(actual.name), expected.name)
            @Expect(reader.ReadString(actual.mangledName), expected.mangledName)
            let expectedSignature = if (let Some(ty) <- expected.funcType) { types.ImportType(ty) }
                else { ARENA_INVALID_ID }
            @Expect(actual.signature, expectedSignature)
            @Assert(actual.payloadTypes.len, UInt32(expected.payloadTypes.size))
            for (j in 0..expected.payloadTypes.size) {
                @Expect(reader.DeclarationIdAt(actual.payloadTypes, UInt32(j)), types.ImportType(expected.payloadTypes[j]))
            }
        }
        let wrapSlot = reader.ReadFunction(types.ImportFunctionDecl(wrapper))
        let regularSlot = reader.ReadFunction(types.ImportFunctionDecl(regular))
        @Expect(wrapSlot.isCFFIWrapper, wrapper.IsCFFIWrapper())
        @Expect(regularSlot.isCFFIWrapper, regular.IsCFFIWrapper())
        @Expect(wrapSlot.propLoc >> 62, 2u64)
        @Expect(regularSlot.propLoc >> 62, 1u64)
        @Expect(reader.DecodeFunctionLocation(wrapSlot.propLoc) == wrapper.GetPropLocation())
        @Expect(reader.DecodeFunctionLocation(regularSlot.propLoc) == regular.GetPropLocation())
    }

    @TestCase
    func ImportPackageRecordsBothInitRoots(): Unit {
        let ctx = CHIRContext()
        let pkg = Package("arena.roots")
        let sig = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy())
        let packageInit = Function(sig, "init", "init", "_init", pkg.GetName())
        let literalInit = Function(sig, "literal", "literal", "_literal", pkg.GetName())
        pkg.SetPackageInitFunc(Some(packageInit))
        pkg.SetPackageLiteralInitFunc(literalInit)
        let types = ChirTypeArena()
        let reader: ChirTypeReader = types
        @Expect(reader.PackageInitFuncId(), ARENA_INVALID_ID)
        @Expect(reader.PackageLiteralInitFuncId(), ARENA_INVALID_ID)
        types.ImportPackageDecls(pkg)
        let initRoot = reader.PackageInitFuncId()
        let literalRoot = reader.PackageLiteralInitFuncId()
        @Assert(initRoot != literalRoot && initRoot != ARENA_INVALID_ID && literalRoot != ARENA_INVALID_ID)
        @Expect(reader.ReadString(reader.ReadFunction(initRoot).linkageName), packageInit.GetRawMangledName())
        @Expect(reader.ReadString(reader.ReadFunction(literalRoot).linkageName), literalInit.GetRawMangledName())
    }

    @TestCase
    func EnumConstructorRoundTripsNamedAnnotationFactory(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("arena.enum_annotations")
        let variants = builder.CreateEnum(INVALID_LOCATION, "Variants", "_Variants", pkg.GetName(), false, false)
        let location = DebugLocation("annotation.cj", 5, Position(3, 4), Position(4, 9))
        let args = ArrayList<String>(["first", "second"])
        let annotations = ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("First", args, location),
            CustomAnnoInstance("Second", ArrayList<String>(), INVALID_LOCATION)
        ])
        let info = AnnoInfo("_makeCtorAnnotations", annotations)
        variants.AddCtor(EnumCtorInfo("Named", ArrayList<Type>(), annoInfo: info))
        variants.AddCtor(EnumCtorInfo("Default", ArrayList<Type>()))
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let reader: ChirTypeReader = types
        let constructors = reader.ReadDefinition(types.ImportDefinition(variants)).constructors
        let named = reader.DeclarationIdAt(constructors, 0)
        let actual = reader.DecodeEnumConstructorAnnoInfo(named)
        @Expect(actual.GetAnnoFactoryFuncMangledName(), info.GetAnnoFactoryFuncMangledName())
        @Expect(actual.IsAvailable(), info.IsAvailable())
        let instances = actual.GetCustomAnnoInstances()
        @Assert(instances.size, 2)
        @Expect(instances[0].GetAnnoClassName(), "First")
        @Expect(instances[0].GetArgValues().toArray(), args.toArray())
        @Expect(instances[0].GetDebugLocation() == location)
        @Expect(instances[1].GetAnnoClassName(), "Second")
        @Expect(instances[1].GetArgValues().isEmpty())
        @Expect(instances[1].GetDebugLocation() == INVALID_LOCATION)
        let absent = reader.DecodeEnumConstructorAnnoInfo(reader.DeclarationIdAt(constructors, 1))
        @Expect(absent.GetAnnoFactoryFuncMangledName(), "none")
        @Expect(!absent.IsAvailable())
        @Expect(absent.GetCustomAnnoInstances().isEmpty())
    }

    @TestCase
    func LambdaParametersAndReturnSlotFollowGroupEdits(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.lambda_parameters")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), unit), "host", packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let sig = ctx.GetFuncTy(ArrayList<Type>([intTy]), intTy)
        let nested = FixtureGroup(builder, fn)
        entry.Lambda(nested, sig, sig, identifier: "nested")
        let oldParam = nested.ParameterOf(intTy, INVALID_LOCATION)
        let inner = nested.Block()
        nested.SetEntryBlock(inner)
        inner.Debug(unit, oldParam, "parameter")
        inner.Allocate(ctx.GetRefTy(intTy), intTy).ReturnSlot()
        inner.Exit()
        entry.Exit()

        let arena = FixturePackage(pkg).GetBody(0).getOrThrow()
        let lambdaId: ExprId = 0
        let group = arena.IdAt(arena.OwnedGroups(lambdaId), 0)
        let oldParams = arena.LambdaParameters(lambdaId)
        @Assert(oldParams.len, 1u32)
        let oldParamId = arena.IdAt(oldParams, 0)
        @Expect(arena.Operand(1, 0), oldParamId)
        let oldReturnId = arena.LambdaReturnValue(lambdaId)
        @Assert(oldReturnId != ARENA_INVALID_ID)
        @Expect(arena.GetCapturedVariables(lambdaId).isEmpty())

        let ty = arena.ReadValue(oldParamId).typeId
        let param = arena.CreateValue(ARENA_PARAMETER, ty)
        let result = arena.CreateValue(ARENA_LOCAL, ty)
        arena.SetGroupParameters(group, [param], returnValue: result)
        let reader = arena.Freeze()
        let params = reader.LambdaParameters(lambdaId)
        @Assert(params.len, 1u32)
        @Expect(reader.IdAt(params, 0), param)
        @Expect(reader.LambdaReturnValue(lambdaId), result)
        @Expect(reader.Payload(lambdaId).len, 7u32)
        @Expect(reader.GetCapturedVariables(lambdaId), [oldParamId])
    }

    @TestCase
    func LambdaCapturesFollowOperandEdits(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.captures")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>(), unit)
        let fn = builder.CreateFunction(sig, "host", packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let xExpr = entry.Constant(intTy, IntLiteral(1))
        entry.Constant(intTy, IntLiteral(2))
        let x = xExpr
        let nested = FixtureGroup(builder, fn)
        let lambda = entry.Lambda(nested, sig, sig)
        let inner = nested.Block()
        nested.SetEntryBlock(inner)
        let debug = inner.Debug(unit, x, "captured")
        inner.Exit()
        entry.Exit()

        let arena = FixturePackage(pkg).GetBody(0).getOrThrow()
        let lambdaId = lambda.id
        let debugId = debug.id
        let xId = arena.ReadExpr(0).result
        let yId = arena.ReadExpr(1).result
        let before = arena.GetCapturedVariables(lambdaId)
        @Assert(before.size, 1)
        @Expect(before[0], xId)

        arena.ReplaceOperand(debugId, 0, yId)
        let edited = arena.GetCapturedVariables(lambdaId)
        @Assert(edited.size, 1)
        @Expect(edited[0], yId)

        arena.ReplaceUses(yId, xId)
        let after = arena.Freeze().GetCapturedVariables(lambdaId)
        @Assert(after.size, 1)
        @Expect(after[0], xId)
    }

    @TestCase
    func FreezeRejectsBranchWithoutCondition(): Unit {
        let f = ArenaFixture()
        let yes = f.arena.CreateBlock(f.group)
        let no = f.arena.CreateBlock(f.group)
        f.arena.AppendExpr(f.entry, ExprKind.BRANCH, [f.arena.ReadBlock(yes).value, f.arena.ReadBlock(no).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))])
        @Expect(VerificationError(f.arena), "BRANCH requires a condition")
        @Expect(FreezeError(f.arena), "BRANCH requires a condition")
    }

    @TestCase
    func FreezeRejectsMultiBranchCaseMismatch(): Unit {
        let f = ArenaFixture()
        let fallback = f.arena.CreateBlock(f.group)
        let target = f.arena.CreateBlock(f.group)
        f.arena.AppendExpr(f.entry, ExprKind.MULTIBRANCH,
            [f.NewValue(), f.arena.ReadBlock(fallback).value, f.arena.ReadBlock(target).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.MATCH_EXPR))])
        @Expect(VerificationError(f.arena), "invalid MULTIBRANCH selector or case payload")
        @Expect(FreezeError(f.arena), "invalid MULTIBRANCH selector or case payload")
    }

    @TestCase
    func FreezeRejectsMalformedAdd(): Unit {
        let cases: Array<(UInt32, Array<UInt64>, String)> = [
            (0, [], "invalid arena opcode operands"),
            (1, [0u64], "invalid arena opcode operands"),
            (2, [], "invalid arena overflow payload"),
            (2, [0u64, 0], "invalid arena overflow payload")
        ]
        for ((count, payload, message) in cases) {
            let f = ArenaFixture()
            f.arena.AppendExpr(f.entry, ExprKind.ADD, Array<ValId>(Int64(count), { _ => f.NewValue() }),
                result: f.NewValue(), payload: payload)
            f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
            @Expect(VerificationError(f.arena), message)
            @Expect(FreezeError(f.arena), message)
        }
    }

    @TestCase
    func FreezeRejectsTupleWithoutOperands(): Unit {
        let f = ArenaFixture()
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let pkg = builder.CreatePackage("arena.empty_tuple")
        let variants = builder.CreateEnum(INVALID_LOCATION, "Variants", "_Variants", pkg.GetName(), false, false)
        variants.AddCtor(EnumCtorInfo("Only", ArrayList<Type>()))
        let enumType = f.types.ImportType(ctx.GetEnumTy(variants, ArrayList<Type>()))
        let result = f.arena.CreateValue(ARENA_LOCAL, enumType)
        f.arena.AppendExpr(f.entry, ExprKind.TUPLE, [], result: result)
        f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
        @Expect(FreezeError(f.arena), "invalid arena opcode operands")
    }

    @TestCase
    func FreezeRejectsInoutParamWithoutOperands(): Unit {
        let f = ArenaFixture()
        let ordinal = UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.INOUT_PARAM))
        f.arena.AppendExpr(f.entry, ExprKind.INTRINSIC, [], result: f.NewValue(),
            payload: [ArenaSpan().Pack(), ordinal])
        f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
        @Expect(FreezeError(f.arena), "INOUT_PARAM requires one operand")
    }

    @TestCase
    func FreezeRejectsMalformedSizeOfAndAlignOf(): Unit {
        for (kind in [IntrinsicKind.SIZE_OF, IntrinsicKind.ALIGN_OF]) {
            let ordinal = UInt64(ArenaIntrinsicOrdinal(kind))
            for ((operandCount, typeCount) in [(0i64, 0i64), (0i64, 2i64), (1i64, 1i64), (0i64, 1i64)]) {
                let f = ArenaFixture()
                let typeArgs = f.arena.StoreIds(Array<ChirTypeId>(typeCount, repeat: f.intType))
                let operands = Array<ValId>(operandCount, { _ => f.NewValue() })
                f.arena.AppendExpr(f.entry, ExprKind.INTRINSIC, operands, result: f.NewValue(),
                    payload: [typeArgs.Pack(), ordinal])
                f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
                let expected = if (operandCount == 0 && typeCount == 1) { "" }
                    else { "SIZE_OF and ALIGN_OF require one type argument and no operands" }
                @Expect(FreezeError(f.arena), expected)
            }
        }
    }

    @TestCase
    func FreezeRejectsMalformedTryIntrinsic(): Unit {
        for ((kind, message) in [
            (IntrinsicKind.INOUT_PARAM, "INOUT_PARAM requires one operand"),
            (IntrinsicKind.SIZE_OF, "SIZE_OF and ALIGN_OF require one type argument and no operands")
        ]) {
            let f = ArenaFixture()
            let normal = f.arena.CreateBlock(f.group)
            let exceptional = f.arena.CreateBlock(f.group)
            f.arena.AppendExpr(normal, ExprKind.EXIT, [])
            f.arena.AppendExpr(exceptional, ExprKind.EXIT, [])
            f.arena.AppendExpr(f.entry, ExprKind.TRY_INTRINSIC,
                [f.arena.ReadBlock(normal).value, f.arena.ReadBlock(exceptional).value], result: f.NewValue(),
                payload: [ArenaSpan().Pack(), UInt64(ArenaIntrinsicOrdinal(kind))])
            @Expect(FreezeError(f.arena), message)
        }
    }

    @TestCase
    func ImportPreservesLiveLambdaParameterDefault(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.lambda_default")
        let intTy = ctx.GetInt64Ty()
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), "host",
            packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let localSig = ctx.GetFuncTy(ArrayList<Type>([intTy]), ctx.GetUnitTy())
        let helperSig = ctx.GetFuncTy(ArrayList<Type>(), intTy)
        let localGroup = FixtureGroup(builder, fn)
        let helperGroupPlan = FixtureGroup(builder, fn)
        entry.Lambda(localGroup, localSig, localSig, isLocalFunc: true, identifier: "local")
        let param = localGroup.ParameterOf(intTy, INVALID_LOCATION)
        entry.Emit({ e, at =>
            let host = e.V(param).id
            let signature = e.b.pool.ImportType(helperSig)
            let helper = e.b.CreateLambda(signature, signature, helperGroupPlan.id, at,
                isLocalFunc: true, identifier: "defaultHelper", hostParameter: host)
            e.b.body.SetParameterDefaultValue(host, helper.id)
            helper
        })
        localGroup.Block().Exit()
        helperGroupPlan.Block().Exit()
        entry.Exit()

        let types = ChirTypeArena()
        let reader = FixtureFunctionBody(pkg, fn, types).Freeze()
        let rootEntry = reader.ReadGroup(reader.RootGroup()).entry
        let localId = reader.ReadBlock(rootEntry).firstExpr
        let helperId = reader.ReadLink(localId).next
        let paramId = reader.IdAt(reader.LambdaParameters(localId), 0)
        let helperValue = reader.ParameterDefaultValue(paramId)
        @Expect(helperValue, reader.ReadExpr(helperId).result)
        @Expect(ArenaValueTag(helperValue), ARENA_LOCAL)
        @Expect(reader.ReadValue(helperValue).defExpr, helperId)

        let edited = FixtureFunctionBody(pkg, fn, types)
        let helperGroup = edited.IdAt(edited.OwnedGroups(helperId), 0)
        let groupValue = edited.ReadGroup(helperGroup).value
        let error = try {
            edited.SetParameterDefaultValue(paramId, groupValue)
            ""
        } catch (e: IllegalArgumentException) {
            e.message
        }
        @Expect(error, "arena parameter default must be a function or a live lambda result")
        @Expect(edited.ParameterDefaultValue(paramId), helperValue)
        let helperEntry = edited.ReadGroup(helperGroup).entry
        edited.SetOwnedGroups(helperId, [])
        edited.RemoveExpr(edited.ReadBlock(helperEntry).firstExpr)
        edited.RemoveBlock(helperEntry)
        edited.RemoveGroup(helperGroup)
        edited.RemoveExpr(helperId)
        @Expect(FreezeError(edited), "arena parameter default must be a function or a live lambda result")
    }

    @TestCase
    func ParameterDefaultRejectsBlockGroupValue(): Unit {
        let f = ArenaFixture()
        let parameter = f.arena.CreateValue(ARENA_PARAMETER, f.intType)
        f.arena.SetGroupParameters(f.group, [parameter])
        let helper = f.arena.CreateValue(ARENA_FUNCTION, ARENA_INVALID_ID, meta: f.types.AddFunction(FuncSlot()))
        f.arena.SetParameterDefaultValue(parameter, helper)
        let child = f.arena.CreateGroup()
        let groupValue = f.arena.ReadGroup(child).value
        let error = try {
            f.arena.SetParameterDefaultValue(parameter, groupValue)
            ""
        } catch (e: IllegalArgumentException) {
            e.message
        }
        @Expect(error, "arena parameter default must be a function or a live lambda result")
        f.arena.RemoveGroup(child)
        f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
        @Expect(f.arena.Freeze().ParameterDefaultValue(parameter), helper)
    }

    @TestCase
    func FreezeRejectsMultiBranchWithOnlyDefault(): Unit {
        let f = ArenaFixture()
        let fallback = f.arena.CreateBlock(f.group)
        f.arena.AppendExpr(f.entry, ExprKind.MULTIBRANCH, [f.NewValue(), f.arena.ReadBlock(fallback).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))])
        f.arena.AppendExpr(fallback, ExprKind.EXIT, [])
        @Expect(VerificationError(f.arena), "invalid MULTIBRANCH selector or case payload")
        @Expect(FreezeError(f.arena), "invalid MULTIBRANCH selector or case payload")
    }

    @TestCase
    func FreezeRejectsInvalidUnaryMemoryAndCastShapes(): Unit {
        let cases: Array<(ExprKind, UInt32, Array<UInt64>, String)> = [
            (ExprKind.NEG, 1, [], "invalid arena overflow payload"),
            (ExprKind.NOT, 2, [0u64], "invalid arena opcode operands"),
            (ExprKind.LOAD, 1, [0u64], "unexpected arena opcode payload"),
            (ExprKind.STORE, 1, [], "invalid arena opcode operands"),
            (ExprKind.FIELD, 1, [], "missing arena index path"),
            (ExprKind.CLASS_STATIC_CAST, 0, [], "invalid arena opcode operands"),
            (ExprKind.NUMERIC_CAST, 1, [], "invalid arena overflow payload"),
            (ExprKind.INSTANCEOF, 1, [], "invalid arena type payload")
        ]
        for ((kind, count, payload, message) in cases) {
            let f = ArenaFixture()
            f.arena.AppendExpr(f.entry, kind, Array<ValId>(Int64(count), { _ => f.NewValue() }), payload: payload)
            @Expect(FreezeError(f.arena), message)
        }
    }

    @TestCase
    func FreezeRejectsInvalidStructuredOpcodeShapes(): Unit {
        let cases: Array<(ExprKind, UInt32, Bool, Array<UInt64>)> = [
            (ExprKind.GOTO, 1, true, []), (ExprKind.EXIT, 2, false, []), (ExprKind.BRANCH, 1, true, []),
            (ExprKind.RAISE_EXCEPTION, 0, false, []), (ExprKind.TRY_APPLY, 0, true, [0u64, UInt64(ARENA_INVALID_ID), 0]),
            (ExprKind.TRY_INVOKE, 1, true, [0u64, UInt64(ARENA_INVALID_ID), 0, 0, 0]),
            (ExprKind.TRY_ADD, 1, true, [0u64]), (ExprKind.TRY_SPAWN, 1, true, []),
            (ExprKind.TRY_ALLOCATE, 0, true, []), (ExprKind.CONSTANT, 1, false, []),
            (ExprKind.DEBUGEXPR, 1, false, []), (ExprKind.LAMBDA, 0, false, [])
        ]
        for ((kind, count, hasTargets, payload) in cases) {
            let f = ArenaFixture()
            let operands = ArrayList<ValId>(Array<ValId>(Int64(count), { _ => f.NewValue() }))
            if (hasTargets) {
                operands.add(f.arena.ReadBlock(f.arena.CreateBlock(f.group)).value)
                if (kind != ExprKind.GOTO) { operands.add(f.arena.ReadBlock(f.arena.CreateBlock(f.group)).value) }
            }
            f.arena.AppendExpr(f.entry, kind, operands.toArray(), payload: payload)
            @Expect(!FreezeError(f.arena).isEmpty())
        }
    }

    private func VerificationError(arena: ChirBodyReader): String {
        return try { ChirArenaVerifier.Verify(arena); "" } catch (e: IllegalArgumentException) { e.message }
    }

    private func FreezeError(arena: ChirArenaEditor): String {
        return try { arena.Freeze(verify: true); "" } catch (e: IllegalArgumentException) { e.message }
    }

    @TestCase
    func ImportPreservesMovedDebugUserOrder(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.user_order")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), unit), "host", packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let constant = entry.Constant(intTy, IntLiteral(1))
        let x = constant
        let a = entry.Debug(unit, x, "A")
        let b = entry.Debug(unit, x, "B")
        entry.Exit()
        let arena = FixturePackage(pkg).GetBody(0).getOrThrow()
        arena.MoveExpr(b.id, entry.id, before: a.id)
        arena.Freeze(verify: true)
        let id = arena.ReadExpr(0).result
        @Assert(arena.ReadValue(id).userLen, 2u32)
        @Expect(arena.User(id, 0), a.id)
        @Expect(arena.User(id, 1), b.id)
        let debug = arena.GetDebugExpr(id)
        let source = UInt32(arena.WordAt(arena.Payload(debug), 0))
        @Expect(arena.Types().ReadString(source), "B")
    }

    @TestCase
    func InvokeReceiverKeepsTypeForExtendInterface(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.extend")
        let owner = builder.CreateClassDef(pkg.GetName(), "Receiver")
        let contract = builder.CreateClassDef(pkg.GetName(), "Contract", isClass: false)
        let ownerTy = ctx.GetClassTy(owner, ArrayList<Type>())
        let contractTy = ctx.GetClassTy(contract, ArrayList<Type>())
        owner.SetType(ownerTy)
        contract.SetType(contractTy)
        let implementation = builder.CreateExtendDef(pkg.GetName(), "ReceiverContract")
        implementation.SetExtendedType(ownerTy)
        implementation.AddImplementedInterfaceTy(contractTy)
        owner.AddExtend(implementation)

        let unit = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>([ownerTy, contractTy]), unit)
        let host = builder.CreateFunction(sig, "host", packageName: pkg.GetName())
        let method = builder.CreateFunction(sig, "method", packageName: pkg.GetName())
        let body = FixtureGroup(builder, host)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let original = builder.CreateParameter(ownerTy, INVALID_LOCATION, host)
        builder.CreateParameter(contractTy, INVALID_LOCATION, host)
        let call = FixtureDispatch(method, original, FixtureCall(thisType: ownerTy))
        entry.Invoke(unit, call)
        entry.Exit()

        let types = ChirTypeArena()
        let arena = FixtureFunctionBody(pkg, host, types)
        let root = arena.ReadGroup(arena.RootGroup())
        let replacementId = arena.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 1)
        arena.ReplaceOperand(0, 1, replacementId)
        @Expect(arena.Operand(0, 1), replacementId)
        @Expect(arena.WordAt(arena.Payload(0), 1), UInt64(types.ImportType(ownerTy)))
        arena.Freeze()
    }

    @TestCase
    func LocalLocationFollowsItsDefinition(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.local_location")
        let fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), "host", packageName: pkg.GetName())
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let constant = entry.Constant(ctx.GetInt64Ty(), IntLiteral(1))
        let loc = DebugLocation("local.cj", 10, Position(7, 2), Position(7, 8))
        constant.SetDebugLocation(loc)
        entry.Exit()
        let reader = FixturePackage(pkg).GetBody(0).getOrThrow().Freeze()
        let result = reader.ReadExpr(0).result
        @Expect(reader.ValueLocation(result), reader.ReadExpr(0).packedLoc)
        @Expect(reader.DecodeLocation(reader.ValueLocation(result)) == loc)
    }

    @TestCase
    func RemoveBlockDetachesWithoutRenumbering(): Unit {
        let f = ArenaFixture()
        let removed = f.arena.CreateBlock(f.group)
        let retained = f.arena.CreateBlock(f.group)
        let removedValue = f.arena.ReadBlock(removed).value
        let jump = f.arena.AppendExpr(f.entry, ExprKind.GOTO, [removedValue])
        let exit = f.arena.AppendExpr(removed, ExprKind.EXIT, [])
        f.arena.SetCatchTypes(removed, [])
        var rejected = false
        try { f.arena.RemoveBlock(removed) } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        f.arena.MoveExpr(exit, retained)
        f.arena.ReplaceSuccessor(jump, 0, retained)
        f.arena.RemoveBlock(removed)
        ChirArenaVerifier.Verify(f.arena)
        let reader = f.arena.Freeze()
        let group = reader.ReadGroup(f.group)
        @Expect(group.blockLen, 2u32)
        @Expect(reader.IdAt(ArenaSpan(start: group.blockStart, len: group.blockLen), 1), retained)
        @Expect(reader.ReadBlock(removed).group, ARENA_INVALID_ID)
        @Expect(reader.ReadValue(removedValue).userLen, 0u32)
        @Expect(reader.ReadBlock(retained).firstExpr, exit)
        @Expect(reader.Predecessor(retained, 0), f.entry)
    }

    @TestCase
    func RemoveUnreachableBlockWithLambdaBody(): Unit {
        let f = ArenaFixture()
        f.arena.AppendExpr(f.entry, ExprKind.EXIT, [])
        let dead = f.arena.CreateBlock(f.group)
        let child = f.arena.CreateGroup()
        let inner = f.arena.CreateBlock(child)
        f.arena.SetGroupEntry(child, inner)
        let innerExit = f.arena.AppendExpr(inner, ExprKind.EXIT, [])
        let lambda = f.arena.AppendExpr(dead, ExprKind.LAMBDA, [], result: f.NewValue(),
            payload: [UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID), 0u64,
                ArenaSpan().Pack(), UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        f.arena.SetOwnedGroups(lambda, [child])
        let deadExit = f.arena.AppendExpr(dead, ExprKind.EXIT, [])
        ChirArenaVerifier.Verify(f.arena)
        @Expect(f.arena.ReadBlock(dead).predLen, 0u32)
        var rejected = false
        try { f.arena.RemoveGroup(f.group) } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        f.arena.SetOwnedGroups(lambda, [])
        rejected = false
        try { f.arena.RemoveGroup(child) } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        f.arena.RemoveExpr(innerExit)
        f.arena.RemoveBlock(inner)
        f.arena.RemoveGroup(child)
        f.arena.RemoveExpr(lambda)
        f.arena.RemoveExpr(deadExit)
        f.arena.RemoveBlock(dead)
        ChirArenaVerifier.Verify(f.arena)
        let reader = f.arena.Freeze()
        @Expect(reader.GroupCount(), 2u32)
        @Expect(reader.ReadGroup(child).flags, ARENA_GROUP_FLAG_DELETED)
        @Expect(reader.ReadGroup(f.group).blockLen, 1u32)
        @Expect(reader.ReadBlock(dead).group, ARENA_INVALID_ID)
        @Expect(reader.IsDeleted(lambda))
    }

    @TestCase
    func ArenaSpanIndexAcceptsLastSlotWithoutOverflow(): Unit {
        @Expect(ArenaSpanIndex(0xFFFF_FFFEu32, 0u32), 0xFFFF_FFFEu32)
        @Expect(ArenaSpanIndex(ArenaSpan(start: 0xFFFF_FFFEu32, len: 1), 0, UInt32.Max), 0xFFFF_FFFEu32)
        let error = try { ArenaSpanIndex(0xFFFF_FFFEu32, 2); "" } catch (e: IllegalArgumentException) { e.message }
        @Expect(!error.isEmpty())
    }

    @TestCase
    func ConcurrentBodiesShareLocationStrings(): Unit {
        let types = ChirTypeArena()
        let shared = DebugLocation("shared.cj", 17, Position(1, 2), Position(1, 3))
        let ready = SyncCounter(8)
        let workers = Array<Future<StrId>>(8, { worker =>
            spawn {
                let body = ChirFuncArena(types)
                ready.dec()
                ready.waitUntilZero()
                for (i in 0..128) {
                    let location = DebugLocation("worker${worker}-${i}.cj", 18, Position(2, 1), Position(2, 4))
                    let packed = body.EncodeLocation(location)
                    ArenaRequire(body.DecodeLocation(packed) == location, "parallel arena location differs")
                    ArenaRequire(body.DecodeLocation(body.EncodeLocation(shared)) == shared, "shared arena location differs")
                }
                types.strings.Intern("shared.cj")
            }
        })
        let expected = workers[0].get()
        for (worker in workers) { @Expect(worker.get(), expected) }
    }

    @TestCase
    func RuntimeRowLayoutHasNoReferenceBits(): Unit {
        CheckLayout("TypeSlot", 40)
        CheckLayout("ExprSlot", 40)
        CheckLayout("ExprLink", 12)
        CheckLayout("BlockSlot", 40)
        CheckLayout("ValSlot", 32)
        CheckLayout("GroupSlot", 48)
        let control = Array<ArenaReferenceControl>(1, repeat: ArenaReferenceControl())
        @Expect(control[0].managed[0], 0u8)
        let metadata = ReadTypeInfo("cjcj/chir:ArenaReferenceControl")
        @Expect(metadata.bitmap != EmptyBitmap())
    }

    private func EmptyBitmap(): UIntNative { UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1) }

    private func ReadTypeInfo(name: String): ArenaTypeInfoPrefix {
        var result = ArenaTypeInfoPrefix()
        try (qualified = unsafe { LibC.mallocCString(name) }.asResource()) {
            let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(qualified.value) }
            if (ptr.isNull()) { throw IllegalStateException("missing runtime TypeInfo for " + name) }
            result = unsafe { CPointer<ArenaTypeInfoPrefix>(ptr).read() }
        }
        return result
    }

    private func CheckLayout(name: String, stride: UInt32): Unit {
        let metadata = ReadTypeInfo("cjcj/chir:" + name)
        @Expect(metadata.instanceSize, stride)
        @Expect(metadata.bitmap, EmptyBitmap())
    }
}
