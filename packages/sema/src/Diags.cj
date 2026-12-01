package cjcj::sema

import std.collection.*
import std.sort.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagnosticBuilder as BasicDiagnosticBuilder
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.Range as BasicRange
import cjcj::ast.*
import cjcj::modules.SemaImportManager
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK}

public func DiagGenericFuncWithoutTypeArg(diag: BasicDiagnosticEngine, expr: Expr): Unit {
    if (!expr.ShouldDiagnose()) {
        return
    }
    var range = MakeRange(expr.begin, expr.end)
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        range = MakeRange(memberAccess.field.Begin(), memberAccess.field.End())
    }
    let name = if (let Some(symbol) <- expr.symbol) { " '" + symbol.name + "'" } else { "" }
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_generic_func_without_type_arg,
        expr, range, arguments: [name]).Emit()
}

public func DiagAmbiguousUse(diag: BasicDiagnosticEngine, node: Node, name: String,
    targets: ArrayList<Decl>, importManager: SemaImportManager): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_ambiguous_use, node,
        arguments: [name])
    sort(targets, by: { left: Decl, right: Decl =>
        if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
            Ordering.GT
        } else {
            Ordering.EQ
        }
    })
    CJC_ASSERT(targets.size > 1)
    let importedTargets = ArrayList<Decl>()
    for (target in targets) {
        if (target.TestAttr(Attribute.IMPORTED)) {
            importedTargets.add(target)
        } else {
            AddNote(builder, target, MakeRangeForDeclIdentifier(target), "found candidate")
        }
    }
    let fullPackageName = node.curFile.getOrThrow().curPackage.getOrThrow().fullPackageName
    AddDiagNotesForImportedDecls(
        builder, importManager.GetImportsOfDecl(fullPackageName), importedTargets)
    builder.Emit()
}

private func GetNoteMessageForMemberDecl(target: Decl): String {
    var message = "found "
    let outerDecl = target.outerDecl.getOrThrow()
    if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
        message += "extended "
    }
    return message + DeclKindToString(target) + " member of '" + outerDecl.GetTy().getOrThrow().String() + "'"
}

public func AddDiagNotesForImportedDecls(builder: BasicDiagnosticBuilder,
    declToImports: HashMap<Decl, ArrayList<ImportSpec>>, targets: ArrayList<Decl>): Unit {
    let imports = ArrayList<ImportSpec>()
    let implicitImports = HashSet<String>()
    for (target in targets) {
        if (!target.TestAttr(Attribute.GLOBAL) && target.astKind != ASTKind.PACKAGE_DECL) {
            CJC_ASSERT((target.outerDecl.getOrThrow() as InheritableDecl).isSome())
            AddNote(builder, target, MakeRangeForDeclIdentifier(target), GetNoteMessageForMemberDecl(target))
        }
        if (let Some(importSpecs) <- declToImports.get(target)) {
            for (importSpec in importSpecs) {
                if (importSpec.TestAttr(Attribute.IMPLICIT_ADD)) {
                    implicitImports.add(target.fullPackageName)
                } else {
                    var index: Int64 = 0
                    while (index < imports.size && CompNodeByPos(imports[index], importSpec)) {
                        index++
                    }
                    if (index == imports.size || CompNodeByPos(importSpec, imports[index])) {
                        imports.add(importSpec, at: index)
                    }
                }
            }
        }
    }
    for (importSpec in imports) {
        AddNote(builder, importSpec, MakeRange(importSpec.begin, importSpec.end), "found imported candidate")
    }
    for (implicitPackage in implicitImports) {
        builder.AddNote("found candidate from implicit imported pacakge '" + implicitPackage + "'")
    }
}

