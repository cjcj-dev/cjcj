package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRInterpreter, BCHIRLinker, CHIR2BCHIR, InterpreterValueKind}
import cjcj::chir.opt.ArenaClosureConversion
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::ast.ASTMode
import cjcj::ast.PrimitiveTy as AstPrimitiveTy
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import std.collection.*
import std.env.getVariable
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

    func Class(name: String, parent!: ChirTypeId = ARENA_INVALID_ID, virtual!: Bool = false,
        closure!: Bool = false, packageName!: String = "test.cc"): ChirTypeId {
        var def = DefSlot()
        def.kind = 2
        def.name = types.strings.Intern(name)
        def.sourceName = def.name
        def.packageName = types.strings.Intern(packageName)
        if (virtual) { def.attrBits = 1u64 << UInt64(AttributeIndex(Attribute.VIRTUAL)) }
        if (closure) { def.attrBits = 1u64 << UInt64(AttributeIndex(Attribute.ABSTRACT)) }
        def.superClass = parent
        if (parent != ARENA_INVALID_ID) { def.parents = types.StoreDeclarationIds([parent]) }
        let id = types.ReserveDefinition(def)
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        row.defId = id
        def.typeId = types.InternType(row, [])
        types.SetDefinition(id, def)
        pkg.definitions.add(id)
        if (closure) {
            var extra = WireDeclExtra()
            extra.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS, 1)
            ])
            pkg.wireMetadata.defs[id] = extra
        }
        return def.typeId
    }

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
        generics!: Array<ChirTypeId> = [], localFunc!: Bool = false,
        hostParam!: ValId = ARENA_INVALID_ID): (ValId, GroupId, BlockId, Array<ValId>) {
        let (child, entry) = Group(body)
        let value = body.CreateValue(ARENA_LOCAL, sig)
        let id = types.strings.Intern(name)
        let lambda = body.AppendExpr(block, ExprKind.LAMBDA, [], result: value,
            payload: [UInt64(sig), UInt64(id), UInt64(id), if (localFunc) { 1u64 } else { 0u64 },
                body.StoreIds(generics).Pack(), UInt64(hostParam), ccAbsent])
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
        Result(body, block, ExprKind.STORE, [value, slot], unit)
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

    func Run(opts!: GlobalOptions = GlobalOptions()): Unit {
        for (id in 0..types.FunctionCount()) { pkg.GetBody(id).getOrThrow().Freeze(verify: true) }
        ArenaClosureConversion.RunOnPackage(pkg, opts: opts)
        for (id in 0..types.FunctionCount()) {
            let body = pkg.GetBody(id).getOrThrow()
            body.Freeze(verify: true)
            @Assert(Instructions(body, ExprKind.LAMBDA).size, 0)
        }
    }

    func RoundTrip(wire: ChirArenaWirePackage): ChirArenaWirePackage {
        let bytes = ChirArenaSerializer.Serialize(wire)
        try {
            let data = Array<UInt8>(bytes.size, { i => unsafe { bytes.GetBufferPointer().read(i) } })
            return ChirArenaDeserializer.Deserialize(data)
        } finally { bytes.close() }
    }
}

