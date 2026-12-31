package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::utils.CJC_ASSERT

private let CORE_PACKAGE_NAME: String = "std.core"

private func DiagExpectConstFunc(diag: BasicDiagnosticEngine, fd: FuncDecl): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_expect_const,
        fd, MakeRangeForDeclIdentifier(fd), "function")
    builder.AddMainHintArguments("")
    builder.Emit()
}

private func DiagExpectConstExpr(diag: BasicDiagnosticEngine, expr: Expr, isWeak: Bool): Unit {
    let constKind = if (isWeak) { "expression" } else { "expression guaranteed to be evaluated at compile time" }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_expect_const, expr, constKind)
    var mainHint = ""
    if (expr.astKind == ASTKind.RETURN_EXPR) {
        builder.AddNote("cannot jump to non-constant context from a constant context")
    } else if (let Some(tryExpr) <- (expr as TryExpr)) {
        if (tryExpr.isDesugaredFromTryWithResources) {
            builder.AddNote("try-with-resources expressions are not constant")
        }
    } else if (Ty.IsTyCorrect(expr.GetTy()) && expr.GetTy().getOrThrow().IsStructArray() &&
        (expr.astKind == ASTKind.LIT_CONST_EXPR || expr.astKind == ASTKind.ARRAY_LIT)) {
        mainHint = "expressions of type 'Array' are not constant"
        if (let Some(arrayLit) <- (expr as ArrayLit)) {
            let elementTy = expr.GetTy().getOrThrow().typeArgs[0]
            let expected = "VArray<" + elementTy.String() + ", $" + arrayLit.children.size.toString() + ">"
            builder.AddNote("consider add type annotation '" + expected + "' to use value array")
        }
    }
    builder.AddMainHintArguments(mainHint)
    builder.Emit()
}

private func DiagDefineVarInConstFunction(diag: BasicDiagnosticEngine, vda: VarDeclAbstract): Unit {
    let range = MakeRangeForDeclIdentifier(vda)
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cannot_define_var_in_const_funciton, vda, range).Emit()
}

private func DiagNoConstInit(diag: BasicDiagnosticEngine, fd: FuncDecl): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_no_const_init,
        fd, MakeRangeForDeclIdentifier(fd))
    var outerDecl = fd.outerDecl
    if (let Some(decl) <- outerDecl) {
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            let extendedType = extendDecl.extendedType.getOrThrow()
            outerDecl = Ty.GetDeclPtrOfTy(extendedType.GetTy())
        }
    }
    if (let Some(decl) <- outerDecl) {
        if (!decl.TestAttr(Attribute.IMPORTED)) {
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
                "consider add a 'const' constructor to this " + DeclKindToString(decl))
        }
    }
    builder.Emit()
}

private func DiagCannotDefineConstInit(diag: BasicDiagnosticEngine, constInits: ArrayList<Decl>,
    vars: ArrayList<VarDeclAbstract>): Unit {
    CJC_ASSERT(!constInits.isEmpty())
    let firstConstInit = constInits[0]
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_class_const_init_with_var,
        firstConstInit, MakeRangeForDeclIdentifier(firstConstInit))
    for (idx in 1..constInits.size) {
        let constInit = constInits[idx]
        AddNote(builder, constInit, MakeRangeForDeclIdentifier(constInit), "cannot define 'const' constructor")
    }
    for (variable in vars) {
        AddNote(builder, variable, MakeRangeForDeclIdentifier(variable), "member variable declared with 'var'")
    }
    builder.Emit()
}

private class ConstBoolBox {
    public var value: Bool

    public init(value: Bool) {
        this.value = value
    }
}

private func SameNodeForConst(left: Node, right: Node): Bool {
    return refEq(left, right)
}

private func ContainsConstDecl(values: ArrayList<Decl>, decl: Decl): Bool {
    for (value in values) {
        if (SameDecl(value, decl)) {
            return true
        }
    }
    return false
}

private func ContainsConstNode(values: ArrayList<Node>, node: Node): Bool {
    for (value in values) {
        if (SameNodeForConst(value, node)) {
            return true
        }
    }
    return false
}

private func ContainsConstRef(values: ArrayList<RefExpr>, refExpr: RefExpr): Bool {
    for (value in values) {
        if (SameNodeForConst(value, refExpr)) {
            return true
        }
    }
    return false
}

private func IsStructArrayExpr(expr: Expr): Bool {
    if (let Some(ty) <- expr.GetTy()) {
        return ty.IsStructArray()
    }
    return false
}

