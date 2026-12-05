package cjcj::chir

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
            let group = b.CreateBlockGroup(fn)
            fn.InitBody(group)
            let block = b.CreateBlock(group)
            group.SetEntryBlock(block)
            let param = b.CreateParameter(ref, INVALID_LOCATION, fn)
            block.AppendExpression(b.CreateAllocate(ref, generic, block))
            if (let Some(shared) <- callee) {
                let args = ArrayList<Type>([generic])
                let call = FuncCallContext(args: ArrayList<Value>([param]), instTypeArgs: args, thisType: Some(ref))
                block.AppendExpression(b.CreateApply(context.GetUnitTy(), shared, call, block))
                block.AppendExpression(b.CreateConstant(ref, NullLiteral(), block))
                block.AppendExpression(b.CreateGetInstantiateValue(sig, shared, args, block))
                block.AppendExpression(b.CreateIntrinsic(context.GetInt64Ty(),
                    IntrisicCallContext(kind: IntrinsicKind.SIZE_OF, instTypeArgs: args), block))
                let lambda = b.CreateLambda(sig, sig, block, genericTypeParams: ArrayList<GenericType>([generic]))
                let lambdaBody = b.CreateBlockGroup(fn)
                lambda.InitBody(lambdaBody)
                b.CreateParameter(ref, INVALID_LOCATION, lambda)
                let lambdaEntry = b.CreateBlock(lambdaBody)
                lambdaBody.SetEntryBlock(lambdaEntry)
                lambdaEntry.AppendExpression(b.CreateExit(None, lambdaEntry))
                block.AppendExpression(lambda)

                let failure = b.CreateClassDef(pkg.GetName(), "Failure")
                failure.AddGenericTypeParam(generic)
                failure.EnableAttr(Attribute.GENERIC)
                let failureType = context.GetClassTy(failure, args)
                failure.SetType(failureType)
                pkg.AddClass(failure)
                let normal = b.CreateBlock(group)
                let handler = b.CreateBlock(group)
                handler.SetExceptions(ArrayList<ClassType>([failureType]))
                block.AppendExpression(b.CreateTryInvoke(context.GetUnitTy(),
                    InvokeCallContext(shared, param, FuncCallContext(instTypeArgs: args, thisType: Some(ref))),
                    normal, handler, block))
                normal.AppendExpression(b.CreateExit(None, normal))
                handler.AppendExpression(b.CreateExit(None, handler))
            } else {
                block.AppendExpression(b.CreateExit(None, block))
            }
            fn
        }
        let first = make("shared", None)
        let initFn = if (extra) { make("second", Some(first)) } else { first }
        pkg.SetPackageInitFunc(initFn)
        pkg.SetPackageLiteralInitFunc(first)
        ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(BuildArenaPhase5BPackage(pkg)), path)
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