@Test
class ArenaClosureConversionTest {
    @TestCase
    func eliminatesUnusedRecursiveAndNestedLambdasAtO2(): Unit {
        let f = ArenaCCFixture()
        let signature = f.Signature([], f.unit)
        let (body, entry, _) = f.Function("caller", signature)
        let (lambda, group, child, _) = f.Lambda(body, entry, "dead", signature)
        let (_, nested, nestedEntry, _) = f.Lambda(body, child, "nestedDead", signature)
        body.AppendExpr(nestedEntry, ExprKind.EXIT, [])
        body.AppendExpr(child, ExprKind.APPLY, [lambda], payload: ccCall)
        body.AppendExpr(child, ExprKind.EXIT, [])
        let debug = body.AppendExpr(entry, ExprKind.DEBUGEXPR, [lambda], payload: [ccAbsent])
        body.AppendExpr(entry, ExprKind.EXIT, [])

        let opts = GlobalOptions()
        let _ = opts.SetOptimizationLevel(OptimizationLevel.O2)
        f.Run(opts: opts)
        @Expect(f.types.FunctionCount(), 1u32)
        @Expect(body.IsDeleted(debug))
        @Expect(body.ReadGroup(group).entry, ARENA_INVALID_ID)
        @Expect(body.ReadGroup(nested).entry, ARENA_INVALID_ID)
    }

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
    func escapedMonomorphizedMemberOfGenericClassGetsNonGenericWrapper(): Unit {
        // std.net: SocketCommon<NS>.lazyLocalAddress instantiated for DopraOtherSocketImpl and
        // passed as a value from the concrete UnixSocket.localAddress getter.
        let f = ArenaCCFixture()
        var genericRow = TypeSlot()
        genericRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        genericRow.binderId = f.types.ReserveBinder()
        genericRow.nameId = f.types.strings.Intern("_CNaf6HolderIG_E2NS")
        genericRow.auxBits = UInt64(f.types.strings.Intern("NS"))
        let ns = f.types.InternType(genericRow, [])
        let holder = f.Class("Holder")
        let holderDef = f.types.ReadType(holder).defId
        let concreteTy = f.Class("Concrete")
        let holderRow = f.types.ReadType(holder)
        let holderNS = f.types.InternType(holderRow, [ns])
        let holderConcrete = f.types.InternType(holderRow, [concreteTy])
        var def = f.types.ReadDefinition(holderDef)
        def.genericParams = f.types.StoreDeclarationIds([ns])
        def.typeId = holderNS
        f.types.SetDefinition(holderDef, def)
        let genericSig = f.Signature([f.Ref(holderNS)], f.intType)
        let concreteSig = f.Signature([f.Ref(holderConcrete)], f.intType)
        let (generic, genericEntry, _) = f.Function("_C7generic", genericSig)
        f.Return(generic, generic.RootGroup(), genericEntry, f.Int(generic, genericEntry, 0))
        var genericFn = f.types.ReadFunction(generic.FunctionId())
        genericFn.owner = holderDef
        f.types.SetFunction(generic.FunctionId(), genericFn)
        // Fully monomorphized member: concrete receiver Ref(Holder<Concrete>).
        let (concrete, concreteEntry, _) = f.Function("_C8concrete", concreteSig)
        f.Return(concrete, concrete.RootGroup(), concreteEntry, f.Int(concrete, concreteEntry, 1))
        var instance = f.types.ReadFunction(concrete.FunctionId())
        instance.owner = holderDef
        instance.genericDecl = generic.FunctionId()
        f.types.SetFunction(concrete.FunctionId(), instance)
        // Deserialized partial instantiation (Box<T>.foo<Int64>): genericDecl set, receiver still Holder<NS>.
        let (partial, partialEntry, _) = f.Function("_C7partial", genericSig)
        f.Return(partial, partial.RootGroup(), partialEntry, f.Int(partial, partialEntry, 2))
        var partialFn = f.types.ReadFunction(partial.FunctionId())
        partialFn.owner = holderDef
        partialFn.genericDecl = generic.FunctionId()
        f.types.SetFunction(partial.FunctionId(), partialFn)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], f.intType))
        let concreteRef = f.Reference(body, concrete.FunctionId())
        let genericRef = f.Reference(body, generic.FunctionId())
        let partialRef = f.Reference(body, partial.FunctionId())
        body.AppendExpr(entry, ExprKind.STORE, [concreteRef, f.Global(body, "concreteSaved", concreteSig)])
        body.AppendExpr(entry, ExprKind.STORE, [genericRef, f.Global(body, "genericSaved", genericSig)])
        body.AppendExpr(entry, ExprKind.STORE, [partialRef, f.Global(body, "partialSaved", genericSig)])
        f.Return(body, body.RootGroup(), entry, f.Int(body, entry, 3))
        f.Run()
        let concreteEnvDef = f.FindDefinition("$Cf8concrete")
        @Assert(f.types.ReadDefinition(concreteEnvDef).genericParams.len, 0u32)
        // The $g/$i forwarders must call with the concrete owner, never the raw Holder<NS>.
        var forwards = 0
        for (id in 0..f.types.FunctionCount()) {
            if (f.types.ReadFunction(id).owner != concreteEnvDef) { continue }
            let method = f.pkg.GetBody(id).getOrThrow()
            for (apply in f.Instructions(method, ExprKind.APPLY)) {
                @Assert(method.WordAt(method.Payload(apply), 1), UInt64(holderConcrete))
                forwards++
            }
        }
        @Assert(forwards, 2)
        // The open generic member and the partial instantiation keep the owner's parameter.
        @Assert(f.types.ReadDefinition(f.FindDefinition("$Cf7generic")).genericParams.len, 1u32)
        @Assert(f.types.ReadDefinition(f.FindDefinition("$Cf7partial")).genericParams.len, 1u32)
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
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        row.binderId = f.types.ReserveBinder()
        row.nameId = f.types.strings.Intern("_C4host_T")
        row.auxBits = UInt64(f.types.strings.Intern("T"))
        let generic = f.types.InternType(row, [])
        let base = f.Class("$CiSpawnBase", closure: true)
        let closure = f.Ref(f.Class("$CiSpawnChild", parent: base, closure: true))
        let future = f.Ref(f.Class("Future", packageName: "std.core"))
        let (execute, e, _) = f.Function("_C7execute", f.Signature([f.Ref(base)], f.intType))
        f.Return(execute, execute.RootGroup(), e, f.Int(execute, e, 7))
        let (body, entry, args) = f.Function("_C4host", f.Signature([generic, closure], f.unit), generics: [generic])
        let root = body.RootGroup()
        let success = body.CreateBlock(root)
        let failure = body.CreateBlock(root)
        let fn = execute.FunctionId()
        let payload = [UInt64(fn), UInt64(f.types.ReadFunction(fn).name)]
        body.SetGroupParameters(root, args, returnValue: f.Allocate(body, entry, f.unit))
        f.Result(body, entry, ExprKind.GET_RTTI_STATIC, [], f.unit, payload: [UInt64(generic)])
        f.Result(body, entry, ExprKind.GET_RTTI, [args[1]], f.unit)
        f.Result(body, entry, ExprKind.SPAWN, [args[1]], future, payload: payload)
        let result = f.Result(body, entry, ExprKind.TRY_SPAWN,
            [args[1], body.ReadBlock(success).value, body.ReadBlock(failure).value], future, payload: payload)
        body.AppendExpr(success, ExprKind.EXIT, [])
        body.AppendExpr(failure, ExprKind.EXIT, [])
        f.Run()
        let uses = f.pkg.funcUses.get(fn).getOrThrow()
        @Assert(uses.size, 2)
        for ((owner, expr) in uses) {
            @Assert(owner, body.FunctionId())
            @Assert(body.WordAt(body.Payload(expr), 0), UInt64(fn))
            let adapted = body.ReadValue(body.Operand(expr, 0))
            @Assert(adapted.typeId, f.types.TypeArgument(f.types.ReadFunction(fn).signature, 0))
            @Assert(ArenaKind(body, adapted.defExpr), ExprKind.CLASS_STATIC_CAST)
            @Assert(body.Operand(adapted.defExpr, 0), args[1])
        }
        @Assert(body.ReadValue(result).typeId, future)
        @Assert(body.Predecessor(success, 0), entry)
        @Assert(body.Predecessor(failure, 0), entry)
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

    @TestCase
    func escapingLambdaBoxesTryAllocateMutableCapturePreservingExceptionEdge(): Unit {
        let f = ArenaCCFixture()
        let callback = f.Signature([], f.intType)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], callback))
        let root = body.RootGroup()
        let success = body.CreateBlock(root)
        let failure = body.CreateBlock(root)
        let ref = f.Ref(f.intType)
        let cell = f.Result(body, entry, ExprKind.TRY_ALLOCATE,
            [body.ReadBlock(success).value, body.ReadBlock(failure).value], ref, payload: [UInt64(f.intType)])
        let allocation = body.ReadValue(cell).defExpr
        body.AppendExpr(success, ExprKind.STORE, [f.Int(body, success, 1), cell])
        let (lambda, group, child, _) = f.Lambda(body, success, "_CLtryCapture", callback)
        f.Return(body, group, child, f.Result(body, child, ExprKind.LOAD, [cell], f.intType))
        let sink = f.Global(body, "shared", callback)
        body.AppendExpr(success, ExprKind.STORE, [lambda, sink])
        let outerWrite = f.Int(body, success, 2)
        body.AppendExpr(success, ExprKind.STORE, [outerWrite, cell])
        let outerRead = f.Result(body, success, ExprKind.LOAD, [cell], f.intType)
        f.Return(body, root, success, lambda)
        body.AppendExpr(failure, ExprKind.EXIT, [])
        f.Run()

        let box = body.ReadExpr(f.Instructions(body, ExprKind.TRY_ALLOCATE)[0]).result
        let allocated = f.types.TypeArgument(body.ReadValue(box).typeId, 0)
        @Assert(f.types.ReadType(allocated).kind, UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)))
        let boxDef = f.FindDefinition("$Captured_Int64")
        let boxType = f.types.ReadDefinition(boxDef).typeId
        @Assert(body.ReadValue(box).typeId, f.Ref(boxType))
        @Assert(body.WordAt(body.Payload(allocation), 0), UInt64(boxType))
        @Assert(body.Operand(allocation, 0), body.ReadBlock(success).value)
        @Assert(body.Operand(allocation, 1), body.ReadBlock(failure).value)
        @Assert(body.Predecessor(success, 0), entry)
        @Assert(body.Predecessor(failure, 0), entry)
        let stores = f.Instructions(body, ExprKind.STORE_ELEMENT_REF)
        var boxWrites = 0
        var captures = 0
        for (store in stores) {
            if (body.Operand(store, 1) == box) { boxWrites++ }
            if (body.Operand(store, 0) == box) { captures++ }
        }
        @Assert(boxWrites, 2)
        @Assert(captures, 2)
        let outerField = body.ReadValue(body.Operand(body.ReadValue(outerRead).defExpr, 0)).defExpr
        @Assert(ArenaKind(body, outerField), ExprKind.GET_ELEMENT_REF)
        @Assert(body.Operand(outerField, 0), box)

        let lifted = f.pkg.GetBody(f.FindFunction("_CLtryCapture")).getOrThrow()
        let fields = f.Instructions(lifted, ExprKind.GET_ELEMENT_REF)
        @Assert(fields.size, 2)
        let loadBox = lifted.ReadValue(lifted.Operand(fields[1], 0)).defExpr
        @Assert(ArenaKind(lifted, loadBox), ExprKind.LOAD)
        @Assert(lifted.Operand(loadBox, 0), lifted.ReadExpr(fields[0]).result)
        @Assert(lifted.ReadValue(lifted.ReadExpr(fields[1]).result).typeId, ref)
    }

    @TestCase
    func tryAllocateReturnSlotCaptureKeepsRetValMetaAndExceptionExitClean(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([], f.intType)
        let (body, entry, _) = f.Function("_C4host", sig)
        let root = body.RootGroup()
        let normal = body.CreateBlock(root)
        let exceptional = body.CreateBlock(root)
        let normalExit = body.CreateBlock(root)
        let exceptionalExit = body.CreateBlock(root)
        let slot = f.Result(body, entry, ExprKind.TRY_ALLOCATE,
            [body.ReadBlock(normal).value, body.ReadBlock(exceptional).value],
            f.Ref(f.intType), payload: [UInt64(f.intType)])
        body.SetGroupParameters(root, [], returnValue: slot)
        @Assert(body.ReadValue(slot).meta, 1u32)
        body.AppendExpr(normal, ExprKind.STORE, [f.Int(body, normal, 7), slot])
        let (lambda, group, child, _) = f.Lambda(body, normal, "_CLretCapture", sig)
        f.Return(body, group, child, f.Result(body, child, ExprKind.LOAD, [slot], f.intType))
        f.Result(body, normal, ExprKind.APPLY, [lambda], f.intType, payload: ccCall)
        body.AppendExpr(normal, ExprKind.GOTO, [body.ReadBlock(normalExit).value])
        body.AppendExpr(exceptional, ExprKind.GOTO, [body.ReadBlock(exceptionalExit).value])
        let returned = body.AppendExpr(normalExit, ExprKind.EXIT, [])
        let failed = body.AppendExpr(exceptionalExit, ExprKind.EXIT, [])
        f.Run()

        let wire = f.RoundTrip(f.pkg.ToWirePackage())
        let decoded = wire.functions[0]
        let box = decoded.ReadExpr(f.Instructions(decoded, ExprKind.TRY_ALLOCATE)[0]).result
        let ret = decoded.ReadGroup(decoded.RootGroup()).returnValue
        @Assert(box != ret)
        @Assert(decoded.ReadValue(box).meta, 0u32)
        @Assert(decoded.ReadValue(ret).meta, 1u32)
        let retType = decoded.ReadValue(ret).typeId
        @Assert(wire.types.ReadType(retType).kind, UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)))
        @Assert(wire.types.ReadType(wire.types.TypeArgument(retType, 0)).kind, UInt8(TypeKindIndex(TypeKind.TYPE_INT64)))
        let store = body.ReadLink(returned).prev
        @Assert(ArenaKind(body, store), ExprKind.STORE)
        @Assert(body.Operand(store, 1), body.ReadGroup(root).returnValue)
        let load = body.ReadValue(body.Operand(store, 0)).defExpr
        @Assert(ArenaKind(body, load), ExprKind.LOAD)
        let field = body.ReadValue(body.Operand(load, 0)).defExpr
        @Assert(ArenaKind(body, field), ExprKind.GET_ELEMENT_REF)
        @Assert(body.Operand(field, 0), slot)
        @Assert(body.ReadLink(failed).prev, ARENA_INVALID_ID)
    }

    @TestCase
    func tryAllocateReturnSlotCaptureWithSharedExitRunsCallbackAndSkipsBoxOnFailure(): Unit {
        let f = ArenaCCFixture()
        let callback = f.Signature([], f.unit)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], f.intType))
        let root = body.RootGroup()
        let normal = body.CreateBlock(root)
        let exceptional = body.CreateBlock(root)
        let shared = body.CreateBlock(root)
        body.SetCatchTypes(exceptional, [])
        let sharedValue = body.ReadBlock(shared).value
        let callbackSlot = f.Allocate(body, entry, callback)
        let slot = f.Result(body, entry, ExprKind.TRY_ALLOCATE,
            [body.ReadBlock(normal).value, body.ReadBlock(exceptional).value],
            f.Ref(f.intType), payload: [UInt64(f.intType)])
        body.SetGroupParameters(root, [], returnValue: slot)
        var unitLiteral = ConstSlot()
        unitLiteral.kind = UInt8(LiteralKindIndex(LiteralKind.UNIT))
        unitLiteral.typeId = f.unit
        let done = body.CreateValue(ARENA_LITERAL, f.unit, meta: f.types.InternConstant(unitLiteral))

        f.Result(body, normal, ExprKind.STORE, [f.Int(body, normal, 7), slot], f.unit)
        let (write, writeGroup, writeBody, _) = f.Lambda(body, normal, "_CLwriteReturnSlot", callback)
        f.Result(body, writeBody, ExprKind.STORE, [f.Int(body, writeBody, 9), slot], f.unit)
        f.Return(body, writeGroup, writeBody, done)
        f.Result(body, normal, ExprKind.STORE, [write, callbackSlot], f.unit)
        body.AppendExpr(normal, ExprKind.GOTO, [sharedValue])

        let (noop, noopGroup, noopBody, _) = f.Lambda(body, exceptional, "_CLnoop", callback)
        f.Return(body, noopGroup, noopBody, done)
        f.Result(body, exceptional, ExprKind.STORE, [noop, callbackSlot], f.unit)
        body.AppendExpr(exceptional, ExprKind.GOTO, [sharedValue])
        let selected = f.Result(body, shared, ExprKind.LOAD, [callbackSlot], callback)
        f.Result(body, shared, ExprKind.APPLY, [selected], f.unit, payload: ccCall)
        body.AppendExpr(shared, ExprKind.EXIT, [])
        // The native CHIR reader expects each serialized package to have a literal initializer.
        let (literalInit, literalEntry, _) = f.Function("_C11literalInit", callback)
        literalInit.AppendExpr(literalEntry, ExprKind.EXIT, [])
        f.types.SetPackageInitFuncIds(ARENA_INVALID_ID, literalInit.FunctionId())
        f.Run()

        let wire = f.pkg.ToWirePackage()
        // Hand the same converted fixture to the native codegen verifier when requested.
        if (let Some(path) <- getVariable("CJCJ_CHIR_NATIVE_TEST_FIXTURE")) {
            ChirArenaSerializer.Serialize(wire, path)
        }
        let code = BCHIR()
        CHIR2BCHIR.CompilePackage(wire, code, BasicSourceManager())
        let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
        let cells = linked.GetLinkedByteCode()
        var frame = 0
        while (frame < cells.Size() &&
            (cells.Get(frame) != OpCodeIndex(OpCode.FRAME) || cells.GetMangledNameAnnotation(frame) != "_C4host")) {
            frame++
        }
        @Assert(frame < cells.Size())
        match (BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: frame)) {
            case ISuccess(value) => @Assert(value.GetInt(), 9)
            case _ => throw IllegalStateException("successful allocation path did not return")
        }

        let branch = body.ReadBlock(shared).lastExpr
        @Assert(ArenaKind(body, branch), ExprKind.BRANCH)
        let rawExit = body.ReadBlock(body.ReadValue(body.Operand(branch, 2)).meta)
        @Assert(rawExit.firstExpr, rawExit.lastExpr)
        @Assert(ArenaKind(body, rawExit.lastExpr), ExprKind.EXIT)

        // BCHIR allocation succeeds deterministically. Take its linked exception edge before creating the box.
        var attempt = frame
        while (attempt < cells.Size() && cells.Get(attempt) != OpCodeIndex(OpCode.ALLOCATE_CLASS_EXC)) {
            attempt += 1 + GetOpCodeArgSize(OpCodeFromIndex(cells.Get(attempt)))
        }
        @Assert(attempt < cells.Size())
        let failure = cells.Get(attempt + GetOpCodeArgSize(OpCode.ALLOCATE_CLASS_EXC))
        cells.SetOp(attempt, OpCode.JUMP)
        cells.Set(attempt + 1, failure)
        match (BCHIRInterpreter(linked, BasicDiagnosticEngine()).Run(baseIndex: frame)) {
            case ISuccess(value) => @Assert(value.kind, InterpreterValueKind.INULLPTR)
            case _ => throw IllegalStateException("failed allocation path did not return")
        }
    }

    @TestCase
    func localFunctionWithDefaultArgHelperLiftsAndRemapsHostParamMetadata(): Unit {
        let f = ArenaCCFixture()
        let helperSig = f.Signature([], f.intType)
        let hostSig = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Function("_C5outer", hostSig)
        let (host, group, child, params) = f.Lambda(body, entry, "_CLlocal", hostSig, localFunc: true)
        let (helper, helperGroup, helperEntry, _) = f.Lambda(body, entry, "_CLdefault", helperSig,
            localFunc: true, hostParam: params[0])
        body.SetParameterDefaultValue(params[0], helper)
        f.Return(body, group, child, params[0])
        f.Return(body, helperGroup, helperEntry, f.Int(body, helperEntry, 3))
        let arg = f.Result(body, entry, ExprKind.APPLY, [helper], f.intType, payload: ccCall)
        f.Return(body, body.RootGroup(), entry,
            f.Result(body, entry, ExprKind.APPLY, [host, arg], f.intType, payload: ccCall))
        f.Run()

        let liftedHost = f.FindFunction("_CLlocal")
        let liftedHelper = f.FindFunction("_CLdefault")
        let target = f.pkg.GetBody(liftedHost).getOrThrow()
        let root = target.ReadGroup(target.RootGroup())
        let param = target.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        @Assert(param != params[0])
        @Assert(target.ParameterDefault(param), liftedHelper)
        @Assert(f.types.DeclarationIdAt(f.types.ReadFunction(liftedHost).defaultHelpers, 0), liftedHelper)
        let extra = f.pkg.wireMetadata.funcs.get(liftedHelper).getOrThrow()
        @Assert(extra.hostFunc, liftedHost)
        @Assert(extra.hostParam, param)

        let wire = f.RoundTrip(f.pkg.ToWirePackage())
        var found = false
        for (fn in wire.functions) {
            fn.Freeze(verify: true)
            if (wire.types.ReadString(wire.types.ReadFunction(fn.FunctionId()).name) != "@_CLlocal") { continue }
            found = true
            let decodedRoot = fn.ReadGroup(fn.RootGroup())
            let decodedParam = fn.IdAt(ArenaSpan(start: decodedRoot.paramStart, len: decodedRoot.paramLen), 0)
            let decodedHelper = fn.ParameterDefault(decodedParam)
            let decodedExtra = wire.metadata.funcs.get(decodedHelper).getOrThrow()
            @Assert(decodedExtra.hostFunc, fn.FunctionId())
            @Assert(decodedExtra.hostParam, decodedParam)
        }
        @Assert(found)
    }

    @TestCase
    func existingFunctionDefaultHelperRemapsHostParamAcrossCR01RoundTrip(): Unit {
        let f = ArenaCCFixture()
        let sig = f.Signature([f.intType], f.intType)
        let (body, entry, input) = f.Function("_C5outer", sig)
        let (helper, helperEntry, _) = f.Function("_C7default", f.Signature([], f.intType))
        f.Return(helper, helper.RootGroup(), helperEntry, f.Int(helper, helperEntry, 7))
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLexistingDefault", sig, localFunc: true)
        let helperRef = f.Reference(body, helper.FunctionId())
        body.SetParameterDefaultValue(params[0], helperRef)
        var extra = WireDeclExtra()
        extra.hostFunc = body.FunctionId()
        extra.hostParam = params[0]
        f.pkg.wireMetadata.funcs[helper.FunctionId()] = extra
        var paramExtra = WireDeclExtra()
        paramExtra.factory = f.types.strings.Intern("_C7factory")
        var instance = WireAnnoInstance()
        instance.name = f.types.strings.Intern("ParamAnnotation")
        instance.args = f.types.StoreDeclarationIds([f.types.strings.Intern("marker")])
        paramExtra.instances = f.pkg.wireMetadata.instances.Append([instance])
        f.pkg.wireMetadata.params[(UInt64(body.FunctionId()) << 32) | UInt64(params[0])] = paramExtra
        let sum = f.Result(body, child, ExprKind.ADD, [params[0], input[0]], f.intType,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        f.Return(body, group, child, sum)
        let sink = f.Global(body, "storedDefault", sig)
        body.AppendExpr(entry, ExprKind.STORE, [lambda, sink])
        f.Return(body, body.RootGroup(), entry,
            f.Result(body, entry, ExprKind.APPLY, [lambda, input[0]], f.intType, payload: ccCall))
        body.Freeze(verify: true)
        helper.Freeze(verify: true)

        let imported = ChirArenaPackage.BuildFromWirePackage(f.RoundTrip(f.pkg.ToWirePackage()))
        ArenaClosureConversion.RunOnPackage(imported)
        let (output, error): (Option<ChirArenaWirePackage>, String) = try {
            (Some(f.RoundTrip(imported.ToWirePackage())), "")
        } catch (e: IllegalArgumentException) {
            (None, e.message)
        }
        @Assert(error, "")
        let decoded = output.getOrThrow()
        var found = false
        for (fn in decoded.functions) {
            if (decoded.types.ReadString(decoded.types.ReadFunction(fn.FunctionId()).name) != "@_CLexistingDefault") {
                continue
            }
            found = true
            let row = fn.ReadGroup(fn.RootGroup())
            @Assert(row.paramLen, 2u32)
            let param = fn.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), 1)
            let helperId = fn.ParameterDefault(param)
            @Assert(decoded.types.ReadString(decoded.types.ReadFunction(helperId).name), "@_C7default")
            let host = decoded.metadata.funcs.get(helperId).getOrThrow()
            @Assert(host.hostFunc, fn.FunctionId())
            @Assert(host.hostParam, param)
            let key = (UInt64(fn.FunctionId()) << 32) | UInt64(param)
            let anno = decoded.metadata.Anno(decoded.types, decoded.metadata.params.get(key).getOrThrow())
            @Assert(anno.GetAnnoFactoryFuncMangledName(), "_C7factory")
            let instances = anno.GetCustomAnnoInstances()
            @Assert(instances.size, 1)
            @Assert(instances[0].GetAnnoClassName(), "ParamAnnotation")
            @Assert(instances[0].GetArgValues().toArray(), ["marker"])
        }
        @Assert(found)
    }

    @TestCase
    func wireImportedPackageWithParameterizedEscapingLambdaRoundTripsCR01(): Unit {
        let f = ArenaCCFixture()
        let existing = f.types.ReadType(f.Class("Existing")).defId
        let callback = f.Signature([f.intType], f.intType)
        let (body, entry, _) = f.Function("_C4host", f.Signature([], callback))
        let cell = f.Allocate(body, entry, f.intType)
        body.AppendExpr(entry, ExprKind.STORE, [f.Int(body, entry, 8), cell])
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLwireParam", callback)
        let captured = f.Result(body, child, ExprKind.LOAD, [cell], f.intType)
        let sum = f.Result(body, child, ExprKind.ADD, [params[0], captured], f.intType,
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        f.Return(body, group, child, sum)
        f.Return(body, body.RootGroup(), entry, lambda)
        body.Freeze(verify: true)

        let original = f.RoundTrip(f.pkg.ToWirePackage())
        @Assert(original.definitions.size, 1)
        @Assert(original.types.ReadString(original.types.ReadDefinition(original.definitions[0]).name),
            f.types.ReadString(f.types.ReadDefinition(existing).name))
        let imported = ChirArenaPackage.BuildFromWirePackage(original)
        ArenaClosureConversion.RunOnPackage(imported)
        let (output, error): (Option<ChirArenaWirePackage>, String) = try {
            (Some(f.RoundTrip(imported.ToWirePackage())), "")
        } catch (e: IllegalArgumentException) {
            (None, e.message)
        }
        @Assert(error, "")
        let decoded = output.getOrThrow()
        let names = decoded.definitions.map({ id => decoded.types.ReadString(decoded.types.ReadDefinition(id).name) })
        @Assert(names[0], "Existing")
        @Assert(names.contains("$ClLwireParam$0"))
        @Assert(names.contains("$Captured_Int64"))
        var found = false
        for (fn in decoded.functions) {
            fn.Freeze(verify: true)
            if (decoded.types.ReadString(decoded.types.ReadFunction(fn.FunctionId()).name) == "@_CLwireParam") {
                @Assert(fn.ReadGroup(fn.RootGroup()).paramLen, 2u32)
                found = true
            }
        }
        @Assert(found)
    }

    @TestCase
    func directOnlyLambdaInInheritableClassReplacesThisWithGenericTypeParam(): Unit {
        let f = ArenaCCFixture()
        let owner = f.Class("VirtualHost", virtual: true)
        let selfType = f.Type(TypeKind.TYPE_THIS, [])
        let callback = f.Signature([selfType], selfType)
        let (body, entry, input) = f.Function("_C6method", f.Signature([f.Ref(owner), selfType], selfType))
        let id = body.FunctionId()
        var method = f.types.ReadFunction(id)
        method.owner = f.types.ReadType(owner).defId
        f.types.SetFunction(id, method)
        f.types.AddDefMethod(method.owner, id)
        let (callee, calleeEntry, calleeParams) = f.Function("_C6callee", callback)
        f.Return(callee, callee.RootGroup(), calleeEntry, calleeParams[0])
        var modalThis = f.types.ReadType(selfType)
        modalThis.modal = 1
        let refThis = f.Ref(f.types.InternType(modalThis, []))
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLthis", callback)
        let called = f.Result(body, child, ExprKind.APPLY, [f.Reference(body, callee.FunctionId()), params[0]],
            selfType, payload: [0u64, UInt64(refThis), 0u64])
        f.Return(body, group, child, called)
        f.Return(body, body.RootGroup(), entry,
            f.Result(body, entry, ExprKind.APPLY, [lambda, input[1]], selfType, payload: ccCall))
        f.Run()

        @Assert(f.pkg.definitions.size, 1)
        let fn = f.FindFunction("_CLthis")
        let lifted = f.types.ReadFunction(fn)
        @Assert(lifted.genericParams.len, 1u32)
        let generic = f.types.DeclarationIdAt(lifted.genericParams, 0)
        @Assert(f.types.ReadType(generic).kind, UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)))
        @Assert(f.types.ReadType(generic).auxLen, 1u32)
        @Assert(f.types.TypeAuxiliary(generic, 0), f.Ref(owner))
        @Assert(f.types.TypeArgument(lifted.signature, 0), generic)
        @Assert(f.types.TypeArgument(lifted.signature, 1), generic)
        let target = f.pkg.GetBody(fn).getOrThrow()
        let nestedCall = f.Instructions(target, ExprKind.APPLY)[0]
        let receiver = f.types.ReadType(UInt32(target.WordAt(target.Payload(nestedCall), 1)))
        @Assert(receiver.kind, UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)))
        @Assert(receiver.nameId, f.types.ReadType(generic).nameId)
        @Assert(receiver.modal, 1u8)
        let alloc = f.Instructions(target, ExprKind.ALLOCATE)[0]
        @Assert(target.WordAt(target.Payload(alloc), 0), UInt64(generic))
        @Assert(target.ReadValue(target.ReadExpr(alloc).result).typeId, f.Ref(generic))
        @Assert(target.ReadValue(target.ReadGroup(target.RootGroup()).returnValue).typeId, f.Ref(generic))
        let call = f.Instructions(body, ExprKind.APPLY)[0]
        let inst = ArenaSpan.Unpack(body.WordAt(body.Payload(call), 0))
        @Assert(inst.len, 1u32)
        @Assert(body.IdAt(inst, 0), selfType)
    }

    @TestCase
    func lambdaNestedInCFuncInsideInheritableClassDoesNotCaptureThis(): Unit {
        let f = ArenaCCFixture()
        let owner = f.Class("VirtualHost", virtual: true)
        let sig = f.Signature([], f.intType)
        let cSig = f.Type(TypeKind.TYPE_FUNC, [f.intType], flags: 2)
        let (body, entry, _) = f.Function("_C6method", f.Signature([f.Ref(owner)], f.intType))
        let id = body.FunctionId()
        var method = f.types.ReadFunction(id)
        method.owner = f.types.ReadType(owner).defId
        f.types.SetFunction(id, method)
        f.types.AddDefMethod(method.owner, id)
        let (native, nativeGroup, nativeEntry, _) = f.Lambda(body, entry, "_CLnative", cSig)
        let (inner, innerGroup, innerEntry, _) = f.Lambda(body, nativeEntry, "_CLinner", sig)
        f.Return(body, innerGroup, innerEntry, f.Int(body, innerEntry, 3))
        f.Return(body, nativeGroup, nativeEntry,
            f.Result(body, nativeEntry, ExprKind.APPLY, [inner], f.intType, payload: ccCall))
        f.Return(body, body.RootGroup(), entry,
            f.Result(body, entry, ExprKind.APPLY, [native], f.intType, payload: ccCall))
        f.Run()

        let innerId = f.FindFunction("_CLinner")
        @Assert(f.types.ReadFunction(innerId).genericParams.len, 0u32)
        let nativeId = f.FindFunction("_CLnative")
        @Assert(f.types.ReadFunction(nativeId).owner, ARENA_INVALID_ID)
        let target = f.pkg.GetBody(nativeId).getOrThrow()
        let call = f.Instructions(target, ExprKind.APPLY)[0]
        @Assert(target.ReadValue(target.Operand(call, 0)).meta, innerId)
        @Assert(ArenaSpan.Unpack(target.WordAt(target.Payload(call), 0)).len, 0u32)
    }

    @TestCase
    func higherOrderCallbackVTableSignatureMatchesParentAndCopyableVArrayBoxMode(): Unit {
        let f = ArenaCCFixture()
        var array = TypeSlot()
        array.kind = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))
        array.modal = 1
        array.auxBits = 2
        let modalArray = f.types.InternType(array, [f.intType])
        let callback = f.Signature([f.intType], f.intType)
        let higher = f.Signature([callback], f.intType)
        let (body, entry, input) = f.Function("_C4host", f.Signature([modalArray], higher))
        let cell = f.Allocate(body, entry, modalArray)
        body.AppendExpr(entry, ExprKind.STORE, [input[0], cell])
        let (lambda, group, child, params) = f.Lambda(body, entry, "_CLhigher", higher)
        f.Result(body, child, ExprKind.LOAD, [cell], modalArray)
        let result = f.Result(body, child, ExprKind.APPLY, [params[0], f.Int(body, child, 4)],
            f.intType, payload: ccCall)
        f.Return(body, group, child, result)
        f.Return(body, body.RootGroup(), entry, lambda)
        f.Run()

        let env = f.types.ReadDefinition(f.FindDefinition("$ClLhigher$0"))
        @Assert(env.vtables.len, 2u32)
        let table = f.types.ReadVTable(f.types.DeclarationIdAt(env.vtables, 0))
        let method = f.types.ReadVirtualMethod(f.types.DeclarationIdAt(table.methods, 0))
        let callbackArg = f.types.TypeArgument(table.parent, 0)
        @Assert(f.types.TypeArgument(method.signature, 1), callbackArg)
        let box = f.FindDefinition("$Captured_VArray<Int64, $2> @local?")
        let boxAllocations = ArrayList<ChirTypeId>()
        for (alloc in f.Instructions(body, ExprKind.ALLOCATE)) {
            let ty = UInt32(body.WordAt(body.Payload(alloc), 0))
            if (f.types.ReadType(ty).defId == box) { boxAllocations.add(ty) }
        }
        @Assert(boxAllocations.size, 1)
        @Assert(f.types.ReadType(boxAllocations[0]).modal, 0u8)
        let member = f.types.DeclarationIdAt(f.types.ReadDefinition(box).members, 0)
        @Assert(f.types.ReadMember(member).typeId, modalArray)
    }
}

