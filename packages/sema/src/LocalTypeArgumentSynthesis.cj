package cjcj::sema

import std.collection.*
import cjcj::ast.*

// Tracked values borrow blame sets. Only diagnostic collection writes to them.
private let noSynthesisBlames = BlameSet()

public class LocTyArgSynArgPack {
    public let tyVarsToSolve: ArrayList<GenericsTy> = ArrayList<GenericsTy>()
    public let argTys: ArrayList<Ty> = ArrayList<Ty>()
    public let paramTys: ArrayList<Ty> = ArrayList<Ty>()
    public let argBlames: ArrayList<Blame> = ArrayList<Blame>()
    internal let results = ArrayList<(Ty, Ty)>()
    public var funcRetTy: Option<Ty> = None
    public var retTyUB: Option<Ty> = None
    private var storedRetBlame: Option<Blame> = None
    public mut prop retBlame: Blame {
        get() {
            if (let Some(blame) <- storedRetBlame) { return blame }
            let blame = Blame(src: None)
            storedRetBlame = Some(blame)
            return blame
        }
        set(value) { storedRetBlame = Some(value) }
    }

    public init() {}
}

private class MemoForUnifiedTys {
    public let values: ArrayList<(Ty, Ty)> = ArrayList<(Ty, Ty)>()

    public init() {}

    public func Contains(argTy: Ty, paramTy: Ty): Bool {
        for (entry in values) {
            if (refEq(entry[0], argTy) && refEq(entry[1], paramTy)) {
                return true
            }
        }
        return false
    }

    public func Add(argTy: Ty, paramTy: Ty): Unit {
        if (!Contains(argTy, paramTy)) {
            values.add((argTy, paramTy))
        }
    }

    public func Clone(): MemoForUnifiedTys {
        let out = MemoForUnifiedTys()
        for (entry in values) {
            out.values.add((entry[0], entry[1]))
        }
        return out
    }
}

private class ConstraintWithMemo {
    public var constraint: Constraint
    public var memo: MemoForUnifiedTys
    public var hasNothingTy: Bool
    public var hasAnyTy: Bool

    public init(constraint!: Constraint = Constraint(), memo!: MemoForUnifiedTys = MemoForUnifiedTys(),
        hasNothingTy!: Bool = false, hasAnyTy!: Bool = false) {
        this.constraint = constraint
        this.memo = memo
        this.hasNothingTy = hasNothingTy
        this.hasAnyTy = hasAnyTy
    }

    public func Clone(): ConstraintWithMemo {
        return ConstraintWithMemo(constraint: cloneConstraint(constraint), memo: memo.Clone(),
            hasNothingTy: hasNothingTy, hasAnyTy: hasAnyTy)
    }
}

private class ConstraintWithMemos {
    public let values: ArrayList<ConstraintWithMemo> = ArrayList<ConstraintWithMemo>()

    public init() {}

    public func Add(value: ConstraintWithMemo): Unit {
        values.add(value)
    }

    public func AddAll(other: ConstraintWithMemos): Unit {
        for (value in other.values) {
            values.add(value.Clone())
        }
    }

    public func IsEmpty(): Bool {
        return values.isEmpty()
    }

    public func Size(): Int64 {
        return values.size
    }

    public func Clone(): ConstraintWithMemos {
        let out = ConstraintWithMemos()
        out.AddAll(this)
        return out
    }
}

private class Tracked {
    public var ty: Ty
    public let blames: BlameSet

    public init(ty: Ty, blames!: BlameSet = noSynthesisBlames) {
        this.ty = ty
        this.blames = blames
    }
}

private class TypeSubsts {
    public let values: ArrayList<TypeSubst> = ArrayList<TypeSubst>()

    public init() {}

    public func Insert(subst: TypeSubst): Unit {
        for (value in values) {
            if (value.entries.size != subst.entries.size) {
                continue
            }
            var allSame = true
            var mapIdx: Int64 = 0
            while (mapIdx < value.entries.size) {
                let tyVar = value.entries.KeyAt(mapIdx)
                let ty = value.entries.ValueAt(mapIdx)
                var found = false
                var otherIdx: Int64 = 0
                while (otherIdx < subst.entries.size) {
                    let otherTyVar = subst.entries.KeyAt(otherIdx)
                    let otherTy = subst.entries.ValueAt(otherIdx)
                    if (tyVar == otherTyVar && refEq(ty, otherTy)) {
                        found = true
                        break
                    }
                    otherIdx++
                }
                if (!found) {
                    allSame = false
                    break
                }
                mapIdx++
            }
            if (allSame) {
                return
            }
        }
        values.add(subst.Clone())
    }

    public func IsEmpty(): Bool {
        return values.isEmpty()
    }
}

private func containsTyVar(values: ArrayList<GenericsTy>, tyVar: GenericsTy): Bool {
    for (value in values) {
        if (SameTy(value, tyVar)) {
            return true
        }
    }
    return false
}

private func containsTy(values: ArrayList<Ty>, ty: Ty): Bool {
    for (value in values) {
        if (SameTy(value, ty)) {
            return true
        }
    }
    return false
}

private func ToTySet(values: ArrayList<GenericsTy>): TySet {
    let out = TySet()
    for (value in values) {
        out.Add(value)
    }
    return out
}

private func substContainsTyVar(subst: TypeSubst, tyVar: GenericsTy): Bool {
    var mapIdx: Int64 = 0
    while (mapIdx < subst.entries.size) {
        if (subst.entries.ValueAt(mapIdx).Contains(tyVar)) {
            return true
        }
        mapIdx++
    }
    return false
}

private func insertOptionIndex(options: ArrayList<Int64>, tys: ArrayList<Ty>, idx: Int64): Unit {
    let level = CountOptionNestedLevel(tys[idx])
    var insertAt = options.size
    var pos: Int64 = 0
    while (pos < options.size) {
        if (CountOptionNestedLevel(tys[options[pos]]) < level) {
            insertAt = pos
            break
        }
        pos++
    }
    options.add(idx)
    var move = options.size - 1
    while (move > insertAt) {
        options[move] = options[move - 1]
        move--
    }
    options[insertAt] = idx
}

private func getOrderedCheckingIndexes(tys: ArrayList<Ty>): ArrayList<Int64> {
    let options = ArrayList<Int64>()
    let others = ArrayList<Int64>()
    let ideals = ArrayList<Int64>()
    for (idx in 0..tys.size) {
        let ty = tys[idx]
        if (Ty.IsTyCorrect(ty)) {
            if (ty.IsIdeal()) {
                ideals.add(idx)
            } else if (ty.IsCoreOptionType()) {
                insertOptionIndex(options, tys, idx)
            } else {
                others.add(idx)
            }
        } else {
            others.add(idx)
        }
    }
    for (idx in others) {
        options.add(idx)
    }
    for (idx in ideals) {
        options.add(idx)
    }
    return options
}

public class LocalTypeArgumentSynthesis {
    private var tyMgr: TypeManager
    private var argPack: LocTyArgSynArgPack
    private var gcBlames: GCBlames
    private let gcBlamesInst: Option<GCBlames>
    private var needDiagMsg: Bool
    private var cms: ConstraintWithMemos = ConstraintWithMemos()
    private var errMsg: SolvingErrInfo = SolvingErrInfo()
    private var curTyVar: Option<GenericsTy> = None
    private var deterministic: Bool = false

