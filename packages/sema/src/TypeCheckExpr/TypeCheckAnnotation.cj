package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.SemaImportManager
import cjcj::sema.*
import cjcj::sema.NativeFFI.Java.CheckJavaHasDefaultAnnotation
import cjcj::utils.CJC_ASSERT

internal func DiagAnnotationArgTarget(diag: BasicDiagnosticEngine, node: Node): Unit {
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_annotation_arg_target, node).Emit()
}

private func DesugarCustomAnnotation(annotation: Annotation): Option<CallExpr> {
    let baseExpr = annotation.baseExpr ?? return None
    let callExpr = CreateCallExpr(baseExpr, annotation.args)
    callExpr.callKind = CallKind.CALL_ANNOTATION
    CopyBasicInfo(annotation, callExpr)
    AddCurFile(callExpr, file: annotation.curFile)
    return Some(callExpr)
}

private func RecoverToCustomAnnotation(annotation: Annotation, callExpr: CallExpr): Unit {
    RecoverToCallExpr(callExpr)
    if (let Some(baseExpr) <- annotation.baseExpr) {
        if (let Some(refExpr) <- (baseExpr as NameReferenceExpr)) {
            if ((let Some(callOrPattern) <- refExpr.callOrPattern) && callOrPattern == callExpr) {
                refExpr.callOrPattern = None
            }
        }
    }
}

private func DesugarAnnotationsArray(
    importManager: SemaImportManager,
    typeManager: TypeManager,
    decl: Decl,
    annotations: ArrayList<Annotation>,
    annotationsArray: ArrayList<Expr>
): Unit {
    if (!annotationsArray.isEmpty()) {
        let objectClass = importManager.GetCoreDecl<ClassDecl>("Object")
        let arrayStruct = importManager.GetCoreDecl<StructDecl>("Array")
        if ((let Some(objectDecl) <- objectClass) && (let Some(arrayDecl) <- arrayStruct)) {
            let arrayTy = typeManager.GetStructTy(arrayDecl, [objectDecl.GetTy().getOrThrow()])
            let arrayLit = CreateArrayLit(annotationsArray, arrayTy)
            decl.annotationsArray = Some(arrayLit)
            arrayLit.EnableAttr(Attribute.IS_ANNOTATION)
        } else {
            CJC_ASSERT(annotations.size == annotationsArray.size)
            for (idx in 0..annotations.size) {
                let call = (annotationsArray[idx] as CallExpr) ?? throw NoneValueException("Expected annotation call")
                RecoverToCustomAnnotation(annotations[idx], call)
            }
        }
    }
}

private func CheckCustomAnnotationPlace(
    diag: BasicDiagnosticEngine,
    decl: Decl,
    annotation: Annotation
): Bool {
    let declsInType = decl.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_STRUCT, Attribute.IN_ENUM) ||
        decl.TestAttr(Attribute.IN_EXTEND)
    let isVarOrFunc = (decl is VarDeclAbstract) || (decl is FuncDecl)
    let validCustomAnnotationPlace = decl.IsNominalDecl() || IsInstanceConstructor(decl) ||
        decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) || declsInType ||
        (decl.astKind == ASTKind.FUNC_PARAM && decl.outerDecl.isSome()) ||
        (decl.TestAttr(Attribute.GLOBAL) && isVarOrFunc)
    if (!validCustomAnnotationPlace) {
        let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_annotation_custom_place,
            MakeRangeForDeclIdentifier(decl))
        AddHint(builder, annotation)
        builder.AddNote("custom annotations can only be used on non-local declarations")
        builder.Emit()
    }
    return validCustomAnnotationPlace
}

private func CheckForeignSetterNameAnnotation(
    diag: BasicDiagnosticEngine,
    annotation: Annotation,
    decl: Decl
): Unit {
    CJC_ASSERT(annotation.kind == AstAnnotationKind.FOREIGN_SETTER_NAME)
    if ((let Some(propDecl) <- (decl as PropDecl)) && !propDecl.isVar) {
        DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_objc_setter_name_on_immutable_prop, annotation).Emit()
    }
}

