package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import cjcj::utils.FileUtil
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.OverflowStrategy

@Test
public class DynamicDispatchTest {
    private func MakePackage(kind: ExprKind): (CHIRBuilder, Package, FixtureInst, Function) {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("dispatch")
        let method = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetInt64Ty()]),
            context.GetInt64Ty()), "method", srcCodeIdentifier: "method", packageName: "dispatch")
        let host = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()),
            "host", srcCodeIdentifier: "host", packageName: "dispatch")
        let body = FixtureGroup(builder, host)
        pkg.SetPackageLiteralInitFunc(host)
        let block = body.Block()
        body.SetEntryBlock(block)
        let normal = body.Block()
        let error = body.Block()
        normal.Exit()
        error.Exit()
        let object = block.Constant(context.GetInt64Ty(), IntLiteral(17))
        let isStatic = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        var caller = object
        if (isStatic) {
            let rtti = block.GetRTTIStatic(context.GetUnitTy(), context.GetInt64Ty())
            caller = rtti
        }
        let call = FixtureDispatch(method, caller,
            FixtureCall(thisType: Some(context.GetInt64Ty())), overflowStrategy: OverflowStrategy.WRAPPING)
        let invoke: FixtureInst = match (kind) {
            case ExprKind.INVOKE => block.Invoke(context.GetInt64Ty(), call)
            case ExprKind.INVOKESTATIC => block.InvokeStatic(context.GetInt64Ty(), call)
            case ExprKind.TRY_INVOKE =>
                block.TryInvoke(context.GetInt64Ty(), call, normal, error)
            case _ => block.TryInvokeStatic(context.GetInt64Ty(), call, normal, error)
        }
        if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC) {
            block.Exit()
        }
        return (builder, pkg, invoke, method)
    }

    private func CheckSignature(body: ChirFuncArena, expr: ExprId, expected: Function): Unit {
        let types = body.Types()
        let operand = body.Operand(expr, 0)
        @Assert(ArenaValueTag(operand), ARENA_FUNCTION)
        let callee = types.ReadFunction(body.ReadValue(operand).meta)
        @Expect(types.ReadString(callee.name), expected.GetIdentifier())
        @Expect(types.ReadString(callee.sourceName), expected.GetSrcCodeIdentifier())
        @Expect(callee.signature, body.ReadValue(operand).typeId)
        @Expect(Int64(callee.genericParams.len), expected.GetGenericTypeParams().size)
    }

    private func CalleeReplacement(kind: ExprKind): Unit {
        let (builder, pkg, invoke, _) = MakePackage(kind)
        let context = builder.context
        let replacement = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([context.GetBoolTy()]),
            context.GetBoolTy()), "replacement", srcCodeIdentifier: "replacement",
            genericTypeParams: ArrayList<GenericType>([context.GetGenericTy("T")]))
        let arena = FixturePackage(pkg)
        let body = arena.GetBody(arena.literalInit).getOrThrow()
        let id = arena.typeArena.ImportFunctionDecl(replacement)
        let signature = arena.typeArena.ReadFunction(id).signature
        body.ReplaceOperand(invoke.id, 0, body.CreateValue(ARENA_FUNCTION, signature, meta: id))
        CheckSignature(body, invoke.id, replacement)
        let clone = ChirFuncArena(arena.typeArena, functionId: arena.literalInit)
        let group = clone.CreateGroup()
        clone.SetRootGroup(group)
        let entry = clone.CreateBlock(group)
        clone.SetGroupEntry(group, entry)
        ChirArenaClone.CloneGroupInto(body, body.RootGroup(), clone, entry, HashMap<ValId, ValId>())
        for (expr in 0..clone.ExprCount() where ArenaKind(clone, expr) == kind) {
            CheckSignature(clone, expr, replacement)
            return
        }
        @Fail("missing dispatch in clone")
    }

    private func RoundTrip(kind: ExprKind, file: Bool): Unit {
        let (_, pkg, invoke, method) = MakePackage(kind)
        let arena = FixturePackage(pkg)
        CheckSignature(arena.GetBody(arena.literalInit).getOrThrow(), invoke.id, method)
        let wire = ArenaPhase5BWirePackage(arena)
        let decoded = if (file) {
            let filename = "dispatch-${ExprKindName(kind)}.chir"
            try {
                ChirArenaSerializer.Serialize(wire, filename)
                ChirArenaDeserializer.Deserialize(filename)
            } finally { FileUtil.Remove(filename) }
        } else {
            let bytes = ChirArenaSerializer.Serialize(wire)
            try {
                ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
            } finally { bytes.close() }
        }
        let restored = ChirArenaDeserializer.BuildPackage(decoded)
        let body = restored.GetBody(restored.literalInit).getOrThrow()
        var observed: Int64 = 0
        for (expr in 0..body.ExprCount() where ArenaKind(body, expr) == kind) {
            observed++
            CheckSignature(body, expr, method)
        }
        @Expect(observed, 1)
        println("DISPATCH_ROUNDTRIP kind=${ExprKindName(kind)} file=${file} observed=${observed}")
    }


    @TestCase public func InvokeCallee(): Unit { CalleeReplacement(ExprKind.INVOKE) }
    @TestCase public func InvokeStaticCallee(): Unit { CalleeReplacement(ExprKind.INVOKESTATIC) }
    @TestCase public func InvokeExceptionCallee(): Unit { CalleeReplacement(ExprKind.TRY_INVOKE) }
    @TestCase public func InvokeStaticExceptionCallee(): Unit { CalleeReplacement(ExprKind.TRY_INVOKESTATIC) }
    @TestCase public func InvokeBinary(): Unit { RoundTrip(ExprKind.INVOKE, true) }
    @TestCase public func InvokeStaticBinary(): Unit { RoundTrip(ExprKind.INVOKESTATIC, true) }
    @TestCase public func InvokeExceptionBinary(): Unit { RoundTrip(ExprKind.TRY_INVOKE, true) }
    @TestCase public func InvokeStaticExceptionBinary(): Unit { RoundTrip(ExprKind.TRY_INVOKESTATIC, true) }
    @TestCase public func InvokeBuffer(): Unit { RoundTrip(ExprKind.INVOKE, false) }
    @TestCase public func InvokeStaticBuffer(): Unit { RoundTrip(ExprKind.INVOKESTATIC, false) }
    @TestCase public func InvokeExceptionBuffer(): Unit { RoundTrip(ExprKind.TRY_INVOKE, false) }
    @TestCase public func InvokeStaticExceptionBuffer(): Unit { RoundTrip(ExprKind.TRY_INVOKESTATIC, false) }
}
