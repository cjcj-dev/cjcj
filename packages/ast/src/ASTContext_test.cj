package cjcj::ast

import cjcj::basic.DiagnosticCache
import std.collection.ArrayList
import std.sync.Barrier
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class TypeCheckCacheRetirementTest {
    @TestCase
    public func releaseReplacesGrownMapAndLeavesFreshMapWritable(): Unit {
        let context = ASTContext(Package())
        let old = context.typeCheckCache
        let key = Node()
        context.AssignNodeId(key)
        old[key] = TypeCheckCache()
        for (_ in 0..256) {
            let node = Node()
            context.AssignNodeId(node)
            old[node] = TypeCheckCache()
        }
        @Assert(old.capacity >= 257)
        @Assert(old.contains(key))

        context.ReleaseTypeCheckCache()
        @Expect(refEq(context.typeCheckCache, old), false)
        @Expect(context.typeCheckCache.capacity, 0)
        @Expect(context.typeCheckCache.contains(key), false)
        context.typeCheckCache[key] = TypeCheckCache()
        @Expect(context.typeCheckCache.contains(key), true)
    }

    @TestCase
    public func clearsIndividualCacheEntriesAndLeavesOtherFacts(): Unit {
        let context = ASTContext(Package())
        let node = Node()
        let other = Node()
        context.typeCheckCache[node] = TypeCheckCache()
        context.typeCheckCache[other] = TypeCheckCache()
        context.targetTypeMap[node] = Ty.GetInitialTy()
        context.ClearTypeCheckCache(node)
        @Expect(context.typeCheckCache.contains(node), false)
        @Expect(context.typeCheckCache.contains(other), true)
        @Expect(context.HasTargetTy(node), true)
        context.RemoveTypeCheckCache(other)
        @Expect(context.typeCheckCache.contains(other), false)
        context.typeCheckCache[other] = TypeCheckCache()
        @Expect(context.typeCheckCache.contains(other), true)
    }

    @TestCase
    public func lazyTypeCheckCacheDefersHashMapsUntilCached(): Unit {
        let context = ASTContext(Package())
        let expr = RefExpr()
        expr.SetTy(Ty.GetInitialTy())
        let key = CacheKey(None, false, 7)

        context.SkipSynForCorrectTy(expr)
        let cache = context.typeCheckCache.get(expr).getOrThrow()
        @Expect(cache.lastKey.isSome(), true)
        @Expect(cache.HasSynCache(), false)
        @Expect(cache.HasChkCache(), false)
        @Expect(cache.GetSynCache(key).isNone(), true)
        @Expect(cache.GetChkCache(key).isNone(), true)
        @Expect(cache.HasSynCache(), false)
        @Expect(cache.HasChkCache(), false)

        let synEntry = CacheEntry(true, Some(Ty.GetInitialTy()), DiagnosticCache(), TargetCache())
        cache.PutSynCache(key, synEntry)
        @Expect(cache.HasSynCache(), true)
        @Expect(cache.HasChkCache(), false)
        @Expect(cache.GetSynCache(key).getOrThrow().successful, true)

        let chkEntry = CacheEntry(false, None, DiagnosticCache(), TargetCache())
        cache.PutChkCache(key, chkEntry)
        @Expect(cache.HasChkCache(), true)
        @Expect(cache.GetChkCache(key).getOrThrow().successful, false)
    }

    @TestCase
    public func takeBodyEditsDropsPerBodyTypeCheckCacheWhenDisabled(): Unit {
        let parent = ASTContext(Package())
        let node = Node()
        parent.AssignNodeId(node)
        let body = parent.ForkForBodyOverlay()
        let ty = Ty.GetInitialTy()

        body.typeCheckCache[node] = TypeCheckCache()
        body.lastTargetTypeMap[node] = ty
        body.funcArgReachable[node] = true

        let replay = body.TakeBodyEdits(replayTypeCheckCache: false)
        @Expect(body.typeCheckCache.contains(node), false)
        @Expect(body.lastTargetTypeMap.contains(node), false)
        @Expect(body.funcArgReachable.contains(node), false)

        replay(parent)
        @Expect(parent.typeCheckCache.contains(node), false)
        @Expect(parent.lastTargetTypeMap.contains(node), false)
        @Expect(parent.funcArgReachable[node], true)
    }

    @TestCase
    public func getDeclsByNameMissReturnsEmptyWithoutAllocatingPerMiss(): Unit {
        let context = ASTContext(Package())
        let first = context.GetDeclsByName(Names("missing", TOPLEVEL_SCOPE_NAME))
        let second = context.GetDeclsByName(Names("alsoMissing", TOPLEVEL_SCOPE_NAME))
        @Expect(first.isEmpty(), true)
        @Expect(second.isEmpty(), true)
        @Expect(refEq(first, second), true)
    }
}

