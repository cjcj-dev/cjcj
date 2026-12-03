package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    CreateAssignExpr, CreateFuncDecl, CreateRefExpr,
    SrcIdentifier, TokenKind, VarDecl as AstVarDecl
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
    func translateFunctionBodiesMixedDirectAndFallbackIsDeterministicAcrossWorkers(): Unit {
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

        @Expect(res1.directTranslatedCount, 70)
        @Expect(res1.fallbackTranslatedCount, 10)
        @Expect(res8.directTranslatedCount, 70)
        @Expect(res8.fallbackTranslatedCount, 10)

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
