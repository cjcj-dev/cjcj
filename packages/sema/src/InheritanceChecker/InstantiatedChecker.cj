package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::utils.{TaskQueue, TaskResult}
import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor}
import cjcj::sema.*

public class InstantiationTriggerInfo {
    public var node: Node
    public var decl: Decl
    public let instTys: ArrayList<Ty> = ArrayList<Ty>()

    public init(node: Node, decl: Decl, instTys: ArrayList<Ty>) {
        this.node = node
        this.decl = decl
        for (ty in instTys) {
            this.instTys.add(ty)
        }
    }
}

class InstantiatedMemberDiagnosticPair {
    let parentDecl: Decl
    let childDecl: Decl

    init(parentDecl: Decl, childDecl: Decl) {
        this.parentDecl = parentDecl
        this.childDecl = childDecl
    }
}

// Extension visibility is file-scoped; never replay one file's conflicts in a sibling file.
public class DeclTySeqKey <: Hashable & Equatable<DeclTySeqKey> {
    public let decl: Decl
    public let tys: Array<Ty>

    let fileId: Int64

    public init(decl: Decl, tys: Array<Ty>, file!: Option<File> = None) {
        this.decl = decl
        this.tys = tys
        fileId = file?.objectId ?? 0
    }

    public operator func ==(right: DeclTySeqKey): Bool {
        if (decl.objectId != right.decl.objectId || tys.size != right.tys.size || fileId != right.fileId) {
            return false
        }
        for (idx in 0..tys.size) {
            if (tys[idx].objectId != right.tys[idx].objectId) {
                return false
            }
        }
        return true
    }

    public operator func !=(right: DeclTySeqKey): Bool {
        return !(this == right)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        var out = decl.objectId.hashCode() ^ fileId
        for (ty in tys) {
            out = out * 131 + ty.objectId.hashCode()
        }
        return out
    }
}

private func GetReferenceTyAndTarget(node: Node): (Option<Ty>, Option<Decl>) {
    var target = GetRealTarget(node.GetTarget())
    var baseTy = node.GetTy()
    if (let Some(realTarget) <- target) {
        if (IsClassOrEnumConstructor(realTarget)) {
            target = realTarget.outerDecl
            if (let Some(nodeTy) <- node.GetTy()) {
                if (let Some(funcTy) <- (nodeTy as FuncTy)) {
                    baseTy = Some(funcTy.retTy)
                }
            }
        }
    }
    return (baseTy, target)
}

private func HasExtendForInstantiation(values: ArrayList<ExtendDecl>, extendDecl: ExtendDecl): Bool {
    for (value in values) {
        if (SameDecl(value, extendDecl)) {
            return true
        }
    }
    return false
}

private func IsVisibleGenericExtendForInstantiation(
    checker: StructInheritanceChecker,
    extendDecl: ExtendDecl,
    instTys: ArrayList<Ty>
): Bool {
    if (let Some(file) <- checker.CurrentInstantiationTrigger().flatMap({ trigger => trigger.node.curFile })) {
        if (!checker.importManager.IsExtendAccessible(file, extendDecl, None)) { return false }
    } else if (!checker.IsExtendVisibleInCurpkg(extendDecl)) {
        return false
    }
    return extendDecl.TestAttr(Attribute.GENERIC) && checker.typeManager.CheckGenericDeclInstantiation(extendDecl, instTys)
}

private func AddVisibleExtendForInstantiation(
    checker: StructInheritanceChecker,
    out: ArrayList<ExtendDecl>,
    extendDecl: ExtendDecl,
    instTys: ArrayList<Ty>
): Unit {
    if (HasExtendForInstantiation(out, extendDecl)) {
        return
    }
    if (IsVisibleGenericExtendForInstantiation(checker, extendDecl, instTys)) {
        var idx: Int64 = 0
        while (idx < out.size) {
            if (InheritanceDeclLessByPosition(extendDecl, out[idx])) {
                out.add(extendDecl, at: idx)
                return
            }
            idx++
        }
        out.add(extendDecl)
    }
}

private func GetVisibleExtendsForInstantiation(
    checker: StructInheritanceChecker,
    key: DeclTySeqKey,
    instTys: ArrayList<Ty>
): ArrayList<ExtendDecl> {
    if (let Some(visible) <- checker.visibleInstantiatedExtends.get(key)) { return visible }
    let out = ArrayList<ExtendDecl>()
    let decl = key.decl
    if (decl.astKind != ASTKind.EXTEND_DECL && Ty.IsTyCorrect(decl.GetTy())) {
        if (let Some(declTy) <- decl.GetTy()) {
            for (extendDecl in checker.typeManager.GetAllExtendsByTy(declTy)) {
                AddVisibleExtendForInstantiation(checker, out, extendDecl, instTys)
            }
        }
    }
    checker.visibleInstantiatedExtends[key] = out
    return out
}

