package cjcj::sema.NativeFFI

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.GenerateTypeMapping
import cjcj::utils.*

/** Builders for global-reference management and the Cangjie object registry. */
extend InteropLibBridge {
    public func CreateNewGlobalRefCall(env: Expr, obj: Expr, isWeak: Bool): Option<CallExpr> {
        let isWeakBoolValue = CreateBoolLit(isWeak)
        isWeakBoolValue.curFile = obj.curFile
        isWeakBoolValue.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(obj))
        args.add(CreateFuncArg(isWeakBoolValue))
        return CreateCall(GetNewGlobalRefDecl(), obj.curFile, args: args)
    }

    public func CreateDeletingGlobalRefFinalizer(decl: ClassDecl): FuncDecl {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let curFile = decl.curFile
        let fbody = CreateFuncBody(ArrayList<FuncParamList>(), None,
            Some(CreateBlock(ArrayList<Node>(), Some(unitTy))), Some(unitTy))
        fbody.paramLists.add(FuncParamList())
        let deleteCall = CreateDeleteGlobalRefCall(
            CreateGetJniEnvCall(curFile).getOrThrow(), CreateJavaRefCall(decl, curFile)).getOrThrow()
        fbody.body.getOrThrow().body.add(deleteCall)
        let fd = CreateFuncDecl("~init", Some(fbody),
            Some(typeManager.GetFunctionTy(Array<Ty>(), unitTy)))
        fd.EnableAttr(Attribute.PRIVATE)
        fd.EnableAttr(Attribute.FINALIZER)
        fd.EnableAttr(Attribute.IN_CLASSLIKE)
        fd.linkage = Linkage.EXTERNAL
        fd.funcBody.getOrThrow().funcDecl = fd
        fd.fullPackageName = decl.fullPackageName
        fd.outerDecl = Some(decl)
        fd.curFile = curFile
        return fd
    }

    public func CreateDeleteGlobalRefCall(env: Expr, obj: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(obj))
        return CreateCall(GetDeleteGlobalRefDecl(), obj.curFile, args: args)
    }

    public func CreateSwapLocalWithGlobalRefCall(env: Expr, localRef: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(localRef))
        return CreateCall(GetSwapLocalWithGlobalRefDecl(), localRef.curFile, args: args)
    }

    public func CreateRemoveFromRegistryCall(registryId: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(registryId))
        return CreateCall(GetRemoveFromRegistryDecl(), registryId.curFile, args: args)
    }

    public func CreatePutToRegistryCall(obj: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(obj))
        return CreateCall(GetPutToRegistryDecl(), obj.curFile, args: args)
    }

    public func CreatePutSetToRegistryCall(env: Expr, entity: Expr, obj: Expr): Option<CallExpr> {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(entity))
        args.add(CreateFuncArg(obj))
        return CreateCall(GetPutSetToRegistryDecl(), entity.curFile, args: args)
    }

    public func CreateGetRegistryIdCall(env: Expr, entity: Expr,
        nullable!: Bool = false): Option<CallExpr> {
        let decl = if (nullable) { GetGetRegistryIdOrNoneDecl() } else { GetGetRegistryIdDecl() }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(entity))
        return CreateCall(decl, entity.curFile, args: args)
    }

    public func CreateGetFromRegistryByEntityCall(env: Expr, obj: Expr, ty: Ty,
        retAsOption: Bool): Option<CallExpr> {
        let funcDecl = if (retAsOption) {
            GetGetFromRegistryByEntityOptionDecl()
        } else {
            GetGetFromRegistryByEntityDecl()
        }
        if (let None <- funcDecl) {
            return None
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(obj))
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(funcDecl.getOrThrow()), obj.curFile)
        fdRef.instTys.add(ty)
        fdRef.SetTy(typeManager.GetInstantiatedTy(funcDecl.getOrThrow().GetTy().getOrThrow(),
            GenerateTypeMapping(funcDecl.getOrThrow(), fdRef.instTys)))
        let retTy = if (retAsOption) { utils.GetOptionTy(ty) } else { ty }
        return Some(CreateCallExpr(fdRef, args, funcDecl, retTy, CallKind.CALL_DECLARED_FUNCTION))
    }

    public func CreateGetFromRegistryCall(env: Expr, self: Expr, ty: Ty): Option<CallExpr> {
        let funcDecl = GetGetFromRegistryDecl()
        if (let None <- funcDecl) {
            return None
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(env))
        args.add(CreateFuncArg(self))
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(funcDecl.getOrThrow()), self.curFile)
        fdRef.instTys.add(ty)
        fdRef.SetTy(typeManager.GetInstantiatedTy(funcDecl.getOrThrow().GetTy().getOrThrow(),
            GenerateTypeMapping(funcDecl.getOrThrow(), fdRef.instTys)))
        return Some(CreateCallExpr(fdRef, args, funcDecl, ty, CallKind.CALL_DECLARED_FUNCTION))
    }

    public func CreateGetFromRegistryOptionCall(self: Expr, ty: Ty): Option<CallExpr> {
        CJC_ASSERT(ty.IsCoreOptionType())
        let funcDecl = GetGetFromRegistryOptionDecl()
        if (let None <- funcDecl) {
            return None
        }
        CJC_ASSERT_WITH_MSG(!ty.typeArgs.isEmpty(), "Option type expected to be generic")
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(self))
        let fdRef = WithinFile<RefExpr>(CreateRefExpr(funcDecl.getOrThrow()), self.curFile)
        fdRef.instTys.add(ty.typeArgs[0])
        fdRef.SetTy(typeManager.GetInstantiatedTy(funcDecl.getOrThrow().GetTy().getOrThrow(),
            GenerateTypeMapping(funcDecl.getOrThrow(), fdRef.instTys)))
        return Some(CreateCallExpr(fdRef, args, funcDecl, ty, CallKind.CALL_DECLARED_FUNCTION))
    }

    public func CreateJavaObjectControllerCall(javaEntity: Expr, className: Expr,
        classDecl: ClassDecl): CallExpr {
        let funcDecl = GetJavaObjectControllerInitDecl().getOrThrow()
        let javaObjectControllerDecl = GetJavaObjectControllerDecl().getOrThrow()
        let curFile = classDecl.curFile.getOrThrow()
        let instantiationRefType = CreateRefType(classDecl)
        let instantiationTy = typeManager.GetClassTy(classDecl,
            classDecl.GetTy().getOrThrow().typeArgs.toArray())
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(javaEntity))
        args.add(CreateFuncArg(className))
        let fdRef = CreateRefExpr(funcDecl)
        fdRef.ref.identifier = javaObjectControllerDecl.identifier
        fdRef.typeArguments.add(instantiationRefType)
        fdRef.curFile = Some(curFile)
        let callTy = typeManager.GetClassTy(javaObjectControllerDecl, [instantiationTy])
        return CreateCallExpr(fdRef, args, Some(funcDecl), callTy, CallKind.CALL_OBJECT_CREATION)
    }
}
