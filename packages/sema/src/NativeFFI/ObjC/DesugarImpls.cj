package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateSuperCall, CreateThisCall, IsSuperConstructorCall, IsThisConstructorCall,
    WithinFile}
import cjcj::utils.CJC_ASSERT

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarImpls.cpp:56-145.
private func DesugarSuperCtorCall(ctx: InteropContext, impl: ClassDecl, ctor: FuncDecl): Unit {
    if (!IsObjCImplRegDataCtor(ctor)) { return }
    let funcBody = ctor.funcBody.getOrThrow()
    let body = funcBody.body.getOrThrow().body
    if (body.isEmpty()) { return }
    let callExpr = (body[0] as CallExpr) ?? return ()
    let targetFd = callExpr.resolvedFunction ?? return ()
    if (!IsSuperConstructorCall(callExpr)) { return }

    let curFile = callExpr.curFile
    let params = funcBody.paramLists[0].params
    CJC_ASSERT(!params.isEmpty())
    let regDataRef = CreateRefExpr(params[0])

    let superClass = impl.GetSuperClassDecl().getOrThrow()
    if (IsObjCImpl(superClass)) {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg((ASTCloner.Clone(regDataRef) as Expr).getOrThrow()))
        for (arg in callExpr.args) { args.add(arg) }
        callExpr.args.clear()
        let realTarget = GetObjCImplRegDataCtor(superClass, targetFd).getOrThrow()
        let superCall = CreateSuperCall(realTarget.outerDecl.getOrThrow(), realTarget, realTarget.GetTy().getOrThrow())
        for (arg in args) { superCall.args.add(arg) }
        superCall.sourceExpr = Some(callExpr)
        callExpr.desugarExpr = Some(superCall)
    } else {
        CJC_ASSERT(IsObjCMirror(superClass))
        let objCSelf = CreateTupleAccess((ASTCloner.Clone(regDataRef) as Expr).getOrThrow(), 0, indexTy: TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
        objCSelf.curFile = curFile
        let withSuper = WithinFile<Expr>(ctx.factory.CreateWithObjCSuperScope(objCSelf, impl,
            impl.GetTy().getOrThrow(), { receiver: Expr, objCSuper: Expr =>
                let args = ArrayList<Expr>()
                for (arg in callExpr.args) {
                    args.add(ctx.factory.UnwrapEntity(WithinFile<Expr>(
                        (ASTCloner.Clone(arg.expr.getOrThrow()) as Expr).getOrThrow(), curFile)))
                }
                let nodes = ArrayList<Node>()
                nodes.add(ctx.factory.CreateMethodCallViaMsgSendSuper(targetFd, receiver, objCSuper, args))
                nodes
            }), curFile)
        let retained = ctx.factory.CreateObjCRetainAutoreleasedReturnValueCall(withSuper)
        let baseCtor = ctx.factory.GetGeneratedBaseCtor(impl).getOrThrow()
        let call = WithinFile<CallExpr>(
            CreateSuperCall(baseCtor.outerDecl.getOrThrow(), baseCtor, baseCtor.GetTy().getOrThrow()), curFile)
        call.args.add(CreateFuncArg(retained))
        ctx.factory.AddMarkerToCallIfNeeded(call)
        call.sourceExpr = Some(callExpr)
        callExpr.desugarExpr = Some(call)
    }
    let lhs = CreateRefExpr(GetObjCImplRegCompanionField(impl).getOrThrow())
    let rhs = CreateTupleAccess(regDataRef, 1, indexTy: TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
    rhs.curFile = curFile
    body.add(CreateAssignExpr(lhs, rhs, TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)), at: 1)
}