private func CollectIgnoredUpperBounds(generic: Generic, ignored: HashSet<Int64>): Unit {
    for (constraint in generic.genericConstraints) {
        for (upperBound in constraint.upperBounds) {
            if (let Some(upperTy) <- upperBound.GetTy()) {
                if (upperTy.HasGeneric()) {
                    ignored.add(upperBound.objectId)
                }
            }
        }
    }
}

// Each check compares a substituted function with the closed overloads first,
// then with earlier substituted overloads of the same name.
class InstantiatedOverloadGroup {
    let closed = ArrayList<MemberSignature>()
    let genericMembers = ArrayList<MemberSignature>()

    // Substituting type arguments cannot change staticness, parameter
    // count or input modes. Drop isolated signatures once per declaration,
    // keeping the order of all pairs that can produce a diagnostic.
    func RemoveUnpairedMembers(): Unit {
        var i = genericMembers.size
        while (i > 0) {
            i--
            let member = genericMembers[i]
            if (closed.any({ other => CanConflict(other, member) })) { continue }
            var paired = false
            for (j in 0..genericMembers.size where j != i) {
                if (CanConflict(genericMembers[j], member)) {
                    paired = true
                    break
                }
            }
            if (!paired) { genericMembers.remove(at: i) }
        }
    }

    private func CanConflict(left: MemberSignature, right: MemberSignature): Bool {
        if (let Some(a) <- FuncTyFromOption(left.ty) && let Some(b) <- FuncTyFromOption(right.ty) &&
            a.paramTys.size != b.paramTys.size) { return false }
        let a = left.decl.getOrThrow()
        let b = right.decl.getOrThrow()
        return a.TestAttr(Attribute.STATIC) == b.TestAttr(Attribute.STATIC) && SameModalInputs(a, b)
    }
}

private func GetInstantiatedOverloads(
    checker: StructInheritanceChecker,
    decl: InheritableDecl
): ArrayList<InstantiatedOverloadGroup> {
    if (let Some(groups) <- checker.instantiatedOverloads.get(decl)) { return groups }
    checker.CheckMembersWithInheritedDecls(decl)
    let members = checker.GetStoredMembersForDecl(decl).Clone()
    for (member in decl.GetMemberDecls()) {
        if (!Ty.IsTyCorrect(member.GetTy()) || (let None <- member.outerDecl)) {
            continue
        }
        if (IsInstanceConstructor(member) || member.TestAttr(Attribute.PRIVATE)) {
            let sig = MemberSignature(decl: member, ty: member.GetTy(), structTy: decl.GetTy())
            let _ = checker.UpdateInheritedMemberIfNeeded(members, sig)
        }
    }
    let groups = ArrayList<InstantiatedOverloadGroup>()
    for (name in members.Names()) {
        let entries = members.GetEntries(name)
        if (entries.size < 2) { continue }
        let group = InstantiatedOverloadGroup()
        for (entry in entries) {
            let sig = entry.signature
            if (let Some(member) <- sig.decl && member.astKind == ASTKind.FUNC_DECL &&
                !member.TestAttr(Attribute.GENERIC) && let Some(ty) <- sig.ty) {
                if (ty.HasGeneric()) { group.genericMembers.add(sig) } else { group.closed.add(sig) }
            }
        }
        if (!group.genericMembers.isEmpty() && group.closed.size + group.genericMembers.size >= 2) {
            group.RemoveUnpairedMembers()
            if (!group.genericMembers.isEmpty()) { groups.add(group) }
        }
    }
    checker.instantiatedOverloads[decl] = groups
    return groups
}

@When[test]
public func CheckInstMemberSignaturesForTest(checker: StructInheritanceChecker, decl: InheritableDecl,
    instTys: ArrayList<Ty>): Unit {
    CheckInstMemberSignatures(checker, decl, instTys)
}

@When[test]
extend StructInheritanceChecker {
    public func HasCheckedSignaturesForTest(key: DeclTySeqKey): Bool {
        return checkedInstantiatedMemberKeys.contains(key)
    }

    public func DiagnosticGroupCountForTest(): Int64 {
        return instantiatedMemberDiagnostics.size
    }

    public func DiagnosticPairsForTest(key: DeclTySeqKey): Option<Array<(Decl, Decl)>> {
        return instantiatedMemberDiagnostics.get(key).map({ pairs =>
            pairs.toArray().map({ pair => (pair.parentDecl, pair.childDecl) })
        })
    }
}

private func DefaultPairConflicts(checker: StructInheritanceChecker, previous: MemberSignature,
    candidate: MemberSignature): Bool {
    let left = previous.decl.getOrThrow()
    let right = candidate.decl.getOrThrow()
    let a = previous.structTy.getOrThrow()
    let b = candidate.structTy.getOrThrow()
    let tm = checker.typeManager
    if (previous.extendDecl == candidate.extendDecl || SameDecl(left, right) || left.astKind != right.astKind ||
        left.TestAttr(Attribute.STATIC) != right.TestAttr(Attribute.STATIC) ||
        left.TestAttr(Attribute.GENERIC) != right.TestAttr(Attribute.GENERIC) ||
        tm.IsSubtype(a, b) || tm.IsSubtype(b, a)) { return false }
    if (left is PropDecl) { return true }
    let parent = previous.Clone()
    if (left.TestAttr(Attribute.GENERIC)) {
        parent.ty = tm.GetInstantiatedTy(previous.ty.getOrThrow(), tm.GenerateGenericMappingFromGeneric(left, right))
    }
    return HasInstantiatedMemberConflict(checker, parent, candidate)
}

