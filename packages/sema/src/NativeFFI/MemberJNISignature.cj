package cjcj::sema.NativeFFI

import std.collection.*
import cjcj::ast.*
import cjcj::utils.*

/** The Java-visible type owning `jobject`'s members: a synthetic class stands in for the mirror it inherits. */
private func GetSignatureOwnerTy(jobject: ClassLikeDecl): Ty {
    let ownTy = TyOf(jobject)
    if (!IsSynthetic(jobject)) {
        return ownTy
    }
    let parents = jobject.inheritedTypes
    CJC_ASSERT_WITH_MSG(!parents.isEmpty(), "JObject must inherit Cangjie Object")
    let parent = if (parents.size > 1) { parents[1] } else { parents[0] }
    return TyOf(parent)
}

public class MemberJNISignature {
    public var classTypeSignature: String
    public var name: String
    public var signature: String

    public init(classTypeSignature: String, name: String, signature: String) {
        this.classTypeSignature = classTypeSignature
        this.name = name
        this.signature = signature
    }

    public init(utils: Utils, member: FuncDecl) {
        let jobject = (member.outerDecl.getOrThrow() as ClassLikeDecl).getOrThrow()
        classTypeSignature = utils.GetJavaClassNormalizeSignature(GetSignatureOwnerTy(jobject))
        name = GetJavaMemberName(member)
        CJC_ASSERT(member.astKind == ASTKind.FUNC_DECL)
        let body = BodyOf(member)
        signature = utils.GetJavaTypeSignature(TyOf(body.retType.getOrThrow()),
            GetParamTys(body.paramLists[0]), fullPackageName: member.fullPackageName)
    }

    public init(utils: Utils, member: PropDecl) {
        let jobject = (member.outerDecl.getOrThrow() as ClassLikeDecl).getOrThrow()
        classTypeSignature = utils.GetJavaClassNormalizeSignature(GetSignatureOwnerTy(jobject))
        name = GetJavaMemberName(member)
        CJC_ASSERT(member.astKind == ASTKind.PROP_DECL)
        signature = utils.GetJavaTypeSignature(TyOf(member),
            fullPackageName: member.fullPackageName)
    }

    public init(utils: Utils, member: Decl, jobject: ClassLikeDecl) {
        classTypeSignature = utils.GetJavaClassNormalizeSignature(GetSignatureOwnerTy(jobject))
        name = GetJavaMemberName(member)
        CJC_ASSERT(member.astKind == ASTKind.FUNC_DECL || member.astKind == ASTKind.PROP_DECL)
        signature = utils.GetJavaTypeSignature(TyOf(member),
            fullPackageName: member.fullPackageName)
    }
}