private func IsTupleOrVArrayExpr(expr: Expr): Bool {
    if (let Some(ty) <- expr.GetTy()) {
        if (ty.IsTuple()) {
            return true
        }
        if (let Some(_) <- (ty as VArrayTy)) {
            return true
        }
    }
    return false
}

private func IsStringBinaryExpr(expr: Expr): Bool {
    if (expr.astKind != ASTKind.BINARY_EXPR) {
        return false
    }
    if (!Ty.IsTyCorrect(expr.GetTy())) {
        return false
    }
    if (let Some(desugar) <- expr.desugarExpr) {
        if (let Some(callExpr) <- (desugar as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                    if (let Some(baseExpr) <- memberAccess.baseExpr) {
                        if (let Some(baseTy) <- baseExpr.GetTy()) {
                            if (!baseTy.IsString()) {
                                return false
                            }
                        } else {
                            return false
                        }
                        if (let Some(target) <- memberAccess.GetTarget()) {
                            return target.fullPackageName == CORE_PACKAGE_NAME && !callExpr.args.isEmpty()
                        }
                    }
                }
            }
        }
    }
    return false
}

private func IsConstSafeDecl(decl: Decl): Bool {
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == AstAnnotationKind.CONSTSAFE) {
                return true
            }
        }
    }
    return false
}

private func HasAnnotationDeclTarget(anno: Annotation): Bool {
    if (anno.kind != AstAnnotationKind.ANNOTATION || anno.args.size != 1) {
        return false
    }
    let firstArg = anno.args[0]
    if (firstArg.name.Val() != "target") {
        return false
    }
    if (let Some(expr) <- firstArg.expr) {
        return expr.astKind == ASTKind.ARRAY_LIT
    }
    return false
}

private func CollectInstanceMembers(decls: ArrayList<Decl>): ArrayList<Decl> {
    let result = ArrayList<Decl>()
    for (decl in decls) {
        if (decl.astKind == ASTKind.VAR_DECL && !decl.TestAttr(Attribute.STATIC)) {
            result.add(decl)
        }
    }
    return result
}

private func HasConstInit(decls: ArrayList<Decl>): Bool {
    for (decl in decls) {
        if (decl.IsConst() && decl.TestAttr(Attribute.CONSTRUCTOR)) {
            return true
        }
    }
    return false
}

public class ConstEvaluationChecker {
    private let diag: BasicDiagnosticEngine
    private let inConstContext: ArrayList<Node> = ArrayList<Node>()
    private let inConstFunc: ArrayList<Decl> = ArrayList<Decl>()
    private let constThisOrSuper: ArrayList<RefExpr> = ArrayList<RefExpr>()
    private var structOrClassMembers: ArrayList<Decl> = ArrayList<Decl>()
    private var inInit: Bool = false

    public init(diag: BasicDiagnosticEngine) {
        this.diag = diag
    }

    public func Check(pkg: Package): Unit {
        ChkAllDeclsByWalk(pkg)
    }