// Only defaults left after merging each extension with its concrete implementations can compete.
private func CheckExtensionDefaults(checker: StructInheritanceChecker, key: DeclTySeqKey,
    args: ArrayList<Ty>, header!: Option<Node> = None): Bool {
    let extensions = GetVisibleExtendsForInstantiation(checker, key, args)
    if (extensions.size < 2) { return false }
    for (ext in extensions) {
        if (let Some(node) <- header && let Some(t) <- ext.extendedType && refEq(t, node)) { return false }
    }
    var conflict = false
    let defaults = HashMap<String, ArrayList<MemberSignature>>()
    for (ext in extensions) {
        checker.CheckMembersWithInheritedDecls(ext)
        let mapping = GenerateTypeMapping(ext, args)
        let members = checker.GetStoredMembersForDecl(ext)
        for (name in members.Names()) {
            for (entry in members.GetEntries(name)) {
                let sig = entry.signature
                let member = sig.decl ?? continue
                if (sig.shouldBeImplemented || !member.IsFuncOrProp() || !HasDefaultImpl(member)) { continue }
                let candidate = MemberSignature(decl: member, extendDecl: ext,
                    ty: checker.typeManager.GetInstantiatedTy(sig.ty ?? continue, mapping),
                    structTy: checker.typeManager.GetInstantiatedTy(sig.structTy ?? continue, mapping))
                let earlier = defaults.get(name) ?? ArrayList<MemberSignature>()
                for (other in earlier where DefaultPairConflicts(checker, other, candidate)) {
                    let parent = other.decl.getOrThrow()
                    EmitInstantiatedMemberConflictDiagnostic(checker, parent, member)
                    if (header.isNone()) { checker.RecordInstantiatedMemberDiagnostic(key, parent, member) }
                    conflict = true
                    break
                }
                earlier.add(candidate)
                defaults[name] = earlier
            }
        }
    }
    return conflict
}

func CheckInstMemberSignatures(
    checker: StructInheritanceChecker,
    decl: InheritableDecl,
    instTys: ArrayList<Ty>
): Unit {
    if (!checker.HasInstantiationTrigger()) { return }
    let trigger = checker.CurrentInstantiationTrigger().getOrThrow()
    let key = DeclTySeqKey(decl, instTys.toArray(), file: trigger.node.curFile)
    if (checker.checkedInstantiatedMemberKeys.contains(key)) {
        checker.ReplayInstantiatedMemberDiagnostics(key)
        return
    }
    let groups = GetInstantiatedOverloads(checker, decl)
    if (decl.IsNominalDecl() && !instTys.iterator().any({ ty => !Ty.IsTyCorrect(ty) || ty.HasGeneric() })) {
        CheckExtensionDefaults(checker, key, instTys)
    }
    if (!groups.isEmpty()) {
        let typeMapping = GenerateTypeMapping(decl, instTys)
        let instantiatedTypes = HashMap<Ptr<Ty>, Ty>()
        for (group in groups) {
            let candidates = ArrayList<MemberSignature>(group.closed)
            for (member in group.genericMembers) {
                let ty = member.ty.getOrThrow()
                let tyKey = Ptr<Ty>(ty)
                let instTy = if (let Some(cached) <- instantiatedTypes.get(tyKey)) {
                    cached
                } else {
                    let result = checker.typeManager.GetInstantiatedTy(ty, typeMapping)
                    instantiatedTypes[tyKey] = result
                    result
                }
                let child = MemberSignature(decl: member.decl, ty: instTy)
                for (candidate in candidates) {
                    if (HasInstantiatedMemberConflict(checker, candidate, child)) {
                        let parentDecl = candidate.decl.getOrThrow()
                        let childDecl = child.decl.getOrThrow()
                        EmitInstantiatedMemberConflictDiagnostic(checker, parentDecl, childDecl)
                        checker.RecordInstantiatedMemberDiagnostic(key, parentDecl, childDecl)
                    }
                }
                candidates.add(child)
            }
        }
    }
    checker.checkedInstantiatedMemberKeys.add(key)
}

private func InstantiationTriggeredInside(checker: StructInheritanceChecker, decl: Decl): Bool {
    if (let Some(trigger) <- checker.CurrentInstantiationTrigger()) {
        return SameDecl(trigger.decl, decl)
    }
    return false
}

