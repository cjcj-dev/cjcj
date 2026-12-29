package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::utils.CJC_ABORT

public enum GlobalVarInitIssueKind {
    | USED_BEFORE_INITIALIZATION
    | INITIALIZATION_CYCLE
    | COMMON_STATIC_LET_INITIALIZED_IN_STATIC_INIT
}

private func GlobalVarInitIssueKindIndex(kind: GlobalVarInitIssueKind): Int64 {
    return match (kind) {
        case GlobalVarInitIssueKind.USED_BEFORE_INITIALIZATION => 0
        case GlobalVarInitIssueKind.INITIALIZATION_CYCLE => 1
        case GlobalVarInitIssueKind.COMMON_STATIC_LET_INITIALIZED_IN_STATIC_INIT => 2
    }
}

extend GlobalVarInitIssueKind <: Equatable<GlobalVarInitIssueKind> {
    public operator func ==(right: GlobalVarInitIssueKind): Bool {
        return GlobalVarInitIssueKindIndex(this) == GlobalVarInitIssueKindIndex(right)
    }

    public operator func !=(right: GlobalVarInitIssueKind): Bool {
        return !(this == right)
    }
}

public class GlobalVarInitializationIssue {
    public var kind: GlobalVarInitIssueKind
    public var refNode: Node
    public var refPos: Position
    public var refName: String
    public var user: Decl
    public var used: Decl
    public var message: String

    public init(kind: GlobalVarInitIssueKind, refNode: Node, refPos: Position, refName: String, user: Decl, used: Decl,
        message!: String = "") {
        this.kind = kind
        this.refNode = refNode
        this.refPos = refPos
        this.refName = refName
        this.user = user
        this.used = used
        this.message = message
    }
}

private enum DefColor {
    | WHITE
    | BLACK
    | GRAY
}

private func DefColorIndex(color: DefColor): Int64 {
    return match (color) {
        case DefColor.WHITE => 0
        case DefColor.BLACK => 1
        case DefColor.GRAY => 2
    }
}

extend DefColor <: Equatable<DefColor> {
    public operator func ==(right: DefColor): Bool {
        return DefColorIndex(this) == DefColorIndex(right)
    }

    public operator func !=(right: DefColor): Bool {
        return !(this == right)
    }
}

private class DefNode {
    public var variable: Decl
    public let usage: ArrayList<UseEdge> = ArrayList<UseEdge>()
    public var visitOrder: Int64 = -1
    public var color: DefColor = DefColor.WHITE

    public init(variable: Decl) {
        this.variable = variable
    }
}

private class UseEdge {
    public var refNode: Node
    public var refPos: Position
    public var refName: String
    public var node: DefNode

    public init(node: DefNode) {
        this.refNode = node.variable
        this.refPos = Position()
        this.refName = node.variable.identifier.Val()
        this.node = node
    }

    public init(refNode: Node, refPos: Position, refName: String, node: DefNode) {
        this.refNode = refNode
        this.refPos = refPos
        this.refName = refName
        this.node = node
    }
}

private func ContainsDecl(values: ArrayList<Decl>, decl: Decl): Bool {
    for (value in values) {
        if (SameDecl(value, decl)) {
            return true
        }
    }
    return false
}

private struct CmpNodeByPos <: Comparable<CmpNodeByPos> {
    private let node: Decl

    public init(node: Decl) {
        this.node = node
    }

    public func compare(right: CmpNodeByPos): Ordering {
        if (node.begin.fileID != right.node.begin.fileID) {
            return node.begin.fileID.compare(right.node.begin.fileID)
        }
        if (node.begin < right.node.begin) {
            return Ordering.LT
        }
        if (right.node.begin < node.begin) {
            return Ordering.GT
        }
        return node.objectId.compare(right.node.objectId)
    }
}

private func IsGlobalOrStaticOrConstVar(decl: Decl): Bool {
    if (decl.astKind != ASTKind.VAR_DECL && decl.astKind != ASTKind.VAR_WITH_PATTERN_DECL) {
        return false
    }
    return decl.TestAnyAttr(Attribute.GLOBAL, Attribute.STATIC) || decl.IsConst()
}

