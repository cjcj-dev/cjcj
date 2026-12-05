package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::utils.CJC_ASSERT

private class RecursiveEdges {
    public let values = ArrayList<Ty>()
    public let members = HashSet<Int64>()

    public func Add(decl: Ty): Unit {
        if (members.add(decl.objectId)) { values.add(decl) }
    }

    public func Remove(decl: Ty): Unit {
        if (!members.remove(decl.objectId)) { return }
        for (i in 0..values.size) {
            if (refEq(values[i], decl)) {
                values.remove(at: i)
                return
            }
        }
    }
}

private class TarjanState {
    public var index: Int64 = -1
    public var lowlink: Int64 = -1
    public var onStack: Bool = false
}

private class TarjanContext {
    public var index: Int64 = 0
    public let stack = ArrayList<Ty>()
    public let states = HashMap<Int64, TarjanState>()
    public let sccs = ArrayList<RecursiveTypeGraph>()
}

private class RecursiveTypeGraph {
    private let vertices = ArrayList<Ty>()
    private let vertexOrder = HashMap<Int64, Int64>()
    private let outEdges = HashMap<Int64, RecursiveEdges>()
    private let enumInEdges = HashMap<Int64, RecursiveEdges>()
    private var nextVertex: Int64 = 0

    public init() {}

    public init(pkgs: ArrayList<PackageDecl>, tm: TypeManager) {
        for (pkgDecl in pkgs) {
            AddArcs(pkgDecl.srcPackage, tm)
        }
    }

    public func InEdges(enumDecl: EnumTy): ArrayList<Ty> {
        if (let Some(entry) <- enumInEdges.get(enumDecl.objectId)) {
            return entry.values
        }
        return ArrayList<Ty>()
    }

    public func StronglyConnectedComponents(): ArrayList<RecursiveTypeGraph> {
        let ctx = TarjanContext()
        for (vertex in vertices) {
            if (vertexOrder.contains(vertex.objectId) && !ctx.states.contains(vertex.objectId)) {
                TarjanSCC(ctx, vertex)
            }
        }
        return ctx.sccs
    }

    public func PeekEnumToBox(): Option<EnumTy> {
        var candidate: Option<EnumTy> = None
        var maxInDegree: Int64 = 0
        for (vertex in vertices) {
            if ((let Some(edges) <- enumInEdges.get(vertex.objectId)) && edges.values.size > maxInDegree) {
                candidate = vertex as EnumTy
                maxInDegree = edges.values.size
            }
        }
        return candidate
    }

    public func RemoveVertex(enumDecl: EnumTy): Unit {
        vertexOrder.remove(enumDecl.objectId)
        for (inEdge in InEdges(enumDecl)) {
            if (let Some(edges) <- outEdges.get(inEdge.objectId)) {
                edges.Remove(enumDecl)
            }
        }
        outEdges.remove(enumDecl.objectId)
        enumInEdges.remove(enumDecl.objectId)
    }

    private func AddVertex(decl: Ty): Unit {
        if (vertexOrder.contains(decl.objectId)) { return }
        vertexOrder[decl.objectId] = nextVertex
        nextVertex++
        vertices.add(decl)
        outEdges[decl.objectId] = RecursiveEdges()
        if (decl is EnumTy) { enumInEdges[decl.objectId] = RecursiveEdges() }
    }

    private func AddArc(u: Ty, v: Ty): Unit {
        AddVertex(u)
        AddVertex(v)
        outEdges[u.objectId].Add(v)
        if (let Some(inEdges) <- enumInEdges.get(v.objectId)) { inEdges.Add(u) }
    }

    private func AddField(owner: Ty, field: Ty): Unit {
        if (!Ty.IsTyCorrect(field) || field.HasGeneric() || field is RefEnumTy) { return }
        if (field.IsStruct() || field.IsEnum()) {
            AddArc(owner, field)
        } else if (field is TupleTy) {
            for (arg in field.typeArgs) { AddField(owner, arg) }
        }
    }

