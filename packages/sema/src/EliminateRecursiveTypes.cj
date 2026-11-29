package cjcj::sema

import std.collection.*
import std.sort.sort
import cjcj::ast.*
import cjcj::utils.CJC_ASSERT

private class RecursiveEdges {
    public let values = ArrayList<Decl>()
    public let members = HashSet<Decl>()

    public func Add(decl: Decl): Unit {
        if (members.add(decl)) { values.add(decl) }
    }

    public func Remove(decl: Decl): Unit {
        if (!members.remove(decl)) { return }
        for (i in 0..values.size) {
            if (SameDecl(values[i], decl)) {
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
    public let stack = ArrayList<Decl>()
    public let states = HashMap<Decl, TarjanState>()
    public let sccs = ArrayList<RecursiveTypeGraph>()
}

private func isNonGenericValueDecl(decl: Decl): Bool {
    if (!Ty.IsTyCorrect(decl.GetTy())) {
        return false
    }
    if (let Some(ty) <- decl.GetTy()) {
        return !ty.HasGeneric()
    }
    return false
}

private class RecursiveTypeGraph {
    private let vertices = ArrayList<Decl>()
    private let vertexOrder = HashMap<Decl, Int64>()
    private let outEdges = HashMap<Decl, RecursiveEdges>()
    private let enumInEdges = HashMap<Decl, RecursiveEdges>()
    private var nextVertex: Int64 = 0

    public init() {}

    public init(pkgs: ArrayList<PackageDecl>) {
        for (pkgDecl in pkgs) {
            AddArcs(pkgDecl.srcPackage)
        }
    }

    public func InEdges(enumDecl: EnumDecl): ArrayList<Decl> {
        if (let Some(entry) <- enumInEdges.get(enumDecl)) {
            return entry.values
        }
        return ArrayList<Decl>()
    }

    public func StronglyConnectedComponents(): ArrayList<RecursiveTypeGraph> {
        let ctx = TarjanContext()
        for (vertex in vertices) {
            if (vertexOrder.contains(vertex) && !ctx.states.contains(vertex)) {
                TarjanSCC(ctx, vertex)
            }
        }
        return ctx.sccs
    }

    public func PeekEnumToBox(): Option<EnumDecl> {
        var candidate: Option<EnumDecl> = None
        var maxInDegree: Int64 = 0
        for (vertex in vertices) {
            if ((let Some(edges) <- enumInEdges.get(vertex)) && edges.values.size > maxInDegree) {
                candidate = vertex as EnumDecl
                maxInDegree = edges.values.size
            }
        }
        return candidate
    }

    public func RemoveVertex(enumDecl: EnumDecl): Unit {
        vertexOrder.remove(enumDecl)
        for (inEdge in InEdges(enumDecl)) {
            if (let Some(edges) <- outEdges.get(inEdge)) {
                edges.Remove(enumDecl)
            }
        }
        outEdges.remove(enumDecl)
        enumInEdges.remove(enumDecl)
    }

    private func AddVertex(decl: Decl): Unit {
        if (vertexOrder.contains(decl)) { return }
        vertexOrder[decl] = nextVertex
        nextVertex++
        vertices.add(decl)
        outEdges[decl] = RecursiveEdges()
        if (decl is EnumDecl) { enumInEdges[decl] = RecursiveEdges() }
    }

    private func AddArc(u: Decl, v: Decl): Unit {
        if (!isNonGenericValueDecl(u) || !isNonGenericValueDecl(v)) {
            return
        }
        AddVertex(u)
        AddVertex(v)
        outEdges[u].Add(v)
        if (let Some(inEdges) <- enumInEdges.get(v)) { inEdges.Add(u) }
    }

    private func AddArcs(decl: Decl, fieldTy: Ty): Unit {
        if (!Ty.IsTyCorrect(fieldTy)) {
            return
        }
        if ((fieldTy.IsStruct() || fieldTy.IsEnum())) {
            if (let Some(targetDecl) <- Ty.GetDeclOfTy(fieldTy)) {
                AddArc(decl, targetDecl)
            }
        } else if (let Some(tupleTy) <- (fieldTy as TupleTy)) {
            for (typeArg in tupleTy.typeArgs) {
                AddArcs(decl, typeArg)
            }
        }
    }

    private func AddArcs(structDecl: StructDecl): Unit {
        if (let Some(body) <- structDecl.body) {
            for (decl in body.decls) {
                if (decl.astKind != ASTKind.VAR_DECL || decl.TestAttr(Attribute.STATIC) || !Ty.IsTyCorrect(decl.GetTy())) {
                    continue
                }
                if (let Some(ty) <- decl.GetTy()) {
                    AddArcs(structDecl, ty)
                }
            }
        }
    }

    private func AddArcs(enumDecl: EnumDecl): Unit {
        for (constructor in enumDecl.constructors) {
            if (let Some(funcDecl) <- (constructor as FuncDecl)) {
                if (let Some(body) <- funcDecl.funcBody) {
                    if (!body.paramLists.isEmpty()) {
                        for (param in body.paramLists[0].params) {
                            if (let Some(paramTy) <- param.GetTy()) {
                                AddArcs(enumDecl, paramTy)
                            }
                        }
                    }
                }
            }
        }
    }

    private func AddArcs(decl: Decl): Unit {
        if (let Some(structDecl) <- (decl as StructDecl)) {
            AddArcs(structDecl)
        } else if (let Some(enumDecl) <- (decl as EnumDecl)) {
            AddArcs(enumDecl)
        }
    }

    private func AddArcs(pkg: Package): Unit {
        IterateToplevelDecls(pkg, { decl: Decl => AddArcs(decl) })
        for (decl in pkg.genericInstantiatedDecls) {
            AddArcs(decl)
        }
    }

    private func SubGraph(subVertices: ArrayList<Decl>): RecursiveTypeGraph {
        // Keep the original insertion order, including enum boxing ties.
        sort(subVertices, by: { left: Decl, right: Decl =>
            vertexOrder[left].compare(vertexOrder[right])
        })
        let isMember = HashSet<Decl>()
        for (vertex in subVertices) { isMember.add(vertex) }
        let subGraph = RecursiveTypeGraph()
        for (u in subVertices) {
            subGraph.AddVertex(u)
            for (v in outEdges[u].values) {
                if (isMember.contains(v)) { subGraph.AddArc(u, v) }
            }
        }
        return subGraph
    }

    private func TarjanSCC(ctx: TarjanContext, u: Decl): Unit {
        let uState = TarjanState()
        ctx.states[u] = uState
        uState.index = ctx.index
        uState.lowlink = ctx.index
        ctx.index++
        ctx.stack.add(u)
        uState.onStack = true

        let edges = outEdges[u]
        for (v in edges.values) {
            if (let Some(vState) <- ctx.states.get(v)) {
                if (vState.onStack && vState.index < uState.lowlink) {
                    uState.lowlink = vState.index
                }
            } else {
                TarjanSCC(ctx, v)
                let lowlink = ctx.states[v].lowlink
                if (lowlink < uState.lowlink) { uState.lowlink = lowlink }
            }
        }

        if (uState.lowlink == uState.index) {
            // An acyclic singleton has no incoming edge within its own component.
            let last = ctx.stack.size - 1
            if (SameDecl(ctx.stack[last], u) && !edges.members.contains(u)) {
                ctx.stack.remove(at: last)
                uState.onStack = false
                return
            }
            let subVertices = ArrayList<Decl>()
            while (true) {
                let w = ctx.stack[ctx.stack.size - 1]
                ctx.stack.remove(at: ctx.stack.size - 1)
                ctx.states[w].onStack = false
                subVertices.add(w)
                if (SameDecl(w, u)) { break }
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
    let graph = RecursiveTypeGraph(importedPkgs)
    let sccs = graph.StronglyConnectedComponents()
    while (!sccs.isEmpty()) {
        let scc = sccs[sccs.size - 1]
        sccs.remove(at: sccs.size - 1)
        if (let Some(enumDecl) <- scc.PeekEnumToBox()) {
            if (let Some(declTy) <- enumDecl.GetTy()) {
                if (let Some(enumTy) <- (declTy as EnumTy)) {
                for (u in scc.InEdges(enumDecl)) {
                    UpdateMemberVariableTy(u, enumTy, typeManager)
                }
                scc.RemoveVertex(enumDecl)
                for (subScc in scc.StronglyConnectedComponents()) {
                    sccs.add(subScc)
                }
                }
            }
        }
    }
}

public func EliminateRecursiveTypes(importedPkgs: ArrayList<PackageDecl>, typeManager: TypeManager): Unit {
    PerformRecursiveTypesElimination(importedPkgs, typeManager)
}