// A function owning `var v: T` that an escaping lambda reads and the function later reassigns, so
// ClosureConversion must box `v`. `capturedModal` is the modal of T (official !2370 inputs).
private class ModalCaptureFixture {
    let builder = CHIRBuilder(CHIRContext())
    let pkg: Package
    let fn: Function
    let valueTy: Type
    let arena: ChirArenaPackage

    init(copyable: Bool, capturedModal: ModalInfo) {
        let ctx = builder.context
        pkg = builder.CreatePackage("modal_capture")
        if (copyable) {
            valueTy = builder.WithModal(ctx.GetInt64Ty(), capturedModal)
        } else {
            let owner = builder.CreateClass(DebugLocation(), "Holder", "Holder", "modal_capture", true, false)
            let clsTy = ctx.GetClassTy(owner, ArrayList<Type>())
            owner.SetType(clsTy)
            valueTy = builder.WithModal(ctx.GetRefTy(clsTy), capturedModal)
        }
        fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>([valueTy, valueTy]), ctx.GetUnitTy()), "capture",
            srcCodeIdentifier: "capture", packageName: "modal_capture")
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
        let initial = builder.CreateParameter(valueTy, DebugLocation(), fn)
        let updated = builder.CreateParameter(valueTy, DebugLocation(), fn)
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let local = builder.CreateAllocate(ctx.GetRefTy(valueTy), valueTy, entry)
        let captured = local.GetResult().getOrThrow()
        entry.AppendExpressions(ArrayList<Expression>([local, builder.CreateStore(initial, captured, entry)]))
        let closureTy = ctx.GetFuncTy(ArrayList<Type>(), valueTy)
        let closure = builder.CreateLambda(closureTy, closureTy, entry, identifier: "_CN13modal_capture7captureEL_E")
        let closureBody = builder.CreateBlockGroup(fn)
        closure.InitBody(closureBody)
        let closureEntry = builder.CreateBlock(closureBody)
        closureBody.SetEntryBlock(closureEntry)
        let closureSlot = builder.CreateAllocate(ctx.GetRefTy(valueTy), valueTy, closureEntry)
        closure.SetReturnValue(closureSlot.GetResult().getOrThrow())
        let read = builder.CreateLoad(valueTy, captured, closureEntry)
        closureEntry.AppendExpressions(ArrayList<Expression>([closureSlot, read,
            builder.CreateStore(read.GetResult().getOrThrow(), closure.GetReturnValue().getOrThrow(), closureEntry),
            builder.CreateExit(None, closureEntry)]))
        // A stored closure escapes, so the capture survives LambdaInline and must be boxed.
        let sink = builder.CreateGlobalVar(ctx.GetRefTy(closureTy), "savedClosure")
        entry.AppendExpressions(ArrayList<Expression>([closure,
            builder.CreateStore(closure.GetResult().getOrThrow(), sink, entry),
            builder.CreateStore(updated, captured, entry), builder.CreateExit(None, entry)]))
        arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1)
        ArenaClosureConversion.RunOnPackage(arena)
    }


}

