package cjcj::sema

import std.collection.*
import cjcj::ast.*

// Preserve first-match order even for a decl-less TyVar. SameTy compares named
// variables by declaration when both have one, and falls back to name otherwise.
private class TyVarTable<V> {
    public let entries = ArrayList<(GenericsTy, V)>()
    private let byDecl = HashMap<Int64, Int64>()
    private let withoutDecl = HashMap<String, ArrayList<Int64>>()

    private func FindIndex(tyVar: GenericsTy): Option<Int64> {
        if (let Some(decl) <- tyVar.decl) {
            let byOwner = byDecl.get(decl.objectId)
            if (let Some(indices) <- withoutDecl.get(tyVar.name)) {
                for (index in indices) {
                    if (index >= (byOwner ?? entries.size)) { break }
                    if (SameTy(entries[index][0], tyVar)) { return index }
                }
            }
            return byOwner
        }
        for (index in 0..entries.size) {
            if (SameTy(entries[index][0], tyVar)) { return index }
        }
        return None
    }

    public func Get(tyVar: GenericsTy): Option<V> {
        if (let Some(index) <- FindIndex(tyVar)) { return Some(entries[index][1]) }
        return None
    }

    public func Append(entry: (GenericsTy, V)): Unit {
        let index = entries.size
        entries.add(entry)
        let tyVar = entry[0]
        if (let Some(decl) <- tyVar.decl) {
            if (!byDecl.contains(decl.objectId)) { byDecl[decl.objectId] = index }
        } else if (let Some(indices) <- withoutDecl.get(tyVar.name)) {
            indices.add(index)
        } else {
            let indices = ArrayList<Int64>()
            indices.add(index)
            withoutDecl[tyVar.name] = indices
        }
    }

    public func Add(entry: (GenericsTy, V)): Bool {
        if (FindIndex(entry[0]).isSome()) { return false }
        Append(entry)
        return true
    }

    public func Set(entry: (GenericsTy, V)): Unit {
        if (let Some(index) <- FindIndex(entry[0])) {
            entries[index] = (entries[index][0], entry[1])
        } else {
            Append(entry)
        }
    }

    public func Clear(): Unit {
        entries.clear()
        byDecl.clear()
        withoutDecl.clear()
    }
}

private class TyVarIndegreeEntry {
    public var degree: Int64

    public init(degree: Int64) {
        this.degree = degree
    }
}

private func CloneTyBlameEntries(entries: ArrayList<TyBlameEntry>): ArrayList<TyBlameEntry> {
    let out = ArrayList<TyBlameEntry>()
    for (entry in entries) {
        out.add(TyBlameEntry(entry.ty, blames: entry.blames.Clone()))
    }
    return out
}

private func CloneTyVarBounds(bounds: TyVarBounds): TyVarBounds {
    let out = TyVarBounds()
    out.lbs = bounds.lbs.Clone()
    out.ubs = bounds.ubs.Clone()
    out.sum = bounds.sum.Clone()
    out.eq = bounds.eq.Clone()
    for (entry in CloneTyBlameEntries(bounds.lb2Blames)) {
        out.lb2Blames.add(entry)
    }
    for (entry in CloneTyBlameEntries(bounds.ub2Blames)) {
        out.ub2Blames.add(entry)
    }
    return out
}

private func AddConstraintEntry(out: Constraint, entry: ConstraintEntry): Unit {
    out.entries.add(ConstraintEntry(entry.tyVar, bounds: CloneTyVarBounds(entry.bounds)))
}

