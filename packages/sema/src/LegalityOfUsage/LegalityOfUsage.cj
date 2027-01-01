package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*
import cjcj::ast.Ptr
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.Diagnostic as BasicDiagnostic
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.MakeRange as BasicMakeRange
import cjcj::option.{BackendType, IsUnsafeBackend}
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*
import cjcj::sema.FFI.*
import cjcj::utils.{ProfileRecorder, TaskQueue, TaskResult}
import std.sync.AtomicInt64

private class BoolBox {
    public var value: Bool
    public init(value: Bool) {
        this.value = value
    }
}

public class LegalityOfUsageResult {
    public let globalVarInitializationIssues: ArrayList<GlobalVarInitializationIssue> =
        ArrayList<GlobalVarInitializationIssue>()
    public let subscriptLegalityIssues: ArrayList<SubscriptLegalityIssue> = ArrayList<SubscriptLegalityIssue>()
    public let staticMemberGenericIssues: ArrayList<StaticMemberGenericIssue> =
        ArrayList<StaticMemberGenericIssue>()

    public init() {}
}

public enum StaticMemberGenericIssueKind {
    | USES_OUTER_GENERIC_TYPE
    | CALLS_GENERIC_STATIC_MEMBER
}

public class StaticMemberGenericIssue {
    public var kind: StaticMemberGenericIssueKind
    public var member: Decl
    public var node: Node
    public var target: Option<Decl>
    public let genericTys: ArrayList<Ty> = ArrayList<Ty>()
    public var message: String

    public init(kind: StaticMemberGenericIssueKind, member: Decl, node: Node, target!: Option<Decl> = None,
        genericTys!: ArrayList<Ty> = ArrayList<Ty>(), message!: String = "") {
        this.kind = kind
        this.member = member
        this.node = node
        this.target = target
        for (genericTy in genericTys) {
            this.genericTys.add(genericTy)
        }
        this.message = message
    }
}

public enum SubscriptLegalityIssueKind {
    | VARRAY_INDEX_OUT_OF_BOUNDS
}

public class SubscriptLegalityIssue {
    public var kind: SubscriptLegalityIssueKind
    public var node: SubscriptExpr
    public var indexExpr: Expr
    public var indexValue: String
    public var varraySize: Int64
    public var message: String

