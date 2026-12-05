package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    Attribute as AstAttr, CallExpr, ClassBody, ClassDecl, ClassTy, ConstPattern, CreateAssignExpr, CreateFuncBody,
    CreateFuncDecl, CreateFuncParamList, CreateRefExpr, CreateReturnExpr, Expr as AstExpr,
    ForInExpr, FuncParam, FuncParamList, FuncTy, Generic, GenericParamDecl, GenericsTy,
    LambdaExpr, MatchCase, MatchCaseOther, MatchExpr, MonoCatalog, MonoItem, NothingTy, RangeExpr, RefExpr,
    SrcIdentifier, ThrowExpr, TokenKind, TryExpr, TypeSubst, VarDecl as AstVarDecl, VarPattern,
    WildcardExpr, WildcardPattern
}

@Test
class ArenaA2CPerfTest {
    @TestCase
    func mergeAllocatedInstanceResetsPtrMapAndPreservesPointers(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("s2_merge_reset")
        let intTy = ctx.GetInt64Ty()
        let unitTy = ctx.GetUnitTy()
        let fnTy = ctx.GetFuncTy(ArrayList<Type>(), unitTy)

        let groups = ArrayList<BlockGroup>()
        for (i in 0..128) {
            let fn = builder.CreateFunction(fnTy, "f_${i}")
            let bg = builder.CreateBlockGroup("bg_${i}")
            fn.InitBody(bg)
            let block = builder.CreateBlock(bg)
            bg.SetEntryBlock(block)
            let c = builder.CreateConstant(intTy, IntLiteral(intTy, UInt64(i)), block)
            block.AppendNonTerminatorExpression(c)
            block.AppendTerminator(builder.CreateExit(None, block))
            groups.add(bg)
        }

        let beforeMap = builder.AllocatedPtrMapRefForTest()
        @Assert(beforeMap.size, 128)
        builder.MergeAllocatedInstance()

        let afterMap = builder.AllocatedPtrMapRefForTest()
        @Expect(afterMap.isEmpty(), true)
        @Expect(refEq(beforeMap, afterMap), false)

        // Calling MergeAllocatedInstance when empty keeps the fresh small map untouched.
        builder.MergeAllocatedInstance()
        @Expect(refEq(afterMap, builder.AllocatedPtrMapRefForTest()), true)

        // All merged pointers were transferred to CHIRContext and can be freed cleanly.
        let nodesBeforeFree = ctx.GetAllNodesNum()
        @Assert(nodesBeforeFree > 128)
        for (bg in groups) {
            ctx.FreeMemoryInFunc(bg)
        }
        @Expect(ctx.GetAllNodesNum() < nodesBeforeFree, true)
    }

    @TestCase
    func freeMemoryInFuncSmallBodyRemovesExternalUsesAndEntry(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("s2_free_small")
        let intTy = ctx.GetInt64Ty()
        let unitTy = ctx.GetUnitTy()
        let fnTy = ctx.GetFuncTy(ArrayList<Type>(), unitTy)
        let shared = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "shared")

        let survivor = builder.CreateFunction(fnTy, "survivor")
        let survivorBg = builder.CreateBlockGroup("survivor_bg")
        survivor.InitBody(survivorBg)
        let survivorBlk = builder.CreateBlock(survivorBg)
        survivorBg.SetEntryBlock(survivorBlk)
        for (i in 0..32) {
            survivorBlk.AppendNonTerminatorExpression(builder.CreateDebug(unitTy, shared, "s${i}", survivorBlk))
        }

        let victim = builder.CreateFunction(fnTy, "victim")
        let victimBg = builder.CreateBlockGroup("victim_bg")
        victim.InitBody(victimBg)
        let victimBlk = builder.CreateBlock(victimBg)
        victimBg.SetEntryBlock(victimBlk)
        // Strictly < 64 pointers so this exercises the former non-batched path.
        for (i in 0..10) {
            victimBlk.AppendNonTerminatorExpression(builder.CreateDebug(unitTy, shared, "v${i}", victimBlk))
        }
        @Assert(shared.GetUsersCount(), 42)