@Test
public class OuterVarPatternIndexTest {
    @TestCase
    public func indexesPatternDeclarationsByIdentityAndResets(): Unit {
        let context = ASTContext(Package())
        let variable = VarDecl()
        let first = VarWithPatternDecl()
        let second = VarWithPatternDecl()

        @Expect(refEq(context.GetOuterVarDeclAbstract(variable), variable), true)
        context.StoreOuterVarWithPatternDecl(variable, first)
        @Expect(refEq(context.GetOuterVarDeclAbstract(variable), first), true)
        context.StoreOuterVarWithPatternDecl(variable, second)
        @Expect(refEq(context.GetOuterVarDeclAbstract(variable), second), true)

        let overlay = context.ForkForBodyOverlay()
        @Expect(refEq(overlay.GetOuterVarDeclAbstract(variable), second), true)
        context.Reset()
        @Expect(refEq(context.GetOuterVarDeclAbstract(variable), variable), true)
    }
}

@Test
public class ASTContextNodeFactsTest {
    @TestCase
    public func reachabilityDistinguishesAbsentFalseAndTrueAcrossWords(): Unit {
        let context = ASTContext(Package())
        let first = Node()
        let facts = context.funcArgReachable
        @Expect(context.GetNodeId(first).raw, NodeId.INVALID.raw)
        @Expect(facts.get(first).isNone(), true)
        context.AssignNodeId(first)
        facts[first] = false
        @Expect(context.GetNodeId(first).raw, 0u32)
        @Expect(facts.get(first).getOrThrow(), false)
        @Expect(facts.contains(first), true)

        for (_ in 1..63) {
            context.AssignNodeId(Node())
        }
        let lastInWord = Node()
        let nextWord = Node()
        context.AssignNodeId(lastInWord)
        context.AssignNodeId(nextWord)
        facts[lastInWord] = false
        facts[nextWord] = true
        @Expect(context.GetNodeId(lastInWord).raw, 63u32)
        @Expect(context.GetNodeId(nextWord).raw, 64u32)
        facts[first] = true
        @Expect(facts[first], true)
        facts[first] = false
        @Expect(facts.remove(first).getOrThrow(), false)
        @Expect(facts.get(first).isNone(), true)
        @Expect(facts[lastInWord], false)
        @Expect(facts[nextWord], true)
        facts.clear()
        @Expect(facts.contains(nextWord), false)
        facts[nextWord] = false
        @Expect(facts[nextWord], false)
    }

    @TestCase
    public func descendingWritesStayWithinDenseCapacity(): Unit {
        let context = ASTContext(Package())
        let keys = Array<Node>(12, { _ =>
            let first = Node()
            context.AssignNodeId(first)
            context.funcArgReachable[first] = true
            for (_ in 1..64) {
                context.AssignNodeId(Node())
            }
            first
        })
        let cache = context.typeCheckCache
        for (offset in 1..=keys.size) {
            cache[keys[keys.size - offset]] = TypeCheckCache()
        }
        @Expect(cache.capacity <= 16 * 64, true)
        for (key in keys) {
            @Expect(cache.contains(key), true)
        }
    }

