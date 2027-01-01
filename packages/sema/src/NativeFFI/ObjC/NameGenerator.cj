package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::mangle.BaseMangler
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.GetSingleArgumentAnnotationValue
import cjcj::sema.NativeFFI.GetMangledMethodName
import cjcj::utils.CJC_ABORT
import cjcj::sema.NativeFFI.{BodyOf, TyOf}
import cjcj::utils.CJC_ASSERT

private let WRAPPER_PREFIX: String = "CJImpl_ObjC_"
private let DELETE_CJ_OBJECT_SUFFIX: String = "_deleteCJObject"
private let LOCK_CJ_OBJECT_SUFFIX: String = "_lockCJObject"
private let UNLOCK_CJ_OBJECT_SUFFIX: String = "_unlockCJObject"
    private let WRAPPER_GETTER_SUFFIX: String = "_get"
    private let WRAPPER_SETTER_SUFFIX: String = "_set"

public class NameGenerator {
    public static func GenerateHandleWrapperName(mirror: ClassLikeDecl): String {
        return mirror.identifier.Val() + "$wrap"
    }

    public static func GenerateRegistryCompanionName(impl: ClassDecl): String {
        return impl.identifier.Val() + "$reg"
    }

    private let mangler: BaseMangler
    private let typeManager: TypeManager

    public init(mangler: BaseMangler, typeManager: TypeManager) {
        this.mangler = mangler
        this.typeManager = typeManager
    }

    public func GenerateInitCjObjectName(target: VarDecl): String {
        let outerDeclName = target.outerDecl.getOrThrow().identifier.Val()
        let name = outerDeclName + "_" + target.identifier.Val()
        return WRAPPER_PREFIX + name
    }

    public func GenerateInitCjObjectName(target: FuncDecl): String {
        let params = BodyOf(target).paramLists[0].params
        let ctorName = GetObjCDeclName(target)
        let mangledCtorName = GetMangledMethodName(mangler, params, ctorName)
        var name = GetObjCFullDeclName(target.outerDecl.getOrThrow()) + "_" + mangledCtorName
        name = name.replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name
    }