// C++ src/Sema/Diags.cpp:189-215 DiagRedefinitionWithFoundNode.
public func DiagRedefinitionWithFoundNode(
    diag: BasicDiagnosticEngine,
    current: Decl,
    previous: Decl
): Unit {
    if (current.TestAttr(Attribute.IS_BROKEN)) {
        return
    }
    CJC_ASSERT(current.identifier.Val() == previous.identifier.Val())
    var declUp = previous
    var declDown = current
    var rangeUp = MakeRangeForDeclIdentifier(previous)
    var rangeDown = MakeRangeForDeclIdentifier(current)
    if (rangeUp.begin > rangeDown.begin ||
        (previous.TestAttr(Attribute.GLOBAL) && previous.TestAttr(Attribute.PRIVATE) &&
            current.curFile != previous.curFile)) {
        declUp = current
        declDown = previous
        rangeUp = MakeRangeForDeclIdentifier(current)
        rangeDown = MakeRangeForDeclIdentifier(previous)
    }
    if (IgnoreCJMPFalsePositiveRedefinition(current, previous)) {
        return
    }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_redefinition,
        declDown, rangeDown, arguments: [declDown.identifier.Val()])
    AddNote(builder, declUp, rangeUp, "'" + declDown.identifier.Val() + "' is previously declared here")
    builder.Emit()
}

// C++ src/Sema/Diags.cpp:644-676.
public func DiagUseClosureCaptureVarAlone(diag: BasicDiagnosticEngine, expr: Expr,
    lambdaSource: LambdaSource): Unit {
    let builder = if (expr.astKind == ASTKind.LAMBDA_EXPR) {
        if (let LambdaSource.SPAWN <- lambdaSource) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_spawn_capture_var, expr)
        } else if (let LambdaSource.TRY_HANDLE <- lambdaSource) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_try_handle_capture_var, expr)
        } else {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_func_capture_var_alone, expr, "lambda")
        }
    } else {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_func_capture_var_alone, expr, "function")
    }
    let funcBody: Option<FuncBody> = if (let Some(lambdaExpr) <- (expr as LambdaExpr)) {
        lambdaExpr.funcBody
    } else if (let Some(refExpr) <- (expr as RefExpr)) {
        if (let Some(target) <- refExpr.GetTarget()) {
            if (let Some(funcDecl) <- (target as FuncDecl)) {
                funcDecl.funcBody
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    }
    let body = funcBody.getOrThrow()
    let capturedVars = ArrayList<NameReferenceExpr>()
    for (captured in body.capturedVars) {
        var index: Int64 = 0
        while (index < capturedVars.size &&
            (capturedVars[index].begin.fileID < captured.begin.fileID ||
                (capturedVars[index].begin.fileID == captured.begin.fileID &&
                    !(captured.begin < capturedVars[index].begin)))) {
            index++
        }
        capturedVars.add(captured, at: index)
    }
    for (captured in capturedVars) {
        let target = captured.GetTarget().getOrThrow()
        AddNote(builder, captured, MakeRange(captured.begin, captured.end),
            "'" + target.identifier.Val() + "' is mutable")
    }
    builder.Emit()
}

private func GetParamsType(typeList: Array<Option<Ty>>): String {
    let result = StringBuilder()
    result.append("(")
    var idx: Int64 = 0
    while (idx < typeList.size) {
        let tyName = if (let Some(ty) <- typeList[idx]) {
            ty.String()
        } else {
            "UnknownType"
        }
        result.append(tyName)
        if (idx + 1 < typeList.size) {
            result.append(", ")
        }
        idx++
    }
    result.append(")")
    return result.toString()
}

private func DiagWrongNumberOfArgumentsCommon(diag: BasicDiagnosticEngine, ce: CallExpr,
    paramTys: Array<Option<Ty>>, fd: Option<FuncDecl>, includeCandidateNote!: Bool = true): Unit {
    let expectedNum = paramTys.size
    let foundNum = ce.args.size
    CJC_ASSERT(expectedNum != foundNum)
    let symptom = if (expectedNum > foundNum) {
        if (expectedNum - foundNum == 1) { "missing argument" } else { "missing arguments" }
    } else {
        if (foundNum - expectedNum == 1) { "extra argument given" } else { "extra arguments given" }
    }
    let lst = GetParamsType(paramTys)
    let expected = expectedNum.toString() + (if (expectedNum == 1) { " argument" } else { " arguments" })
    let parenPosExist = !ce.leftParenPos.IsZero() && !ce.rightParenPos.IsZero()
    let beginPos = if (parenPosExist) { ce.leftParenPos } else { ce.begin }
    let lastArgAfterParen = !ce.args.isEmpty() && ce.args[ce.args.size - 1].end > ce.rightParenPos
    let endPos = if (parenPosExist) {
        if (lastArgAfterParen) { ce.args[ce.args.size - 1].end } else { ce.rightParenPos + 1 }
    } else {
        ce.end
    }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_wrong_number_of_arguments,
        ce, MakeRange(beginPos, endPos), arguments: [symptom, lst])
    builder.AddMainHintArguments([expected, foundNum.toString()])
    // A surviving worker diagnostic is regenerated on serial replay.
    if (!includeCandidateNote) {
        builder.Emit()
        return
    }
    if (let Some(funcDecl) <- fd) {
        if (funcDecl.ShouldDiagnose()) {
            AddNote(builder, funcDecl,
                MakeRange(funcDecl.identifier.Begin(), funcDecl.identifier.End()), "found candidate")
        }
    } else if (let Some(baseFunc) <- ce.baseFunc) {
        if (let Some(target) <- baseFunc.GetTarget()) {
            if (let Some(varDecl) <- (target as VarDecl)) {
                if (varDecl.ShouldDiagnose()) {
                    AddNote(builder, varDecl,
                        MakeRange(varDecl.identifier.Begin(), varDecl.identifier.End()), "found candidate")
                }
            }
        }
    }
    builder.Emit()
}

