package cjcj::sema.Desugar.AfterTypeCheck

import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.IsNeedRuntimeCheck as SemaIsNeedRuntimeCheck

public func IsNeedRuntimeCheck(typeManager: TypeManager, srcTy: Ty, targetTy: Ty): Bool {
    return SemaIsNeedRuntimeCheck(typeManager, srcTy, targetTy)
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
