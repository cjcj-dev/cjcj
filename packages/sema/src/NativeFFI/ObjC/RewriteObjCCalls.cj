package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateMemberCall, CreateThisRef, WithinFile, WrapReturningLambdaCall}
import cjcj::utils.{CJC_ASSERT, CJC_ASSERT_WITH_MSG}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp:29-32.
private let READ_POINTER_INTRINSIC: String = "readPointer"
private let WRITE_POINTER_INTRINSIC: String = "writePointer"
private let OBJCPOINTER_READ_METHOD: String = "read"
private let OBJCPOINTER_WRITE_METHOD: String = "write"

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp:34-37.
private func CreateZero(ty: Ty): Expr {
    return CreateLitConstExpr(LitConstKind.INTEGER, "0", ty)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp:58-95.
private func HandleObjCPointerRead(ctx: InteropContext, callExpr: CallExpr): Unit {
    let memberAccess = (callExpr.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
    let receiver = (ASTCloner.Clone(memberAccess.baseExpr.getOrThrow()) as Expr).getOrThrow()
    let elementType = receiver.GetTy().getOrThrow().typeArgs[0]
    let rawCType = ctx.typeMapper.Cj2CType(elementType)
    let pointerType = ctx.typeManager.GetPointerTy(rawCType)
    let ptrFieldDecl = ctx.bridge.GetObjCPointerPointerField().getOrThrow()
    let int64Type = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let readPointerFunc = ctx.importManager.GetCoreDecl<FuncDecl>(READ_POINTER_INTRINSIC).getOrThrow()
    let readPointerRef = CreateRefExpr(readPointerFunc, callExpr)
    readPointerRef.instTys.add(rawCType)
    readPointerRef.SetTy(ctx.typeManager.GetFunctionTy([pointerType, int64Type], rawCType))

    let ptrExpr = ctx.factory.CreateUnsafePointerCast(
        CreateMemberAccess(receiver, ptrFieldDecl), rawCType)
    CopyBasicInfo(callExpr, ptrExpr)
    let callArgs = ArrayList<FuncArg>()
    callArgs.add(CreateFuncArg(ptrExpr))
    callArgs.add(CreateFuncArg(CreateZero(int64Type)))
    let call = WithinFile<CallExpr>(CreateCallExpr(readPointerRef, callArgs, Some(readPointerFunc),
        Some(rawCType), CallKind.CALL_INTRINSIC_FUNCTION), callExpr.curFile)
    let wrappedCall = ctx.factory.WrapEntity(call, elementType, withRetain: Retain.RETAINED)
    ctx.factory.SetDesugarExpr(callExpr, wrappedCall)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp:113-151.
private func HandleObjCPointerWrite(ctx: InteropContext, callExpr: CallExpr): Unit {
    let memberAccess = (callExpr.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
    let receiver = (ASTCloner.Clone(memberAccess.baseExpr.getOrThrow()) as Expr).getOrThrow()
    CJC_ASSERT(callExpr.args.size == 1)
    let valueArg = (ASTCloner.Clone(callExpr.args[0].expr.getOrThrow()) as Expr).getOrThrow()
    CJC_ASSERT_WITH_MSG(!receiver.GetTy().getOrThrow().typeArgs.isEmpty(), "ObjCPointer typeArgs is empty")
    let elementType = receiver.GetTy().getOrThrow().typeArgs[0]
    let rawCType = ctx.typeMapper.Cj2CType(elementType)
    let pointerType = ctx.typeManager.GetPointerTy(rawCType)
    let ptrFieldDecl = ctx.bridge.GetObjCPointerPointerField().getOrThrow()
    let int64Type = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let unitType = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
    let writePointerFunc = ctx.importManager.GetCoreDecl<FuncDecl>(WRITE_POINTER_INTRINSIC).getOrThrow()
    let writePointerRef = CreateRefExpr(writePointerFunc, callExpr)
    writePointerRef.instTys.add(rawCType)
    writePointerRef.SetTy(ctx.typeManager.GetFunctionTy(
        [pointerType, int64Type, rawCType], unitType))

    let ptrExpr = ctx.factory.CreateUnsafePointerCast(
        CreateMemberAccess(receiver, ptrFieldDecl), rawCType)
    CopyBasicInfo(callExpr, ptrExpr)
    let callArgs = ArrayList<FuncArg>()
    callArgs.add(CreateFuncArg(ptrExpr))
    callArgs.add(CreateFuncArg(CreateZero(int64Type)))
    callArgs.add(CreateFuncArg(ctx.factory.UnwrapEntity(valueArg)))
    let call = WithinFile<CallExpr>(CreateCallExpr(writePointerRef, callArgs, Some(writePointerFunc),
        Some(unitType), CallKind.CALL_INTRINSIC_FUNCTION), callExpr.curFile)
    ctx.factory.SetDesugarExpr(callExpr, call)
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCPointerAccess.cpp:155-188.
public class RewriteObjCPointerAccess <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let walker = Walker(file, visitPre: {node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                let callExpr = (node as CallExpr) ?? return VisitAction.WALK_CHILDREN
                let funcDecl = callExpr.resolvedFunction ?? return VisitAction.WALK_CHILDREN
                let owner = funcDecl.outerDecl ?? return VisitAction.WALK_CHILDREN
                if (!IsObjCPointer(owner)) {
                    return VisitAction.WALK_CHILDREN
                }
                if (funcDecl.identifier.Val() == OBJCPOINTER_READ_METHOD && callExpr.args.isEmpty() &&
                    IsObjCCompatible(callExpr.GetTy().getOrThrow())) {
                    HandleObjCPointerRead(ctx, callExpr)
                    return VisitAction.WALK_CHILDREN
                }
                if (funcDecl.identifier.Val() == OBJCPOINTER_WRITE_METHOD && callExpr.args.size == 1 &&
                    IsObjCCompatible(callExpr.args[0].GetTy().getOrThrow())) {
                    HandleObjCPointerWrite(ctx, callExpr)
                    return VisitAction.WALK_CHILDREN
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp:29-40.
private func GetDirectlyReferencedMemberDecl(expr: Expr): Option<Decl> {
    match (expr) {
        case access: MemberAccess => access.target
        case ref: RefExpr => ref.ref.target
        case _ => None
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp:42-53.
private func CreateReceiverExpr(expr: Expr): Option<Expr> {
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        return Some((ASTCloner.Clone(memberAccess.baseExpr.getOrThrow()) as Expr).getOrThrow())
    }
    if (let Some(refExpr) <- (expr as RefExpr)) {
        let owningDecl = refExpr.ref.target.getOrThrow().outerDecl.getOrThrow()
        return Some(CreateThisRef(Some(owningDecl), owningDecl.GetTy(), expr.curFile))
    }
    return None
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp:55-57.
private enum ObjCFTypeKind {
    | BLOCK
    | FUNCPTR
}

// Only the call property of an ObjC function or block can be lowered to a pointer call.
private func GetCallProperty(expr: Expr): Option<(ObjCFTypeKind, Decl)> {
    let target = GetDirectlyReferencedMemberDecl(expr) ?? return None
    if (target.astKind != ASTKind.PROP_DECL || target.identifier.Val() != "call") { return None }
    let owner = target.outerDecl ?? return None
    if (IsObjCFunc(owner)) { return Some((ObjCFTypeKind.FUNCPTR, owner)) }
    if (IsObjCBlock(owner)) { return Some((ObjCFTypeKind.BLOCK, owner)) }
    None
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCFuncCall.cpp:82-151.
public class RewriteObjCFuncCall <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let safeUsage = HashSet<Node>()
            let walker = Walker(file, visitPre: {node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (node.astKind != ASTKind.CALL_EXPR && node.astKind != ASTKind.MEMBER_ACCESS &&
                    node.astKind != ASTKind.REF_EXPR) {
                    return VisitAction.WALK_CHILDREN
                }
                if (safeUsage.contains(node)) {
                    return VisitAction.WALK_CHILDREN
                }
                let expr = (node as Expr).getOrThrow()
                if (let Some((_, owner)) <- GetCallProperty(expr)) {
                    DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_func_call_property_can_only_be_called,
                        node, owner.identifier.Val()).Emit()
                    node.EnableAttr(Attribute.IS_BROKEN)
                    return VisitAction.WALK_CHILDREN
                }
                let callExpr = (node as CallExpr) ?? return VisitAction.WALK_CHILDREN
                let memberAccess = callExpr.baseFunc.getOrThrow()
                let (fTypeKind, _) = GetCallProperty(memberAccess) ?? return VisitAction.WALK_CHILDREN
                safeUsage.add(memberAccess)

                let unwrappedArguments = ArrayList<Expr>()
                let tmpVar = CreateTmpVarDecl(None, CreateReceiverExpr(memberAccess))
                match (fTypeKind) {
                    case ObjCFTypeKind.BLOCK =>
                        unwrappedArguments.add(CreateMemberCall(
                            WithinFile<RefExpr>(CreateRefExpr(tmpVar), node.curFile),
                            ctx.bridge.GetObjCBlockAbiPointerAccessor().getOrThrow()))
                    case _ => ()
                }
                for (originalArg in callExpr.args) {
                    let cloned = (ASTCloner.Clone(originalArg.expr.getOrThrow()) as Expr).getOrThrow()
                    unwrappedArguments.add(ctx.factory.UnwrapEntity(cloned))
                }
                let fptrAccessor = match (fTypeKind) {
                    case ObjCFTypeKind.BLOCK => ctx.bridge.GetObjCBlockFPointerAccessor().getOrThrow()
                    case _ => ctx.bridge.GetObjCFuncFPointerAccessor().getOrThrow()
                }
                let pointer = CreateMemberCall(
                    WithinFile<RefExpr>(CreateRefExpr(tmpVar), node.curFile), fptrAccessor)
                let call = ctx.factory.CreateFuncCallViaOpaquePointer(pointer,
                    ctx.typeMapper.Cj2CType(callExpr.GetTy().getOrThrow()), unwrappedArguments)
                call.curFile = node.curFile
                let block = ArrayList<Node>()
                block.add(tmpVar)
                block.add(ctx.factory.WrapEntity(call, callExpr.GetTy().getOrThrow(),
                    withRetain: Retain.RETAINED))
                ctx.factory.SetDesugarExpr(callExpr, WrapReturningLambdaCall(ctx.typeManager, block))
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/RewriteObjCBlockConstruction.cpp:35-77.
public class RewriteObjCBlockConstruction <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let walker = Walker(file, visitPre: { node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (node.astKind != ASTKind.CALL_EXPR) {
                    return VisitAction.WALK_CHILDREN
                }
                if (node.TestAttr(Attribute.IS_BROKEN)) {
                    return VisitAction.SKIP_CHILDREN
                }
                let callExpr = (node as CallExpr).getOrThrow()
                if (callExpr.callKind != CallKind.CALL_OBJECT_CREATION) {
                    return VisitAction.WALK_CHILDREN
                }
                let calledFunc = callExpr.resolvedFunction ?? return VisitAction.WALK_CHILDREN
                if (!calledFunc.TestAttr(Attribute.CONSTRUCTOR)) { return VisitAction.WALK_CHILDREN }
                let containingClass = calledFunc.outerDecl ?? return VisitAction.WALK_CHILDREN
                if (containingClass.astKind != ASTKind.CLASS_DECL || !IsObjCBlock(containingClass)) {
                    return VisitAction.WALK_CHILDREN
                }

                if (callExpr.args.size != 1) {
                    return VisitAction.WALK_CHILDREN
                }
                let arg = callExpr.args[0]
                if (!arg.GetTy().getOrThrow().IsFunc()) {
                    return VisitAction.WALK_CHILDREN
                }
                let clonedArg = (ASTCloner.Clone(arg.expr.getOrThrow()) as Expr).getOrThrow()
                ctx.factory.SetDesugarExpr(callExpr, ctx.factory.CreateObjCBlockFromLambdaCall(clonedArg))
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }
}
