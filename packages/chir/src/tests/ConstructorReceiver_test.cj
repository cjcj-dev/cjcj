package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaFunctionInline, ArenaReceiver, OptBodyFixture, OptPackageFixture}
import cjcj::chir.ser.{ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::chir.translate.{ArenaAST2CHIR, ArenaASTFixture}
import cjcj::incremental_compilation.IncreKind
import cjcj::ast.{Attribute as AstAttr, ClassBody, ClassDecl, ClassTy, SrcIdentifier}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ConstructorReceiverTest {
    private func ReturnSlot(f: OptPackageFixture, fn: OptBodyFixture, ty: ChirTypeId): ValId {
        let slot = fn.Value(f.types.GetRefTy(ty))
        fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)])
        fn.body.SetGroupParameters(fn.group, fn.params, returnValue: slot)
        return slot
    }

    private func MakeConstructor(f: OptPackageFixture): OptBodyFixture {
        let ty = f.Nominal("Receiver")
        let owner = f.types.ReadType(ty).defId
        let refTy = f.types.GetRefTy(ty)
        let fn = f.Fn("Receiver.init", params: [refTy], ret: refTy, owner: owner, kind: FuncKind.CLASS_CONSTRUCTOR)
        f.types.AddDefMethod(owner, fn.id)
        let slot = ReturnSlot(f, fn, refTy)
        let pool = ArenaLocalInternPool(f.types)
        let builder = ArenaBodyBuilder(fn.body, f.types, pool)
        let receiver = IrVal(fn.params[0], refTy)
        let dest = IrVal(slot, f.types.GetRefTy(refTy))
        builder.CreateStore(receiver, dest, fn.entry)
        let registration = builder.CreateIntrinsic(refTy, IntrinsicKind.REGISTER_FINALIZER, [receiver], [], fn.entry)
        builder.CreateStore(registration, dest, fn.entry)
        fn.Exit(fn.entry)
        fn.body.PatchProvisionalIds(pool.CommitTo(f.types))
        return fn
    }

    @TestCase
    func serializationPreservesReceiverResultAndRejectsOldABI(): Unit {
        let f = OptPackageFixture()
        let ctor = MakeConstructor(f)
        f.types.SetPackageInitFuncIds(ARENA_INVALID_ID, ctor.id)
        try (bytes = ChirArenaSerializer.Serialize(ArenaPhase5BWirePackage(f.pkg))) {
            let decoded = ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
            let types = decoded.typeArena
            let fn = types.ReadFunction(decoded.literalInit)
            @Expect(fn.kind, UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)))
            let body = decoded.GetBody(decoded.literalInit).getOrThrow()
            let root = body.ReadGroup(body.RootGroup())
            let receiver = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
            let result = ArenaFuncResult(types, fn.signature)
            @Expect(!IsVoid(types, result))
            @Expect(result, types.TypeArgument(fn.signature, 0))
            @Expect(result, body.ReadValue(receiver).typeId)
            @Expect(ArenaReceiver(body, body.ReadExpr(2).result))
            @Expect(ArenaKind(body, 2), ExprKind.INTRINSIC)
            @Expect(ArenaPayloadIntrinsic(body, 2), IntrinsicKind.REGISTER_FINALIZER)
            @Expect(ArenaKind(body, 3), ExprKind.STORE)
            @Expect(body.Operand(3, 0), body.ReadExpr(2).result)
            @Expect(body.Operand(3, 1), body.ReadGroup(body.RootGroup()).returnValue)
            // Mutate only this test-owned serialized identifier; tables remain valid.
            unsafe { (bytes.GetBufferPointer() + 4).write(0u8) }
            let accepted = try {
                ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
                true
            } catch (_: IllegalArgumentException) { false }
            @Expect(accepted, false)
        }
    }

    @TestCase
    func inliningKeepsRegistrationResultConnectedToCallerReturn(): Unit {
        let f = OptPackageFixture()
        let ctor = MakeConstructor(f)
        let refTy = ArenaFuncResult(f.types, f.types.ReadFunction(ctor.id).signature)
        let host = f.Fn("caller", params: [refTy], ret: refTy)
        let slot = ReturnSlot(f, host, refTy)
        let call = host.Value(refTy)
        host.Apply(host.entry, ctor.id, args: host.params, result: call)
        host.body.AppendExpr(host.entry, ExprKind.STORE, [call, slot], result: host.Value(f.unit))
        host.Exit(host.entry)
        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        let imported = f.pkg.GetBody(host.id).getOrThrow()
        let root = imported.ReadGroup(imported.RootGroup())
        var registration = ARENA_INVALID_ID
        for (id in 0..imported.ExprCount()) {
            if (!imported.IsDeleted(id) && ArenaKind(imported, id) == ExprKind.INTRINSIC &&
                imported.WordAt(imported.Payload(id), 1) == UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.REGISTER_FINALIZER))) {
                registration = imported.ReadExpr(id).result
            }
        }
        @Assert(registration != ARENA_INVALID_ID)
        @Expect(imported.ReadValue(registration).typeId, refTy)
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
        let f = OptPackageFixture()
        let ctor = MakeConstructor(f)
        let body = ctor.body
        let root = body.ReadGroup(body.RootGroup())
        let end = body.ReadBlock(root.entry).lastExpr
        let ty = ArenaFuncResult(f.types, f.types.ReadFunction(ctor.id).signature)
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
        let f = ArenaASTFixture()
        let owner = ClassDecl()
        owner.identifier = SrcIdentifier("Receiver")
        owner.SetTy(ClassTy("Receiver", owner, []))
        let contents = ClassBody()
        owner.body = contents
        f.Publish(owner, "Receiver")
        let staticInit = f.Add("static.init", [], f.unitTy)
        let foreignInit = f.Add("foreign.init", [], f.unitTy)
        staticInit.EnableAttr(AstAttr.STATIC)
        foreignInit.EnableAttr(AstAttr.FOREIGN)
        // Lower declaration signatures through the incremental import path.
        for (decl in [staticInit, foreignInit]) {
            f.file.decls.remove(at: 1)
            decl.toBeCompiled = false
            decl.funcBody.getOrThrow().body = None
            decl.DisableAttr(AstAttr.GLOBAL)
            decl.EnableAttr(AstAttr.IN_CLASSLIKE)
            decl.EnableAttr(AstAttr.CONSTRUCTOR)
            decl.outerDecl = owner
            contents.decls.add(decl)
            @Expect(!ConstructorReturnsReceiver(decl))
        }
        let lower = ArenaAST2CHIR(f.sources, kind: IncreKind.INCR, chirWFC: true)
        let arena = lower.BuildArenaPackage(f.ast)
        let types = arena.typeArena
        for (decl in [staticInit, foreignInit]) {
            let id = lower.GetGlobalCache().Get(decl).FunctionId().getOrThrow()
            let fn = types.ReadFunction(id)
            @Expect(fn.kind, UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)))
            @Expect(ArenaFuncResult(types, fn.signature), types.GetUnitTy())
            let receiverCount = if (decl.TestAttr(AstAttr.STATIC)) { 0u32 } else { 1u32 }
            @Expect(types.ReadType(fn.signature).argLen, receiverCount + 1)
        }
    }

    @TestCase
    func staticInitBodyLowersWithoutReceiverParam(): Unit {
        let f = ArenaASTFixture()
        let owner = ClassDecl()
        owner.identifier = SrcIdentifier("StaticInitHolder")
        owner.SetTy(ClassTy("StaticInitHolder", owner, []))
        let contents = ClassBody()
        owner.body = contents
        f.Publish(owner, "StaticInitHolder")
        let staticInit = f.Add("static.init", [], f.unitTy)
        f.file.decls.remove(at: 1)
        staticInit.DisableAttr(AstAttr.GLOBAL)
        staticInit.EnableAttr(AstAttr.STATIC)
        staticInit.EnableAttr(AstAttr.IN_CLASSLIKE)
        staticInit.EnableAttr(AstAttr.CONSTRUCTOR)
        staticInit.outerDecl = owner
        contents.decls.add(staticInit)
        let lower = ArenaAST2CHIR(f.sources, chirWFC: true)
        let arena = lower.BuildArenaPackage(f.ast)
        let types = arena.typeArena
        let id = lower.GetGlobalCache().Get(staticInit).FunctionId().getOrThrow()
        let fn = types.ReadFunction(id)
        @Expect(fn.kind, UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)))
        @Expect(IsStaticInitFunc(types, fn))
        @Expect(!ConstructorReturnsReceiver(types, fn))
        @Expect(types.ReadType(fn.signature).argLen, 1u32)
        @Expect(arena.HasBody(id))
        let body = arena.GetBody(id).getOrThrow()
        ChirArenaVerifier.Verify(body)
        @Expect(body.ReadGroup(body.RootGroup()).paramLen, 0u32)
    }
}
