package cjcj::sema.TypeCheckExpr

import std.collection.{ArrayList, HashSet}
import cjcj::ast.*
import cjcj::basic.{DEFAULT_POSITION, DiagKindRefactor, DiagnosticEngine, MakeRange}
import cjcj::basic.Range as BasicRange
import cjcj::sema.*

public enum PostTypeCheckInvariantKind <: Equatable<PostTypeCheckInvariantKind> {
    | DUPLICATE_SYNTHESIZED_MEMBER
    | SLOTLESS_PROPERTY_ACCESSOR
    | UNTYPED_SYNTHETIC_EXPR

    private func tag(): Int64 {
        return match (this) {
            case PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER => 0
            case PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR => 1
            case PostTypeCheckInvariantKind.UNTYPED_SYNTHETIC_EXPR => 2
        }
    }

    public operator func ==(other: PostTypeCheckInvariantKind): Bool {
        return tag() == other.tag()
    }

    public operator func !=(other: PostTypeCheckInvariantKind): Bool {
        return tag() != other.tag()
    }

    public func Name(): String {
        return match (this) {
            case PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER => "DUPLICATE_SYNTHESIZED_MEMBER"
            case PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR => "SLOTLESS_PROPERTY_ACCESSOR"
            case PostTypeCheckInvariantKind.UNTYPED_SYNTHETIC_EXPR => "UNTYPED_SYNTHETIC_EXPR"
        }
    }
}

public class PostTypeCheckInvariantFinding {
    public let kind: PostTypeCheckInvariantKind
    public let node: Node
    public let range: BasicRange
    public let message: String

    public init(kind: PostTypeCheckInvariantKind, node: Node, range: BasicRange, message: String) {
        this.kind = kind
        this.node = node
        this.range = range
        this.message = message
    }
}

private func hasNonZeroSpan(node: Node): Bool {
    return !node.begin.IsZero() && (node.begin.fileID != node.end.fileID || !node.end.IsZero())
}

private func isSkippedSubtreeAttr(node: Node): Bool {
    return node.TestAnyAttr(Attribute.IMPORTED, Attribute.FROM_COMMON_PART, Attribute.INCRE_COMPILE) ||
        node.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)
}

