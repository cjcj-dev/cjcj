package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{FFICreateOptionNoneRef, FFICreateOptionSomeCall, FFIGetOptionTy, CreateType,
    WithinFile}
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, V_COMPILER}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:29-40.
private func ShouldDesugarTypecheck(typeNode: Type, expr: Expr): Bool {
    let castTarget = Ty.GetDeclOfTy(typeNode.GetTy()) ?? return false
    let objTarget = Ty.GetDeclOfTy(expr.GetTy()) ?? return false
    let castDecl = (castTarget as ClassLikeDecl) ?? return false
    objTarget is ClassLikeDecl && castDecl.TestAnyAttr(Attribute.OBJ_C_EXPORT, Attribute.OBJ_C_FOREIGN)
}

private func CreateRuntimeTypeCheck(ctx: InteropContext, kind: TypeKind, name: String,
    pattern: VarPattern, file: Option<File>): Option<Expr> {
    let handle = { => ctx.factory.CreateNativeHandleExpr(
        WithinFile<RefExpr>(CreateRefExpr(pattern.varDecl.getOrThrow()), file)) }
    match (kind) {
        case TypeKind.TYPE_CLASS =>
            Some(ctx.factory.CreateObjCIsKindOfClassCall(handle(), ctx.factory.CreateGetCachedClassAccess(name, file), file))
        case TypeKind.TYPE_INTERFACE =>
            Some(ctx.factory.CreateObjCConformsToProtocolCall(handle(), ctx.factory.CreateGetProtoCall(name, file), file))
        case _ => None
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:42-112.
private func DesugarIsExpr(ctx: InteropContext, expr: IsExpr): Unit {
    let isType = expr.isType.getOrThrow()
    let leftExpr = expr.leftExpr.getOrThrow()
    if (!ShouldDesugarTypecheck(isType, leftExpr)) {
        return
    }

    let classLikeTy = (isType.GetTy().getOrThrow() as ClassLikeTy).getOrThrow()
    let typeDecl = classLikeTy.commonDecl.getOrThrow()
    let targetName = NameGenerator.GetObjCDeclName(typeDecl)
    if (IsObjCId(typeDecl)) {
        return
    }

    let curFile = expr.curFile
    CJC_NULLPTR_CHECK(curFile)
    let boolTy = TypeManager.GetBoolTy()
    CJC_ASSERT(expr.desugarExpr.isNone())
    let objCIdDecl = ctx.bridge.GetObjCIdDecl().getOrThrow()
    let falseLit = CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy)
    let trueLit = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy)
    let matchCases = ArrayList<MatchCase>()

    let originalTypePattern = CreateTypePattern(WildcardPattern(), CreateType(classLikeTy), leftExpr)
    originalTypePattern.needRuntimeTypeCheck = true
    originalTypePattern.matchBeforeRuntime = false
    matchCases.add(CreateMatchCase(originalTypePattern, trueLit))

    let checkVarPattern = WithinFile<VarPattern>(CreateVarPattern(V_COMPILER, Some(objCIdDecl.GetTy().getOrThrow())),
        curFile)
    checkVarPattern.varDecl.getOrThrow().curFile = curFile
    let objCIdType = CreateType(objCIdDecl.GetTy().getOrThrow())
    let checkCall = CreateRuntimeTypeCheck(ctx, isType.TyKind(), targetName, checkVarPattern, curFile) ?? return ()
    let checkTypePattern = CreateTypePattern(checkVarPattern, objCIdType, leftExpr)
    checkTypePattern.needRuntimeTypeCheck = true
    checkTypePattern.matchBeforeRuntime = false
    matchCases.add(CreateMatchCase(checkTypePattern, checkCall))
    matchCases.add(CreateMatchCase(WildcardPattern(), falseLit))
    expr.desugarExpr = WithinFile<MatchExpr>(CreateMatchExpr(leftExpr, matchCases, boolTy), curFile)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:114-200.
private func DesugarAsExpr(ctx: InteropContext, expr: AsExpr): Unit {
    let asType = expr.asType.getOrThrow()
    let leftExpr = expr.leftExpr.getOrThrow()
    if (!ShouldDesugarTypecheck(asType, leftExpr)) {
        return
    }

    let curFile = expr.curFile
    CJC_NULLPTR_CHECK(curFile)
    CJC_ASSERT(expr.desugarExpr.isNone())
    let castTy = asType.GetTy().getOrThrow()
    let classLikeTy = (castTy as ClassLikeTy).getOrThrow()
    let typeDecl = classLikeTy.commonDecl.getOrThrow()
    if (IsObjCId(typeDecl)) {
        return
    }

    let objCIdDecl = ctx.bridge.GetObjCIdDecl().getOrThrow()
    let castResultTy = FFIGetOptionTy(ctx.importManager, ctx.typeManager, castTy)
    let targetName = NameGenerator.GetObjCDeclName(typeDecl)
    let matchCases = ArrayList<MatchCase>()

    let originalVarPattern = WithinFile<VarPattern>(CreateVarPattern(V_COMPILER, Some(castTy)), curFile)
    let originalBranch = FFICreateOptionSomeCall(ctx.importManager, ctx.typeManager,
        WithinFile<RefExpr>(CreateRefExpr(originalVarPattern.varDecl.getOrThrow()), curFile), castTy)
    let originalTypePattern = CreateTypePattern(originalVarPattern, CreateType(castTy), leftExpr)
    originalTypePattern.needRuntimeTypeCheck = true
    originalTypePattern.matchBeforeRuntime = false
    matchCases.add(CreateMatchCase(originalTypePattern, originalBranch))

    let objCIdVarPattern = WithinFile<VarPattern>(
        CreateVarPattern(V_COMPILER, Some(objCIdDecl.GetTy().getOrThrow())), curFile)
    objCIdVarPattern.varDecl.getOrThrow().curFile = curFile
    let checkCall = CreateRuntimeTypeCheck(ctx, asType.TyKind(), targetName, objCIdVarPattern, curFile) ?? return ()
    let nativeHandle = ctx.factory.CreateNativeHandleExpr(
        WithinFile<RefExpr>(CreateRefExpr(objCIdVarPattern.varDecl.getOrThrow()), curFile))
    let objCIdTypePattern = CreateTypePattern(
        objCIdVarPattern, CreateType(objCIdDecl.GetTy().getOrThrow()), leftExpr)
    objCIdTypePattern.needRuntimeTypeCheck = true
    objCIdTypePattern.matchBeforeRuntime = false
    let objCIdBranch = ctx.factory.WrapEntity(nativeHandle, castResultTy, withRetain: Retain.RETAINED)
    let objCIdMatchCase = CreateMatchCase(objCIdTypePattern, objCIdBranch)
    objCIdMatchCase.patternGuard = checkCall
    matchCases.add(objCIdMatchCase)
    matchCases.add(CreateMatchCase(WildcardPattern(), FFICreateOptionNoneRef(ctx.importManager, ctx.typeManager, classLikeTy)))
    expr.desugarExpr = WithinFile<MatchExpr>(CreateMatchExpr(leftExpr, matchCases, castResultTy), curFile)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:202-221.
private func CollectTypePatternWithObjCClass(_: InteropContext, pattern: Pattern): ArrayList<TypePattern> {
    let result = ArrayList<TypePattern>()
    let walker = Walker(pattern, visitPre: { node: Node =>
        if (let Some(typePattern) <- (node as TypePattern)) {
            let decl = Ty.GetDeclOfTy(typePattern.typeNode.getOrThrow().GetTy())
            if (let Some(value) <- decl) {
                if (value.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT) &&
                    !IsObjCId(value)) {
                    result.add(typePattern)
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
    return result
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:223-247.
private func CollectTypePatternWithObjCClass(
    ctx: InteropContext, patterns: ArrayList<Pattern>): ArrayList<TypePattern> {
    let result = ArrayList<TypePattern>()
    var multipleTypePatterns = false
    for (pattern in patterns) {
        if (let Some(typePattern) <- (pattern as TypePattern)) {
            if (multipleTypePatterns) {
                DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_interop_not_supported, typePattern,
                    "multiple type patterns inside match case (_: A | _: B)").Emit()
                return ArrayList<TypePattern>()
            } else {
                multipleTypePatterns = true
            }
        }
        for (typePattern in CollectTypePatternWithObjCClass(ctx, pattern)) {
            result.add(typePattern)
        }
    }
    return result
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:249-258.
private func CreateTmpVarPattern(ty: Ty): VarPattern {
    let variable = CreateTmpVarDecl()
    let varPattern = VarPattern()
    variable.parentPattern = varPattern
    variable.SetTy(ty)
    varPattern.SetTy(ty)
    varPattern.varDecl = variable
    return varPattern
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:260-294.
private func CastAndSubstituteVars(
    ctx: InteropContext, expr: Expr, patternVars: ArrayList<(VarDecl, Ty)>): Block {
    let curFile = expr.curFile
    let varsBlock = WithinFile<Block>(Block(), curFile)
    let varsMapping = HashMap<Decl, Decl>()
    for ((varDecl, castTy) in patternVars) {
        let castDecl = (Ty.GetDeclOfTy(Some(castTy)).getOrThrow() as ClassLikeDecl).getOrThrow()
        let nativeHandle = ctx.factory.CreateNativeHandleExpr(
            WithinFile<RefExpr>(CreateRefExpr(varDecl), curFile))
        let initializer = ctx.factory.WrapEntity(nativeHandle, castTy, withRetain: Retain.RETAINED)
        let castedVar = WithinFile<VarDecl>(CreateTmpVarDecl(
            Some(CreateType(castDecl.GetTy().getOrThrow())), Some(initializer)), curFile)
        varsMapping[varDecl] = castedVar
        varsBlock.body.add(castedVar)
    }

    let walker = Walker(expr, visitPre: { node: Node =>
        if (let Some(refExpr) <- (node as RefExpr)) {
            if (let Some(target) <- refExpr.ref.target) {
                if (let Some(castedVar) <- varsMapping.get(target)) {
                    refExpr.ref.identifier = castedVar.identifier
                    refExpr.ref.target = castedVar
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
    return varsBlock
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:296-372.
private func DesugarMatchCaseExpr(ctx: InteropContext, expr: MatchCase): Unit {
    let typePatterns = CollectTypePatternWithObjCClass(ctx, expr.patterns)
    if (typePatterns.isEmpty()) {
        return
    }

    let objCIdDecl = ctx.bridge.GetObjCIdDecl().getOrThrow()
    let interopGuards = ArrayList<Expr>()
    let patternVars = ArrayList<(VarDecl, Ty)>()
    for (typePattern in typePatterns) {
        if (typePattern.pattern.getOrThrow() is WildcardPattern) {
            typePattern.pattern = CreateTmpVarPattern(typePattern.typeNode.getOrThrow().GetTy().getOrThrow())
            typePattern.pattern.getOrThrow().curFile = expr.curFile
        }

        let varPattern = (typePattern.pattern.getOrThrow() as VarPattern).getOrThrow()
        let originalTy = varPattern.GetTy().getOrThrow()
        let classLikeTy = (originalTy as ClassLikeTy).getOrThrow()
        let targetName = NameGenerator.GetObjCDeclName(classLikeTy.commonDecl.getOrThrow())
        typePattern.typeNode = CreateType(objCIdDecl.GetTy().getOrThrow())
        varPattern.SetTy(objCIdDecl.GetTy().getOrThrow())
        varPattern.varDecl.getOrThrow().SetTy(objCIdDecl.GetTy().getOrThrow())
        patternVars.add((varPattern.varDecl.getOrThrow(), originalTy))

        let checkCall = CreateRuntimeTypeCheck(ctx, originalTy.kind, targetName, varPattern, expr.curFile) ?? return ()
        interopGuards.add(checkCall)
    }

    var guard: Expr
    if (let Some(patternGuard) <- expr.patternGuard) {
        let guardVarsBlock = CastAndSubstituteVars(ctx, patternGuard, patternVars)
        guard = (ASTCloner.Clone(patternGuard) as Expr).getOrThrow()
        guardVarsBlock.body.add(patternGuard)
        guardVarsBlock.SetTy(guard.GetTy().getOrThrow())
        guard.desugarExpr = guardVarsBlock
    } else {
        guard = interopGuards.remove(at: interopGuards.size - 1)
    }

    while (!interopGuards.isEmpty()) {
        guard = CreateBinaryExpr(interopGuards.remove(at: interopGuards.size - 1), guard, TokenKind.AND)
    }
    expr.patternGuard = guard
    let originalBody = expr.exprOrDecls.getOrThrow()
    let bodyVarsBlock = CastAndSubstituteVars(ctx, originalBody, patternVars)
    bodyVarsBlock.SetTy(originalBody.GetTy().getOrThrow())
    bodyVarsBlock.body.add(all: originalBody.body)

    expr.exprOrDecls = bodyVarsBlock
}

// An if-let and a while-let need the same runtime guard and local casts.
private func DesugarLetCondition(ctx: InteropContext, condition: Expr, body: Option<Block>,
    file: Option<File>): Option<(Expr, Block)> {
    let letPattern = (condition as LetPatternDestructor) ?? return None
    let typePatterns = CollectTypePatternWithObjCClass(ctx, letPattern.patterns)
    if (typePatterns.isEmpty()) { return None }
    CJC_ASSERT(typePatterns.size == 1)
    let typePattern = typePatterns[0]
    let varPattern = (typePattern.pattern.getOrThrow() as VarPattern).getOrThrow()
    let originalTy = varPattern.GetTy().getOrThrow()
    let classLikeTy = (originalTy as ClassLikeTy).getOrThrow()
    let targetName = NameGenerator.GetObjCDeclName(classLikeTy.commonDecl.getOrThrow())
    let idTy = ctx.bridge.GetObjCIdDecl().getOrThrow().GetTy().getOrThrow()
    typePattern.typeNode = CreateType(idTy)
    typePattern.SetTy(idTy)
    varPattern.SetTy(idTy)
    let variable = varPattern.varDecl.getOrThrow()
    variable.SetTy(idTy)

    let check = CreateRuntimeTypeCheck(ctx, originalTy.kind, targetName, varPattern, file) ?? return None
    let patternVars = ArrayList<(VarDecl, Ty)>()
    patternVars.add((variable, originalTy))
    let originalBody = body.getOrThrow()
    let block = CastAndSubstituteVars(ctx, originalBody, patternVars)
    block.SetTy(originalBody.GetTy().getOrThrow())
    block.body.add(all: originalBody.body)
    Some((CreateBinaryExpr(condition, check, TokenKind.AND), block))
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCTypechecks.cpp:495-546.
public class RewriteObjCTypechecks <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let matchWalker = Walker(file, visitPre: { node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (node.TestAnyAttr(Attribute.HAS_BROKEN, Attribute.IS_BROKEN, Attribute.UNREACHABLE) ||
                    node.TestAttr(Attribute.LEFT_VALUE)) {
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(matchCase) <- (node as MatchCase)) {
                    DesugarMatchCaseExpr(ctx, matchCase)
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = matchWalker.Walk()

            let expressionWalker = Walker(file, visitPre: { node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (node.TestAnyAttr(Attribute.HAS_BROKEN, Attribute.IS_BROKEN, Attribute.UNREACHABLE) ||
                    node.TestAttr(Attribute.LEFT_VALUE)) {
                    return VisitAction.SKIP_CHILDREN
                }
                match (node) {
                    case expr: IsExpr => DesugarIsExpr(ctx, expr)
                    case expr: AsExpr => DesugarAsExpr(ctx, expr)
                    case expr: IfExpr =>
                        if (let Some((cond, body)) <- DesugarLetCondition(ctx, expr.condExpr.getOrThrow(),
                            expr.thenBody, expr.curFile)) {
                            expr.condExpr = cond
                            expr.thenBody = body
                        }
                    case expr: WhileExpr =>
                        if (let Some((cond, body)) <- DesugarLetCondition(ctx, expr.condExpr.getOrThrow(),
                            expr.body, expr.curFile)) {
                            expr.condExpr = cond
                            expr.body = body
                        }
                    case _ => ()
                }

                return VisitAction.WALK_CHILDREN
            })
            let _ = expressionWalker.Walk()
        }
    }
}