private func IsInSameFile(left: Node, right: Node): Bool {
    if (left.astKind == ASTKind.FILE || right.astKind == ASTKind.FILE) {
        return false
    }
    if (let Some(leftFile) <- left.curFile) {
        if (let Some(rightFile) <- right.curFile) {
            return leftFile.fileHash == rightFile.fileHash
        }
    }
    return false
}

/**
 * Only functions whose bodies are not available here can be ignored: imported ones and foreign (FFI) ones.
 * An `unsafe` function implemented in Cangjie is analyzed like any other function, since calling it during
 * the initialization may read uninitialized global variables as well.
 */
func CanIgnoreTarget(decl: Decl): Bool {
    return decl.TestAttr(Attribute.IMPORTED) || IsExternalForeign(decl)
}

/**
 * Whether `decl` is a local variable, i.e. neither a global/static variable nor a member variable.
 */
func IsLocalVar(decl: Decl): Bool {
    return decl.astKind == ASTKind.VAR_DECL && !decl.TestAnyAttr(Attribute.GLOBAL, Attribute.STATIC) &&
        decl.outerDecl.isNone()
}

/**
 * The lambda initializer of the local variable `refExpr` refers to, if any.
 */
func LocalVarLambdaInitializer(refExpr: RefExpr): Option<Expr> {
    if (let Some(target) <- refExpr.ref.target) {
        if (IsLocalVar(target)) {
            if (let Some(varDecl) <- (target as VarDecl)) {
                if (let Some(initExpr) <- varDecl.initializer) {
                    if (initExpr.astKind == ASTKind.LAMBDA_EXPR) {
                        return initExpr
                    }
                }
            }
        }
    }
    return None
}

private func GetTargetIfShouldCollect(expr: Expr): Option<Decl> {
    if (let Some(rawTarget) <- expr.GetTarget()) {
        let usedTarget = GetUsedMemberDecl(rawTarget, !expr.TestAttr(Attribute.LEFT_VALUE))
        if (usedTarget.astKind == ASTKind.FUNC_DECL) {
            return usedTarget
        }
    }
    return None
}

private class VarWithPatternDeclMap {
    private let cachedVPDs: ArrayList<VarWithPatternDecl> = ArrayList<VarWithPatternDecl>()
    private let outerVPDMap: ArrayList<(VarDecl, VarWithPatternDecl)> = ArrayList<(VarDecl, VarWithPatternDecl)>()

    private func ContainsVPD(vpd: VarWithPatternDecl): Bool {
        for (cached in cachedVPDs) {
            if (SameDecl(cached, vpd)) {
                return true
            }
        }
        return false
    }

    public func Add(vpd: VarWithPatternDecl): Unit {
        if (ContainsVPD(vpd)) {
            return
        }
        let walker = Walker(vpd, visitPre: { node: Node =>
            if (let Some(varDecl) <- (node as VarDecl)) {
                outerVPDMap.add((varDecl, vpd))
                return VisitAction.SKIP_CHILDREN
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        cachedVPDs.add(vpd)
    }

    public func GetOuterVPD(vd: VarDecl): Option<VarWithPatternDecl> {
        for (entry in outerVPDMap) {
            if (SameDecl(entry[0], vd)) {
                return entry[1]
            }
        }
        return None
    }
}

private class DefUseGraph {
    public let nodes: TreeMap<CmpNodeByPos, DefNode> = TreeMap<CmpNodeByPos, DefNode>()
    private let vpdMap: VarWithPatternDeclMap = VarWithPatternDeclMap()

    public func RegisterPatternDecl(decl: Decl): Unit {
        if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
            if (IsGlobalOrStaticOrConstVar(vpd)) {
                vpdMap.Add(vpd)
            }
        }
    }

    public func RegisterPatterns(decl: Decl): Unit {
        RegisterPatternDecl(decl)
        if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL) {
            for (member in decl.GetMemberDeclPtrs()) {
                RegisterPatternDecl(member)
            }
        }
    }

    public func GetOrBuildNode(decl: Decl): DefNode {
        var owner = decl
        if (let Some(vpd) <- (decl as VarWithPatternDecl)) {
            vpdMap.Add(vpd)
        } else if (let Some(varDecl) <- (decl as VarDecl)) {
            if (let Some(outer) <- vpdMap.GetOuterVPD(varDecl)) {
                owner = outer
            }
        }
        let key = CmpNodeByPos(owner)
        if (let Some(node) <- nodes.get(key)) {
            return node
        }
        let newNode = DefNode(owner)
        nodes[key] = newNode
        return newNode
    }

    public func AddEdge(user: Decl, used: VarDeclAbstract, refExpr: Expr): Unit {
        let userNode = GetOrBuildNode(user)
        let usedNode = GetOrBuildNode(used)
        var refPos = refExpr.begin
        var refName = used.identifier.Val()
        if (let Some(refNode) <- (refExpr as RefExpr)) {
            refPos = refNode.begin
            refName = refNode.ref.identifier.Val()
        } else if (let Some(member) <- (refExpr as MemberAccess)) {
            refPos = member.field.Begin()
            refName = member.field.Val()
        } else {
            CJC_ABORT()
        }
        userNode.usage.add(UseEdge(refExpr, refPos, refName, usedNode))
    }

    public func AddEdge(user: Decl, used: VarDeclAbstract): Unit {
        let userNode = GetOrBuildNode(user)
        let usedNode = GetOrBuildNode(used)
        userNode.usage.add(UseEdge(usedNode))
    }
}

public class GlobalVarInitializationChecker {
    private let graph: DefUseGraph = DefUseGraph()
    private let typeManager: TypeManager
    private let members = HashMap<String, ArrayList<FuncDecl>>()
    private let overrides = HashMap<FuncDecl, ArrayList<FuncDecl>>()
    private let issues: ArrayList<GlobalVarInitializationIssue> = ArrayList<GlobalVarInitializationIssue>()
    private var currentNode: Option<DefNode> = None
    private var visitOrder: Int64 = 0

