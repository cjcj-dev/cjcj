package cjcj::sema

import std.collection.*
import cjcj::ast.*
public import cjcj::ast.{TypeSubst, SubstOrderedMap, SubstitutionCacheKey}
import cjcj::ast.TyVarEnv
import cjcj::utils.{CJC_ASSERT, PData, VersionID}

public enum BlameStyle {
    | ARGUMENT
    | RETURN
    | CONSTRAINT
}

private func BlameStyleIndex(style: BlameStyle): Int64 {
    return match (style) {
        case BlameStyle.ARGUMENT => 0
        case BlameStyle.RETURN => 1
        case BlameStyle.CONSTRAINT => 2
    }
}

extend BlameStyle <: Equatable<BlameStyle> {
    public operator func ==(right: BlameStyle): Bool {
        return BlameStyleIndex(this) == BlameStyleIndex(right)
    }

    public operator func !=(right: BlameStyle): Bool {
        return !(this == right)
    }
}

public class Blame {
    public var src: Option<Node> = None
    public var lb: Option<Ty> = None
    public var ub: Option<Ty> = None
    public var style: BlameStyle = BlameStyle.ARGUMENT

    public init() {}

    public init(src!: Option<Node> = None, lb!: Option<Ty> = None, ub!: Option<Ty> = None,
        style!: BlameStyle = BlameStyle.ARGUMENT) {
        this.src = src
        this.lb = lb
        this.ub = ub
        this.style = style
    }

    public func Less(rhs: Blame): Bool {
        if (let Some(rightNode) <- rhs.src) {
            if (let Some(leftNode) <- src) {
                return leftNode.begin < rightNode.begin ||
                    (leftNode.begin == rightNode.begin && leftNode.end < rightNode.end) ||
                    (leftNode.begin == rightNode.begin && leftNode.end == rightNode.end &&
                        leftNode.objectId < rightNode.objectId)
            }
            return true
        }
        return false
    }

    public func ToString(): String {
        let lower = Ty.ToString(lb)
        let upper = Ty.ToString(ub)
        return "${BlameStyleToString(style)}:${lower}<:${upper}"
    }
}

public func BlameStyleToString(style: BlameStyle): String {
    return match (style) {
        case BlameStyle.ARGUMENT => "argument"
        case BlameStyle.RETURN => "return"
        case BlameStyle.CONSTRAINT => "constraint"
    }
}

public type TyVars = ArrayList<GenericsTy>

public class TySet {
    private static let HASH_SET_THRESHOLD: Int64 = 8
    public let values: ArrayList<Ty> = ArrayList<Ty>(0)
    private var data: Option<HashSet<Ptr<Ty>>> = None
    private var log: Option<ArrayList<ArrayList<(Bool, Ty)>>> = None
    private var stashes: Option<ArrayList<ArrayList<ArrayList<(Bool, Ty)>>>> = None
    private var unloggedBaseCount: Int64 = 0

    public init() {}

    public init(values: Array<Ty>) {
        for (ty in values) {
            let _ = insert(ty)
        }
        unloggedBaseCount = this.values.size
    }

    public init(other: TySet) {
        if (!other.values.isEmpty()) {
            values.reserve(other.values.size)
            for (ty in other.values) {
                values.add(ty)
            }
            if (values.size > HASH_SET_THRESHOLD) {
                let set = HashSet<Ptr<Ty>>(values.size * 2)
                for (ty in values) {
                    let _ = set.add(Ptr<Ty>(ty))
                }
                data = Some(set)
            }
        }
        unloggedBaseCount = other.unloggedBaseCount
        if (let Some(otherLog) <- other.log) {
            let copiedLog = ArrayList<ArrayList<(Bool, Ty)>>(otherLog.size)
            for (entries in otherLog) {
                let cloned = ArrayList<(Bool, Ty)>(entries.size)
                for (entry in entries) {
                    cloned.add(entry)
                }
                copiedLog.add(cloned)
            }
            log = Some(copiedLog)
        }
        if (let Some(otherStashes) <- other.stashes) {
            let copiedStashes = ArrayList<ArrayList<ArrayList<(Bool, Ty)>>>(otherStashes.size)
            for (stashGroup in otherStashes) {
                let clonedGroup = ArrayList<ArrayList<(Bool, Ty)>>(stashGroup.size)
                for (stash in stashGroup) {
                    let cloned = ArrayList<(Bool, Ty)>(stash.size)
                    for (entry in stash) {
                        cloned.add(entry)
                    }
                    clonedGroup.add(cloned)
                }
                copiedStashes.add(clonedGroup)
            }
            stashes = Some(copiedStashes)
        }
    }

