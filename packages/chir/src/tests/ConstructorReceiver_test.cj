package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaFunctionInline, ArenaReceiver}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ConstructorReceiverTest {
    private func MakeConstructor(builder: CHIRBuilder): Function {
        let context = builder.context
        let owner = builder.CreateClass(DebugLocation(), "Receiver", "Receiver", "receiver_abi", true, false)
        let ty = context.GetClassTy(owner, ArrayList<Type>())
        owner.SetType(ty)
        let refTy = context.GetRefTy(ty)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([refTy]), refTy),
            "Receiver.init", srcCodeIdentifier: "init", packageName: "receiver_abi")
        owner.AddMethod(fn)
        fn.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        let receiver = builder.CreateParameter(refTy, DebugLocation(), fn)
        let body = FixtureGroup(builder, fn)
        let block = body.Block()
        body.SetEntryBlock(block)
        let slot = block.Allocate(context.GetRefTy(refTy), refTy)
        slot.ReturnSlot()
        block.Store(receiver, slot)
        let registration = block.Intrinsic(refTy, FixtureIntrinsic(kind: IntrinsicKind.REGISTER_FINALIZER,
                args: ArrayList<FixtureOperand>([receiver])))
        block.Store(registration, slot)
        block.Exit()
        return fn
    }

    @TestCase
    func serializationPreservesReceiverResultAndRejectsOldABI(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let pkg = builder.CreatePackage("receiver_abi")
        let ctor = MakeConstructor(builder)
        pkg.SetPackageLiteralInitFunc(ctor)
        let bytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(FixturePackage(pkg)))
        try {
            let restored = CHIRBuilder(CHIRContext())
            let wire = ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
            let decoded = ChirArenaDeserializer.BuildPackage(wire)
            ChirArenaDeserializer.ProjectPluginDeclarations(decoded, restored)
            let fn = restored.context.GetCurPackage().getOrThrow().GetGlobalFunctions()[0]
            @Expect(ConstructorReturnsReceiver(fn), true)
            @Expect(ReturnTypeShouldBeVoid(fn), false)
            @Expect(fn.GetReturnType().getOrThrow() == fn.GetParam(0).GetType().getOrThrow(), true)
            let body = decoded.GetBody(decoded.literalInit).getOrThrow()
            @Expect(ArenaKind(body, 2), ExprKind.INTRINSIC)
            @Expect(ArenaPayloadIntrinsic(body, 2), IntrinsicKind.REGISTER_FINALIZER)
            @Expect(ArenaKind(body, 3), ExprKind.STORE)
            @Expect(body.Operand(3, 0), body.ReadExpr(2).result)
            @Expect(body.Operand(3, 1), body.ReadGroup(body.RootGroup()).returnValue)
            // Mutate only this test-owned serialized identifier; tables remain valid.
            unsafe { (bytes.GetBufferPointer() + 4).write(0u8) }
            let rejected = CHIRBuilder(CHIRContext())
            let accepted = try {
                let invalid = ChirArenaDeserializer.Deserialize(bytes.GetBufferPointer(), bytes.size)
                ChirArenaDeserializer.ProjectPluginDeclarations(ChirArenaDeserializer.BuildPackage(invalid), rejected)
                true
            } catch (_: IllegalArgumentException) { false }
            @Expect(accepted, false)
            @Expect(rejected.context.GetCurPackage().isNone(), true)
        } finally {
            bytes.close()
        }
    }

    @TestCase
    func inliningKeepsRegistrationResultConnectedToCallerReturn(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("receiver_inline")
        let ctor = MakeConstructor(builder)
        let refTy = ctor.GetReturnType().getOrThrow()
        let host = builder.CreateFunction(builder.context.GetFuncTy(ArrayList<Type>([refTy]), refTy), "caller")
        let receiver = builder.CreateParameter(refTy, DebugLocation(), host)
        let body = FixtureGroup(builder, host)
        let block = body.Block()
        body.SetEntryBlock(block)
        let slot = block.Allocate(builder.context.GetRefTy(refTy), refTy)
        slot.ReturnSlot()
        let call = block.Apply(refTy, ctor, args: ArrayList<FixtureOperand>([receiver]))
        block.Store(call, slot)
        block.Exit()
        let pkg = builder.context.GetCurPackage().getOrThrow()
        let arena = FixturePackage(pkg, metadata: false)
        @Expect(ArenaFunctionInline(arena).RunOnPackage(), 1)
        let imported = arena.GetBody(arena.FindFunctionId(host).getOrThrow()).getOrThrow()
        let root = imported.ReadGroup(imported.RootGroup())
        var registration = ARENA_INVALID_ID
        for (id in 0..imported.ExprCount()) {
            if (!imported.IsDeleted(id) && ArenaKind(imported, id) == ExprKind.INTRINSIC &&
                imported.WordAt(imported.Payload(id), 1) == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.REGISTER_FINALIZER))) {
                registration = imported.ReadExpr(id).result
            }
        }
        @Assert(registration != ARENA_INVALID_ID)
        @Expect(imported.ReadValue(registration).typeId, arena.typeArena.ImportType(refTy))
        @Assert(imported.ReadValue(registration).userLen, 1u32)
        let write = imported.User(registration, 0)
        @Assert(ArenaKind(imported, write), ExprKind.STORE)
        let intermediate = imported.Operand(write, 1)
        @Assert(imported.ReadValue(root.returnValue).userLen, 1u32)
        let forward = imported.User(root.returnValue, 0)
        @Assert(ArenaKind(imported, forward), ExprKind.STORE)
        @Expect(imported.Operand(forward, 1), root.returnValue)
        let load = imported.ReadValue(imported.Operand(forward, 0)).defExpr
        @Assert(ArenaKind(imported, load), ExprKind.LOAD)
        @Expect(imported.Operand(load, 0), intermediate)
        ChirArenaVerifier.Verify(imported)
    }
    @TestCase
    func initializationIdentityDoesNotIncludeAnotherObject(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let _ = builder.CreatePackage("receiver_identity")
        let ctor = MakeConstructor(builder)
        let pkg = builder.context.GetCurPackage().getOrThrow()
        let arena = FixturePackage(pkg)
        let body = arena.GetBody(arena.FindFunctionId(ctor).getOrThrow()).getOrThrow()
        let root = body.ReadGroup(body.RootGroup())
        let end = body.ReadBlock(root.entry).lastExpr
        let ty = arena.typeArena.ImportType(ctor.GetReturnType().getOrThrow())
        let own = body.CreateValue(ARENA_LOCAL, ty)
        let slot = body.CreateValue(ARENA_LOCAL, body.ReadValue(root.returnValue).typeId)
        let other = body.CreateValue(ARENA_LOCAL, ty)
        body.InsertBefore(end, ExprKind.LOAD, [root.returnValue], result: own)
        body.InsertBefore(end, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)])
        body.InsertBefore(end, ExprKind.LOAD, [slot], result: other)
        @Expect(ArenaReceiver(body, own))
        @Expect(!ArenaReceiver(body, other))
        @Expect(ArenaReceiver(body, body.ReadExpr(2).result))
    }

    @TestCase
    func staticAndForeignConstructorsKeepTheirABI(): Unit {
        let builder = CHIRBuilder(CHIRContext())
        let staticInit = builder.CreateFunction(builder.context.GetFuncTy(ArrayList<Type>(),
            builder.context.GetUnitTy()), "static.init", srcCodeIdentifier: "static.init")
        staticInit.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        @Expect(ConstructorReturnsReceiver(staticInit), false)
        @Expect(ReturnTypeShouldBeVoid(staticInit), true)
        let foreignInit = builder.CreateFunction(builder.context.GetFuncTy(ArrayList<Type>(),
            builder.context.GetUnitTy()), "foreign.init")
        foreignInit.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        foreignInit.EnableAttr(Attribute.FOREIGN)
        @Expect(ConstructorReturnsReceiver(foreignInit), false)
        @Expect(ReturnTypeShouldBeVoid(foreignInit), true)
    }

}
