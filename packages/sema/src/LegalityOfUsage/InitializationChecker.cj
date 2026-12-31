package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*
import cjcj::utils.OverflowStrategy

private func FromCommonPart(decl: Decl): Bool {
    if (decl.TestAttr(Attribute.FROM_COMMON_PART)) {
        return true
    }
    if (let Some(file) <- decl.curFile) {
        return file.TestAttr(Attribute.FROM_COMMON_PART)
    }
    return false
}

public class InitializationChecker {
    let ctx: ASTContext
    let diag: BasicDiagnosticEngine
    let opts: OptionGlobalOptions
    var currentInitializingVarDependencies: Option<ArrayList<Decl>> = None
    var currentDelegatingCtorUninitDecls: Option<ArrayList<Decl>> = None
    let currentFuncBodies: ArrayList<FuncBody> = ArrayList<FuncBody>()
    let contextVariables: HashMap<String, ArrayList<Decl>> = HashMap<String, ArrayList<Decl>>()
    let terminatedScopes: HashMap<String, TerminatedScopeInfo> = HashMap<String, TerminatedScopeInfo>()
    let ctorUninitVars: ArrayList<CtorUninitVars> = ArrayList<CtorUninitVars>()
    var tryDepth: Int64 = 0
    var flowTryDepth: Int64 = 0
    // Both sets describe paths reaching the current point, not all writes
    // encountered while visiting the function. Abrupt edges are kept separately.
    var flowReachable: Bool = true
    var flowDecls = FlowDecls()
    var flowExits: ArrayList<InitFlowExit> = ArrayList<InitFlowExit>()
    var possibleReassignments = HashSet<Decl>(0)
    var flowWrites = HashSet<Decl>(0)
    // Saved states borrow these sets until the checker next records an assignment.
    var assignmentsShared = false

    let referenceTargets = HashMap<Node, ArrayList<Decl>>()

    public init(ctx: ASTContext, diag: BasicDiagnosticEngine, opts!: OptionGlobalOptions = OptionGlobalOptions()) {
        this.ctx = ctx
        this.diag = diag
        this.opts = opts
    }
}

