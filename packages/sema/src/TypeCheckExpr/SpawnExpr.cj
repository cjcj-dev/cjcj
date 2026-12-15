package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.TypeManager
import cjcj::sema.TypeSubst
import cjcj::sema.FieldLookup
import cjcj::sema.LookupInfo
import cjcj::sema.Promotion
import cjcj::sema.DiagMismatchedTypes

private let SPAWN_SCHEDULER_HANDLE: String = "getSchedulerHandle"

private func DiagMismatchedSpawnArg(diag: Option<BasicDiagnosticEngine>, arg: Expr, expectedTy: Ty): Unit {
    if (!Ty.IsTyCorrect(arg.GetTy()) || !arg.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    if (let Some(diagValue) <- diag) {
        let builder = DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_mismatched_types,
            arg)
        builder.AddMainHintArguments([expectedTy.String(), (arg.GetTy() ?? TypeManager.GetInvalidTy()).String()])
        builder.Emit()
    }
}

public func CheckSpawnArgValid(typeManager: TypeManager, arg: Expr,
    threadContextTy!: Option<Ty> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    if (let Some(argTy) <- arg.GetTy()) {
        if (!Ty.IsTyCorrect(argTy)) {
            return false
        }
        if (let None <- threadContextTy) {
            if (let Some(diagValue) <- diag) {
                let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_no_core_object, arg.begin, arg.end)
                builder.Emit()
            }
            return false
        }
        let requiredTy = threadContextTy.getOrThrow()
        if (argTy.IsNothing() || !argTy.IsClassLike()) {
            DiagMismatchedSpawnArg(diag, arg, requiredTy)
            return false
        }
        if (!typeManager.IsSubtype(argTy, requiredTy)) {
            DiagMismatchedSpawnArg(diag, arg, requiredTy)
            return false
        }
        if (let Some(classLikeTy) <- (argTy as ClassLikeTy)) {
            let retTy = typeManager.GetPointerTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
            let expectedTy = typeManager.GetFunctionTy(Array<Ty>(), retTy)
            if (let Some(commonDecl) <- classLikeTy.commonDecl) {
                let decls = FieldLookup(typeManager, Some(commonDecl), SPAWN_SCHEDULER_HANDLE,
                    info: LookupInfo(file: arg.curFile))
                if (decls.size == 1 && decls[0].astKind == ASTKind.FUNC_DECL) {
                    if (let Some(methodTy) <- decls[0].GetTy()) {
                        if (typeManager.IsSubtype(methodTy, expectedTy)) {
                            return true
                        }
                    }
                }
            }
            if (let Some(diagValue2) <- diag) {
                let builder2 = DiagnoseRefactor(diagValue2, BasicDiagKindRefactor.sema_spawn_arg_invalid,
                    arg)
                builder2.Emit()
            }
        }
    }
    return false
}

public func SynSpawnExpr(typeManager: TypeManager, se: SpawnExpr,
    futureClass!: Option<ClassDecl> = None, threadContextTy!: Option<Ty> = None,
    diag!: Option<BasicDiagnosticEngine> = None): Ty {
    var isWellTyped = true
    if (let Some(argExpr) <- se.arg) {
        isWellTyped = CheckSpawnArgValid(typeManager, argExpr, threadContextTy: threadContextTy, diag: diag) &&
            isWellTyped
    }
    if (let Some(taskExpr) <- se.task) {
        if (let Some(taskTy) <- taskExpr.GetTy()) {
            if (!Ty.IsTyCorrect(taskTy) || !taskTy.IsFunc()) {
                isWellTyped = false
            } else if (let Some(funcTy) <- (taskTy as FuncTy)) {
                if (!isWellTyped) {
                    se.SetTy(TypeManager.GetInvalidTy())
                    return TypeManager.GetInvalidTy()
                }
                if (let Some(coreFuture) <- futureClass) {
                    if (let Some(futureTy) <- coreFuture.GetTy()) {
                        if (Ty.IsTyCorrect(futureTy) && futureTy.typeArgs.size == 1) {
                            if (let Some(genericTy) <- (futureTy.typeArgs[0] as GenericsTy)) {
                                let subst = TypeSubst()
                                subst.Put(genericTy, funcTy.retTy)
                                let spawnTy = typeManager.GetInstantiatedTy(futureTy, subst)
                                se.SetTy(spawnTy)
                                return spawnTy
                            }
                        }
                    }
                    se.SetTy(TypeManager.GetInvalidTy())
                    return TypeManager.GetInvalidTy()
                }
                if (let Some(diagValue) <- diag) {
                    let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_no_core_object, se.begin, se.end)
                    builder.Emit()
                }
                se.SetTy(TypeManager.GetInvalidTy())
                return TypeManager.GetInvalidTy()
            }
        } else {
            isWellTyped = false
        }
    } else {
        isWellTyped = false
    }
    se.SetTy(TypeManager.GetInvalidTy())
    return TypeManager.GetInvalidTy()
}

