package cjcj::chir.translate

import cjcj::chir.*
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::ast.{Attribute as AstAttribute, CreateRefType, ExtendDecl as AstExtendDecl, Generic, GenericParamDecl,
    GenericsTy, SrcIdentifier}
import cjcj::option.GlobalOptions
import std.collection.*
import std.fs.{Directory, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CommonChirArenaTest {
    private func WriteCommonPart(path: String, extra: Bool): Unit {
        let context = CHIRContext()
        let b = CHIRBuilder(context)
        let pkg = b.CreatePackage("common")
        let generic = context.GetGenericTy("common.T", "T")
        let ref = context.GetRefTy(generic)
        let sig = context.GetFuncTy(ArrayList<Type>([ref]), context.GetUnitTy())
        let record = b.CreateStructDef("common", "Record")
        record.SetType(context.GetStructTy(record, ArrayList<Type>()))
        record.AddInstanceVar(MemberVarInfo("member", context.GetInt64Ty()))
        pkg.AddStruct(record)
        b.CreateGlobalVar(context.GetRefTy(context.GetInt64Ty()), "state")
        let make = { name: String, callee: Option<Function> =>
            let genericParams = ArrayList<GenericType>([generic])
            let local = context.GetGenericTy("common." + name + ".Local", "Local")
            local.SetUpperBounds(ArrayList<Type>([generic]))
            genericParams.add(local)
            let fn = b.CreateFunction(sig, name, genericTypeParams: genericParams)
            fn.SetFuncKind(FuncKind.LAMBDA)
            fn.SetOriginalLambdaInfo(FuncSigInfo(sig, funcName: name, genericTypeParams: genericParams))
            let group = FixtureGroup(b, fn)
            let block = group.Block()
            group.SetEntryBlock(block)
            let param = b.CreateParameter(ref, INVALID_LOCATION, fn)
            block.Allocate(ref, generic)
            if (let Some(shared) <- callee) {
                let args = ArrayList<Type>([generic])
                let call = FixtureCall(args: ArrayList<FixtureOperand>([param]), instTypeArgs: args, thisType: Some(ref))
                block.Apply(context.GetUnitTy(), shared, call)
                block.Constant(ref, NullLiteral())
                block.GetInstantiateValue(sig, shared, args)
                block.Intrinsic(context.GetInt64Ty(), FixtureIntrinsic(kind: IntrinsicKind.SIZE_OF, instTypeArgs: args))
                let lambdaBody = FixtureGroup(b, fn)
                block.Lambda(lambdaBody, sig, sig, genericTypeParams: ArrayList<GenericType>([generic]))
                lambdaBody.ParameterOf(ref, INVALID_LOCATION)
                let lambdaEntry = lambdaBody.Block()
                lambdaBody.SetEntryBlock(lambdaEntry)
                lambdaEntry.Exit()

                let failure = b.CreateClassDef(pkg.GetName(), "Failure")
                failure.AddGenericTypeParam(generic)
                failure.EnableAttr(Attribute.GENERIC)
                let failureType = context.GetClassTy(failure, args)
                failure.SetType(failureType)
                pkg.AddClass(failure)
                let normal = group.Block()
                let handler = group.Block()
                handler.SetExceptions(ArrayList<ClassType>([failureType]))
                block.TryInvoke(context.GetUnitTy(), FixtureDispatch(shared, param, FixtureCall(instTypeArgs: args, thisType: Some(ref))), normal, handler)
                normal.Exit()
                handler.Exit()
            } else {
                block.Exit()
            }
            fn
        }
        let first = make("shared", None)
        let initFn = if (extra) { make("second", Some(first)) } else { first }
        pkg.SetPackageInitFunc(initFn)
        pkg.SetPackageLiteralInitFunc(first)
        ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(pkg)), path)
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
        let (source, cold, context) = common.Arena()
        let builder = CHIRBuilder(context)
        let old = context.GetGenericTy("common.T", "T")
        let sourceExtend = builder.CreateExtend(INVALID_LOCATION, "common_extend", cold.GetName(), false,
            ArrayList<GenericType>([old]))
        sourceExtend.EnableAttr(Attribute.COMMON)
        sourceExtend.SetExtendedType(context.GetInt64Ty())
        let oldMethod = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()), "oldMethod")
        sourceExtend.AddMethod(oldMethod)
        sourceExtend.AddStaticMemberVar(builder.CreateGlobalVar(context.GetRefTy(context.GetInt64Ty()), "oldGlobal"))
        let mergedExtend = builder.CreateExtend(INVALID_LOCATION, "specific_extend", cold.GetName(), false,
            ArrayList<GenericType>())
        mergedExtend.SetExtendedType(context.GetInt64Ty())

        let sig = context.GetFuncTy(ArrayList<Type>([old]), context.GetUnitTy())
        let retained = builder.CreateFunction(sig, "retained", genericTypeParams: ArrayList<GenericType>([old]))
        mergedExtend.AddMethod(retained)
        retained.EnableAttr(Attribute.IMPORTED)
        retained.SetFuncKind(FuncKind.LAMBDA)
        retained.SetOriginalLambdaInfo(FuncSigInfo(sig, funcName: "retained",
            genericTypeParams: ArrayList<GenericType>([old])))
        builder.CreateParameter(old, INVALID_LOCATION, retained)
        let group = FixtureGroup(builder, retained)
        let block = group.Block()
        block.Allocate(context.GetRefTy(old), old)
        block.Exit()
        source.typeArena.ImportPackageDecls(cold, distinctDefinitions: true)
        let body = cold.fixtureBodies[retained.nodeId].Build(retained, source.typeArena)
        source.AddFunctionBody(body.FunctionId(), body)
        CaptureArenaDeclarationMetadata(source, cold)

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
            let target = CHIRBuilder(CHIRContext())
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
            let declarations = ChirArenaDeserializer.ProjectPluginDeclarations(result, target)
            let types = result.typeArena
            let retainedShell = declarations.TryGetGlobalFunc("@retained").getOrThrow()
            let id = result.FindFunctionId(retainedShell).getOrThrow()
            @Expect(result.HasBody(id))
            @Expect(result.srcCodeImportedFuncs.size, 1)
            @Expect(result.srcCodeImportedFuncs[0], id)
            @Expect(!retainedShell.hasPendingBody)
            @Expect(declarations.GetExtends().size, 1)
            let secondBody = declarations.TryGetGlobalFunc("@second_only").flatMap({ fn =>
                result.FindFunctionId(fn).flatMap({ fnId => result.GetBody(fnId) })
            })
            @Expect(secondBody.isSome())
            @Expect(ArenaASTBody(result, "specific_only").ExprCount() > 0)
            let kept = result.GetBody(id).getOrThrow()
            let binder = UInt32(kept.WordAt(kept.Payload(0), 0))
            @Expect(types.ReadString(types.ReadType(binder).nameId), "specific.T")
            @Expect(types.TypeArgument(types.ReadFunction(id).signature, 0), binder)
            @Expect(retainedShell.GetGenericTypeParams()[0].GetIdentifier(), "specific.T")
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
}