extend InitializationChecker {
    public func Check(root: Node): Unit {
        // The later overflow pass marks operations, but the same annotation and
        // option resolver is needed now to construct their exceptional exits.
        let jobs = if (opts.codegenDebugMode) { 1 } else { min(16, Int64(opts.GetJobs())) }
        if (jobs > 1 && let Some(pkg) <- (root as Package) && pkg.files.size > 1) {
            SetInitOverflowStrategyForPackage(pkg, opts.overflowStrategy, jobs)
            PrepareReferenceTargets(pkg, jobs)
        } else {
            SetOverflowStrategyForNode(root, OverflowStrategy.NA, opts.overflowStrategy)
        }
        try {
            CheckInitialization(root)
        } finally {
            referenceTargets.clear()
        }
    }

    func CheckInitialization(node: Node): Unit {
        if (node.TestAttr(Attribute.HAS_BROKEN) || node.TestAttr(Attribute.IMPORTED)) {
            return
        }
        if (node.TestAttr(Attribute.GLOBAL) && node.TestAttr(Attribute.INITIALIZED)) {
            return
        }
        if (node.TestAttr(Attribute.INITIALIZATION_CHECKED) && node.astKind != ASTKind.PACKAGE &&
            node.astKind != ASTKind.FILE && node.astKind != ASTKind.BLOCK) {
            return
        }
        node.EnableAttr(Attribute.INITIALIZATION_CHECKED)
        if (let Some(decl) <- (node as Decl)) {
            UpdateContextVariables(contextVariables, decl)
            if (FromCommonPart(decl)) {
                if (node.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
                    ClearScopeStatus(node.scopeName)
                }
                return
            }
        }
        match (node.astKind) {
            case ASTKind.PACKAGE =>
                if (let Some(pkg) <- (node as Package)) {
                    for (file in pkg.files) {
                        CheckInitialization(file)
                    }
                }
            case ASTKind.FILE =>
                if (let Some(file) <- (node as File)) {
                    for (decl in file.decls) {
                        CheckInitialization(decl)
                    }
                }
            case ASTKind.BLOCK =>
                if (let Some(block) <- (node as Block)) {
                    for (child in block.body) {
                        if (child.TestAttr(Attribute.UNREACHABLE)) {
                            CheckLetFlagsInUnreachable(child)
                            continue
                        }
                        if (!flowReachable && child.astKind != ASTKind.FUNC_DECL) {
                            CheckLetFlagsInUnreachable(child)
                            continue
                        }
                        CheckInitialization(child)
                    }
                }
            case ASTKind.FUNC_PARAM =>
                if (let Some(param) <- (node as FuncParam)) {
                    param.EnableAttr(Attribute.INITIALIZED)
                    if (let Some(assignment) <- param.assignment) {
                        CheckInitInDefaultValue(assignment)
                    }
                }
            case ASTKind.VAR_DECL =>
                if (let Some(varDecl) <- (node as VarDecl)) {
                    CheckInitInVarDecl(varDecl)
                }
            case ASTKind.VAR_WITH_PATTERN_DECL =>
                if (let Some(vpd) <- (node as VarWithPatternDecl)) {
                    CheckInitInVarWithPatternDecl(vpd)
                }
            case ASTKind.FUNC_PARAM_LIST =>
                if (let Some(paramList) <- (node as FuncParamList)) {
                    for (param in paramList.params) {
                        CheckInitialization(param)
                    }
                }
            case ASTKind.MAIN_DECL =>
                // Faithful to the AST Walker's MAIN_DECL traversal (Walker.cpp:154-166):
                // descend into the desugared 'main' function when present, otherwise its
                // raw funcBody. The C++ InitializationChecker relies on the same
                // WALK_CHILDREN behaviour to analyse the body of 'main'.
                if (let Some(mainDecl) <- (node as MainDecl)) {
                    if (let Some(desugarDecl) <- mainDecl.desugarDecl) {
                        CheckInitialization(desugarDecl)
                    } else if (let Some(body) <- mainDecl.funcBody) {
                        CheckInitInFuncBody(body)
                    }
                }
            case ASTKind.MACRO_DECL =>
                if (let Some(macroDecl) <- (node as MacroDecl)) {
                    if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
                        CheckInitialization(desugarDecl)
                    } else if (let Some(body) <- macroDecl.funcBody) {
                        CheckInitInFuncBody(body)
                    }
                }
            case ASTKind.FUNC_DECL =>
                if (let Some(funcDecl) <- (node as FuncDecl)) {
                    if (funcDecl.TestAttr(Attribute.HAS_INITIAL)) {
                        if (let Some(_) <- funcDecl.ownerFunc) {
                            return
                        }
                    }
                    funcDecl.EnableAttr(Attribute.INITIALIZED)
                    if (let Some(body) <- funcDecl.funcBody) {
                        CheckInitInFuncBody(body)
                    }
                    if (let Some(array) <- funcDecl.annotationsArray) {
                        CheckInitInExpr(array)
                    }
                }
            case ASTKind.EXTEND_DECL =>
                if (let Some(extendDecl) <- (node as ExtendDecl)) {
                    CheckInitInExtendDecl(extendDecl)
                    extendDecl.EnableAttr(Attribute.INITIALIZED)
                }
            case ASTKind.INTERFACE_DECL =>
                if (let Some(interfaceDecl) <- (node as InterfaceDecl)) {
                    for (typeNode in interfaceDecl.inheritedTypes) {
                        if (let Some(target) <- typeNode.GetTarget()) {
                            CheckInitialization(target)
                        }
                    }
                    CheckInitInTypeDecl(interfaceDecl)
                    interfaceDecl.EnableAttr(Attribute.INITIALIZED)
                }
            case ASTKind.CLASS_DECL =>
                if (let Some(classDecl) <- (node as ClassDecl)) {
                    CheckInitInClassDecl(classDecl)
                    CheckNonCommonVariablesInitInCommonDecl(classDecl)
                    classDecl.EnableAttr(Attribute.INITIALIZED)
                }
            case ASTKind.ENUM_DECL =>
                if (let Some(enumDecl) <- (node as EnumDecl)) {
                    for (typeNode in enumDecl.inheritedTypes) {
                        if (let Some(target) <- typeNode.GetTarget()) {
                            CheckInitialization(target)
                        }
                    }
                    for (constructor in enumDecl.constructors) {
                        constructor.EnableAttr(Attribute.INITIALIZED)
                    }
                    CheckInitInTypeDecl(enumDecl)
                    enumDecl.EnableAttr(Attribute.INITIALIZED)
                }
            case ASTKind.STRUCT_DECL =>
                if (let Some(structDecl) <- (node as StructDecl)) {
                    CheckStaticInitForTypeDecl(structDecl)
                    CheckInitInTypeDecl(structDecl)
                    CheckNonCommonVariablesInitInCommonDecl(structDecl)
                    structDecl.EnableAttr(Attribute.INITIALIZED)
                }
            case _ =>
                if (let Some(expr) <- (node as Expr)) {
                    if (let Some(desugar) <- expr.desugarExpr) {
                        CheckInitInExpr(desugar)
                    } else {
                        CheckInitInExpr(expr)
                    }
                }
        }
        if (node.scopeName.contains(CHILD_SCOPE_SEPARATOR)) {
            ClearScopeStatus(node.scopeName)
        }
    }
}

public func CheckInitialization(
    ctx: ASTContext,
    diag: BasicDiagnosticEngine,
    root: Node,
    opts!: OptionGlobalOptions = OptionGlobalOptions()
): Unit {
    InitializationChecker(ctx, diag, opts: opts).Check(root)
}

public func SelfhostPortStatus_LegalityOfUsage_InitializationChecker(): Bool {
    return true
}
