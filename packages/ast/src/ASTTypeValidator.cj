package cjcj::ast

import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::basic.Range as BasicRange
import std.collection.*

public class ASTTypeValidator {
    public var failed: Bool = false
    public var firstInvalid: Option<Node> = None
    public let messages: ArrayList<String> = ArrayList<String>()
    private var walkerID: UInt32 = 0u32
    private let validRangeNodes: ArrayList<Node> = ArrayList<Node>()
    private let checkStatus: ArrayList<Bool> = ArrayList<Bool>()
    private var diagEngine: Option<DiagnosticEngine> = None

    public init() {}

    public func Validate(pkg: Package): Bool {
        diagEngine = None
        return validateImpl(pkg)
    }

    public func Validate(diag: DiagnosticEngine, pkg: Package): Bool {
        diagEngine = diag
        return validateImpl(pkg)
    }

    private func validateImpl(pkg: Package): Bool {
        failed = false
        firstInvalid = None
        messages.clear()
        validRangeNodes.clear()
        checkStatus.clear()
        walkerID = GetNextWalkerID()
        let walker = Walker(pkg, walkerID, visitPre: { node: Node => PreVisitor(node) },
            visitPost: { node: Node => PostVisitor(node) })
        walker.Walk()
        return !failed
    }

    private static func hasNonZeroRange(node: Node): Bool {
        return !node.begin.IsZero() && (node.begin.fileID != node.end.fileID || !node.end.IsZero())
    }

    public func PreVisitor(node: Node): VisitAction {
        if (hasNonZeroRange(node)) {
            validRangeNodes.add(node)
        }
        var strategy = getNodeValidatingStrategy(node)
        var action = strategy[0]
        var needCheck = strategy[1]
        if (let Some(expr) <- (node as Expr)) {
            if (let Some(desugar) <- expr.desugarExpr) {
                let desugarAction = Walker(desugar, walkerID, visitPre: { child: Node => PreVisitor(child) },
                    visitPost: { child: Node => PostVisitor(child) }).Walk()
                if (desugarAction.isStopNow()) {
                    return VisitAction.STOP_NOW
                }
                action = VisitAction.SKIP_CHILDREN
            }
        }
        if (action.isSkipChildren()) {
            needCheck = false
        }
        checkStatus.add(needCheck)
        return if (IsTypeNode(node)) { VisitAction.SKIP_CHILDREN } else { action }
    }

    public func PostVisitor(node: Node): VisitAction {
        var needCheck = false
        if (!checkStatus.isEmpty()) {
            needCheck = checkStatus[checkStatus.size - 1]
            checkStatus.remove(at: checkStatus.size - 1)
        }
        if (!needCheck) {
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(message) <- validateNode(node)) {
            markInvalid(node)
            emitInvalidNodeDiagnostic(node, message)
            return VisitAction.STOP_NOW
        }
        popValidRangeIfCurrent(node)
        return VisitAction.WALK_CHILDREN
    }

    private func markInvalid(node: Node): Unit {
        failed = true
        if (let None <- firstInvalid) {
            firstInvalid = node
        }
    }