extend TypeChecker {
    private func CheckCustomAnnotation(
        ctx: ASTContext,
        decl: Decl,
        annotation: Annotation
    ): Option<CallExpr> {
        CJC_ASSERT(annotation.kind == AstAnnotationKind.CUSTOM)
        let callExpr = DesugarCustomAnnotation(annotation) ?? return None
        if (Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, callExpr)) &&
            CheckCustomAnnotationPlace(requiredDiag, decl, annotation)) {
            CJC_ASSERT(callExpr.GetTy().getOrThrow().IsClass())
            return Some(callExpr)
        }
        RecoverToCustomAnnotation(annotation, callExpr)
        return None
    }

    internal func CheckAnnotations(ctx: ASTContext, decl: Decl): Unit {
        let annotations = ArrayList<Annotation>()
        let annotationsArray = ArrayList<Expr>()
        if (let Some(declAnnotations) <- decl.GetAnnotationsOrNone()) {
            for (annotation in declAnnotations) {
                if (annotation.kind == AstAnnotationKind.ANNOTATION) {
                    CheckAnnotationDecl(ctx, annotation)
                } else if (annotation.kind == AstAnnotationKind.CUSTOM) {
                    if (let Some(callExpr) <- CheckCustomAnnotation(ctx, decl, annotation)) {
                        CJC_ASSERT(Ty.IsTyCorrect(callExpr.GetTy()))
                        if (!annotation.isCompileTimeVisible) {
                            callExpr.EnableAttr(Attribute.NO_REFLECT_INFO)
                        }
                        annotationsArray.add(callExpr)
                        annotations.add(annotation)
                    }
                } else if (annotation.kind == AstAnnotationKind.C ||
                    annotation.kind == AstAnnotationKind.CALLING_CONV ||
                    annotation.kind == AstAnnotationKind.FASTNATIVE ||
                    annotation.kind == AstAnnotationKind.FROZEN) {
                    continue
                } else if (annotation.kind == AstAnnotationKind.JAVA_HAS_DEFAULT) {
                    CheckJavaHasDefaultAnnotation(requiredDiag, annotation, decl)
                } else if (annotation.kind == AstAnnotationKind.FOREIGN_SETTER_NAME) {
                    CheckForeignSetterNameAnnotation(requiredDiag, annotation, decl)
                } else {
                    for (arg in annotation.args) {
                        let _ = SynthesizeNode(ctx, SynPos.EXPR_ARG, arg)
                    }
                }
            }
        }
        DesugarAnnotationsArray(requiredImports, impl.typeManager, decl,
            annotations, annotationsArray)
    }

    internal func CheckAnnotationDecl(ctx: ASTContext, annotation: Annotation): Unit {
        if (annotation.TestAttr(Attribute.TOOL_ADD)) {
            return
        }
        CJC_ASSERT(annotation.kind == AstAnnotationKind.ANNOTATION)
        if (annotation.args.isEmpty()) {
            return
        }
        if (annotation.args.size > 1) {
            DiagAnnotationArgTarget(requiredDiag, annotation)
            return
        }
        let arg = annotation.args[0]
        if (arg.name.Val() != "target") {
            DiagAnnotationArgTarget(requiredDiag, arg)
            return
        }
        let expr = arg.expr.getOrThrow()
        if (expr.astKind != ASTKind.ARRAY_LIT) {
            DiagnoseRefactor(requiredDiag,
                BasicDiagKindRefactor.sema_annotation_arg_target_array_lit, expr).Emit()
            return
        }
        let arrayStruct = requiredImports.GetCoreDecl<StructDecl>("Array")
        let annotationKindEnum = requiredImports.GetCoreDecl<EnumDecl>("AnnotationKind")
        if (let Some(array) <- arrayStruct && let Some(kind) <- annotationKindEnum) {
            let targetTy = impl.typeManager.GetStructTy(array, [impl.typeManager.GetEnumTy(kind)])
            let _ = CheckCallArgFromContext(ctx, targetTy, arg)
        }
    }
}