@Test
class ArenaModalClosureBoxTest {
    private func BoxMode(f: ModalCaptureFixture): UInt8 {
        let arena = f.arena
        let fn = f.fn
        let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
        let boxes = ArrayList<ChirTypeId>()
        for (id in 0..body.ExprCount() where !body.IsDeleted(id) && ArenaKind(body, id) == ExprKind.ALLOCATE) {
            let ty = UInt32(body.WordAt(body.Payload(id), 0))
            let row = arena.typeArena.ReadType(ty)
            if (row.defId == ARENA_INVALID_ID) { continue }
            let def = arena.typeArena.ReadDefinition(row.defId)
            if (!ArenaSymbolName(arena.typeArena, def.sourceName).startsWith("$Captured_")) { continue }
            let result = body.ReadExpr(id).result
            @Expect(arena.typeArena.TypeArgument(body.ReadValue(result).typeId, 0), ty)
            @Expect(arena.typeArena.ReadType(def.typeId).modal, 0u8)
            boxes.add(ty)
        }
        @Assert(boxes.size, 1)
        body.Freeze(verify: true)
        return arena.typeArena.ReadType(boxes[0]).modal
    }
    @TestCase
    func captureBoxFollowsLocalityOfNonCopyableValue(): Unit {
        for (mode in [CHIRMode.NONE, CHIRMode.MUST, CHIRMode.MAYBE]) {
            @Expect(BoxMode(ModalCaptureFixture(false, ModalInfo(mode))), UInt8(ModalInfo(mode).HashIndex()))
        }
    }

