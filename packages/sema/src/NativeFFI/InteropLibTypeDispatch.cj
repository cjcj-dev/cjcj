package cjcj::sema.NativeFFI

import std.collection.*
import cjcj::ast.*
import cjcj::sema.Desugar.AfterTypeCheck.LookupEnumMember
import cjcj::sema.TypeManager
import cjcj::utils.*

private let INTEROPLIB_JAVA_ENTITY_KIND_JBYTE: String = "JBYTE"
private let INTEROPLIB_JAVA_ENTITY_KIND_JSHORT: String = "JSHORT"
private let INTEROPLIB_JAVA_ENTITY_KIND_JCHAR: String = "JCHAR"
private let INTEROPLIB_JAVA_ENTITY_KIND_JINT: String = "JINT"
private let INTEROPLIB_JAVA_ENTITY_KIND_JLONG: String = "JLONG"
private let INTEROPLIB_JAVA_ENTITY_KIND_JFLOAT: String = "JFLOAT"
private let INTEROPLIB_JAVA_ENTITY_KIND_JDOUBLE: String = "JDOUBLE"
private let INTEROPLIB_JAVA_ENTITY_KIND_JBOOLEAN: String = "JBOOLEAN"
private let JAVA_ARRAY_GET_FOR_REF_TYPES: String = "$javaarrayget"
private let JAVA_ARRAY_SET_FOR_REF_TYPES: String = "$javaarrayset"