    public init(typeManager: TypeManager, argPack: LocTyArgSynArgPack, gcBlames: GCBlames,
        needDiagMsg!: Bool = false) {
        tyMgr = typeManager
        this.gcBlames = gcBlames
        this.argPack = LocTyArgSynArgPack()
        for (tyVar in argPack.tyVarsToSolve) {
            this.argPack.tyVarsToSolve.add(tyVar)
        }
        for (argTy in argPack.argTys) {
            this.argPack.argTys.add(argTy)
        }
        for (paramTy in argPack.paramTys) {
            this.argPack.paramTys.add(paramTy)
        }
        this.argPack.results.add(all: argPack.results)
        this.argPack.funcRetTy = argPack.funcRetTy
        this.argPack.retTyUB = argPack.retTyUB
        this.needDiagMsg = needDiagMsg
        gcBlamesInst = if (needDiagMsg) { Some(GCBlames()) } else { None }
        if (needDiagMsg) {
            this.argPack.argBlames.add(all: argPack.argBlames)
            this.argPack.retBlame = argPack.retBlame
        }
    }

    // Partition only after a comparison branches. Most calls have one candidate
    // and need no graph. Bounds and comparisons sharing a variable stay together.
    private func SplitGroups(): ArrayList<LocTyArgSynArgPack> {
        let vars = argPack.tyVarsToSolve
        let labels = HashMap<Int64, Int64>()
        for (v in vars) { labels[v.objectId] = v.objectId }
        let connect = { related: ArrayList<GenericsTy> =>
            if (!related.isEmpty()) {
                let first = labels[related[0].objectId]
                for (v in related) {
                    let old = labels[v.objectId]
                    if (old == first) { continue }
                    for (other in vars) {
                        if (labels[other.objectId] == old) { labels[other.objectId] = first }
                    }
                }
            }
        }
        for (v in vars) {
            let related = ArrayList<GenericsTy>([v])
            for (bound in v.upperBounds) { related.add(all: bound.GetGenericTyArgs(vars)) }
            connect(related)
        }
        let pairs = ArrayList<(Ty, Ty)>()
        for (i in 0..argPack.argTys.size) { pairs.add((argPack.argTys[i], argPack.paramTys[i])) }
        if ((let Some(ret) <- argPack.funcRetTy) && (let Some(expected) <- argPack.retTyUB) &&
            Ty.IsTyCorrect(ret) && ret.HasGeneric() && Ty.IsTyCorrect(expected)) {
            AddResultPairs(ret, expected, pairs)
        }
        let owners = ArrayList<Int64>()
        for ((actual, expected) in pairs) {
            let related = actual.GetGenericTyArgs(vars)
            related.add(all: expected.GetGenericTyArgs(vars))
            connect(related)
            owners.add(if (related.isEmpty()) { vars[0].objectId } else { related[0].objectId })
        }
        let groups = ArrayList<LocTyArgSynArgPack>()
        let indexed = HashMap<Int64, LocTyArgSynArgPack>()
        for (v in vars) {
            let key = labels[v.objectId]
            if (!indexed.contains(key)) {
                let pack = LocTyArgSynArgPack()
                groups.add(pack)
                indexed[key] = pack
            }
            indexed[key].tyVarsToSolve.add(v)
        }
        for (i in 0..pairs.size) {
            let pack = indexed[labels[owners[i]]]
            if (i < argPack.argTys.size) {
                pack.argTys.add(pairs[i][0])
                pack.paramTys.add(pairs[i][1])
                if (needDiagMsg) { pack.argBlames.add(argPack.argBlames[i]) }
            } else {
                pack.results.add(pairs[i])
                if (needDiagMsg) { pack.retBlame = argPack.retBlame }
            }
        }
        return groups
    }

    private func AddResultPairs(actual: Ty, expected: Ty, pairs: ArrayList<(Ty, Ty)>): Unit {
        if (actual.IsTuple() && expected.IsTuple() && actual.typeArgs.size == expected.typeArgs.size) {
            for (i in 0..actual.typeArgs.size) {
                AddResultPairs(actual.typeArgs[i], expected.typeArgs[i], pairs)
            }
        } else {
            pairs.add((actual, expected))
        }
    }

    private func SolveGroups(groups: ArrayList<LocTyArgSynArgPack>, partial: Bool): Option<TypeSubst> {
        let result = TypeSubst()
        for (group in groups) {
            let solver = LocalTypeArgumentSynthesis(tyMgr, group, gcBlames, needDiagMsg: needDiagMsg)
            let solution = solver.SynthesizeGroup(partial, false)
            if (solution.isNone()) {
                errMsg = solver.errMsg
                return None
            }
            let entries = solution.getOrThrow().entries
            for (i in 0..entries.size) { result.Put(entries.KeyAt(i).value, entries.ValueAt(i)) }
        }
        return result
    }

    public func SynthesizeTypeArguments(allowPartial!: Bool = false): Option<TypeSubst> {
        return SynthesizeGroup(allowPartial, true)
    }

    private func SynthesizeGroup(allowPartial: Bool, split: Bool): Option<TypeSubst> {
        var trySplit = split && argPack.tyVarsToSolve.size > 1
        if (argPack.argTys.size != argPack.paramTys.size ||
            (needDiagMsg && argPack.argTys.size != argPack.argBlames.size)) {
            return None
        }
        for (tyVar in argPack.tyVarsToSolve) {
            if (!tyVar.isPlaceholder) {
                return None
            }
        }
        CopyUpperbound()
        cms = ConstraintWithMemos()
        cms.Add(ConstraintWithMemo(constraint: InitConstraints(argPack.tyVarsToSolve)))
        let orderedIndexes = getOrderedCheckingIndexes(argPack.argTys)
        for (idx in orderedIndexes) {
            if (!Ty.IsTyCorrect(argPack.argTys[idx]) || !Ty.IsTyCorrect(argPack.paramTys[idx])) {
                return None
            }
            let blames = if (needDiagMsg) {
                let set = BlameSet()
                set.Add(argPack.argBlames[idx])
                set
            } else { noSynthesisBlames }
            // A non-handle argument needs no constraint on the runtime parameter.
            let paramTy = argPack.paramTys[idx]
            let argTy = argPack.argTys[idx]
            if (IsCoreExternType(paramTy) && !argTy.HasPlaceholder() && !argTy.IsNothing() &&
                (!paramTy.HasPlaceholder() || !IsCoreExternType(argTy))) {
                continue
            }
            UnifyArgument(Tracked(argPack.argTys[idx], blames: blames),
                Tracked(argPack.paramTys[idx], blames: blames))
            if (cms.IsEmpty()) {
                if (needDiagMsg) { MaybeSetErrMsg(MakeMsgMismatchedArg(argPack.argBlames[idx])) }
                return None
            }
            if (trySplit && cms.values.size > 1) {
                trySplit = false
                let groups = SplitGroups()
                if (groups.size > 1) { return SolveGroups(groups, allowPartial) }
            }
        }
        for ((actual, expected) in argPack.results) {
            let blames = if (needDiagMsg) { BlameSet() } else { noSynthesisBlames }
            if (needDiagMsg) { blames.Add(argPack.retBlame) }
            UnifyArgument(Tracked(actual, blames: blames), Tracked(expected, blames: blames))
            if (cms.IsEmpty()) { break }
        }
        if (let Some(funcRetTy) <- argPack.funcRetTy) {
            if (let Some(retTyUB) <- argPack.retTyUB) {
                if (Ty.IsTyCorrect(funcRetTy) && funcRetTy.HasGeneric() && Ty.IsTyCorrect(retTyUB)) {
                    let blames = if (needDiagMsg) {
                        let set = BlameSet()
                        set.Add(argPack.retBlame)
                        set
                    } else { noSynthesisBlames }
                    UnifyArgument(Tracked(funcRetTy, blames: blames), Tracked(retTyUB, blames: blames))
                }
            }
        }
        if (cms.IsEmpty()) {
            if (needDiagMsg) { MaybeSetErrMsg(MakeMsgMismatchedRet(argPack.retBlame)) }
            return None
        }
        if (!allowPartial && !needDiagMsg) {
            var cmsIdx: Int64 = 0
            while (cmsIdx < cms.values.size) {
                if (!DoesCSCoverAllTyVars(cms.values[cmsIdx].constraint)) {
                    cms.values.remove(at: cmsIdx)
                    continue
                }
                cmsIdx++
            }
        }
        if (let Some(subst) <- SolveCurrentConstraints(allowPartial: allowPartial)) {
            return ResetIdealTypesInSubst(subst)
        }
        return None
    }