        builder.MergeAllocatedInstance()
        let nodesBefore = ctx.GetAllNodesNum()
        ctx.FreeMemoryInFunc(victimBg)
        @Expect(shared.GetUsersCount(), 32)
        // Both victim's pointers and its map entry are removed.
        @Expect(ctx.GetAllNodesNum() < nodesBefore - 10, true)
    }

    @TestCase
    func faithfulNodeMapMangledNameLookupPreservesFirstInsertPrecedence(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("s2_nodemap")
        let fnTy = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy())
        let val1 = builder.CreateFunction(fnTy, "first")
        let val2 = builder.CreateFunction(fnTy, "second")
        let valChild = builder.CreateFunction(fnTy, "child_fn")
        let valVar = builder.CreateGlobalVar(ctx.GetRefTy(ctx.GetInt64Ty()), "same_name_var")

        let root = FaithfulAST2CHIRNodeMap()
        let mangled = "_CN4test3fooEv"

        let varDecl = AstVarDecl()
        varDecl.identifier = SrcIdentifier("foo")
        varDecl.mangledName = mangled
        root.Set(varDecl, valVar)

        let fnA1 = CreateFuncDecl("foo", None, None)
        fnA1.mangledName = mangled
        let fnA2 = CreateFuncDecl("foo", None, None)
        fnA2.mangledName = mangled
        let fnQuery = CreateFuncDecl("foo", None, None)
        fnQuery.mangledName = mangled

        root.Set(fnA1, val1)
        root.Set(fnA2, val2)

        // Direct hit still returns each decl's own value.
        @Expect(refEq(root.Get(fnA1), val1), true)
        @Expect(refEq(root.Get(fnA2), val2), true)
        // Uncollected decl with matching mangledName resolves to first-inserted FuncDecl.
        @Expect(refEq(root.Get(fnQuery), val1), true)

        // Child scope inherits parent mangled-name fallback and shadows with its own first insert.
        let child = FaithfulAST2CHIRNodeMap(parent: Some(root))
        @Expect(refEq(child.Get(fnQuery), val1), true)

        let childDecl = CreateFuncDecl("bar", None, None)
        childDecl.mangledName = "_CN4test3barEv"
        let childQuery = CreateFuncDecl("bar", None, None)
        childQuery.mangledName = "_CN4test3barEv"
        child.Set(childDecl, valChild)
        @Expect(refEq(child.Get(childQuery), valChild), true)
    }

    @TestCase
    func compactLambdaParamsRemovesOnlyLambdaParamsAfterStartInOrder(): Unit {
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        let _ = builder.CreatePackage("s2_compact")
        let intTy = ctx.GetInt64Ty()
        let unitTy = ctx.GetUnitTy()
        let fnTy = ctx.GetFuncTy(ArrayList<Type>(), unitTy)

        let fn = builder.CreateFunction(fnTy, "owner")
        let bg = builder.CreateBlockGroup("bg")
        fn.InitBody(bg)
        let blk = builder.CreateBlock(bg)
        bg.SetEntryBlock(blk)
        let lambda = builder.CreateLambda(fnTy, fnTy, blk)

        let prefixLam = Parameter(intTy, "%p_pre", lambda)
        let keep0 = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "g0")
        let lam1 = Parameter(intTy, "%p1", lambda)
        let keep1 = Parameter(intTy, "%fn_param", Some(fn))
        let lam2 = Parameter(intTy, "%p2", lambda)
        let lam3 = Parameter(intTy, "%p3", lambda)
        let keep2 = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "g2")

        let values = ArrayList<Value>([prefixLam, keep0, lam1, keep1, lam2, lam3, keep2])
        ArenaCompactLambdaParams(values, 1)

        @Assert(values.size, 4)
        @Expect(refEq(values[0], prefixLam), true)
        @Expect(refEq(values[1], keep0), true)
        @Expect(refEq(values[2], keep1), true)
        @Expect(refEq(values[3], keep2), true)
    }

    @TestCase
    func translateFunctionBodiesWithInitialTypeAssignmentsIsDeterministicAcrossWorkers(): Unit {
        let makeFixture = { =>
            let f = ArenaASTFixture()
            for (i in 0..80) {
                if (i % 8 == 0) {
                    let local = AstVarDecl()
                    local.identifier = SrcIdentifier("v_${i}")
                    local.isVar = true
                    local.SetTy(f.intTy)
                    local.initializer = f.Integer(0)
                    let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(i + 100))
                    f.Add("fb_${i}", [local, assign, CreateRefExpr(local)], f.intTy)
                } else {
                    let p = f.Parameter("x", f.intTy)
                    let sum = f.Binary(TokenKind.ADD, CreateRefExpr(p), f.Integer(i))
                    f.Add("dir_${i}", [sum], f.intTy, params: [p])
                }
            }
            f
        }

        let f1 = makeFixture()
        let (res1, _, _) = f1.Build(workers: 1)
        let f8 = makeFixture()
        let (res8, _, _) = f8.Build(workers: 8)

        @Expect(res1.directTranslatedCount, 80)
        @Expect(res1.fallbackTranslatedCount, 0)
        @Expect(res8.directTranslatedCount, 80)
        @Expect(res8.fallbackTranslatedCount, 0)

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

    private func MakeFallbackAssignNode(f: ArenaASTFixture, name: String, value: Int64): (AstVarDecl, AstExpr) {
        let local = AstVarDecl()
        local.identifier = SrcIdentifier(name)
        local.isVar = true
        local.SetTy(f.intTy)
        local.initializer = f.Integer(0)
        // Missing AssignExpr.ty triggers fallback lowering cleanly in default mode.
        let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(value))
        return (local, assign)
    }

    @TestCase
    func parallelFallbackMultiBatchDeterminismCoversRealConstructs(): Unit {
        let totalFuncs: Int64 = 540
        let makeFixture = { =>
            let f = ArenaASTFixture()
            // Local package Object (not std.core.Object) leaves context.GetObjectTy()/GetAnyTy() == None,
            // exercising the snapshotted BaseExceptionObjectType() path under WithFunctionWorkers.
            let objectDecl = ClassDecl()
            objectDecl.identifier = SrcIdentifier("Object")
            objectDecl.body = ClassBody()
            let objectTy = ClassTy("Object", objectDecl, [])
            objectDecl.SetTy(objectTy)
            f.Publish(objectDecl, "Object")

            let callee = f.Add("shared_target", [f.Integer(7)], f.intTy)
            for (i in 0..totalFuncs) {
                let kind = i % 6
                if (kind == 0) {
                    // match (x) selector fallback
                    let x = f.Parameter("x", f.intTy)
                    let m = MatchExpr()
                    m.matchMode = true
                    m.selector = CreateRefExpr(x)
                    m.SetTy(f.intTy)
                    let c1 = MatchCase()
                    let p1 = ConstPattern()
                    p1.literal = f.Integer(i % 5)
                    p1.SetTy(f.intTy)
                    c1.patterns.add(p1)
                    c1.exprOrDecls = f.Block([f.Integer(10 + i)], f.intTy)
                    let c2 = MatchCase()
                    let p2 = WildcardPattern()
                    p2.SetTy(f.intTy)
                    c2.patterns.add(p2)
                    c2.exprOrDecls = f.Block([f.Call(callee, f.intTy, [])], f.intTy)
                    m.matchCases.add(c1)
                    m.matchCases.add(c2)
                    let (local, assign) = MakeFallbackAssignNode(f, "m_v_${i}", i)
                    f.Add("fb_match_${i}", [local, assign, m], f.intTy, params: [x])
                } else if (kind == 1) {
                    // TryExpr with MACRO_INVOKE_BODY + catch + finally + early return (maybeUnreachable)
                    let divisor = f.Parameter("d", f.intTy)
                    let tryExpr = TryExpr()
                    tryExpr.EnableAttr(AstAttr.MACRO_INVOKE_BODY)
                    tryExpr.SetTy(f.intTy)
                    let earlyRet = CreateReturnExpr(f.Binary(TokenKind.DIV, f.Integer(100 + i), CreateRefExpr(divisor)), None)
                    earlyRet.SetTy(NothingTy())
                    tryExpr.tryBlock = f.Block([earlyRet], NothingTy())
                    let pat = WildcardPattern()
                    pat.SetTy(objectTy)
                    tryExpr.catchPatterns.add(pat)
                    tryExpr.catchBlocks.add(f.Block([f.Integer(42)], f.intTy))
                    tryExpr.finallyBlock = f.Block([], f.unitTy)
                    let (local, assign) = MakeFallbackAssignNode(f, "t_v_${i}", i)
                    let fn = f.Add("fb_try_macro_${i}", [local, assign, tryExpr], f.intTy, params: [divisor])
                    earlyRet.refFuncBody = fn.funcBody
                } else if (kind == 2) {
                    // CONST function with lambda (SetCompileTimeValueFlagRecursively + ArenaCompactLambdaParams)
                    let x = f.Parameter("x", f.intTy)
                    let lamParam = f.Parameter("y", f.intTy)
                    let lamSig = FuncTy([f.intTy], f.intTy)
                    let lamParams = CreateFuncParamList(ArrayList<FuncParam>([lamParam]), None)
                    let lamBody = CreateFuncBody(ArrayList<FuncParamList>([lamParams]), None,
                        Some(f.Block([f.Binary(TokenKind.ADD, CreateRefExpr(x), CreateRefExpr(lamParam))], f.intTy)),
                        Some(lamSig))
                    let lam = LambdaExpr(lamBody)
                    lam.SetTy(lamSig)
                    let (local, assign) = MakeFallbackAssignNode(f, "c_v_${i}", i)
                    let fn = f.Add("fb_const_lam_${i}", [local, assign, lam], lamSig, params: [x])
                    fn.isConst = true
                } else if (kind == 3) {
                    // ForInExpr inside fallback function (FlatForInExpr on worker builder)
                    let (local, assign) = MakeFallbackAssignNode(f, "for_sum_${i}", i)
                    let range = RangeExpr()
                    range.startExpr = f.Integer(1)
                    range.stopExpr = f.Integer(4)
                    let binding = VarPattern(SrcIdentifier("it_${i}"), false)
                    let item = binding.varDecl.getOrThrow()
                    item.SetTy(f.intTy)
                    let loop = ForInExpr()
                    loop.pattern = binding
                    loop.SetTy(f.unitTy)
                    loop.inExpression = range
                    let acc = CreateAssignExpr(CreateRefExpr(local),
                        f.Binary(TokenKind.ADD, CreateRefExpr(local), CreateRefExpr(item)), Some(f.unitTy))
                    loop.body = f.Block([acc], f.unitTy)
                    f.Add("fb_forin_${i}", [local, assign, loop, CreateRefExpr(local)], f.intTy)
                } else if (kind == 4) {
                    // Nested generic local FuncDecl with upper bound (PrepareLoweringGenericBounds + frozenGenericBounds)
                    let gp = GenericParamDecl()
                    gp.identifier = SrcIdentifier("T_${i}")
                    gp.mangledName = "T_${i}_mangled"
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
                    let innerFn = CreateFuncDecl("nested_gen_${i}", Some(innerBody), Some(innerSig))
                    innerFn.mangledName = "nested_gen_${i}"
                    innerFn.EnableAttr(AstAttr.GENERIC)
                    let (local, assign) = MakeFallbackAssignNode(f, "g_v_${i}", i)
                    f.Add("fb_generic_nested_${i}", [local, assign, innerFn, CreateRefExpr(local)], f.intTy)
                } else {
                    // ThrowExpr inside try (maybeUnreachable + BaseExceptionObjectType)
                    let err = f.Parameter("e", objectTy)
                    let thrown = ThrowExpr()
                    thrown.expr = CreateRefExpr(err)
                    thrown.SetTy(NothingTy())
                    let tryExpr = TryExpr()
                    tryExpr.SetTy(f.intTy)
                    tryExpr.tryBlock = f.Block([thrown], NothingTy())
                    let pat = WildcardPattern()
                    pat.SetTy(objectTy)
                    tryExpr.catchPatterns.add(pat)
                    tryExpr.catchBlocks.add(f.Block([f.Integer(i)], f.intTy))
                    let (local, assign) = MakeFallbackAssignNode(f, "th_v_${i}", i)
                    f.Add("fb_throw_${i}", [local, assign, tryExpr], f.intTy, params: [err])
                }
            }
            f
        }

        let f1 = makeFixture()
        let (res1, _, _) = f1.Build(workers: 1)
        let f8 = makeFixture()
        let (res8, _, _) = f8.Build(workers: 8)

        // Multi-batch check (> 256 fallback bodies) and exact fallback/direct parity.
        @Assert(res1.fallbackTranslatedCount > 256)
        @Assert(res1.directTranslatedCount >= totalFuncs / 6)
        @Expect(res8.fallbackTranslatedCount, res1.fallbackTranslatedCount)
        @Expect(res8.directTranslatedCount, res1.directTranslatedCount)

        // Positive control: maybeUnreachable MUST be non-empty and match workers=1 identically.
        @Assert(res1.arena.maybeUnreachable.size > 0)
        @Expect(res8.arena.maybeUnreachable.size, res1.arena.maybeUnreachable.size)
        for (k in res1.arena.maybeUnreachable.keys()) {
            let v1 = res1.arena.maybeUnreachable[k]
            let v8 = res8.arena.maybeUnreachable.get(k).getOrThrow()
            @Expect(v8, v1)
        }

        // Parallel RebuildGlobalUses matches serial RebuildGlobalUses.
        @Expect(res8.arena.funcUses.size, res1.arena.funcUses.size)
        for (fnId in res1.arena.funcUses.keys()) {
            let uses1 = res1.arena.funcUses[fnId]
            let uses8 = res8.arena.funcUses.get(fnId).getOrThrow()
            @Expect(uses8.size, uses1.size)
            for (u in 0..uses1.size) {
                @Expect(uses8[u][0], uses1[u][0])
                @Expect(uses8[u][1], uses1[u][1])
            }
        }

        // Byte-for-byte wire identity between workers=1 and workers=8 across multiple batches.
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

    @TestCase
    func publishDirectDemotedBodyChecksMonoCatalogForParallelWorkers(): Unit {
        let makeFixture = { =>
            let f = ArenaASTFixture()
            let gp = GenericParamDecl()
            gp.identifier = SrcIdentifier("T")
            gp.mangledName = "T_mono"
            let t = GenericsTy("T", gp)
            gp.SetTy(t)
            let constant = f.Add("constant", [f.Integer(7)], f.intTy)
            gp.outerDecl = constant
            let generic = Generic()
            generic.typeParameters.add(gp)
            constant.EnableAttr(AstAttr.GENERIC)
            constant.funcBody.getOrThrow().generic = Some(generic)

            // Catalog specialization for constant<Int64>().
            let specSig = FuncTy([], f.intTy)
            let catalog = MonoCatalog()
            catalog.Add(MonoItem(constant, TypeSubst([(t, f.intTy)]), "constant_i64", specSig, None))
            f.ast.monoCatalog = Some(catalog)

            // Second ordinary fallback body ensures filtered.size >= 2 so workers=8 enters the parallel path.
            let (local, assign) = MakeFallbackAssignNode(f, "plain_v", 1)
            f.Add("plain_fallback", [local, assign, CreateRefExpr(local)], f.intTy)

            // Condition MatchExpr with ReturnExpr in arm passes ArenaTranslator.Prepare, then demotes
            // in ArenaTranslator.Run() (unreachable inside MatchCaseOther arm) into fallbackPending.
            let call = (f.Call(constant, f.intTy, []) as CallExpr).getOrThrow()
            let calleeRef = (call.baseFunc.getOrThrow() as RefExpr).getOrThrow()
            calleeRef.SetTy(specSig)
            calleeRef.instTys.add(f.intTy)
            let earlyRet = CreateReturnExpr(call, None)
            earlyRet.SetTy(NothingTy())
            let m = MatchExpr()
            m.SetTy(f.intTy)
            let yes = MatchCaseOther()
            yes.matchExpr = f.Boolean(true)
            yes.exprOrDecls = f.Block([earlyRet], f.intTy)
            let no = MatchCaseOther()
            no.matchExpr = WildcardExpr()
            no.exprOrDecls = f.Block([f.Integer(0)], f.intTy)
            m.matchCaseOthers.add(yes)
            m.matchCaseOthers.add(no)
            let demoted = f.Add("demoted_caller", [m], f.intTy)
            earlyRet.refFuncBody = demoted.funcBody
            f
        }

        let expected = "compatibility lowering cannot bind catalog specialization of constant"
        let err1 = try { let _ = makeFixture().Build(workers: 1); "" } catch (e: IllegalStateException) { e.message }
        let err8 = try { let _ = makeFixture().Build(workers: 8); "" } catch (e: IllegalStateException) { e.message }
        @Expect(err1, expected)
        @Expect(err8, expected)
    }
}
