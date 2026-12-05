package cjcj::sema.FFI

import std.collection.*
import cjcj::ast.*
import cjcj::sema.NativeFFI.ArkTS.{IsArkTSDecl, IsGatedArkTSDecl, CheckAnnoRawValue}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::sema.*
import cjcj::basic.DiagArgument as BasicDiagArgument
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Position as BasicPosition
import cjcj::basic.Range as BasicRange
import cjcj::option.BackendType as OptionBackendType
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::option.IsUnsafeBackend as OptionIsUnsafeBackend

private let CFUNC_NAME: String = "CFunc"
// Runtime TypeInfo stores alignment in one byte; 128 is the largest representable power of two.
private let MAX_C_ALIGNMENT: UInt64 = 128u64

private func ToBasicPosition(pos: Position): BasicPosition {
    return BasicPosition(pos.fileID, pos.line, pos.column)
}

private func ToBasicRange(begin: Position, end: Position): BasicRange {
    var fixedEnd = end
    if (begin.fileID != end.fileID) {
        fixedEnd = begin + 1
    }
    return BasicRange(ToBasicPosition(begin), ToBasicPosition(fixedEnd))
}

private func IdentifierRange(identifier: SrcIdentifier): BasicRange {
    return ToBasicRange(identifier.GetRawPos(), identifier.GetRawEndPos())
}

private func FuncBodyTypeRange(body: FuncBody, typeNode: Type): BasicRange {
    if (!typeNode.begin.IsZero()) {
        return ToBasicRange(typeNode.GetBegin(), typeNode.GetEnd())
    }
    if (let Some(funcDecl) <- body.funcDecl) {
        return IdentifierRange(funcDecl.identifier)
    }
    return ToBasicRange(typeNode.GetBegin(), typeNode.GetEnd())
}

public func GetFuncBodyRange(body: FuncBody, typeNode: Type): BasicRange {
    if (!typeNode.begin.IsZero()) {
        return ToBasicRange(typeNode.GetBegin(), typeNode.GetEnd())
    }
    let funcDecl = body.funcDecl.getOrThrow()
    return IdentifierRange(funcDecl.identifier)
}

private func EmitRefactor(diag: BasicDiagnosticEngine, kind: BasicDiagKindRefactor, node: Node,
    args!: Array<String> = Array<String>()): Unit {
    let builder = DiagnoseRefactor(diag, kind, node, arguments: args)
    builder.Emit()
}

private func EmitLegacy(diag: BasicDiagnosticEngine, kind: BasicDiagKind, node: Node,
    args!: Array<BasicDiagArgument> = Array<BasicDiagArgument>()): Unit {
    let builder = diag.Diagnose(node.begin, kind, args: args)
    builder.Emit()
}

private func IsTopLevelDecl(decl: Decl): Bool {
    if (let Some(_) <- decl.outerDecl) {
        return false
    }
    return decl.scopeLevel == 0u32
}

private func HasModifier(decl: Decl, kind: TokenKind): Bool {
    if (let Some(modifiers) <- decl.GetModifiersOrNone()) {
        for (modifier in modifiers) {
            if (modifier.modifier == kind) {
                return true
            }
        }
    }
    return false
}

private func HasCAnnotation(decl: Decl): Bool {
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == AstAnnotationKind.C) {
                return true
            }
        }
    }
    return false
}

private func IsInoutZeroSizedArg(arg: FuncArg): Bool {
    if (!arg.withInout) {
        return false
    }
    if (let Some(expr) <- arg.expr) {
        if (expr.astKind != ASTKind.REF_EXPR && expr.astKind != ASTKind.MEMBER_ACCESS) {
            return false
        }
        if (let Some(ty) <- expr.GetTy()) {
            return Ty.IsMetCType(ty) && IsZeroSizedTy(ty)
        }
    }
    return false
}