    @TestCase
    func copyableModalCaptureOpensNoRegion(): Unit {
        @Expect(BoxMode(ModalCaptureFixture(true, ModalInfo(CHIRMode.MAYBE))), 0u8)
    }

    @TestCase
    func withModalInternsAndRestoresIdentity(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let owner = builder.CreateClass(DebugLocation(), "Holder", "Holder", "modal_capture", true, false)
        let clsTy = ctx.GetClassTy(owner, ArrayList<Type>())
        owner.SetType(clsTy)
        let must = builder.WithModal(clsTy, ModalInfo(CHIRMode.MUST))
        @Expect(refEq(must, builder.WithModal(clsTy, ModalInfo(CHIRMode.MUST))), true)
        @Expect(refEq(must, clsTy), false)
        @Expect(refEq(builder.WithModal(must, ModalInfo()), clsTy), true)
        @Expect(clsTy.Hash() == must.Hash(), false)
        // Ref wrappers are looked through and kept.
        let refMust = (builder.WithModal(ctx.GetRefTy(clsTy), ModalInfo(CHIRMode.MUST)) as RefType).getOrThrow()
        @Expect(refEq(refMust.GetBaseType(), must), true)
        let maybeInt = builder.WithModal(ctx.GetInt64Ty(), ModalInfo(CHIRMode.MAYBE))
        @Expect(maybeInt.ToString(), "Int64 @local?")
        @Expect(maybeInt.IsLocalRegion(), false)
        @Expect(refEq(builder.WithModal(maybeInt, ModalInfo()), ctx.GetInt64Ty()), true)
    }