    private func AddFields(decl: Decl, owner: Ty, subst: TypeSubst, tm: TypeManager): Unit {
        if (owner.HasGeneric()) { return }
        if (decl is StructDecl) {
            for (member in decl.GetMemberDecls()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.STATIC) &&
                    (let Some(ty) <- member.GetTy())) { AddField(owner, tm.GetInstantiatedTy(ty, subst)) }
            }
        } else if (let Some(ed) <- (decl as EnumDecl)) {
            for (ctor in ed.constructors) {
                if ((let Some(fn) <- (ctor as FuncDecl)) && (let Some(body) <- fn.funcBody) && !body.paramLists.isEmpty()) {
                    for (param in body.paramLists[0].params) {
                        if (let Some(ty) <- param.GetTy()) { AddField(owner, tm.GetInstantiatedTy(ty, subst)) }
                    }
                }
            }
        }
    }

    private func AddArcs(pkg: Package, tm: TypeManager): Unit {
        let empty = TypeSubst()
        let add = { decl: Decl =>
            if ((decl is StructDecl || decl is EnumDecl) && (let Some(ty) <- decl.GetTy()) && Ty.IsTyCorrect(ty)) {
                AddFields(decl, ty, empty, tm)
            }
        }
        IterateToplevelDecls(pkg, add)
        for (decl in pkg.genericInstantiatedDecls) { add(decl) }
        if (let Some(catalog) <- pkg.monoCatalog) {
            for (item in catalog.nominalItems) {
                AddFields(item.genericDecl, item.instTy, item.subst, tm)
            }
        }
    }

    private func SubGraph(subVertices: ArrayList<Ty>): RecursiveTypeGraph {
        // Keep the original insertion order, including enum boxing ties.
        sort(subVertices, by: { left: Ty, right: Ty =>
            vertexOrder[left.objectId].compare(vertexOrder[right.objectId])
        })
        let isMember = HashSet<Int64>()
        for (vertex in subVertices) { isMember.add(vertex.objectId) }
        let subGraph = RecursiveTypeGraph()
        for (u in subVertices) {
            subGraph.AddVertex(u)
            for (v in outEdges[u.objectId].values) {
                if (isMember.contains(v.objectId)) { subGraph.AddArc(u, v) }
            }
        }
        return subGraph
    }

    private func TarjanSCC(ctx: TarjanContext, u: Ty): Unit {
        let uState = TarjanState()
        ctx.states[u.objectId] = uState
        uState.index = ctx.index
        uState.lowlink = ctx.index
        ctx.index++
        ctx.stack.add(u)
        uState.onStack = true

        let edges = outEdges[u.objectId]
        for (v in edges.values) {
            if (let Some(vState) <- ctx.states.get(v.objectId)) {
                if (vState.onStack && vState.index < uState.lowlink) {
                    uState.lowlink = vState.index
                }
            } else {
                TarjanSCC(ctx, v)
                let lowlink = ctx.states[v.objectId].lowlink
                if (lowlink < uState.lowlink) { uState.lowlink = lowlink }
            }
        }

        if (uState.lowlink == uState.index) {
            // An acyclic singleton has no incoming edge within its own component.
            let last = ctx.stack.size - 1
            if (refEq(ctx.stack[last], u) && !edges.members.contains(u.objectId)) {
                ctx.stack.remove(at: last)
                uState.onStack = false
                return
            }
            let subVertices = ArrayList<Ty>()
            while (true) {
                let w = ctx.stack[ctx.stack.size - 1]
                ctx.stack.remove(at: ctx.stack.size - 1)
                ctx.states[w.objectId].onStack = false
                subVertices.add(w)
                if (refEq(w, u)) { break }
            }
            ctx.sccs.add(SubGraph(subVertices))
        }
    }

}