private func CollectGenericTyArgs(ty: Ty, mayUsedTyVars: TyVarTable<Bool>, out: TyVarTable<Bool>): Unit {
    if (let Some(gen) <- (ty as GenericsTy)) {
        if (mayUsedTyVars.Get(gen).isSome()) {
            out.Add((gen, true))
        }
    }
    for (arg in ty.typeArgs) {
        CollectGenericTyArgs(arg, mayUsedTyVars, out)
    }
    if (let Some(unionTy) <- (ty as UnionTy)) {
        for (item in unionTy.tys) {
            CollectGenericTyArgs(item, mayUsedTyVars, out)
        }
    } else if (let Some(intersectionTy) <- (ty as IntersectionTy)) {
        for (item in intersectionTy.tys) {
            CollectGenericTyArgs(item, mayUsedTyVars, out)
        }
    }
}

private func SubstituteTyVar(typeManager: TypeManager, tyVar: GenericsTy, subst: TypeSubst): Option<GenericsTy> {
    let newTy = typeManager.GetInstantiatedTy(tyVar, subst)
    if (let Some(newTyVar) <- (newTy as GenericsTy)) {
        return newTyVar
    }
    return None
}

public class TyVarConstraintGraph {
    private var indegree = TyVarTable<TyVarIndegreeEntry>()
    // Set-only tables store true; the same ordered table also holds visited state.
    private var edges = TyVarTable<TyVarTable<Bool>>()
    private let isVisited = TyVarTable<Bool>()
    private var solvedTyVars = TyVarTable<Bool>()
    private var usedTyVars = TyVarTable<Bool>()
    private var hasNext: Bool = true
    private let typeManager: TypeManager

    public init(m: Constraint, mayUsedTyVars: ArrayList<GenericsTy>, typeManager: TypeManager) {
        this.typeManager = typeManager
        PreProcessConstraintGraph(m, mayUsedTyVars)
    }

    private func EnsureIndegree(tyVar: GenericsTy): TyVarIndegreeEntry {
        if (let Some(entry) <- indegree.Get(tyVar)) { return entry }
        let entry = TyVarIndegreeEntry(0)
        indegree.Add((tyVar, entry))
        return entry
    }

    private func EnsureEdges(tyVar: GenericsTy): TyVarTable<Bool> {
        if (let Some(entry) <- edges.Get(tyVar)) { return entry }
        let entry = TyVarTable<Bool>()
        edges.Add((tyVar, entry))
        return entry
    }

    private func AddEdge(from: GenericsTy, to: GenericsTy): Unit {
        if (EnsureEdges(from).Add((to, true))) { EnsureIndegree(to).degree++ }
        let _ = EnsureIndegree(from)
    }

    private func BuildEdgesFromBounds(owner: GenericsTy, bounds: TySet, mayUsedTyVars: TyVarTable<Bool>): Unit {
        for (bound in bounds.values) {
            let gens = TyVarTable<Bool>()
            CollectGenericTyArgs(bound, mayUsedTyVars, gens)
            for ((gen, _) in gens.entries) {
                usedTyVars.Add((gen, true))
                AddEdge(gen, owner)
            }
        }
    }

    public func PreProcessConstraintGraph(m: Constraint, mayUsedTyVars: ArrayList<GenericsTy>): Unit {
        indegree.Clear()
        edges.Clear()
        isVisited.Clear()
        solvedTyVars.Clear()
        usedTyVars.Clear()
        hasNext = true
        let allowed = TyVarTable<Bool>()
        for (tyVar in mayUsedTyVars) { allowed.Append((tyVar, true)) }
        for (constraint in m.entries) {
            if (allowed.Get(constraint.tyVar).isNone()) { continue }
            usedTyVars.Add((constraint.tyVar, true))
            BuildEdgesFromBounds(constraint.tyVar, constraint.bounds.lbs, allowed)
            BuildEdgesFromBounds(constraint.tyVar, constraint.bounds.ubs, allowed)
        }
        for ((usedKey, _) in usedTyVars.entries) {
            let _ = EnsureIndegree(usedKey)
            isVisited.Set((usedKey, false))
            let _ = EnsureEdges(usedKey)
        }
    }

