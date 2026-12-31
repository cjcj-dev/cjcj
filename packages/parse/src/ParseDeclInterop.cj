package cjcj::parse

import cjcj::ast.InsertPropGetterSignature
import cjcj::ast.InsertPropSetterSignature
import cjcj::ast.ConstructorCall

extend Parser {
    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:492-499
    private func CheckPropDeclJavaMirror(decl: PropDecl): Unit {
        if (let Some(outerDecl) <- decl.outerDecl && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            ParseDiagnoseRefactor(DiagKindRefactor.parse_java_mirror_prop_is_forbidden, decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:501-508
    private func CheckPrimaryCtorDeclJavaMirror(ctor: PrimaryCtorDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            ctor.EnableAttr(Attribute.JAVA_FOREIGN)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            ParseDiagnoseRefactor(DiagKindRefactor.parse_java_mirror_decl_cannot_have_primary_ctor, ctor).Emit()
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:521-562
    func CheckJavaInteropMember(decl: Decl): Unit {
        let outerDecl = decl.outerDecl ?? return ()
        if (outerDecl.TestAttr(Attribute.JAVA_EXPORT) &&
            !outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
            if (let Some(_) <- decl.GetGeneric()) {
                FFIParserImpl(this).Java().DiagJavaImplCannotBeGeneric(decl)
                return
            }
            if (decl.astKind == ASTKind.FUNC_DECL &&
                decl.TestAttr(Attribute.CONSTRUCTOR) && decl.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).Java().DiagJavaImplCannotHaveStaticInit(decl)
                return
            }
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                CheckInitCtorDeclJavaMirror(funcDecl)
            } else if (funcDecl.TestAttr(Attribute.FINALIZER) && outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveFinalizer(funcDecl)
            } else {
                CheckMemberFuncJavaMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
            }
        } else if (let Some(propDecl) <- (decl as PropDecl)) {
            CheckPropDeclJavaMirror(propDecl)
            FFIParserImpl(this).CheckForeignNameAnnotation(propDecl)
        } else if (let Some(primaryCtorDecl) <- (decl as PrimaryCtorDecl)) {
            CheckPrimaryCtorDeclJavaMirror(primaryCtorDecl)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:564-619
    func CheckObjCInteropMember(member: Decl): Unit {
        let outerDecl = member.outerDecl ?? return ()
        if (outerDecl.TestAttr(Attribute.OBJ_C_EXPORT)) {
            if (let Some(_) <- member.GetGeneric()) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                member.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCImplCannotBeGeneric(member)
                return
            }
            if (member.astKind == ASTKind.FUNC_DECL &&
                member.TestAttr(Attribute.CONSTRUCTOR) && member.TestAttr(Attribute.STATIC)) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                member.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCImplCannotHaveStaticInit(member)
                return
            }
        }
        if (let Some(funcDecl) <- (member as FuncDecl)) {
            if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                CheckInitCtorDeclObjCMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
            } else if (funcDecl.TestAttr(Attribute.FINALIZER) && outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveFinalizer(funcDecl)
            } else {
                CheckMemberFuncObjCMirror(funcDecl)
                FFIParserImpl(this).CheckForeignNameAnnotation(funcDecl)
                FFIParserImpl(this).ObjC().CheckInitAnnotation(funcDecl)
                FFIParserImpl(this).ObjC().CheckOptionalAnnotation(funcDecl)
            }
        } else if (let Some(varDecl) <- (member as VarDecl)) {
            CheckVarDeclObjCMirror(varDecl)
        } else if (let Some(propDecl) <- (member as PropDecl)) {
            CheckPropDeclObjCMirror(propDecl)
            FFIParserImpl(this).CheckForeignNameAnnotation(propDecl)
        } else if (let Some(primaryCtorDecl) <- (member as PrimaryCtorDecl)) {
            CheckPrimaryCtorDeclObjCMirror(primaryCtorDecl)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:651-674
    private func CheckMemberFuncObjCMirror(funcDecl: FuncDecl): Unit {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            funcDecl.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (funcDecl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(funcDecl)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(funcDecl.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveConstMember(funcDecl)
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            FFICheckClassLikeFuncBody(funcDecl,
                DiagKindRefactor.parse_objc_mirror_method_must_have_return_type,
                DiagKindRefactor.parse_objc_mirror_method_cannot_have_body)
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:718-757
    private func CheckInitCtorDeclObjCMirror(ctor: FuncDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            ctor.constructorCall = ConstructorCall.OTHER_INIT
            ctor.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (ctor.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveStaticInit(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(ctor.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHaveConstMember(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (ctor.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(ctor)
                ctor.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(funcBody) <- ctor.funcBody) {
                if (let Some(body) <- funcBody.body) {
                    ctor.EnableAttr(Attribute.IS_BROKEN)
                    ParseDiagnoseRefactor(
                        DiagKindRefactor.parse_objc_mirror_ctor_cannot_have_body, body.begin).Emit()
                } else {
                    let body = Block()
                    body.EnableAttr(Attribute.COMPILER_ADD)
                    body.EnableAttr(Attribute.IMPLICIT_ADD)
                    body.begin = ctor.end
                    body.curFile = ctor.curFile
                    body.end = ctor.end
                    if (let Some(ty) <- ctor.GetTy()) {
                        body.SetTy(ty)
                    }
                    funcBody.body = body
                }
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:759-784
    private func CheckVarDeclObjCMirror(field: VarDecl): Unit {
        if (let Some(outerDecl) <- field.outerDecl) {
            if (!outerDecl.TestAnyAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            field.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (field.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (field.TestAttr(Attribute.STATIC)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorFieldCannotBeStatic(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (let Some(_) <- field.initializer) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorFieldCannotHaveInitializer(field)
                field.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:786-816
    private func CheckPropDeclObjCMirror(propDecl: PropDecl): Unit {
        if (let Some(outerDecl) <- propDecl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            propDecl.EnableAttr(Attribute.OBJ_C_FOREIGN)
            if (!outerDecl.TestAttr(Attribute.ABSTRACT)) {
                propDecl.DisableAttr(Attribute.ABSTRACT)
            }
            if (propDecl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).ObjC().DiagObjCMirrorCannotHavePrivateMember(propDecl)
                propDecl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (!propDecl.getters.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_prop_cannot_have_getter, propDecl,
                    propDecl.identifier.Val()).Emit()
                propDecl.EnableAttr(Attribute.IS_BROKEN)
            } else {
                InsertPropGetterSignature(propDecl, Attribute.OBJ_C_FOREIGN)
            }
            if (!propDecl.setters.isEmpty()) {
                ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_prop_cannot_have_setter, propDecl,
                    propDecl.identifier.Val()).Emit()
                propDecl.EnableAttr(Attribute.IS_BROKEN)
            } else if (propDecl.isVar) {
                InsertPropSetterSignature(propDecl, Attribute.OBJ_C_FOREIGN)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:818-827
    private func CheckPrimaryCtorDeclObjCMirror(ctor: PrimaryCtorDecl): Unit {
        if (let Some(outerDecl) <- ctor.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
                return
            }
            ctor.EnableAttr(Attribute.OBJ_C_FOREIGN)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            ParseDiagnoseRefactor(DiagKindRefactor.parse_objc_mirror_cannot_have_primary_ctor, ctor).Emit()
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:621-649
    private func CheckMemberFuncJavaMirror(decl: FuncDecl): Unit {
        if (let Some(outerDecl) <- decl.outerDecl) {
            if (!outerDecl.TestAttr(Attribute.JAVA_FOREIGN)) {
                return
            }
            decl.EnableAttr(Attribute.JAVA_FOREIGN)
            if (decl.TestAttr(Attribute.PRIVATE)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHavePrivateMember(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            if (HasModifier(decl.modifiers, TokenKind.CONST)) {
                FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveConstMember(decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
            FFICheckClassLikeFuncBody(decl,
                DiagKindRefactor.parse_java_mirror_function_must_have_return_type,
                DiagKindRefactor.parse_java_mirror_function_cannot_have_body)
            if (outerDecl.astKind == ASTKind.INTERFACE_DECL &&
                HasAnnotation(decl.annotations, AnnotationKind.JAVA_HAS_DEFAULT)) {
                decl.EnableAttr(Attribute.JAVA_HAS_DEFAULT)
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:676-716
    private func CheckInitCtorDeclJavaMirror(ctor: FuncDecl): Unit {
        if (!ctor.TestAttr(Attribute.JAVA_FOREIGN)) {
            return
        }
        ctor.EnableAttr(Attribute.JAVA_FOREIGN)
        ctor.DisableAttr(Attribute.ABSTRACT)
        ctor.constructorCall = ConstructorCall.OTHER_INIT
        let outerDecl = ctor.outerDecl ?? return ()
        if (ctor.TestAttr(Attribute.STATIC)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveStaticInit(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (HasModifier(ctor.modifiers, TokenKind.CONST)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHaveConstMember(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (ctor.TestAttr(Attribute.PRIVATE)) {
            FFIParserImpl(this).Java().DiagJavaMirrorCannotHavePrivateMember(ctor)
            ctor.EnableAttr(Attribute.IS_BROKEN)
            outerDecl.EnableAttr(Attribute.HAS_BROKEN)
            outerDecl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (let Some(funcBody) <- ctor.funcBody) {
            if (let Some(body) <- funcBody.body) {
                ctor.EnableAttr(Attribute.IS_BROKEN)
                ParseDiagnoseRefactor(
                    DiagKindRefactor.parse_java_mirror_constructor_cannot_have_body, body.begin).Emit()
            } else {
                let body = Block()
                body.EnableAttr(Attribute.COMPILER_ADD)
                body.EnableAttr(Attribute.IMPLICIT_ADD)
                body.begin = ctor.end
                body.curFile = ctor.curFile
                body.end = ctor.end
                if (let Some(ty) <- ctor.GetTy()) {
                    body.SetTy(ty)
                }
                funcBody.body = body
            }
        }
    }

    // C++ anchor: cangjie_compiler/src/Parse/ParseDecl.cpp:2103-2119
    private func FFICheckClassLikeFuncBody(decl: FuncDecl, functionMustHaveReturnType: DiagKindRefactor,
        functionCanNotHaveBody: DiagKindRefactor): Unit {
        let funcBody = decl.funcBody ?? return ()
        if (let None <- funcBody.retType && !funcBody.TestAttr(Attribute.HAS_BROKEN)) {
            ParseDiagnoseRefactor(functionMustHaveReturnType, decl, decl.identifier.Val()).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
        if (let Some(_) <- funcBody.body) {
            ParseDiagnoseRefactor(functionCanNotHaveBody, decl, decl.identifier.Val()).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }
}