    public func HasHashSet(): Bool { data.isSome() }
    public func HasTransactionLog(): Bool { log.isSome() }

    public func Add(ty: Ty): Bool {
        if (!insert(ty)) {
            return false
        }
        if (let Some(logList) <- log) {
            logList[logList.size - 1].add((true, ty))
        }
        return true
    }

    public func AddAll(other: TySet): Unit {
        for (ty in other.values) {
            Add(ty)
        }
    }

    public func Contains(ty: Ty): Bool {
        if (let Some(set) <- data) {
            return set.contains(Ptr<Ty>(ty))
        }
        let needle = Ptr<Ty>(ty)
        for (existing in values) {
            if (Ptr<Ty>(existing) == needle) {
                return true
            }
        }
        return false
    }

    public func Remove(ty: Ty): Bool {
        if (!Contains(ty)) {
            return false
        }
        let (logList, _) = ensureTransactional()
        logList[logList.size - 1].add((false, ty))
        return erase(ty)
    }

    public func IsEmpty(): Bool {
        return values.isEmpty()
    }

    public func Size(): Int64 {
        return values.size
    }

    public func Clear(): Unit {
        values.clear()
        data = None
        log = None
        stashes = None
        unloggedBaseCount = 0
    }

    public func Clone(): TySet {
        return TySet(this)
    }

    public func ToString(): String {
        let parts = ArrayList<String>()
        for (ty in values) {
            parts.add(ty.String())
        }
        return "{" + JoinStrings(parts, ", ") + "}"
    }

    public func softClear(): Unit {
        if (values.isEmpty()) {
            return
        }
        let oldValues = ArrayList<Ty>(values.size)
        for (value in values) {
            oldValues.add(value)
        }
        for (value in oldValues) {
            Remove(value)
        }
    }

    public func commit(): Unit {
        let (logList, stashList) = ensureTransactional()
        logList.add(ArrayList<(Bool, Ty)>(0))
        stashList.add(ArrayList<ArrayList<(Bool, Ty)>>(0))
    }

    public func reset(): Unit {
        if (let Some(logList) <- log) {
            CJC_ASSERT(!logList.isEmpty())
            let last = logList[logList.size - 1]
            var idx = last.size - 1
            while (idx >= 0) {
                resetOne(last[idx])
                idx--
            }
            last.clear()
            return
        }
        if (unloggedBaseCount == 0) {
            values.clear()
            data = None
        } else {
            while (values.size > unloggedBaseCount) {
                let removed = values.remove(at: values.size - 1)
                if (let Some(set) <- data) {
                    let _ = set.remove(Ptr<Ty>(removed))
                }
            }
        }
    }

    public func stash(): VersionID {
        let (logList, stashList) = ensureTransactional()
        CJC_ASSERT(!stashList.isEmpty())
        let lastLog = logList[logList.size - 1]
        let currentStashes = stashList[stashList.size - 1]
        let cloned = ArrayList<(Bool, Ty)>(lastLog.size)
        for (entry in lastLog) {
            cloned.add(entry)
        }
        currentStashes.add(cloned)
        reset()
        return currentStashes.size
    }

    public func apply(version: VersionID): Unit {
        if (version == 0) {
            return
        }
        let (_, stashList) = ensureTransactional()
        let versionRaw = version - 1
        let currentStashes = stashList[stashList.size - 1]
        CJC_ASSERT(currentStashes.size > versionRaw)
        for (entry in currentStashes[versionRaw]) {
            applyOne(entry)
        }
    }