    private func ChkAllDeclsByWalk(root: Node): Bool {
        let result = ConstBoolBox(true)
        let walker = Walker(root, visitPre: { node: Node =>
            if (node.TestAnyAttr(Attribute.IMPORTED, Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(decl) <- (node as Decl)) {
                result.value = ChkAnnotations(decl) && result.value
                if (IsConstSafeDecl(decl)) {
                    return VisitAction.SKIP_CHILDREN
                }
                if (decl.IsConst()) {
                    result.value = ChkConstDecl(decl) && result.value
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(structDecl) <- (decl as StructDecl)) {
                    result.value = ChkStructDecl(structDecl) && result.value
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(classDecl) <- (decl as ClassDecl)) {
                    result.value = ChkClassDecl(classDecl) && result.value
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(extendDecl) <- (decl as ExtendDecl)) {
                    result.value = ChkExtendDecl(extendDecl) && result.value
                    return VisitAction.SKIP_CHILDREN
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        return result.value
    }

    private func ChkAnnotations(decl: Decl): Bool {
        var result = true
        if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
            for (annotation in annotations) {
                if (HasAnnotationDeclTarget(annotation)) {
                    let firstArg = annotation.args[0]
                    if (let Some(expr) <- firstArg.expr) {
                        if (let Some(arrayLit) <- (expr as ArrayLit)) {
                            result = ChkExprChildren(arrayLit.children, true) && result
                        }
                    }
                }
            }
        }
        if (let Some(array) <- decl.annotationsArray) {
            result = ChkExprChildren(array.children, true) && result
        }
        return result
    }

    private func ChkConstDecl(decl: Decl): Bool {
        if (decl.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return false
        }
        if (let Some(varDecl) <- (decl as VarDecl)) {
            return ChkVarDecl(varDecl)
        }
        if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
            return ChkVarWithPatternDecl(vpd)
        }
        if (let Some(funcDecl) <- (decl as FuncDecl)) {
            return ChkFuncDecl(funcDecl)
        }
        return false
    }

    private func MarkConstContextForVar(vd: VarDeclAbstract): Unit {
        if (!vd.isConst) {
            return
        }
        let walker = Walker(vd, visitPre: { node: Node =>
            if (ContainsConstNode(inConstContext, node)) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(innerVar) <- (node as VarDeclAbstract)) {
                if (innerVar.isConst) {
                    inConstContext.add(node)
                }
            } else if (node.astKind == ASTKind.FUNC_BODY || node.astKind == ASTKind.RETURN_EXPR) {
                inConstContext.add(node)
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    // Implicit conversions have not yet become calls when const checking runs.
    private func CheckNoExternConversion(expr: Expr, expected: Option<Ty>): Bool {
        if (let Some(target) <- expected && IsCoreExternType(target) && let Some(ty) <- expr.GetTy() &&
            Ty.IsTyCorrect(ty) && !ty.IsNothing() && !SameTy(ty, target)) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_extern_conversion_in_const, expr).Emit()
            return false
        }
        return true
    }

    private func CheckConstOperand(expr: Expr, expected: Option<Ty>, isWeak: Bool): Bool {
        return CheckNoExternConversion(expr, expected) && ChkExpr(expr, isWeak)
    }

    private func ChkVarDeclAbstract(vd: VarDeclAbstract): Bool {
        MarkConstContextForVar(vd)
        if (vd.isVar) {
            DiagDefineVarInConstFunction(diag, vd)
            vd.isConst = true
            return false
        }
        if (let Some(initExpr) <- vd.initializer) {
            return CheckConstOperand(initExpr, vd.GetTy(), !vd.isConst)
        }
        return true
    }

    private func ChkVarDecl(vd: VarDecl): Bool {
        return ChkVarDeclAbstract(vd)
    }

    private func MarkPatternVarsConst(pattern: Pattern): Unit {
        let walker = Walker(pattern, visitPre: { node: Node =>
            if (let Some(varDecl) <- (node as VarDecl)) {
                varDecl.isConst = true
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    private func ChkVarWithPatternDecl(vpd: VarWithPatternDecl): Bool {
        if (vpd.IsConst()) {
            if (let Some(pattern) <- vpd.irrefutablePattern) {
                MarkPatternVarsConst(pattern)
            }
        }
        return ChkVarDeclAbstract(vpd)
    }

    private func CollectConstFunctionContext(fb: FuncBody): Unit {
        if (let Some(funcDecl) <- fb.funcDecl) {
            if (!funcDecl.IsConst()) {
                return
            }
        }
        let walker = Walker(fb, visitPre: { node: Node =>
            if (let Some(decl) <- (node as Decl)) {
                if (!ContainsConstDecl(inConstFunc, decl)) {
                    inConstFunc.add(decl)
                }
            } else if (let Some(refExpr) <- (node as RefExpr)) {
                if (let Some(target) <- refExpr.GetTarget()) {
                    if (!IsClassOrEnumConstructor(target) &&
                        (refExpr.isThis || refExpr.isSuper || IsInstanceMember(target))) {
                        if (!ContainsConstRef(constThisOrSuper, refExpr)) {
                            constThisOrSuper.add(refExpr)
                        }
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    private func ChkFuncBody(fb: FuncBody): Bool {
        if (fb.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return false
        }
        CollectConstFunctionContext(fb)
        var result = true
        if (!fb.paramLists.isEmpty()) {
            for (param in fb.paramLists[0].params) {
                if (let Some(defaultValue) <- param.assignment) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        let paramIsConst = CheckConstOperand(defaultValue, param.GetTy(), true)
                        desugarDecl.isConst = paramIsConst
                        result = paramIsConst && result
                    }
                }
            }
        }
        if (let Some(body) <- fb.body) {
            if (let Some(ty) <- fb.GetTy() && let Some(fn) <- (ty as FuncTy) &&
                let Some(last) <- body.GetLastExprOrDecl() && let Some(value) <- (last as Expr)) {
                result = CheckNoExternConversion(value, fn.retTy) && result
            }
            result = ChkBlock(body, true) && result
        }
        return result
    }

    private func ChkFuncDecl(fd: FuncDecl): Bool {
        if (!fd.isConst) {
            DiagExpectConstFunc(diag, fd)
            fd.isConst = true
            return false
        }
        let oldInInit = inInit
        if (fd.TestAttr(Attribute.CONSTRUCTOR)) {
            inInit = true
        }
        var result = true
        if (let Some(body) <- fd.funcBody) {
            // The declaration walk does not descend into const functions, so check parameter annotations here.
            for (paramList in body.paramLists) {
                for (param in paramList.params) {
                    result = ChkAnnotations(param) && result
                }
            }
            result = ChkFuncBody(body) && result
        }
        inInit = oldInInit
        return result
    }

    private func ChkDeclHasConstAllConstInitializers(decls: ArrayList<Decl>): Bool {
        var hasStaticConstInit = false
        var hasNonStaticConstInit = false
        for (decl in decls) {
            if (decl.IsConst() && decl.TestAttr(Attribute.CONSTRUCTOR)) {
                if (decl.TestAttr(Attribute.STATIC)) {
                    hasStaticConstInit = true
                } else {
                    hasNonStaticConstInit = true
                }
            }
        }
        var result = true
        for (decl in decls) {
            if (let Some(vda) <- (decl as VarDeclAbstract)) {
                if (vda.astKind != ASTKind.PROP_DECL) {
                    if (let Some(initExpr) <- vda.initializer) {
                        if ((hasStaticConstInit && vda.TestAttr(Attribute.STATIC)) ||
                            (hasNonStaticConstInit && !vda.TestAttr(Attribute.STATIC))) {
                            result = ChkExpr(initExpr, false) && result
                        }
                    }
                }
            }
        }
        return result
    }

    private func ChkDeclNoConstInitNoConstFunc(decls: ArrayList<Decl>): Bool {
        var result = true
        for (decl in decls) {
            if (decl.IsConst() && decl.IsFunc() && !decl.TestAttr(Attribute.STATIC)) {
                DiagNoConstInit(diag, (decl as FuncDecl).getOrThrow())
                result = false
            }
        }
        return result
    }

    private func ChkStructDecl(sd: StructDecl): Bool {
        let oldMembers = structOrClassMembers
        let members = sd.GetMemberDecls()
        structOrClassMembers = CollectInstanceMembers(members)
        var result = true
        for (decl in members) {
            result = ChkAllDeclsByWalk(decl) && result
        }
        if (HasConstInit(members)) {
            result = ChkDeclHasConstAllConstInitializers(members) && result
        } else {
            result = ChkDeclNoConstInitNoConstFunc(members) && result
        }
        structOrClassMembers = oldMembers
        return result
    }

    private func ChkClassDeclHasConstInitNoVarMember(cd: ClassDecl): Bool {
        let members = cd.GetMemberDecls()
        let vars = ArrayList<VarDeclAbstract>()
        for (decl in members) {
            if (let Some(vda) <- (decl as VarDeclAbstract)) {
                if (vda.isVar && vda.astKind != ASTKind.PROP_DECL && !vda.TestAttr(Attribute.STATIC)) {
                    vars.add(vda)
                }
            }
        }
        if (vars.isEmpty()) {
            return true
        }
        let constInits = ArrayList<Decl>()
        for (decl in members) {
            if (decl.IsConst() && decl.TestAttr(Attribute.CONSTRUCTOR) &&
                !decl.TestAttr(Attribute.PRIMARY_CONSTRUCTOR)) {
                constInits.add(decl)
            }
        }
        DiagCannotDefineConstInit(diag, constInits, vars)
        return false
    }

    private func ChkClassDecl(cd: ClassDecl): Bool {
        let oldMembers = structOrClassMembers
        let members = cd.GetMemberDecls()
        structOrClassMembers = CollectInstanceMembers(members)
        var result = true
        for (decl in members) {
            result = ChkAllDeclsByWalk(decl) && result
        }
        if (HasConstInit(members)) {
            result = ChkClassDeclHasConstInitNoVarMember(cd) && result
            result = ChkDeclHasConstAllConstInitializers(members) && result
        } else {
            result = ChkDeclNoConstInitNoConstFunc(members) && result
        }
        structOrClassMembers = oldMembers
        return result
    }

    private func ChkExtendDecl(ed: ExtendDecl): Bool {
        let oldMembers = structOrClassMembers
        structOrClassMembers = ArrayList<Decl>()
        var hasConstConstructor = true
        if (let Some(extendedType) <- ed.extendedType) {
            if (let Some(target) <- Ty.GetDeclPtrOfTy(extendedType.GetTy())) {
                if (target is StructDecl || target is ClassDecl) {
                    let members = target.GetMemberDecls()
                    hasConstConstructor = HasConstInit(members)
                    structOrClassMembers = CollectInstanceMembers(members)
                }
            }
        }
        var result = true
        for (decl in ed.members) {
            result = ChkAllDeclsByWalk(decl) && result
        }
        structOrClassMembers = oldMembers
        if (!hasConstConstructor) {
            result = ChkDeclNoConstInitNoConstFunc(ed.members) && result
        }
        return result
    }

    private func ChkDesugarExpr(expr: Expr, isWeak: Bool): Bool {
        if (IsStringBinaryExpr(expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                if (let Some(callExpr) <- (desugar as CallExpr)) {
                    if (let Some(baseFunc) <- callExpr.baseFunc) {
                        if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                                var result = ChkExpr(baseExpr, isWeak)
                                for (arg in callExpr.args) {
                                    result = ChkOptionalExpr(arg.expr, isWeak) && result
                                }
                                return result
                            }
                        }
                    }
                }
            }
        }
        if (let Some(desugar) <- expr.desugarExpr) {
            if (expr.astKind == ASTKind.INC_OR_DEC_EXPR || expr.astKind == ASTKind.TRAIL_CLOSURE_EXPR) {
                return ChkExpr(desugar, isWeak)
            }
            if (desugar.astKind == ASTKind.CALL_EXPR) {
                if (let Some(callExpr) <- (desugar as CallExpr)) {
                    return ChkCallExpr(callExpr, isWeak)
                }
            }
            if (expr.astKind == ASTKind.ASSIGN_EXPR) {
                if (let Some(block) <- (desugar as Block)) {
                    return CheckDesugaredMultipleAssignment(block, isWeak)
                }
                return ChkExpr(desugar, isWeak)
            }
        }
        DiagExpectConstExpr(diag, expr, isWeak)
        return false
    }

    private func CheckDesugaredMultipleAssignment(block: Block, isWeak: Bool): Bool {
        var result = true
        for (node in block.body) {
            if (let Some(varDecl) <- (node as VarDecl)) {
                result = ChkVarDecl(varDecl) && result
            } else if (let Some(expr) <- (node as Expr)) {
                result = ChkExpr(expr, isWeak) && result
            }
        }
        return result
    }

    private func ChkExpr(expr: Expr, isWeak: Bool): Bool {
        if (expr.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return false
        }
        if (let Some(_) <- expr.desugarExpr) {
            return ChkDesugarExpr(expr, isWeak)
        }
        if (DynamicExternReceiver(expr).isSome()) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_extern_operation_in_const, expr).Emit()
            return false
        }
        return match (expr.astKind) {
            case ASTKind.WILDCARD_EXPR => true
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(lit) <- (expr as LitConstExpr)) { ChkLitConstExpr(lit) } else { false }
            case ASTKind.RETURN_EXPR =>
                if (let Some(ret) <- (expr as ReturnExpr)) { ChkReturnExpr(ret, isWeak) } else { false }
            case ASTKind.THROW_EXPR =>
                if (let Some(throwExpr) <- (expr as ThrowExpr)) { ChkOptionalExpr(throwExpr.expr, isWeak) } else { false }
            case ASTKind.PERFORM_EXPR =>
                if (let Some(perform) <- (expr as PerformExpr)) { ChkOptionalExpr(perform.expr, isWeak) } else { false }
            case ASTKind.PAREN_EXPR =>
                if (let Some(paren) <- (expr as ParenExpr)) { ChkOptionalExpr(paren.expr, isWeak) } else { false }
            case ASTKind.UNARY_EXPR =>
                if (let Some(unary) <- (expr as UnaryExpr)) { ChkOptionalExpr(unary.expr, isWeak) } else { false }
            case ASTKind.IS_EXPR =>
                if (let Some(isExpr) <- (expr as IsExpr)) { ChkOptionalExpr(isExpr.leftExpr, isWeak) } else { false }
            case ASTKind.AS_EXPR =>
                if (let Some(asExpr) <- (expr as AsExpr)) { ChkOptionalExpr(asExpr.leftExpr, isWeak) } else { false }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (expr as ArrayLit)) { ChkArrayLit(arrayLit, isWeak) } else { false }
            case ASTKind.TUPLE_LIT =>
                if (let Some(tupleLit) <- (expr as TupleLit)) { ChkTupleLit(tupleLit, isWeak) } else { false }
            case ASTKind.REF_EXPR =>
                if (let Some(refExpr) <- (expr as RefExpr)) { ChkRefExpr(refExpr, isWeak) } else { false }
            case ASTKind.CALL_EXPR =>
                if (let Some(callExpr) <- (expr as CallExpr)) { ChkCallExpr(callExpr, isWeak) } else { false }
            case ASTKind.BINARY_EXPR =>
                if (let Some(binary) <- (expr as BinaryExpr)) { ChkBinaryExpr(binary, isWeak) } else { false }
            case ASTKind.IF_EXPR =>
                if (let Some(ifExpr) <- (expr as IfExpr)) { ChkIfExpr(ifExpr, isWeak) } else { false }
            case ASTKind.MATCH_EXPR =>
                if (let Some(matchExpr) <- (expr as MatchExpr)) { ChkMatchExpr(matchExpr, isWeak) } else { false }
            case ASTKind.TRY_EXPR =>
                if (let Some(tryExpr) <- (expr as TryExpr)) { ChkTryExpr(tryExpr, isWeak) } else { false }
            case ASTKind.MEMBER_ACCESS =>
                if (let Some(member) <- (expr as MemberAccess)) { ChkMemberAccess(member, isWeak) } else { false }
            case ASTKind.SUBSCRIPT_EXPR =>
                if (let Some(subscript) <- (expr as SubscriptExpr)) { ChkSubscriptExpr(subscript, isWeak) } else { false }
            case ASTKind.LAMBDA_EXPR =>
                if (let Some(lambda) <- (expr as LambdaExpr)) { ChkLambdaExpr(lambda) } else { false }
            case ASTKind.BLOCK =>
                if (let Some(block) <- (expr as Block)) { ChkBlock(block, isWeak) } else { false }
            case ASTKind.ASSIGN_EXPR =>
                if (let Some(assign) <- (expr as AssignExpr)) { ChkAssignExpr(assign, isWeak) } else { false }
            case ASTKind.INC_OR_DEC_EXPR =>
                if (let Some(incOrDec) <- (expr as IncOrDecExpr)) { ChkIncOrDecExpr(incOrDec) } else { false }
            case _ =>
                DiagExpectConstExpr(diag, expr, isWeak)
                false
        }
    }

    private func ChkOptionalExpr(expr: Option<Expr>, isWeak: Bool): Bool {
        if (let Some(value) <- expr) {
            return ChkExpr(value, isWeak)
        }
        return true
    }

    private func ChkExprChildren(children: ArrayList<Expr>, isWeak: Bool): Bool {
        var result = true
        for (child in children) {
            result = ChkExpr(child, isWeak) && result
        }
        return result
    }

    private func ChkLitConstExpr(lit: LitConstExpr): Bool {
        if (!Ty.IsTyCorrect(lit.GetTy())) {
            return false
        }
        if (IsStructArrayExpr(lit)) {
            DiagExpectConstExpr(diag, lit, true)
            return false
        }
        if (let Some(_) <- lit.siExpr) {
            DiagExpectConstExpr(diag, lit, false)
            return false
        }
        return true
    }

    private func ChkReturnExpr(ret: ReturnExpr, isWeak: Bool): Bool {
        if (ContainsConstNode(inConstContext, ret)) {
            if (let Some(refFuncBody) <- ret.refFuncBody) {
                if (!ContainsConstNode(inConstContext, refFuncBody)) {
                    DiagExpectConstExpr(diag, ret, isWeak)
                    return false
                }
            }
        }
        if (let Some(fb) <- ret.refFuncBody && let Some(ty) <- fb.GetTy() && let Some(fn) <- (ty as FuncTy) &&
            let Some(expr) <- ret.expr) { return CheckConstOperand(expr, fn.retTy, isWeak) }
        return ChkOptionalExpr(ret.expr, isWeak)
    }

    private func ChkArrayLit(arrayLit: ArrayLit, isWeak: Bool): Bool {
        if (!Ty.IsTyCorrect(arrayLit.GetTy())) {
            return false
        }
        if (IsStructArrayExpr(arrayLit)) {
            DiagExpectConstExpr(diag, arrayLit, isWeak)
            return false
        }
        return ChkExprChildren(arrayLit.children, isWeak)
    }

    private func ChkRefExpr(refExpr: RefExpr, isWeak: Bool): Bool {
        if (let Some(target) <- refExpr.GetTarget()) {
            if (!IsClassOrEnumConstructor(target) &&
                (refExpr.isThis || refExpr.isSuper || IsInstanceMember(target)) &&
                !ContainsConstRef(constThisOrSuper, refExpr)) {
                DiagExpectConstExpr(diag, refExpr, isWeak)
                return false
            }
            if ((refExpr.isThis || refExpr.isSuper) && target.IsNominalDecl()) {
                return true
            }
            if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR) || target.IsConst()) {
                return true
            }
            if (ContainsConstDecl(structOrClassMembers, target)) {
                return true
            }
            if (isWeak && ContainsConstDecl(inConstFunc, target)) {
                return true
            }
            DiagExpectConstExpr(diag, refExpr, isWeak)
        }
        return false
    }

    private func ChkCallExpr(callExpr: CallExpr, isWeak: Bool): Bool {
        // An operator '()' call may be desugared again as a variadic call,
        // moving its baseFunc into the new desugarExpr.
        if (callExpr.baseFunc.isNone()) {
            CJC_ASSERT(callExpr.desugarExpr.isSome())
            return ChkExpr(callExpr.desugarExpr.getOrThrow(), isWeak)
        }
        if (!ChkExpr(callExpr.baseFunc.getOrThrow(), isWeak)) {
            return false
        }
        var result = true
        for (arg in callExpr.args) {
            result = ChkOptionalExpr(arg.expr, isWeak) && result
        }
        if (let Some(ty) <- callExpr.baseFunc.getOrThrow().GetTy() && let Some(fn) <- (ty as FuncTy)) {
            for (i in 0..fn.paramTys.size) {
                if (!IsCoreExternType(fn.paramTys[i])) { continue }
                let arg = ExternArgumentAt(callExpr, i) ?? continue
                if (let Some(value) <- arg.expr) {
                    result = CheckNoExternConversion(value, fn.paramTys[i]) && result
                }
            }
        }
        return result
    }

    private func ChkTupleLit(tuple: TupleLit, isWeak: Bool): Bool {
        var result = ChkExprChildren(tuple.children, isWeak)
        if (let Some(ty) <- tuple.GetTy() && ty.IsTuple() && ty.TypeArgCount() == tuple.children.size) {
            for (i in 0..tuple.children.size) {
                result = CheckNoExternConversion(tuple.children[i], ty.TypeArgAt(i)) && result
            }
        }
        return result
    }

    private func ChkLambdaExpr(lambda: LambdaExpr): Bool {
        if (let Some(body) <- lambda.funcBody) {
            return ChkFuncBody(body)
        }
        return true
    }

    private func ChkBinaryExpr(binary: BinaryExpr, isWeak: Bool): Bool {
        var result = ChkOptionalExpr(binary.leftExpr, isWeak)
        if (binary.op == TokenKind.COALESCING && let Some(value) <- binary.rightExpr) {
            return CheckConstOperand(value, binary.GetTy(), isWeak) && result
        }
        result = ChkOptionalExpr(binary.rightExpr, isWeak) && result
        return result
    }

    private func ChkIfExpr(ifExpr: IfExpr, isWeak: Bool): Bool {
        var result = ChkOptionalExpr(ifExpr.condExpr, isWeak)
        if (let Some(thenBody) <- ifExpr.thenBody) {
            result = ChkBlock(thenBody, isWeak) && result
        }
        result = ChkOptionalExpr(ifExpr.elseBody, isWeak) && result
        return result
    }

    private func ChkMatchCase(matchCase: MatchCase, isWeak: Bool): Bool {
        if (matchCase.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return false
        }
        var result = ChkOptionalExpr(matchCase.patternGuard, isWeak)
        if (let Some(block) <- matchCase.exprOrDecls) {
            result = ChkBlock(block, isWeak) && result
        }
        return result
    }

    private func ChkMatchCaseOther(other: MatchCaseOther, isWeak: Bool): Bool {
        if (other.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return false
        }
        var result = ChkOptionalExpr(other.matchExpr, isWeak)
        if (let Some(block) <- other.exprOrDecls) {
            result = ChkBlock(block, isWeak) && result
        }
        return result
    }

    private func ChkMatchExpr(matchExpr: MatchExpr, isWeak: Bool): Bool {
        var result = ChkOptionalExpr(matchExpr.selector, isWeak)
        for (matchCase in matchExpr.matchCases) {
            result = ChkMatchCase(matchCase, isWeak) && result
        }
        for (other in matchExpr.matchCaseOthers) {
            result = ChkMatchCaseOther(other, isWeak) && result
        }
        return result
    }

    private func ChkTryExpr(tryExpr: TryExpr, isWeak: Bool): Bool {
        if (tryExpr.isDesugaredFromTryWithResources) {
            DiagExpectConstExpr(diag, tryExpr, isWeak)
            return false
        }
        var result = true
        if (let Some(block) <- tryExpr.tryBlock) {
            result = ChkBlock(block, isWeak)
        }
        for (block in tryExpr.catchBlocks) {
            result = ChkBlock(block, isWeak) && result
        }
        if (let Some(block) <- tryExpr.finallyBlock) {
            result = ChkBlock(block, isWeak) && result
        }
        return result
    }

    private func ChkMemberAccess(member: MemberAccess, isWeak: Bool): Bool {
        if (let Some(target) <- member.GetTarget()) {
            if (let Some(base) <- member.baseExpr) {
                let baseTarget = base.GetTarget()
                if (let Some(realBaseTarget) <- baseTarget) {
                    if ((realBaseTarget.astKind == ASTKind.PACKAGE_DECL || realBaseTarget.IsTypeDecl()) &&
                        ((target.IsConst() && (IsInstanceConstructor(target) || target.IsStaticOrGlobal())) ||
                            target.TestAttr(Attribute.ENUM_CONSTRUCTOR))) {
                        return true
                    }
                }
                if (ChkExpr(base, isWeak)) {
                    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR) || target.astKind == ASTKind.VAR_DECL ||
                        (target.astKind == ASTKind.FUNC_DECL && target.IsConst())) {
                        return true
                    }
                }
            }
            DiagExpectConstExpr(diag, member, isWeak)
        }
        return false
    }

    private func ChkSubscriptExpr(subscript: SubscriptExpr, isWeak: Bool): Bool {
        if (let Some(base) <- subscript.baseExpr) {
            if (!Ty.IsTyCorrect(base.GetTy())) {
                return false
            }
            if (!IsTupleOrVArrayExpr(base)) {
                DiagExpectConstExpr(diag, subscript, isWeak)
                return false
            }
            if (!ChkExpr(base, isWeak)) {
                return false
            }
            var result = true
            for (indexExpr in subscript.indexExprs) {
                result = ChkExpr(indexExpr, isWeak) && result
            }
            return result
        }
        return false
    }

    private func ChkBlock(block: Block, isWeak: Bool): Bool {
        if (block.TestAttr(Attribute.UNSAFE)) {
            DiagExpectConstExpr(diag, block, isWeak)
            return false
        }
        var result = true
        for (node in block.body) {
            if (let Some(decl) <- (node as Decl)) {
                result = ChkConstDecl(decl) && result
            } else if (let Some(expr) <- (node as Expr)) {
                result = ChkExpr(expr, isWeak) && result
            }
        }
        return result
    }

    private func IsConstructorField(expr: Expr): Bool {
        if (!inInit) { return false }
        let field = UnwrapParenExpr(expr)
        let target = field.GetTarget() ?? return false
        if (!ContainsConstDecl(structOrClassMembers, target)) { return false }
        // The declaration is shared by all instances. Only this instance is being initialized.
        if (let Some(member) <- (field as MemberAccess)) {
            let receiver = GetThisOrSuper(member.baseExpr) ?? return false
            return receiver.isThis
        }
        return field is RefExpr
    }

    private func ChkAssignExpr(assign: AssignExpr, isWeak: Bool): Bool {
        if (let Some(left) <- assign.leftValue && IsConstructorField(left) && let Some(value) <- assign.rightExpr) {
            return CheckConstOperand(value, left.GetTy(), isWeak)
        }
        DiagExpectConstExpr(diag, assign, isWeak)
        return false
    }

    private func ChkIncOrDecExpr(incOrDec: IncOrDecExpr): Bool {
        if (let Some(inner) <- incOrDec.expr && IsConstructorField(inner)) { return true }
        DiagExpectConstExpr(diag, incOrDec, true)
        return false
    }

}

public func CheckConstEvaluation(pkg: Package, diag: BasicDiagnosticEngine): Unit {
    ConstEvaluationChecker(diag).Check(pkg)
}
