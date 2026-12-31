package cjcj::sema.NativeFFI.ObjC

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Desugar.cpp:16-75.
public func Desugar(ctx: InteropContext): Unit {
    if (!ctx.bridge.IsInteropLibAccessible()) {
        return
    }

    HandlerFactory.Start<InteropContext>(FindMirrors())
        .Use(CheckMirrorTypes())
        .Use(CheckImplTypes())
        .Use(PropagateBrokenToSubtypes())
        .Use(MapImplToRegCompanion())
        .Use(RestoreRegCompanionsTypeHierarchy())
        .Use(InsertNativeHandleField())
        .Use(InsertObjCImplRegCompanionField())
        .Use(InsertNativeHandleGetterDecl())
        .Use(InsertNativeHandleGetterBody())
        .Use(InsertGetObjCClass())
        .Use(InsertBaseCtorDecl())
        .Use(InsertBaseCtorBody())
        .Use(MoveImplMembersToRegCompanion())
        .Use(InsertFinalizer())
        .Use(InsertStringConversions())
        .Use(DesugarMirrors())
        .Use(DesugarMirrorInterfaceHandleWrappers())
        .Use(GenerateObjCImplMembers())
        .Use(GenerateInitCJObjectMethods())
        .Use(GenerateDeleteCJObjectMethod())
        .Use(DesugarImpls())
        .Use(RewriteObjCTypechecks())
        .Use(GenerateWrappers())
        .Use(GenerateGlueCode())
        .Use(CheckObjCPointerTypeArguments())
        .Use(RewriteObjCPointerAccess())
        .Use(CheckObjCFuncTypeArguments())
        .Use(RewriteObjCFuncCall())
        .Use(RewriteObjCBlockConstruction())
        .Use(DrainGeneratedDecls())
        .Use(RestoreCurFile())
        .Handle(ctx)
}