    public func resetSoft(): Unit {
        if (let Some(logList) <- log) {
            let stashList = stashes.getOrThrow()
            if (logList.size > 1) {
                stashList.remove(at: stashList.size - 1)
                let newLast = logList[logList.size - 2]
                for (entry in logList[logList.size - 1]) {
                    newLast.add(entry)
                }
                logList.remove(at: logList.size - 1)
            } else {
                stashList[stashList.size - 1].clear()
            }
        }
    }

    public func diff(): Bool {
        if (let Some(logList) <- log) {
            return logList[logList.size - 1].isEmpty()
        }
        return values.size == unloggedBaseCount
    }

    private func ensureTransactional(): (ArrayList<ArrayList<(Bool, Ty)>>, ArrayList<ArrayList<ArrayList<(Bool, Ty)>>>) {
        if ((let Some(existingLog) <- log) && (let Some(existingStashes) <- stashes)) {
            return (existingLog, existingStashes)
        }
        let newLog = ArrayList<ArrayList<(Bool, Ty)>>(1)
        let initialCount = values.size - unloggedBaseCount
        let initialEntries = ArrayList<(Bool, Ty)>(if (initialCount > 0) { initialCount } else { 0 })
        var idx = unloggedBaseCount
        while (idx < values.size) {
            initialEntries.add((true, values[idx]))
            idx++
        }
        newLog.add(initialEntries)
        let newStashes = ArrayList<ArrayList<ArrayList<(Bool, Ty)>>>(1)
        newStashes.add(ArrayList<ArrayList<(Bool, Ty)>>(0))
        log = Some(newLog)
        stashes = Some(newStashes)
        return (newLog, newStashes)
    }

    private func insert(value: Ty): Bool {
        if (let Some(set) <- data) {
            if (!set.add(Ptr<Ty>(value))) {
                return false
            }
            values.add(value)
            return true
        }
        let needle = Ptr<Ty>(value)
        for (existing in values) {
            if (Ptr<Ty>(existing) == needle) {
                return false
            }
        }
        values.add(value)
        if (values.size > HASH_SET_THRESHOLD) {
            let set = HashSet<Ptr<Ty>>(16)
            for (existing in values) {
                let _ = set.add(Ptr<Ty>(existing))
            }
            data = Some(set)
        }
        return true
    }

    private func erase(value: Ty): Bool {
        let needle = Ptr<Ty>(value)
        var idx: Int64 = 0
        while (idx < values.size) {
            if (Ptr<Ty>(values[idx]) == needle) {
                if (let Some(set) <- data) {
                    let _ = set.remove(needle)
                }
                values.remove(at: idx)
                return true
            }
            idx++
        }
        return false
    }

    private func resetOne(entry: (Bool, Ty)): Unit {
        if (entry[0]) {
            erase(entry[1])
        } else {
            insert(entry[1])
        }
    }

    private func applyOne(entry: (Bool, Ty)): Unit {
        if (entry[0]) {
            insert(entry[1])
        } else {
            erase(entry[1])
        }
    }
}

public type LowerBounds = TySet
public type UpperBounds = TySet
public type TyVarUB = TyVarEnv

private func AddTyVarUnique(values: TyVars, tyVar: GenericsTy): Bool {
    for (value in values) {
        if (Ptr<GenericsTy>(value) == Ptr<GenericsTy>(tyVar)) {
            return false
        }
    }
    values.add(tyVar)
    return true
}

public func StaticToTyVars<T>(tys: ArrayList<T>): TyVars where T <: Ty {
    let ret = TyVars()
    for (ty in tys) {
        let _ = AddTyVarUnique(ret, (ty as GenericsTy).getOrThrow())
    }
    return ret
}

public func StaticToTyVars(tys: TySet): TyVars {
    let ret = TyVars()
    for (ty in tys.values) {
        let _ = AddTyVarUnique(ret, (ty as GenericsTy).getOrThrow())
    }
    return ret
}

public class BlameSet {
    public let values: ArrayList<Blame> = ArrayList<Blame>()

    public init() {}

    public func Add(blame: Blame): Unit {
        var idx: Int64 = 0
        while (idx < values.size) {
            if (values[idx].Less(blame)) {
                idx++
                continue
            }
            if (!blame.Less(values[idx])) {
                return
            }
            values.add(blame, at: idx)
            return
        }
        values.add(blame)
    }

