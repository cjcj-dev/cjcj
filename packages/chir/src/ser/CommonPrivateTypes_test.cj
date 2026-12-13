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
        let group = FixtureGroup(builder, owner)
        let block = group.Block()
        let success = group.Block()
        let failure = group.Block()
        success.Exit()
        failure.Exit()
        let allocate = block.Allocate(context.GetRefTy(int), int)
        let object = block.Constant(int, IntLiteral(1))
        let receiver = if (kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) {
            let rtti = block.GetRTTIStatic(context.GetUnitTy(), int)
            rtti
        } else { object }
        let call = FixtureDispatch(method, receiver,
            FixtureCall(instTypeArgs: ArrayList<Type>([int]), thisType: Some(int)))
        let expr: FixtureInst = match (kind) {
            case ExprKind.INVOKE => block.Invoke(int, call)
            case ExprKind.INVOKESTATIC => block.InvokeStatic(int, call)
            case ExprKind.TRY_INVOKE => block.TryInvoke(int, call, success, failure)
            case _ => block.TryInvokeStatic(int, call, success, failure)
        }
        if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC) { block.Exit() }

        let pkg = FixturePackage(cold, freeze: true, metadata: false)
        let types = pkg.typeArena
        let intId = types.ImportType(int)
        let boolId = types.ImportType(context.GetBoolTy())
        let ownerId = pkg.FindFunctionId(owner).getOrThrow()
        let methodId = types.ImportFunctionDecl(method)
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        mapping[intId] = boolId
        ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([ownerId]), mapping)

        let body = pkg.GetBody(ownerId).getOrThrow()
        @Expect(body.WordAt(body.Payload(allocate.id), 0), UInt64(boolId))
        @Expect(types.TypeArgument(body.ReadValue(body.ReadExpr(allocate.id).result).typeId, 0), boolId)
        let dispatches = ArrayList<ExprId>()
        for (id in 0..body.ExprCount() where ArenaKind(body, id) == kind) { dispatches.add(id) }
        @Assert(dispatches.size, 1)
        let dispatch = dispatches[0]
        @Expect(dispatch, expr.id)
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
        let group = FixtureGroup(builder, fn)
        let block = group.Block()
        block.Exit()

        let pkg = FixturePackage(cold, freeze: true, metadata: false)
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