private func GetRestNamedParams(params: ArrayList<FuncParam>, offset: Int64): ArrayList<Int64> {
    let uncheckedNamedParams = ArrayList<Int64>()
    var idx = offset
    while (idx < params.size) {
        if (params[idx].isNamedParam) {
            uncheckedNamedParams.add(idx)
        }
        idx++
    }
    return uncheckedNamedParams
}

private func GetRestArgNames(fd: FuncDecl, args: ArrayList<FuncArg>, offset: Int64): ArrayList<String> {
    let uncheckedArgNames = ArrayList<String>()
    var idx = offset
    while (idx < args.size) {
        let name = GetArgName(fd, args[idx])
        if (!name.isEmpty() && !uncheckedArgNames.contains(name)) {
            uncheckedArgNames.add(name)
        }
        idx++
    }
    return uncheckedArgNames
}

public func DiagWrongNumberOfArguments(diag: BasicDiagnosticEngine, ce: CallExpr, paramTys: Array<Ty>): Unit {
    if (!ce.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    let optionParamTys = ArrayList<Option<Ty>>()
    for (paramTy in paramTys) {
        optionParamTys.add(Some(paramTy))
    }
    DiagWrongNumberOfArgumentsCommon(diag, ce, optionParamTys.toArray(), None)
}

internal func DiagWrongNumberOfArguments(typeManager: TypeManager, diag: BasicDiagnosticEngine, ce: CallExpr,
    fd: FuncDecl): Unit {
    if (!ce.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    CJC_NULLPTR_CHECK(fd.funcBody)
    let body = fd.funcBody.getOrThrow()
    CJC_ASSERT(!body.paramLists.isEmpty())
    let params = body.paramLists[0].params
    let worker = typeManager.IsBodyWorker()
    let optionParamTys = ArrayList<Option<Ty>>()
    for (param in params) {
        // The callee's owner may be synthesizing its parameter type nodes.
        if (worker) {
            optionParamTys.add(param.GetTy())
        } else if (let Some(typeNode) <- param.typeNode) {
            optionParamTys.add(typeNode.GetTy())
        } else {
            optionParamTys.add(param.GetTy())
        }
    }
    DiagWrongNumberOfArgumentsCommon(diag, ce, optionParamTys.toArray(), Some(fd), includeCandidateNote: !worker)
}

public func DiagNeedNamedArgument(
    diag: BasicDiagnosticEngine,
    ce: CallExpr,
    fd: FuncDecl,
    paramPos: Int64,
    argPos: Int64
): Unit {
    CJC_ASSERT(argPos < ce.args.size)
    if (argPos >= ce.args.size) {
        return
    }
    CJC_NULLPTR_CHECK(fd.funcBody)
    let body = fd.funcBody.getOrThrow()
    CJC_ASSERT(!body.paramLists.isEmpty())
    let params = body.paramLists[0].params
    let restParams = GetRestNamedParams(params, paramPos)
    let restArgNames = GetRestArgNames(fd, ce.args, argPos + 1)
    var expectedPrefix = ""
    var first = true
    for (paramIdx in restParams) {
        let param = params[paramIdx]
        if (restArgNames.contains(param.identifier.Val())) {
            continue
        }
        if (param.identifier.Empty()) {
            continue
        }
        expectedPrefix += (if (first) { "'" } else { " or '" }) + param.identifier.GetRawText() + ":'"
        first = false
    }
    diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_need_named_argument,
        MakeRange(ce.args[argPos].begin, ce.args[argPos].end), arguments: [expectedPrefix]).Emit()
}

public func MakeRangeForDeclIdentifier(decl: Decl): BasicRange {
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (funcDecl.TestAttr(Attribute.CONSTRUCTOR)) {
            CJC_NULLPTR_CHECK(funcDecl.outerDecl)
            let outerDecl = funcDecl.outerDecl.getOrThrow()
            if (funcDecl.identifier.Begin().IsZero()) {
                return MakeRange(outerDecl.identifier.Begin(), outerDecl.identifier.End())
            } else if (funcDecl.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) {
                return MakeRange(funcDecl.identifier.Begin(), outerDecl.identifier.Val())
            } else {
                return MakeRange(funcDecl.identifier.Begin(), funcDecl.identifier.End())
            }
        }
    } else if (let Some(extendDecl) <- (decl as ExtendDecl)) {
        if (let Some(extendedType) <- extendDecl.extendedType) {
            if (extendDecl.TestAttr(Attribute.FROM_COMMON_PART)) {
                return MakeRange(extendDecl.begin, extendDecl.end)
            }
            return MakeRange(extendedType.begin, extendedType.end)
        }
    } else if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            return MakeRange(pattern.begin, pattern.end)
        }
    }
    if (decl.identifier.Begin().IsZero()) {
        return MakeRange(decl.begin, decl.end)
    } else if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (funcDecl.isGetter || funcDecl.isSetter) {
            return MakeRange(funcDecl.identifier.Begin(), funcDecl.identifier.Begin() + 3)
        }
    }
    return MakeRange(decl.identifier.Begin(), decl.identifier.End())
}