private func IsStructZeroSized(structTy: Ty, visited: ArrayList<Ty>): Bool {
    for (ty in visited) {
        if (SameTy(ty, structTy)) {
            return false
        }
    }
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(structTy))) {
        if (let Some(structDecl) <- (decl as StructDecl)) {
            visited.add(structTy)
            for (member in structDecl.GetMemberDecls()) {
                if (member.astKind != ASTKind.VAR_DECL || member.TestAttr(Attribute.STATIC)) {
                    continue
                }
                if (let Some(memberTy) <- member.GetTy()) {
                    if (!IsZeroSizedTyImpl(memberTy, visited)) {
                        return false
                    }
                } else {
                    return false
                }
            }
            return true
        }
    }
    return false
}

private func IsZeroSizedTyImpl(ty: Ty, visited: ArrayList<Ty>): Bool {
    if (ty.IsUnit() || ty.IsNothing()) {
        return true
    }
    if (let Some(_) <- (ty as StructTy)) {
        return IsStructZeroSized(ty, visited)
    }
    return false
}

public func IsZeroSizedTy(ty: Ty): Bool {
    return IsZeroSizedTyImpl(ty, ArrayList<Ty>())
}

public func CheckAnnoC(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        if (decl.astKind != ASTKind.STRUCT_DECL) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_annotation_invalid_args_type,
                annotation, arguments: ["@C"])
            builder.AddNote("@C layout arguments are only valid on @C structs")
            builder.Emit()
        } else {
            CheckCStructLayoutArgs(annotation, diag)
        }
    }
    if (decl.astKind == ASTKind.FUNC_DECL) {
        if (let Some(generic) <- decl.GetGeneric()) {
            EmitLegacy(
                diag,
                BasicDiagKind.sema_cffi_cannot_have_type_param,
                generic,
                args: [BasicDiagArgument(CFUNC_NAME)])
        }
    }
    if (decl.astKind != ASTKind.FUNC_DECL && decl.astKind != ASTKind.STRUCT_DECL) {
        EmitLegacy(
            diag,
            BasicDiagKind.sema_illegal_use_of_annotation,
            annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@C")])
    } else if (!IsTopLevelDecl(decl)) {
        EmitRefactor(diag, BasicDiagKindRefactor.sema_illegal_scope_use_of_annotation, annotation, args: ["@C"])
    }
}

private func EmitInvalidCLayoutArg(diag: BasicDiagnosticEngine, node: Node, message: String): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_annotation_invalid_args_type,
        node, arguments: ["@C"])
    builder.AddNote(message)
    builder.Emit()
}

private func ParseCAlignment(expr: Expr): Option<UInt64> {
    let literal = (expr as LitConstExpr) ?? return None
    if (literal.kind != LitConstKind.INTEGER) {
        return None
    }
    literal.constNumValue.asInt.InitIntLiteral(literal.stringValue, TypeKind.TYPE_UINT64)
    if (literal.constNumValue.asInt.IsOutOfRange() || literal.constNumValue.asInt.IsNegativeNum()) {
        return None
    }
    return Some(literal.constNumValue.asInt.Uint64())
}

private func CheckCStructLayoutArgs(annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    var seenAlign = false
    var seenPacked = false
    for (arg in annotation.args) {
        let expr = arg.expr ?? continue
        let argName = arg.name.Val()
        if (argName == "align" || argName == "packed") {
            if ((argName == "align" && seenAlign) || (argName == "packed" && seenPacked)) {
                EmitInvalidCLayoutArg(diag, arg, "duplicate @C layout argument '" + argName + "'")
                continue
            }
            if (argName == "align") { seenAlign = true } else { seenPacked = true }
            let alignment = ParseCAlignment(expr)
            if (alignment.isNone()) {
                EmitInvalidCLayoutArg(diag, arg,
                    "@C " + argName + " requires a non-negative integer alignment")
                continue
            }
            let value = alignment.getOrThrow()
            if (value == 0u64 || (value & (value - 1u64)) != 0u64 || value > MAX_C_ALIGNMENT) {
                EmitInvalidCLayoutArg(diag, arg,
                    "@C " + argName + " value must be a power of two between 1 and " +
                    MAX_C_ALIGNMENT.toString())
            }
            continue
        }
        if (argName.isEmpty()) {
            if (let Some(refExpr) <- (expr as RefExpr)) {
                if (refExpr.ref.identifier.Val() == "packed") {
                    if (seenPacked) {
                        EmitInvalidCLayoutArg(diag, arg, "duplicate @C layout argument 'packed'")
                    }
                    seenPacked = true
                    continue
                }
            }
        }
        EmitInvalidCLayoutArg(diag, arg,
            "@C accepts only align: N, packed, or packed: N layout arguments")
    }
}

