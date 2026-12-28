package cjcj::sema.InheritanceChecker

import std.collection.*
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

// Key equality follows the identity of both the declaration and the instantiated types.
public class DeclTySeqKey <: Hashable & Equatable<DeclTySeqKey> {
    public let decl: Decl
    public let tys: Array<Ty>

    public init(decl: Decl, tys: Array<Ty>) {
        this.decl = decl
        this.tys = tys
    }

    public operator func ==(right: DeclTySeqKey): Bool {
        if (decl.objectId != right.decl.objectId || tys.size != right.tys.size) {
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
        var out = decl.objectId.hashCode()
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
    if (!checker.IsExtendVisibleInCurpkg(extendDecl)) {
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

func CheckInstMemberSignatures(
    checker: StructInheritanceChecker,
    decl: InheritableDecl,
    instTys: ArrayList<Ty>
): Unit {
    if (!checker.HasInstantiationTrigger()) { return }
    let key = DeclTySeqKey(decl, instTys.toArray())
    if (checker.checkedInstantiatedMemberKeys.contains(key)) {
        checker.ReplayInstantiatedMemberDiagnostics(key)
        return
    }
    let groups = GetInstantiatedOverloads(checker, decl)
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
    if (arg.Contains(genericTy) || substitutedTy.Contains(genericTy)) {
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
    let triggeredInside = InstantiationTriggeredInside(checker, decl)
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
                    MergeTypeSubstForInstantiation(typeMapping, GenerateTypeMapping(decl, extendTy.typeArgs))
                    return typeMapping
                }
            }
        }
    }
    return GenerateTypeMapping(decl, instTys)
}

// Traversal order and reference targets stay fixed while instantiations are checked, so one complete walk of
// a declaration finds every node that later type arguments can affect. Later checks replay those nodes in walk
// order. Node types and attributes are still read on each replay.
class InstantiationNodeCache {
    private let recorded = HashMap<Int64, Array<Node>>()

    func Check(checker: StructInheritanceChecker, decl: Decl, record!: Bool): Unit {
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
            if (record && node.GetTarget().isSome()) { nodes.add(node) }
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
            if (target.IsNominalDecl() && target.TestAttr(Attribute.GENERIC)) {
                let emptyKey = DeclTySeqKey(target, [])
                if (!checker.HasInstantiatedKey(emptyKey)) {
                    checker.AddInstantiatedKey(emptyKey)
                    cache.Check(checker, target, record: true)
                }
            }
            checker.CheckInstWithCStructTypeArg(node)
            // GetTypeArgs also interns the element type of multidimensional
            // arrays. Preserve that effect even when using explicit arguments.
            let arrayArgs: Option<ArrayList<Ty>> = if (let Some(array) <- (baseTy as ArrayTy) && array.dims > 1u64) {
                Some(checker.typeManager.GetTypeArgs(baseTy))
            } else { None }
            let explicitArgs = (node as NameReferenceExpr).map({ ref => ref.instTys })
            if (target.GetGeneric().isNone()) { return VisitAction.WALK_CHILDREN }
            let instTys = if (let Some(args) <- explicitArgs) {
                ArrayList<Ty>(args)
            } else {
                arrayArgs ?? checker.typeManager.GetTypeArgs(baseTy)
            }
            let typeMapping = GenerateTypeMapping(target, instTys)
            if (typeMapping.IsEmpty()) {
                return VisitAction.WALK_CHILDREN
            }
            if (WillCauseInfiniteInstantiation(checker, node, target, instTys, typeMapping)) {
                return VisitAction.STOP_NOW
            }
            ApplyCurrentInstantiationMap(checker, instTys)
            let shouldUpdateTrigger = !baseTy.HasGeneric() || !checker.HasInstantiationTypeMap()
            if (shouldUpdateTrigger) {
                checker.PushInstantiationTrigger(node, target, instTys)
            }
            if (let Some(inheritable) <- (target as InheritableDecl)) {
                CheckInstMemberSignatures(checker, inheritable, instTys)
            }
            let targetKey = DeclTySeqKey(target, instTys.toArray())
            for (extendDecl in GetVisibleExtendsForInstantiation(checker, targetKey, instTys)) {
                CheckInstMemberSignatures(checker, extendDecl, instTys)
                if (!checker.HasInstantiatedKey(targetKey)) {
                    checker.AddInstantiatedKey(targetKey)
                }
            }
            if (!checker.HasInstantiatedKey(targetKey)) {
                checker.AddInstantiatedKey(targetKey)
                CheckInstantiatedDecl(checker, cache, target, instTys)
            }
            if (shouldUpdateTrigger) {
                checker.PopInstantiationTrigger()
            }
        }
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
    cache.Check(checker, decl, record: true)
    checker.PopInstantiationTypeMap()
}

func CheckInstDupFuncsInNominalDecls(checker: StructInheritanceChecker): Unit {
    let cache = InstantiationNodeCache()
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
        if (nameRef.instTys.isEmpty()) {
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