public func DiagLowerAccessLevelTypesUse(diag: BasicDiagnosticEngine, outDecl: Decl,
    limitedDecls: ArrayList<(Node, Decl)>, hintDecls!: ArrayList<Decl> = ArrayList<Decl>()): Unit {
    let noHint = hintDecls.isEmpty()
    if (limitedDecls.isEmpty() && noHint) {
        return
    }
    let kind = if (noHint) {
        BasicDiagKindRefactor.sema_accessibility
    } else {
        BasicDiagKindRefactor.sema_accessibility_with_main_hint
    }
    let range = MakeRangeForDeclIdentifier(outDecl)
    let lowerLevelStr = if (limitedDecls.size + hintDecls.size != 1) {
        "lower access level"
    } else if (limitedDecls.isEmpty()) {
        GetAccessLevelStr(hintDecls[0], "'")
    } else {
        GetAccessLevelStr(limitedDecls[0][1], "'")
    }
    let builder = DiagnoseRefactor(diag, kind, outDecl, range,
        GetAccessLevelStr(outDecl), lowerLevelStr)
    if (!noHint && Ty.IsTyCorrect(outDecl.GetTy())) {
        let outTy = outDecl.GetTy().getOrThrow()
        let inferredTy = if (let Some(funcTy) <- (outTy as FuncTy)) {
            funcTy.retTy.String()
        } else {
            outTy.String()
        }
        builder.AddMainHintArguments("inferred type", inferredTy, lowerLevelStr)
        for (hintDecl in hintDecls) {
            AddNote(builder, hintDecl, MakeRangeForDeclIdentifier(hintDecl),
                "the " + GetAccessLevelStr(hintDecl, "'") + " type is '" +
                Ty.ToString(hintDecl.GetTy()) + "'")
        }
    }
    for ((node, decl) in limitedDecls) {
        let usedVisibility = GetAccessLevelStr(decl, "'")
        if (!node.begin.IsZero() && !node.end.IsZero()) {
            AddNote(builder, node, MakeRange(node.begin, node.end),
                "type '" + Ty.ToString(node.GetTy()) + "' contains " + usedVisibility + " type")
        }
        AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
            "the " + usedVisibility + " type is '" + Ty.ToString(decl.GetTy()) + "'")
    }
    builder.Emit()
}

