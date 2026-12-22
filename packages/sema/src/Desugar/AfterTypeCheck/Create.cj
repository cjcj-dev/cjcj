package cjcj::sema.Desugar.AfterTypeCheck

import cjcj::ast.*
import cjcj::sema.*

private func declOfTy(ty: Ty): Option<Decl> {
    if (let Some(classTy) <- (ty as ClassTy)) {
        if (let Some(decl) <- classTy.declPtr) {
            return decl
        }
    }
    if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
        if (let Some(decl) <- interfaceTy.declPtr) {
            return decl
        }
    }
    if (let Some(structTy) <- (ty as StructTy)) {
        if (let Some(decl) <- structTy.declPtr) {
            return decl
        }
    }
    if (let Some(enumTy) <- (ty as EnumTy)) {
        if (let Some(decl) <- enumTy.declPtr) {
            return decl
        }
    }
    if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
        if (let Some(decl) <- aliasTy.declPtr) {
            return decl
        }
    }
    return None
}

private func isFinalRuntimeTy(ty: Ty): Bool {
    if (ty.IsStruct() || ty.IsEnum() || ty.IsPointer() || ty.IsCString() || ty.IsPrimitive() ||
        ty.IsArray() || ty.kind == TypeKind.TYPE_VARRAY) {
        return true
    }
    if (let Some(classTy) <- (ty as ClassTy)) {
        if (let Some(classDecl) <- classTy.declPtr) {
            return !classDecl.TestAnyAttr(Attribute.ABSTRACT, Attribute.OPEN)
        }
    }
    return false
}

public func IsNeedRuntimeCheck(typeManager: TypeManager, srcTy: Ty, targetTy: Ty): Bool {
    if (targetTy.IsNothing()) {
        return false
    }
    if (isFinalRuntimeTy(srcTy) && isFinalRuntimeTy(targetTy)) {
        if (let Some(srcDecl) <- declOfTy(srcTy)) {
            if (let Some(targetDecl) <- declOfTy(targetTy)) {
                return refEq(srcDecl, targetDecl)
            }
            return false
        }
        if (let Some(_) <- declOfTy(targetTy)) {
            return false
        }
    }
    return (srcTy.IsClassLike() && targetTy.IsClassLike()) || srcTy.IsGeneric() || targetTy.IsGeneric() ||
        srcTy.HasGeneric() || targetTy.HasGeneric() ||
        typeManager.IsSubtype(srcTy, targetTy, implicitBoxed: true, allowOptionBox: false,
            includeArkTSImplicitSupertype: false) ||
        typeManager.IsSubtype(targetTy, srcTy, implicitBoxed: true, allowOptionBox: false,
            includeArkTSImplicitSupertype: false)
}

public func CreateRuntimePreparedTypePattern(typeManager: TypeManager, pattern: Pattern, typeNode: Type,
    selector: Expr): TypePattern {
    let typePattern = CreateTypePattern(pattern, typeNode, selector)
    if (let Some(selectorTy) <- selector.GetTy()) {
        if (let Some(patternTy) <- typePattern.GetTy()) {
            typePattern.matchBeforeRuntime =
                typeManager.IsSubtype(selectorTy, patternTy, implicitBoxed: true, allowOptionBox: false,
                    includeArkTSImplicitSupertype: false)
            typePattern.needRuntimeTypeCheck =
                !typePattern.matchBeforeRuntime && IsNeedRuntimeCheck(typeManager, selectorTy, patternTy)
        } else {
            typePattern.matchBeforeRuntime = false
            typePattern.needRuntimeTypeCheck = false
        }
    } else {
        typePattern.matchBeforeRuntime = false
        typePattern.needRuntimeTypeCheck = false
    }
    return typePattern
}

// Both `as` and `??` specialize Some for the operand's payload mode.
func GetSomeConstructorTy(typeManager: TypeManager, payload: Ty, payloadMode: ASTMode,
    optionTy: Ty, optionMode: ASTMode): FuncTy {
    let cfg = FuncTyConfig()
    cfg.paramModes = [payloadMode]
    cfg.retMode = optionMode
    return typeManager.GetFunctionTy([payload], optionTy, cfg: cfg)
}

func CreateTypeTestCase(pattern: Pattern, result: Expr, mode: ASTMode): MatchCase {
    result.resolvedMode = mode
    let matchCase = CreateMatchCase(pattern, result)
    matchCase.resolvedMode = mode
    if (let Some(block) <- matchCase.exprOrDecls) { block.resolvedMode = mode }
    return matchCase
}
