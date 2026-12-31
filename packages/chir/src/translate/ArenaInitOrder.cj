package cjcj::chir.translate

import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Decl as AstDecl
import cjcj::ast.File as AstFile
import cjcj::ast.Node as AstNode

class ArenaDepsUnit<T> where T <: AstNode {
    public let element: T
    public let depsUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    public let userUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    public let circularDepElements: ArrayList<T> = ArrayList<T>()
    public var disc: Int64 = -1
    public var low: Int64 = -1
    public var stackMember: Bool = false

    public init(element: T) {
        this.element = element
    }

    public func AddDeps(unit: ArenaDepsUnit<T>): Unit {
        for (existing in depsUnits) {
            if (existing.element.objectId == unit.element.objectId) {
                return
            }
        }
        depsUnits.add(unit)
    }

    public func AddUsers(unit: ArenaDepsUnit<T>): Unit {
        for (existing in userUnits) {
            if (existing.element.objectId == unit.element.objectId) {
                return
            }
        }
        userUnits.add(unit)
    }
}

abstract class ArenaTarjanSort<T> where T <: AstNode {
    protected let newSccUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    protected let diagUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    protected let units: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    private let unitsById = HashMap<Int64, ArenaDepsUnit<T>>()
    private let sccUnitsById = HashMap<Int64, ArenaDepsUnit<T>>()

    private let dependencies: (T) -> ArrayList<T>

    public init(dependencies: (T) -> ArrayList<T>) {
        this.dependencies = dependencies
    }

    public func InitDependency(rawElements: ArrayList<T>): Unit {
        for (element in rawElements) { AddUnit(element) }
        for (element in rawElements) {
            let unit = GetUnit(element)
            for (dep in dependencies(element)) {
                let target = GetUnit(dep)
                unit.depsUnits.add(target)
                target.userUnits.add(unit)
            }
        }
    }

    private func AddUnit(element: T): Unit {
        let unit = ArenaDepsUnit<T>(element)
        units.add(unit)
        unitsById[element.objectId] = unit
    }

    public func DoTarjanSort(): Unit {
        let stack = ArrayList<ArenaDepsUnit<T>>()
        let frames = ArrayList<(ArenaDepsUnit<T>, Int64)>()
        var index: Int64 = 0
        let discover = { node: ArenaDepsUnit<T>, discoveryIndex: Int64 =>
            node.disc = discoveryIndex
            node.low = discoveryIndex
            node.stackMember = true
            stack.add(node)
            frames.add((node, 0))
        }
        for (root in units) {
            if (root.disc != -1) { continue }
            discover(root, index)
            index++
            while (!frames.isEmpty()) {
                let top = frames.size - 1
                let (node, nextDep) = frames[top]
                if (nextDep < node.depsUnits.size) {
                    frames[top] = (node, nextDep + 1)
                    let dep = node.depsUnits[nextDep]
                    if (dep.disc == -1) {
                        discover(dep, index)
                        index++
                    } else if (dep.stackMember) { node.low = min(node.low, dep.disc) }
                    continue
                }
                FinishScc(node, stack)
                frames.remove(at: top)
                if (top > 0) {
                    let parent = frames[top - 1][0]
                    parent.low = min(parent.low, node.low)
                }
            }
        }
    }

    private func FinishScc(unit: ArenaDepsUnit<T>, stack: ArrayList<ArenaDepsUnit<T>>): Unit {
        if (unit.disc == unit.low) {
            diagUnits.add(unit)
            let newSccUnit = ArenaDepsUnit<T>(unit.element)
            sccUnitsById[unit.element.objectId] = newSccUnit
            newSccUnit.circularDepElements.add(unit.element)
            while (stack[stack.size - 1].element.objectId != unit.element.objectId) {
                let topUnit = stack[stack.size - 1]
                topUnit.stackMember = false
                diagUnits.add(topUnit)
                sccUnitsById[topUnit.element.objectId] = newSccUnit
                newSccUnit.circularDepElements.add(topUnit.element)
                stack.remove(at: stack.size - 1)
            }
            let topUnit = stack[stack.size - 1]
            topUnit.stackMember = false
            stack.remove(at: stack.size - 1)
            DetectCircularDep()
            newSccUnits.add(newSccUnit)
        }
        diagUnits.clear()
    }