    public func Clone(): BlameSet {
        let out = BlameSet()
        for (blame in values) {
            out.Add(blame)
        }
        return out
    }
}

public class TyBlameEntry {
    public var ty: Ty
    public var blames: BlameSet

    public init(ty: Ty, blames!: BlameSet = BlameSet()) {
        this.ty = ty
        this.blames = blames
    }
}

public class TyVarBounds {
    public var lbs: TySet = TySet()
    public var ubs: TySet = TySet()
    public var sum: TySet = TySet()
    public var eq: TySet = TySet()
    public let lb2Blames: ArrayList<TyBlameEntry> = ArrayList<TyBlameEntry>()
    public let ub2Blames: ArrayList<TyBlameEntry> = ArrayList<TyBlameEntry>()

    public init() {}

    // Snapshot values, not PData transaction history or mutable blame containers.
    public func Clone(): TyVarBounds {
        let out = TyVarBounds()
        out.lbs = lbs.Clone()
        out.ubs = ubs.Clone()
        out.sum = sum.Clone()
        out.eq = eq.Clone()
        for (entry in lb2Blames) {
            out.lb2Blames.add(TyBlameEntry(entry.ty, blames: entry.blames.Clone()))
        }
        for (entry in ub2Blames) {
            out.ub2Blames.add(TyBlameEntry(entry.ty, blames: entry.blames.Clone()))
        }
        return out
    }

    public func ToString(): String {
        return "lbs=${lbs.ToString()}, ubs=${ubs.ToString()}, sum=${sum.ToString()}, eq=${eq.ToString()}"
    }
}

public class SubstTySet {
    private let values: ArrayList<Ptr<Ty>> = ArrayList<Ptr<Ty>>()

    public init() {}

    public prop size: Int64 {
        get() { values.size }
    }

    public func isEmpty(): Bool {
        return values.isEmpty()
    }

    public func FindIndex(value: Ptr<Ty>): Int64 {
        var low: Int64 = 0
        var high = values.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (values[mid] < value) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if (low < values.size && values[low] == value) {
            return low
        }
        return -1
    }

    public func add(value: Ptr<Ty>): Bool {
        var low: Int64 = 0
        var high = values.size
        while (low < high) {
            let mid = low + (high - low) / 2
            if (values[mid] < value) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if (low < values.size && values[low] == value) {
            return false
        }
        values.add(value, at: low)
        return true
    }

    public func remove(value: Ptr<Ty>): Bool {
        let idx = FindIndex(value)
        if (idx < 0) {
            return false
        }
        values.remove(at: idx)
        return true
    }

    public func ValueAt(index: Int64): Ptr<Ty> {
        return values[index]
    }
}

public class MultiTypeSubst {
    public let entries: SubstOrderedMap<SubstTySet> = SubstOrderedMap<SubstTySet>()

    public init() {}

    public func Put(tyVar: GenericsTy, ty: Ty): Unit {
        let key = Ptr<GenericsTy>(tyVar)
        if (let Some(targets) <- entries.get(key)) {
            targets.add(Ptr<Ty>(ty))
        } else {
            let targets = SubstTySet()
            targets.add(Ptr<Ty>(ty))
            entries.Set(key, targets)
        }
    }

    public func PutAll(tyVar: GenericsTy, tys: TySet): Unit {
        for (ty in tys.values) {
            Put(tyVar, ty)
        }
    }

    public func Get(tyVar: GenericsTy): Option<SubstTySet> {
        return entries.get(Ptr<GenericsTy>(tyVar))
    }

    public func Clone(): MultiTypeSubst {
        let out = MultiTypeSubst()
        var mapIdx: Int64 = 0
        while (mapIdx < entries.size) {
            let tyVar = entries.KeyAt(mapIdx)
            let tys = entries.ValueAt(mapIdx)
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                out.Put(tyVar.value, tys.ValueAt(tyIdx).value)
                tyIdx++
            }
            mapIdx++
        }
        return out
    }
}