    private func UnifyArgument(arg: Tracked, param: Tracked): Unit {
        // Argument and return checks replace the previous constraint set and discard failed branches.
        let unified = LocalTypeArgumentSynthesis.Unify(this, cms, arg, param, consume: !needDiagMsg)
        cms = unified[0]
        MaybeSetErrMsg(unified[1])
    }

    public func HasUnsolvedTyVars(subst: TypeSubst): Bool {
        return CountUnsolvedTyVars(subst) > 0
    }

    public func CountUnsolvedTyVars(subst: TypeSubst): Int64 {
        var count: Int64 = 0
        for (tyVar in argPack.tyVarsToSolve) {
            if (let None <- subst.Get(tyVar)) {
                count++
            } else if (substContainsTyVar(subst, tyVar)) {
                count++
            }
        }
        return count
    }

    public func GetErrInfo(): SolvingErrInfo {
        if (let Some(tyVar) <- errMsg.tyVar) {
            if (let Some(recovered) <- (tyMgr.RecoverUnivTyVar(tyVar) as GenericsTy)) {
                errMsg.tyVar = Some(recovered)
            }
        }
        var lbIdx: Int64 = 0
        while (lbIdx < errMsg.lbs.size) {
            errMsg.lbs[lbIdx] = tyMgr.RecoverUnivTyVar(errMsg.lbs[lbIdx])
            lbIdx++
        }
        var ubIdx: Int64 = 0
        while (ubIdx < errMsg.ubs.size) {
            errMsg.ubs[ubIdx] = tyMgr.RecoverUnivTyVar(errMsg.ubs[ubIdx])
            ubIdx++
        }
        return errMsg
    }

    public static func Unify(typeManager: TypeManager, cst: Constraint, argTy: Ty, paramTy: Ty): Bool {
        let pack = LocTyArgSynArgPack()
        let synthesis = LocalTypeArgumentSynthesis(typeManager, pack, GCBlames())
        synthesis.cms = ConstraintWithMemos()
        synthesis.cms.Add(ConstraintWithMemo(constraint: cloneConstraint(cst)))
        synthesis.deterministic = true
        let ok = synthesis.UnifyOne(Tracked(argTy), Tracked(paramTy))
        if (ok) {
            if (!synthesis.cms.IsEmpty()) {
                cst.entries = synthesis.cms.values[0].constraint.entries
            }
        }
        return ok
    }

    public static func SolveConstraints(typeManager: TypeManager, cst: Constraint): Option<TypeSubst> {
        let pack = LocTyArgSynArgPack()
        for (tyVar in typeManager.GetUnsolvedTyVars()) {
            pack.tyVarsToSolve.add(tyVar)
        }
        let synthesis = LocalTypeArgumentSynthesis(typeManager, pack, GCBlames())
        synthesis.cms = ConstraintWithMemos()
        synthesis.cms.Add(ConstraintWithMemo(constraint: cloneConstraint(cst)))
        synthesis.deterministic = true
        return synthesis.SolveCurrentConstraints(allowPartial: true)
    }

    public func InitConstraints(tyVarsToSolve: ArrayList<GenericsTy>): Constraint {
        let out = Constraint()
        for (tyVar in tyVarsToSolve) {
            let bounds = out.GetOrCreate(tyVar)
            for (upper in tyVar.upperBounds) {
                bounds.ubs.Add(upper)
                if ((let Some(instBlames) <- gcBlamesInst) &&
                    (let Some(upperToBlames) <- instBlames.get(Ptr<Ty>(tyVar)))) {
                    if (let Some(nodes) <- upperToBlames.get(Ptr<Ty>(upper))) {
                        let blames = BlameSet()
                        for (node in nodes) {
                            blames.Add(Blame(src: Some(node), style: BlameStyle.CONSTRAINT))
                        }
                        bounds.ub2Blames.add(TyBlameEntry(upper, blames: blames))
                    }
                }
            }
            if (let Some(lower) <- tyVar.lowerBound) {
                bounds.lbs.Add(lower)
            }
        }
        return out
    }

    private func CopyUpperbound(): Unit {
        let instMapping = tyMgr.GetInstMapping()
        var mapIdx: Int64 = 0
        while (mapIdx < instMapping.u2i.entries.size) {
            let tyVar = instMapping.u2i.entries.KeyAt(mapIdx)
            let ty = instMapping.u2i.entries.ValueAt(mapIdx)
            if (let Some(instTyVar) <- (ty as GenericsTy)) {
                if (!containsTyVar(argPack.tyVarsToSolve, instTyVar)) {
                    mapIdx++
                    continue
                }
                for (upper in tyVar.value.upperBounds) {
                    let instUpper = tyMgr.InstOf(upper)
                    if (!containsTy(instTyVar.upperBounds, instUpper)) {
                        instTyVar.upperBounds.add(instUpper)
                    }
                    if ((let Some(instBlames) <- gcBlamesInst) &&
                        (let Some(upperToBlames) <- gcBlames.get(Ptr<Ty>(tyVar.value)))) {
                        if (let Some(sourceBlames) <- upperToBlames.get(Ptr<Ty>(upper))) {
                            let instTyVarKey = Ptr<Ty>(instTyVar)
                            if (!instBlames.contains(instTyVarKey)) {
                                instBlames[instTyVarKey] = HashMap<Ptr<Ty>, HashSet<Node>>()
                            }
                            let copiedBlames = HashSet<Node>()
                            for (node in sourceBlames) {
                                copiedBlames.add(node)
                            }
                            instBlames[instTyVarKey][Ptr<Ty>(instUpper)] = copiedBlames
                        }
                    }
                }
            }
            mapIdx++
        }
    }

    private func AddBoundBlames(entries: ArrayList<TyBlameEntry>, ty: Ty, blames: BlameSet): Unit {
        for (entry in entries) {
            if (Ptr<Ty>(entry.ty) == Ptr<Ty>(ty)) {
                for (blame in blames.values) {
                    entry.blames.Add(blame)
                }
                return
            }
        }
        entries.add(TyBlameEntry(ty, blames: blames.Clone()))
    }

