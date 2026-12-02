package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

private let ccAbsent = UInt64(ARENA_INVALID_ID)
private let ccCall = [0u64, ccAbsent, 0u64]

private class ArenaCCFixture {
    let types = ChirTypeArena()
    let pkg: ChirArenaPackage
    let intType: ChirTypeId
    let unit: ChirTypeId
    let name: StrId

    init() {
        pkg = ChirArenaPackage(types, name: "test.cc")
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_INT64))
        intType = types.InternType(row, [])
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
        unit = types.InternType(row, [])
        name = types.strings.Intern(pkg.name)
    }

    func Type(kind: TypeKind, args: Array<ChirTypeId>, flags!: UInt16 = 0): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        row.flags = flags
        return types.InternType(row, args)
    }

    func Signature(params: Array<ChirTypeId>, ret: ChirTypeId): ChirTypeId {
        Type(TypeKind.TYPE_FUNC, Array<ChirTypeId>(params.size + 1, { i => if (i == params.size) { ret } else { params[i] } }))
    }

    func Ref(ty: ChirTypeId): ChirTypeId { Type(TypeKind.TYPE_REFTYPE, [ty]) }

    func Function(name: String, signature: ChirTypeId, generics!: Array<ChirTypeId> = []): (ChirFuncArena, BlockId, Array<ValId>) {
        var row = FuncSlot()
        row.name = types.strings.Intern("@" + name)
        row.linkageName = types.strings.Intern(name)
        row.sourceName = row.linkageName
        row.packageName = this.name
        row.signature = signature
        row.defined = true
        row.genericParams = types.StoreDeclarationIds(generics)
        let id = types.AddFunction(row)
        let body = ChirFuncArena(types, functionId: id)
        let (root, entry) = Group(body)
        body.SetRootGroup(root)
        let params = Array<ValId>(Int64(types.ReadType(signature).argLen - 1), { i =>
            body.CreateValue(ARENA_PARAMETER, types.TypeArgument(signature, UInt32(i)), meta: UInt32(i))
        })
        body.SetGroupParameters(root, params)
        pkg.AddFunctionBody(id, body)
        return (body, entry, params)
    }

    func Group(body: ChirFuncArena): (GroupId, BlockId) {
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        return (group, entry)
    }

    func Lambda(body: ChirFuncArena, block: BlockId, name: String, sig: ChirTypeId,
        generics!: Array<ChirTypeId> = []): (ValId, GroupId, BlockId, Array<ValId>) {
        let (child, entry) = Group(body)
        let value = body.CreateValue(ARENA_LOCAL, sig)
        let id = types.strings.Intern(name)
        let lambda = body.AppendExpr(block, ExprKind.LAMBDA, [], result: value,
            payload: [UInt64(sig), UInt64(id), UInt64(id), 0u64, body.StoreIds(generics).Pack(), ccAbsent, ccAbsent])
        body.SetOwnedGroups(lambda, [child])
        let params = Array<ValId>(Int64(types.ReadType(sig).argLen - 1), { i =>
            body.CreateValue(ARENA_PARAMETER, types.TypeArgument(sig, UInt32(i)), meta: UInt32(i))
        })
        body.SetGroupParameters(child, params)
        return (value, child, entry, params)
    }

    func Result(body: ChirFuncArena, block: BlockId, kind: ExprKind, operands: Array<ValId>, ty: ChirTypeId,
        payload!: Array<UInt64> = []): ValId {
        let result = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(block, kind, operands, result: result, payload: payload)
        return result
    }

    func Allocate(body: ChirFuncArena, block: BlockId, ty: ChirTypeId): ValId {
        Result(body, block, ExprKind.ALLOCATE, [], Ref(ty), payload: [UInt64(ty)])
    }

    func Return(body: ChirFuncArena, group: GroupId, block: BlockId, value: ValId): Unit {
        let row = body.ReadGroup(group)
        let params = Array<ValId>(Int64(row.paramLen), { i =>
            body.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), UInt32(i))
        })
        let slot = Allocate(body, block, body.ReadValue(value).typeId)
        body.SetGroupParameters(group, params, returnValue: slot)
        body.AppendExpr(block, ExprKind.STORE, [value, slot])
        body.AppendExpr(block, ExprKind.EXIT, [])
    }

    func Reference(body: ChirFuncArena, fn: FuncId): ValId {
        body.CreateValue(ARENA_FUNCTION, types.ReadFunction(fn).signature, meta: fn)
    }

    func Global(body: ChirFuncArena, name: String, ty: ChirTypeId): ValId {
        var row = GlobalSlot()
        row.name = types.strings.Intern("@" + name)
        row.packageName = this.name
        row.typeId = Ref(ty)
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        return body.CreateValue(ARENA_GLOBAL, row.typeId, meta: id)
    }

    func Int(body: ChirFuncArena, block: BlockId, bits: UInt64): ValId {
        var row = ConstSlot()
        row.kind = 2
        row.typeId = intType
        row.bits = bits
        let value = body.CreateValue(ARENA_LITERAL, intType, meta: types.InternConstant(row))
        return Result(body, block, ExprKind.CONSTANT, [value], intType)
    }

    func FindFunction(name: String): FuncId {
        for (id in 0..types.FunctionCount()) {
            if (types.ReadString(types.ReadFunction(id).name) == "@" + name) { return id }
        }
        throw IllegalArgumentException("missing function " + name)
    }

    func FindDefinition(name: String): DefId {
        for (id in pkg.definitions) {
            if (types.ReadString(types.ReadDefinition(id).name) == name) { return id }
        }
        throw IllegalArgumentException("missing definition " + name)
    }

    func Instructions(body: ChirBodyReader, kind: ExprKind): Array<ExprId> {
        let found = ArrayList<ExprId>()
        for (i in 0..body.ExprCount()) {
            if (!body.IsDeleted(i) && ArenaExprKind(body.ReadExpr(i).kind) == kind) { found.add(i) }
        }
        return found.toArray()
    }

    func Run(): Unit {
        for (id in 0..types.FunctionCount()) { pkg.GetBody(id).getOrThrow().Freeze(verify: true) }
        ArenaClosureConversion.RunOnPackage(pkg)
        for (id in 0..types.FunctionCount()) {
            let body = pkg.GetBody(id).getOrThrow()
            body.Freeze(verify: true)
            @Assert(Instructions(body, ExprKind.LAMBDA).size, 0)
        }
    }
}