public func CheckAnnoCallingConv(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!IsTopLevelDecl(decl)) {
        EmitRefactor(diag, BasicDiagKindRefactor.sema_illegal_scope_use_of_annotation, annotation, args: ["@CallingConv"])
        return
    }
    if (decl.astKind != ASTKind.FUNC_DECL || (!IsExternalForeign(decl) && !decl.TestAttr(Attribute.C))) {
        EmitRefactor(diag, BasicDiagKindRefactor.sema_only_cfunc_can_use_annotation, annotation, args: ["@CallingConv"])
        return
    }
    if (annotation.args.size != 1) {
        EmitRefactor(diag, BasicDiagKindRefactor.sema_annotation_error_arg_num, annotation, args: ["@CallingConv", "one"])
        return
    }
    if (let Some(expr) <- annotation.args[0].expr) {
        if (let Some(refExpr) <- (expr as RefExpr)) {
            if (refExpr.ref.identifier.Val() == "CDECL") {
                decl.EnableAttr(Attribute.C)
                return
            }
            EmitRefactor(
                diag,
                BasicDiagKindRefactor.sema_annotation_calling_conv_not_support,
                annotation,
                args: [refExpr.ref.identifier.Val()])
            return
        }
    }
    EmitRefactor(diag, BasicDiagKindRefactor.sema_annotation_invalid_args_type, annotation, args: ["@CallingConv"])
}