    private func getNodeValidatingStrategy(node: Node): (VisitAction, Bool) {
        var action = VisitAction.WALK_CHILDREN
        var needCheck = true
        if (node.TestAttr(Attribute.GENERIC) || isIgnoreKind(node.astKind) ||
            (node.astKind != ASTKind.PACKAGE && node.TestAttr(Attribute.INCRE_COMPILE)) ||
            node.TestAttr(Attribute.FROM_COMMON_PART) ||
            (node.TestAttr(Attribute.COMMON) && node.TestAttr(Attribute.IMPORTED)) ||
            (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
            action = VisitAction.SKIP_CHILDREN
        } else if (isNoneTyKind(node.astKind)) {
            needCheck = false
        } else if (IsTypeNode(node)) {
            if (let Some(ty) <- node.GetTy()) {
                if (ty.IsGeneric()) {
                    action = VisitAction.SKIP_CHILDREN
                }
            }
        } else if (let Some(target) <- node.GetTarget()) {
            if (target.astKind == ASTKind.PACKAGE_DECL) {
                action = VisitAction.SKIP_CHILDREN
            }
        }
        return (action, needCheck)
    }

    private func validateNode(node: Node): Option<String> {
        let curTarget = node.GetTarget()
        if (let Some(target) <- curTarget) {
            if (!isIgnoredTargetNode(node) && !isIgnoreKind(target.astKind) && !Ty.IsTyCorrect(target.GetTy())) {
                let message = "invalid target type from ${ASTKindName(node.astKind)} to ${ASTKindName(target.astKind)}"
                messages.add(message)
                return Some(message)
            }
        }
        if (!Ty.IsTyCorrect(node.GetTy()) || hasUnresolvedTypeVars(node.GetTy())) {
            let message = "invalid sema type on ${ASTKindName(node.astKind)} at ${node.begin.ToString()}"
            messages.add(message)
            return Some(message)
        }
        if (let Some(body) <- (node as FuncBody)) {
            var parent: Option<Decl> = None
            if (let Some(classLike) <- body.parentClassLike) {
                parent = classLike
            } else if (let Some(structDecl) <- body.parentStruct) {
                parent = structDecl
            } else if (let Some(enumDecl) <- body.parentEnum) {
                parent = enumDecl
            }
            if (let Some(parentDecl) <- parent) {
                if (!Ty.IsTyCorrect(parentDecl.GetTy())) {
                    let message = "invalid owner type for function body at ${body.begin.ToString()}"
                    messages.add(message)
                    return Some(message)
                }
            }
        }
        return None
    }

    private func hasUnresolvedTypeVars(ty: Option<Ty>): Bool {
        if (let Some(value) <- ty) {
            return value.HasIdealTy() || value.HasQuestTy()
        }
        return true
    }

    private func currentValidRange(): BasicRange {
        if (!validRangeNodes.isEmpty()) {
            let last = validRangeNodes[validRangeNodes.size - 1]
            return MakeRange(last.begin, last.end)
        }
        return MakeRange(DEFAULT_POSITION, DEFAULT_POSITION)
    }

    private func popValidRangeIfCurrent(node: Node): Unit {
        if (validRangeNodes.isEmpty()) {
            return
        }
        let last = validRangeNodes[validRangeNodes.size - 1]
        if (last.astKind == node.astKind && last.begin == node.begin && last.end == node.end) {
            validRangeNodes.remove(at: validRangeNodes.size - 1)
        }
    }

    private func invalidNodeDiagnosticRange(node: Node): BasicRange {
        if (!node.begin.IsZero()) {
            return MakeRange(node.begin, node.begin + 1)
        }
        // Desugared nodes may not carry source positions. Point at the beginning
        // of the closest user-written construct instead of its closing token.
        let fallback = currentValidRange()
        return if (fallback.HasZero()) { fallback } else { MakeRange(fallback.begin, fallback.begin + 1) }
    }

    private func emitInvalidNodeDiagnostic(node: Node, message: String): Unit {
        if (let Some(diag) <- diagEngine) {
            let builder = DiagnoseRefactor(
                diag, DiagKindRefactor.sema_invalid_node_after_check, node,
                invalidNodeDiagnosticRange(node), message)
            builder.AddNote("please report this to Cangjie team and include the project")
            builder.Emit()
        }
    }

    private func isIgnoredTargetNode(node: Node): Bool {
        if (IsTypeNode(node)) { return true }
        return match (node.astKind) {
            case ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR | ASTKind.MACRO_EXPAND_PARAM => true
            case _ => false
        }
    }

    private func isIgnoreKind(kind: ASTKind): Bool {
        // Features are package metadata, not typed expressions/declarations.
        // The reference semantic walker omits File.feature altogether; our
        // general walker retains it for structural/serialization consumers.
        return match (kind) {
            case ASTKind.GENERIC_PARAM_DECL | ASTKind.GENERIC_CONSTRAINT |
                ASTKind.PRIMARY_CTOR_DECL | ASTKind.TYPE_ALIAS_DECL |
                ASTKind.BUILTIN_DECL | ASTKind.MODIFIER | ASTKind.ANNOTATION |
                ASTKind.PACKAGE_SPEC | ASTKind.IMPORT_SPEC | ASTKind.FEATURES_DIRECTIVE |
                ASTKind.WILDCARD_PATTERN | ASTKind.GENERIC |
                ASTKind.MACRO_EXPAND_DECL | ASTKind.MACRO_EXPAND_EXPR |
                ASTKind.MACRO_EXPAND_PARAM => true
            case _ => false
        }
    }

    private func isNoneTyKind(kind: ASTKind): Bool {
        return match (kind) {
            case ASTKind.PACKAGE | ASTKind.FILE | ASTKind.PRIMARY_CTOR_DECL |
                ASTKind.MACRO_DECL | ASTKind.MAIN_DECL |
                ASTKind.CLASS_BODY | ASTKind.INTERFACE_BODY |
                ASTKind.STRUCT_BODY | ASTKind.DUMMY_BODY |
                ASTKind.RETURN_EXPR | ASTKind.LET_PATTERN_DESTRUCTOR |
                ASTKind.FUNC_PARAM_LIST => true
            case _ => false
        }
    }
}

public func ValidateUsedNodes(pkg: Package): Bool {
    return ASTTypeValidator().Validate(pkg)
}

public func ValidateUsedNodes(diagEngine: DiagnosticEngine, pkg: Package): Unit {
    ASTTypeValidator().Validate(diagEngine, pkg)
}