/** Selectors and matches that dispatch on a Java-compatible type argument. */
extend InteropLibBridge {
    public func FindGetTypeForTypeParamDecl(file: File): FuncDecl {
        for (decl in file.curPackage.getOrThrow().files[0].decls) {
            if (decl.identifier.Val() == GET_TYPE_FOR_TYPE_PARAMETER_FUNC_NAME) {
                return (decl as FuncDecl).getOrThrow()
            }
        }
        CJC_ABORT()
        return FuncDecl()
    }

    public func FindCStringToStringDecl(): FuncDecl {
        for (extendDecl in typeManager.GetAllExtendsByTy(TypeManager.GetCStringTy())) {
            for (member in extendDecl.GetMemberDecls()) {
                if (member.identifier == "toString") {
                    return (member as FuncDecl).getOrThrow()
                }
            }
        }
        CJC_ABORT()
        return FuncDecl()
    }

    public func FindStringEqualsDecl(): FuncDecl {
        for (decl in utils.GetStringDecl().GetMemberDeclPtrs()) {
            if (decl.identifier == "==") {
                return (decl as FuncDecl).getOrThrow()
            }
        }
        CJC_ABORT()
        return FuncDecl()
    }

    public func FindStringStartsWithDecl(): FuncDecl {
        for (decl in utils.GetStringDecl().GetMemberDeclPtrs()) {
            if (decl.identifier == "startsWith") {
                return (decl as FuncDecl).getOrThrow()
            }
        }
        CJC_ABORT()
        return FuncDecl()
    }

    public func SelectJSigByTypeKind(_: TypeKind, ty: Ty): Expr {
        return CreateLitConstExpr(LitConstKind.STRING, utils.GetJavaTypeSignature(ty),
            utils.GetStringDecl().GetTy().getOrThrow())
    }

    public func SelectJPrimitiveNameByTypeKind(kind: TypeKind, _: Ty): Expr {
        let typeName = match (kind) {
            case TypeKind.TYPE_INT8 => INTEROPLIB_JAVA_ENTITY_KIND_JBYTE
            case TypeKind.TYPE_INT16 => INTEROPLIB_JAVA_ENTITY_KIND_JSHORT
            case TypeKind.TYPE_UINT16 => INTEROPLIB_JAVA_ENTITY_KIND_JCHAR
            case TypeKind.TYPE_INT32 => INTEROPLIB_JAVA_ENTITY_KIND_JINT
            case TypeKind.TYPE_INT64 => INTEROPLIB_JAVA_ENTITY_KIND_JLONG
            case TypeKind.TYPE_FLOAT32 => INTEROPLIB_JAVA_ENTITY_KIND_JFLOAT
            case TypeKind.TYPE_FLOAT64 => INTEROPLIB_JAVA_ENTITY_KIND_JDOUBLE
            case TypeKind.TYPE_BOOLEAN => INTEROPLIB_JAVA_ENTITY_KIND_JBOOLEAN
            case TypeKind.TYPE_ENUM => INTEROPLIB_JAVA_ENTITY_KIND_JOBJECT
            case _ =>
                CJC_ABORT()
                ""
        }
        return CreateRefExpr(LookupEnumMember(GetJavaEntityKindDecl().getOrThrow(), typeName).getOrThrow())
    }

    public func GenerateTypeMappingWithSelector(selector: (TypeKind, Ty) -> Expr): HashMap<String, Expr> {
        let typeMapping = HashMap<String, Expr>()
        for (kind in supportedArrayPrimitiveElementType) {
            let ty = TypeManager.GetPrimitiveTy(kind)
            typeMapping.add(Ty.ToString(ty), selector(kind, ty))
        }
        return typeMapping
    }

    public func FindArrayJavaEntityGetDecl(jArrayDecl: ClassDecl): Option<FuncDecl> {
        for (member in jArrayDecl.body.getOrThrow().decls) {
            if (member.identifier == JAVA_ARRAY_GET_FOR_REF_TYPES) {
                return member as FuncDecl
            }
        }
        return None
    }

    public func FindArrayJavaEntitySetDecl(jArrayDecl: ClassDecl): Option<FuncDecl> {
        for (member in jArrayDecl.body.getOrThrow().decls) {
            if (member.identifier == JAVA_ARRAY_SET_FOR_REF_TYPES) {
                return member as FuncDecl
            }
        }
        return None
    }

    public func CreateGetTypeForTypeParameterCall(genericParam: GenericParamDecl): Expr {
        let getTypeForTypeParamDecl = FindGetTypeForTypeParamDecl(genericParam.curFile.getOrThrow())
        let refExpr = WithinFile<RefExpr>(CreateRefExpr(getTypeForTypeParamDecl), genericParam.curFile)
        refExpr.instTys.add(genericParam.GetTy().getOrThrow())
        let callExpr = CreateCallExpr(refExpr, ArrayList<FuncArg>(), Some(getTypeForTypeParamDecl),
            getTypeForTypeParamDecl.funcBody.getOrThrow().retType.getOrThrow().GetTy().getOrThrow(),
            CallKind.CALL_INTRINSIC_FUNCTION)
        callExpr.curFile = genericParam.curFile
        return callExpr
    }

    public func CreateMatchByTypeArgument(genericParam: GenericParamDecl,
        typeToCaseMap: HashMap<String, Expr>, retTy: Ty, defaultCase: Expr): MatchExpr {
        let strTy = utils.GetStringDecl().GetTy().getOrThrow()
        let cStrToStringDecl = FindCStringToStringDecl()
        let strEqualsDecl = FindStringEqualsDecl()
        let strStartsWithDecl = FindStringStartsWithDecl()
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let file = genericParam.curFile
        let cStrToStringCall = CallExpr()
        let cStrToStringMa = CreateMemberAccess(CreateGetTypeForTypeParameterCall(genericParam), "toString")
        cStrToStringMa.SetTy(cStrToStringDecl.GetTy().getOrThrow())
        cStrToStringMa.target = Some(cStrToStringDecl)
        cStrToStringMa.callOrPattern = Some(cStrToStringCall)
        cStrToStringCall.SetTy(strTy)
        cStrToStringCall.resolvedFunction = Some(cStrToStringDecl)
        cStrToStringCall.baseFunc = Some(cStrToStringMa)
        cStrToStringCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        cStrToStringCall.curFile = file
        let cases = ArrayList<MatchCase>()
        for ((typeDesc, expr) in typeToCaseMap) {
            let isOption = typeDesc.startsWith(CORE_PACKAGE_NAME + ":" + OPTION_NAME)
            let selectedDecl = if (isOption) { strStartsWithDecl } else { strEqualsDecl }
            let caseCall = CallExpr()
            let caseName: String = if (isOption) { "startsWith" } else { "==" }
            let caseMa = CreateMemberAccess(
                (ASTCloner.Clone(cStrToStringCall) as Expr).getOrThrow(), caseName)
            caseMa.SetTy(selectedDecl.GetTy().getOrThrow())
            caseMa.target = Some(selectedDecl)
            caseMa.callOrPattern = Some(caseCall)
            caseCall.SetTy(boolTy)
            caseCall.resolvedFunction = Some(selectedDecl)
            caseCall.baseFunc = Some(caseMa)
            caseCall.args.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING, typeDesc, strTy)))
            caseCall.callKind = CallKind.CALL_DECLARED_FUNCTION
            caseCall.curFile = file
            let patternForType = ConstPattern()
            patternForType.SetTy(strTy)
            patternForType.literal = CreateLitConstExpr(LitConstKind.STRING, typeDesc, strTy)
            patternForType.operatorCallExpr = caseCall
            cases.add(CreateMatchCase(patternForType, expr))
        }
        cases.add(CreateMatchCase(WildcardPattern(), defaultCase))
        let matchExpr = CreateMatchExpr(cStrToStringCall, cases, retTy)
        matchExpr.curFile = file
        return matchExpr
    }
}