public func DiagPatternInternalTypesUse(diag: BasicDiagnosticEngine,
    inDecls: ArrayList<(Node, Decl)>): Unit {
    for ((node, used) in inDecls) {
        if (!node.begin.IsZero() && !node.end.IsZero()) {
            let usedVisibility = GetAccessLevelStr(used, "'")
            let range = MakeRange(node.begin, node.end)
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_accessibility_with_main_hint,
                node, range, GetAccessLevelStr(node), usedVisibility)
            builder.AddMainHintArguments("inferred type", Ty.ToString(node.GetTy()), usedVisibility)
            AddNote(builder, used, MakeRangeForDeclIdentifier(used),
                "the " + usedVisibility + " type is '" + Ty.ToString(used.GetTy()) + "'")
            builder.Emit()
        }
    }
}

public func DiagInvalidAssign(diag: BasicDiagnosticEngine, node: Node, name: String): Unit {
    let range = MakeRange(node.begin, node.end)
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_unqualified_left_value_assigned,
        node, range, name).Emit()
}

// `assignExpr` can be `AssignExpr` or `IncOrDecExpr`.
public func DiagCannotAssignToImmutable(
    diag: BasicDiagnosticEngine,
    assignExpr: Expr,
    perpetrator: Expr
): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cannot_assign_to_immutable, assignExpr)
    if (let Some(target) <- perpetrator.GetTarget()) {
        if (!target.identifier.ZeroPos()) {
            AddNote(builder, target, MakeRange(target.identifier.Begin(), target.identifier.End()),
                DeclKindToString(target) + " '" + target.identifier.Val() + "' is immutable")
        } else if (perpetrator.astKind == ASTKind.CALL_EXPR) {
            AddNote(builder, perpetrator, MakeRange(perpetrator.begin, perpetrator.end),
                "function call returns immutable value")
        }
    } else if (perpetrator.astKind == ASTKind.CALL_EXPR) {
        AddNote(builder, perpetrator, MakeRange(perpetrator.begin, perpetrator.end),
            "function call returns immutable value")
    }
    builder.Emit()
}

public func DiagCJMPCannotAssignToImmutableCommonInCtor(
    diag: BasicDiagnosticEngine,
    assignExpr: Expr,
    perpetrator: Expr
): Unit {
    if (let Some(target) <- perpetrator.GetTarget()) {
        if (!target.identifier.ZeroPos()) {
            let builder = DiagnoseRefactor(diag,
                BasicDiagKindRefactor.sema_common_assign_to_common_immutable_in_ctor,
                assignExpr, arguments: [target.identifier.Val()])
            let modifier = FindModifier(target, TokenKind.COMMON).getOrThrow()
            AddNote(builder, target, MakeRange(modifier.begin, modifier.end),
                "'common' let field '" + target.identifier.Val() + "' cannot be assigned in constructor")
            builder.Emit()
            return
        }
    }
    CJC_ABORT()
}

public func DiagCannotHaveDefaultParam(diag: BasicDiagnosticEngine, fd: FuncDecl, fp: FuncParam): Unit {
    if (fp.TestAttr(Attribute.IS_BROKEN)) {
        return
    }
    let funcType = if (fd.op != TokenKind.ILLEGAL) {
        "operator overloading"
    } else if (fd.TestAttr(Attribute.OPEN)) {
        "'open'"
    } else {
        "abstract"
    }
    diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_cannot_have_default_param,
        MakeRange(fp.GetBegin(), fp.GetEnd()), arguments: [funcType]).Emit()
}