    private func TrackBound(ty: Ty, snapshot: Option<ArrayList<TyBlameEntry>>): Tracked {
        if (let Some(entries) <- snapshot) {
            for (entry in entries) {
                if (Ptr<Ty>(entry.ty) == Ptr<Ty>(ty)) { return Tracked(ty, blames: entry.blames) }
            }
        }
        return Tracked(ty)
    }

    private static func Unify(syn: LocalTypeArgumentSynthesis, newCMS: ConstraintWithMemos, argTTy: Tracked,
        paramTTy: Tracked, consume!: Bool = false):
        (ConstraintWithMemos, SolvingErrInfo) {
        let dummyArgPack = LocTyArgSynArgPack()
        for (tyVar in syn.argPack.tyVarsToSolve) {
            dummyArgPack.tyVarsToSolve.add(tyVar)
        }
        let res = ConstraintWithMemos()
        var msg = SolvingErrInfo()
        for (cm in newCMS.values) {
            let newSynIns = LocalTypeArgumentSynthesis(syn.tyMgr, dummyArgPack, syn.gcBlames,
                needDiagMsg: syn.needDiagMsg)
            newSynIns.cms = ConstraintWithMemos()
            newSynIns.cms.Add(if (consume) { cm } else { cm.Clone() })
            newSynIns.deterministic = syn.deterministic
            if (newSynIns.UnifyOne(argTTy, paramTTy)) {
                res.values.add(all: newSynIns.cms.values)
            } else {
                match (msg.style) {
                    case SolvingErrStyle.DEFAULT => msg = newSynIns.errMsg
                    case _ => ()
                }
            }
        }
        return (res, msg)
    }

    private func UnifyAndTrim(curCMS: ConstraintWithMemos, argTTy: Tracked, paramTTy: Tracked): Bool {
        let unified = LocalTypeArgumentSynthesis.Unify(this, curCMS, argTTy, paramTTy)
        MaybeSetErrMsg(unified[1])
        return VerifyAndSetCMS(unified[0])
    }

    private func VerifyAndSetCMS(newCMS: ConstraintWithMemos): Bool {
        if (!cms.IsEmpty() && newCMS.IsEmpty()) {
            cms = ConstraintWithMemos()
            return false
        }
        cms = newCMS
        return true
    }

    private func UnifyOne(argTTy: Tracked, paramTTy: Tracked): Bool {
        let argTy = argTTy.ty
        let paramTy = paramTTy.ty
        if (tyMgr.IsCopyInterface(paramTy) && tyMgr.IsModalCopyType(argTy)) { return true }
        if (cms.Size() != 1) {
            return false
        }
        if (refEq(argTy, paramTy)) {
            return true
        }
        if (argTy.IsQuest() || paramTy.IsQuest()) {
            return true
        }
        if ((paramTy as IntersectionTy).isSome()) {
            return UnifyParamIntersectionTy(argTTy, paramTTy)
        } else if ((argTy as IntersectionTy).isSome()) {
            return UnifyArgIntersectionTy(argTTy, paramTTy)
        } else if ((argTy as UnionTy).isSome()) {
            return UnifyArgUnionTy(argTTy, paramTTy)
        } else if ((paramTy as UnionTy).isSome()) {
            return UnifyParamUnionTy(argTTy, paramTTy)
        }

        let memo = cms.values[0].memo
        if (memo.Contains(argTy, paramTy)) {
            return true
        }
        var hasPlaceholder = false
        if (let Some(paramVar) <- (paramTy as GenericsTy)) {
            if (paramVar.isPlaceholder) {
                hasPlaceholder = true
            }
        }
        if (let Some(argVar) <- (argTy as GenericsTy)) {
            if (argVar.isPlaceholder) {
                hasPlaceholder = true
            }
        }
        if (hasPlaceholder) {
            memo.Add(argTy, paramTy)
            return UnifyTyVar(argTTy, paramTTy)
        }
        if (CountOptionNestedLevel(paramTy) > CountOptionNestedLevel(argTy)) {
            if (paramTy.typeArgs.size != 1) {
                return false
            }
            if (argTy.IsCoreOptionType() && paramTy.IsCoreOptionType()) {
                memo.Add(argTy, paramTy)
                if (argTy.typeArgs.size != 1) {
                    return false
                }
                return UnifyOne(Tracked(argTy.typeArgs[0], blames: argTTy.blames),
                    Tracked(paramTy.typeArgs[0], blames: paramTTy.blames))
            }
            memo.Add(argTy, paramTy)
            return UnifyOne(argTTy, Tracked(paramTy.typeArgs[0], blames: paramTTy.blames))
        }
        if (argTy.IsGeneric() || paramTy.IsGeneric()) {
            return UnifyContextTyVar(argTTy, paramTTy)
        } else if (paramTy.IsNominal() && argTy.IsNominal()) {
            return UnifyNominal(argTTy, paramTTy)
        } else if (argTy.IsBuiltin() && paramTy.IsInterface()) {
            return UnifyBuiltInExtension(argTTy, paramTTy)
        } else if (paramTy.IsPrimitive() && argTy.IsPrimitive()) {
            if (let Some(argPrimitive) <- (argTy as PrimitiveTy)) {
                if (let Some(paramPrimitive) <- (paramTy as PrimitiveTy)) {
                    return UnifyPrimitiveTy(argPrimitive, paramPrimitive)
                }
            }
            return false
        } else if ((argTy.IsArray() && paramTy.IsArray()) || (argTy.IsPointer() && paramTy.IsPointer())) {
            return UnifyBuiltInTy(argTTy, paramTTy)
        } else if (argTy.IsFunc() && paramTy.IsFunc()) {
            return UnifyFuncTy(argTTy, paramTTy)
        } else if (argTy.IsTuple() && paramTy.IsTuple()) {
            return UnifyTupleTy(argTTy, paramTTy)
        }
        return tyMgr.IsSubtype(argTy, paramTy)
    }

    private func UnifyTyVar(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (cms.Size() != 1) {
            return false
        }
        let argTy = argTTy.ty
        let paramTy = paramTTy.ty
        if (let Some(paramVar) <- (paramTy as GenericsTy)) {
            if (paramVar.isPlaceholder) {
                var lb = normalizeInferredTy(argTy)
                var ub: Ty = TypeManager.GetInvalidTy()
                if (lb.IsNothing()) {
                    cms.values[0].hasNothingTy = true
                } else if (lb.IsAny()) {
                    cms.values[0].hasAnyTy = true
                }
                if (deterministic && tyMgr.IsUsableInferenceBound(paramVar, lb) && IsGreedySolution(paramVar, lb, false)) {
                    ub = lb
                    let eq = cms.values[0].constraint.GetOrCreate(paramVar).eq
                    if (eq.IsEmpty()) {
                        eq.Add(lb)
                    }
                }
                curTyVar = Some(paramVar)
                return UnifyTyVarCollectConstraints(paramVar, Tracked(lb, blames: argTTy.blames), Tracked(ub))
            }
        }
        if (let Some(argVar) <- (argTy as GenericsTy)) {
            if (argVar.isPlaceholder) {
                var ub = normalizeInferredTy(paramTy)
                var lb: Ty = TypeManager.GetInvalidTy()
                if (ub.IsNothing()) {
                    cms.values[0].hasNothingTy = true
                } else if (ub.IsAny()) {
                    cms.values[0].hasAnyTy = true
                }
                if (deterministic && tyMgr.IsUsableInferenceBound(argVar, ub) && IsGreedySolution(argVar, ub, true)) {
                    lb = ub
                    let eq = cms.values[0].constraint.GetOrCreate(argVar).eq
                    if (eq.IsEmpty()) {
                        eq.Add(ub)
                    }
                }
                curTyVar = Some(argVar)
                return UnifyTyVarCollectConstraints(argVar, Tracked(lb), Tracked(ub, blames: paramTTy.blames))
            }
        }
        return false
    }