    @TestCase
    public func identicalLocalIdsStayIsolatedAcrossOwners(): Unit {
        let left = ASTContext(Package())
        let right = ASTContext(Package())
        let local = VarDecl()
        let foreignNode = VarDecl()
        let localCache = TypeCheckCache()
        let foreignCache = TypeCheckCache()
        left.AssignNodeId(local)
        right.AssignNodeId(foreignNode)
        left.typeCheckCache[local] = localCache
        right.typeCheckCache[foreignNode] = foreignCache
        @Assert(left.GetDeclId(local).raw, 0u32)
        @Assert(right.GetDeclId(foreignNode).raw, 0u32)
        @Expect(left.GetDeclId(foreignNode).raw, DeclId.INVALID.raw)
        @Expect(left.typeCheckCache.contains(foreignNode), false)
        left.typeCheckCache[foreignNode] = foreignCache
        @Expect(refEq(left.typeCheckCache[foreignNode], foreignCache), true)
        @Expect(refEq(left.typeCheckCache[local], localCache), true)
        left.RemoveTypeCheckCache(foreignNode)
        @Expect(left.typeCheckCache.contains(foreignNode), false)
        @Expect(right.typeCheckCache.contains(foreignNode), true)

        left.funcArgReachable[local] = false
        @Assert(left.funcArgReachable.contains(foreignNode), false)
        left.funcArgReachable[foreignNode] = true
        @Expect(left.funcArgReachable[local], false)
        @Expect(left.funcArgReachable[foreignNode], true)
        @Expect(right.funcArgReachable.contains(foreignNode), false)

        let body = left.ForkForBodyOverlay()
        body.typeCheckCache[local] = localCache
        body.funcArgReachable[local] = true
        body.TakeBodyEdits()(right)
        @Expect(refEq(right.typeCheckCache[foreignNode], foreignCache), true)
        @Expect(refEq(right.typeCheckCache[local], localCache), true)
        @Expect(right.funcArgReachable[local], true)
        @Expect(right.funcArgReachable.contains(foreignNode), false)
        right.ReleaseTypeCheckCache()
        @Expect(right.typeCheckCache.contains(local), false)
        @Expect(right.typeCheckCache.contains(foreignNode), false)
    }

    @TestCase
    public func packageAssignmentSurvivesForeignFactWrites(): Unit {
        let pkg = Package("source")
        let file = File()
        let node = VarDecl()
        file.decls.add(node)
        pkg.files.add(file)
        let source = ASTContext(pkg)
        let other = ASTContext(Package("other"))
        let sourceCache = TypeCheckCache()
        let otherCache = TypeCheckCache()
        other.typeCheckCache[node] = otherCache
        source.typeCheckCache[node] = sourceCache
        source.funcArgReachable[node] = false
        let overlay = source.ForkForBodyOverlay()
        overlay.funcArgReachable[node] = false
        source.AssignPackageNodeIds(pkg)

        let id = source.GetNodeId(node).raw
        @Assert(id != NodeId.INVALID.raw)
        @Expect(source.typeCheckCache.capacity > Int64(id), true)
        @Expect(other.typeCheckCache.capacity, 0)
        @Expect(refEq(source.typeCheckCache[node], sourceCache), true)
        @Expect(refEq(other.typeCheckCache[node], otherCache), true)
        source.funcArgReachable[node] = true
        @Expect(overlay.funcArgReachable[node], false)
        @Expect(source.funcArgReachable[node], true)
        other.typeCheckCache[node] = TypeCheckCache()
        @Expect(source.GetNodeId(node).raw, id)
        @Expect(other.GetNodeId(node).raw, NodeId.INVALID.raw)
        other.RemoveTypeCheckCache(node)
        @Expect(other.typeCheckCache.contains(node), false)
        @Expect(refEq(source.typeCheckCache[node], sourceCache), true)
    }

    @TestCase
    public func packageAssignmentIncludesTypeAliasModifiers(): Unit {
        let pkg = Package("source")
        let file = File()
        let alias = TypeAliasDecl()
        alias.modifiers.add(Modifier(TokenKind.PUBLIC, DEFAULT_POSITION))
        file.decls.add(alias)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)

        ctx.AssignPackageNodeIds(pkg)