public func DiagMismatchedTypesWithFoundTy(diag: BasicDiagnosticEngine, node: Node, expected: String,
    found: String, note!: String = ""): Unit {
    if (!node.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    CJC_ASSERT(expected != found)
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mismatched_types, node)
    builder.AddMainHintArguments([expected, found])
    if (!note.isEmpty()) {
        builder.AddNote(note)
    }
    builder.Emit()
}

public func DiagMismatchedTypesWithFoundTy(diag: BasicDiagnosticEngine, node: Node, expected: Ty,
    found: Ty, note!: String = ""): Unit {
    if (!node.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    CJC_ASSERT(Ty.IsTyCorrect(expected))
    CJC_ASSERT(Ty.IsTyCorrect(found))
    var expectedStr = expected.String()
    var foundStr = found.String()
    if (expectedStr == foundStr) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_mismatched_types, node)
        if (let Some(expectedDecl) <- Ty.GetDeclPtrOfTy(Some(expected))) {
            expectedStr += "' in '" + expectedDecl.fullPackageName
            builder.AddNote(MakeRangeForDeclIdentifier(expectedDecl), "'" + expectedStr + "'")
        }
        if (let Some(foundDecl) <- Ty.GetDeclPtrOfTy(Some(found))) {
            foundStr += "' in '" + foundDecl.fullPackageName
            builder.AddNote(MakeRangeForDeclIdentifier(foundDecl), "'" + foundStr + "'")
        }
        builder.AddMainHintArguments([expectedStr, foundStr])
        if (!note.isEmpty()) {
            builder.AddNote(note)
        }
        builder.Emit()
    } else {
        DiagMismatchedTypesWithFoundTy(diag, node, expectedStr, foundStr, note: note)
    }
}

public func DiagMismatchedTypes(diag: BasicDiagnosticEngine, node: Node, target: Ty,
    note!: String = ""): Unit {
    if (!Ty.IsTyCorrect(node.GetTy())) {
        return
    }
    DiagMismatchedTypesWithFoundTy(diag, node, target, node.GetTy().getOrThrow(), note: note)
}

public func DiagMismatchedTypes(diag: BasicDiagnosticEngine, node: Node, typeNode: Node,
    because!: String = ""): Unit {
    if (!Ty.IsTyCorrect(node.GetTy())) {
        return
    }
    let typeTy = typeNode.GetTy().getOrThrow()
    CJC_ASSERT(Ty.IsTyCorrect(typeTy))
    if (typeNode.ShouldDiagnose() && !because.isEmpty()) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_mismatched_types_because, node)
        var tyStr = node.GetTy().getOrThrow().String()
        if (let Some(thisTy) <- (node.GetTy().getOrThrow() as ClassThisTy)) {
            tyStr = ClassTy(thisTy.name, thisTy.declPtr.getOrThrow(), thisTy.typeArgs.toArray()).String()
        }
        builder.AddMainHintArguments(typeTy.String(), tyStr)
        builder.AddHint(MakeRange(typeNode.begin, typeNode.end), arguments: [typeTy.String(), because])
        builder.Emit()
    } else {
        DiagMismatchedTypesWithFoundTy(diag, node, typeTy, node.GetTy().getOrThrow())
    }
}

public func DiagCannotOverride(diag: BasicDiagnosticEngine, child: Decl, parent: Decl): Unit {
    let kind = DeclKindToString(child)
    let name = child.identifier.Val()
    let childRange = if (child.identifier.ZeroPos()) {
        MakeRange(child.begin, child.end)
    } else {
        MakeRange(child.identifier.Begin(), child.identifier.End())
    }
    let parentRange = if (parent.identifier.ZeroPos()) {
        MakeRange(parent.begin, parent.end)
    } else {
        MakeRange(parent.identifier.Begin(), name)
    }
    let builder = DiagnoseRefactor(
        diag,
        BasicDiagKindRefactor.sema_cannot_override,
        child,
        childRange,
        arguments: [kind, name]
    )
    AddNote(builder, parent, parentRange, "the parent " + kind + " is not modified by 'open'")
    builder.Emit()
}
