package cjcj::chir

import std.collection.*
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

public struct ArenaReferenceControl {
    let expr: ExprSlot = ExprSlot()
    let managed: Array<UInt8> = [0u8]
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
        let expr = f.arena.AppendExpr(f.entry, ExprKind.NEG, [original])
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
        for (n in [65534i64, 65535i64, 65536i64]) {
            let expr = f.arena.AppendExpr(f.entry, ExprKind.TUPLE, Array<ValId>(n, repeat: operand),
                payload: [0xCAFEu64])
            @Expect(f.arena.OperandCount(expr), UInt32(n))
            @Expect(f.arena.FirstSuccessor(expr), UInt32(n))
            @Expect(f.arena.Operand(expr, UInt32(n - 1)), operand)
            @Expect(f.arena.ReadValue(operand).userLen, UInt32(n))
            @Expect(f.arena.WordAt(f.arena.Payload(expr), 0), 0xCAFEu64)
            @Expect((f.arena.ReadExpr(expr).flags & ARENA_WIDE) != 0, n >= 65535)
            ChirArenaVerifier.Verify(f.arena)
            f.arena.RemoveExpr(expr)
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
        let def = f.arena.AppendExpr(f.entry, ExprKind.NEG, [input], result: result)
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
        let expr = f.arena.AppendExpr(f.entry, ExprKind.NEG, [value])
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
    func ImportLegacyBodyWithCallsSwitchNestedCaptureAndCatch(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("arena.body")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>(), unit)
        let fn = builder.CreateFunction(sig, "main", packageName: pkg.GetName())
        let callee = builder.CreateFunction(sig, "callee", packageName: pkg.GetName())
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        let success = builder.CreateBlock(body)
        let error = builder.CreateBlock(body)
        let exit = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        error.SetExceptions(ArrayList<ClassType>())
        let con = builder.CreateConstant(intTy, IntLiteral(42), entry)
        let value = con.GetResult().getOrThrow()
        value.EnableAttr(Attribute.SYSTEM_STACK)
        let loc = DebugLocation("nested.cj", 9, Position(3, 4), Position(4, 5), scopeInfo: ArrayList<Int64>([2, -3]))
        con.SetDebugLocation(loc)
        con.SetNeedCheckArrayBound(false)
        let lambda = builder.CreateLambda(sig, sig, entry, identifier: "nested")
        let lambdaBody = builder.CreateBlockGroup(fn)
        lambda.InitBody(lambdaBody)
        let inner = builder.CreateBlock(lambdaBody)
        lambdaBody.SetEntryBlock(inner)
        let innerDebug = builder.CreateDebug(unit, value, "captured", inner)
        inner.AppendExpression(innerDebug)
        inner.AppendExpression(builder.CreateExit(None, inner))
        let call = builder.CreateApply(unit, callee, FuncCallContext(args: ArrayList<Value>()), entry)
        let arithmetic = builder.CreateTryBinaryExpression(intTy, ExprKind.ADD, value, value, success, error, entry)
        entry.AppendExpressions(ArrayList<Expression>([con, lambda, call, arithmetic]))
        let switchExpr = builder.CreateMultiBranch(value, exit, ArrayList<UInt64>([42, 43]),
            ArrayList<Block>([exit, exit]), success)
        success.AppendExpression(switchExpr)
        error.AppendExpression(builder.CreateGoTo(exit, error))
        exit.AppendExpression(builder.CreateExit(None, exit))

        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let first = ChirArenaImporter.ImportFunction(fn, types)
        let second = ChirArenaImporter.ImportFunction(fn, types)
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
        let captures = ArenaSpan.Unpack(first.WordAt(first.Payload(1), 5))
        @Expect(first.IdAt(captures, 0), imported)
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
        let body = builder.CreateBlockGroup(host)
        host.InitBody(body)
        let entry = builder.CreateBlock(body)
        let normal = builder.CreateBlock(body)
        let error = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let param = builder.CreateParameter(intTy, INVALID_LOCATION, host)
        let call = InvokeCallContext(method, param,
            FuncCallContext(instTypeArgs: ArrayList<Type>([intTy]), thisType: intTy),
            overflowStrategy: OverflowStrategy.WRAPPING)
        let invoke = builder.CreateInvoke(intTy, call, entry)
        invoke.SetVirtualMethodOffset(0)
        let tryInvoke = builder.CreateTryInvoke(intTy, call, normal, error, entry)
        tryInvoke.SetVirtualMethodOffset(7)
        entry.AppendExpressions(ArrayList<Expression>([invoke, tryInvoke]))
        normal.AppendExpression(builder.CreateExit(invoke.GetResult().getOrThrow(), normal))
        error.AppendExpression(builder.CreateExit(None, error))
        let types = ChirTypeArena()
        let arena = ChirArenaImporter.ImportFunction(host, types)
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
    func RuntimeRowLayoutHasNoReferenceBits(): Unit {
        CheckLayout("TypeSlot", 40)
        CheckLayout("ExprSlot", 40)
        CheckLayout("ExprLink", 12)
        CheckLayout("BlockSlot", 40)
        CheckLayout("ValSlot", 32)
        CheckLayout("GroupSlot", 48)
        let control = Array<ArenaReferenceControl>(1, repeat: ArenaReferenceControl())
        @Expect(control[0].managed[0], 0u8)
        let metadata = ReadTypeInfo("cjcj/chir$test:ArenaReferenceControl")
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