public func CheckAnnoFastNative(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(
            diag,
            BasicDiagKind.sema_annotation_error_arg_num,
            annotation.args[0],
            args: [BasicDiagArgument("@FastNative"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL ||
        (!IsExternalForeign(decl) && !decl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC))) {
        let prefix = if (decl.astKind == ASTKind.FUNC_DECL) { "non-foreign " } else { "" }
        EmitLegacy(
            diag,
            BasicDiagKind.sema_illegal_use_of_annotation,
            annotation,
            args: [BasicDiagArgument(prefix + DeclKindToString(decl)), BasicDiagArgument("@FastNative")])
        return
    }
    if (!IsTopLevelDecl(decl)) {
        EmitRefactor(diag, BasicDiagKindRefactor.sema_illegal_scope_use_of_annotation, annotation, args: ["@FastNative"])
    }
}

public func CheckAnnoNoHeapAlloc(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(diag, BasicDiagKind.sema_annotation_error_arg_num, annotation.args[0],
            args: [BasicDiagArgument("@NoHeapAlloc"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL) {
        EmitLegacy(diag, BasicDiagKind.sema_illegal_use_of_annotation, annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@NoHeapAlloc")])
    }
}

public func CheckAnnoNoWriteBarrier(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(diag, BasicDiagKind.sema_annotation_error_arg_num, annotation.args[0],
            args: [BasicDiagArgument("@NoWriteBarrier"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL) {
        EmitLegacy(diag, BasicDiagKind.sema_illegal_use_of_annotation, annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@NoWriteBarrier")])
    }
}

public func CheckAnnoNoWriteBarrierRec(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(diag, BasicDiagKind.sema_annotation_error_arg_num, annotation.args[0],
            args: [BasicDiagArgument("@NoWriteBarrierRec"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL) {
        EmitLegacy(diag, BasicDiagKind.sema_illegal_use_of_annotation, annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@NoWriteBarrierRec")])
    }
}

public func CheckAnnoNoStackGrow(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(diag, BasicDiagKind.sema_annotation_error_arg_num, annotation.args[0],
            args: [BasicDiagArgument("@NoStackGrow"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL) {
        EmitLegacy(diag, BasicDiagKind.sema_illegal_use_of_annotation, annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@NoStackGrow")])
    }
}

public func CheckAnnoSystemStack(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(diag, BasicDiagKind.sema_annotation_error_arg_num, annotation.args[0],
            args: [BasicDiagArgument("@SystemStack"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL) {
        EmitLegacy(diag, BasicDiagKind.sema_illegal_use_of_annotation, annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@SystemStack")])
    }
}

public func CheckAnnoFrozen(decl: Decl, annotation: Annotation, diag: BasicDiagnosticEngine): Unit {
    if (!annotation.args.isEmpty()) {
        EmitLegacy(
            diag,
            BasicDiagKind.sema_annotation_error_arg_num,
            annotation.args[0],
            args: [BasicDiagArgument("@Frozen"), BasicDiagArgument("no")])
    }
    if (decl.astKind != ASTKind.FUNC_DECL && decl.astKind != ASTKind.PROP_DECL) {
        EmitLegacy(
            diag,
            BasicDiagKind.sema_illegal_use_of_annotation,
            annotation,
            args: [BasicDiagArgument(DeclKindToString(decl)), BasicDiagArgument("@Frozen")])
        return
    }
    if (let Some(outer) <- decl.outerDecl) {
        if (outer.astKind == ASTKind.FUNC_DECL) {
            EmitLegacy(
                diag,
                BasicDiagKind.sema_illegal_use_of_annotation,
                annotation,
                args: [BasicDiagArgument("local function"), BasicDiagArgument("@Frozen")])
        }
    }
}

public func PreCheckAnnoForCFFI(decl: Decl, diag: BasicDiagnosticEngine): Unit {
    // The shared FFI traversal applies the default ABI before annotation checks.
    if (IsArkTSDecl(decl) && decl.TestAttr(Attribute.FOREIGN) && !HasCAnnotation(decl)) {
        decl.DisableAttr(Attribute.C)
    }
    if (HasModifier(decl, TokenKind.FOREIGN) && !HasCAnnotation(decl) && !decl.HasAnno(AstAnnotationKind.ARKTS)) {
        if (decl.astKind == ASTKind.CLASS_DECL) {
            EmitLegacy(
                diag,
                BasicDiagKind.sema_unexpected_wrapper,
                decl,
                args: [BasicDiagArgument("class declaration")])
        } else if (decl.astKind == ASTKind.INTERFACE_DECL) {
            EmitLegacy(
                diag,
                BasicDiagKind.sema_unexpected_wrapper,
                decl,
                args: [BasicDiagArgument("interface declaration")])
        } else if (decl.astKind == ASTKind.ENUM_DECL) {
            EmitLegacy(diag, BasicDiagKind.sema_unexpected_wrapper, decl, args: [BasicDiagArgument("enum declaration")])
        } else if (decl.astKind == ASTKind.VAR_DECL) {
            Diagnose(diag, decl, BasicDiagKind.sema_native_var_error).Emit()
        }
    }
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == AstAnnotationKind.C) {
                decl.EnableAttr(Attribute.C)
                if (let Some(funcDecl) <- (decl as FuncDecl)) {
                    if (let Some(body) <- funcDecl.funcBody) {
                        body.EnableAttr(Attribute.C)
                    }
                }
            }
        }
    }
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            match (annotation.kind) {
                case AstAnnotationKind.C => CheckAnnoC(decl, annotation, diag)
                case AstAnnotationKind.CALLING_CONV => CheckAnnoCallingConv(decl, annotation, diag)
                case AstAnnotationKind.FASTNATIVE => CheckAnnoFastNative(decl, annotation, diag)
                case AstAnnotationKind.ARKTS_RAW_VALUE => CheckAnnoRawValue(decl, annotation, diag)
                case AstAnnotationKind.FROZEN => CheckAnnoFrozen(decl, annotation, diag)
                case AstAnnotationKind.NO_HEAP_ALLOC => CheckAnnoNoHeapAlloc(decl, annotation, diag)
                case AstAnnotationKind.NO_WRITE_BARRIER => CheckAnnoNoWriteBarrier(decl, annotation, diag)
                case AstAnnotationKind.NO_WRITE_BARRIER_REC => CheckAnnoNoWriteBarrierRec(decl, annotation, diag)
                case AstAnnotationKind.NO_STACK_GROW => CheckAnnoNoStackGrow(decl, annotation, diag)
                case AstAnnotationKind.SYSTEM_STACK => CheckAnnoSystemStack(decl, annotation, diag)
                case _ => ()
            }
        }
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (IsExternalForeign(decl) && !IsArkTSDecl(decl) && !decl.TestAttr(Attribute.JS_IMPORT)) {
            decl.EnableAttr(Attribute.NO_MANGLE)
            funcDecl.linkage = Linkage.INTERNAL
        }
    }
}

public func CheckCFuncParam(param: FuncParam, diag: BasicDiagnosticEngine): Unit {
    let paramTy = param.GetTy()
    if (!Ty.IsTyCorrect(paramTy)) {
        return
    }
    if (param.isNamedParam) {
        EmitLegacy(diag, BasicDiagKind.sema_cfunc_cannot_have_named_args, param)
    }
    if (let Some(ty) <- paramTy) {
        if (ty.IsUnit()) {
            let builder = diag.Diagnose(
                param.identifier.GetRawPos(),
                param.typeNode.getOrThrow().end,
                BasicDiagKind.sema_cfunc_cannot_have_unit_args)
            builder.Emit()
        } else if (!Ty.IsMetCType(ty)) {
            let builder = diag.Diagnose(
                param.identifier.GetRawPos(),
                param.typeNode.getOrThrow().end,
                BasicDiagKind.sema_invalid_cfunc_arg_type)
            builder.Emit()
        }
    }
}

public func CheckCFuncParamType(typeNode: Type, diag: BasicDiagnosticEngine): Unit {
    if (let Some(ty) <- typeNode.GetTy()) {
        if (ty.IsUnit()) {
            let builder = diag.Diagnose(
                typeNode.begin, typeNode.end, BasicDiagKind.sema_cfunc_cannot_have_unit_args)
            builder.Emit()
        } else if (!Ty.IsMetCType(ty)) {
            let builder = diag.Diagnose(
                typeNode.begin, typeNode.end, BasicDiagKind.sema_invalid_cfunc_arg_type)
            builder.Emit()
        }
    }
}

public func CheckCFuncSignature(body: FuncBody, diag: BasicDiagnosticEngine): Unit {
    if (let Some(funcDecl) <- body.funcDecl) {
        if (!RequiresCSignatureCheck(funcDecl)) {
            return
        }
        if (!body.paramLists.isEmpty()) {
            for (param in body.paramLists[0].params) {
                CheckCFuncParam(param, diag)
            }
        }
        if (let Some(retType) <- body.retType) {
            if (!Ty.IsTyCorrect(retType.GetTy())) {
                return
            }
            if (let Some(retTy) <- retType.GetTy()) {
                if (!Ty.IsMetCType(retTy)) {
                    let builder = DiagnoseRefactor(
                        diag,
                        BasicDiagKindRefactor.sema_invalid_cfunc_return_type,
                        retType,
                        FuncBodyTypeRange(body, retType))
                    builder.AddNote("return type is " + retTy.String())
                    builder.Emit()
                } else if (let Some(_) <- (retTy as VArrayTy)) {
                    let builder = DiagnoseRefactor(
                        diag,
                        BasicDiagKindRefactor.sema_varray_in_cfunc,
                        retType,
                        FuncBodyTypeRange(body, retType))
                    builder.Emit()
                }
            }
        }
    }
}

public func CheckCTypeMember(decl: Decl, diag: BasicDiagnosticEngine): Unit {
    if (decl.astKind != ASTKind.VAR_DECL) {
        return
    }
    if (Ty.IsInitialTy(decl.GetTy())) {
        return
    }
    if (let None <- decl.outerDecl) {
        return
    }
    if (let Some(varDecl) <- (decl as VarDecl)) {
        if (let Some(outer) <- decl.outerDecl) {
            if (!Ty.IsTyCorrect(outer.GetTy())) {
                return
            }
            if (let Some(outerTy) <- outer.GetTy()) {
                if (!Ty.IsCStructType(outerTy)) {
                    return
                }
            }
            let rangeEnd = if (let Some(typeNode) <- varDecl.typeNode) {
                typeNode.end
            } else {
                varDecl.identifier.GetRawEndPos()
            }
            if (let Some(varTy) <- varDecl.GetTy()) {
                if (varTy.IsUnit()) {
                    let builder = diag.Diagnose(
                        varDecl.identifier.GetRawPos(),
                        rangeEnd,
                        BasicDiagKind.sema_cstruct_cannot_have_unit_fields,
                        args: [BasicDiagArgument(varDecl.identifier.Val())])
                    builder.Emit()
                    return
                }
                if (Ty.IsMetCType(varTy)) {
                    return
                }
            }
            let builder = diag.Diagnose(
                varDecl.identifier.GetRawPos(),
                rangeEnd,
                BasicDiagKind.sema_illegal_member_of_cstruct,
                args: [BasicDiagArgument(varDecl.identifier.Val()), BasicDiagArgument(outer.identifier.Val())])
            builder.Emit()
        }
    }
}

public func CheckUnsafeInvoke(
    call: CallExpr,
    diag: BasicDiagnosticEngine,
    backendType!: OptionBackendType = OptionGlobalOptions().backend
): Unit {
    if (!OptionIsUnsafeBackend(backendType)) {
        return
    }
    if (let Some(resolved) <- call.resolvedFunction) {
        if (!Ty.IsTyCorrect(resolved.GetTy())) {
            return
        }
        if (IsGatedArkTSDecl(resolved)) { return }
        if (resolved.TestAttr(Attribute.JS_IMPORT) && !resolved.TestAttr(Attribute.UNSAFE) &&
            (let Some(sig) <- (resolved.GetTy().getOrThrow() as FuncTy)) &&
            !sig.retTy.IsPointer() && !sig.paramTys.any { t => t.IsPointer() }) { return }
        var isUnsafe = resolved.TestAttr(Attribute.UNSAFE) || IsExternalForeign(resolved)
        if (let Some(funcTy) <- (resolved.GetTy().getOrThrow() as FuncTy)) {
            isUnsafe = isUnsafe || funcTy.isC
        }
        if (isUnsafe && !call.TestAttr(Attribute.UNSAFE)) {
            let builder = Diagnose(diag, call, BasicDiagKind.sema_unsafe_function_invoke_failed)
            builder.Emit()
        }
    }
}

public func CheckLegalityOfUnsafeAndInout(
    root: Node,
    diag: BasicDiagnosticEngine,
    backendType!: OptionBackendType = OptionGlobalOptions().backend
): Unit {
    let walker = Walker(root, visitPre: { node: Node =>
        if (let Some(call) <- (node as CallExpr)) {
            CheckUnsafeInvoke(call, diag, backendType: backendType)
        } else if (let Some(arg) <- (node as FuncArg)) {
            if (IsInoutZeroSizedArg(arg)) {
                EmitRefactor(
                    diag,
                    BasicDiagKindRefactor.sema_inout_modify_cstring_or_zerosized,
                    arg,
                    args: ["zero-sized type"])
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}