    private func UnifyTyVarCollectConstraints(tyVar: GenericsTy, lbTTy: Tracked, ubTTy: Tracked): Bool {
        if (cms.Size() != 1) {
            return false
        }
        let lb = lbTTy.ty
        let ub = ubTTy.ty
        let usableLower = Ty.IsTyCorrect(lb) && tyMgr.IsUsableInferenceBound(tyVar, lb)
        let usableUpper = Ty.IsTyCorrect(ub) && tyMgr.IsUsableInferenceBound(tyVar, ub)
        let c = cms.values[0].constraint
        if (usableLower) {
            let bounds = c.GetOrCreate(tyVar)
            bounds.lbs.Add(lb)
            if (needDiagMsg) { AddBoundBlames(bounds.lb2Blames, lb, lbTTy.blames) }
        }
        if (usableUpper) {
            let bounds = c.GetOrCreate(tyVar)
            bounds.ubs.Add(ub)
            if (needDiagMsg) { AddBoundBlames(bounds.ub2Blames, ub, ubTTy.blames) }
        }

        if (usableLower) {
            let tyVarBounds = c.GetOrCreate(tyVar)
            let ubs = tyVarBounds.ubs.Clone()
            let ubBlames: Option<ArrayList<TyBlameEntry>> =
                if (needDiagMsg) { Some(cloneTyBlameEntries(tyVarBounds.ub2Blames)) } else { None }
            var lbTy = lb
            if (!deterministic) {
                let joinRes = JoinAsVisibleTy(tyMgr, tyVarBounds.lbs,
                    ignoredTyVars: ToTySet(argPack.tyVarsToSolve))
                let (joinErr, joinedLb) = SetJoinedType(lbTy, joinRes)
                if (joinErr.isNone() && !joinedLb.IsAny()) {
                    lbTy = joinedLb
                }
            }
            for (ub0 in ubs.values) {
                let upper = TrackBound(ub0, ubBlames)
                if (!UnifyAndTrim(cms, Tracked(lbTy, blames: lbTTy.blames), upper)) {
                    if (needDiagMsg) {
                        MaybeSetErrMsg(MakeMsgConflictingConstraints(tyVar, ArrayList<Tracked>([lbTTy]),
                            ArrayList<Tracked>([upper])))
                    }
                    return false
                }
            }
            if (deterministic && !tyMgr.TyVarHasNoSum(tyVar)) {
                if (!lb.IsNothing() && !tyVarBounds.sum.Contains(lb)) {
                    return false
                }
            }
        }
        if (usableUpper) {
            let tyVarBounds = c.GetOrCreate(tyVar)
            let lbs = tyVarBounds.lbs.Clone()
            let lbBlames: Option<ArrayList<TyBlameEntry>> =
                if (needDiagMsg) { Some(cloneTyBlameEntries(tyVarBounds.lb2Blames)) } else { None }
            for (lb0 in lbs.values) {
                let lower = TrackBound(lb0, lbBlames)
                if (!UnifyAndTrim(cms, lower, ubTTy)) {
                    if (needDiagMsg) {
                        MaybeSetErrMsg(MakeMsgConflictingConstraints(tyVar, ArrayList<Tracked>([lower]),
                            ArrayList<Tracked>([ubTTy])))
                    }
                    return false
                }
            }
        }
        if (deterministic && !tyMgr.TyVarHasNoSum(tyVar)) {
            let bounds = c.GetOrCreate(tyVar)
            if (!bounds.eq.IsEmpty() && !bounds.eq.values[0].IsNothing() && !bounds.sum.Contains(bounds.eq.values[0])) {
                return false
            }
        }
        return true
    }

    private func UnifyContextTyVar(argTTy: Tracked, paramTTy: Tracked): Bool {
        let argTy = argTTy.ty
        let paramTy = paramTTy.ty
        if (refEq(argTy, paramTy)) {
            return true
        }
        if (let Some(argVar) <- (argTy as GenericsTy)) {
            if (!argVar.isPlaceholder) {
                if (argVar.upperBounds.isEmpty()) {
                    return UnifyOne(Tracked(tyMgr.GetAnyTy()), paramTTy)
                }
                let ubTy = if (argVar.upperBounds.size == 1) {
                    argVar.upperBounds[0]
                } else {
                    tyMgr.GetIntersectionTy(argVar.upperBounds.toArray())
                }
                return UnifyOne(Tracked(ubTy, blames: argTTy.blames), paramTTy)
            }
        }
        if (let Some(paramVar) <- (paramTy as GenericsTy)) {
            if (!paramVar.isPlaceholder) {
                return false
            }
        }
        return false
    }

    private func IsGreedySolution(tyVar: GenericsTy, bound: Ty, isUpperbound: Bool): Bool {
        let tyParam = bound.IsGeneric() && !bound.IsPlaceholder()
        var outerTyVar = false
        if (let Some(boundVar) <- (bound as GenericsTy)) {
            outerTyVar = boundVar.isPlaceholder &&
                tyMgr.ScopeDepthOfTyVar(boundVar) <= tyMgr.ScopeDepthOfTyVar(tyVar)
        }
        var finalClass = false
        if (isUpperbound) {
            if (let Some(classTy) <- (bound as ClassTy)) {
                if (let Some(classDecl) <- classTy.declPtr) {
                    finalClass = !IsInheritableClass(classDecl)
                }
            }
        }
        let finalType = finalClass ||
            (!bound.IsGeneric() && !bound.IsClassLike() && !bound.IsAny() && !bound.IsNothing())
        let anyOrNothing = (bound.IsAny() && !isUpperbound) || (bound.IsNothing() && isUpperbound)
        return tyParam || outerTyVar || finalType || anyOrNothing
    }

    private func UpdateIdealTysInConstraints(targetTy: Ty): Unit {
        if (cms.Size() != 1) {
            return
        }
        if (let Some(tyVar) <- curTyVar) {
            let bounds = cms.values[0].constraint.GetOrCreate(tyVar)
            ReplaceIdealTyInSet(bounds.lbs, targetTy)
            ReplaceIdealTyInSet(bounds.ubs, targetTy)
        }
    }

    private func ReplaceIdealTyInSet(tys: TySet, targetTy: Ty): Unit {
        var idx: Int64 = 0
        while (idx < tys.values.size) {
            if ((tys.values[idx].kind == TypeKind.TYPE_IDEAL_INT && targetTy.IsInteger()) ||
                (tys.values[idx].kind == TypeKind.TYPE_IDEAL_FLOAT && targetTy.IsFloating())) {
                tys.values[idx] = targetTy
            }
            idx++
        }
    }