    public init(typeManager!: TypeManager = TypeManager()) {
        this.typeManager = typeManager
    }

    public func Analyze(pkg: Package): ArrayList<GlobalVarInitializationIssue> {
        DoCollect(pkg)
        DoCheck(pkg)
        return issues
    }

    private func DoCollect(pkg: Package): Unit {
        // Register all global and static pattern declarations (e.g. `let (a, b) = ...`) first, so that a
        // variable bound by a pattern is mapped to its pattern declaration even when it is used before the
        // pattern declaration is visited.
        for (file in pkg.files) {
            for (decl in file.decls) {
                graph.RegisterPatterns(decl)
                if (decl is ClassDecl || decl is StructDecl || decl is EnumDecl || decl is ExtendDecl) {
                    WorkForMembersOfDecl(decl, { member =>
                        if (let Some(fn) <- (member as FuncDecl) &&
                            !fn.TestAnyAttr(Attribute.STATIC, Attribute.ABSTRACT, Attribute.CONSTRUCTOR)) {
                            let name = fn.identifier.Val()
                            if (!members.contains(name)) { members[name] = ArrayList<FuncDecl>() }
                            members[name].add(fn)
                        }
                    })
                }
            }
        }
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (IsGlobalOrStaticOrConstVar(decl)) {
                    CollectForVar(decl)
                } else if (let Some(classDecl) <- (decl as ClassDecl)) {
                    CollectForStaticVar(classDecl.GetMemberDeclPtrs())
                } else if (let Some(structDecl) <- (decl as StructDecl)) {
                    CollectForStaticVar(structDecl.GetMemberDeclPtrs())
                }
            }
        }
    }

    private func CollectForStaticVar(members: ArrayList<Decl>): Unit {
        let uninitStaticVars = ArrayList<Decl>()
        var staticInit: Option<FuncDecl> = None
        for (member in members) {
            if (IsGlobalOrStaticOrConstVar(member)) {
                CollectForVar(member)
                if (let Some(varDecl) <- (member as VarDecl)) {
                    if (let None <- varDecl.initializer) {
                        uninitStaticVars.add(varDecl)
                    }
                }
            } else if (let Some(funcDecl) <- (member as FuncDecl)) {
                if (IsStaticInitializer(funcDecl)) {
                    staticInit = funcDecl
                }
            }
        }
        if (let Some(initFunc) <- staticInit) {
            CollectForStaticInit(initFunc, uninitStaticVars)
        }
    }

    private func CollectForVar(decl: Decl): Unit {
        if (let Some(varDecl) <- (decl as VarDeclAbstract)) {
            let builtNode = graph.GetOrBuildNode(varDecl)
            currentNode = builtNode
            builtNode.visitOrder = visitOrder
            visitOrder++
            CollectVarUsageBFS(varDecl)
        }
    }

    private func CollectForStaticInitImpl(node: Node, staticInit: FuncDecl, staticVars: ArrayList<Decl>,
        visited: ArrayList<Decl>): Unit {
        let walker = Walker(node, visitPre: { current: Node =>
            if (let Some(expr) <- (current as Expr)) {
                if (let Some(desugar) <- expr.desugarExpr) {
                    CollectForStaticInitImpl(desugar, staticInit, staticVars, visited)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(assign) <- (current as AssignExpr)) {
                if (let Some(left) <- assign.leftValue) {
                    if (let Some(target) <- left.GetTarget()) {
                        if (let Some(varTarget) <- (target as VarDecl)) {
                            if (ContainsDecl(staticVars, varTarget) && !ContainsDecl(visited, varTarget)) {
                                varTarget.EnableAttr(Attribute.INITIALIZED)
                                if (!varTarget.isVar && varTarget.TestAttr(Attribute.COMMON) &&
                                    varTarget.TestAttr(Attribute.STATIC)) {
                                    issues.add(GlobalVarInitializationIssue(
                                        GlobalVarInitIssueKind.COMMON_STATIC_LET_INITIALIZED_IN_STATIC_INIT,
                                        assign,
                                        assign.begin,
                                        varTarget.identifier.Val(),
                                        staticInit,
                                        varTarget,
                                        message: "common static let cannot be initialized in static init"
                                    ))
                                }
                                let staticNode = graph.GetOrBuildNode(varTarget)
                                currentNode = staticNode
                                staticNode.visitOrder = visitOrder
                                visitOrder++
                                if (let Some(right) <- assign.rightExpr) {
                                    CollectVarUsageBFS(right)
                                }
                                visited.add(varTarget)
                                return VisitAction.SKIP_CHILDREN
                            }
                        }
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    private func CollectForStaticInit(staticInit: FuncDecl, staticVars: ArrayList<Decl>): Unit {
        let visited = ArrayList<Decl>()
        if (let Some(body) <- staticInit.funcBody) {
            CollectForStaticInitImpl(body, staticInit, staticVars, visited)
        }
        let initNode = graph.GetOrBuildNode(staticInit)
        currentNode = initNode
        initNode.visitOrder = visitOrder
        visitOrder++
        CollectVarUsageBFS(staticInit)
    }

    private func CollectVarUsageBFS(root: Node): Unit {
        let worklist = ArrayList<Node>()
        let visited = HashSet<Node>()
        worklist.add(root)
        var cursor: Int64 = 0
        while (cursor < worklist.size) {
            let current = worklist[cursor]
            cursor++
            if (!visited.add(current)) {
                continue
            }
            CollectVarUsageBFSImpl(current, worklist)
        }
    }

    private func ResolveMemberOwnerDecl(decl: Decl): Decl {
        if (decl is ExtendDecl) {
            return Ty.GetDeclPtrOfTy(decl.GetTy()) ?? decl
        }
        return decl
    }

    private func ExactReceiverTypeDecl(receiverExpr: Option<Expr>): Option<Decl> {
        let base = receiverExpr ?? (return None)
        if (let Some(ce) <- (base as CallExpr) &&
            (ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION)) {
            return Ty.GetDeclPtrOfTy(ce.GetTy())
        }
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(base.GetTy())) {
            if (decl is StructDecl || decl is EnumDecl) {
                return Some(decl)
            }
            if (decl is ClassDecl && !decl.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT, Attribute.SEALED)) {
                return Some(decl)
            }
        }
        return None
    }

    private func CollectTargets(expr: Expr, worklist: ArrayList<Node>): Unit {
        let target = GetTargetIfShouldCollect(expr) ?? (return)
        worklist.add(target)
        if (!IsVirtualMember(target) || target.TestAttr(Attribute.STATIC)) { return }
        var receiverExpr: Option<Expr> = None
        if (let Some(member) <- (expr as MemberAccess) && let Some(base) <- member.baseExpr) {
            let unwrapped = UnwrapParenExpr(base)
            if (let Some(receiver) <- (unwrapped as RefExpr) && receiver.isSuper) {
                return
            }
            receiverExpr = Some(unwrapped)
        }
        let fn = (target as FuncDecl) ?? (return)
        let owner = fn.outerDecl ?? (return)
        let candidates = members.get(fn.identifier.Val()) ?? (return)
        if (!overrides.contains(fn)) {
            let matches = ArrayList<FuncDecl>()
            let resolver = OverrideFunctionResolver(typeManager)
            for (candidate in candidates) {
                if (SameDecl(candidate, fn)) { continue }
                let child = candidate.outerDecl ?? continue
                let ty = child.GetTy() ?? continue
                let childOwner = ResolveMemberOwnerDecl(child)
                // The type manager includes interfaces introduced by extensions of
                // any superclass or concrete type. Check the owner before comparing overloads.
                if (!SameDecl(childOwner, owner) && typeManager.AnySuperTy(ty, { parent =>
                    Ty.GetDeclPtrOfTy(Some(parent)).map({ decl => SameDecl(decl, owner) }) ?? false
                }) && resolver.IsImplementationFunc(candidate, fn)) {
                    matches.add(candidate)
                }
            }
            overrides[fn] = matches
        }
        let exactReceiverDecl = ExactReceiverTypeDecl(receiverExpr)
        for (implementation in overrides[fn]) {
            if (let Some(exactDecl) <- exactReceiverDecl) {
                if (let Some(implOuter) <- implementation.outerDecl) {
                    if (!SameDecl(ResolveMemberOwnerDecl(implOuter), exactDecl)) {
                        continue
                    }
                }
            }
            worklist.add(implementation)
        }
    }

    private func CollectVarUsageBFSImpl(root: Node, worklist: ArrayList<Node>): Unit {
        let walker = Walker(root, visitPre: { node: Node =>
            if (let Some(expr) <- (node as Expr)) {
                if (let Some(desugar) <- expr.desugarExpr) {
                    CollectVarUsageBFSImpl(desugar, worklist)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if (let Some(funcDecl) <- (node as FuncDecl)) {
                if (CanIgnoreTarget(funcDecl)) {
                    return VisitAction.SKIP_CHILDREN
                }
                if (let Some(outer) <- funcDecl.outerDecl) {
                    if (IsInstanceConstructor(funcDecl)) {
                        for (member in GetDefaultInitVariables(outer)) {
                            worklist.add(member)
                        }
                    }
                }
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(varDecl) <- (node as VarDecl)) {
                if (let Some(initExpr) <- varDecl.initializer) {
                    if (initExpr.astKind != ASTKind.LAMBDA_EXPR) {
                        worklist.add(initExpr)
                    }
                }
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(vpd) <- (node as VarWithPatternDecl)) {
                if (let Some(initExpr) <- vpd.initializer) {
                    worklist.add(initExpr)
                }
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(assign) <- (node as AssignExpr)) {
                if (let Some(right) <- assign.rightExpr) {
                    if (right.astKind != ASTKind.LAMBDA_EXPR) {
                        worklist.add(right)
                    }
                }
                if (let Some(left) <- assign.leftValue) {
                    CollectTargets(left, worklist)
                }
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(member) <- (node as MemberAccess)) {
                CollectTargets(member, worklist)
                CollectInMemberAccessExpr(member)
                // A package-qualified global can escape through a read, just like a field.
                if (let Some(variable) <- member.target.flatMap({ d => d as VarDecl }) &&
                    let Some(initExpr) <- variable.initializer && initExpr.astKind == ASTKind.LAMBDA_EXPR) {
                    worklist.add(initExpr)
                }
                return VisitAction.WALK_CHILDREN
            }
            if (let Some(refExpr) <- (node as RefExpr)) {
                CollectInRefExpr(refExpr)
                CollectTargets(refExpr, worklist)
                // If referring a local variable initialized by a lambda, collect the lambda. The lambda is
                // analyzed where the variable is referred, since it may be called right away or escape the
                // function and be called later.
                if (let Some(lambda) <- LocalVarLambdaInitializer(refExpr)) {
                    worklist.add(lambda)
                }
                return VisitAction.SKIP_CHILDREN
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
    }

    private func GetDefaultInitVariables(outer: Decl): ArrayList<VarDecl> {
        let result = ArrayList<VarDecl>()
        for (member in outer.GetMemberDeclPtrs()) {
            if (let Some(varDecl) <- (member as VarDecl)) {
                if (!varDecl.TestAttr(Attribute.STATIC)) {
                    result.add(varDecl)
                }
            }
        }
        return result
    }

    private func CurrentVariable(): Option<Decl> {
        if (let Some(node) <- currentNode) {
            return node.variable
        }
        return None
    }

    private func CollectInRefExpr(refExpr: RefExpr): Unit {
        if (refExpr.isThis) {
            return
        }
        if (let Some(target) <- refExpr.ref.target) {
            if (target.astKind == ASTKind.GENERIC_PARAM_DECL ||
                target.TestAnyAttr(Attribute.IMPORTED, Attribute.ENUM_CONSTRUCTOR) || IsExternalForeign(target)) {
                return
            }
            if (IsGlobalOrStaticOrConstVar(target)) {
                if (let Some(varTarget) <- (target as VarDeclAbstract)) {
                    if (let Some(user) <- CurrentVariable()) {
                        graph.AddEdge(user, varTarget, refExpr)
                    }
                }
            }
        }
    }

    private func CollectInMemberAccessExpr(member: MemberAccess): Unit {
        if (let Some(target) <- member.target) {
            if (IsGlobalOrStaticOrConstVar(target)) {
                if (let Some(varTarget) <- (target as VarDeclAbstract)) {
                    if (let Some(user) <- CurrentVariable()) {
                        graph.AddEdge(user, varTarget, member)
                    }
                }
            }
        }
    }

    private func DoCheck(pkg: Package): Unit {
        if (!CheckInSameFile()) {
            return
        }
        CheckCrossFile(pkg)
    }

    private func CheckInSameFile(): Bool {
        var result = true
        for ((_, node) in graph.nodes) {
            if (!CheckVarUsageForDefNode(node)) {
                result = false
            }
        }
        return result
    }

    private func CheckVarUsageForDefNode(node: DefNode): Bool {
        for (usage in node.usage) {
            let usedNode = usage.node
            if (!IsInSameFile(node.variable, usedNode.variable)) {
                continue
            }
            if (usedNode.visitOrder >= node.visitOrder) {
                issues.add(GlobalVarInitializationIssue(
                    GlobalVarInitIssueKind.USED_BEFORE_INITIALIZATION,
                    usage.refNode,
                    usage.refPos,
                    usage.refName,
                    node.variable,
                    usedNode.variable
                ))
                return false
            }
        }
        return true
    }

    private func CheckCrossFile(pkg: Package): Unit {
        for (file in pkg.files) {
            AddInitializationOrderEdge(file)
        }
        CheckByToposort()
    }

    private func AddInitializationOrderEdge(file: File): Unit {
        var previous: Option<VarDecl> = None
        for (decl in file.decls) {
            if (let Some(varDecl) <- (decl as VarDecl)) {
                if (let Some(prevDecl) <- previous) {
                    graph.AddEdge(varDecl, prevDecl)
                }
                previous = varDecl
            }
        }
    }

    private func CheckByToposort(): Unit {
        for ((_, node) in graph.nodes) {
            if (node.color == DefColor.WHITE) {
                if (!ToposortDFS(node)) {
                    return
                }
            }
        }
    }

    private func ToposortDFS(node: DefNode): Bool {
        if (node.color == DefColor.BLACK) {
            return true
        }
        if (node.color == DefColor.GRAY) {
            return false
        }
        node.color = DefColor.GRAY
        for (usage in node.usage) {
            if (!ToposortDFS(usage.node)) {
                if (usage.node.color == DefColor.GRAY) {
                    issues.add(GlobalVarInitializationIssue(
                        GlobalVarInitIssueKind.INITIALIZATION_CYCLE,
                        usage.refNode,
                        usage.refPos,
                        usage.refName,
                        node.variable,
                        usage.node.variable
                    ))
                }
                node.color = DefColor.BLACK
                return false
            }
        }
        node.color = DefColor.BLACK
        return true
    }
}

public func CheckGlobalVarInitialization(pkg: Package, typeManager!: TypeManager = TypeManager()):
    ArrayList<GlobalVarInitializationIssue> {
    return GlobalVarInitializationChecker(typeManager: typeManager).Analyze(pkg)
}

public func SelfhostPortStatus_LegalityOfUsage_GlobalVarChecker(): Bool {
    return true
}