public class SubstPack {
    public var u2i: TypeSubst = TypeSubst()
    public var inst: MultiTypeSubst = MultiTypeSubst()

    public init() {}

    public init(u2i: TypeSubst, inst: MultiTypeSubst) {
        this.u2i = u2i
        this.inst = inst
    }

    public func Clone(): SubstPack {
        return SubstPack(u2i.Clone(), inst.Clone())
    }

    public func Merge(other: SubstPack): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < other.u2i.entries.size) {
            u2i.Put(other.u2i.entries.KeyAt(mapIdx).value, other.u2i.entries.ValueAt(mapIdx))
            mapIdx++
        }
        mapIdx = 0
        while (mapIdx < other.inst.entries.size) {
            let tyVar = other.inst.entries.KeyAt(mapIdx)
            let tys = other.inst.entries.ValueAt(mapIdx)
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                inst.Put(tyVar.value, tys.ValueAt(tyIdx).value)
                tyIdx++
            }
            mapIdx++
        }
    }
}

public func StableTyCmp(ty1: Option<Ty>, ty2: Option<Ty>): Bool {
    return CompTyByNames(ty1, ty2)
}

public func StableTyCmp(ty1: Ty, ty2: Ty): Bool {
    return StableTyCmp(Some(ty1), Some(ty2))
}

public class StableTys {
    public let values: ArrayList<Ty> = ArrayList<Ty>()

    public init() {}

    public init(tys: TySet) {
        for (ty in tys.values) {
            Add(ty)
        }
    }

    public func Add(ty: Ty): Bool {
        var idx: Int64 = 0
        while (idx < values.size) {
            if (StableTyCmp(values[idx], ty)) {
                idx++
                continue
            }
            if (!StableTyCmp(ty, values[idx])) {
                return false
            }
            values.add(ty, at: idx)
            return true
        }
        values.add(ty)
        return true
    }
}

public class StableTyVars {
    public let values: ArrayList<GenericsTy> = ArrayList<GenericsTy>()

    public init() {}

    public init(tys: TyVars) {
        for (ty in tys) {
            Add(ty)
        }
    }

    public func Add(ty: GenericsTy): Bool {
        var idx: Int64 = 0
        while (idx < values.size) {
            if (StableTyCmp(values[idx], ty)) {
                idx++
                continue
            }
            if (!StableTyCmp(ty, values[idx])) {
                return false
            }
            values.add(ty, at: idx)
            return true
        }
        values.add(ty)
        return true
    }
}

public class ConstraintEntry {
    public var tyVar: GenericsTy
    public var bounds: TyVarBounds

    public init(tyVar: GenericsTy, bounds!: TyVarBounds = TyVarBounds()) {
        this.tyVar = tyVar
        this.bounds = bounds
    }
}

public class Constraint {
    public var entries: ArrayList<ConstraintEntry> = ArrayList<ConstraintEntry>()

    public init() {}

    public func GetOrCreate(tyVar: GenericsTy): TyVarBounds {
        for (entry in entries) {
            if (Ptr<GenericsTy>(entry.tyVar) == Ptr<GenericsTy>(tyVar)) {
                return entry.bounds
            }
        }
        let created = ConstraintEntry(tyVar)
        entries.add(created)
        return created.bounds
    }

    public func Clear(): Unit {
        entries.clear()
    }

    public func CommitScope(): ConstraintPDataCommitScope {
        return PData.CommitScope(this)
    }

    public func Reset(): Unit {
        PData.Reset(this)
    }
}

public class Constraints {
    public let values: ArrayList<Constraint> = ArrayList<Constraint>()
    public init() {}
}

public enum SolvingErrStyle {
    | DEFAULT
    | NO_CONSTRAINT
    | CONFLICTING_CONSTRAINTS
    | ARG_MISMATCH
    | RET_MISMATCH
}

public class SolvingErrInfo {
    public var style: SolvingErrStyle = SolvingErrStyle.DEFAULT
    public var tyVar: Option<GenericsTy> = None
    public let lbs: ArrayList<Ty> = ArrayList<Ty>()
    public let ubs: ArrayList<Ty> = ArrayList<Ty>()
    public let blames: ArrayList<BlameSet> = ArrayList<BlameSet>()

