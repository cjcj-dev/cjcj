package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CommonPrivateTypesTest {
    private func CheckDispatch(kind: ExprKind): Unit {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "dispatch")
        let intId = types.GetInt64Ty()
        let methodId = SerFunction(pkg, "method", types.GetFuncTy([intId], intId))
        let ownerId = SerFunction(pkg, "owner", types.GetFuncTy([], types.GetUnitTy()))
        let f = SerBody(pkg, ownerId)
        let allocate = f.b.DefExpr(f.b.CreateAllocate(types.GetRefTy(intId), intId, f.entry))
        let object = f.b.CreateIntConstant(intId, 1, f.entry)
        let expr = f.Dispatch(kind, methodId, object, inst: [intId])
        f.Finish().Freeze()
        let boolId = types.GetBoolTy()
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        mapping[intId] = boolId
        ChirArenaDeserializer.ConvertCommonPrivateTypes(pkg, HashSet<FuncId>([ownerId]), mapping)

        let body = pkg.GetBody(ownerId).getOrThrow()
        @Expect(body.WordAt(body.Payload(allocate), 0), UInt64(boolId))
        @Expect(types.TypeArgument(body.ReadValue(body.ReadExpr(allocate).result).typeId, 0), boolId)
        let dispatches = ArrayList<ExprId>()
        for (id in 0..body.ExprCount() where ArenaKind(body, id) == kind) { dispatches.add(id) }
        @Assert(dispatches.size, 1)
        let dispatch = dispatches[0]
        @Expect(dispatch, expr)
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
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "signature")
        let int = types.GetInt64Ty()
        let signature = types.GetFuncTy([int], int)
        let generic = types.InternGenericType("T", "T")
        let replacement = types.InternGenericType("U", "U")
        let id = SerFunction(pkg, "function", signature, generics: [generic])
        var fn = types.ReadFunction(id)
        fn.sourceSignature = signature
        types.SetFunction(id, fn)
        let f = SerBody(pkg, id)
        f.b.CreateParameter(int, INVALID_LOCATION, f.group)
        f.b.CreateExit(None, f.entry)
        f.Finish().Freeze()

        let boolId = types.GetBoolTy()
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        mapping[int] = boolId
        mapping[generic] = replacement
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
