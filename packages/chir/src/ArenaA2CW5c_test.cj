package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    ArrayTy, Attribute as AstAttr, ClassBody, ClassDecl, ClassTy,
    CreateArrayLit, CreateAssignExpr, CreateFuncBody, CreateFuncDecl,
    CreateFuncParamList, CreateIfExpr, CreateRefExpr, CreateTupleLit, DoWhileExpr,
    Expr as AstExpr, FuncDecl, FuncParam, FuncParamList, FuncTy, Generic,
    GenericParamDecl, GenericsTy, JumpExpr, LambdaExpr, MatchCase, MatchCaseOther, MatchExpr, NothingTy,
    RefExpr, SrcIdentifier, TokenKind, TryExpr, TupleTy,
    UnaryExpr, VarDecl as AstVarDecl, WhileExpr, WildcardExpr, WildcardPattern
}
import cjcj::option.GlobalOptions

@Test
class ArenaA2CW5cTest {
    private func MakeUnsupportedAssign(f: ArenaASTFixture, name: String, value: Int64): (AstVarDecl, AstExpr) {
        let local = AstVarDecl()
        local.identifier = SrcIdentifier(name)
        local.isVar = true
        local.SetTy(f.intTy)
        local.initializer = f.Integer(0)
        // An untyped assignment is rejected by initializer preflight.
        let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(value))
        return (local, assign)
    }

    @TestCase
    func skipSharedUserTrackingSkipsGlobalsAndLiteralsWhileKeepingLocals(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("w5c_skip_shared")
        let intTy = ctx.GetInt64Ty()
        let unitTy = ctx.GetUnitTy()
        let fnTy = ctx.GetFuncTy(ArrayList<Type>([intTy]), unitTy)

        let sharedGlobal = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "shared_g")
        let sharedCallee = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), unitTy), "shared_fn")
        let sharedLit = builder.CreateLiteralValue(IntLiteral(intTy, 42u64), intTy)

        let host = builder.CreateFunction(fnTy, "host")
        let param = builder.CreateParameter(intTy, INVALID_LOCATION, host)
        let bg = builder.CreateBlockGroup(host)
        host.InitBody(bg)
        let entry = builder.CreateBlock(bg)
        let target = builder.CreateBlock(bg)
        bg.SetEntryBlock(entry)

        @Assert(IsSkippingSharedUserTracking(), false)
        @Assert(sharedGlobal.IsSharedUserList(), true)
        @Assert(sharedCallee.IsSharedUserList(), true)
        @Assert(sharedLit.IsSharedUserList(), true)
        @Assert(param.IsSharedUserList(), false)
        @Assert(target.IsSharedUserList(), false)

        WithSkipSharedUserTracking({ =>
            @Expect(IsSkippingSharedUserTracking(), true)
            let c = builder.CreateConstant(intTy, sharedLit, entry)
            entry.AppendNonTerminatorExpression(c)
            let localVal = c.GetResult().getOrThrow()
            @Assert(localVal.IsSharedUserList(), false)

            let dbgG = builder.CreateDebug(unitTy, sharedGlobal, "g", entry)
            let dbgF = builder.CreateDebug(unitTy, sharedCallee, "f", entry)
            let dbgP = builder.CreateDebug(unitTy, param, "p", entry)
            let dbgL = builder.CreateDebug(unitTy, localVal, "l", entry)
            entry.AppendNonTerminatorExpression(dbgG)
            entry.AppendNonTerminatorExpression(dbgF)
            entry.AppendNonTerminatorExpression(dbgP)
            entry.AppendNonTerminatorExpression(dbgL)
            let gotoExpr = builder.CreateGoTo(target, entry)
            entry.AppendTerminator(gotoExpr)

            // Shared values must NOT accumulate users while skipSharedUserTracking is active.
            @Expect(sharedGlobal.GetUsersCount(), 0)
            @Expect(sharedCallee.GetUsersCount(), 0)
            @Expect(sharedLit.GetUsersCount(), 0)

            // Local/param/block values MUST STILL track users accurately.
            @Expect(localVal.GetUsersCount(), 1)
            @Expect(param.GetUsersCount(), 1)
            @Expect(target.GetUsersCount() >= 1, true)

            // Removal inside scope still updates locals cleanly and leaves shared values at 0.
            dbgL.RemoveSelfFromBlock()
            @Expect(localVal.GetUsersCount(), 0)
            dbgG.RemoveSelfFromBlock()
            @Expect(sharedGlobal.GetUsersCount(), 0)
        })

        // Scope restored after normal exit.
        @Expect(IsSkippingSharedUserTracking(), false)

        // Exception unwinding must also restore scope.
        let threw = ArenaThrows<IllegalStateException>({ =>
            WithSkipSharedUserTracking<Unit>({ =>
                @Expect(IsSkippingSharedUserTracking(), true)
                throw IllegalStateException("unwind probe")
            })
        })
        @Assert(threw, true)
        @Expect(IsSkippingSharedUserTracking(), false)

        // Positive control: outside scope, shared values resume normal user tracking.
        let outsideDbgG = builder.CreateDebug(unitTy, sharedGlobal, "g_out", target)
        let outsideDbgF = builder.CreateDebug(unitTy, sharedCallee, "f_out", target)
        let outsideConst = builder.CreateConstant(intTy, sharedLit, target)
        target.AppendNonTerminatorExpression(outsideDbgG)
        target.AppendNonTerminatorExpression(outsideDbgF)
        target.AppendNonTerminatorExpression(outsideConst)
        @Expect(sharedGlobal.GetUsersCount(), 1)
        @Expect(sharedCallee.GetUsersCount(), 1)
        @Expect(sharedLit.GetUsersCount(), 1)
    }

    @TestCase
    func parallelPreLowerWalksAndSkipSharedUsersMatchSerialByteIdentical(): Unit {
        let makeFixture = { =>
            let f = ArenaASTFixture()
            let objectDecl = ClassDecl()
            objectDecl.identifier = SrcIdentifier("Object")
            objectDecl.body = ClassBody()
            let objectTy = ClassTy("Object", objectDecl, [])
            objectDecl.SetTy(objectTy)
            f.Publish(objectDecl, "Object")

            // Global vars with inter-variable dependencies (exercises parallel AnalysisDependency).
            let gBase = AstVarDecl()
            gBase.identifier = SrcIdentifier("g_base")
            gBase.SetTy(f.intTy)
            gBase.initializer = f.Integer(10)
            f.Publish(gBase, "_CN13arena_payload6g_baseE")

            let gDerived = AstVarDecl()
            gDerived.identifier = SrcIdentifier("g_derived")
            gDerived.SetTy(f.intTy)
            gDerived.initializer = f.Binary(TokenKind.ADD, CreateRefExpr(gBase), f.Integer(5))
            f.Publish(gDerived, "_CN13arena_payload9g_derivedE")

            let sharedTarget = f.Add("shared_callee", [f.Binary(TokenKind.ADD, CreateRefExpr(gDerived), f.Integer(1))], f.intTy)

            // Mix of direct bodies, fallback bodies referencing sharedTarget & gDerived multiple times,
            // local const vars/funcs (CollectLocalConstFuncAndVars), and nested generic funcs (DiscoverLoweringGenericBounds).
            for (i in 0..48) {
                if (i % 4 == 0) {
                    // Direct body calling sharedTarget twice
                    let c1 = f.Call(sharedTarget, f.intTy, [])
                    let c2 = f.Call(sharedTarget, f.intTy, [])
                    f.Add("dir_multi_${i}", [f.Binary(TokenKind.ADD, c1, c2)], f.intTy)
                } else if (i % 4 == 1) {
                    // Fallback body calling sharedTarget 3 times + referencing gDerived twice (tests skipSharedUsers + ImportUserOrder)
                    let (local, assign) = MakeUnsupportedAssign(f, "fb_l_${i}", i)
                    let c1 = f.Call(sharedTarget, f.intTy, [])
                    let c2 = f.Call(sharedTarget, f.intTy, [])
                    let c3 = f.Call(sharedTarget, f.intTy, [])
                    let s1 = f.Binary(TokenKind.ADD, c1, c2)
                    let s2 = f.Binary(TokenKind.ADD, s1, c3)
                    let s3 = f.Binary(TokenKind.ADD, s2, CreateRefExpr(gDerived))
                    let s4 = f.Binary(TokenKind.ADD, s3, CreateRefExpr(gDerived))
                    f.Add("fb_multi_${i}", [local, assign, f.Binary(TokenKind.ADD, s4, CreateRefExpr(local))], f.intTy)
                } else if (i % 4 == 2) {
                    // Function containing a local const VarDecl (exercises parallel CollectLocalConstFuncAndVars)
                    let localConst = AstVarDecl()
                    localConst.identifier = SrcIdentifier("lc_${i}")
                    let lcName = "lc_${i}"
                    localConst.mangledName = "_CN13arena_payload${lcName.size}${lcName}E"
                    localConst.fullPackageName = f.ast.fullPackageName
                    localConst.curFile = f.file
                    localConst.isConst = true
                    localConst.SetTy(f.intTy)
                    localConst.initializer = f.Integer(100 + i)
                    f.Add("has_local_const_${i}", [localConst, f.Binary(TokenKind.ADD, CreateRefExpr(localConst), f.Call(sharedTarget, f.intTy, []))], f.intTy)
                } else {
                    // Function with nested generic local FuncDecl with upper bound (exercises parallel DiscoverLoweringGenericBounds)
                    let gp = GenericParamDecl()
                    gp.identifier = SrcIdentifier("T_${i}")
                    gp.mangledName = "T_w5c_${i}"
                    let gTy = GenericsTy("T_${i}", gp)
                    gTy.upperBounds.add(objectTy)
                    gp.SetTy(gTy)
                    let generic = Generic()
                    generic.typeParameters.add(gp)
                    let innerParam = f.Parameter("v", gTy)
                    let innerSig = FuncTy([gTy], gTy)
                    let innerParamList = CreateFuncParamList(ArrayList<FuncParam>([innerParam]), None)
                    let innerBody = CreateFuncBody(ArrayList<FuncParamList>([innerParamList]), None,
                        Some(f.Block([CreateRefExpr(innerParam)], gTy)), Some(innerSig))
                    innerBody.generic = Some(generic)
                    let innerFn = CreateFuncDecl("nested_gen_w5c_${i}", Some(innerBody), Some(innerSig))
                    innerFn.mangledName = "nested_gen_w5c_${i}"
                    innerFn.EnableAttr(AstAttr.GENERIC)
                    let (local, assign) = MakeUnsupportedAssign(f, "fb_g_${i}", i)
                    f.Add("fb_gen_${i}", [local, assign, innerFn, f.Call(sharedTarget, f.intTy, [])], f.intTy)
                }
            }
            f
        }

        let f1 = makeFixture()
        let (res1, cold1, _) = f1.Build(workers: 1)
        let f8 = makeFixture()
        let (res8, cold8, _) = f8.Build(workers: 8)

        // All source bodies are emitted directly, including the nested generic functions.
        @Assert(res1.directTranslatedCount > 0)
        @Expect(res1.fallbackTranslatedCount, 0)
        @Expect(res8.directTranslatedCount, res1.directTranslatedCount)
        @Expect(res8.fallbackTranslatedCount, res1.fallbackTranslatedCount)

        // Cold legacy functions and globals must have 0 residual users after arena lowering.
        for (fn in cold1.GetGlobalFunctionsRef()) { @Expect(fn.GetUsersCount(), 0) }
        for (g in cold1.GetGlobalVarsRef()) { @Expect(g.GetUsersCount(), 0) }
        for (fn in cold8.GetGlobalFunctionsRef()) { @Expect(fn.GetUsersCount(), 0) }
        for (g in cold8.GetGlobalVarsRef()) { @Expect(g.GetUsersCount(), 0) }

        // Global uses rebuilt on arena must be non-empty and match workers=1 identically.
        @Assert(res1.arena.funcUses.size > 0)
        @Assert(res1.arena.globalUses.size > 0)
        @Expect(res8.arena.funcUses.size, res1.arena.funcUses.size)
        for (fnId in res1.arena.funcUses.keys()) {
            let u1 = res1.arena.funcUses[fnId]
            let u8 = res8.arena.funcUses.get(fnId).getOrThrow()
            @Expect(u8.size, u1.size)
            for (k in 0..u1.size) {
                let (fn1, expr1) = u1[k]
                let (fn8, expr8) = u8[k]
                @Expect(fn8, fn1)
                @Expect(expr8, expr1)
            }
        }
        @Expect(res8.arena.globalUses.size, res1.arena.globalUses.size)
        for (gId in res1.arena.globalUses.keys()) {
            let u1 = res1.arena.globalUses[gId]
            let u8 = res8.arena.globalUses.get(gId).getOrThrow()
            @Expect(u8.size, u1.size)
            for (k in 0..u1.size) {
                let (fn1, expr1) = u1[k]
                let (fn8, expr8) = u8[k]
                @Expect(fn8, fn1)
                @Expect(expr8, expr1)
            }
        }

        // Verify every body passes ChirArenaVerifier.
        for (id in 0u32..res8.arena.typeArena.FunctionCount()) {
            if (let Some(body) <- res8.arena.GetBody(id)) {
                ChirArenaVerifier.Verify(body)
            }
        }

        // Byte-for-byte wire identity between workers=1 and workers=8.
        let buf1 = ChirArenaSerializer.Serialize(res1.arena.ToWirePackage())
        let buf8 = ChirArenaSerializer.Serialize(res8.arena.ToWirePackage())
        try {
            let bytes1 = Array<UInt8>(buf1.size, { i => unsafe { buf1.GetBufferPointer().read(i) } })
            let bytes8 = Array<UInt8>(buf8.size, { i => unsafe { buf8.GetBufferPointer().read(i) } })
            @Expect(bytes1 == bytes8, true)
        } finally {
            buf1.close()
            buf8.close()
        }
    }
}