@Test
class ArenaClosureConversionTest {
    @TestCase
    func nonCapturingLambdaDirectCallAndEscape(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, params) = f.Function("_C4host", sig)
        let (lambda, group, child, args) = f.Lambda(body, entry, "_CLdirect", sig)
        f.Return(body, group, child, args[0])
        let call = f.Result(body, entry, ExprKind.APPLY, [lambda, params[0]], f.intType, payload: ccCall)
        let sink = f.Global(body, "stored", sig)
        body.AppendExpr(entry, ExprKind.STORE, [lambda, sink])
        f.Return(body, body.RootGroup(), entry, call)
        f.Run()
        let lifted = f.FindFunction("_CLdirect")
        let apply = f.Instructions(body, ExprKind.APPLY)[0]
        @Assert(body.ReadValue(body.Operand(apply, 0)).meta, lifted)
        @Assert(body.OperandCount(apply), 2u32)
        @Assert(f.Instructions(body, ExprKind.INVOKE).size, 0)
        let def = f.types.ReadDefinition(f.FindDefinition("$ClLdirect$0"))
        @Assert(def.members.len, 0u32)
        @Assert(def.methods.len, 2u32)
        let store = f.Instructions(body, ExprKind.STORE)[0]
        let escaped = body.Operand(store, 0)
        @Assert(ArenaValueTag(escaped), ARENA_LOCAL)
        @Assert(f.Instructions(body, ExprKind.CLASS_STATIC_CAST).contains(body.ReadValue(escaped).defExpr))
    }

    @TestCase
    func directOnlyLambdaNeedsNoClosureDeclarations(): Unit {
        let f = ArenaCCFixture()
        let callback = f.Signature([], f.intType)
        let (body, entry, _) = f.Function("_C4host", callback)
        let (lambda, childGroup, child, _) = f.Lambda(body, entry, "_CLdirectOnly", callback)
        f.Return(body, childGroup, child, f.Int(body, child, 3))
        let root = body.RootGroup()
        let success = body.CreateBlock(root)
        let failure = body.CreateBlock(root)
        let returned = f.Result(body, entry, ExprKind.TRY_APPLY,
            [lambda, body.ReadBlock(success).value, body.ReadBlock(failure).value], f.intType, payload: ccCall)
        f.Return(body, root, success, returned)
        body.AppendExpr(failure, ExprKind.EXIT, [])
        f.Run()
        @Assert(f.pkg.definitions.size, 0)
        let call = f.Instructions(body, ExprKind.TRY_APPLY)[0]
        @Assert(body.ReadValue(body.Operand(call, 0)).meta, f.FindFunction("_CLdirectOnly"))
        @Assert(body.FirstSuccessor(call), 1u32)
        @Assert(body.Predecessor(success, 0), entry)
        @Assert(body.Predecessor(failure, 0), entry)
    }

    @TestCase
    func capturingLambdaSharesMutableCellAndLoadsBothFields(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (body, entry, params) = f.Function("_C4host", f.Signature([f.intType], f.intType))
        let cell = f.Allocate(body, entry, f.intType)
        body.AppendExpr(entry, ExprKind.STORE, [params[0], cell])
        let (lambda, group, child, _) = f.Lambda(body, entry, "_CLcapture", sig)
        let read = f.Result(body, child, ExprKind.LOAD, [cell], f.intType)
        let sum = f.Result(body, child, ExprKind.ADD, [params[0], read], f.intType,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        f.Return(body, group, child, sum)
        let sink = f.Global(body, "closure", sig)
        body.AppendExpr(entry, ExprKind.STORE, [lambda, sink])
        body.AppendExpr(entry, ExprKind.STORE, [f.Int(body, entry, 7), cell])
        let called = f.Result(body, entry, ExprKind.APPLY, [lambda], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, called)
        f.Run()
        let lifted = f.pkg.GetBody(f.FindFunction("_CLcapture")).getOrThrow()
        let def = f.types.ReadDefinition(f.FindDefinition("$ClLcapture$0"))
        @Assert(def.members.len, 2u32)
        @Assert(def.vtables.len, 2u32)
        let boxed = f.types.ReadDefinition(f.FindDefinition("$Captured_Int64"))
        @Assert(boxed.members.len, 1u32)
        let fields = f.Instructions(lifted, ExprKind.GET_ELEMENT_REF)
        @Assert(fields.size, 3)
        @Assert(lifted.WordAt(lifted.Payload(fields[0]), 0), 0u64)
        @Assert(lifted.WordAt(lifted.Payload(fields[1]), 0), 1u64)
        let sumExpr = f.Instructions(lifted, ExprKind.ADD)[0]
        let captured = lifted.ReadValue(lifted.Operand(sumExpr, 0)).defExpr
        @Assert(ArenaKind(lifted, captured), ExprKind.LOAD)
        @Assert(lifted.ReadValue(lifted.Operand(captured, 0)).defExpr, fields[1])
        let stores = f.Instructions(body, ExprKind.STORE_ELEMENT_REF)
        @Assert(stores.size, 6)
        let box = body.Operand(stores[0], 1)
        var writes = 0
        for (store in stores) {
            if (body.Operand(store, 1) == box) { writes++ }
        }
        @Assert(writes, 2)
    }

    @TestCase
    func nestedLambdaCapturesAnOuterCapture(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (body, entry, p) = f.Function("_C4host", f.Signature([f.intType], f.intType))
        let (outer, outerGroup, outerEntry, _) = f.Lambda(body, entry, "_CLouter", sig)
        let (inner, innerGroup, innerEntry, _) = f.Lambda(body, outerEntry, "_CLinner", sig)
        f.Return(body, innerGroup, innerEntry, p[0])
        let inside = f.Result(body, outerEntry, ExprKind.APPLY, [inner], f.intType, payload: ccCall)
        f.Return(body, outerGroup, outerEntry, inside)
        let final = f.Result(body, entry, ExprKind.APPLY, [outer], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, final)
        f.Run()
        let outerBody = f.pkg.GetBody(f.FindFunction("_CLouter")).getOrThrow()
        let innerBody = f.pkg.GetBody(f.FindFunction("_CLinner")).getOrThrow()
        @Assert(f.Instructions(innerBody, ExprKind.GET_ELEMENT_REF).size, 1)
        let store = f.Instructions(outerBody, ExprKind.STORE_ELEMENT_REF)[0]
        let loaded = outerBody.ReadValue(outerBody.Operand(store, 0)).defExpr
        @Assert(ArenaKind(outerBody, loaded), ExprKind.LOAD)
        @Assert(outerBody.ReadValue(outerBody.Operand(loaded, 0)).defExpr,
            f.Instructions(outerBody, ExprKind.GET_ELEMENT_REF)[0])
    }

    @TestCase
    func recursiveLambdaReusesItsEnvironment(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (body, entry, p) = f.Function("_C4host", f.Signature([f.intType], f.intType))
        let (lambda, group, child, _) = f.Lambda(body, entry, "_CLrecurse", sig)
        let call = f.Result(body, child, ExprKind.APPLY, [lambda], f.intType, payload: ccCall)
        let sum = f.Result(body, child, ExprKind.ADD, [p[0], call], f.intType,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        f.Return(body, group, child, sum)
        let first = f.Result(body, entry, ExprKind.APPLY, [lambda], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, first)
        f.Run()
        let id = f.FindFunction("_CLrecurse")
        let lifted = f.pkg.GetBody(id).getOrThrow()
        let recursive = f.Instructions(lifted, ExprKind.APPLY)[0]
        @Assert(lifted.ReadValue(lifted.Operand(recursive, 0)).meta, id)
        @Assert(ArenaValueTag(lifted.Operand(recursive, 1)), ARENA_PARAMETER)
        @Assert(f.Instructions(lifted, ExprKind.ALLOCATE).size, 1)
    }

    @TestCase
    func genericLambdaBindsClassAndLiftedFunctionParameters(): Unit {
        let f = ArenaCCFixture()
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        row.binderId = f.types.ReserveBinder()
        row.nameId = f.types.strings.Intern("_CLgeneric_T")
        row.auxBits = UInt64(f.types.strings.Intern("T"))
        let generic = f.types.InternType(row, [])
        let sig = f.Signature([generic], generic)
        let concrete = f.Signature([f.intType], f.intType)
        let (body, entry, p) = f.Function("_C4host", concrete)
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLgeneric", sig, generics: [generic])
        f.Return(body, group, child, params[0])
        let inst = f.Result(body, entry, ExprKind.GET_INSTANTIATE_VALUE, [lambda], concrete,
            payload: [body.StoreIds([f.intType]).Pack()])
        let sink = f.Global(body, "generic", concrete)
        body.AppendExpr(entry, ExprKind.STORE, [inst, sink])
        let call = f.Result(body, entry, ExprKind.APPLY, [inst, p[0]], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry, call)
        f.Run()
        @Assert(f.Instructions(body, ExprKind.GET_INSTANTIATE_VALUE).size, 0)
        let lifted = f.types.ReadFunction(f.FindFunction("_CLgeneric"))
        let env = f.types.ReadDefinition(f.FindDefinition("$ClLgeneric$0"))
        @Assert(lifted.genericParams.len, 1u32)
        let bound = f.types.DeclarationIdAt(env.genericParams, 0)
        @Assert(bound != generic)
        @Assert(f.types.TypeArgument(lifted.signature, 0), bound)
        let apply = f.Instructions(body, ExprKind.APPLY)[0]
        let args = ArenaSpan.Unpack(body.WordAt(body.Payload(apply), 0))
        @Assert(args.len, 1u32)
        @Assert(body.IdAt(args, 0), f.intType)
        @Assert(f.FindDefinition("$Cw$CiF0llE") != ARENA_INVALID_ID)
    }

    @TestCase
    func escapedFunctionValueUsesWrapperButDirectCalleeStaysDirect(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (escaped, escapedEntry, _) = f.Function("_C7escaped", sig)
        f.Return(escaped, escaped.RootGroup(), escapedEntry, f.Int(escaped, escapedEntry, 1))
        let (direct, directEntry, _) = f.Function("_C6direct", sig)
        f.Return(direct, direct.RootGroup(), directEntry, f.Int(direct, directEntry, 2))
        let (body, entry, _) = f.Function("_C4host", sig)
        let directRef = f.Reference(body, direct.FunctionId())
        let escapedRef = f.Reference(body, escaped.FunctionId())
        let value = f.Result(body, entry, ExprKind.APPLY, [directRef], f.intType, payload: ccCall)
        f.Result(body, entry, ExprKind.APPLY, [escapedRef], f.intType, payload: ccCall)
        let sink = f.Global(body, "saved", sig)
        let use = body.AppendExpr(entry, ExprKind.STORE, [escapedRef, sink])
        f.Return(body, body.RootGroup(), entry, value)
        f.Run()
        @Assert(f.pkg.definitions.size, 3)
        let env = f.types.ReadDefinition(f.FindDefinition("$Cf7escaped"))
        @Assert(env.vtables.len, 2u32)
        @Assert(body.Operand(f.Instructions(body, ExprKind.APPLY)[0], 0), directRef)
        @Assert(body.Operand(f.Instructions(body, ExprKind.APPLY)[1], 0), escapedRef)
        @Assert(ArenaValueTag(body.Operand(use, 0)), ARENA_LOCAL)
        @Assert(f.pkg.funcUses.get(direct.FunctionId()).getOrThrow().size, 1)
        @Assert(f.pkg.funcUses.get(escaped.FunctionId()).getOrThrow().size, 3)
    }

    @TestCase
    func closureApplicationsBecomeInvokesAndKeepExceptionEdges(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, p) = f.Function("_C4host", f.Signature([sig, f.intType], f.intType))
        let root = body.RootGroup()
        let success = body.CreateBlock(root)
        let failure = body.CreateBlock(root)
        let first = f.Result(body, entry, ExprKind.APPLY, [p[0], p[1]], f.intType, payload: ccCall)
        let second = f.Result(body, entry, ExprKind.TRY_APPLY,
            [p[0], first, body.ReadBlock(success).value, body.ReadBlock(failure).value], f.intType, payload: ccCall)
        f.Return(body, root, success, second)
        body.AppendExpr(failure, ExprKind.EXIT, [])
        f.Run()
        let invoke = f.Instructions(body, ExprKind.INVOKE)[0]
        let throwing = f.Instructions(body, ExprKind.TRY_INVOKE)[0]
        @Assert(body.Operand(invoke, 1), p[0])
        @Assert(body.Operand(throwing, 2), body.ReadExpr(invoke).result)
        @Assert(body.Operand(throwing, 3), body.ReadBlock(success).value)
        @Assert(body.Operand(throwing, 4), body.ReadBlock(failure).value)
        @Assert(body.WordAt(body.Payload(throwing), 3), 1u64)
        @Assert(body.WordAt(body.Payload(throwing), 4), 0u64)
        @Assert(body.Predecessor(success, 0), entry)
        @Assert(body.Predecessor(failure, 0), entry)
    }

    @TestCase
    func spawnExecuteClosureAndRTTIPayloadRemainResolvable(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (execute, e, captured) = f.Function("_C7execute", f.Signature([f.intType], f.intType))
        f.Return(execute, execute.RootGroup(), e, captured[0])
        let (body, entry, args) = f.Function("_C4host", f.Signature([sig, f.intType], f.unit))
        let root = body.RootGroup()
        let success = body.CreateBlock(root)
        let failure = body.CreateBlock(root)
        let fn = execute.FunctionId()
        let payload = [UInt64(fn), UInt64(f.types.ReadFunction(fn).name)]
        f.Result(body, entry, ExprKind.GET_RTTI_STATIC, [], f.intType, payload: [UInt64(sig)])
        f.Result(body, entry, ExprKind.GET_RTTI, [args[0]], f.intType)
        body.AppendExpr(entry, ExprKind.SPAWN, [args[1]], payload: payload)
        body.AppendExpr(entry, ExprKind.TRY_SPAWN, [args[1], body.ReadBlock(success).value, body.ReadBlock(failure).value],
            payload: payload)
        body.AppendExpr(success, ExprKind.EXIT, [])
        body.AppendExpr(failure, ExprKind.EXIT, [])
        f.Run()
        let uses = f.pkg.funcUses.get(fn).getOrThrow()
        @Assert(uses.size, 2)
        for ((owner, expr) in uses) {
            @Assert(owner, body.FunctionId())
            @Assert(body.WordAt(body.Payload(expr), 0), UInt64(fn))
        }
        let rtti = f.Instructions(body, ExprKind.GET_RTTI_STATIC)[0]
        @Assert(UInt32(body.WordAt(body.Payload(rtti), 0)), body.ReadValue(args[0]).typeId)
    }

    @TestCase
    func cFunctionLambdaKeepsNativeSignatureAndNoEnvironment(): Unit {
        let f = ArenaCCFixture()
        let cSig = f.Type(TypeKind.TYPE_FUNC, [f.intType], flags: 2)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], cSig))
        let (lambda, group, child, _) = f.Lambda(body, entry, "_CLnative", cSig)
        f.Return(body, group, child, f.Int(body, child, 1))
        f.Return(body, body.RootGroup(), entry, lambda)
        f.Run()
        let lifted = f.FindFunction("_CLnative")
        @Assert(f.types.ReadFunction(lifted).signature, cSig)
        @Assert(f.pkg.definitions.size, 0)
        let store = f.Instructions(body, ExprKind.STORE)[0]
        @Assert(body.ReadValue(body.Operand(store, 0)).meta, lifted)
    }

    @TestCase
    func closureBoxAndUnboxBecomeReferenceCasts(): Unit {
        let f = ArenaCCFixture()
        let callback = f.Signature([], f.intType)
        let object = f.Ref(f.Type(TypeKind.TYPE_BOXTYPE, [callback]))
        let (body, entry, params) = f.Function("_C4host", f.Signature([callback], callback))
        let boxed = f.Result(body, entry, ExprKind.BOX, [params[0]], object)
        let unboxed = f.Result(body, entry, ExprKind.UNBOX_TO_VALUE, [boxed], callback)
        f.Return(body, body.RootGroup(), entry, unboxed)
        f.Run()
        @Assert(f.Instructions(body, ExprKind.BOX).size, 0)
        @Assert(f.Instructions(body, ExprKind.UNBOX_TO_VALUE).size, 0)
        let casts = f.Instructions(body, ExprKind.CLASS_STATIC_CAST)
        @Assert(casts.size, 2)
        @Assert(body.Operand(casts[0], 0), params[0])
        @Assert(body.Operand(casts[1], 0), body.ReadExpr(casts[0]).result)
    }

    @TestCase
    func wireContainsSynthesizedClosureDeclarations(): Unit {
        let f = ArenaCCFixture()
        let callback = f.Signature([], f.intType)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], callback))
        let (lambda, group, child, _) = f.Lambda(body, entry, "_CLwire", callback)
        f.Return(body, group, child, f.Int(body, child, 3))
        f.Return(body, body.RootGroup(), entry, lambda)
        f.Run()
        try (bytes = ChirArenaSerializer.Serialize(f.pkg.ToWirePackage())) {
            let data = Array<UInt8>(bytes.size, { i => unsafe { bytes.GetBufferPointer().read(i) } })
            let decoded = ChirArenaDeserializer.Deserialize(data)
            @Assert(decoded.definitions.size, 3)
            for (arena in decoded.functions) { arena.Freeze(verify: true) }
            var implementation = ARENA_INVALID_ID
            for (id in decoded.definitions) {
                let def = decoded.types.ReadDefinition(id)
                if (decoded.types.ReadString(def.name) == "$ClLwire$0") { implementation = id }
            }
            @Assert(implementation != ARENA_INVALID_ID)
            let def = decoded.types.ReadDefinition(implementation)
            let extra = decoded.metadata.defs.get(implementation).getOrThrow()
            let annotation = decoded.metadata.annotations[extra.annotations.start]
            @Assert(annotation.kind, CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS)
            @Assert(annotation.bits, 1u64)
            @Assert(def.vtables.len, 2u32)
            for (i in 0..def.vtables.len) {
                let vt = decoded.types.ReadVTable(decoded.types.DeclarationIdAt(def.vtables, i))
                let method = decoded.types.ReadVirtualMethod(decoded.types.DeclarationIdAt(vt.methods, 0))
                @Assert(decoded.types.ReadFunction(method.implementation).owner, implementation)
            }
        }
    }

}
