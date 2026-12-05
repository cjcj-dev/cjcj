package cjcj::sema.GenericInstantiation

import cjcj::ast.*

public func GetDeclTy(decl: Decl): Option<Ty> {
    if (decl.astKind == ASTKind.EXTEND_DECL) {
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                return extendedType.GetTy()
            }
        }
    }
    return decl.GetTy()
}

public func GetOuterStructDecl(decl: Decl): Option<Decl> {
    var outerDecl = decl.outerDecl
    while (let Some(currentDecl) <- outerDecl) {
        if (currentDecl.IsNominalDecl()) {
            return currentDecl
        }
        outerDecl = currentDecl.outerDecl
    }
    return None
}
