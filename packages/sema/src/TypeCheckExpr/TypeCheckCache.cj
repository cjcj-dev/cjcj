package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticCache
import cjcj::sema.*

extend TypeChecker {
    private func IsNodeDesugared(node: Node): Bool {
        if (let Some(expr) <- (node as Expr)) {
            return expr.desugarExpr.isSome()
        }
        return false
    }

    private func GetDiagCacheKey(): Int64 {
        if (let Some(diagValue) <- impl.diag) {
            return DiagnosticCache.ExtractKey(diagValue)
        }
        return 0
    }

    private func ExpectedCacheMode(node: Node): Option<ASTMode> {
        if (let Some(arg) <- (node as FuncArg)) { return arg.expr.flatMap({ e => e.expectedLocalMode }) }
        if (let Some(e) <- (node as Expr)) { return e.expectedLocalMode }
        return None
    }

    internal func CacheResultMode(ctx: ASTContext, node: Node): Option<ASTMode> {
        if (!localModeEnabled) { return None }
        let value = if (let Some(arg) <- (node as FuncArg)) { arg.expr } else { node as Expr }
        if (let Some(e) <- value) {
            let receiver = GetCurFuncBody(ctx, e.scopeName).flatMap({ b => b.funcDecl })
                .map({ fd => GetReceiverMode(fd) }) ?? ASTMode.NOT
            return CallSiteMode(impl.typeManager, e, receiver, HashSet<Decl>())
        }
        return None
    }

    internal func GetCacheKeyForSyn(ctx: ASTContext, node: Node): CacheKey {
        let target = ctx.targetTypeMap.get(node)
        var key = CacheKey(target, IsNodeDesugared(node), GetDiagCacheKey())
        key.expectedMode = ExpectedCacheMode(node)
        return key
    }

    internal func GetCacheKeyForChk(_: ASTContext, node: Node, target: Ty): CacheKey {
        var key = CacheKey(Some(target), IsNodeDesugared(node), GetDiagCacheKey())
        key.expectedMode = ExpectedCacheMode(node)
        return key
    }

    internal func GetTypeCheckCache(ctx: ASTContext, node: Node): TypeCheckCache {
        if (let Some(cache) <- ctx.typeCheckCache.get(node)) {
            return cache
        }
        let newCache = TypeCheckCache()
        ctx.typeCheckCache[node] = newCache
        return newCache
    }

    private func RestoreCached(ctx: ASTContext, node: Node, cache: CacheEntry,
        recoverDiag!: Bool = true): Unit {
        if (Ty.IsInitialTy(node.GetTy())) {
            if (let Some(existing) <- ctx.typeCheckCache.get(node)) {
                existing.lastKey = None
            }
        }
        if (let Some(resultTy) <- cache.result) {
            node.SetTy(resultTy)
        } else {
            node.SetTy(Ty.GetInitialTy())
        }
        if (let Some(m) <- cache.resultMode) { node.resolvedMode = m }
        if (let Some(arg) <- (node as FuncArg)) { arg.checkedMode = cache.resultMode }
        RestoreTargets(node, cache.targets)
        if (recoverDiag) {
            if (let Some(diagValue) <- impl.diag) {
                cache.diags.Restore(diagValue)
            }
        }
    }

    private func SynthesizeAndCache(ctx: ASTContext, pos: SynPos, expr: Expr, key: CacheKey): Ty {
        let dc = DiagnosticCache()
        if (let Some(diagValue) <- impl.diag) {
            dc.ToExclude(diagValue)
        }
        let ret = Synthesize(ctx, pos, expr)
        if (let Some(diagValue2) <- impl.diag) {
            dc.BackUp(diagValue2)
        }
        var entry = CacheEntry(Ty.IsTyCorrect(ret) && dc.NoError(), Some(ret), dc, CollectTargets(expr))
        entry.resultMode = CacheResultMode(ctx, expr)
        GetTypeCheckCache(ctx, expr).PutSynCache(key, entry)
        return ret
    }

    // C++ TypeChecker.cpp:1489-1502 SynthesizeAndCache for a FuncArg node.
    private func SynthesizeAndCache(ctx: ASTContext, _: SynPos, arg: FuncArg, key: CacheKey): Ty {
        let dc = DiagnosticCache()
        if (let Some(diagValue) <- impl.diag) {
            dc.ToExclude(diagValue)
        }
        let ret = SynthesizeFuncArg(ctx, arg)
        if (let Some(diagValue2) <- impl.diag) {
            dc.BackUp(diagValue2)
        }
        var entry = CacheEntry(Ty.IsTyCorrect(ret) && dc.NoError(), Some(ret), dc, CollectTargets(arg))
        entry.resultMode = CacheResultMode(ctx, arg)
        arg.checkedMode = entry.resultMode
        GetTypeCheckCache(ctx, arg).PutSynCache(key, entry)
        return ret
    }

    private func CheckAndCache(ctx: ASTContext, target: Ty, expr: Expr, key: CacheKey): Bool {
        let dc = DiagnosticCache()
        if (let Some(diagValue) <- impl.diag) {
            dc.ToExclude(diagValue)
        }
        let ret = Check(ctx, target, expr)
        if (let Some(diagValue2) <- impl.diag) {
            dc.BackUp(diagValue2)
        }
        var entry = CacheEntry(ret, expr.GetTy(), dc, CollectTargets(expr))
        entry.resultMode = CacheResultMode(ctx, expr)
        GetTypeCheckCache(ctx, expr).PutChkCache(key, entry)
        return ret
    }

    private func CheckAndCache(ctx: ASTContext, target: Ty, arg: FuncArg, key: CacheKey): Bool {
        let dc = DiagnosticCache()
        if (let Some(diagValue) <- impl.diag) {
            dc.ToExclude(diagValue)
        }
        let argCache = GetTypeCheckCache(ctx, arg)
        argCache.lastKey = key
        let ret = ChkFuncArg(ctx, target, arg)
        if (let Some(diagValue2) <- impl.diag) {
            dc.BackUp(diagValue2)
        }
        var entry = CacheEntry(ret, arg.GetTy(), dc, CollectTargets(arg))
        entry.resultMode = CacheResultMode(ctx, arg)
        arg.checkedMode = entry.resultMode
        GetTypeCheckCache(ctx, arg).PutChkCache(key, entry)
        return ret
    }

    internal func SynthesizeWithCache(ctx: ASTContext, pos: SynPos, expr: Expr): Ty {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            return Synthesize(ctx, pos, expr)
        }
        let key = GetCacheKeyForSyn(ctx, expr)
        if (let Some(nodeCache) <- ctx.typeCheckCache.get(expr)) {
            if (let Some(cache) <- nodeCache.GetSynCache(key)) {
                RestoreCached(ctx, expr, cache)
                return cache.result ?? TypeManager.GetInvalidTy()
            }
        }
        return SynthesizeAndCache(ctx, pos, expr, key)
    }

    // C++ TypeChecker.cpp:1383-1397 SynthesizeWithCache for a FuncArg node.
    internal func SynthesizeWithCache(ctx: ASTContext, pos: SynPos, arg: FuncArg): Ty {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            return SynthesizeFuncArg(ctx, arg)
        }
        let key = GetCacheKeyForSyn(ctx, arg)
        if (let Some(nodeCache) <- ctx.typeCheckCache.get(arg)) {
            if (let Some(cache) <- nodeCache.GetSynCache(key)) {
                RestoreCached(ctx, arg, cache)
                return cache.result ?? TypeManager.GetInvalidTy()
            }
        }
        return SynthesizeAndCache(ctx, pos, arg, key)
    }

    internal func CheckWithCache(ctx: ASTContext, target: Ty, arg: FuncArg): Bool {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            GetTypeCheckCache(ctx, arg).lastKey = GetCacheKeyForChk(ctx, arg, target)
            return ChkFuncArg(ctx, target, arg)
        }
        let key = GetCacheKeyForChk(ctx, arg, target)
        if (let Some(nodeCache) <- ctx.typeCheckCache.get(arg)) {
            if (let Some(cache) <- nodeCache.GetChkCache(key)) {
                RestoreCached(ctx, arg, cache)
                return cache.successful
            }
        }
        return CheckAndCache(ctx, target, arg, key)
    }

    internal func SynthesizeWithNegCache(ctx: ASTContext, pos: SynPos, expr: Expr): Ty {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            return Synthesize(ctx, pos, expr)
        }
        let key = GetCacheKeyForSyn(ctx, expr)
        if (let Some(nodeCache) <- ctx.typeCheckCache.get(expr)) {
            if (let Some(cache) <- nodeCache.GetSynCache(key)) {
                if (!cache.successful) {
                    RestoreCached(ctx, expr, cache)
                    return cache.result ?? TypeManager.GetInvalidTy()
                }
            }
        }
        return SynthesizeAndCache(ctx, pos, expr, key)
    }

    internal func CheckWithNegCache(ctx: ASTContext, target: Ty, expr: Expr): Bool {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            return Check(ctx, target, expr)
        }
        let key = GetCacheKeyForChk(ctx, expr, target)
        if (let Some(nodeCache) <- ctx.typeCheckCache.get(expr)) {
            if (let Some(cache) <- nodeCache.GetChkCache(key)) {
                if (!cache.successful) {
                    RestoreCached(ctx, expr, cache)
                    return false
                }
            }
        }
        return CheckAndCache(ctx, target, expr, key)
    }

    internal func CheckWithEffectiveCache(ctx: ASTContext, target: Ty, arg: FuncArg,
        recoverDiag: Bool): Bool {
        if (!impl.typeManager.GetUnsolvedTyVars().isEmpty()) {
            GetTypeCheckCache(ctx, arg).lastKey = GetCacheKeyForChk(ctx, arg, target)
            return ChkFuncArg(ctx, target, arg)
        }
        let key = GetCacheKeyForChk(ctx, arg, target)
        if (!Ty.IsInitialTy(arg.GetTy())) {
            if (let Some(nodeCache) <- ctx.typeCheckCache.get(arg)) {
                if (let Some(lastKey) <- nodeCache.lastKey) {
                    if (lastKey == key) {
                        if (let Some(cache) <- nodeCache.GetChkCache(key)) {
                            RestoreCached(ctx, arg, cache, recoverDiag: recoverDiag)
                            return cache.successful
                        }
                        return CheckAndCache(ctx, target, arg, key)
                    }
                }
            }
        }
        arg.Clear()
        return CheckAndCache(ctx, target, arg, key)
    }
}
