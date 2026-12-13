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
        intType = types.GetInt64Ty()
    }

    func NewValue(): ValId { arena.CreateValue(ARENA_LOCAL, intType) }
}

private func TestArenaFunction(types: ChirTypeArena, name: String, sig: ChirTypeId,
    pkg!: String = "", owner!: DefId = ARENA_INVALID_ID): FuncId {
    var fn = FuncSlot()
    fn.name = types.InternString("@" + name)
    fn.sourceName = types.InternString(name)
    fn.linkageName = types.InternString("_" + name)
    fn.packageName = types.InternString(pkg)
    fn.signature = sig
    fn.owner = owner
    return types.AddFunction(fn)
}

private func TestArenaDef(types: ChirTypeArena, kind: CustomDefKind, name: String, pkg: String,
    isInterface!: Bool = false): DefId {
    var row = DefSlot()
    row.kind = UInt8(CustomDefKindIndex(kind))
    row.name = types.InternString("_" + name)
    row.sourceName = types.InternString(name)
    row.packageName = types.InternString(pkg)
    row.isInterface = isInterface
    let id = types.ReserveDefinition(row)
    row.typeId = match (kind) {
        case CustomDefKind.TYPE_CLASS => types.GetClassTy(id, [])
        case CustomDefKind.TYPE_STRUCT => types.GetStructTy(id, [])
        case CustomDefKind.TYPE_ENUM => types.GetEnumTy(id, [])
        case _ => throw IllegalArgumentException("expected nominal definition")
    }
    types.SetDefinition(id, row)
    return id
}

private func TestArenaCtor(types: ChirTypeArena, name: String, mangled!: String = "",
    signature!: ChirTypeId = ARENA_INVALID_ID, payload!: Array<ChirTypeId> = [], info!: AnnoInfo = AnnoInfo()): UInt32 {
    var row = ArenaEnumConstructorSlot()
    row.name = types.InternString(name)
    row.mangledName = types.InternString(mangled)
    row.signature = signature
    row.payloadTypes = types.StoreDeclarationIds(payload)
    return types.AddEnumConstructor(row, info)
}

private class RootTestBody {
    let b: ArenaBodyBuilder
    let group: GroupId
    let entry: BlockId

    init(types: ChirTypeArena, fn: FuncId) {
        let body = ChirFuncArena(types, functionId: fn)
        b = ArenaBodyBuilder(body, types, ArenaLocalInternPool(types))
        group = b.CreateBlockGroup()
        body.SetRootGroup(group)
        entry = b.CreateBlock(group)
        body.SetGroupEntry(group, entry)
    }

    func ChildEntry(owner: GroupId): BlockId {
        let block = b.CreateBlock(owner)
        b.body.SetGroupEntry(owner, block)
        return block
    }

    func Callee(fn: FuncId): IrVal {
        let row = b.types.ReadFunction(fn)
        let value = b.body.CreateValue(ARENA_FUNCTION, row.signature, meta: fn)
        b.body.SetValueMetadata(value, row.signature, 0, 0, name: row.name, sourceName: row.sourceName)
        return IrVal(value, row.signature)
    }