        @Expect(ctx.GetNodeId(alias.modifiers[0]).raw != NodeId.INVALID.raw)
        @Expect(ctx.GetDeclId(alias).raw != DeclId.INVALID.raw)
    }

    @TestCase
    public func packageAssignmentIncludesThisParam(): Unit {
        let pkg = Package("source")
        let file = File()
        let decl = FuncDecl()
        let body = FuncBody()
        let params = FuncParamList()
        let receiver = ThisParam()
        let typeNode = RefType()
        let annotation = Annotation()
        let condition = RefExpr()
        annotation.condExpr = Some(condition)
        receiver.annotations.add(annotation)
        receiver.typeNode = Some(typeNode)
        receiver.modifiers.add(Modifier(TokenKind.PUBLIC, DEFAULT_POSITION))
        params.thisParam = Some(receiver)
        body.paramLists.add(params)
        decl.funcBody = Some(body)
        file.decls.add(decl)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)

        ctx.AssignPackageNodeIds(pkg)

        @Assert(ctx.GetDeclId(receiver).raw != DeclId.INVALID.raw)
        @Expect(ctx.GetNodeId(receiver).raw != NodeId.INVALID.raw)
        @Expect(ctx.GetNodeId(typeNode).raw != NodeId.INVALID.raw)
        @Expect(ctx.GetNodeId(annotation).raw != NodeId.INVALID.raw)
        @Expect(ctx.GetNodeId(condition).raw != NodeId.INVALID.raw)
        @Expect(ctx.GetNodeId(receiver.modifiers[0]).raw != NodeId.INVALID.raw)
    }

    @TestCase
    public func subtreeAssignmentRejectsForeignPackage(): Unit {
        let pkgA = Package("a")
        let pkgB = Package("b")
        let file = File()
        let alias = TypeAliasDecl()
        alias.modifiers.add(Modifier(TokenKind.PUBLIC, DEFAULT_POSITION))
        file.decls.add(alias)
        let decl = FuncDecl()
        let funcBody = FuncBody()
        let block = Block()
        block.body.add(RefExpr())
        funcBody.body = Some(block)
        decl.funcBody = Some(funcBody)
        file.decls.add(decl)
        pkgB.files.add(file)
        let ctxA = ASTContext(pkgA)
        let ctxB = ASTContext(pkgB)

        ctxA.AssignOwnedSubtreeNodeIds(alias)
        ctxA.AssignOwnedSubtreeNodeIds(pkgB)
        @Expect(ctxA.GetNodeId(pkgB).raw, NodeId.INVALID.raw)
        @Expect(ctxA.GetNodeId(alias).raw, NodeId.INVALID.raw)
        @Expect(ctxA.GetNodeId(alias.modifiers[0]).raw, NodeId.INVALID.raw)

        ctxB.AssignPackageNodeIds(pkgB)

        @Expect(ctxB.GetDeclId(alias).raw != DeclId.INVALID.raw)
        @Expect(ctxB.GetNodeId(alias.modifiers[0]).raw != NodeId.INVALID.raw)
        @Assert(ctxB.GetNodeId(funcBody).raw != NodeId.INVALID.raw)
        let snapshot = (ASTCloner.Clone(block) as Block).getOrThrow()
        funcBody.body = Some(snapshot)
        @Expect(ctxB.GetNodeId(snapshot).raw, NodeId.INVALID.raw)
        ctxB.AssignOwnedSubtreeNodeIds(funcBody)
        @Expect(ctxB.GetNodeId(snapshot).raw != NodeId.INVALID.raw)
        @Expect(ctxB.GetNodeId(snapshot.body[0]).raw != NodeId.INVALID.raw)
    }

    @TestCase
    public func packageAssignmentPromotesFactsBeforeVisiting(): Unit {
        let pkg = Package("source")
        let file = File()
        let node = VarDecl()
        file.decls.add(node)
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        ctx.funcArgReachable[node] = false

        ctx.AssignPackageNodeIds(pkg, visit: { current: Node =>
            if (current.objectId == node.objectId) {
                @Expect(ctx.funcArgReachable.get(node), Some(false))
                ctx.funcArgReachable[node] = true
            }
        })

        @Expect(ctx.funcArgReachable.get(node), Some(true))
    }

    @TestCase
    public func bodyOverlaysKeepFarApartEditsSparse(): Unit {
        let parent = ASTContext(Package())
        let first = Node()
        let last = Node()
        parent.AssignNodeId(first)
        for (_ in 1..50000) { parent.AssignNodeId(Node()) }
        parent.AssignNodeId(last)
        @Assert(parent.GetNodeId(first).raw, 0u32)
        @Assert(parent.GetNodeId(last).raw, 50000u32)

        let ty = Ty.GetInitialTy()
        let overlays = ArrayList<ASTContext>()
        for (_ in 0..500) {
            let body = parent.ForkForBodyOverlay()
            for (node in [first, last]) {
                body.targetTypeMap[node] = ty
                body.lastTargetTypeMap[node] = ty
                body.typeCheckCache[node] = TypeCheckCache()
                body.funcArgReachable[node] = node == last
            }
            overlays.add(body)
        }
        for (body in overlays) {
            @Expect(body.targetTypeMap.capacity, 0)
            @Expect(body.lastTargetTypeMap.capacity, 0)
            @Expect(body.typeCheckCache.capacity, 0)
            @Expect(body.funcArgReachable.capacity, 0)
            @Expect(body.funcArgReachable[first], false)
            @Expect(body.funcArgReachable[last], true)
            body.TakeBodyEdits()(parent)
        }
        @Expect(parent.funcArgReachable[first], false)
        @Expect(parent.funcArgReachable[last], true)
        @Expect(parent.lastTargetTypeMap.contains(last), true)
        @Expect(parent.typeCheckCache.contains(last), true)
    }

    @TestCase
    public func bodyWorkersWritePrivateWordsAndReplayInOrder(): Unit {
        let parent = ASTContext(Package())
        let left = parent.ForkForBodyOverlay()
        let right = parent.ForkForBodyOverlay()
        let leftNode = Node()
        let rightNode = Node()
        let shared = Node()
        let synthesized = Node()
        parent.AssignNodeId(leftNode)
        parent.AssignNodeId(rightNode)
        parent.AssignNodeId(shared)
        let ty = Ty.GetInitialTy()
        let start = Barrier(2)

        let leftTask = spawn {
            start.wait()
            left.funcArgReachable[shared] = true
            left.funcArgReachable[leftNode] = false
            left.typeCheckCache[leftNode] = TypeCheckCache()
            left.lastTargetTypeMap[leftNode] = ty
            left.targetTypeMap[leftNode] = ty
            left.funcArgReachable[synthesized] = true
        }
        let rightTask = spawn {
            start.wait()
            right.funcArgReachable[shared] = false
            right.funcArgReachable[rightNode] = true
            right.typeCheckCache[rightNode] = TypeCheckCache()
        }
        leftTask.get()
        rightTask.get()

        @Assert(parent.GetNodeId(shared).raw < 64u32)
        @Assert(parent.GetNodeId(leftNode).raw < 64u32)
        @Assert(parent.GetNodeId(rightNode).raw < 64u32)
        @Expect(left.funcArgReachable[shared], true)
        @Expect(right.funcArgReachable[shared], false)
        @Expect(left.funcArgReachable.contains(rightNode), false)
        @Expect(right.funcArgReachable.contains(leftNode), false)
        @Expect(parent.funcArgReachable.contains(shared), false)
        @Expect(parent.typeCheckCache.contains(leftNode), false)
        @Expect(parent.GetNodeId(synthesized).raw, NodeId.INVALID.raw)

        let publishLeft = left.TakeBodyEdits()
        let publishRight = right.TakeBodyEdits()
        @Expect(left.funcArgReachable.contains(shared), false)
        @Expect(left.typeCheckCache.contains(leftNode), false)
        @Expect(left.lastTargetTypeMap.contains(leftNode), false)
        @Expect(left.targetTypeMap.contains(leftNode), false)
        left.funcArgReachable[leftNode] = true
        publishLeft(parent)
        @Expect(parent.funcArgReachable[shared], true)
        publishRight(parent)
        @Expect(parent.funcArgReachable[shared], false)
        @Expect(parent.funcArgReachable[leftNode], false)
        @Expect(parent.funcArgReachable[rightNode], true)
        @Expect(parent.typeCheckCache.contains(leftNode), true)
        @Expect(parent.typeCheckCache.contains(rightNode), true)
        @Expect(parent.lastTargetTypeMap.contains(leftNode), true)
        @Expect(parent.targetTypeMap.contains(leftNode), false)
        @Expect(parent.funcArgReachable[synthesized], true)
    }

    @TestCase
    public func bodyOverlaySharesDeclarationTablesAndKeepsFactsLocal(): Unit {
        let pkg = Package()
        let file = File()
        let decl = VarDecl()
        file.decls.add(decl)
        pkg.files.add(file)
        let parent = ASTContext(pkg)
        parent.AssignPackageNodeIds(pkg)
        parent.resolvedImportPackageNameMap[decl] = ("example", false)
        let subtypes = ArrayList<Decl>()
        subtypes.add(VarDecl())
        parent.subtypeDeclsMap[decl] = subtypes
        parent.funcArgReachable[decl] = false
        parent.targetTypeMap[decl] = Ty.GetInitialTy()
        let fork = parent.ForkForBodyOverlay()
        @Expect(fork.resolvedImportPackageNameMap[decl][0], "example")
        @Expect(fork.resolvedImportPackageNameMap[decl][1], false)
        @Expect(refEq(fork.subtypeDeclsMap[decl], subtypes))
        @Expect(!fork.targetTypeMap.contains(decl))
        fork.funcArgReachable[decl] = true
        @Expect(!parent.funcArgReachable[decl])
        let replay = fork.TakeBodyEdits()
        replay(parent)
        @Expect(parent.funcArgReachable[decl])
    }
}