// Upstream a51ced71, DesugarImpls.cpp:146-185.
private func DesugarThisCtorCall(impl: ClassDecl, ctor: FuncDecl): Unit {
    if (!IsObjCImplRegDataCtor(ctor)) { return }
    let funcBody = ctor.funcBody.getOrThrow()
    let body = funcBody.body.getOrThrow().body
    if (body.isEmpty()) { return }
    let call = (body[0] as CallExpr) ?? return ()
    let targetFd = call.resolvedFunction ?? return ()
    if (!IsThisConstructorCall(call)) { return }

    let params = funcBody.paramLists[0].params
    CJC_ASSERT(!params.isEmpty())
    let args = ArrayList<FuncArg>()
    args.add(CreateFuncArg(CreateRefExpr(params[0])))
    for (arg in call.args) { args.add(arg) }
    call.args.clear()
    let realTarget = GetObjCImplRegDataCtor(impl, targetFd).getOrThrow()
    call.desugarExpr = CreateThisCall(impl, realTarget, realTarget.GetTy().getOrThrow(), call.curFile.getOrThrow(), args)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DesugarImpls.cpp:26-326.
public class DesugarImpls <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            for (memberDecl in impl.GetMemberDeclPtrs()) {
                if (memberDecl.TestAttr(Attribute.IS_BROKEN)) {
                    continue
                }
                if (let Some(funcDecl) <- (memberDecl as FuncDecl)) {
                    Desugar(ctx, impl, funcDecl)
                } else if (let Some(propDecl) <- (memberDecl as PropDecl)) {
                    Desugar(ctx, impl, propDecl)
                }
            }
        }
    }

    private func Desugar(ctx: InteropContext, impl: ClassDecl, method: FuncDecl): Unit {
        DesugarSuperCtorCall(ctx, impl, method)
        DesugarThisCtorCall(impl, method)
        let walker = Walker(method.funcBody.getOrThrow().body.getOrThrow(), visitPre: {node: Node =>
            if (node.TestAnyAttr(Attribute.HAS_BROKEN, Attribute.IS_BROKEN,
                Attribute.UNREACHABLE) || node.TestAttr(Attribute.LEFT_VALUE)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(callExpr) <- (node as CallExpr)) {
                DesugarCallExpr(ctx, impl, callExpr)
            } else if (let Some(memberAccess) <- (node as MemberAccess)) {
                DesugarGetForPropDecl(ctx, impl, memberAccess)
            }
            return VisitAction.WALK_CHILDREN
        })
        let _ = walker.Walk()
    }

    private func Desugar(ctx: InteropContext, impl: ClassDecl, propDecl: PropDecl): Unit {
        for (getter in propDecl.getters) {
            Desugar(ctx, impl, getter)
        }
        for (setter in propDecl.setters) {
            Desugar(ctx, impl, setter)
        }
    }

    private func DesugarCallExpr(ctx: InteropContext, impl: ClassDecl, ce: CallExpr): Unit {
        if (ce.callKind != CallKind.CALL_SUPER_FUNCTION) { return }
        if (let Some(_) <- ce.desugarExpr) { return }
        if (let None <- ce.baseFunc) { return }
        let targetFd = ce.resolvedFunction ?? return ()
        if (let Some(property) <- targetFd.propDecl && property.TestAttr(Attribute.DESUGARED_FOREIGN_FIELD)) {
            return
        }

        if (IsObjCMirrorBaseCtor(targetFd)) {
            return
        }
        let targetFdTy = (targetFd.GetTy().getOrThrow() as FuncTy).getOrThrow()
        let curFile = ce.curFile
        if (!IsObjCMirror(targetFd.outerDecl.getOrThrow().GetTy().getOrThrow())) {
            return
        }
        let msgSendSuperArgs = ArrayList<Expr>()
        for (arg in ce.args) {
            let clonedArg = (ASTCloner.Clone(arg.expr.getOrThrow()) as Expr).getOrThrow()
            msgSendSuperArgs.add(ctx.factory.UnwrapEntity(WithinFile<Expr>(clonedArg, curFile)))
        }
        let nativeHandle = ctx.factory.CreateNativeHandleExpr(impl, false, ce.curFile)
        let withObjCSuperCall = ctx.factory.CreateWithObjCSuperScope(nativeHandle, impl,
            targetFdTy.retTy, {receiver: Expr, objCSuper: Expr =>
                let clonedObjCSuper = (ASTCloner.Clone(objCSuper) as Expr).getOrThrow()
                let msgSendSuperCall: Expr
                if (let Some(propDecl) <- targetFd.propDecl) {
                    if (!msgSendSuperArgs.isEmpty()) {
                        msgSendSuperCall = ctx.factory.CreatePropSetterCallViaMsgSendSuper(
                            propDecl, receiver, clonedObjCSuper, msgSendSuperArgs[0])
                    } else {
                        msgSendSuperCall = ctx.factory.CreatePropGetterCallViaMsgSendSuper(
                            propDecl, receiver, clonedObjCSuper)
                    }
                } else {
                    msgSendSuperCall = ctx.factory.CreateMethodCallViaMsgSendSuper(
                        targetFd, receiver, clonedObjCSuper, msgSendSuperArgs)
                }
                let nodes = ArrayList<Node>()
                if (targetFd.HasAnno(AstAnnotationKind.OBJ_C_OPTIONAL)) {
                    let methodSelector = NameGenerator.GetObjCDeclName(targetFd)
                    let superClass = ctx.factory.CreateGetSuperClassExpr(objCSuper, curFile)
                    let guardCall = ctx.factory.CreateOptionalMethodGuard(
                        msgSendSuperCall, superClass, methodSelector, curFile)
                    guardCall.curFile = curFile
                    nodes.add(guardCall)
                } else {
                    nodes.add(msgSendSuperCall)
                }
                nodes
            })
        withObjCSuperCall.curFile = curFile
        let withObjCSuperCallWrapped = ctx.factory.WrapEntity(withObjCSuperCall,
            targetFdTy.retTy, withRetain: Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
        ctx.factory.SetDesugarExpr(ce, withObjCSuperCallWrapped)
    }

    private func DesugarGetForPropDecl(ctx: InteropContext, impl: ClassDecl, ma: MemberAccess): Unit {
        if (let Some(_) <- ma.desugarExpr) { return }
        let target = ma.GetTarget() ?? return ()
        let propDecl = (target as PropDecl) ?? return ()
        if (propDecl.astKind != ASTKind.PROP_DECL || propDecl.TestAttr(Attribute.DESUGARED_FOREIGN_FIELD)) {
            return
        }
        let base = ma.baseExpr ?? return ()
        let ref = (base as RefExpr) ?? return ()
        if (!ref.isSuper) { return }

        if (!IsObjCMirror(propDecl.outerDecl.getOrThrow().GetTy().getOrThrow())) {
            return
        }
        let nativeHandle = ctx.factory.CreateNativeHandleExpr(impl, false, ma.curFile)
        let withObjCSuperCall = ctx.factory.CreateWithObjCSuperScope(nativeHandle, impl,
            ma.GetTy().getOrThrow(), {receiver: Expr, objCSuper: Expr =>
                let msgSendSuperCall = ctx.factory.CreatePropGetterCallViaMsgSendSuper(
                    propDecl, receiver, objCSuper)
                let nodes = ArrayList<Node>()
                nodes.add(msgSendSuperCall)
                nodes
            })
        withObjCSuperCall.curFile = ma.curFile
        let withObjCSuperCallWrapped = ctx.factory.WrapEntity(withObjCSuperCall,
            ma.GetTy().getOrThrow(), withRetain: Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
        ctx.factory.SetDesugarExpr(ma, withObjCSuperCallWrapped)
    }
}