    public func TopoOnce(m: Constraint): Constraint {
        let solvedConstraints = Constraint()
        if (!hasNext) { return solvedConstraints }
        let constraints = TyVarTable<ConstraintEntry>()
        for (entry in m.entries) { constraints.Append((entry.tyVar, entry)) }
        let appended = TyVarTable<Bool>()
        for ((tyVar, entry) in indegree.entries) {
            if (entry.degree == 0 && solvedTyVars.Add((tyVar, true))) {
                if ((let Some(found) <- constraints.Get(tyVar)) && appended.Add((found.tyVar, true))) {
                    AddConstraintEntry(solvedConstraints, found)
                }
                isVisited.Set((tyVar, true))
            }
        }
        if (solvedTyVars.entries.size == usedTyVars.entries.size) {
            hasNext = false
            return solvedConstraints
        }
        if (solvedConstraints.entries.isEmpty()) {
            for ((tyVar, entry) in indegree.entries) {
                if (entry.degree == 1) {
                    FindLoopConstraints(constraints, tyVar, solvedConstraints, appended)
                    if (!solvedConstraints.entries.isEmpty()) { break }
                }
            }
        }
        for (solved in solvedConstraints.entries) {
            if (let Some(outs) <- edges.Get(solved.tyVar)) {
                for ((out, _) in outs.entries) { EnsureIndegree(out).degree-- }
            }
        }
        return solvedConstraints
    }

    public func ApplyTypeSubst(subst: TypeSubst): Unit {
        let newIndegree = TyVarTable<TyVarIndegreeEntry>()
        for ((old, entry) in indegree.entries) {
            if (let Some(tyVar) <- SubstituteTyVar(typeManager, old, subst)) {
                newIndegree.Add((tyVar, TyVarIndegreeEntry(entry.degree)))
            }
        }
        indegree = newIndegree

        let newEdges = TyVarTable<TyVarTable<Bool>>()
        for ((old, outs) in edges.entries) {
            if ((let Some(tyVar) <- SubstituteTyVar(typeManager, old, subst)) && newEdges.Get(tyVar).isNone()) {
                newEdges.Add((tyVar, SubstituteTyVars(outs, subst)))
            }
        }
        edges = newEdges
        usedTyVars = SubstituteTyVars(usedTyVars, subst)
        solvedTyVars = SubstituteTyVars(solvedTyVars, subst)
    }

    private func SubstituteTyVars(values: TyVarTable<Bool>, subst: TypeSubst): TyVarTable<Bool> {
        let substituted = TyVarTable<Bool>()
        for ((tyVar, _) in values.entries) {
            if (let Some(newTyVar) <- SubstituteTyVar(typeManager, tyVar, subst)) { substituted.Add((newTyVar, true)) }
        }
        return substituted
    }

    private func FindLoopConstraints(constraints: TyVarTable<ConstraintEntry>, start: GenericsTy,
        tyVarsInLoop: Constraint, appended: TyVarTable<Bool>): Unit {
        let loopPath = ArrayList<GenericsTy>()
        if (HasLoop(start, loopPath)) {
            var idx = loopPath.size - 1
            while (idx >= 0) {
                let tyVar = loopPath[idx]
                solvedTyVars.Add((tyVar, true))
                if ((let Some(found) <- constraints.Get(tyVar)) && appended.Add((found.tyVar, true))) {
                    AddConstraintEntry(tyVarsInLoop, found)
                }
                idx--
            }
        }
    }

    private func HasLoop(start: GenericsTy, loopPath: ArrayList<GenericsTy>): Bool {
        if (isVisited.Get(start) ?? false) { return true }
        loopPath.add(start)
        isVisited.Set((start, true))
        if (let Some(outs) <- edges.Get(start)) {
            for ((out, _) in outs.entries) {
                if (HasLoop(out, loopPath)) { return true }
            }
        }
        isVisited.Set((start, false))
        loopPath.remove(at: loopPath.size - 1)
        return false
    }
}