    func Finish(): ChirFuncArena {
        b.body.PatchProvisionalIds(b.pool.CommitTo(b.types))
        return b.body
    }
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
        let arena = ChirTypeArena()
        let intTy = arena.GetInt64Ty()
        let unit = arena.GetUnitTy()
        let args = [intTy, unit]
        let canonical = arena.GetTupleTy(args)
        @Expect(arena.GetTupleTy([intTy, unit]), canonical)
        @Expect(arena.TypeArgument(canonical, 0), intTy)
        @Expect(arena.TypeArgument(canonical, 1), unit)
        @Expect(arena.invalidType, 0u32)
        @Expect(arena.ReadType(0).kind, UInt8(TypeKindIndex(TypeKind.TYPE_INVALID)))
        let cj = arena.GetFuncTy(args, intTy)
        let c = arena.GetFuncTy(args, intTy, isCFunc: true, hasVarArg: true)
        @Expect(cj != c)
        @Expect(arena.ReadType(cj).flags, 0u16)
        @Expect(arena.ReadType(c).flags, 3u16)
        @Expect(arena.TypeArgument(c, 2), intTy)
        @Expect(arena.ReadType(arena.GetRawArrayTy(intTy, 3)).auxBits, 3u64)
        @Expect(arena.ReadType(arena.GetVArrayTy(intTy, 100)).auxBits, 100u64)
    }

    @TestCase
    func ModalTypeKeysStayDistinct(): Unit {
        let arena = ChirTypeArena()
        let args = [arena.GetInt64Ty()]
        let a = arena.GetTupleTy(args)
        let b = arena.WithModal(a, 1)
        let c = arena.WithModal(a, 2)
        @Assert(a != b && b != c && a != c)
        @Expect(arena.ReadType(b).modal, 1u8)
        @Expect(arena.ReadType(c).modal, 2u8)
        @Expect(arena.WithModal(arena.GetTupleTy(args), 1), b)
        @Expect(ArenaMangleType(arena, a) != ArenaMangleType(arena, c))
    }

    @TestCase
    func DistinctGenericBindersAndRecursiveNominals(): Unit {
        let arena = ChirTypeArena()
        let node = TestArenaDef(arena, CustomDefKind.TYPE_CLASS, "Node", "arena.types")
        var row = arena.ReadDefinition(node)
        row.name = arena.InternString("_CN4NodeE")
        var next = ArenaMemberSlot()
        next.name = arena.InternString("next")
        next.linkageName = arena.InternString("_next")
        next.typeId = arena.GetRefTy(row.typeId)
        next.owner = node
        row.members = arena.StoreDeclarationIds([arena.AddMember(next)])
        arena.SetDefinition(node, row)
        let a = arena.InternGenericType("arena.first.T", "T")
        let b = arena.InternGenericType("arena.second.T", "T")
        arena.SetGenericBounds(a, [row.typeId])
        @Expect(a != b)
        @Expect(arena.ReadType(a).binderId != arena.ReadType(b).binderId)
        @Expect(arena.ReadType(a).auxBits, arena.ReadType(b).auxBits)
        @Expect(arena.InternGenericType("arena.first.T", "T"), a)
        let nominal = arena.GetClassTy(node, [])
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
        let nan = arena.InternFloatConstant(arena.GetFloat64Ty(), Float64.fromBits(bits))
        @Expect(arena.ReadConstant(nan).bits, bits)
        @Expect(arena.InternFloatConstant(arena.GetFloat64Ty(), Float64.fromBits(bits)), nan)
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
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)
        let fn = TestArenaFunction(types, "main", sig, pkg: "arena.body")
        let callee = TestArenaFunction(types, "callee", sig, pkg: "arena.body")
        let loc = DebugLocation("nested.cj", 9, Position(3, 4), Position(4, 5), scopeInfo: ArrayList<Int64>([2, -3]))
        let build = { =>
            let f = RootTestBody(types, fn)
            let b = f.b
            let success = b.CreateBlock(f.group)
            let error = b.CreateBlock(f.group)
            let exit = b.CreateBlock(f.group)
            b.body.SetCatchTypes(error, [])
            let value = b.CreateIntConstant(intTy, 42, f.entry)
            let (name, _) = b.body.ValueNames(value.id)
            b.body.SetValueMetadata(value.id, intTy, 0, ArenaAttr(Attribute.SYSTEM_STACK), name: name)
            b.body.SetExprLocation(b.DefExpr(value), b.Encode(loc))
            b.body.SetExprAnnotations(b.DefExpr(value), [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 0)])
            let child = b.CreateBlockGroup()
            b.CreateLambda(sig, sig, child, f.entry, identifier: "nested")
            let inner = f.ChildEntry(child)
            b.CreateDebug(unit, value, "captured", inner)
            b.CreateExit(None, inner)
            b.CreateApply(unit, f.Callee(callee), ArenaCallContext(), f.entry)
            b.CreateTryBinaryExpression(intTy, ExprKind.ADD, value, value, success, error, f.entry)
            b.CreateMultiBranch(value, exit, [42, 43], [exit, exit], success)
            b.CreateGoTo(exit, error)
            b.CreateExit(None, exit)
            f.Finish()
        }
        let first = build()
        let second = build()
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
            let ty = types.GetInt64Ty()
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
            data.originalSig = types.GetFuncTy([ty], types.GetUnitTy())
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
        let ty = types.GetInt64Ty()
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
        parameters[id] = [ArenaParameterMetadata("declared", types.GetInt64Ty(),
            ARENA_INVALID_ID)]
        pkg.BindReflectionParameters(parameters)
        pkg.ReleaseWireMetadataForCodeGen(keepReflection: true)
        @Expect(pkg.FunctionParameters(id)[0].sourceName, "declared")
        pkg.ReleaseWireMetadataForCodeGen()
        @Expect(pkg.FunctionParameters(id).isEmpty())
    }

    @TestCase
    func RecapturingClearedParameterAnnotationsRemovesEmptyMetadata(): Unit {
        let types = ChirTypeArena()
        let arena = ChirArenaPackage(types, name: "recapture")
        let signature = types.GetFuncTy([types.GetInt64Ty()], types.GetUnitTy())
        let fn = TestArenaFunction(types, "declared", signature, pkg: arena.name)
        var row = types.ReadFunction(fn)
        row.attrBits = ArenaAttr(Attribute.IMPORTED)
        types.SetFunction(fn, row)
        ArenaPublishDeclaration(arena, fn)
        let param = arena.GetBody(fn).getOrThrow().ValueIdAt(0)
        let key = (UInt64(fn) << 32) | UInt64(param)
        var marker = WireAnnoInstance()
        marker.name = types.InternString("ParameterAnnotation")
        var extra = WireDeclExtra()
        extra.factory = types.InternString("_makeParameterAnnotation")
        extra.instances = arena.wireMetadata.instances.Append([marker])
        arena.wireMetadata.params[key] = extra
        @Assert(arena.wireMetadata.params.size, 1)
        @Expect(arena.FunctionParameters(fn)[0].factory, extra.factory)
        let info = arena.wireMetadata.Anno(types, arena.wireMetadata.params[key])
        @Expect(info.GetCustomAnnoInstances()[0].GetAnnoClassName(), "ParameterAnnotation")

        extra.factory = ARENA_INVALID_ID
        extra.instances = ArenaSpan()
        arena.wireMetadata.params[key] = extra
        @Expect(extra.IsEmpty())
        @Expect(!arena.wireMetadata.Anno(types, arena.wireMetadata.params[key]).IsAvailable())
        @Expect(arena.FunctionParameters(fn)[0].factory, ARENA_INVALID_ID)
        arena.wireMetadata.captureWire = false
        arena.ReleaseWireMetadataForCodeGen(keepReflection: true)
        @Expect(arena.FunctionParameters(fn)[0].factory, ARENA_INVALID_ID)
        @Expect(arena.wireMetadata.params.isEmpty())
    }

    @TestCase
    func DeclarationRowsPreserveAbiAndVTableOrder(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "arena.symbols")
        let ownerId = TestArenaDef(types, CustomDefKind.TYPE_CLASS, "Owner", pkg.name)
        let ownerTy = types.ReadDefinition(ownerId).typeId
        let result = types.GetUnitTy()
        let sig = types.GetFuncTy([types.GetRefTy(ownerTy)], result, isCFunc: true)
        let first = TestArenaFunction(types, "first", sig, pkg: pkg.name, owner: ownerId)
        let second = TestArenaFunction(types, "second", sig, pkg: pkg.name, owner: ownerId)
        types.AddDefMethod(ownerId, first)
        types.AddDefMethod(ownerId, second)
        var dispatch = ArenaVTableSlot()
        dispatch.parent = ownerTy
        dispatch.methods = types.StoreDeclarationIds([second, first].map({ fn =>
            var method = ArenaVirtualMethodSlot()
            method.name = types.ReadFunction(fn).sourceName
            method.implementation = fn
            method.signature = sig
            method.originalType = sig
            method.parent = ownerTy
            method.returnType = result
            types.AddVirtualMethod(method)
        }))
        types.UpdateDefVTable(ownerId, [types.AddVTable(dispatch)])
        let slot = types.ReadDefinition(ownerId)
        let table = types.ReadVTable(types.DeclarationIdAt(slot.vtables, 0))
        @Expect(table.parent, ownerTy)
        @Expect(table.methods.len, 2u32)
        let virtual0 = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 0))
        let virtual1 = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, 1))
        @Expect(virtual0.implementation, second)
        @Expect(virtual1.implementation, first)
        let symbol = types.ReadFunction(virtual1.implementation)
        @Expect(symbol.signature, virtual1.signature)
        @Expect(types.ReadType(symbol.signature).flags, 2u16)
        @Expect(types.ReadString(symbol.linkageName), "_first")
        @Expect(types.ReadString(symbol.packageName), pkg.name)
    }

    @TestCase
    func InvokeVirtualOffsetAndExceptionalEdges(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let sig = types.GetFuncTy([intTy], intTy)
        let host = TestArenaFunction(types, "host", sig, pkg: "arena.dispatch")
        let method = TestArenaFunction(types, "method", sig, pkg: "arena.dispatch")
        let f = RootTestBody(types, host)
        let normal = f.b.CreateBlock(f.group)
        let error = f.b.CreateBlock(f.group)
        let param = f.b.CreateParameter(intTy, INVALID_LOCATION, f.group)
        let callee = f.Callee(method)
        let call = ArenaCallContext(instTypeArgs: [intTy], thisType: intTy)
        let dispatch = { offset: UInt64 =>
            ArenaInvokeContext(callee, param, call, overflow: OverflowStrategy.WRAPPING, offset: offset)
        }
        let invoke = f.b.CreateInvoke(intTy, dispatch(0), f.entry)
        f.b.CreateTryInvoke(intTy, dispatch(7), normal, error, f.entry)
        f.b.CreateExit(invoke, normal)
        f.b.CreateExit(None, error)
        let arena = f.Finish()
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
        @Expect(arena.IdAt(typeArgs, 0), intTy)
        @Expect(arena.WordAt(payload, 1), UInt64(intTy))
    }

    @TestCase
    func ArenaPreservesStructEnumAndFunctionMetadata(): Unit {
        let types = ChirTypeArena()
        let name = "arena.wire"
        let packed = TestArenaDef(types, CustomDefKind.TYPE_STRUCT, "Packed", name)
        var record = types.ReadDefinition(packed)
        record.isCStruct = true
        record.isPacked = true
        record.hasAlignment = true
        record.alignment = 32
        types.SetDefinition(packed, record)
        let unspecified = TestArenaDef(types, CustomDefKind.TYPE_STRUCT, "Plain", name)
        let variants = TestArenaDef(types, CustomDefKind.TYPE_ENUM, "Variants", name)
        let intTy = types.GetInt64Ty()
        let signature = types.GetFuncTy([intTy], types.GetUnitTy())
        var openEnum = types.ReadDefinition(variants)
        openEnum.constructors = types.StoreDeclarationIds([
            TestArenaCtor(types, "One", mangled: "_one", signature: signature, payload: [intTy]),
            TestArenaCtor(types, "Empty", mangled: "_empty")
        ])
        types.SetDefinition(variants, openEnum)
        let exhaustive = TestArenaDef(types, CustomDefKind.TYPE_ENUM, "Closed", name)
        var closed = types.ReadDefinition(exhaustive)
        closed.isExhaustive = true
        types.SetDefinition(exhaustive, closed)
        let wrapper = TestArenaFunction(types, "wrapper", signature, pkg: name)
        let wrapperLoc = DebugLocation("props.cj", UInt32.Max, Position(8, 3), Position(9, 6),
            scopeInfo: ArrayList<Int64>([-7, 6000]))
        var wrapperRow = types.ReadFunction(wrapper)
        wrapperRow.isCFFIWrapper = true
        wrapperRow.propLoc = types.EncodeFunctionLocation(wrapperLoc)
        types.SetFunction(wrapper, wrapperRow)
        let regular = TestArenaFunction(types, "regular", signature, pkg: name)
        let regularLoc = DebugLocation("props.cj", 11, Position(12, 9), Position(12, 14))
        var regularRow = types.ReadFunction(regular)
        regularRow.propLoc = types.EncodeFunctionLocation(regularLoc)
        types.SetFunction(regular, regularRow)

        let reader: ChirTypeReader = types
        let layout = reader.ReadDefinition(packed)
        @Expect(layout.isCStruct)
        @Expect(layout.isPacked)
        @Expect(layout.hasAlignment)
        @Expect(layout.alignment, 32i64)
        let ordinary = reader.ReadDefinition(unspecified)
        @Expect(!ordinary.hasAlignment && !ordinary.isPacked && !ordinary.isCStruct)
        let variant = reader.ReadDefinition(variants)
        @Expect(!variant.isExhaustive)
        @Expect(reader.ReadDefinition(exhaustive).isExhaustive)
        @Assert(variant.constructors.len, 2u32)
        let one = reader.ReadEnumConstructor(reader.DeclarationIdAt(variant.constructors, 0))
        @Expect(reader.ReadString(one.name), "One")
        @Expect(reader.ReadString(one.mangledName), "_one")
        @Expect(one.signature, signature)
        @Assert(one.payloadTypes.len, 1u32)
        @Expect(reader.DeclarationIdAt(one.payloadTypes, 0), intTy)
        let empty = reader.ReadEnumConstructor(reader.DeclarationIdAt(variant.constructors, 1))
        @Expect(reader.ReadString(empty.name), "Empty")
        @Expect(reader.ReadString(empty.mangledName), "_empty")
        @Expect(empty.signature, ARENA_INVALID_ID)
        @Expect(empty.payloadTypes.len, 0u32)
        let wrapSlot = reader.ReadFunction(wrapper)
        let regularSlot = reader.ReadFunction(regular)
        @Expect(wrapSlot.isCFFIWrapper)
        @Expect(!regularSlot.isCFFIWrapper)
        @Expect(wrapSlot.propLoc >> 62, 2u64)
        @Expect(regularSlot.propLoc >> 62, 1u64)
        @Expect(reader.DecodeFunctionLocation(wrapSlot.propLoc) == wrapperLoc)
        @Expect(reader.DecodeFunctionLocation(regularSlot.propLoc) == regularLoc)
    }

    @TestCase
    func ArenaPackageRecordsBothInitRoots(): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "arena.roots")
        let sig = types.GetFuncTy([], types.GetUnitTy())
        let packageInit = TestArenaFunction(types, "init", sig, pkg: pkg.name)
        let literalInit = TestArenaFunction(types, "literal", sig, pkg: pkg.name)
        let reader: ChirTypeReader = types
        @Expect(reader.PackageInitFuncId(), ARENA_INVALID_ID)
        @Expect(reader.PackageLiteralInitFuncId(), ARENA_INVALID_ID)
        types.SetPackageInitFuncIds(packageInit, literalInit)
        @Expect(pkg.initFunc, packageInit)
        @Expect(pkg.literalInit, literalInit)
        let initRoot = reader.PackageInitFuncId()
        let literalRoot = reader.PackageLiteralInitFuncId()
        @Assert(initRoot != literalRoot && initRoot != ARENA_INVALID_ID && literalRoot != ARENA_INVALID_ID)
        @Expect(reader.ReadString(reader.ReadFunction(initRoot).linkageName), "_init")
        @Expect(reader.ReadString(reader.ReadFunction(literalRoot).linkageName), "_literal")
    }

    @TestCase
    func EnumConstructorRoundTripsNamedAnnotationFactory(): Unit {
        let types = ChirTypeArena()
        let variants = TestArenaDef(types, CustomDefKind.TYPE_ENUM, "Variants", "arena.enum_annotations")
        let location = DebugLocation("annotation.cj", 5, Position(3, 4), Position(4, 9))
        let args = ArrayList<String>(["first", "second"])
        let annotations = ArrayList<CustomAnnoInstance>([
            CustomAnnoInstance("First", args, location),
            CustomAnnoInstance("Second", ArrayList<String>(), INVALID_LOCATION)
        ])
        let info = AnnoInfo("_makeCtorAnnotations", annotations)
        var row = types.ReadDefinition(variants)
        row.isExhaustive = true
        row.constructors = types.StoreDeclarationIds([
            TestArenaCtor(types, "Named", info: info), TestArenaCtor(types, "Default")
        ])
        types.SetDefinition(variants, row)
        let reader: ChirTypeReader = types
        let constructors = reader.ReadDefinition(variants).constructors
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
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let hostSig = types.GetFuncTy([], unit)
        let f = RootTestBody(types, TestArenaFunction(types, "host", hostSig))
        let sig = types.GetFuncTy([intTy], intTy)
        let nested = f.b.CreateBlockGroup()
        f.b.CreateLambda(sig, sig, nested, f.entry, identifier: "nested")
        let oldParam = f.b.CreateParameter(intTy, INVALID_LOCATION, nested)
        let inner = f.ChildEntry(nested)
        f.b.CreateDebug(unit, oldParam, "parameter", inner)
        let slot = f.b.CreateAllocate(types.GetRefTy(intTy), intTy, inner)
        f.b.body.SetGroupParameters(nested, [oldParam.id], returnValue: slot.id)
        f.b.CreateExit(None, inner)
        f.b.CreateExit(None, f.entry)
        let arena = f.Finish()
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
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)
        let f = RootTestBody(types, TestArenaFunction(types, "host", sig))
        let x = f.b.CreateIntConstant(intTy, 1, f.entry)
        f.b.CreateIntConstant(intTy, 2, f.entry)
        let nested = f.b.CreateBlockGroup()
        let lambdaId = f.b.DefExpr(f.b.CreateLambda(sig, sig, nested, f.entry))
        let inner = f.ChildEntry(nested)
        let debugId = f.b.DefExpr(f.b.CreateDebug(unit, x, "captured", inner))
        f.b.CreateExit(None, inner)
        f.b.CreateExit(None, f.entry)
        let arena = f.Finish()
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
        let variants = TestArenaDef(f.types, CustomDefKind.TYPE_ENUM, "Variants", "arena.empty_tuple")
        var row = f.types.ReadDefinition(variants)
        row.isExhaustive = true
        row.constructors = f.types.StoreDeclarationIds([TestArenaCtor(f.types, "Only")])
        f.types.SetDefinition(variants, row)
        let enumType = row.typeId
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
    func ArenaPreservesLiveLambdaParameterDefault(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let fn = TestArenaFunction(types, "host", types.GetFuncTy([], unit))
        let localSig = types.GetFuncTy([intTy], unit)
        let helperSig = types.GetFuncTy([], intTy)
        let build = { =>
            let f = RootTestBody(types, fn)
            let localGroup = f.b.CreateBlockGroup()
            let child = f.b.CreateBlockGroup()
            f.b.CreateLambda(localSig, localSig, localGroup, f.entry, isLocalFunc: true, identifier: "local")
            let param = f.b.CreateParameter(intTy, INVALID_LOCATION, localGroup)
            let helper = f.b.CreateLambda(helperSig, helperSig, child, f.entry,
                isLocalFunc: true, identifier: "defaultHelper", hostParameter: param.id)
            f.b.body.SetParameterDefaultValue(param.id, helper.id)
            f.b.CreateExit(None, f.ChildEntry(localGroup))
            f.b.CreateExit(None, f.ChildEntry(child))
            f.b.CreateExit(None, f.entry)
            f.Finish()
        }
        let reader = build().Freeze()
        let rootEntry = reader.ReadGroup(reader.RootGroup()).entry
        let localId = reader.ReadBlock(rootEntry).firstExpr
        let helperId = reader.ReadLink(localId).next
        let paramId = reader.IdAt(reader.LambdaParameters(localId), 0)
        let helperValue = reader.ParameterDefaultValue(paramId)
        @Expect(helperValue, reader.ReadExpr(helperId).result)
        @Expect(ArenaValueTag(helperValue), ARENA_LOCAL)
        @Expect(reader.ReadValue(helperValue).defExpr, helperId)

        let edited = build()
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
    func ArenaPreservesMovedDebugUserOrder(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)
        let f = RootTestBody(types, TestArenaFunction(types, "host", sig))
        let x = f.b.CreateIntConstant(intTy, 1, f.entry)
        let a = f.b.DefExpr(f.b.CreateDebug(unit, x, "A", f.entry))
        let b = f.b.DefExpr(f.b.CreateDebug(unit, x, "B", f.entry))
        f.b.CreateExit(None, f.entry)
        let arena = f.Finish()
        arena.MoveExpr(b, f.entry, before: a)
        arena.Freeze(verify: true)
        let id = arena.ReadExpr(0).result
        @Assert(arena.ReadValue(id).userLen, 2u32)
        @Expect(arena.User(id, 0), a)
        @Expect(arena.User(id, 1), b)
        let debug = arena.GetDebugExpr(id)
        let source = UInt32(arena.WordAt(arena.Payload(debug), 0))
        @Expect(arena.Types().ReadString(source), "B")
    }

    @TestCase
    func InvokeReceiverKeepsTypeForExtendInterface(): Unit {
        let types = ChirTypeArena()
        let name = "arena.extend"
        let owner = TestArenaDef(types, CustomDefKind.TYPE_CLASS, "Receiver", name)
        let contract = TestArenaDef(types, CustomDefKind.TYPE_CLASS, "Contract", name, isInterface: true)
        var receiver = types.ReadDefinition(owner)
        let ownerTy = receiver.typeId
        let contractTy = types.ReadDefinition(contract).typeId
        var implementation = DefSlot()
        implementation.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))
        implementation.name = types.InternString("_ReceiverContract")
        implementation.packageName = types.InternString(name)
        implementation.typeId = ownerTy
        implementation.extendedType = ownerTy
        implementation.parents = types.StoreDeclarationIds([contractTy])
        types.ReserveDefinition(implementation)
        receiver.extendInterfaces = implementation.parents
        types.SetDefinition(owner, receiver)

        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([ownerTy, contractTy], unit)
        let host = TestArenaFunction(types, "host", sig, pkg: name)
        let method = TestArenaFunction(types, "method", sig, pkg: name)
        let f = RootTestBody(types, host)
        let original = f.b.CreateParameter(ownerTy, INVALID_LOCATION, f.group)
        f.b.CreateParameter(contractTy, INVALID_LOCATION, f.group)
        let call = ArenaInvokeContext(f.Callee(method), original, ArenaCallContext(thisType: ownerTy))
        f.b.CreateInvoke(unit, call, f.entry)
        f.b.CreateExit(None, f.entry)
        let arena = f.Finish()
        let root = arena.ReadGroup(arena.RootGroup())
        let replacementId = arena.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 1)
        arena.ReplaceOperand(0, 1, replacementId)
        @Expect(arena.Operand(0, 1), replacementId)
        @Expect(arena.WordAt(arena.Payload(0), 1), UInt64(ownerTy))
        arena.Freeze()
    }

    @TestCase
    func LocalLocationFollowsItsDefinition(): Unit {
        let types = ChirTypeArena()
        let intTy = types.GetInt64Ty()
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([], unit)
        let f = RootTestBody(types, TestArenaFunction(types, "host", sig))
        let constant = f.b.CreateIntConstant(intTy, 1, f.entry)
        let loc = DebugLocation("local.cj", 10, Position(7, 2), Position(7, 8))
        f.b.body.SetExprLocation(f.b.DefExpr(constant), f.b.Encode(loc))
        f.b.CreateExit(None, f.entry)
        let reader = f.Finish().Freeze()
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