    public init(kind: SubscriptLegalityIssueKind, node: SubscriptExpr, indexExpr: Expr, indexValue: String,
        varraySize: Int64, message!: String = "") {
        this.kind = kind
        this.node = node
        this.indexExpr = indexExpr
        this.indexValue = indexValue
        this.varraySize = varraySize
        this.message = message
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

private func ContainsCapturedRef(values: ArrayList<NameReferenceExpr>, refExpr: NameReferenceExpr): Bool {
    for (value in values) {
        if (refEq(value, refExpr)) {
            return true
        }
    }
    return false
}

private func AddUniqueTy(values: ArrayList<Ty>, ty: Ty): Unit {
    for (value in values) {
        if (SameTy(value, ty)) {
            return
        }
    }
    values.add(ty)
}

private func FirstOuterGenericTy(ty: Ty, outerGenericTys: ArrayList<Ty>): ArrayList<Ty> {
    let matched = ArrayList<Ty>()
    for (usedTy in ty.GetGenericTyArgs()) {
        for (outerTy in outerGenericTys) {
            if (SameTy(usedTy, outerTy)) {
                matched.add(usedTy)
                return matched
            }
        }
    }
    return matched
}

private func CollectOuterGenericTys(decl: Decl): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    if (let Some(generic) <- decl.GetGeneric()) {
        for (param in generic.typeParameters) {
            if (let Some(paramTy) <- param.GetTy()) {
                if (Ty.IsTyCorrect(paramTy)) {
                    AddUniqueTy(out, paramTy)
                }
            }
        }
    }
    return out
}

private func StaticGenericIssueMessage(genericTys: ArrayList<Ty>): String {
    if (genericTys.isEmpty()) {
        return "static member cannot depend on generic parameter"
    }
    return "static member cannot depend on generic parameter '" + genericTys[0].String() + "'"
}

private func IsRefExprOrRefType(node: Node): Bool {
    if (let Some(_) <- (node as RefExpr)) {
        return true
    }
    if (let Some(_) <- (node as RefType)) {
        return true
    }
    return false
}

private func HasCapture(kind: CaptureKind): Bool {
    return match (kind) {
        case CaptureKind.NO_CAPTURE => false
        case _ => true
    }
}

public func HasCallExpr(body: Node): Bool {
    let found = BoolBox(false)
    let walker = Walker(body, visitPre: { node: Node =>
        if (node.astKind == ASTKind.CALL_EXPR) {
            found.value = true
            return VisitAction.STOP_NOW
        }
        VisitAction.WALK_CHILDREN
    })
    walker.Walk()
    return found.value
}

public func CollectMutableVars(body: Node): ArrayList<Decl> {
    let result = ArrayList<Decl>()
    let walker = Walker(body, visitPre: { node: Node =>
        if (let Some(varDecl) <- (node as VarDecl)) {
            if (varDecl.isVar && !ContainsDecl(result, varDecl)) {
                result.add(varDecl)
            }
        }
        VisitAction.WALK_CHILDREN
    })
    walker.Walk()
    return result
}

private func GetCapturedTargetFuncBody(callExpr: CallExpr): Option<FuncBody> {
    if (let Some(base) <- callExpr.baseFunc) {
        if (let Some(refExpr) <- (base as RefExpr)) {
            if (let Some(target) <- refExpr.ref.target) {
                if (let Some(funcDecl) <- (target as FuncDecl)) {
                    if (let Some(body) <- funcDecl.funcBody) {
                        if (HasCapture(body.captureKind)) {
                            return body
                        }
                    }
                }
            }
        } else if (let Some(lambda) <- (base as LambdaExpr)) {
            if (let Some(body) <- lambda.funcBody) {
                if (HasCapture(body.captureKind)) {
                    return body
                }
            }
        }
    }
    return None
}

public func SetFuncBodyCaptureKind(fb: FuncBody): Unit {
    if (let Some(body) <- fb.body) {
        let mutableVars: Array<Option<ArrayList<Decl>>> = [None]
        let walker = Walker(body, visitPre: { node: Node =>
            if (let Some(callExpr) <- (node as CallExpr)) {
                if (let Some(targetBody) <- GetCapturedTargetFuncBody(callExpr)) {
                    let vars = if (let Some(existing) <- mutableVars[0]) {
                        existing
                    } else {
                        let collected = CollectMutableVars(body)
                        mutableVars[0] = Some(collected)
                        collected
                    }
                    for (captured in targetBody.capturedVars) {
                        if (let Some(target) <- captured.GetTarget()) {
                            if (!ContainsDecl(vars, target) && !ContainsCapturedRef(fb.capturedVars, captured)) {
                                fb.capturedVars.add(captured)
                            }
                        }
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walker.Walk()
        if (!fb.capturedVars.isEmpty() && let CaptureKind.NO_CAPTURE <- fb.captureKind) {
            fb.captureKind = CaptureKind.TRANSITIVE_CAPTURE
        }
    }
}

private func AppendGlobalIssues(dst: ArrayList<GlobalVarInitializationIssue>,
    src: ArrayList<GlobalVarInitializationIssue>): Unit {
    for (issue in src) {
        dst.add(issue)
    }
}

private func AppendStaticMemberGenericIssues(dst: ArrayList<StaticMemberGenericIssue>,
    src: ArrayList<StaticMemberGenericIssue>): Unit {
    for (issue in src) {
        dst.add(issue)
    }
}

private func AppendSubscriptIssues(dst: ArrayList<SubscriptLegalityIssue>,
    src: ArrayList<SubscriptLegalityIssue>): Unit {
    for (issue in src) {
        dst.add(issue)
    }
}

private func MaybeAddStaticMemberGenericIssue(member: Decl, node: Node, outerGenericTys: ArrayList<Ty>,
    out: ArrayList<StaticMemberGenericIssue>): Bool {
    if (!IsRefExprOrRefType(node)) {
        return false
    }
    if (let Some(nodeTy) <- node.GetTy()) {
        if (nodeTy.HasGeneric() && !node.begin.IsZero()) {
            let matched = FirstOuterGenericTy(nodeTy, outerGenericTys)
            out.add(StaticMemberGenericIssue(
                StaticMemberGenericIssueKind.USES_OUTER_GENERIC_TYPE,
                member,
                node,
                genericTys: matched,
                message: StaticGenericIssueMessage(matched)
            ))
            return true
        }
    }
    if (let Some(target) <- node.GetTarget()) {
        if (target.IsFuncOrProp() && target.TestAttr(Attribute.STATIC)) {
            if (let Some(outerDecl) <- target.outerDecl) {
                if (let Some(outerTy) <- outerDecl.GetTy()) {
                    if (outerTy.HasGeneric()) {
                        let targetGenericTys = outerTy.GetGenericTyArgs()
                        out.add(StaticMemberGenericIssue(
                            StaticMemberGenericIssueKind.CALLS_GENERIC_STATIC_MEMBER,
                            member,
                            node,
                            target: target,
                            genericTys: targetGenericTys,
                            message: StaticGenericIssueMessage(targetGenericTys)
                        ))
                        return true
                    }
                }
            }
        }
    }
    return false
}

private func CheckStaticMemberWithGeneric(member: Decl, outerGenericTys: ArrayList<Ty>,
    out: ArrayList<StaticMemberGenericIssue>): Unit {
    if (!member.TestAttr(Attribute.STATIC) || outerGenericTys.isEmpty()) {
        return
    }
    if (member.astKind != ASTKind.VAR_DECL && member.astKind != ASTKind.PROP_DECL && !IsStaticInitializer(member)) {
        return
    }
    let walker = Walker(member, localVisits: true, visitPre: { node: Node =>
        if (MaybeAddStaticMemberGenericIssue(member, node, outerGenericTys, out)) {
            return VisitAction.SKIP_CHILDREN
        }
        VisitAction.WALK_CHILDREN
    })
    walker.Walk()
}

private func CheckStaticMembersInGenericDecl(decl: Decl, out: ArrayList<StaticMemberGenericIssue>): Unit {
    let outerGenericTys = CollectOuterGenericTys(decl)
    if (outerGenericTys.isEmpty()) {
        return
    }
    for (member in decl.GetMemberDecls()) {
        CheckStaticMemberWithGeneric(member, outerGenericTys, out)
    }
}

// Results, including diagnostics, are private to each read-only checker until the ordered join.
func RunLegalityChecks<T, Root>(roots: ArrayList<Root>, threadNum: Int64,
    check: (Root, ArrayList<T>) -> Unit, replay: (T) -> Unit): Unit {
    let run = { root: Root =>
        let emissions = ArrayList<T>()
        var failure: Option<Exception> = None
        try { check(root, emissions) } catch (e: Exception) { failure = Some(e) }
        (emissions, failure)
    }
    let replayResult = { result: (ArrayList<T>, Option<Exception>) =>
        let (emissions, failure) = result
        for (emission in emissions) { replay(emission) }
        if (let Some(e) <- failure) { throw e }
    }
    if (threadNum <= 1 || roots.size <= 1) {
        for (root in roots) { replayResult(run(root)) }
        return
    }
    let queue = TaskQueue(threadNum)
    let results = ArrayList<TaskResult<(ArrayList<T>, Option<Exception>)>>()
    for (root in roots) {
        results.add(queue.AddTask<(ArrayList<T>, Option<Exception>)>({ => run(root) }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (result in results) {
        replayResult(result.get())
    }
}

public func CheckStaticMembersWithGeneric(pkg: Package, threadNum!: Int64 = 1): ArrayList<StaticMemberGenericIssue> {
    let roots = ArrayList<Node>()
    for (file in pkg.files) {
        for (decl in file.decls) { roots.add(decl) }
        for (decl in file.exportedInternalDecls) { roots.add(decl) }
    }
    let out = ArrayList<StaticMemberGenericIssue>()
    RunLegalityChecks<StaticMemberGenericIssue, Node>(roots, threadNum, { node, issues =>
        CheckStaticMembersInGenericDecl((node as Decl).getOrThrow(), issues)
    }, { issue => out.add(issue) })
    return out
}

private func CheckVArraySubscript(se: SubscriptExpr, out: ArrayList<SubscriptLegalityIssue>): Unit {
    if (let None <- se.baseExpr) {
        return
    }
    let base = se.baseExpr.getOrThrow()
    if (!Ty.IsTyCorrect(base.GetTy())) {
        return
    }
    if (let None <- (base.GetTy().getOrThrow() as VArrayTy)) {
        return
    }
    let varrayTy = (base.GetTy().getOrThrow() as VArrayTy).getOrThrow()
    if (se.indexExprs.isEmpty()) {
        return
    }
    let indexExpr = se.indexExprs[0]
    if (!indexExpr.isConst) {
        return
    }
    let index = indexExpr.constNumValue.asInt
    if (index.IsOutOfRange()) {
        return
    }
    if (index.Uint64() < UInt64(varrayTy.size)) {
        return
    }
    if (!se.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    let detail = if (index.IsNegativeNum()) {
        "'VArray' index can not be negative"
    } else {
        "'VArray' index " + index.GetValue() + " is past the end of 'VArray' (which contains " +
            "${varrayTy.size}" + " elements)"
    }
    out.add(SubscriptLegalityIssue(
        SubscriptLegalityIssueKind.VARRAY_INDEX_OUT_OF_BOUNDS,
        se,
        indexExpr,
        index.GetValue(),
        varrayTy.size,
        message: detail
    ))
}

public func CheckSubscriptLegality(root: Node): ArrayList<SubscriptLegalityIssue> {
    let out = ArrayList<SubscriptLegalityIssue>()
    CheckSubscriptLegality(root, out)
    return out
}

private func CheckSubscriptLegality(root: Node, out: ArrayList<SubscriptLegalityIssue>): Unit {
    let walker = Walker(root, localVisits: true, visitPost: { node: Node =>
        if (let Some(subscript) <- (node as SubscriptExpr)) {
            CheckVArraySubscript(subscript, out)
        }
        VisitAction.WALK_CHILDREN
    })
    walker.Walk()
}

private func CheckPackageSubscripts(pkg: Package, threadNum: Int64): ArrayList<SubscriptLegalityIssue> {
    if (threadNum <= 1) { return CheckSubscriptLegality(pkg) }
    let roots = ArrayList<Node>()
    // Derive the frontier from the real walker, including instantiated and source-imported
    // declarations and file metadata, rather than assuming only file.decls are consumers.
    let collector = Walker(pkg, localVisits: true, visitPre: { node: Node =>
        if (node.astKind == ASTKind.PACKAGE || node.astKind == ASTKind.FILE) {
            return VisitAction.WALK_CHILDREN
        }
        roots.add(node)
        VisitAction.SKIP_CHILDREN
    })
    collector.Walk()
    let seen = HashSet<Int64>()
    let ordered = ArrayList<SubscriptLegalityIssue>()
    RunLegalityChecks<SubscriptLegalityIssue, Node>(roots, threadNum, { node, issues =>
        CheckSubscriptLegality(node, issues)
    }, { issue =>
        // A desugared node may be reachable from two declaration roots. The original package
        // walker visits it once; retain its first result in the same traversal order.
        if (seen.add(issue.node.objectId)) { ordered.add(issue) }
    })
    return ordered
}

// Generate type mapping for src is an override or implement of target.
// C++ truth: TypeCheckUtil.cpp:267 GenerateTypeMappingBetweenFuncs.
private func GenerateTypeMappingBetweenFuncs(typeManager: TypeManager, src: FuncDecl, target: FuncDecl): MultiTypeSubst {
    var typeMapping = MultiTypeSubst()
    if (let Some(outer) <- src.outerDecl) {
        if (Ty.IsTyCorrect(outer.GetTy())) {
            typeMapping = typeManager.GenerateStructDeclTypeMapping(outer)
        }
    }
    if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
        MergeTypeSubstToMultiTypeSubst(typeMapping, typeManager.GenerateGenericMappingFromGeneric(target, src))
    }
    return typeMapping
}

// C++ truth: TypeChecker.cpp:1905 TypeChecker::TypeCheckerImpl::GetImplementedTargetIfExist.
private func GetImplementedTargetIfExist(ctx: ASTContext, typeManager: TypeManager, interfaceTy: Ty, target: Decl,
    typeMapping: MultiTypeSubst): Option<Decl> {
    let _ = ctx
    let targetTy = target.GetTy() ?? TypeManager.GetInvalidTy()
    let targetInstanceTy = typeManager.GetBestInstantiatedTy(targetTy, typeMapping)
    let interfaceDecl = Ty.GetDeclPtrOfTy(Some(interfaceTy))
    let members = FieldLookup(typeManager, interfaceDecl, target.identifier.Val())
    for (member in members) {
        var isSameSignature = false
        if (member.IsFunc() && target.IsFunc()) {
            if (!typeManager.PairIsOverrideOrImpl(member, target)) {
                continue
            }
            if (let Some(memberFuncTy) <- ((member.GetTy() ?? TypeManager.GetInvalidTy()) as FuncTy)) {
                if (let Some(targetFuncTy) <- (targetInstanceTy as FuncTy)) {
                    let mts = typeMapping.Clone()
                    let memberFuncDecl = (member as FuncDecl).getOrThrow()
                    let targetFuncDecl = (target as FuncDecl).getOrThrow()
                    let ts = GenerateTypeMappingBetweenFuncs(typeManager, memberFuncDecl, targetFuncDecl)
                    MergeMultiTypeSubsts(mts, ts)
                    let memberParamTys = ArrayList<Ty>()
                    let targetParamTys = ArrayList<Ty>()
                    for (memberParamTy in memberFuncTy.paramTys) {
                        memberParamTys.add(typeManager.GetBestInstantiatedTy(memberParamTy, mts))
                    }
                    for (targetParamTy in targetFuncTy.paramTys) {
                        targetParamTys.add(typeManager.GetBestInstantiatedTy(targetParamTy, mts))
                    }
                    isSameSignature = typeManager.IsFuncParameterTypesIdentical(memberParamTys, targetParamTys)
                }
            }
        } else if (member.astKind == ASTKind.PROP_DECL && target.astKind == ASTKind.PROP_DECL) {
            if (!typeManager.PairIsOverrideOrImpl(member, target)) {
                continue
            }
            if (let Some(memberTy) <- member.GetTy()) {
                let memberPtr: Ptr<Ty> = Ptr<Ty>(memberTy)
                let targetPtr: Ptr<Ty> = Ptr<Ty>(targetInstanceTy)
                isSameSignature = memberPtr == targetPtr
            }
        }
        if (isSameSignature && !member.TestAttr(Attribute.ABSTRACT)) {
            return member
        }
    }
    return None
}

// C++ truth: TypeChecker.cpp:1958 TypeChecker::TypeCheckerImpl::CheckInvokeTargetHasImpl.
private func CheckInvokeTargetHasImpl(ctx: ASTContext, typeManager: TypeManager, promotion: Promotion, interfaceTy: Ty,
    decl: Decl, typeMapping: MultiTypeSubst, traversedDecls: ArrayList<Decl>): (Bool, Option<RefExpr>) {
    let ret = ArrayList<(Bool, Option<RefExpr>)>()
    ret.add((false, None))
    let walker = Walker(decl, localVisits: true, visitPre: { node: Node =>
        if (node.astKind != ASTKind.REF_EXPR) {
            return VisitAction.WALK_CHILDREN
        }
        let refExpr = (node as RefExpr).getOrThrow()
        if (let Some(target) <- refExpr.GetTarget()) {
            if (target.TestAttr(Attribute.STATIC)) {
                if (let Some(outerDecl) <- target.outerDecl) {
                    if (!outerDecl.IsFunc()) {
                        if (ContainsDecl(traversedDecls, target)) {
                            return VisitAction.SKIP_CHILDREN
                        }
                        traversedDecls.add(target)
                        if (let Some(parentTy) <- refExpr.matchedParentTy) {
                            if (let Some(outerTy) <- outerDecl.GetTy()) {
                                MergeMultiTypeSubsts(typeMapping, promotion.GetPromoteTypeMapping(parentTy, outerTy))
                            }
                        }
                        if (let Some(newTarget) <- GetImplementedTargetIfExist(ctx, typeManager, interfaceTy, target,
                            typeMapping)) {
                            ret[0] = CheckInvokeTargetHasImpl(ctx, typeManager, promotion, interfaceTy, newTarget,
                                typeMapping, traversedDecls)
                            if (ret[0][0]) {
                                return VisitAction.STOP_NOW
                            }
                        } else {
                            ret[0] = (true, Some(refExpr))
                            return VisitAction.STOP_NOW
                        }
                    }
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    walker.Walk()
    return ret[0]
}

// C++ truth: LegalityOfUsage.cpp:297 TypeChecker::TypeCheckerImpl::CheckAllInvocationHasImpl.
private func CheckAllInvocationHasImpl(ctx: ASTContext, root: Node, diag: BasicDiagnosticEngine,
    typeManager: TypeManager): Unit {
    let _ = ctx
    let promotion = Promotion(typeManager)
    let walker = Walker(root, visitPre: { node: Node =>
        if (node.astKind != ASTKind.MEMBER_ACCESS) {
            return VisitAction.WALK_CHILDREN
        }
        let memberAccess = (node as MemberAccess).getOrThrow()
        if (let None <- memberAccess.GetTarget()) {
            return VisitAction.WALK_CHILDREN
        }
        let target = memberAccess.GetTarget().getOrThrow()
        if (let None <- memberAccess.baseExpr) {
            return VisitAction.WALK_CHILDREN
        }
        let baseExpr = memberAccess.baseExpr.getOrThrow()
        if (let None <- baseExpr.GetTy()) {
            return VisitAction.WALK_CHILDREN
        }
        let baseTy = baseExpr.GetTy().getOrThrow()
        let isInterfaceAccess = baseTy.IsInterface()
        let isStaticFuncOrProp = target.TestAttr(Attribute.STATIC) && target.IsFuncOrProp() &&
            target.outerDecl.isSome()
        if (isInterfaceAccess && isStaticFuncOrProp) {
            let traversedDecls = ArrayList<Decl>()
            let typeMapping = MultiTypeSubst()
            if (let Some(parentTy) <- memberAccess.matchedParentTy) {
                if (let Some(outerDecl) <- target.outerDecl) {
                    if (let Some(outerTy) <- outerDecl.GetTy()) {
                        MergeMultiTypeSubsts(typeMapping, promotion.GetPromoteTypeMapping(parentTy, outerTy))
                    }
                }
            }
            if (let Some(baseDecl) <- Ty.GetDeclPtrOfTy(Some(baseTy))) {
                if (let Some(baseDeclTy) <- baseDecl.GetTy()) {
                    MergeMultiTypeSubsts(typeMapping, promotion.GetPromoteTypeMapping(baseTy, baseDeclTy))
                }
            }
            let ret = CheckInvokeTargetHasImpl(ctx, typeManager, promotion, baseTy, target, typeMapping, traversedDecls)
            if (ret[0]) {
                if (let Some(refExpr) <- ret[1]) {
                    let retTarget = refExpr.GetTarget().getOrThrow()
                    let strType = if (retTarget.IsFunc()) { "function" } else { "property" }
                    let strNote = "indirect use of unimplemented " + strType + " reference here"
                    let builder = DiagnoseRefactor(diag,
                        BasicDiagKindRefactor.sema_interface_call_with_unimplemented_call,
                        memberAccess,
                        strType,
                        retTarget.identifier.Val())
                    builder.AddNote(BasicMakeRange(refExpr.begin, refExpr.end), strNote)
                    builder.Emit()
                    return VisitAction.SKIP_CHILDREN
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    })
    walker.Walk()
}

// Keep each pass at its original position relative to diagnostics and mutating passes.
private func ReplayLegalityDiagnostics(diag: BasicDiagnosticEngine, roots: ArrayList<Node>, threadNum: Int64,
    check: (Node, BasicDiagnosticEngine) -> Unit): Unit {
    RunLegalityChecks<Array<BasicDiagnostic>, Node>(roots, threadNum, { root, out =>
        let worker = diag.ForkForBody()
        try { check(root, worker) } finally { out.add(worker.TakeBodyEmissions()) }
    }, { batch =>
        for (diagnostic in batch) { diag.HandleDiagnostic(diagnostic) }
    })
}

private func CheckLocalTypeReferencesByFile(diag: BasicDiagnosticEngine, impl: TypeCheckerImpl, pkg: Package,
    threadNum: Int64): Unit {
    if (threadNum <= 1 || pkg.files.size <= 1) {
        CheckLocalTypeReferences(diag, impl, pkg)
        return
    }
    if (let Some(instance) <- impl.ci) {
        if (instance.globalOptions.enableLocalMode) { return }
    }
    let roots = ArrayList<Node>(pkg.files.size)
    for (file in pkg.files) { roots.add(file) }
    ReplayLegalityDiagnostics(diag, roots, threadNum, { root, worker =>
        let signatures = HashMap<Ptr<Ty>, Bool>()
        Walker(root, localVisits: true, visitPre: { node: Node =>
            if (node.astKind == ASTKind.REF_TYPE || node.astKind == ASTKind.QUALIFIED_TYPE) {
                if (let Some(ty) <- node.GetTy()) {
                    if (!ty.typeArgs.isEmpty() || ty.IsFunc()) {
                        let key = Ptr<Ty>(ty)
                        let local = if (let Some(value) <- signatures.get(key)) {
                            value
                        } else {
                            let value = HasLocalSignature(ty)
                            signatures[key] = value
                            value
                        }
                        if (local) {
                            DiagnoseRefactor(worker, BasicDiagKindRefactor.sema_local_api_disabled, node,
                                arguments: [node.ToString()]).Emit()
                            return VisitAction.SKIP_CHILDREN
                        }
                    }
                }
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    })
}

private func CheckUnsafeAndInoutByRoot(pkg: Package, diag: BasicDiagnosticEngine, backend: BackendType,
    threadNum: Int64): Unit {
    if (threadNum <= 1) {
        CheckLegalityOfUnsafeAndInout(pkg, diag, backendType: backend)
        return
    }
    // Take the package walker's immediate children in traversal order, including synthesized decls.
    let roots = ArrayList<Node>()
    Walker(pkg, localVisits: true, visitPre: { node: Node =>
        roots.add(node)
        return VisitAction.SKIP_CHILDREN
    }).WalkChildren(pkg)
    if (roots.size <= 1) {
        CheckLegalityOfUnsafeAndInout(pkg, diag, backendType: backend)
        return
    }
    // Bound task setup when the package owns many synthesized declarations.
    let batchSize = max(1, (roots.size - 1) / (threadNum * 4) + 1)
    let batches = ArrayList<ArrayList<Node>>()
    var start = 0
    while (start < roots.size) {
        let end = min(roots.size, start + batchSize)
        let batch = ArrayList<Node>(end - start)
        for (idx in start..end) { batch.add(roots[idx]) }
        batches.add(batch)
        start = end
    }
    let checkUnsafe = IsUnsafeBackend(backend)
    // The original walker visits a shared node once. Each checked node emits at most one diagnostic.
    let seen = HashSet<Int64>()
    RunLegalityChecks<(Int64, BasicDiagnostic), ArrayList<Node>>(batches, threadNum, { batch, out =>
        let worker = diag.ForkForBody()
        let walker = Walker(batch[0], localVisits: true, visitPre: { node: Node =>
            if (checkUnsafe && (let Some(call) <- (node as CallExpr))) {
                if (call.resolvedFunction.isSome() && !call.TestAttr(Attribute.UNSAFE)) {
                    CheckUnsafeInvoke(call, worker, backendType: backend)
                    for (diagnostic in worker.TakeBodyEmissions()) { out.add((node.objectId, diagnostic)) }
                }
            } else if ((let Some(arg) <- (node as FuncArg)) && arg.withInout) {
                if ((let Some(expr) <- arg.expr) && (expr.astKind == ASTKind.REF_EXPR ||
                    expr.astKind == ASTKind.MEMBER_ACCESS) && (let Some(ty) <- expr.GetTy()) &&
                    Ty.IsMetCType(ty) && IsZeroSizedTy(ty)) {
                    DiagnoseRefactor(worker, BasicDiagKindRefactor.sema_inout_modify_cstring_or_zerosized, arg,
                        arguments: ["zero-sized type"]).Emit()
                    for (diagnostic in worker.TakeBodyEmissions()) { out.add((node.objectId, diagnostic)) }
                }
            }
            return VisitAction.WALK_CHILDREN
        })
        for (root in batch) { walker.WalkNode(root) }
    }, { emission =>
        let (id, diagnostic) = emission
        if (seen.add(id)) { diag.HandleDiagnostic(diagnostic) }
    })
}

private func CheckAccessLevelByFile(pkg: Package, diag: BasicDiagnosticEngine, threadNum: Int64): Unit {
    if (threadNum <= 1 || pkg.files.size <= 1) {
        CheckAccessLevelValidity(pkg, diag)
        return
    }
    let roots = ArrayList<Node>(pkg.files.size)
    for (file in pkg.files) { roots.add(file) }
    ReplayLegalityDiagnostics(diag, roots, threadNum, { root, worker =>
        let file = (root as File).getOrThrow()
        for (decl in file.decls) {
            if (!decl.TestAttr(Attribute.PRIVATE) && !decl.TestAttr(Attribute.FROM_COMMON_PART)) {
                CheckNonPrivateDeclAccessLevelValidity(decl, worker)
            }
        }
    })
}

// These modes keep diagnostic state on the original engine, including range errors.
private func DiagnosticJobsForPass(diag: BasicDiagnosticEngine, jobs: Int64): Int64 {
    return if (diag.GetEnableDiagnose() && !diag.IsCheckRangeErrorCodeRatherICE()) { jobs } else { 1 }
}

private func RunByFileWithTypeManager(
    files: ArrayList<File>,
    diag: BasicDiagnosticEngine,
    typeManager: TypeManager,
    threadNum: Int64,
    check: (File, BasicDiagnosticEngine, TypeManager) -> Unit
): Unit {
    if (threadNum <= 1 || files.size <= 1 || !typeManager.CanForkForBody()) {
        for (file in files) { check(file, diag, typeManager) }
        return
    }
    let capped = if (threadNum > 16) { 16 } else { threadNum }
    let width = if (files.size < capped) { files.size } else { capped }
    let nextFile = AtomicInt64(0)
    let outputs = Array<Option<(Array<BasicDiagnostic>, (TypeManager) -> Unit, Option<Exception>)>>(
        files.size, repeat: None)
    let queue = TaskQueue(width)
    let results = ArrayList<TaskResult<Unit>>(width)
    for (ordinal in 0..width) {
        results.add(queue.AddTask<Unit>({ =>
            let workerTm = typeManager.ForkForBodyLight(UInt64(ordinal))
            try {
                while (true) {
                    let index = nextFile.fetchAdd(1)
                    if (index >= files.size) { break }
                    let workerDiag = diag.ForkForBody()
                    var failure: Option<Exception> = None
                    try {
                        check(files[index], workerDiag, workerTm)
                    } catch (e: Exception) {
                        failure = Some(e)
                    }
                    outputs[index] = Some((workerDiag.TakeBodyEmissions(), workerTm.TakeBodyUsage(), failure))
                    workerTm.TrimWorkerCachesIfLarge()
                }
            } finally {
                workerTm.ReleaseWorkerCaches()
            }
        }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (result in results) { result.get() }
    for (entry in outputs) {
        if (let Some((batch, typeUsage, failure)) <- entry) {
            typeUsage(typeManager)
            for (diagnostic in batch) { diag.HandleDiagnostic(diagnostic) }
            if (let Some(e) <- failure) { throw e }
        }
    }
}

// Duplicate interface checks use declaration identities and substitutions local to
// each checker. Keep the package memo across files when running sequentially.
public func CheckDupInterfacesByFile(impl: TypeCheckerImpl, pkg: Package, jobs: Int64): Unit {
    try (recorder = ProfileRecorder("Post TypeCheck", "CheckInstDupSuperInterfacesEntry")) {
        if (jobs <= 1 || pkg.files.size <= 1 || !impl.typeManager.CanForkForBody() || impl.diag.isNone()) {
            impl.CheckInstDupSuperInterfacesEntry(pkg)
            return
        }
        RunByFileWithTypeManager(pkg.files, impl.diag.getOrThrow(), impl.typeManager, jobs,
            { file, diag, tm =>
                TypeCheckerImpl(typeManager: tm, diag: Some(diag), importManager: impl.importManager)
                    .CheckInstDupSuperInterfacesEntry(file)
            })
    }
}

public func CheckLegalityOfUsage(
    ctx: ASTContext,
    pkg: Package,
    diag: BasicDiagnosticEngine,
    typeManager: TypeManager,
    impl: TypeCheckerImpl,
    checkInheritance: (Package) -> Unit,
    checkClosures: (ASTContext, Node) -> Unit,
    opts!: OptionGlobalOptions = OptionGlobalOptions()
): LegalityOfUsageResult {
    let result = LegalityOfUsageResult()
    let threadNum = if (opts.codegenDebugMode) { 1 } else { Int64(opts.GetJobs()) }
    CheckLocalTypeReferencesByFile(diag, impl, pkg, DiagnosticJobsForPass(diag, threadNum))
    // Reference legality desugars C-function lambdas and updates the checking stack.
    TypeCheckReferenceCheckLegalityOfReference(diag, typeManager, impl, ctx, pkg)
    CheckCFuncLambdaExternalGenerics(ctx, typeManager, diag, pkg)
    CheckFinalVariadicEnumArguments(pkg, diag)
    AppendStaticMemberGenericIssues(result.staticMemberGenericIssues, CheckStaticMembersWithGeneric(pkg, threadNum: threadNum))
    EmitLegalityOfUsage(diag, result)
    result.staticMemberGenericIssues.clear()
    // Deprecation override checks populate isolated worker subtype caches when run in parallel.
    RunByFileWithTypeManager(pkg.files, diag, typeManager, DiagnosticJobsForPass(diag, threadNum), { file, workerDiag, workerTm =>
        TypeCheckReferenceCheckUsageOfDeprecated(workerDiag, workerTm, file,
            context: ctx, checkSafety: IsUnsafeBackend(opts.backend))
    })
    // Initialization publishes AST attributes used by subsequent checks.
    CheckInitialization(ctx, diag, pkg, opts: opts)
    AppendGlobalIssues(result.globalVarInitializationIssues, CheckGlobalVarInitialization(pkg, typeManager: typeManager))
    EmitLegalityOfUsage(diag, result)
    result.globalVarInitializationIssues.clear()
    CheckUnsafeAndInoutByRoot(pkg, diag, opts.backend, DiagnosticJobsForPass(diag, threadNum))
    // C++ src/Sema/LegalityOfUsage/LegalityOfUsage.cpp:90-93.
    try (recorder = ProfileRecorder("Legality stages", "Inheritance")) {
        checkInheritance(pkg)
    }
    checkClosures(ctx, pkg)
    CheckAccessLevelByFile(pkg, diag, DiagnosticJobsForPass(diag, threadNum))
    // Invocation checks perform type instantiation and field lookup through isolated worker TypeManagers.
    RunByFileWithTypeManager(pkg.files, diag, typeManager, DiagnosticJobsForPass(diag, threadNum), { file, workerDiag, workerTm =>
        CheckAllInvocationHasImpl(ctx, file, workerDiag, workerTm)
    })
    AppendSubscriptIssues(result.subscriptLegalityIssues, CheckPackageSubscripts(pkg, threadNum))
    return result
}