private func ContainsRecursiveInstantiationArg(
    checker: StructInheritanceChecker,
    genericTy: Ty,
    arg: Ty,
    currentMapping: Option<TypeSubst>,
    triggeredInside: Bool
): Bool {
    var substitutedTy = arg
    if (let Some(mapping) <- currentMapping) {
        substitutedTy = checker.typeManager.GetInstantiatedTy(arg, mapping)
    }
    if (arg.Contains(genericTy) || (!refEq(arg, substitutedTy) && substitutedTy.Contains(genericTy))) {
        return true
    }
    var noRecursion = !triggeredInside
    if (!noRecursion) {
        if (let Some(directGenericArg) <- Ty.GetGenericTyOfInsTy(arg)) {
            noRecursion = directGenericArg.Contains(genericTy)
        }
    }
    if (noRecursion) {
        return false
    }
    if (let Some(substitutedGenericArg) <- Ty.GetGenericTyOfInsTy(substitutedTy)) {
        return substitutedGenericArg.Contains(genericTy)
    }
    return false
}

private func HasSelfRecursiveInstantiation(
    checker: StructInheritanceChecker,
    genericTy: Ty,
    instTy: Ty,
    currentMapping: Option<TypeSubst>,
    triggeredInside: Bool
): Bool {
    for (i in 0..instTy.TypeArgCount()) {
        let arg = instTy.TypeArgAt(i)
        if (ContainsRecursiveInstantiationArg(checker, genericTy, arg, currentMapping, triggeredInside)) {
            return true
        }
    }
    return false
}

private func WillCauseInfiniteInstantiation(
    checker: StructInheritanceChecker,
    triggerNode: Node,
    decl: Decl,
    instTys: ArrayList<Ty>,
    typeMapping: TypeSubst
): Bool {
    if (HaveCyclicSubstitution(checker.typeManager, typeMapping)) {
        DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_generic_infinite_instantiation, triggerNode).Emit()
        checker.MarkInfiniteInstantiationOccurred()
        return true
    }
    if (let Some(currentMapping) <- checker.CurrentInstantiationTypeMap()) {
        if (HaveCyclicSubstitution(checker.typeManager, currentMapping)) {
            DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_generic_infinite_instantiation, triggerNode).Emit()
            checker.MarkInfiniteInstantiationOccurred()
            return true
        }
    }
    if (let None <- decl.GetGeneric()) {
        return false
    }
    let generic = decl.GetGeneric().getOrThrow()
    if (generic.typeParameters.size != instTys.size) {
        return false
    }
    let currentMapping = checker.CurrentInstantiationTypeMap()
    var triggeredInside = InstantiationTriggeredInside(checker, decl)
    if (let Some(ext) <- checker.activeExtensions.get(decl)) {
        let actual = ArrayList<Ty>(instTys)
        ApplyCurrentInstantiationMap(checker, actual)
        triggeredInside = triggeredInside && checker.signatureTarget != Some(decl) &&
            checker.typeManager.CheckGenericDeclInstantiation(ext, actual)
    }
    for (idx in 0..instTys.size) {
        if (let Some(genericTy) <- generic.typeParameters[idx].GetTy()) {
            if (HasSelfRecursiveInstantiation(checker, genericTy, instTys[idx], currentMapping, triggeredInside)) {
                DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_generic_infinite_instantiation, triggerNode).Emit()
                checker.MarkInfiniteInstantiationOccurred()
                return true
            }
        }
    }
    return false
}

private func ApplyCurrentInstantiationMap(checker: StructInheritanceChecker, instTys: ArrayList<Ty>): Unit {
    if (let Some(currentMapping) <- checker.CurrentInstantiationTypeMap()) {
        var idx: Int64 = 0
        while (idx < instTys.size) {
            instTys[idx] = checker.typeManager.GetInstantiatedTy(instTys[idx], currentMapping)
            idx++
        }
    }
}

private func MergeTypeSubstForInstantiation(target: TypeSubst, source: TypeSubst): Unit {
    var mapIdx: Int64 = 0
    while (mapIdx < source.entries.size) {
        target.Put(source.entries.KeyAt(mapIdx).value, source.entries.ValueAt(mapIdx))
        mapIdx++
    }
}

private func BuildInstantiationTypeMap(decl: Decl, instTys: ArrayList<Ty>): TypeSubst {
    if (let Some(extendDecl) <- (decl as ExtendDecl)) {
        if (let Some(extendTy) <- extendDecl.GetTy()) {
            if (extendTy.IsNominal()) {
                if (let Some(targetDecl) <- Ty.GetDeclPtrOfTy(extendTy)) {
                    let typeMapping = GenerateTypeMapping(targetDecl, instTys)
                    MergeTypeSubstForInstantiation(typeMapping, GenerateTypeMapping(decl, instTys))
                    return typeMapping
                }
            }
        }
    }
    return GenerateTypeMapping(decl, instTys)
}

