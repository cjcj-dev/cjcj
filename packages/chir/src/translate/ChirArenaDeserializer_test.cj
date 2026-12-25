package cjcj::chir.translate

import cjcj::chir.*
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::ast.{Attribute as AstAttribute, Block, CreateRefExpr, CreateRefType, ExtendDecl as AstExtendDecl,
    FuncBody, FuncDecl, FuncParam, FuncParamList, FuncTy, Generic, GenericParamDecl, GenericsTy, ReturnExpr,
    SrcIdentifier, TypeKind as AstTypeKind, PrimitiveTy}
import cjcj::option.GlobalOptions
import std.collection.*
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CommonChirArenaTest {
    private func MarkLambda(f: TranslationFixture, id: FuncId, name: String): Unit {
        var row = f.types.ReadFunction(id)
        row.kind = UInt8(FuncKindIndex(FuncKind.LAMBDA))
        f.types.SetFunction(id, row)
        var extra = WireDeclExtra()
        extra.originalSig = row.signature
        extra.originalName = f.types.InternString(name)
        extra.originalGenerics = row.genericParams
        f.pkg.wireMetadata.funcs[id] = extra
    }

    private func WriteCommonPart(path: String, extra: Bool): Unit {
        let f = TranslationFixture("common")
        let types = f.types
        let generic = types.InternGenericType("common.T", "T")
        let ref = types.GetRefTy(generic)
        let unit = types.GetUnitTy()
        let sig = types.GetFuncTy([ref], unit)
        let record = f.Nominal(CustomDefKind.TYPE_STRUCT, "Record")
        var member = ArenaMemberSlot()
        member.name = types.InternString("member")
        member.typeId = types.GetInt64Ty()
        member.owner = record
        var def = types.ReadDefinition(record)
        def.members = types.StoreDeclarationIds([types.AddMember(member)])
        types.SetDefinition(record, def)
        f.Global("state")
        let make = { name: String, callee: Option<FuncId> =>
            let local = types.InternGenericType("common." + name + ".Local", "Local")
            types.SetGenericBounds(local, [generic])
            let fn = f.Declare(name, sig, generics: [generic, local])
            MarkLambda(f, fn, name)
            f.Emit(fn, { emit, group, block =>
                let param = emit.CreateParameter(ref, INVALID_LOCATION, group)
                emit.CreateAllocate(ref, generic, block)
                if (let Some(shared) <- callee) {
                    let target = IrVal(emit.body.CreateValue(ARENA_FUNCTION, sig, meta: shared), sig)
                    let call = ArenaCallContext(args: [param], instTypeArgs: [generic], thisType: Some(ref))
                    emit.CreateApply(unit, target, call, block)
                    emit.CreateNullConstant(ref, block)
                    emit.CreateGetInstantiateValue(sig, target, [generic], block)
                    emit.CreateIntrinsic(types.GetInt64Ty(), IntrinsicKind.SIZE_OF, [], [generic], block)
                    let nested = emit.CreateBlockGroup()
                    emit.CreateLambda(sig, sig, nested, block, generics: [generic])
                    emit.CreateParameter(ref, INVALID_LOCATION, nested)
                    let lambdaEntry = emit.CreateBlock(nested)
                    emit.body.SetGroupEntry(nested, lambdaEntry)
                    emit.CreateExit(None, lambdaEntry)

                    let failure = f.Nominal(CustomDefKind.TYPE_CLASS, "Failure", params: [generic],
                        attrs: ArenaAttr(Attribute.GENERIC))
                    let normal = emit.CreateBlock(group)
                    let handler = emit.CreateBlock(group)
                    emit.body.SetCatchTypes(handler, [types.ReadDefinition(failure).typeId])
                    let dispatch = ArenaInvokeContext(target, param,
                        ArenaCallContext(instTypeArgs: [generic], thisType: Some(ref)))
                    emit.CreateTryInvoke(unit, dispatch, normal, handler, block)
                    emit.CreateExit(None, normal)
                    emit.CreateExit(None, handler)
                } else {
                    emit.CreateExit(None, block)
                }
            })
            fn
        }
        let first = make("shared", None)
        let initFn = if (extra) { make("second", Some(first)) } else { first }
        types.SetPackageInitFuncIds(initFn, first)
        ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(f.pkg), path)
    }

    private func GenericExtend(f: ArenaASTFixture, name: String, binder: String): AstExtendDecl {
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier("T")
        param.mangledName = binder
        param.SetTy(GenericsTy("T", param))
        let generic = Generic()
        generic.typeParameters.add(param)
        let decl = AstExtendDecl()
        decl.generic = generic
        decl.EnableAttr(AstAttribute.GENERIC)
        let extended = CreateRefType("Int64")
        extended.SetTy(f.intTy)
        decl.extendedType = extended
        decl.SetTy(f.intTy)
        f.Publish(decl, name)
        return decl
    }

    @TestCase
    func specificLoweringRetainsCommonBodiesWithSpecificGenericTypes(): Unit {
        let common = ArenaASTFixture()
        let (source, _, _) = common.Arena()
        let arena = source.typeArena
        let f = TranslationFixture(source)
        let old = arena.InternGenericType("common.T", "T")
        let sourceExtend = f.Nominal(CustomDefKind.TYPE_EXTEND, "common_extend", params: [old],
            attrs: ArenaAttr(Attribute.COMMON))
        f.Declare("oldMethod", arena.GetFuncTy([], arena.GetUnitTy()), owner: sourceExtend)
        f.Global("oldGlobal", owner: sourceExtend)
        let mergedExtend = f.Nominal(CustomDefKind.TYPE_EXTEND, "specific_extend")
        let sig = arena.GetFuncTy([old], arena.GetUnitTy())
        let retained = f.Declare("retained", sig, owner: mergedExtend, generics: [old],
            attrs: ArenaAttr(Attribute.IMPORTED))
        source.srcCodeImportedFuncs.add(retained)
        MarkLambda(f, retained, "retained")
        f.Emit(retained, { emit, group, block =>
            emit.CreateParameter(old, INVALID_LOCATION, group)
            emit.CreateAllocate(arena.GetRefTy(old), old, block)
            emit.CreateExit(None, block)
        })

        let second = ArenaASTFixture()
        second.Add("second_only", [second.Integer(17)], second.intTy)
        let (other, _, _) = second.Arena()
        let specific = ArenaASTFixture()
        let commonDecl = GenericExtend(specific, "common_extend", "common.T")
        commonDecl.EnableAttr(AstAttribute.COMMON)
        commonDecl.EnableAttr(AstAttribute.FROM_COMMON_PART)
        let specificDecl = GenericExtend(specific, "specific_extend", "specific.T")
        specificDecl.EnableAttr(AstAttribute.SPECIFIC)
        commonDecl.specificImplementation = specificDecl
        specific.Add("specific_only", [specific.Integer(29)], specific.intTy)
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.commonPartChirs.add(root + "/common.chir")
            opts.commonPartChirs.add(root + "/other.chir")
            ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(source), opts.commonPartChirs[0])
            ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(other), opts.commonPartChirs[1])
            let lowerer = ArenaAST2CHIR(specific.sources, opts: opts)
            let result = lowerer.BuildArenaPackage(specific.ast)
            // The unused common extend has been removed. Its surviving members must
            // still have encodable owners in the live CR01 directory.
            try (bytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(result))) {
                let back = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
                let backTypes = back.typeArena
                let method = backTypes.ReadFunction(lowerer.deserializedFuncs["@oldMethod"])
                let global = backTypes.ReadGlobal(lowerer.deserializedGlobals["@oldGlobal"])
                @Expect(method.owner, ARENA_INVALID_ID)
                @Expect(global.owner, ARENA_INVALID_ID)
            }
            let types = result.typeArena
            let id = lowerer.deserializedFuncs["@retained"]
            @Expect(result.HasBody(id))
            @Expect(result.srcCodeImportedFuncs.size, 1)
            @Expect(result.srcCodeImportedFuncs[0], id)
            @Expect(types.ReadFunction(id).defined)
            let extends = result.definitions.filter({ def => types.ReadDefinition(def).extendedType != ARENA_INVALID_ID })
            @Assert(extends.size, 1)
            @Expect(types.ReadFunction(id).owner, extends[0])
            @Expect(result.HasBody(lowerer.deserializedFuncs["@second_only"]))
            @Expect(ArenaASTBody(result, "specific_only").ExprCount() > 0)
            let kept = result.GetBody(id).getOrThrow()
            let binder = UInt32(kept.WordAt(kept.Payload(0), 0))
            @Expect(types.ReadString(types.ReadType(binder).nameId), "specific.T")
            @Expect(types.TypeArgument(types.ReadFunction(id).signature, 0), binder)
            @Expect(types.DeclarationIdAt(types.ReadFunction(id).genericParams, 0), binder)
            let metadata = result.wireMetadata.funcs[id]
            @Expect(types.TypeArgument(metadata.originalSig, 0), types.TypeArgument(types.ReadFunction(id).signature, 0))
            ChirArenaVerifier.Verify(kept)
        } finally {
            removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func mergesCommonFilesAndConvertsOnlySelectedMethods(): Unit {
        let dir = Directory.createTemp(".").toString()
        let paths = ArrayList<String>([dir + "/first.chir", dir + "/second.chir"])
        try {
            WriteCommonPart(paths[0], false)
            WriteCommonPart(paths[1], true)
            let pkg = ChirArenaDeserializer.LoadCommonChirArena(paths)
            let types = pkg.typeArena
            @Assert(pkg.FunctionCount(), 2u32)
            @Assert(pkg.definitions.size, 2)
            @Assert(pkg.globals.size, 1)
            let record = types.ReadDefinition(pkg.definitions[0])
            @Expect(ArenaHasAttr((record.attrBits, record.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let member = types.ReadMember(types.DeclarationIdAt(record.members, 0))
            @Expect(ArenaHasAttr((member.attrBits, member.attrHigh), Attribute.DESERIALIZED))
            let global = types.ReadGlobal(pkg.globals[0])
            @Expect(ArenaHasAttr((global.attrBits, global.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let first = pkg.literalInit
            let second = pkg.initFunc
            @Assert(first != second)
            for (id in [first, second]) { ChirArenaVerifier.Verify(pkg.GetBody(id).getOrThrow()) }
            @Expect(types.ReadString(types.ReadFunction(second).name), "@second")
            let row = types.ReadFunction(first)
            @Expect(ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.PREVIOUSLY_DESERIALIZED))
            let old = types.DeclarationIdAt(row.genericParams, 0)
            var replacement = types.ReadType(old)
            replacement.nameId = types.strings.Intern("specific.T")
            replacement.binderId = types.ReserveBinder()
            let specific = types.InternType(replacement, [])
            let mapping = HashMap<ChirTypeId, ChirTypeId>()
            mapping[old] = specific
            ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([second]), mapping)
            let updated = types.ReadFunction(second)
            @Expect(types.DeclarationIdAt(updated.genericParams, 0), specific)
            @Expect(types.TypeArgument(types.TypeArgument(updated.signature, 0), 0), specific)
            let original = pkg.wireMetadata.funcs[second]
            @Expect(types.TypeArgument(types.TypeArgument(original.originalSig, 0), 0), specific)
            @Expect(types.DeclarationIdAt(original.originalGenerics, 0), specific)
            @Expect(types.ReadFunction(first).signature, row.signature)
            for (id in [first, second]) {
                let body = pkg.GetBody(id).getOrThrow()
                ChirArenaVerifier.Verify(body)
                let ty = if (id == first) { old } else { specific }
                let local = types.DeclarationIdAt(types.ReadFunction(id).genericParams, 1)
                @Expect(types.TypeAuxiliary(local, 0), ty)
                @Expect(body.WordAt(body.Payload(0), 0), UInt64(ty))
                @Expect(types.TypeArgument(body.ReadValue(body.ReadExpr(0).result).typeId, 0), ty)
                let param = ArenaOptParameters(body, body.ReadGroup(body.RootGroup()))[0]
                @Expect(types.TypeArgument(body.ReadValue(param).typeId, 0), ty)
            }
            let caller = pkg.GetBody(second).getOrThrow()
            let target = caller.ReadValue(caller.Operand(1, 0))
            @Expect(target.meta, first)
            @Expect(target.typeId, row.signature)
            for ((kind, argWord) in [(ExprKind.APPLY, 0u32), (ExprKind.TRY_INVOKE, 0u32),
                (ExprKind.INTRINSIC, 0u32), (ExprKind.GET_INSTANTIATE_VALUE, 0u32), (ExprKind.LAMBDA, 4u32)]) {
                let matches = ArrayList<ExprId>()
                for (id in 0..caller.ExprCount() where ArenaExprKind(caller.ReadExpr(id).kind) == kind) {
                    matches.add(id)
                }
                @Assert(matches.size, 1)
                let payload = caller.Payload(matches[0])
                let args = ArenaSpan.Unpack(caller.WordAt(payload, argWord))
                @Expect(caller.IdAt(args, 0), specific)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_INVOKE) {
                    @Expect(types.TypeArgument(UInt32(caller.WordAt(payload, 1)), 0), specific)
                } else if (kind == ExprKind.LAMBDA) {
                    let sig = UInt32(caller.WordAt(payload, 0))
                    @Expect(types.TypeArgument(types.TypeArgument(sig, 0), 0), specific)
                }
                if (kind == ExprKind.TRY_INVOKE) {
                    let dispatch = matches[0]
                    let handler = caller.Operand(dispatch, caller.FirstSuccessor(dispatch) + 1)
                    let catches = caller.CatchTypes(caller.ReadValue(handler).meta)
                    @Expect(types.TypeArgument(caller.IdAt(catches, 0), 0), specific)
                }
            }
            let literal = caller.ReadValue(caller.Operand(2, 0))
            @Expect(types.TypeArgument(literal.typeId, 0), specific)
            @Expect(types.ReadConstant(literal.meta).typeId, literal.typeId)
            // IDs and both bodies must survive another independent serialization.
            let wire = ArenaPhase5BWirePackage(pkg)
            try (bytes = ChirArenaSerializer.Serialize(wire)) {
                let back = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
                @Expect(back.FunctionCount(), 2u32)
                @Expect(back.initFunc != back.literalInit)
                for (id in [back.literalInit, back.initFunc]) { ChirArenaVerifier.Verify(back.GetBody(id).getOrThrow()) }
            }
            paths.add(dir + "/missing.chir")
            let rejected = try {
                ChirArenaDeserializer.LoadCommonChirArena(paths)
                false
            } catch (_: IllegalArgumentException) { true }
            @Expect(rejected)
        } finally {
            removeIfExists(dir, recursive: true)
        }
    }

    @TestCase
    func specificLoweringConvertsResetSpecificExtendMethodSignature(): Unit {
        let common = ArenaASTFixture()
        let (source, _, _) = common.Arena()
        let arena = source.typeArena
        let f = TranslationFixture(source)
        let old = arena.InternGenericType("common.T", "T")
        let _ = f.Nominal(CustomDefKind.TYPE_EXTEND, "common_extend", params: [old],
            attrs: ArenaAttr(Attribute.COMMON))
        let mergedExtend = f.Nominal(CustomDefKind.TYPE_EXTEND, "specific_extend")
        let sig = arena.GetFuncTy([arena.GetInt64Ty(), old], old)
        let overridden = f.Declare("overridden", sig, owner: mergedExtend,
            attrs: ArenaAttr(Attribute.COMMON) | ArenaAttr(Attribute.PUBLIC))
        f.Emit(overridden, { emit, group, block =>
            emit.CreateParameter(arena.GetInt64Ty(), INVALID_LOCATION, group)
            emit.CreateParameter(old, INVALID_LOCATION, group)
            emit.CreateExit(None, block)
        })

        let specific = ArenaASTFixture()
        let commonDecl = GenericExtend(specific, "common_extend", "common.T")
        commonDecl.EnableAttr(AstAttribute.COMMON)
        commonDecl.EnableAttr(AstAttribute.FROM_COMMON_PART)
        let specificDecl = GenericExtend(specific, "specific_extend", "specific.T")
        specificDecl.EnableAttr(AstAttribute.SPECIFIC)
        commonDecl.specificImplementation = specificDecl

        let specificT = specificDecl.generic.getOrThrow().typeParameters[0].GetTy().getOrThrow()
        let paramX = FuncParam()
        paramX.identifier = SrcIdentifier("x")
        paramX.SetTy(specificT)
        let paramList = FuncParamList()
        paramList.params.add(paramX)
        let retExpr = ReturnExpr()
        let refX = CreateRefExpr("x")
        refX.ref.target = paramX
        refX.SetTy(specificT)
        retExpr.expr = refX
        retExpr.SetTy(PrimitiveTy(AstTypeKind.TYPE_NOTHING))
        let bodyBlock = Block()
        bodyBlock.body.add(retExpr)
        bodyBlock.SetTy(specificT)
        let funcBody = FuncBody()
        funcBody.paramLists.add(paramList)
        funcBody.body = bodyBlock
        let funcTy = FuncTy([specificT], specificT)
        funcBody.SetTy(funcTy)
        let specificMethod = FuncDecl()
        specificMethod.identifier = SrcIdentifier("overridden")
        specificMethod.mangledName = "overridden"
        specificMethod.rawMangleName = "overridden"
        specificMethod.fullPackageName = "p"
        specificMethod.curFile = specific.file
        specificMethod.funcBody = funcBody
        specificMethod.SetTy(funcTy)
        specificMethod.outerDecl = specificDecl
        specificMethod.EnableAttr(AstAttribute.SPECIFIC)
        specificMethod.EnableAttr(AstAttribute.PUBLIC)
        specificMethod.EnableAttr(AstAttribute.IN_EXTEND)
        funcBody.funcDecl = specificMethod
        specificDecl.members.add(specificMethod)

        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.commonPartChirs.add(root + "/common.chir")
            ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(source), opts.commonPartChirs[0])
            let lowerer = ArenaAST2CHIR(specific.sources, opts: opts)
            let result = lowerer.BuildArenaPackage(specific.ast)
            let types = result.typeArena
            let id = lowerer.deserializedFuncs["@overridden"]
            let row = types.ReadFunction(id)
            @Expect(HasFunctionAttr(row, Attribute.DESERIALIZED), true)
            let param1 = types.TypeArgument(row.signature, 1)
            let retTy = types.TypeArgument(row.signature, 2)
            @Expect(types.ReadString(types.ReadType(param1).nameId), "specific.T")
            @Expect(types.ReadString(types.ReadType(retTy).nameId), "specific.T")
            ChirArenaVerifier.Verify(result.GetBody(id).getOrThrow())
        } finally {
            removeIfExists(root, recursive: true)
        }
    }
}