    private func UnifyParamIntersectionTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(paramTy) <- (paramTTy.ty as IntersectionTy)) {
            for (candidate in paramTy.tys) {
                if (!UnifyAndTrim(cms, argTTy, Tracked(candidate, blames: paramTTy.blames))) {
                    return false
                }
            }
            return true
        }
        return false
    }

    private func UnifyArgIntersectionTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(argTy) <- (argTTy.ty as IntersectionTy)) {
            if (argTy.tys.isEmpty()) {
                return UnifyOne(Tracked(tyMgr.GetAnyTy()), paramTTy)
            } else if (argTy.tys.size == 1) {
                return UnifyOne(Tracked(argTy.tys[0], blames: argTTy.blames), paramTTy)
            }
            let res = ConstraintWithMemos()
            for (candidate in argTy.tys) {
                let unified = LocalTypeArgumentSynthesis.Unify(this, cms,
                    Tracked(candidate, blames: argTTy.blames), paramTTy)
                MaybeSetErrMsg(unified[1])
                res.AddAll(unified[0])
                if (deterministic && !res.IsEmpty()) {
                    break
                }
            }
            return VerifyAndSetCMS(res)
        }
        return false
    }

    private func UnifyParamUnionTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(paramTy) <- (paramTTy.ty as UnionTy)) {
            if (paramTy.tys.isEmpty()) {
                return argTTy.ty.IsNothing()
            } else if (paramTy.tys.size == 1) {
                return UnifyOne(argTTy, Tracked(paramTy.tys[0], blames: paramTTy.blames))
            }
            let res = ConstraintWithMemos()
            for (candidate in paramTy.tys) {
                let unified = LocalTypeArgumentSynthesis.Unify(this, cms, argTTy,
                    Tracked(candidate, blames: paramTTy.blames))
                MaybeSetErrMsg(unified[1])
                res.AddAll(unified[0])
                if (deterministic && !res.IsEmpty()) {
                    break
                }
            }
            return VerifyAndSetCMS(res)
        }
        return false
    }

    private func UnifyArgUnionTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(argTy) <- (argTTy.ty as UnionTy)) {
            for (candidate in argTy.tys) {
                if (!UnifyAndTrim(cms, Tracked(candidate, blames: argTTy.blames), paramTTy)) {
                    return false
                }
            }
            return true
        }
        return false
    }

    private func UnifyFuncTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(argTy) <- (argTTy.ty as FuncTy)) {
            if (let Some(paramTy) <- (paramTTy.ty as FuncTy)) {
                if (argTy.paramTys.size != paramTy.paramTys.size) {
                    return false
                }
                for (idx in 0..argTy.paramTys.size) {
                    if (!UnifyAndTrim(cms, Tracked(paramTy.paramTys[idx], blames: paramTTy.blames),
                        Tracked(argTy.paramTys[idx], blames: argTTy.blames))) {
                        return false
                    }
                }
                return UnifyAndTrim(cms, Tracked(argTy.retTy, blames: argTTy.blames),
                    Tracked(paramTy.retTy, blames: paramTTy.blames))
            }
        }
        return false
    }

    private func UnifyTupleTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (let Some(argTy) <- (argTTy.ty as TupleTy)) {
            if (let Some(paramTy) <- (paramTTy.ty as TupleTy)) {
                if (argTy.typeArgs.size != paramTy.typeArgs.size) {
                    return false
                }
                for (idx in 0..argTy.typeArgs.size) {
                    if (!UnifyAndTrim(cms, Tracked(argTy.typeArgs[idx], blames: argTTy.blames),
                        Tracked(paramTy.typeArgs[idx], blames: paramTTy.blames))) {
                        return false
                    }
                }
                return true
            }
        }
        return false
    }

    private func UnifyBuiltInTy(argTTy: Tracked, paramTTy: Tracked): Bool {
        if (argTTy.ty.typeArgs.size != 1 || paramTTy.ty.typeArgs.size != 1) {
            return false
        }
        return UnifyOne(Tracked(argTTy.ty.typeArgs[0], blames: argTTy.blames),
            Tracked(paramTTy.ty.typeArgs[0], blames: paramTTy.blames)) &&
            UnifyOne(Tracked(paramTTy.ty.typeArgs[0], blames: paramTTy.blames),
                Tracked(argTTy.ty.typeArgs[0], blames: argTTy.blames))
    }

    private func UnifyNominal(argTTy: Tracked, paramTTy: Tracked): Bool {
        let promoted = Promotion(tyMgr).Promote(argTTy.ty, paramTTy.ty)
        if (promoted.IsEmpty()) {
            return false
        }
        let res = ConstraintWithMemos()
        for (candidate in promoted.values) {
            if (!Ty.IsTyCorrect(candidate)) {
                continue
            }
            if (candidate.typeArgs.size != paramTTy.ty.typeArgs.size) {
                continue
            }
            var currentCms = cms.Clone()
            for (idx in 0..candidate.typeArgs.size) {
                let needNominalDiag = needDiagMsg && match (errMsg.style) {
                    case SolvingErrStyle.DEFAULT => true
                    case _ => false
                }
                if (needNominalDiag) {
                    let unified = LocalTypeArgumentSynthesis.Unify(this, currentCms,
                        Tracked(candidate.typeArgs[idx], blames: argTTy.blames),
                        Tracked(paramTTy.ty.typeArgs[idx], blames: paramTTy.blames))
                    errMsg = unified[1]
                    let unifiedBack = LocalTypeArgumentSynthesis.Unify(this, unified[0],
                        Tracked(paramTTy.ty.typeArgs[idx], blames: paramTTy.blames),
                        Tracked(candidate.typeArgs[idx], blames: argTTy.blames))
                    currentCms = unifiedBack[0]
                    MaybeSetErrMsg(unifiedBack[1])
                } else {
                    currentCms = LocalTypeArgumentSynthesis.Unify(this, currentCms,
                        Tracked(candidate.typeArgs[idx], blames: argTTy.blames),
                        Tracked(paramTTy.ty.typeArgs[idx], blames: paramTTy.blames))[0]
                    currentCms = LocalTypeArgumentSynthesis.Unify(this, currentCms,
                        Tracked(paramTTy.ty.typeArgs[idx], blames: paramTTy.blames),
                        Tracked(candidate.typeArgs[idx], blames: argTTy.blames))[0]
                }
            }
            res.AddAll(currentCms)
            if (deterministic && !res.IsEmpty()) {
                break
            }
        }
        if (!res.IsEmpty()) {
            cms = res
            errMsg = SolvingErrInfo()
        }
        return cms.IsEmpty() || !res.IsEmpty()
    }

    private func UnifyBuiltInExtension(argTTy: Tracked, paramTTy: Tracked): Bool {
        return UnifyNominal(argTTy, paramTTy)
    }

    private func UnifyPrimitiveTy(argTy: PrimitiveTy, paramTy: PrimitiveTy): Bool {
        if (!tyMgr.IsSubtype(argTy, paramTy)) {
            return false
        }
        if (argTy.IsIdeal() && !paramTy.IsIdeal()) {
            UpdateIdealTysInConstraints(paramTy)
        } else if (paramTy.IsIdeal() && !argTy.IsIdeal()) {
            UpdateIdealTysInConstraints(argTy)
        }
        return true
    }

    private func SolveCurrentConstraints(allowPartial!: Bool = false): Option<TypeSubst> {
        let substs = TypeSubsts()
        for (cm in cms.values) {
            let subst = TypeSubst()
            let graph = TyVarConstraintGraph(cm.constraint, argPack.tyVarsToSolve, tyMgr)
            var candidateValid = true
            while (true) {
                let nextConstraints = graph.TopoOnce(cm.constraint)
                if (nextConstraints.entries.isEmpty()) {
                    break
                }
                let substitutedConstraints = ApplyTypeSubstForCS(subst, nextConstraints)
                if (let Some(solved) <- FindSolution(substitutedConstraints, cm.hasNothingTy, cm.hasAnyTy)) {
                    graph.ApplyTypeSubst(solved)
                    MergeTypeSubst(subst, solved)
                } else {
                    candidateValid = false
                    break
                }
            }
            if (candidateValid && (allowPartial || !HasUnsolvedTyVars(subst))) {
                substs.Insert(subst)
            }
        }
        if (!substs.IsEmpty()) {
            errMsg = SolvingErrInfo()
        }
        return GetBestSolution(substs, allowPartial: allowPartial)
    }

    private func FindSolution(thisM: Constraint, hasNothingTy: Bool, hasAnyTy: Bool): Option<TypeSubst> {
        let thisSubst = TypeSubst()
        var current = cloneConstraint(thisM)
        var newInfo = true
        var msg = SolvingErrInfo()
        while (newInfo) {
            newInfo = false
            let tyVarsOfThisM = ArrayList<GenericsTy>()
            for (entry in current.entries) {
                tyVarsOfThisM.add(entry.tyVar)
            }
            var idx: Int64 = 0
            while (idx < current.entries.size) {
                let entry = current.entries[idx]
                if (needDiagMsg && entry.bounds.lbs.IsEmpty() && entry.bounds.ubs.IsEmpty()) {
                    msg = MakeMsgNoConstraint(entry.tyVar)
                    break
                }
                let joinRes = JoinAsVisibleTy(tyMgr, entry.bounds.lbs, ignoredTyVars: ToTySet(tyVarsOfThisM))
                let (_, joinedTy) = SetJoinedType(TypeManager.GetInvalidTy(), joinRes)
                var tyJ = joinedTy
                var tyM = MeetUpperBounds(entry.tyVar, entry.bounds.ubs, tyVarsOfThisM) ??
                    TypeManager.GetInvalidTy()
                let validAnyTy = hasAnyTy || (deterministic && entry.bounds.ubs.Contains(tyMgr.GetAnyTy()))
                let validNothingTy = hasNothingTy ||
                    (deterministic && entry.bounds.lbs.Contains(TypeManager.GetNothingTy()))
                if (IsValidSolution(tyJ, validNothingTy, validAnyTy)) {
                    thisSubst.Put(entry.tyVar, tyJ)
                    current.entries.remove(at: idx)
                    newInfo = true
                    continue
                } else if (tyJ.HasIdealTy() && !tyM.IsNumeric()) {
                    tyJ = tyMgr.ReplaceIdealTy(tyJ)
                    thisSubst.Put(entry.tyVar, tyJ)
                    current.entries.remove(at: idx)
                    newInfo = true
                    continue
                } else if (IsValidSolution(tyM, validNothingTy, validAnyTy)) {
                    thisSubst.Put(entry.tyVar, tyM)
                    current.entries.remove(at: idx)
                    newInfo = true
                    continue
                } else if (tyM.HasIdealTy()) {
                    tyM = tyMgr.ReplaceIdealTy(tyM)
                    thisSubst.Put(entry.tyVar, tyM)
                    current.entries.remove(at: idx)
                    newInfo = true
                    continue
                } else if (needDiagMsg) {
                    let lbSt = StableTys(entry.bounds.lbs)
                    let ubSt = StableTys(entry.bounds.ubs)
                    let lbs = ArrayList<Tracked>()
                    for (lb in lbSt.values) {
                        var blames = BlameSet()
                        for (blameEntry in entry.bounds.lb2Blames) {
                            if (Ptr<Ty>(blameEntry.ty) == Ptr<Ty>(lb)) {
                                blames = blameEntry.blames.Clone()
                                break
                            }
                        }
                        lbs.add(Tracked(lb, blames: blames))
                    }
                    let ubs = ArrayList<Tracked>()
                    for (ub in ubSt.values) {
                        var blames = BlameSet()
                        for (blameEntry in entry.bounds.ub2Blames) {
                            if (Ptr<Ty>(blameEntry.ty) == Ptr<Ty>(ub)) {
                                blames = blameEntry.blames.Clone()
                                break
                            }
                        }
                        ubs.add(Tracked(ub, blames: blames))
                    }
                    msg = MakeMsgConflictingConstraints(entry.tyVar, lbs, ubs)
                }
                idx++
            }
            current = ApplyTypeSubstForCS(thisSubst, current)
        }
        match (errMsg.style) {
            case SolvingErrStyle.DEFAULT => errMsg = msg
            case _ => ()
        }
        return thisSubst
    }

    private func MergeTypeSubst(target: TypeSubst, source: TypeSubst): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < source.entries.size) {
            target.Put(source.entries.KeyAt(mapIdx).value, source.entries.ValueAt(mapIdx))
            mapIdx++
        }
    }

    private func DoesCSCoverAllTyVars(m: Constraint): Bool {
        for (tyVar in argPack.tyVarsToSolve) {
            var covered = false
            for (entry in m.entries) {
                if (SameTy(entry.tyVar, tyVar) && (!entry.bounds.lbs.IsEmpty() || !entry.bounds.ubs.IsEmpty())) {
                    covered = true
                    break
                }
            }
            if (!covered) {
                return false
            }
        }
        return true
    }

    private func GetBestSolution(substs: TypeSubsts, allowPartial!: Bool = false): Option<TypeSubst> {
        if (substs.values.isEmpty() || argPack.tyVarsToSolve.isEmpty()) {
            return None
        }
        if (substs.values.size == 1) {
            return substs.values[0].Clone()
        }
        let candidates = ArrayList<TypeSubst>()
        let maximals = ArrayList<Bool>()
        for (subst in substs.values) {
            candidates.add(subst.Clone())
            maximals.add(true)
        }
        if (allowPartial) {
            let unsolvedCount = ArrayList<Int64>()
            for (tySub in candidates) {
                unsolvedCount.add(CountUnsolvedTyVars(tySub))
            }
            var minCount = unsolvedCount[0]
            for (count in unsolvedCount) {
                if (count < minCount) {
                    minCount = count
                }
            }
            for (idx in 0..unsolvedCount.size) {
                if (unsolvedCount[idx] > minCount) {
                    maximals[idx] = false
                }
            }
        }
        for (tyVar in argPack.tyVarsToSolve) {
            CompareCandidates(tyVar, candidates, maximals)
        }
        if (let Some(idx) <- GetBestIndex(maximals)) {
            return candidates[idx].Clone()
        }
        return None
    }

    private func CompareCandidates(tyVar: GenericsTy, candidates: ArrayList<TypeSubst>, maximals: ArrayList<Bool>): Unit {
        for (idx in 0..candidates.size) {
            if (!maximals[idx]) {
                continue
            }
            let tyI = tyMgr.GetInstantiatedTy(tyVar, candidates[idx])
            for (nextIdx in (idx + 1)..candidates.size) {
                if (!maximals[nextIdx]) {
                    continue
                }
                let tyJ = tyMgr.GetInstantiatedTy(tyVar, candidates[nextIdx])
                if (tyI.IsNumeric() && tyJ.IsNumeric()) {
                    let res = CompareIntAndFloat(tyI, tyJ)
                    if (res == ComparisonRes.GT) {
                        maximals[idx] = false
                    } else if (res == ComparisonRes.LT) {
                        maximals[nextIdx] = false
                    }
                } else {
                    let iSubJ = tyMgr.IsSubtype(tyI, tyJ)
                    let jSubI = tyMgr.IsSubtype(tyJ, tyI)
                    if (jSubI && !iSubJ) {
                        maximals[idx] = false
                    } else if (iSubJ && !jSubI) {
                        maximals[nextIdx] = false
                    }
                }
                if (!maximals[idx]) {
                    break
                }
            }
        }
    }

    private func GetBestIndex(maximals: ArrayList<Bool>): Option<Int64> {
        let res = ArrayList<Int64>()
        for (idx in 0..maximals.size) {
            if (maximals[idx]) {
                res.add(idx)
            }
        }
        if (res.size == 1) {
            return res[0]
        }
        return None
    }

    private func ResetIdealTypesInSubst(m: TypeSubst): TypeSubst {
        let res = TypeSubst()
        var mapIdx: Int64 = 0
        while (mapIdx < m.entries.size) {
            res.Put(m.entries.KeyAt(mapIdx).value, tyMgr.ReplaceIdealTy(m.entries.ValueAt(mapIdx)))
            mapIdx++
        }
        return res
    }

    private func ApplyTypeSubstForCS(typeMapping: TypeSubst, input: Constraint): Constraint {
        if (typeMapping.IsEmpty()) {
            return cloneConstraint(input)
        }
        let out = Constraint()
        for (entry in input.entries) {
            let bounds = TyVarBounds()
            for (lower in entry.bounds.lbs.values) {
                let newLower = tyMgr.GetInstantiatedTy(lower, typeMapping)
                bounds.lbs.Add(newLower)
                for (blameEntry in entry.bounds.lb2Blames) {
                    if (Ptr<Ty>(blameEntry.ty) == Ptr<Ty>(lower)) {
                        bounds.lb2Blames.add(TyBlameEntry(newLower, blames: blameEntry.blames.Clone()))
                        break
                    }
                }
            }
            for (upper in entry.bounds.ubs.values) {
                let newUpper = tyMgr.GetInstantiatedTy(upper, typeMapping)
                bounds.ubs.Add(newUpper)
                for (blameEntry in entry.bounds.ub2Blames) {
                    if (Ptr<Ty>(blameEntry.ty) == Ptr<Ty>(upper)) {
                        bounds.ub2Blames.add(TyBlameEntry(newUpper, blames: blameEntry.blames.Clone()))
                        break
                    }
                }
            }
            out.entries.add(ConstraintEntry(entry.tyVar, bounds: bounds))
        }
        return out
    }

    private func MeetUpperBounds(tyVar: GenericsTy, ubs: TySet, ignoredTyVars: ArrayList<GenericsTy>): Option<Ty> {
        if (ubs.values.isEmpty()) {
            return None
        }
        let tysWithoutTyVar = TySet()
        let tysWithTyVar = TySet()
        for (upper in ubs.values) {
            if (upper.Contains(tyVar)) {
                tysWithTyVar.Add(upper)
            } else {
                tysWithoutTyVar.Add(upper)
            }
        }
        var resultOpt = MeetTypes(tysWithoutTyVar, ignoredTyVars)
        if (tysWithTyVar.IsEmpty()) {
            return resultOpt
        }
        if (let Some(result) <- resultOpt) {
            let subst = TypeSubst()
            subst.Put(tyVar, result)
            let instantiated = TySet()
            instantiated.Add(result)
            for (upperWithTyVar in tysWithTyVar.values) {
                instantiated.Add(tyMgr.GetInstantiatedTy(upperWithTyVar, subst))
            }
            resultOpt = MeetTypes(instantiated, ignoredTyVars)
        }
        return resultOpt
    }

    private func MeetTypes(values: TySet, ignoredTyVars: ArrayList<GenericsTy>): Option<Ty> {
        if (values.values.isEmpty()) {
            return None
        }
        let meetRes = MeetAsVisibleTy(tyMgr, values, ignoredTyVars: ToTySet(ignoredTyVars))
        let (_, metTy) = SetMetType(TypeManager.GetInvalidTy(), meetRes)
        return Some(metTy)
    }

    private func IsValidSolution(ty: Ty, hasNothingTy: Bool, hasAnyTy: Bool): Bool {
        // Mirror C++ LocalTypeArgumentSynthesis::IsValidSolution
        // (src/Sema/LocalTypeArgumentSynthesis.cpp:833-839).
        var solution = !ty.HasInvalidTy() && !ty.IsNothing() && !ty.IsAny() && !ty.HasIdealTy() && !ty.IsCType()
        solution = solution || (hasNothingTy && ty.IsNothing())
        solution = solution || (hasAnyTy && ty.IsAny())
        return solution
    }

    private func MakeMsgConflictingConstraints(tyVar: GenericsTy, lbTTys: ArrayList<Tracked>,
        ubTTys: ArrayList<Tracked>): SolvingErrInfo {
        let ret = SolvingErrInfo()
        ret.style = SolvingErrStyle.CONFLICTING_CONSTRAINTS
        ret.tyVar = Some(tyVar)
        for (tty in lbTTys) {
            ret.lbs.add(tty.ty)
            ret.blames.add(tty.blames.Clone())
        }
        for (tty in ubTTys) {
            ret.ubs.add(tty.ty)
            ret.blames.add(tty.blames.Clone())
        }
        return ret
    }

    private func MakeMsgNoConstraint(tyVar: GenericsTy): SolvingErrInfo {
        let ret = SolvingErrInfo()
        ret.style = SolvingErrStyle.NO_CONSTRAINT
        ret.tyVar = Some(tyVar)
        return ret
    }

    private func MakeMsgMismatchedArg(blame: Blame): SolvingErrInfo {
        let ret = SolvingErrInfo()
        ret.style = SolvingErrStyle.ARG_MISMATCH
        let blames = BlameSet()
        blames.Add(blame)
        ret.blames.add(blames)
        return ret
    }

    private func MakeMsgMismatchedRet(blame: Blame): SolvingErrInfo {
        let ret = SolvingErrInfo()
        ret.style = SolvingErrStyle.RET_MISMATCH
        let blames = BlameSet()
        blames.Add(blame)
        ret.blames.add(blames)
        return ret
    }

    private func MaybeSetErrMsg(s: SolvingErrInfo): Unit {
        let shouldSet = needDiagMsg && match (errMsg.style) {
            case SolvingErrStyle.DEFAULT => true
            case _ => false
        }
        if (shouldSet) {
            errMsg = s
        }
    }

    private func normalizeInferredTy(ty: Ty): Ty {
        if (let Some(thisTy) <- (ty as ClassThisTy)) {
            if (let Some(decl) <- thisTy.declPtr) {
                return tyMgr.GetClassTy(decl, thisTy.typeArgs.toArray())
            }
        }
        return ty
    }
}

private func cloneTyBlameEntries(entries: ArrayList<TyBlameEntry>): ArrayList<TyBlameEntry> {
    let out = ArrayList<TyBlameEntry>()
    for (entry in entries) {
        out.add(TyBlameEntry(entry.ty, blames: entry.blames.Clone()))
    }
    return out
}

private func cloneConstraint(cst: Constraint): Constraint {
    let out = Constraint()
    for (entry in cst.entries) {
        out.entries.add(ConstraintEntry(entry.tyVar, bounds: entry.bounds.Clone()))
    }
    return out
}
