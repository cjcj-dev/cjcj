package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import cjcj::utils.FileUtil
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.OverflowStrategy

@Test
public class DynamicDispatchTest {
    private func MakePackage(kind: ExprKind): (ChirArenaPackage, ExprId) {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "dispatch")
        let int = types.GetInt64Ty()
        let method = SerFunction(pkg, "method", types.GetFuncTy([int], int))
        let host = SerFunction(pkg, "host", types.GetFuncTy([], types.GetUnitTy()))
        types.SetPackageInitFuncIds(ARENA_INVALID_ID, host)
        let f = SerBody(pkg, host)
        let object = f.b.CreateIntConstant(int, 17, f.entry)
        let invoke = f.Dispatch(kind, method, object, overflow: OverflowStrategy.WRAPPING)
        f.Finish()
        return (pkg, invoke)
    }

    private func CheckSignature(body: ChirFuncArena, expr: ExprId, name: String, genericCount: UInt32): Unit {
        let types = body.Types()
        let operand = body.Operand(expr, 0)
        @Assert(ArenaValueTag(operand), ARENA_FUNCTION)
        let callee = types.ReadFunction(body.ReadValue(operand).meta)
        @Expect(types.ReadString(callee.name), "@" + name)
        @Expect(types.ReadString(callee.sourceName), name)
        @Expect(callee.signature, body.ReadValue(operand).typeId)
        @Expect(callee.genericParams.len, genericCount)
    }

    private func CalleeReplacement(kind: ExprKind): Unit {
        let (arena, invoke) = MakePackage(kind)
        let types = arena.typeArena
        let signature = types.GetFuncTy([types.GetBoolTy()], types.GetBoolTy())
        let id = SerFunction(arena, "replacement", signature, generics: [types.InternGenericType("T", "T")])
        let body = arena.GetBody(arena.literalInit).getOrThrow()
        body.ReplaceOperand(invoke, 0, body.CreateValue(ARENA_FUNCTION, signature, meta: id))
        CheckSignature(body, invoke, "replacement", 1)
        let clone = ChirFuncArena(arena.typeArena, functionId: arena.literalInit)
        let group = clone.CreateGroup()
        clone.SetRootGroup(group)
        let entry = clone.CreateBlock(group)
        clone.SetGroupEntry(group, entry)
        ChirArenaClone.CloneGroupInto(body, body.RootGroup(), clone, entry, HashMap<ValId, ValId>())
        for (expr in 0..clone.ExprCount() where ArenaKind(clone, expr) == kind) {
            CheckSignature(clone, expr, "replacement", 1)
            return
        }
        @Fail("missing dispatch in clone")
    }

    private func RoundTrip(kind: ExprKind, file: Bool): Unit {
        let (arena, invoke) = MakePackage(kind)
        CheckSignature(arena.GetBody(arena.literalInit).getOrThrow(), invoke, "method", 0)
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
            CheckSignature(body, expr, "method", 0)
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