// Substitutions change the argument types, but neither the reference target
// nor the legality of its written C arguments. Keep only sites which can
// trigger another instantiation, publish a type, or produce diagnostics.
private func NeedsInstantiationVisit(node: Node, target: Decl, baseTy: Ty): Bool {
    if (target.GetGeneric().isSome() || (target.IsNominalDecl() && target.TestAttr(Attribute.GENERIC))) {
        return true
    }
    if (let Some(array) <- (baseTy as ArrayTy) && array.dims > 1u64) { return true }
    if (let Some(refType) <- (node as RefType)) { return !refType.typeArguments.isEmpty() }
    if (let Some(ref) <- (node as NameReferenceExpr)) { return ref.HasNonEmptyInstantiationTypes() }
    return false
}

private class InstantiationSite {
    InstantiationSite(let node: Node, let target: Decl, let baseTy: Ty,
        let args: ArrayList<Ty>, let mapping: TypeSubst) {}
}

private func SiteArguments(tm: TypeManager, node: Node, baseTy: Ty): ArrayList<Ty> {
    // GetTypeArgs also interns the element type of multidimensional arrays.
    let arrayArgs: Option<ArrayList<Ty>> = if (let Some(array) <- (baseTy as ArrayTy) && array.dims > 1u64) {
        Some(tm.GetTypeArgs(baseTy))
    } else { None }
    if (let Some(ref) <- (node as NameReferenceExpr)) {
        return ref.GetInstantiationTypesOrNone() ?? ArrayList<Ty>(0)
    }
    return arrayArgs ?? tm.GetTypeArgs(baseTy)
}

class InstantiationNodeCache {
    private let prepared = HashMap<Int64, Array<InstantiationSite>>()
    private let recorded = HashMap<Int64, Array<Node>>()