    public init() {}
}

public class ErrOrSubst {
    public var error: Option<SolvingErrInfo> = None
    public var subst: Option<TypeSubst> = None

    public init(error: SolvingErrInfo) {
        this.error = error
    }

    public init(subst: TypeSubst) {
        this.subst = subst
    }

    public func IsError(): Bool {
        if (let Some(_) <- error) {
            return true
        }
        return false
    }
}

public type CstVersionID = ArrayList<(GenericsTy, (VersionID, VersionID, VersionID, VersionID))>

extend PData {
    public static func CommitScope(data: Constraint): ConstraintPDataCommitScope {
        return ConstraintPDataCommitScope(data)
    }

    public static func Commit(data: Constraint): Unit {
        for (entry in data.entries) {
            entry.bounds.lbs.commit()
            entry.bounds.ubs.commit()
            entry.bounds.sum.commit()
            entry.bounds.eq.commit()
        }
    }

    public static func Reset(data: Constraint): Unit {
        for (entry in data.entries) {
            entry.bounds.lbs.reset()
            entry.bounds.ubs.reset()
            entry.bounds.sum.reset()
            entry.bounds.eq.reset()
        }
    }

    public static func Stash(data: Constraint): CstVersionID {
        let ver = CstVersionID()
        for (entry in data.entries) {
            let id1 = entry.bounds.lbs.stash()
            let id2 = entry.bounds.ubs.stash()
            let id3 = entry.bounds.sum.stash()
            let id4 = entry.bounds.eq.stash()
            ver.add((entry.tyVar, (id1, id2, id3, id4)))
        }
        return ver
    }

    public static func Apply(data: Constraint, version: CstVersionID): Unit {
        for (entry in version) {
            let bounds = data.GetOrCreate(entry[0])
            let ids = entry[1]
            bounds.lbs.apply(ids[0])
            bounds.ubs.apply(ids[1])
            bounds.sum.apply(ids[2])
            bounds.eq.apply(ids[3])
        }
    }

    public static func ResetSoft(data: Constraint): Unit {
        for (entry in data.entries) {
            entry.bounds.lbs.resetSoft()
            entry.bounds.ubs.resetSoft()
            entry.bounds.sum.resetSoft()
            entry.bounds.eq.resetSoft()
        }
    }
}

public class ConstraintPDataCommitScope <: Resource {
    private let data: Constraint
    private var closed: Bool = false

    public init(data: Constraint) {
        this.data = data
        PData.Commit(data)
    }

    public func close(): Unit {
        if (closed) {
            return
        }
        PData.ResetSoft(data)
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }
}

public func ToStringC(c: Constraint): String {
    let parts = ArrayList<String>()
    for (entry in c.entries) {
        parts.add("${entry.tyVar.String()} -> ${entry.bounds.ToString()}")
    }
    return "[" + JoinStrings(parts, "; ") + "]"
}

public func ToStringS(m: TypeSubst): String {
    let parts = ArrayList<String>()
    var idx: Int64 = 0
    while (idx < m.entries.size) {
        let tyVar = m.entries.KeyAt(idx)
        let ty = m.entries.ValueAt(idx)
        parts.add("${tyVar.value.String()} |-> ${ty.String()}")
        idx++
    }
    return "[" + JoinStrings(parts, ", ") + "]"
}

public func ToStringMS(m: MultiTypeSubst): String {
    let parts = ArrayList<String>()
    var mapIdx: Int64 = 0
    while (mapIdx < m.entries.size) {
        let tyVar = m.entries.KeyAt(mapIdx)
        let tys = m.entries.ValueAt(mapIdx)
        let values = ArrayList<String>()
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            values.add(tys.ValueAt(tyIdx).value.String())
            tyIdx++
        }
        parts.add("${tyVar.value.String()} |-> {${JoinStrings(values, ", ")}}")
        mapIdx++
    }
    return "[" + JoinStrings(parts, ", ") + "]"
}

public func ToStringP(m: SubstPack): String {
    return "u2i=${ToStringS(m.u2i)}, inst=${ToStringMS(m.inst)}"
}