private func isIgnoredSubtreeKind(kind: ASTKind): Bool {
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

private func isUntypedSyntheticAllowedExprKind(kind: ASTKind): Bool {
    return match (kind) {
        case ASTKind.RETURN_EXPR | ASTKind.LET_PATTERN_DESTRUCTOR => true
        case _ => false
    }
}

private func hasUnresolvedInvariantTypeVars(tyOpt: Option<Ty>): Bool {
    if (let Some(ty) <- tyOpt) {
        return ty.HasIdealTy() || ty.HasQuestTy()
    }
    return true
}

private func matchesDeclOrGenericOrigin(expected: Decl, actual: Decl): Bool {
    if (SameDecl(expected, actual)) {
        return true
    }
    if (let Some(actualOrigin) <- actual.genericDecl) {
        if (SameDecl(expected, actualOrigin)) {
            return true
        }
    }
    if (let Some(expectedOrigin) <- expected.genericDecl) {
        if (SameDecl(expectedOrigin, actual)) {
            return true
        }
        if (let Some(actualOrigin) <- actual.genericDecl) {
            if (SameDecl(expectedOrigin, actualOrigin)) {
                return true
            }
        }
    }
    return false
}

private func ownsMemberByIdentity(members: ArrayList<Decl>, needle: Decl): Bool {
    for (member in members) {
        if (matchesDeclOrGenericOrigin(member, needle)) {
            return true
        }
    }
    return false
}

private func formatDeclSummary(decl: Decl): String {
    let kindStr = DeclKindToString(decl)
    let rawName = if (let Some(pd) <- (decl as FuncDecl).flatMap({ fd => fd.propDecl })) {
        let acc = if ((decl as FuncDecl).getOrThrow().isGetter) { "get" } else { "set" }
        "${pd.identifier.Val()}.${acc}"
    } else if (decl.identifier.Val().isEmpty()) {
        "<anonymous>"
    } else {
        decl.identifier.Val()
    }
    if (let Some(outer) <- decl.outerDecl) {
        if (!outer.identifier.Val().isEmpty()) {
            return "${kindStr} '${outer.identifier.Val()}.${rawName}'"
        }
    }
    return "${kindStr} '${rawName}'"
}

private class PostTypeCheckInvariantCollector {
    private let typeManager: TypeManager
    public let findings = ArrayList<PostTypeCheckInvariantFinding>()
    private let validRangeNodes = ArrayList<Node>()
    private let declStack = ArrayList<Decl>()
    private let reportedKeys = HashSet<String>()
    private var checkedBodyDepth: Int64 = 0

    public init(typeManager: TypeManager) {
        this.typeManager = typeManager
    }

    private func diagnosticRangeFor(node: Node): BasicRange {
        if (!node.begin.IsZero()) {
            let endPos = if (!node.end.IsZero() && node.begin.fileID == node.end.fileID && node.begin < node.end) {
                node.end
            } else {
                node.begin + 1
            }
            return MakeRange(node.begin, endPos)
        }
        if (!validRangeNodes.isEmpty()) {
            let last = validRangeNodes[validRangeNodes.size - 1]
            return MakeRange(last.begin, last.begin + 1)
        }
        return MakeRange(DEFAULT_POSITION, DEFAULT_POSITION)
    }

    private func record(kind: PostTypeCheckInvariantKind, node: Node, message: String): Unit {
        let key = "${kind.Name()}:${node.objectId}:${message}"
        if (!reportedKeys.add(key)) {
            return
        }
        findings.add(PostTypeCheckInvariantFinding(kind, node, diagnosticRangeFor(node), message))
    }

    private func enclosingContextLabel(): String {
        if (declStack.isEmpty()) {
            return "package scope"
        }
        return formatDeclSummary(declStack[declStack.size - 1])
    }

    private func isSynthesizedFunc(fd: FuncDecl): Bool {
        return fd.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.IMPLICIT_ADD) ||
            fd.isGetter || fd.isSetter || fd.propDecl.isSome()
    }

    private func sameSynthesizedOverloadIdentity(left: FuncDecl, right: FuncDecl): Bool {
        let name = left.identifier.Val()
        if (name.isEmpty() || name != right.identifier.Val()) {
            return false
        }
        if (left.TestAttr(Attribute.STATIC) != right.TestAttr(Attribute.STATIC) ||
            left.TestAttr(Attribute.CONSTRUCTOR) != right.TestAttr(Attribute.CONSTRUCTOR) ||
            left.IsFinalizer() != right.IsFinalizer() ||
            left.isGetter != right.isGetter ||
            left.isSetter != right.isSetter ||
            left.propDecl.isSome() != right.propDecl.isSome()) {
            return false
        }
        if (GetReceiverMode(left) != GetReceiverMode(right)) {
            return false
        }
        let leftPropName = left.propDecl?.identifier.Val() ?? ""
        let rightPropName = right.propDecl?.identifier.Val() ?? ""
        if (leftPropName != rightPropName) {
            return false
        }
        let leftGenArity = left.funcBody?.generic?.typeParameters.size ?? 0
        let rightGenArity = right.funcBody?.generic?.typeParameters.size ?? 0
        if (leftGenArity != rightGenArity) {
            return false
        }
        let leftTy = left.GetTy().flatMap({ t: Ty => t as FuncTy }) ?? return false
        let rightTy = right.GetTy().flatMap({ t: Ty => t as FuncTy }) ?? return false
        if (leftTy.paramTys.size != rightTy.paramTys.size) {
            return false
        }
        var idx: Int64 = 0
        while (idx < leftTy.paramTys.size) {
            if (LocalParameterMode(left, idx) != LocalParameterMode(right, idx)) {
                return false
            }
            let p1 = typeManager.SubstituteTypeAliasInTy(leftTy.paramTys[idx])
            let p2 = typeManager.SubstituteTypeAliasInTy(rightTy.paramTys[idx])
            if (!SameTy(p1, p2)) {
                return false
            }
            idx++
        }
        return true
    }

    private func checkClassLikeMembers(cld: ClassLikeDecl): Unit {
        if (cld.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            return
        }
        let ownerKind = if (cld.astKind == ASTKind.INTERFACE_DECL) { "interface" } else { "class" }
        let ownerName = if (cld.identifier.Val().isEmpty()) { "<anonymous>" } else { cld.identifier.Val() }
        let seenProps = HashSet<String>()
        let seenFuncNodes = HashSet<Int64>()
        let activeFuncs = ArrayList<FuncDecl>()

        for (member in cld.GetMemberDecls()) {
            if (isSkippedSubtreeAttr(member)) {
                continue
            }
            if (let Some(pd) <- (member as PropDecl)) {
                let propName = pd.identifier.Val()
                if (!propName.isEmpty()) {
                    let propModeKey = if (pd.TestAttr(Attribute.STATIC)) { 0u8 } else { PropertyMode(pd).WireValue() }
                    let propKey = "${pd.TestAttr(Attribute.STATIC)}:${propModeKey}:${propName}"
                    if (!seenProps.add(propKey)) {
                        record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, pd,
                            "duplicate property '${propName}' in ${ownerKind} '${ownerName}'")
                    }
                }
                if (pd.getters.size > 1) {
                    record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, pd,
                        "duplicate synthesized getter on property '${propName}' in ${ownerKind} '${ownerName}' (${pd.getters.size} getters)")
                }
                if (pd.setters.size > 1) {
                    record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, pd,
                        "duplicate synthesized setter on property '${propName}' in ${ownerKind} '${ownerName}' (${pd.setters.size} setters)")
                }
                for (getter in pd.getters) {
                    if (isSkippedSubtreeAttr(getter)) { continue }
                    let propLinkOk = if (let Some(linkedProp) <- getter.propDecl) { SameDecl(linkedProp, pd) } else { false }
                    let ownerLinkOk = if (let Some(linkedOwner) <- getter.outerDecl) { SameDecl(linkedOwner, cld) } else { false }
                    if (!getter.isGetter || !propLinkOk || !ownerLinkOk) {
                        record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, pd,
                            "getter of property '${propName}' in ${ownerKind} '${ownerName}' has inconsistent property or owner link")
                    }
                    if (!seenFuncNodes.add(getter.objectId)) {
                        record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, getter,
                            "duplicate getter node on property '${propName}' in ${ownerKind} '${ownerName}'")
                    } else {
                        activeFuncs.add(getter)
                    }
                }
                for (setter in pd.setters) {
                    if (isSkippedSubtreeAttr(setter)) { continue }
                    let propLinkOk = if (let Some(linkedProp) <- setter.propDecl) { SameDecl(linkedProp, pd) } else { false }
                    let ownerLinkOk = if (let Some(linkedOwner) <- setter.outerDecl) { SameDecl(linkedOwner, cld) } else { false }
                    if (!setter.isSetter || !propLinkOk || !ownerLinkOk) {
                        record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, pd,
                            "setter of property '${propName}' in ${ownerKind} '${ownerName}' has inconsistent property or owner link")
                    }
                    if (!seenFuncNodes.add(setter.objectId)) {
                        record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, setter,
                            "duplicate setter node on property '${propName}' in ${ownerKind} '${ownerName}'")
                    } else {
                        activeFuncs.add(setter)
                    }
                }
            } else if (let Some(fd) <- (member as FuncDecl)) {
                if (!seenFuncNodes.add(fd.objectId)) {
                    record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, fd,
                        "duplicate member function node '${fd.identifier.Val()}' in ${ownerKind} '${ownerName}'")
                } else {
                    activeFuncs.add(fd)
                }
            }
        }

        var i: Int64 = 0
        while (i < activeFuncs.size) {
            let current = activeFuncs[i]
            var j: Int64 = 0
            while (j < i) {
                let previous = activeFuncs[j]
                if ((isSynthesizedFunc(current) || isSynthesizedFunc(previous)) &&
                    sameSynthesizedOverloadIdentity(current, previous)) {
                    let label = if (let Some(pd) <- current.propDecl) {
                        let acc = if (current.isGetter) { "getter" } else { "setter" }
                        "${acc} of property '${pd.identifier.Val()}'"
                    } else {
                        "method '${current.identifier.Val()}'"
                    }
                    record(PostTypeCheckInvariantKind.DUPLICATE_SYNTHESIZED_MEMBER, current,
                        "duplicate synthesized ${label} in ${ownerKind} '${ownerName}' without distinct overload")
                    break
                }
                j++
            }
            i++
        }
    }

    private func verifyResolvedInterfaceAccessor(expr: Expr, target: Decl): Unit {
        if (target.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
            return
        }
        if (let Some(fd) <- (target as FuncDecl)) {
            if (!fd.isGetter && !fd.isSetter && fd.propDecl.isNone()) {
                return
            }
            let pd = match (fd.propDecl) {
                case Some(p) => p
                case None =>
                    record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                        "resolved property accessor '${fd.identifier.Val()}' in ${enclosingContextLabel()} has no owning PropDecl")
                    return
            }
            let ownerOpt: Option<Decl> = if (pd.outerDecl.isSome()) { pd.outerDecl } else { fd.outerDecl }
            if (let Some(iface) <- ownerOpt.flatMap({ d: Decl => d as InterfaceDecl })) {
                let ifaceName = iface.identifier.Val()
                let propName = pd.identifier.Val()
                let fdOwnerMatches = if (let Some(fdOwner) <- fd.outerDecl) {
                    matchesDeclOrGenericOrigin(iface, fdOwner)
                } else {
                    false
                }
                if (!fdOwnerMatches || !ownsMemberByIdentity(iface.GetMemberDecls(), pd)) {
                    record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                        "resolved interface property accessor '${propName}.${fd.identifier.Val()}' in ${enclosingContextLabel()} is not owned by interface '${ifaceName}'")
                    return
                }
                if (fd.isGetter) {
                    if (pd.getters.size != 1 || !matchesDeclOrGenericOrigin(pd.getters[0], fd)) {
                        record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                            "resolved getter for interface property '${ifaceName}.${propName}' in ${enclosingContextLabel()} has no unique vtable slot (${pd.getters.size} getters)")
                    }
                } else if (fd.isSetter) {
                    if (pd.setters.size != 1 || !matchesDeclOrGenericOrigin(pd.setters[0], fd)) {
                        record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                            "resolved setter for interface property '${ifaceName}.${propName}' in ${enclosingContextLabel()} has no unique vtable slot (${pd.setters.size} setters)")
                    }
                }
            }
        } else if (let Some(pd) <- (target as PropDecl)) {
            if (let Some(iface) <- pd.outerDecl.flatMap({ d => d as InterfaceDecl })) {
                let ifaceName = iface.identifier.Val()
                let propName = pd.identifier.Val()
                if (!ownsMemberByIdentity(iface.GetMemberDecls(), pd)) {
                    record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                        "resolved interface property '${ifaceName}.${propName}' in ${enclosingContextLabel()} is not owned by interface '${ifaceName}'")
                    return
                }
                if (!expr.TestAttr(Attribute.LEFT_VALUE) && pd.getters.size != 1) {
                    record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                        "interface property '${ifaceName}.${propName}' referenced in ${enclosingContextLabel()} does not have a single getter (${pd.getters.size} getters)")
                }
                if (expr.TestAttr(Attribute.LEFT_VALUE) && pd.isVar && pd.setters.size != 1) {
                    record(PostTypeCheckInvariantKind.SLOTLESS_PROPERTY_ACCESSOR, expr,
                        "mutable interface property '${ifaceName}.${propName}' assigned in ${enclosingContextLabel()} does not have a single setter (${pd.setters.size} setters)")
                }
            }
        }
    }

    private func isCheckedBodyRoot(node: Node): Bool {
        if (declStack.isEmpty()) {
            return false
        }
        let enclosing = declStack[declStack.size - 1]
        if (let Some(fd) <- (enclosing as FuncDecl)) {
            if ((let Some(fb) <- fd.funcBody) && (let Some(body) <- fb.body) && refEq(body, node)) {
                return true
            }
        } else if (let Some(md) <- (enclosing as MainDecl)) {
            if (md.desugarDecl.isNone() && (let Some(fb) <- md.funcBody) && (let Some(body) <- fb.body) && refEq(body, node)) {
                return true
            }
        } else if (let Some(vda) <- (enclosing as VarDeclAbstract)) {
            if ((let Some(initExpr) <- vda.initializer) && refEq(initExpr, node)) {
                return true
            }
        }
        return false
    }

    public func WalkPackage(pkg: Package): Unit {
        let walkerID = GetNextWalkerID()
        // Frame flags per visited node:
        // bit 0: pushed onto declStack
        // bit 1: entered a checkedBodyRoot
        // bit 2: check synthetic zero-pos Expr type on post-visit
        let frameFlags = ArrayList<UInt8>()
        let walkerBox = Box<Option<Walker>>(None)

        let walker = Walker(pkg, walkerID, visitPre: { node: Node =>
            if (hasNonZeroSpan(node)) {
                validRangeNodes.add(node)
            }
            var flags: UInt8 = 0u8
            if (isSkippedSubtreeAttr(node) || isIgnoredSubtreeKind(node.astKind) ||
                (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
                frameFlags.add(flags)
                return VisitAction.SKIP_CHILDREN
            }
            if (IsTypeNode(node)) {
                frameFlags.add(flags)
                return VisitAction.SKIP_CHILDREN
            }
            if ((let Some(target) <- node.GetTarget()) && target.astKind == ASTKind.PACKAGE_DECL) {
                frameFlags.add(flags)
                return VisitAction.SKIP_CHILDREN
            }

            if (let Some(decl) <- (node as Decl)) {
                declStack.add(decl)
                flags |= 1u8
                if (let Some(cld) <- (decl as ClassLikeDecl)) {
                    checkClassLikeMembers(cld)
                }
            }

            if (isCheckedBodyRoot(node)) {
                checkedBodyDepth++
                flags |= 2u8
            }

            if (let Some(expr) <- (node as Expr)) {
                if (expr.TestAttr(Attribute.UNREACHABLE)) {
                    frameFlags.add(flags)
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(desugar) <- expr.desugarExpr) {
                    frameFlags.add(flags)
                    let _ = walkerBox.value.getOrThrow().WalkNode(desugar)
                    return VisitAction.SKIP_CHILDREN
                }
                if (expr is MemberAccess || expr is RefExpr) {
                    if (let Some(target) <- expr.GetTarget()) {
                        verifyResolvedInterfaceAccessor(expr, target)
                    }
                } else if (let Some(callExpr) <- (expr as CallExpr)) {
                    if (let Some(resolved) <- callExpr.resolvedFunction) {
                        verifyResolvedInterfaceAccessor(callExpr, resolved)
                    }
                }
                if (checkedBodyDepth > 0 && expr.begin.IsZero() && !isUntypedSyntheticAllowedExprKind(expr.astKind)) {
                    flags |= 4u8
                }
            }

            frameFlags.add(flags)
            return VisitAction.WALK_CHILDREN
        }, visitPost: { node: Node =>
            var flags: UInt8 = 0u8
            if (!frameFlags.isEmpty()) {
                flags = frameFlags[frameFlags.size - 1]
                frameFlags.remove(at: frameFlags.size - 1)
            }
            if ((flags & 4u8) != 0u8) {
                let tyOpt = node.GetTy()
                if (!Ty.IsTyCorrect(tyOpt) || hasUnresolvedInvariantTypeVars(tyOpt)) {
                    record(PostTypeCheckInvariantKind.UNTYPED_SYNTHETIC_EXPR, node,
                        "untyped synthetic '${ASTKindName(node.astKind)}' (ty='${Ty.ToString(tyOpt)}') in ${enclosingContextLabel()}")
                }
            }
            if ((flags & 2u8) != 0u8) {
                checkedBodyDepth--
            }
            if ((flags & 1u8) != 0u8 && !declStack.isEmpty()) {
                declStack.remove(at: declStack.size - 1)
            }
            if (!validRangeNodes.isEmpty()) {
                let last = validRangeNodes[validRangeNodes.size - 1]
                if (refEq(last, node)) {
                    validRangeNodes.remove(at: validRangeNodes.size - 1)
                }
            }
            return VisitAction.WALK_CHILDREN
        })
        walkerBox.value = Some(walker)
        let _ = walker.Walk()
    }
}

public func CollectPostTypeCheckInvariants(pkg: Package, typeManager: TypeManager): ArrayList<PostTypeCheckInvariantFinding> {
    let collector = PostTypeCheckInvariantCollector(typeManager)
    collector.WalkPackage(pkg)
    return collector.findings
}

public func CheckPostTypeCheckInvariants(pkg: Package, diag: DiagnosticEngine, typeManager: TypeManager,
    phase!: String = "post-typecheck"): Bool {
    let _ = phase
    if (diag.GetErrorCount() != 0u64) {
        return true
    }
    let findings = CollectPostTypeCheckInvariants(pkg, typeManager)
    for (finding in findings) {
        let builder = DiagnoseRefactor(
            diag, DiagKindRefactor.sema_invalid_node_after_check, finding.node,
            finding.range, finding.message)
        builder.AddNote("please report this to Cangjie team and include the project")
        builder.Emit()
    }
    return findings.isEmpty()
}