    @TestCase
    func translateResolvedModeFromAstType(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let chirType = CHIRType(builder, CHIRTypeCache())
        let astInt = AstPrimitiveTy(AstTypeKind.TYPE_INT64)
        @Expect(refEq(chirType.TranslateType(astInt, ASTMode.NOT), builder.context.GetInt64Ty()), true)
        @Expect(chirType.TranslateType(astInt, ASTMode.FULL).GetModalInfo() == ModalInfo(CHIRMode.MUST), true)
        @Expect(chirType.TranslateType(astInt, ASTMode.HALF).GetModalInfo() == ModalInfo(CHIRMode.MAYBE), true)
        // The unmoded translation is unchanged by a moded request.
        @Expect(refEq(chirType.TranslateType(astInt), builder.context.GetInt64Ty()), true)
    }
}

private class CapturedReturnFixture {
    let builder = CHIRBuilder(CHIRContext())
    let pkg: Package
    let fn: Function
    let captured: LocalVar
    let updated: Parameter
    let normal = ArrayList<Block>()
    let arena: ChirArenaPackage
    let body: ChirFuncArena
    let exceptionalId: BlockId
    let capturedId: ValId
    let exceptional: Block

    init(captureReturn: Bool, debug: Bool) {
        let ctx = builder.context
        pkg = builder.CreatePackage("captured_receiver")
        let owner = builder.CreateClass(DebugLocation(), "Receiver", "Receiver", "captured_receiver", true, false)
        let clsTy = ctx.GetClassTy(owner, ArrayList<Type>())
        owner.SetType(clsTy)
        let refTy = ctx.GetRefTy(clsTy)
        fn = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>([refTy, refTy, ctx.GetBoolTy(),
            ctx.GetBoolTy()]), refTy), "Receiver.init", srcCodeIdentifier: "init", packageName: "captured_receiver")
        fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        owner.AddMethod(fn)
        pkg.SetPackageInitFunc(fn)
        pkg.SetPackageLiteralInitFunc(fn)
        let initial = builder.CreateParameter(refTy, DebugLocation(), fn)
        updated = builder.CreateParameter(refTy, DebugLocation(), fn)
        let first = builder.CreateParameter(ctx.GetBoolTy(), DebugLocation(), fn)
        let second = builder.CreateParameter(ctx.GetBoolTy(), DebugLocation(), fn)
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let slot = builder.CreateAllocate(ctx.GetRefTy(refTy), refTy, entry)
        fn.SetReturnValue(slot.GetResult().getOrThrow())
        entry.AppendExpressions(ArrayList<Expression>([slot,
            builder.CreateStore(initial, fn.GetReturnValue().getOrThrow(), entry)]))
        if (captureReturn) {
            captured = fn.GetReturnValue().getOrThrow()
        } else {
            let local = builder.CreateAllocate(ctx.GetRefTy(refTy), refTy, entry)
            captured = local.GetResult().getOrThrow()
            entry.AppendExpressions(ArrayList<Expression>([local, builder.CreateStore(initial, captured, entry)]))
        }
        // A stored closure escapes: LambdaInline cannot erase the capture.
        let closureTy = ctx.GetFuncTy(ArrayList<Type>(), refTy)
        let closure = builder.CreateLambda(closureTy, closureTy, entry,
            identifier: "_CN17captured_receiver15captureReceiverEL_E")
        let closureBody = builder.CreateBlockGroup(fn)
        closure.InitBody(closureBody)
        let closureEntry = builder.CreateBlock(closureBody)
        closureBody.SetEntryBlock(closureEntry)
        let closureSlot = builder.CreateAllocate(ctx.GetRefTy(refTy), refTy, closureEntry)
        closure.SetReturnValue(closureSlot.GetResult().getOrThrow())
        let read = builder.CreateLoad(refTy, captured, closureEntry)
        closureEntry.AppendExpressions(ArrayList<Expression>([closureSlot, read,
            builder.CreateStore(read.GetResult().getOrThrow(), closure.GetReturnValue().getOrThrow(), closureEntry),
            builder.CreateExit(None, closureEntry)]))
        let sink = builder.CreateGlobalVar(ctx.GetRefTy(closureTy), "savedClosure")
        entry.AppendExpressions(ArrayList<Expression>([closure,
            builder.CreateStore(closure.GetResult().getOrThrow(), sink, entry)]))
        let choose = builder.CreateBlock(body)
        normal.add(builder.CreateBlock(body))
        normal.add(builder.CreateBlock(body))
        exceptional = builder.CreateBlock(body)
        entry.AppendExpression(builder.CreateBranch(first, normal[0], choose, entry))
        choose.AppendExpression(builder.CreateBranch(second, normal[1], exceptional, choose))
        for (block in normal) {
            block.AppendExpressions(ArrayList<Expression>([builder.CreateStore(updated, captured, block),
                builder.CreateExit(None, block)]))
        }
        exceptional.AppendExpression(builder.CreateRaiseException(initial, exceptional))
        let opts = GlobalOptions()
        opts.enableCompileDebug = debug
        arena = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1)
        let (imported, values, _) = ChirArenaImporter.ImportForMaterialization(fn, arena.typeArena, pkg: Some(arena))
        this.body = imported
        exceptionalId = imported.ReadValue(imported.ValueIdAt(UInt32(FindInput(values, exceptional)))).meta
        capturedId = imported.ValueIdAt(UInt32(FindInput(values, captured)))
        arena.SetBody(imported.FunctionId(), imported)
        ArenaClosureConversion.RunOnPackage(arena, opts: opts)
    }
    private static func FindInput(values: Array<Value>, value: Value): Int64 {
        for (i in 0..values.size) {
            if (refEq(values[i], value)) { return i }
        }
        throw IllegalStateException("missing input value")
    }
}