    public func UpdateSccUnit(): Unit {
        for (unit in newSccUnits) {
            for (element in unit.circularDepElements) {
                for (dep in dependencies(element)) {
                    let target = GetSccUnit(dep)
                    if (!refEq(unit, target)) {
                        unit.AddDeps(target)
                        target.AddUsers(unit)
                    }
                }
            }
        }
    }

    public func GetOrderElement(): ArrayList<T> {
        let sortedNodes = ArrayList<T>()
        let freeNodes = ArrayList<ArenaDepsUnit<T>>()
        for (unit in newSccUnits) {
            if (unit.depsUnits.isEmpty()) {
                freeNodes.add(unit)
            }
        }
        while (!freeNodes.isEmpty()) {
            let curFreeUnit = freeNodes[freeNodes.size - 1]
            freeNodes.remove(at: freeNodes.size - 1)
            for (element in curFreeUnit.circularDepElements) {
                sortedNodes.add(element)
            }
            for (unit in curFreeUnit.userUnits) {
                var idx: Int64 = 0
                var erased = false
                while (idx < unit.depsUnits.size) {
                    if (unit.depsUnits[idx].element.objectId == curFreeUnit.element.objectId) {
                        unit.depsUnits.remove(at: idx)
                        erased = true
                        break
                    }
                    idx++
                }
                if (!erased) {
                    continue
                }
                if (unit.depsUnits.isEmpty()) {
                    freeNodes.add(unit)
                }
            }
        }
        sccUnitsById.clear()
        newSccUnits.clear()
        return sortedNodes
    }

    public func DetectCircularDep(): Unit
    public func GetEleStr(element: T): String

    private func GetUnit(element: T): ArenaDepsUnit<T> {
        return unitsById.get(element.objectId) ??
            throw IllegalStateException("ArenaTarjanSort missing unit: " + GetEleStr(element))
    }

    private func GetSccUnit(element: T): ArenaDepsUnit<T> {
        return sccUnitsById.get(element.objectId) ??
            throw IllegalStateException("ArenaTarjanSort missing SCC unit: " + GetEleStr(element))
    }
}

class ArenaFileCirDepsChecker <: ArenaTarjanSort<AstFile> {
    private let diag: BasicDiagnosticEngine

    public init(diag: BasicDiagnosticEngine, depMap: ArenaFileDepMap) {
        super({ file => depMap.GetDep(file) })
        this.diag = diag
        let files = ArrayList<AstFile>()
        for (entry in depMap.stableOrderValue) { files.add(entry.file) }
        InitDependency(files)
    }

    public override func DetectCircularDep(): Unit {
        if (diagUnits.size <= 1) {
            return
        }
        var diagStr = ""
        for (unit in diagUnits) {
            let fileName = unit.element.fileName
            if (diagStr.isEmpty()) {
                diagStr = fileName
            } else {
                diagStr += " and " + fileName
            }
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.chir_file_might_circular_dependency,
            arguments: [diagStr]).Emit()
    }

    public override func GetEleStr(node: AstFile): String {
        return node.fileName
    }
}

class ArenaVarCirDepsChecker <: ArenaTarjanSort<AstDecl> {
    public var hasCircularDependency: Bool = false

    public init(depMap: ArenaDeclDepMap) {
        super({ decl => depMap.GetDep(decl) })
    }

    public override func DetectCircularDep(): Unit {
        if (diagUnits.size <= 1) {
            return
        }
        for (unit in diagUnits where IsVar(unit.element)) {
            hasCircularDependency = true
            return
        }
    }

    public override func GetEleStr(decl: AstDecl): String {
        return decl.identifier.Val()
    }

    private func IsVar(decl: AstDecl): Bool {
        return decl.astKind == ASTKind.VAR_DECL || decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL
    }
}