    public func GenerateInitCjObjectName(target: Decl): String {
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            return GenerateInitCjObjectName(funcDecl)
        } else if (let Some(varDecl) <- (target as VarDecl)) {
            return GenerateInitCjObjectName(varDecl)
        }
        CJC_ABORT()
        return ""
    }

    public func GenerateDeleteCjObjectName(target: Decl): String {
        let name = GetObjCFullDeclName(target).
            replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + DELETE_CJ_OBJECT_SUFFIX
    }

    public func GenerateLockCjObjectName(target: Decl): String {
        let name = GetObjCFullDeclName(target).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + LOCK_CJ_OBJECT_SUFFIX
    }

    public func GenerateUnlockCjObjectName(target: Decl): String {
        let name = GetObjCFullDeclName(target).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + UNLOCK_CJ_OBJECT_SUFFIX
    }

    public func GenerateMethodWrapperName(target: FuncDecl): String {
        let params = BodyOf(target).paramLists[0].params
        let methodName = GetObjCDeclName(target)
        let mangledMethodName = GetMangledMethodName(mangler, params, methodName)
        let outerDeclName = GetObjCFullDeclName(target.outerDecl.getOrThrow())
        var name = outerDeclName + "." + mangledMethodName
        name = name.replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name
    }

    public func GeneratePropGetterWrapperName(target: PropDecl): String {
        let outerDeclName = GetObjCFullDeclName(target.outerDecl.getOrThrow())
        let name = (outerDeclName + "." + GetObjCDeclName(target)).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + WRAPPER_GETTER_SUFFIX
    }

    public func GetFieldGetterWrapperName(target: VarDecl): String {
        let outerDeclName = GetObjCFullDeclName(target.outerDecl.getOrThrow())
        let name = (outerDeclName + "." + GetObjCDeclName(target)).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + WRAPPER_GETTER_SUFFIX
    }

    public func GetFieldSetterWrapperName(target: VarDecl): String {
        let outerDeclName = GetObjCFullDeclName(target.outerDecl.getOrThrow())
        let name = (outerDeclName + "." + GetObjCDeclName(target)).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + WRAPPER_SETTER_SUFFIX
    }

    public static func GetUserDefinedObjCName(target: Decl): Option<String> {
        if (let Some(annotations) <- target.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                if (annotation.kind != AstAnnotationKind.OBJ_C &&
                    annotation.kind != AstAnnotationKind.OBJ_C_MIRROR &&
                    annotation.kind != AstAnnotationKind.OBJ_C_IMPL &&
                    annotation.kind != AstAnnotationKind.FOREIGN_NAME) {
                    continue
                }

                CJC_ASSERT(annotation.args.size < 2)
                if (annotation.args.isEmpty()) {
                    break
                }

                let expr = annotation.args[0].expr.getOrThrow()
                CJC_ASSERT(expr.astKind == ASTKind.LIT_CONST_EXPR)
                let literal = (expr as LitConstExpr) ?? throw NoneValueException("Expected LitConstExpr")
                return Some(literal.stringValue)
            }
        }

        return None
    }

    public static func GetObjCDeclName(target: Decl): String {
        if (let Some(foreignName) <- GetUserDefinedObjCName(target)) {
            return foreignName
        }

        if (let Some(funcDecl) <- (target as FuncDecl)) {
            let paramSize = if (let Some(body) <- funcDecl.funcBody && !body.paramLists.isEmpty()) {
                body.paramLists[0].params.size
            } else {
                0
            }
            if (paramSize == 0) {
                if (TyOf(target).HasGeneric() && !target.identifierForLsp.isEmpty()) {
                    var actualEnumName = target.identifier.Val().replace("$", "")
                    if (let Some(pos) <- actualEnumName.indexOf(target.identifierForLsp)) {
                        actualEnumName = actualEnumName[0..pos] + "_" + actualEnumName[pos..]
                    }
                    return actualEnumName
                }
                return target.identifier.Val()
            }

            if (paramSize == 1) {
                return target.identifier.Val() + ":"
            }

            if (paramSize > 1) {
                var colons = ""
                for (_ in 0..paramSize) {
                    colons += ":"
                }
                return target.identifier.Val() + colons
            }
        }

        return target.identifier.Val()
    }

    public func GetObjCGetterName(target: Decl): String {
        if (let Some(foreignName) <-
            GetSingleArgumentAnnotationValue(target, AstAnnotationKind.FOREIGN_GETTER_NAME)) {
            return foreignName
        }

        if (let Some(foreignName) <- GetUserDefinedObjCName(target)) {
            return foreignName
        }

        return target.identifier.Val()
    }

    public func GetObjCSetterName(target: Decl): String {
        if (let Some(foreignName) <-
            GetSingleArgumentAnnotationValue(target, AstAnnotationKind.FOREIGN_SETTER_NAME)) {
            return foreignName
        }

        if (let Some(foreignName) <- GetUserDefinedObjCName(target)) {
            return MakeSetterName(foreignName)
        }

        return MakeSetterName(target.identifier.Val())
    }

    public static func MakeSetterName(propName: String): String {
        return "set" + propName[0..1].toAsciiUpper() + propName[1..] + ":"
    }

    public func GetObjCDeclSelectorComponents(target: FuncDecl): ArrayList<String> {
        let fullName = GetObjCDeclName(target)
        let result = ArrayList<String>()
        var pos: Int64 = 0
        while (pos < fullName.size) {
            if (let Some(newPos) <- fullName.indexOf(":", pos)) {
                result.add(fullName[pos..newPos])
                pos = newPos + 1
            } else {
                result.add(fullName[pos..])
                break
            }
        }

        let funcBody = BodyOf(target)
        var actualArgumentSize: Int64 = 0
        for (paramList in funcBody.paramLists) {
            actualArgumentSize += paramList.params.size
        }
        if ((actualArgumentSize == 0 && result.size == 1) || actualArgumentSize == result.size) {
            return result
        }
        for (index in (result.size - 1)..=actualArgumentSize : -1) {
            result.remove(at: index)
        }
        if (actualArgumentSize > result.size) {
            let namedTail = ArrayList<String>()
            for (paramListIndex in (funcBody.paramLists.size - 1)..=0 : -1) {
                let params = funcBody.paramLists[paramListIndex].params
                for (paramIndex in (params.size - 1)..=0 : -1) {
                    namedTail.add(params[paramIndex].identifier.Val())
                    if (namedTail.size + result.size == actualArgumentSize) {
                        for (tailIndex in (namedTail.size - 1)..=0 : -1) {
                            result.add(namedTail[tailIndex])
                        }
                        return result
                    }
                }
            }
        }
        return result
    }

    public func GetObjCFullDeclName(target: Decl): String {
        if (let Some(name) <- GetUserDefinedObjCName(target)) {
            return name
        }
        return target.fullPackageName + "." + target.identifier.Val()
    }

    public func GetPropSetterWrapperName(target: PropDecl): String {
        let outerDeclName = GetObjCFullDeclName(target.outerDecl.getOrThrow())
        let name = (outerDeclName + "." + GetObjCDeclName(target)).replace(".", "_").replace(":", "_")
        return WRAPPER_PREFIX + name + WRAPPER_SETTER_SUFFIX
    }
}