@Test
class ArenaCapturedConstructorReturnTest {
    private func CheckReturn(body: ChirFuncArena): Unit {
        let group = body.ReadGroup(body.RootGroup())
        let slot = group.returnValue
        @Expect(ArenaKind(body, body.ReadValue(slot).defExpr), ExprKind.ALLOCATE)
        let updated = body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), 1)
        var exits = 0i64
        var writes = 0i64
        for (block in 0..body.BlockCount()) {
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.EXIT) { continue }
            exits++
            let copy = body.ReadLink(term).prev
            @Assert(ArenaKind(body, copy), ExprKind.STORE)
            @Expect(body.Operand(copy, 1), slot)
            let load = body.ReadValue(body.Operand(copy, 0)).defExpr
            @Assert(ArenaKind(body, load), ExprKind.LOAD)
            let field = body.ReadValue(body.Operand(load, 0)).defExpr
            @Assert(ArenaKind(body, field), ExprKind.GET_ELEMENT_REF)
            var expr = body.ReadBlock(block).firstExpr
            while (expr != term) {
                if (ArenaKind(body, expr) == ExprKind.STORE_ELEMENT_REF && body.Operand(expr, 0) == updated) {
                    @Expect(body.Operand(expr, 1), body.Operand(field, 0))
                    writes++
                }
                expr = body.ReadLink(expr).next
            }
        }
        @Expect(exits, 2)
        @Expect(writes, 2)
        body.Freeze(verify: true)
    }

    @TestCase
    func escapedReceiverPreservesBothNormalExitsAndException(): Unit {
        let fixture = CapturedReturnFixture(true, false)
        CheckReturn(fixture.body)
        let handler = fixture.body.ReadBlock(fixture.exceptionalId)
        @Expect(handler.exprCount, 1u32)
        @Expect(ArenaKind(fixture.body, handler.lastExpr), ExprKind.RAISE_EXCEPTION)
    }

    @TestCase
    func debugBoxAndSerializationPreserveReturnedReceiver(): Unit {
        let fixture = CapturedReturnFixture(true, true)
        CheckReturn(fixture.body)
        try (bytes = ChirArenaSerializer.Serialize(fixture.arena.ToWirePackage())) {
            let wire = ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
            let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
            CheckReturn(pkg.GetBody(wire.initFunc).getOrThrow())
        }
    }

    @TestCase
    func ordinaryMutableCaptureStillEliminatesItsOldAllocation(): Unit {
        let fixture = CapturedReturnFixture(false, false)
        let body = fixture.body
        @Expect(body.ReadValue(fixture.capturedId).defExpr, ARENA_INVALID_ID)
        let group = body.ReadGroup(body.RootGroup())
        let slot = group.returnValue
        let initial = body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), 0)
        @Expect(ArenaKind(body, body.ReadValue(slot).defExpr), ExprKind.ALLOCATE)
        @Expect(body.ReadValue(slot).userLen, 1u32)
        @Expect(body.Operand(body.User(slot, 0), 0), initial)
        @Expect(body.ReadBlock(fixture.exceptionalId).exprCount, 1u32)
        body.Freeze(verify: true)
    }
}
