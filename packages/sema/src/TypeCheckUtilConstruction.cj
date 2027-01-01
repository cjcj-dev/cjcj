package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.CJC_ASSERT
import cjcj::utils.GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME
import cjcj::utils.IS_SUBTYPE_TYPES_FUNC_NAME

public func GetMemberDecl<T>(decl: Decl, identifier: String, paramTys: ArrayList<Ty>,
    typeManager: TypeManager): Option<T> where T <: Decl {
    for (member in decl.GetMemberDecls()) {
        if (member.identifier.Val() != identifier) {
            continue
        }
        var isSuitableDecl = true
        if (let Some(funcMember) <- (member as FuncDecl)) {
            let originalParamTys = (funcMember.GetTy().getOrThrow() as FuncTy).getOrThrow().paramTys
            if (originalParamTys.size != paramTys.size) {
                continue
            }
            for (idx in 0..paramTys.size) {
                if (originalParamTys[idx].IsObject() && paramTys[idx].IsClass()) {
                    continue
                }
                if (!typeManager.IsSubtype(paramTys[idx], originalParamTys[idx])) {
                    isSuitableDecl = false
                }
            }
        }
        if (isSuitableDecl) {
            return member as T
        }
    }
    return None
}

public func FindInitDecl(decl: InheritableDecl, typeManager: TypeManager, valueArgs: ArrayList<Expr>,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): Option<(FuncDecl, Ty)> {
    let valueParamTys = ArrayList<Ty>()
    for (arg in valueArgs) {
        valueParamTys.add(arg.GetTy().getOrThrow())
    }
    return FindInitDecl(decl, typeManager, valueParamTys, instTys: instTys)
}

public func FindInitDecl(decl: InheritableDecl, typeManager: TypeManager, valueParamTys: ArrayList<Ty>,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): Option<(FuncDecl, Ty)> {
    let initDecl = GetMemberDecl<FuncDecl>(decl, "init", valueParamTys, typeManager) ?? return None
    return Some((initDecl, typeManager.GetInstantiatedTy(initDecl.GetTy().getOrThrow(),
        GenerateTypeMapping(decl, instTys))))
}

// C++: Sema/TypeCheckUtil.cpp:1075-1096.
public func CreateInitCall(initDeclInfo: (FuncDecl, Ty), valueArgs: ArrayList<Expr>, curFile: File,
    instTys!: ArrayList<Ty> = ArrayList<Ty>()): CallExpr {
    let valueFuncArgs = ArrayList<FuncArg>()
    for (arg in valueArgs) {
        valueFuncArgs.add(CreateFuncArg(arg))
    }
    let call = CallExpr()
    let initDecl = initDeclInfo[0]
    let ty = initDeclInfo[1]
    let refExpr = CreateRefExpr(initDecl)
    refExpr.SetTy(ty)
    refExpr.curFile = curFile
    for (instTy in instTys) {
        refExpr.instTys.add(instTy)
    }
    call.baseFunc = refExpr
    call.curFile = curFile
    call.resolvedFunction = initDecl
    CJC_ASSERT(ty.IsFunc())
    call.SetTy((ty as FuncTy).getOrThrow().retTy)
    for (valueFuncArg in valueFuncArgs) {
        call.args.add(valueFuncArg)
    }
    return call
}

// C++: Sema/TypeCheckUtil.cpp:1098-1106.
public func CreateThrowException(exceptionDecl: ClassDecl, args: ArrayList<Expr>, curFile: File,
    typeManager: TypeManager): ThrowExpr {
    let throwExpr = ThrowExpr()
    throwExpr.expr = CreateInitCall(FindInitDecl(exceptionDecl, typeManager, args).getOrThrow(), args, curFile)
    throwExpr.SetTy(TypeManager.GetNothingTy())
    throwExpr.curFile = curFile
    return throwExpr
}

public func CreateGenericParamDecl(decl: Decl, name: String, typeManager: TypeManager): GenericParamDecl {
    let typeParam = GenericParamDecl()
    typeParam.identifier = SrcIdentifier(name)
    typeParam.SetTy(typeManager.GetGenericsTy(typeParam))
    typeParam.outerDecl = decl
    typeParam.fullPackageName = decl.fullPackageName
    return typeParam
}

public func CreateGenericParamDecl(decl: Decl, typeManager: TypeManager): GenericParamDecl {
    return CreateGenericParamDecl(decl, "T", typeManager)
}

public func GenerateGetTypeForTypeParamIntrinsic(pkg: Package, typeManager: TypeManager): FuncDecl {
    let file = pkg.files[0]
    let retTy = TypeManager.GetCStringTy()
    let funcTy = typeManager.GetFunctionTy(Array<Ty>(), retTy)
    let decl = FuncDecl()
    let funcBody = FuncBody()
    funcBody.paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
    let retType = RefType()
    retType.SetTy(retTy)
    retType.EnableAttr(Attribute.COMPILER_ADD)
    funcBody.retType = retType
    let generic = Generic()
    generic.typeParameters.add(CreateGenericParamDecl(decl, typeManager))
    funcBody.generic = generic
    funcBody.SetTy(funcTy)

    decl.curFile = file
    decl.begin = file.begin
    decl.end = file.begin
    decl.identifier = SrcIdentifier(GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME)
    decl.fullPackageName = pkg.fullPackageName
    decl.SetTy(funcTy)
    decl.funcBody = funcBody
    decl.EnableAttr(Attribute.INTRINSIC)
    decl.EnableAttr(Attribute.GENERIC)
    // The synthesized intrinsic is package-local: exporting it lets importers see a second
    // generated declaration with the same name (upstream TypeCheckUtil.cpp, cangjie_compiler !2363).
    decl.EnableAttr(Attribute.PRIVATE)
    decl.linkage = Linkage.INTERNAL
    decl.doNotExport = true

    file.decls.add(decl, at: 0)
    return decl
}

public func GenerateIsSubtypeTypesIntrinsic(pkg: Package, typeManager: TypeManager): FuncDecl {
    let file = pkg.files[0]
    let retTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    let funcTy = typeManager.GetFunctionTy(Array<Ty>(), retTy)
    let decl = FuncDecl()
    let funcBody = FuncBody()
    funcBody.paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
    let retType = RefType()
    retType.SetTy(retTy)
    funcBody.retType = retType
    let generic = Generic()
    generic.typeParameters.add(CreateGenericParamDecl(decl, "T1", typeManager))
    generic.typeParameters.add(CreateGenericParamDecl(decl, "T2", typeManager))
    funcBody.generic = generic
    funcBody.SetTy(funcTy)

    AddCurFile(decl, file: file)
    decl.begin = file.begin
    decl.end = file.begin
    decl.identifier = SrcIdentifier(IS_SUBTYPE_TYPES_FUNC_NAME)
    decl.fullPackageName = pkg.fullPackageName
    decl.SetTy(funcTy)
    decl.funcBody = funcBody
    decl.EnableAttr(Attribute.INTRINSIC)
    decl.EnableAttr(Attribute.GENERIC)
    decl.EnableAttr(Attribute.COMPILER_ADD)

    file.decls.add(decl, at: 0)
    return decl
}