private func checkAndUpdateDeclTyWithNewTy(decl: Decl, specifiedTy: EnumTy, typeManager: TypeManager): Unit {
    if (let Some(declTy) <- decl.GetTy()) {
        if (let Some(tupleTy) <- (declTy as TupleTy)) {
            var hasSpecifiedTy = false
            for (typeArg in tupleTy.typeArgs) {
                if (SameTy(typeArg, specifiedTy)) {
                    hasSpecifiedTy = true
                    break
                }
            }
            if (!hasSpecifiedTy) {
                return
            }
            let vec = ArrayList<Ty>()
            for (elemTy in tupleTy.typeArgs) {
                if (SameTy(elemTy, specifiedTy)) {
                    if (let Some(enumDecl) <- specifiedTy.declPtr) {
                        let newTy = typeManager.GetRefEnumTy(enumDecl, specifiedTy.typeArgs.toArray())
                        specifiedTy.hasCorrespondRefEnumTy = true
                        newTy.decl = specifiedTy.decl
                        vec.add(newTy)
                    } else {
                        vec.add(elemTy)
                    }
                } else {
                    vec.add(elemTy)
                }
            }
            decl.SetTy(typeManager.GetTupleTy(vec.toArray()))
        } else if (SameTy(declTy, specifiedTy)) {
            if (let Some(enumDecl) <- specifiedTy.declPtr) {
                let newTy = typeManager.GetRefEnumTy(enumDecl, specifiedTy.typeArgs.toArray())
                specifiedTy.hasCorrespondRefEnumTy = true
                newTy.decl = specifiedTy.decl
                decl.SetTy(newTy)
            }
        }
    }
}

public func UpdateMemberVariableTy(decl: Decl, enumTy: EnumTy, typeManager: TypeManager): Unit {
    if (let Some(structDecl) <- (decl as StructDecl)) {
        if (let Some(body) <- structDecl.body) {
            for (member in body.decls) {
                if (member.astKind != ASTKind.VAR_DECL || member.TestAttr(Attribute.STATIC)) {
                    continue
                }
                checkAndUpdateDeclTyWithNewTy(member, enumTy, typeManager)
            }
        }
    } else if (let Some(enumDecl) <- (decl as EnumDecl)) {
        for (constructor in enumDecl.constructors) {
            if (let Some(funcDecl) <- (constructor as FuncDecl)) {
                if (let Some(body) <- funcDecl.funcBody) {
                    if (!body.paramLists.isEmpty()) {
                        for (param in body.paramLists[0].params) {
                            checkAndUpdateDeclTyWithNewTy(param, enumTy, typeManager)
                        }
                    }
                }
            }
        }
    } else {
        CJC_ASSERT(false)
    }
}

public func PerformRecursiveTypesElimination(importedPkgs: ArrayList<PackageDecl>, typeManager: TypeManager): Unit {
    let graph = RecursiveTypeGraph(importedPkgs, typeManager)
    let sccs = graph.StronglyConnectedComponents()
    while (!sccs.isEmpty()) {
        let scc = sccs[sccs.size - 1]
        sccs.remove(at: sccs.size - 1)
        if ((let Some(ty) <- scc.PeekEnumToBox()) && (let Some(ed) <- ty.declPtr)) {
            let boxed = typeManager.GetRefEnumTy(ed, ty.typeArgs.toArray())
            ty.hasCorrespondRefEnumTy = true
            boxed.decl = ty.decl
            for (incoming in scc.InEdges(ty)) {
                // A catalog specialization shares its AST with all substitutions.
                // Only concrete legacy declarations have writable field slots.
                if ((let Some(decl) <- Ty.GetDeclOfTy(incoming)) && (let Some(declTy) <- decl.GetTy()) &&
                    refEq(declTy, incoming)) { UpdateMemberVariableTy(decl, ty, typeManager) }
            }
            scc.RemoveVertex(ty)
            for (subScc in scc.StronglyConnectedComponents()) { sccs.add(subScc) }
        }
    }
}

public func EliminateRecursiveTypes(importedPkgs: ArrayList<PackageDecl>, typeManager: TypeManager): Unit {
    PerformRecursiveTypesElimination(importedPkgs, typeManager)
}