// C++ ChkSpawnExprSimple (SpawnExpr.cpp:70-82): IsSubtype(synTy, target).
public func ChkSpawnExpr(typeManager: TypeManager, target: Ty, se: SpawnExpr,
    futureClass!: Option<ClassDecl> = None, threadContextTy!: Option<Ty> = None): Bool {
    let synTy = SynSpawnExpr(typeManager, se, futureClass: futureClass, threadContextTy: threadContextTy)
    if (!Ty.IsTyCorrect(synTy) || !Ty.IsTyCorrect(target)) {
        se.SetTy(TypeManager.GetInvalidTy())
        return false
    }
    // C++ ChkSpawnExprSimple (SpawnExpr.cpp:70-82): IsSubtype(synTy, target).
    if (!typeManager.IsSubtype(synTy, target)) {
        se.SetTy(TypeManager.GetInvalidTy())
        return false
    }
    return true
}

extend TypeChecker {
    private func LookupCoreDeclForSpawn(ctx: ASTContext, name: String): Option<Decl> {
        let _ = ctx
        if (let Some(manager) <- impl.importManager) {
            return manager.GetCoreDecl<Decl>(name)
        }
        return None
    }

    private func LookupCoreFutureForSpawn(ctx: ASTContext): Option<ClassDecl> {
        let _ = ctx
        if (let Some(manager) <- impl.importManager) {
            return manager.GetCoreDecl<ClassDecl>("Future")
        }
        return None
    }

    private func LookupCoreThreadContextTyForSpawn(ctx: ASTContext): Option<Ty> {
        if (let Some(decl) <- LookupCoreDeclForSpawn(ctx, "ThreadContext")) {
            return decl.GetTy()
        }
        return None
    }

    internal func SynthesizeSpawnExpr(ctx: ASTContext, expr: SpawnExpr): Ty {
        var isWellTyped = true
        if (let Some(arg) <- expr.arg) {
            let _ = Synthesize(ctx, arg)
            isWellTyped = CheckSpawnArgValid(impl.typeManager, arg,
                threadContextTy: LookupCoreThreadContextTyForSpawn(ctx), diag: impl.diag) && isWellTyped
        }
        if (let Some(task) <- expr.task) {
            let taskTy = Synthesize(ctx, task)
            isWellTyped = (Ty.IsTyCorrect(taskTy) && taskTy.IsFunc()) && isWellTyped
        } else {
            isWellTyped = false
        }
        if (!isWellTyped) {
            expr.SetTy(TypeManager.GetInvalidTy())
            return TypeManager.GetInvalidTy()
        }
        let futureClass = LookupCoreFutureForSpawn(ctx)
        let spawnTy = SynSpawnExpr(impl.typeManager, expr, futureClass: futureClass,
            threadContextTy: LookupCoreThreadContextTyForSpawn(ctx), diag: impl.diag)
        return FinishSynthesize(ctx, expr, spawnTy)
    }

    private func SelectSpawnFutureTy(ctx: ASTContext, target: Ty): Option<Ty> {
        if (TypeManager.IsCoreFutureType(target)) {
            return Some(target)
        }
        if (let Some(futureClass) <- LookupCoreFutureForSpawn(ctx)) {
            if (let Some(futureTy) <- futureClass.GetTy()) {
                let fuTys = Promotion(impl.typeManager).Downgrade(futureTy, target)
                if (!fuTys.values.isEmpty()) {
                    return Some(fuTys.values[0])
                }
            }
        }
        return None
    }

    internal func CheckSpawnExprWithTarget(ctx: ASTContext, target: Ty, expr: SpawnExpr): Bool {
        if (let Some(fuTy) <- SelectSpawnFutureTy(ctx, target)) {
            if (fuTy.typeArgs.isEmpty()) {
                expr.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            var isWellTyped = true
            if (let Some(arg) <- expr.arg) {
                let _ = Synthesize(ctx, arg)
                isWellTyped = CheckSpawnArgValid(impl.typeManager, arg,
                    threadContextTy: LookupCoreThreadContextTyForSpawn(ctx), diag: impl.diag) && isWellTyped
            }
            if (let Some(task) <- expr.task) {
                let funcTy = impl.typeManager.GetFunctionTy(Array<Ty>(), fuTy.typeArgs[0])
                isWellTyped = Check(ctx, funcTy, task) && isWellTyped
            } else {
                isWellTyped = false
            }
            if (!isWellTyped) {
                expr.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            expr.SetTy(fuTy)
            return true
        }
        if (!TypeManager.IsCoreFutureType(target)) {
            if (let None <- LookupCoreFutureForSpawn(ctx)) {
                if (let Some(diagValue) <- impl.diag) {
                    let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_no_core_object, expr.begin, expr.end)
                    builder.Emit()
                }
                expr.SetTy(TypeManager.GetInvalidTy())
                return false
            }
        }
        // C++ ChkSpawnExprSimple: IsSubtype(se.GetTy(), &tgtTy) — leaf=syn, root=target
        // (SpawnExpr.cpp:70-82). Wrong order blocks Option-box of Future (WarmupCache).
        let synTy = SynthesizeSpawnExpr(ctx, expr)
        if (Ty.IsTyCorrect(synTy)) {
            if (impl.typeManager.IsSubtype(synTy, target)) {
                return true
            }
            if (let Some(diagValue) <- impl.diag) {
                DiagMismatchedTypes(diagValue, expr, target)
            }
        }
        expr.SetTy(TypeManager.GetInvalidTy())
        return false
    }
}
