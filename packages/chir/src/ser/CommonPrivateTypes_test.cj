package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CommonPrivateTypesTest {
    private func CheckDispatch(kind: ExprKind): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("dispatch")
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int]), int)
        let method = builder.CreateFunction(signature, "method")
        let owner = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()), "owner")
        let group = builder.CreateBlockGroup(owner)
        owner.InitBody(group)
        let block = builder.CreateBlock(group)
        let success = builder.CreateBlock(group)
        let failure = builder.CreateBlock(group)
        success.AppendExpression(builder.CreateExit(None, success))
        failure.AppendExpression(builder.CreateExit(None, failure))
        let allocate = builder.CreateAllocate(context.GetRefTy(int), int, block)
        block.AppendExpression(allocate)
        let object = builder.CreateConstant(int, IntLiteral(1), block)
        block.AppendExpression(object)
        let receiver = if (kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) {
            let rtti = builder.CreateGetRTTIStatic(context.GetUnitTy(), int, block)
            block.AppendExpression(rtti)
            rtti.GetResult().getOrThrow()
        } else { object.GetResult().getOrThrow() }
        let call = InvokeCallContext(method, receiver,
            FuncCallContext(instTypeArgs: ArrayList<Type>([int]), thisType: Some(int)))
        let expr: Expression = match (kind) {
            case ExprKind.INVOKE => builder.CreateInvoke(int, call, block)
            case ExprKind.INVOKESTATIC => builder.CreateInvokeStatic(int, call, block)
            case ExprKind.TRY_INVOKE => builder.CreateTryInvoke(int, call, success, failure, block)
            case _ => builder.CreateTryInvokeStatic(int, call, success, failure, block)
        }
        block.AppendExpression(expr)
        if (!expr.IsTerminator()) { block.AppendExpression(builder.CreateExit(None, block)) }

        let pkg = ChirArenaPackage.BuildFromLegacyPackage(cold)
        let types = pkg.typeArena
        let intId = types.ImportType(int)
        let boolId = types.ImportType(context.GetBoolTy())
        let ownerId = pkg.FindFunctionId(owner).getOrThrow()
        let methodId = types.ImportFunctionDecl(method)
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        mapping[intId] = boolId
        ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([ownerId]), mapping)

        let body = pkg.GetBody(ownerId).getOrThrow()
        @Expect(body.WordAt(body.Payload(0), 0), UInt64(boolId))
        @Expect(types.TypeArgument(body.ReadValue(body.ReadExpr(0).result).typeId, 0), boolId)
        let dispatches = ArrayList<ExprId>()
        for (id in 0..body.ExprCount() where ArenaKind(body, id) == kind) { dispatches.add(id) }
        @Assert(dispatches.size, 1)
        let dispatch = dispatches[0]
        let target = body.ReadValue(body.Operand(dispatch, 0))
        @Expect(target.meta, methodId)
        let calleeSig = types.ReadFunction(methodId).signature
        @Expect(types.TypeArgument(calleeSig, 0), intId)
        @Expect(types.TypeArgument(calleeSig, 1), intId)
        @Expect(types.TypeArgument(target.typeId, 0), intId)
        @Expect(types.TypeArgument(target.typeId, 1), intId)
        let payload = body.Payload(dispatch)
        @Expect(UInt32(body.WordAt(payload, 1)), boolId)
        @Expect(body.IdAt(ArenaSpan.Unpack(body.WordAt(payload, 0)), 0), boolId)
        @Expect(body.ReadValue(body.ReadExpr(dispatch).result).typeId, boolId)
    }

    @TestCase func invoke(): Unit { CheckDispatch(ExprKind.INVOKE) }
    @TestCase func invokeStatic(): Unit { CheckDispatch(ExprKind.INVOKESTATIC) }
    @TestCase func tryInvoke(): Unit { CheckDispatch(ExprKind.TRY_INVOKE) }
    @TestCase func tryInvokeStatic(): Unit { CheckDispatch(ExprKind.TRY_INVOKESTATIC) }

    @TestCase
    func functionAndParameterTypes(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let cold = builder.CreatePackage("signature")
        let int = context.GetInt64Ty()
        let signature = context.GetFuncTy(ArrayList<Type>([int]), int)
        let generic = context.GetGenericTy("T")
        let replacement = context.GetGenericTy("U")
        let fn = builder.CreateFunction(signature, "function", genericTypeParams: ArrayList<GenericType>([generic]))
        fn.SetOverrideSrcFuncType(signature)
        builder.CreateParameter(int, INVALID_LOCATION, fn)
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let block = builder.CreateBlock(group)
        block.AppendExpression(builder.CreateExit(None, block))

        let pkg = ChirArenaPackage.BuildFromLegacyPackage(cold)
        let types = pkg.typeArena
        let boolId = types.ImportType(context.GetBoolTy())
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        mapping[types.ImportType(int)] = boolId
        mapping[types.ImportType(generic)] = types.ImportType(replacement)
        let id = pkg.FindFunctionId(fn).getOrThrow()
        ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([id]), mapping)
        let row = types.ReadFunction(id)
        @Expect(types.TypeArgument(row.signature, 0), boolId)
        @Expect(types.TypeArgument(row.signature, 1), boolId)
        @Expect(types.TypeArgument(row.sourceSignature, 0), boolId)
        @Expect(types.TypeArgument(row.sourceSignature, 1), boolId)
        let mapped = types.DeclarationIdAt(row.genericParams, 0)
        @Expect(types.ReadString(types.ReadType(mapped).nameId), "U")
        let body = pkg.GetBody(id).getOrThrow()
        let param = ArenaOptParameters(body, body.ReadGroup(body.RootGroup()))[0]
        @Expect(body.ReadValue(param).typeId, boolId)
    }
}
