package cjcj::sema.NativeFFI.Java

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as JavaAnnotationKind
import cjcj::basic.{DEFAULT_POSITION, DiagnosticEngine, DiagKindRefactor, MakeRange}
import cjcj::basic.Range as BasicRange
import cjcj::mangle.BaseMangler
import cjcj::modules.SemaImportManager
import cjcj::option.MaybeString
import cjcj::sema.{MakeRangeForDeclIdentifier, TypeManager}
import cjcj::sema.NativeFFI.{GetJavaFQName, GetJavaFQSourceCodeName, HasPredefinedJavaName, InteropLibBridge, IsJArray}
import cjcj::utils.CJC_ASSERT

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp:16-31.
private func MakeJavaImplJavaNameRange(decl: ClassLikeDecl): BasicRange {
    if (!HasPredefinedJavaName(decl)) {
        return MakeRangeForDeclIdentifier(decl)
    }
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (anno in annotations) {
            if (anno.kind != JavaAnnotationKind.JAVA_IMPL && anno.kind != JavaAnnotationKind.JAVA) {
                continue
            }
            return MakeRange(anno.GetBegin(), decl.identifier.End())
        }
    }
    return MakeRange(decl.identifier.Begin(), decl.identifier.End())
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp:33-46.
private func DiagJavaImplRedefinitionInJava(
    diag: DiagnosticEngine,
    decl: ClassLikeDecl,
    prevDecl: ClassLikeDecl
): Unit {
    if (decl.TestAttr(Attribute.IS_BROKEN)) {
        return
    }
    let prevDeclFqName = GetJavaFQSourceCodeName(prevDecl)
    CJC_ASSERT(GetJavaFQSourceCodeName(decl) == prevDeclFqName)
    let rangePrev = MakeJavaImplJavaNameRange(prevDecl)
    let rangeNext = MakeJavaImplJavaNameRange(decl)
    let builder = DiagnoseRefactor(diag, DiagKindRefactor.sema_java_impl_redefinition,
        prevDecl, rangeNext, arguments: [prevDeclFqName])
    AddNote(builder, decl, rangePrev, "'" + prevDeclFqName + "' is previously declared here")
    builder.Emit()
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp:67-84.
private func DiagJavaDeclCannotInheritPureCangjieType(
    diag: DiagnosticEngine,
    decl: ClassLikeDecl
): Unit {
    CJC_ASSERT(IsMirror(decl) || IsImpl(decl))
    let kind = if (IsMirror(decl)) {
        DiagKindRefactor.sema_java_mirror_cannot_inherit_pure_cangjie_type
    } else {
        DiagKindRefactor.sema_java_impl_cannot_inherit_pure_cangjie_type
    }
    let builder = DiagnoseRefactor(diag, kind, decl)
    for (superType in decl.inheritedTypes) {
        let superDeclOpt = Ty.GetDeclOfTy(superType.GetTy())
        CJC_ASSERT(superDeclOpt.isSome())
        let superDecl = superDeclOpt.getOrThrow()
        let superTy = superDecl.GetTy().getOrThrow()
        if (!IsMirror(superDecl) && !IsImpl(superDecl) && !superTy.IsObject() && !superTy.IsAny()) {
            AddNote(builder, superType,
                "'" + superType.ToString() + "' is not a java-compatible type")
        }
    }
    builder.Emit()
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp:48-65.
private func DiagJavaMirrorChildMustBeAnnotated(
    diag: DiagnosticEngine,
    decl: ClassLikeDecl
): Unit {
    var parentDecl: Option<Decl> = None
    for (parentType in decl.inheritedTypes) {
        if (let Some(parent) <- (parentType.GetTy().getOrThrow() as ClassTy)) {
            parentDecl = Some<Decl>(parent.decl.getOrThrow())
        } else if (let Some(parent) <- (parentType.GetTy().getOrThrow() as InterfaceTy)) {
            parentDecl = Some<Decl>(parent.decl.getOrThrow())
        }
        if (parentDecl.isSome() && IsMirror(parentDecl.getOrThrow())) {
            break
        }
    }
    let parent = parentDecl.getOrThrow()
    let builder = DiagnoseRefactor(diag,
        DiagKindRefactor.sema_java_mirror_subtype_must_be_annotated,
        decl,
        arguments: [parent.identifier.Val()])
    builder.AddMainHintArguments(decl.identifier.Val())
    builder.Emit()
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/TypeCheckJavaInterop.cpp:36-60.
private func IsJavaMirrorSubtype(ty: Ty): Bool {
    if (let Some(classTy) <- (ty as ClassTy)) {
        if (let Some(superClassTy) <- classTy.GetSuperClassTy()) {
            if (!superClassTy.IsObject()) {
                if (!IsJavaMirrorSubtype(superClassTy) &&
                    !(superClassTy.decl.isSome() && IsMirror(superClassTy.decl.getOrThrow()))) {
                    return false
                }
                return true
            }
        }
    }
    if (let Some(classLikeTy) <- (ty as ClassLikeTy)) {
        let parents = classLikeTy.GetSuperInterfaceTys()
        if (parents.isEmpty()) {
            return false
        }
        for (parent in parents) {
            if (parent.decl.isSome() && IsMirror(parent.decl.getOrThrow())) {
                return true
            }
        }
    }
    return false
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/EscapeChecks.cpp:24-42.
private func CollectJavaTypes(ty: Ty, javaDecls: ArrayList<Decl>): Unit {
    if (ty.IsTuple()) {
        for (typeArg in ty.typeArgs) {
            CollectJavaTypes(typeArg, javaDecls)
        }
    }
    if (ty.IsCoreOptionType()) {
        CollectJavaTypes(ty.typeArgs[0], javaDecls)
    }
    if (let Some(decl) <- Ty.GetDeclOfTy(Some(ty))) {
        if (IsMirror(decl) || IsImpl(decl)) {
            javaDecls.add(decl)
        }
    }
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/DiagsInterop.cpp:136-154.
private func DiagJavaTypesAsGenericParam(diag: DiagnosticEngine, expr: Node,
    javaDecls: ArrayList<Decl>): Unit {
    if (javaDecls.isEmpty()) {
        return
    }
    let primary = javaDecls[javaDecls.size - 1]
    let genericDecl = expr.GetTarget().getOrThrow()
    let builder = DiagnoseRefactor(diag, DiagKindRefactor.sema_generic_parameter_of_java_type,
        expr, arguments: [primary.identifier.Val(), genericDecl.identifier.Val()])
    for (index in 0..javaDecls.size - 1) {
        builder.AddNote("It also uses '@Java' type '" + javaDecls[index].identifier.Val() + "'")
    }
    builder.Emit()
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/EscapeChecks.cpp:44-60.
private func CollectJavaTypesAndDiag(diag: DiagnosticEngine, expr: NameReferenceExpr): Unit {
    let javaDecls = ArrayList<Decl>()
    if (let Some(instantiationTypes) <- expr.GetInstantiationTypesOrNone()) {
        for (ty in instantiationTypes) {
            CollectJavaTypes(ty, javaDecls)
        }
    }
    DiagJavaTypesAsGenericParam(diag, expr, javaDecls)
}

private func CollectJavaTypesAndDiag(diag: DiagnosticEngine, typeNode: RefType): Unit {
    let javaDecls = ArrayList<Decl>()
    if (let Some(typeArguments) <- typeNode.GetTypeArgumentsOrNone()) {
        for (typeArg in typeArguments) {
            if (let Some(ty) <- typeArg.GetTy()) {
                CollectJavaTypes(ty, javaDecls)
            }
        }
    }
    DiagJavaTypesAsGenericParam(diag, typeNode, javaDecls)
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/EscapeChecks.cpp:62-82.
private func IsInstantiationWithJavaTypeAllowed(ty: Ty): Bool {
    return ty.IsCoreOptionType() || IsJArray(ty)
}

private func IsInstantiationWithJavaTypeAllowed(expr: NameReferenceExpr): Bool {
    let target = expr.GetTarget()
    if (let None <- target) {
        return true
    }
    let targetDecl = target.getOrThrow()
    if (let Some(ty) <- targetDecl.GetTy()) {
        if (IsInstantiationWithJavaTypeAllowed(ty)) {
            return true
        }
    }
    if (let Some(outerDecl) <- targetDecl.outerDecl) {
        if (let Some(ty) <- outerDecl.GetTy()) {
            if (IsInstantiationWithJavaTypeAllowed(ty)) {
                return true
            }
        }
    }
    return false
}

// C++ src/Sema/NativeFFI/Java/AfterTypeCheck/JavaInteropManager.h:23-80.
public class JavaInteropManager {
    private let importManager: SemaImportManager
    private let typeManager: TypeManager
    private let diag: DiagnosticEngine
    private let mangler: BaseMangler
    private let javagenOutputPath: MaybeString
    private let outputPath: String
    private let targetTriple: String
    private var hasMirrorOrImpl: Bool = false
    private var hasPackageJavaDecl: Option<Bool> = None
    private var hasImportedJavaType: Option<Bool> = None

    public init(importManager: SemaImportManager, typeManager: TypeManager, diag: DiagnosticEngine,
        mangler: BaseMangler, javagenOutputPath: MaybeString, outputPath: String, targetTriple: String) {
        this.importManager = importManager
        this.typeManager = typeManager
        this.diag = diag
        this.mangler = mangler
        this.javagenOutputPath = javagenOutputPath
        this.outputPath = outputPath
        this.targetTriple = targetTriple
    }

    // C++ TypeCheckJavaInterop.cpp:351-375.
    public func CheckImplRedefinition(pkg: Package): Unit {
        let javaNameToDecl = HashMap<String, ClassLikeDecl>()
        var pkgHasJava = false
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                    pkgHasJava = true
                }
                let classLikeDecl = decl as ClassLikeDecl
                if (classLikeDecl.isNone() || decl.TestAttr(Attribute.IS_BROKEN)) {
                    continue
                }
                let value = classLikeDecl.getOrThrow()
                if (!IsImpl(value)) {
                    continue
                }
                let name = GetJavaFQName(value)
                if (javaNameToDecl.contains(name)) {
                    DiagJavaImplRedefinitionInJava(diag, value, javaNameToDecl[name])
                    value.EnableAttr(Attribute.IS_BROKEN)
                    continue
                }
                javaNameToDecl[name] = value
            }
        }
        hasPackageJavaDecl = Some(pkgHasJava)
    }

    // C++ TypeCheckJavaInterop.cpp:280-287.
    public func CheckInheritance(decl: ClassLikeDecl): Unit {
        CheckJavaMirrorSubtypeAttrClassLikeDecl(decl)
        if (IsMirror(decl) || IsImpl(decl)) {
            CheckNonJavaSuperType(decl)
        }
    }

    // C++ TypeCheckJavaInterop.cpp:289-308.
    private func CheckNonJavaSuperType(decl: ClassLikeDecl): Unit {
        CJC_ASSERT(IsMirror(decl) || IsImpl(decl))
        for (superDecl in decl.GetAllSuperDecls()) {
            let superTy = superDecl.GetTy().getOrThrow()
            if (!IsMirror(superDecl) && !IsImpl(superDecl) && !superTy.IsObject() && !superTy.IsAny()) {
                DiagJavaDeclCannotInheritPureCangjieType(diag, decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
                return
            }
        }
        if (decl.TestAttr(Attribute.JAVA_EXPORT) &&
            !IsJavaMirrorSubtype(decl.GetTy().getOrThrow())) {
            DiagnoseRefactor(diag,
                DiagKindRefactor.sema_java_mirror_subtype_anno_must_inherit_mirror,
                decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }

    // C++ TypeCheckJavaInterop.cpp:310-318.
    private func CheckJavaMirrorSubtypeAttrClassLikeDecl(decl: ClassLikeDecl): Unit {
        if (IsJavaMirrorSubtype(decl.GetTy().getOrThrow())) {
            if (!decl.TestAnyAttr(Attribute.JAVA_EXPORT, Attribute.JAVA_FOREIGN)) {
                DiagJavaMirrorChildMustBeAnnotated(diag, decl)
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }

    // C++ TypeCheckJavaInterop.cpp:320-331.
    private func CheckExtendDecl(decl: ExtendDecl): Unit {
        let ty = decl.extendedType.getOrThrow().GetTy().getOrThrow()
        if (!IsMirror(ty) && !IsImpl(ty)) {
            return
        }
        if (!decl.inheritedTypes.isEmpty()) {
            let kind = if (IsMirror(ty)) { DiagKindRefactor.sema_java_mirror_cannot_be_extended_with_interface }
                else { DiagKindRefactor.sema_java_impl_cannot_be_extended_with_interface }
            DiagnoseRefactor(diag, kind, decl).Emit()
            decl.EnableAttr(Attribute.IS_BROKEN)
        }
    }

    // C++ TypeCheckJavaInterop.cpp:333-349.
    public func CheckJavaMirrorTypes(decl: ClassLikeDecl): Unit {
        JavaInteropTypeChecker(false, diag).CheckJavaCompatibleDeclSignature(decl)
    }

    public func CheckJavaImplTypes(decl: ClassLikeDecl): Unit {
        JavaInteropTypeChecker(true, diag).CheckJavaCompatibleDeclSignature(decl)
    }

    private static func FileHasJavaDecl(file: File): Bool {
        for (decl in file.decls) {
            if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
                return true
            }
        }
        return false
    }

    private static func PackageHasJavaDecl(pkg: Package): Bool {
        for (file in pkg.files) {
            if (FileHasJavaDecl(file)) {
                return true
            }
        }
        return false
    }

    private func HasAnyJavaDeclForFile(file: File): Bool {
        if (hasMirrorOrImpl) {
            return true
        }
        if (let Some(cached) <- hasPackageJavaDecl) {
            if (cached) {
                return true
            }
        } else if (let Some(pkg) <- file.curPackage) {
            let found = PackageHasJavaDecl(pkg)
            hasPackageJavaDecl = Some(found)
            if (found) {
                return true
            }
        } else if (FileHasJavaDecl(file)) {
            return true
        }
        return HasImportedJavaTypeCached()
    }

    // C++ TypeCheckJavaInterop.cpp:377-390.
    public func CheckTypes(file: File): Unit {
        if (!HasAnyJavaDeclForFile(file)) {
            return
        }
        for (decl in file.decls) {
            if (let Some(classLikeDecl) <- (decl as ClassLikeDecl)) {
                CheckInheritance(classLikeDecl)
                CheckTypes(classLikeDecl)
            } else if (let Some(extendDecl) <- (decl as ExtendDecl)) {
                CheckExtendDecl(extendDecl)
            }
            CheckGenericsInstantiation(decl)
        }
    }

    // C++ TypeCheckJavaInterop.cpp:392-418.
    public func CheckTypes(classLikeDecl: ClassLikeDecl): Unit {
        if (!classLikeDecl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) {
            return
        }
        hasMirrorOrImpl = true
        if (classLikeDecl.IsJavaForeign()) {
            CheckJavaMirrorTypes(classLikeDecl)
        } else if (classLikeDecl.IsJavaExport()) {
            CJC_ASSERT(classLikeDecl.astKind != ASTKind.INTERFACE_DECL)
            CJC_ASSERT(!classLikeDecl.TestAttr(Attribute.ABSTRACT))
            CheckJavaImplTypes(classLikeDecl)
        }
    }

    // C++ EscapeChecks.cpp:86-100.
    private func CheckGenericsInstantiation(decl: Decl): Unit {
        Walker(decl, visitPre: { node: Node =>
            if (let Some(nameRefExpr) <- (node as NameReferenceExpr)) {
                if (!IsInstantiationWithJavaTypeAllowed(nameRefExpr)) {
                    CollectJavaTypesAndDiag(diag, nameRefExpr)
                }
            } else if (let Some(refType) <- (node as RefType)) {
                if (let Some(ty) <- refType.GetTy()) {
                    if (!IsInstantiationWithJavaTypeAllowed(ty)) {
                        CollectJavaTypesAndDiag(diag, refType)
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }

    private func HasImportedJavaType(): Bool {
        for (packageDecl in importManager.GetAllImportedPackages(true)) {
            for (file in packageDecl.srcPackage.files) {
                for (decl in file.decls) {
                    if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) { return true }
                }
                for (decl in file.exportedInternalDecls) {
                    if (decl.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)) { return true }
                }
            }
        }
        return false
    }

    private func HasImportedJavaTypeCached(): Bool {
        if (let Some(cached) <- hasImportedJavaType) {
            return cached
        }
        let result = HasImportedJavaType()
        hasImportedJavaType = Some(result)
        return result
    }

    // C++ DesugarPackage.cpp:56-77.
    public func DesugarPackage(pkg: Package,
        desugarPropRef: (Node) -> Unit): Unit {
        if (!InteropLibBridge.IsInteropLibAccessible(importManager)) {
            if (hasMirrorOrImpl) {
                diag.DiagnoseRefactor(DiagKindRefactor.sema_java_mirror_interoplib_must_be_imported,
                    DEFAULT_POSITION).Emit()
            }
            return
        }
        if (!hasMirrorOrImpl && !HasImportedJavaTypeCached()) { return }
        let desugarer = JavaDesugarManager(importManager, typeManager, diag, mangler, javagenOutputPath, outputPath)
        let ctx = AfterTypeCheckContext(importManager, typeManager, pkg, hasMirrorOrImpl, targetTriple)
        if (hasMirrorOrImpl) {
            desugarer.ProcessJavaMirrorImplStages(ctx, desugarPropRef)
        }
        desugarer.ProcessCallSiteDesugarStages(ctx)
    }
}