    // Validate independent declarations against isolated type managers. A
    // diagnostic requires replay at the precise point in the recursive walk,
    // so retain the original serial path for any declaration with a finding.
    private func Prepare(checker: StructInheritanceChecker, decl: Decl): Option<Array<InstantiationSite>> {
        let nodes = ArrayList<InstantiationSite>()
        let ignored = HashSet<Int64>()
        Walker(decl, localVisits: true, visitPre: { node =>
            if (!ignored.isEmpty() && ignored.contains(node.objectId)) { return VisitAction.SKIP_CHILDREN }
            if (let Some(generic) <- (node as Generic)) { CollectIgnoredUpperBounds(generic, ignored) }
            if (node.GetTarget().isNone() || !Ty.IsTyCorrect(node.GetTy()) || node.TestAttr(Attribute.HAS_BROKEN)) {
                return VisitAction.WALK_CHILDREN
            }
            let (ty, declTarget) = GetReferenceTyAndTarget(node)
            if ((let Some(target) <- declTarget) && !target.TestAttr(Attribute.IN_REFERENCE_CYCLE) &&
                (let Some(baseTy) <- ty) && NeedsInstantiationVisit(node, target, baseTy)) {
                checker.CheckInstWithCStructTypeArg(node)
                if (target.GetGeneric().isSome() || (target.IsNominalDecl() && target.TestAttr(Attribute.GENERIC)) ||
                    ((baseTy as ArrayTy).map({ array => array.dims > 1u64 }) ?? false)) {
                    let args = SiteArguments(checker.typeManager, node, baseTy)
                    nodes.add(InstantiationSite(node, target, baseTy, args, GenerateTypeMapping(target, args)))
                }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        if (!checker.diag.TakeBodyEmissions().isEmpty()) { return None }
        return Some(nodes.toArray())
    }

    func PrepareFiles(checker: StructInheritanceChecker): Unit {
        let files = checker.pkg.files
        let jobs = min(Int64(checker.opts.GetJobs()), files.size)
        if (jobs <= 1 || checker.opts.codegenDebugMode || !checker.typeManager.CanForkForBody() ||
            !checker.diag.GetEnableDiagnose() || checker.diag.IsCheckRangeErrorCodeRatherICE() ||
            checker.diag.GetErrorCount() != 0u64) { return }
        let queue = TaskQueue(jobs)
        let results = ArrayList<TaskResult<ArrayList<(Int64, Array<InstantiationSite>)>>>()
        for (i in 0..files.size) {
            results.add(queue.AddTask<ArrayList<(Int64, Array<InstantiationSite>)>>({ =>
                let worker = StructInheritanceChecker(checker.diag.ForkForBody(),
                    checker.typeManager.ForkForBodyLight(UInt64(i)), checker.pkg, checker.importManager,
                    opts: checker.opts)
                let out = ArrayList<(Int64, Array<InstantiationSite>)>()
                try {
                    for (decl in files[i].decls) {
                        if (let Some(nodes) <- Prepare(worker, decl)) { out.add((decl.objectId, nodes)) }
                    }
                } finally {
                    worker.typeManager.ReleaseWorkerCaches()
                }
                out
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) {
            for ((id, nodes) in result.get()) { prepared[id] = nodes }
        }
    }

    func Check(checker: StructInheritanceChecker, decl: Decl, record!: Bool): Unit {
        if (let Some(sites) <- prepared.get(decl.objectId)) {
            for (site in sites) {
                if (checker.HasInfiniteInstantiationOccurred()) { return }
                CheckGenericTarget(checker, this, site.target)
                if (!site.mapping.IsEmpty()) {
                    CheckSite(checker, this, site.node, site.target, site.baseTy, site.args, site.mapping)
                }
            }
            return
        }
        if (let Some(nodes) <- recorded.get(decl.objectId)) {
            for (node in nodes) {
                if (CheckInstDupFuncsRecursively(checker, this, node).isStopNow()) { return }
            }
            return
        }
        let nodes = ArrayList<Node>()
        // Instantiating decl inside its own walk starts another walk over the same nodes and replaces their walker IDs.
        // Each walk therefore keeps its own set of generic upper bounds to skip.
        let ignored = HashSet<Int64>()
        let walker = Walker(decl, visitPre: { node: Node =>
            if (!ignored.isEmpty() && ignored.contains(node.objectId)) { return VisitAction.SKIP_CHILDREN }
            if (let Some(generic) <- (node as Generic)) { CollectIgnoredUpperBounds(generic, ignored) }
            if (node.GetTarget().isNone()) { return VisitAction.WALK_CHILDREN }
            if (record) {
                let (ty, target) = GetReferenceTyAndTarget(node)
                if ((let Some(baseTy) <- ty) && (let Some(declTarget) <- target) &&
                    NeedsInstantiationVisit(node, declTarget, baseTy)) { nodes.add(node) }
            }
            CheckInstDupFuncsRecursively(checker, this, node)
        })
        walker.Walk()
        // An infinite instantiation stops the walk early, so its node list is incomplete. A nested walk of the same
        // declaration finishes first, and its list stays.
        if (record && !checker.HasInfiniteInstantiationOccurred() && !recorded.contains(decl.objectId)) {
            recorded[decl.objectId] = nodes.toArray()
        }
    }
}

func CheckInstDupFuncsRecursively(checker: StructInheritanceChecker, cache: InstantiationNodeCache,
    node: Node): VisitAction {
    if (checker.HasInfiniteInstantiationOccurred()) {
        return VisitAction.STOP_NOW
    }
    if (!Ty.IsTyCorrect(node.GetTy()) || node.TestAttr(Attribute.HAS_BROKEN)) {
        return VisitAction.WALK_CHILDREN
    }
    let refInfo = GetReferenceTyAndTarget(node)
    if (let Some(target) <- refInfo[1]) {
        if (target.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(baseTy) <- refInfo[0]) {
            CheckGenericTarget(checker, cache, target)
            checker.CheckInstWithCStructTypeArg(node)
            if (target.GetGeneric().isNone()) {
                if (let Some(array) <- (baseTy as ArrayTy) && array.dims > 1u64) {
                    let _ = checker.typeManager.GetTypeArgs(baseTy)
                }
                return VisitAction.WALK_CHILDREN
            }
            let args = SiteArguments(checker.typeManager, node, baseTy)
            let mapping = GenerateTypeMapping(target, args)
            if (!mapping.IsEmpty()) { return CheckSite(checker, cache, node, target, baseTy, args, mapping) }
        }
    }
    return VisitAction.WALK_CHILDREN
}

private func CheckGenericTarget(checker: StructInheritanceChecker, cache: InstantiationNodeCache, target: Decl): Unit {
    if (target.IsNominalDecl() && target.TestAttr(Attribute.GENERIC)) {
        let emptyKey = DeclTySeqKey(target, [])
        if (!checker.HasInstantiatedKey(emptyKey)) {
            checker.AddInstantiatedKey(emptyKey)
            cache.Check(checker, target, record: true)
        }
    }
}

private func HasBoundConflict(checker: StructInheritanceChecker, node: Node, target: Decl, args: ArrayList<Ty>): Bool {
    if (!target.IsNominalDecl() || !args.iterator().any({ ty => ty.HasGeneric() })) { return false }
    if (let Some(found) <- checker.checkedBounds.get(node)) { return found }
    for (ty in args) {
        if (!Ty.IsTyCorrect(ty)) { return false }
        for (param in GetAllGenericTys(ty) where param.isAliasParam || param.isPlaceholder) { return false }
    }
    checker.PushInstantiationTrigger(node, target, args)
    let key = DeclTySeqKey(target, args.toArray(), file: node.curFile)
    let conflict = CheckExtensionDefaults(checker, key, args, header: node)
    checker.PopInstantiationTrigger()
    checker.checkedBounds[node] = conflict
    return conflict
}

private func CheckSite(checker: StructInheritanceChecker, cache: InstantiationNodeCache,
    node: Node, target: Decl, baseTy: Ty, args: ArrayList<Ty>, typeMapping: TypeSubst): VisitAction {
    if (WillCauseInfiniteInstantiation(checker, node, target, args, typeMapping)) {
        return VisitAction.STOP_NOW
    }
    if (HasBoundConflict(checker, node, target, args)) { return VisitAction.WALK_CHILDREN }
    // The same site can be revisited with a different outer mapping.
    let instTys = if (checker.HasInstantiationTypeMap()) { ArrayList<Ty>(args) } else { args }
    ApplyCurrentInstantiationMap(checker, instTys)
    // Repeated keys still need cycle and C argument checks above. A
    // completed signature scan without conflicts has nothing to replay.
    let shouldUpdateTrigger = !baseTy.HasGeneric() || !checker.HasInstantiationTypeMap()
    let file = if (shouldUpdateTrigger) { node.curFile } else {
        checker.CurrentInstantiationTrigger().flatMap({ trigger => trigger.node.curFile })
    }
    let targetKey = DeclTySeqKey(target, instTys.toArray(), file: file)
    if (checker.instantiatedMemberDiagnostics.isEmpty() && checker.HasInstantiatedKey(targetKey)) {
        return VisitAction.WALK_CHILDREN
    }
    if (shouldUpdateTrigger) {
        checker.PushInstantiationTrigger(node, target, instTys)
    }
    if (let Some(inheritable) <- (target as InheritableDecl)) {
        CheckInstMemberSignatures(checker, inheritable, instTys)
    }
    let extensions = GetVisibleExtendsForInstantiation(checker, targetKey, instTys)
    for (extendDecl in extensions) {
        CheckInstMemberSignatures(checker, extendDecl, instTys)
    }
    if (!checker.HasInstantiatedKey(targetKey)) {
        checker.AddInstantiatedKey(targetKey)
        if (extensions.isEmpty() || !target.TestAttr(Attribute.IMPORTED)) {
            CheckInstantiatedDecl(checker, cache, target, instTys)
        }
    }
    if (!checker.activeExtensions.contains(target) &&
        !instTys.iterator().any({ ty => !Ty.IsTyCorrect(ty) || ty.HasGeneric() })) {
        for (ext in extensions where !ext.TestAttr(Attribute.IMPORTED)) {
            let extKey = DeclTySeqKey(ext, instTys.toArray(), file: file)
            if (checker.HasInstantiatedKey(extKey)) { continue }
            checker.AddInstantiatedKey(extKey)
            checker.activeExtensions[target] = ext
            CheckInstantiatedDecl(checker, cache, ext, instTys)
            checker.activeExtensions.remove(target)
        }
    }
    if (shouldUpdateTrigger) {
        checker.PopInstantiationTrigger()
    }
    return VisitAction.WALK_CHILDREN
}

func CheckInstantiatedDecl(checker: StructInheritanceChecker, cache: InstantiationNodeCache, decl: Decl,
    instTys: ArrayList<Ty>): Unit {
    if (decl.IsBuiltIn()) {
        return
    }
    let typeMapping = BuildInstantiationTypeMap(decl, instTys)
    checker.PushInstantiationTypeMap(typeMapping)
    let previous = checker.signatureTarget
    checker.signatureTarget = None
    if (decl is ExtendDecl) {
        checker.signatureTarget = Ty.GetDeclPtrOfTy(decl.GetTy())
        // Method bodies are instantiated separately, on use. Never revisit the extend header here.
        for (member in decl.GetMemberDecls()) {
            Walker(member, localVisits: true, visitPre: { node =>
                if (node is Block) { return VisitAction.SKIP_CHILDREN }
                CheckInstDupFuncsRecursively(checker, cache, node)
            }).Walk()
        }
    } else {
        cache.Check(checker, decl, record: true)
    }
    checker.signatureTarget = previous
    checker.PopInstantiationTypeMap()
}

func CheckInstDupFuncsInNominalDecls(checker: StructInheritanceChecker): Unit {
    let cache = InstantiationNodeCache()
    cache.PrepareFiles(checker)
    for (file in checker.pkg.files) {
        for (decl in file.decls) {
            let emptyKey = DeclTySeqKey(decl, [])
            if (!checker.HasInstantiatedKey(emptyKey)) {
                checker.AddInstantiatedKey(emptyKey)
                cache.Check(checker, decl, record: decl.TestAttr(Attribute.GENERIC))
            }
        }
    }
}

func CheckInstWithCStructTypeArgImpl(checker: StructInheritanceChecker, node: Node): Unit {
    if (node.astKind != ASTKind.REF_TYPE && node.astKind != ASTKind.REF_EXPR && node.astKind != ASTKind.MEMBER_ACCESS) {
        return
    }
    if (let Some(refType) <- (node as RefType)) {
        if (!refType.typeArguments.isEmpty()) {
            if (let Some(refTy) <- refType.GetTy()) {
                CheckCStructArguments(checker, refType, refTy, refType.leftAnglePos, refType.GetTypeArgs())
            }
        }
        return
    }
    if (let Some(nameRef) <- (node as NameReferenceExpr)) {
        if (!nameRef.HasNonEmptyInstantiationTypes()) {
            return
        }
        if (let Some(target) <- node.GetTarget()) {
            if (node.astKind == ASTKind.MEMBER_ACCESS && target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                return
            }
            if (let Some(refTy) <- nameRef.GetTy()) {
                var checkTy = refTy
                if (node.astKind == ASTKind.REF_EXPR && target.TestAttr(Attribute.CONSTRUCTOR)) {
                    if (let Some(outer) <- target.outerDecl) {
                        if (let Some(outerTy) <- outer.GetTy()) {
                            checkTy = outerTy
                        }
                    }
                }
                if (nameRef.instTys.size == nameRef.GetTypeArgs().size) {
                    CheckCStructArguments(checker, nameRef, checkTy, nameRef.leftAnglePos, nameRef.GetTypeArgs())
                }
            }
        }
    }
}

func CheckCStructArguments(
    checker: StructInheritanceChecker,
    node: Node,
    ty: Ty,
    leftAnglePos: Position,
    typeArgs: ArrayList<Type>
): Unit {
    if (typeArgs.isEmpty()) {
        return
    }
    if (Ty.IsCStructType(ty)) {
        DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_cffi_cannot_have_type_param, node, leftAnglePos, arguments: ["struct with @C"]).Emit()
    }
    let _ = node
    for (typeArg in typeArgs) {
        CheckCStructArgument(checker, ty, typeArg)
    }
}

func CheckCStructArgument(checker: StructInheritanceChecker, ty: Ty, typeArg: Type): Unit {
    if (!Ty.IsTyCorrect(typeArg.GetTy())) {
        return
    }
    if (let Some(typeArgTy) <- typeArg.GetTy()) {
        if (ty.IsPointer()) {
            if (!typeArgTy.IsGeneric() && !Ty.IsMetCType(typeArgTy)) {
                DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_illegal_cpointer_generic_type, typeArg).Emit()
            }
            return
        }
        if (ty.IsStructArray() && (typeArgTy.IsCString() || typeArgTy.IsPointer())) {
            return
        }
        CheckCStruct(checker, typeArgTy, typeArg)
    }
}

func CheckCStruct(checker: StructInheritanceChecker, ty: Ty, typeArg: Type): Unit {
    if (!Ty.IsTyCorrect(ty)) {
        return
    }
    if (ty.IsPointer()) {
        if (ty.HasTypeArgs()) {
            let element = ty.TypeArgAt(0)
            if (!element.IsGeneric() && !Ty.IsMetCType(element)) {
                DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_illegal_cpointer_generic_type, typeArg).Emit()
            }
        }
        return
    }
    if (let Some(funcTy) <- (ty as FuncTy)) {
        for (arg in funcTy.paramTys) {
            CheckCStruct(checker, arg, typeArg)
        }
        CheckCStruct(checker, funcTy.retTy, typeArg)
        return
    }
    for (i in 0..ty.TypeArgCount()) {
        let arg = ty.TypeArgAt(i)
        if (arg.IsStruct()) {
            CheckCStruct(checker, arg, typeArg)
        }
    }
}

private func HasInstantiatedMemberConflict(
    checker: StructInheritanceChecker,
    parent: MemberSignature,
    child: MemberSignature
): Bool {
    if (let Some(parentDecl) <- parent.decl && let Some(childDecl) <- child.decl &&
        let Some(parentFuncTy) <- FuncTyFromOption(parent.ty) && let Some(childFuncTy) <- FuncTyFromOption(child.ty)) {
        let sameStatic = parentDecl.TestAttr(Attribute.STATIC) == childDecl.TestAttr(Attribute.STATIC)
        return sameStatic && SameModalInputs(parentDecl, childDecl) &&
            checker.typeManager.IsFuncParameterTypesIdentical(parentFuncTy, childFuncTy)
    }
    return false
}

func EmitInstantiatedMemberConflictDiagnostic(checker: StructInheritanceChecker, parentDecl: Decl, childDecl: Decl): Unit {
    let trigger = checker.CurrentInstantiationTrigger().getOrThrow()
    let triggeredDeclType = trigger.decl.identifier.Val() + "<" + Ty.GetTypesToStr(trigger.instTys, ", ") + ">"
    if (childDecl is PropDecl) {
        DiagnoseRefactor(checker.diag, DiagKindRefactor.sema_interface_member_must_be_implemented,
            trigger.node, arguments: ["property", childDecl.identifier.Val(), triggeredDeclType]).Emit()
        return
    }
    let builder = DiagnoseRefactor(checker.diag,
        DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions,
        trigger.node,
        arguments: [triggeredDeclType, childDecl.identifier.Val()]
    )
    let candidates = ArrayList<Decl>()
    AddInheritanceDeclUniqueByPosition(candidates, parentDecl)
    AddInheritanceDeclUniqueByPosition(candidates, childDecl)
    for (candidate in candidates) {
        AddNote(builder, candidate, MakeRangeForDeclIdentifier(candidate), "found candidate")
    }
    builder.Emit()
}
