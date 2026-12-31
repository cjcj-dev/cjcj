package cjcj::chir.translate

import cjcj::chir.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.File as AstFile
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::incremental_compilation.IncreKind
import cjcj::utils.{CJC_ASSERT, STATIC_INIT_VAR}

extend ArenaAST2CHIR {
    func ComputeInitOrder(nodesWithDeps: ElementList, fileAndVarMap: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<ArenaInitFileVars> {
        let orderedFiles = SortGlobalVarDep(nodesWithDeps, fileAndVarMap, funcsAndVars, workers)
        let initOrder = ArrayList<ArenaInitFileVars>()
        let fileIndex = ArenaInitFileVarsIndex(fileAndVarMap)
        for (file in orderedFiles) {
            let entry = ArenaInitFileVars(file)
            if (let Some(varsInFile) <- fileIndex.Find(file)) {
                entry.vars.add(all: varsInFile.vars)
            }
            initOrder.add(entry)
        }
        funcsAndVars.AddElements(localConstVars.stableOrderValue)
        return SortLocalConstVarDep(initOrder, funcsAndVars, workers)
    }

    private func SortGlobalVarDep(nodesWithDeps: ElementList, fileAndVarMap: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<AstFile> {
        AnalysisDependency(nodesWithDeps, funcsAndVars, workers)

        let fileDependencyMap = ArenaFileDepMap()
        for (decl in funcsAndVars.stableOrderValue) {
            fileDependencyMap.InitDeps(RequireFile(decl))
        }
        let var2varDepsInFile = ArenaDeclDepMap()
        AnalysisFileDependency(funcsAndVarsDepMap, fileDependencyMap, var2varDepsInFile)

        let fileChecker = ArenaFileCirDepsChecker(diag, fileDependencyMap)
        fileChecker.DoTarjanSort()
        fileChecker.UpdateSccUnit()
        let sortedFiles = fileChecker.GetOrderElement()
        if (kind == IncreKind.INCR) {
            for (fileVars in fileAndVarMap) {
                CheckUseBeforeInit(fileVars.vars, var2varDepsInFile)
            }
        }
        return sortedFiles
    }

    private func AnalysisDependency(nodesWithDeps: ElementList, funcsAndVars: ElementList, workers: Int64): Unit {
        let globalVarSet = HashSet<AstDecl>(globalAndStaticVars)
        let candidateSet = HashSet<AstDecl>(funcsAndVars.stableOrderValue)
        for (localConstVar in localConstVars.stableOrderValue) {
            candidateSet.add(localConstVar)
        }
        let nodes = nodesWithDeps.stableOrderValue
        let patternOwnerMap = BuildPatternDependencyOwnerMap(nodes)
        let total = nodes.size
        if (workers <= 1 || total <= 1) {
            for (node in nodes) {
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.TestAttr(AstAttribute.STATIC) && !varDecl.TestAttr(AstAttribute.DEFAULT)) {
                        continue
                    }
                }
                let (dependencies, localConstVarDeps) =
                    CollectDirectDependencies(node, candidateSet, globalVarSet, patternOwnerMap)
                if (MergingSpecific()) {
                    ReplaceCommonDependenciesWithSpecific(dependencies)
                    RestoreCJMPDependencies(node, dependencies)
                }
                if (OutputCHIR()) {
                    SaveCJMPDependencies(node, dependencies)
                }
                funcsAndVarsDepMap.AddDeps(node, dependencies)
                localConstVarsDepMap.AddDeps(node, localConstVarDeps)
            }
            return
        }
        let results = Array<Option<(ArrayList<AstDecl>, ArrayList<AstDecl>)>>(total, repeat: None)
        ArenaRunSlotWorkers(total, workers, { _ =>
            { i: Int64 =>
                let node = nodes[i]
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.TestAttr(AstAttribute.STATIC) && !varDecl.TestAttr(AstAttribute.DEFAULT)) {
                        return
                    }
                }
                results[i] = Some(CollectDirectDependencies(node, candidateSet, globalVarSet,
                    patternOwnerMap, localVisits: true))
            }
        })
        for (i in 0..total) {
            if (let Some((dependencies, localConstVarDeps)) <- results[i]) {
                let node = nodes[i]
                if (MergingSpecific()) {
                    ReplaceCommonDependenciesWithSpecific(dependencies)
                    RestoreCJMPDependencies(node, dependencies)
                }
                if (OutputCHIR()) {
                    SaveCJMPDependencies(node, dependencies)
                }
                funcsAndVarsDepMap.AddDeps(node, dependencies)
                localConstVarsDepMap.AddDeps(node, localConstVarDeps)
            }
        }
    }

    private func AnalysisFileDependency(funcsAndVarsDepMap: ArenaDeclDepMap, fileDependencyMap: ArenaFileDepMap,
        var2varDepsInFile: ArenaDeclDepMap): Unit {
        for (element in funcsAndVarsDepMap.stableOrderValue) {
            let srcDecl = element.decl
            if (srcDecl.astKind != ASTKind.VAR_DECL && srcDecl.astKind != ASTKind.VAR_WITH_PATTERN_DECL) {
                continue
            }
            let visited = HashSet<AstDecl>()
            AnalysisFileDependencyImpl(srcDecl, srcDecl, visited, funcsAndVarsDepMap, fileDependencyMap,
                var2varDepsInFile)
        }
    }

    private func AnalysisFileDependencyImpl(rootDecl: AstDecl, curDecl: AstDecl, visited: HashSet<AstDecl>,
        funcsAndVarsDepMap: ArenaDeclDepMap, fileDependencyMap: ArenaFileDepMap, var2varDepsInFile: ArenaDeclDepMap): Unit {
        if (!funcsAndVarsDepMap.Contains(curDecl)) {
            CJC_ASSERT(curDecl.TestAttr(AstAttribute.SRC_IMPORTED))
            return
        }
        let directDepsOfCurDecl = funcsAndVarsDepMap.GetDep(curDecl)
        for (dep in directDepsOfCurDecl) {
            if (visited.contains(dep)) {
                continue
            }
            visited.add(dep)
            if (dep.astKind == ASTKind.VAR_DECL || dep.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                let rootFile = RequireFile(rootDecl)
                let depFile = RequireFile(dep)
                if (ArenaInitSameFile(rootFile, depFile)) {
                    var2varDepsInFile.AddDep(rootDecl, dep)
                } else {
                    fileDependencyMap.AddDep(rootFile, depFile)
                }
            } else {
                AnalysisFileDependencyImpl(rootDecl, dep, visited, funcsAndVarsDepMap, fileDependencyMap,
                    var2varDepsInFile)
            }
        }
    }

    private func CheckUseBeforeInit(vars: ArrayList<AstDecl>, var2varDepsInFile: ArenaDeclDepMap): Unit {
        let alreadyInited = HashSet<AstDecl>()
        for (varDecl in vars) {
            alreadyInited.add(varDecl)
            if (varDecl.identifier.Val() == STATIC_INIT_VAR) {
                continue
            }
            for (dep in var2varDepsInFile.GetDep(varDecl)) {
                if (!alreadyInited.contains(dep)) {
                    diag.DiagnoseRefactor(BasicDiagKindRefactor.chir_used_before_initialization,
                        arguments: [dep.identifier.Val()]).Emit()
                }
            }
        }
    }

    private func SortLocalConstVarDep(initOrder: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<ArenaInitFileVars> {
        let globalVarsAndLocalConstVars = ArrayList<AstDecl>()
        for (element in funcsAndVars.stableOrderValue) {
            if (element.astKind == ASTKind.VAR_DECL || element.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                globalVarsAndLocalConstVars.add(element)
            }
        }
        if (globalVarsAndLocalConstVars.isEmpty()) {
            return initOrder
        }

        AnalysisDependency(localConstVars, funcsAndVars, workers)
        for (element in localConstVarsDepMap.stableOrderValue) {
            for (dep in element.deps) {
                funcsAndVarsDepMap.AddDep(element.decl, dep)
            }
        }
        let globalVarsAndLocalConstVarsDepMap = ArenaDeclDepMap()
        AnalysisGlobalVarsAndLocalConstVarsDependency(initOrder, globalVarsAndLocalConstVarsDepMap)

        let varDepsChecker = ArenaVarCirDepsChecker(globalVarsAndLocalConstVarsDepMap)
        varDepsChecker.InitDependency(globalVarsAndLocalConstVars)
        varDepsChecker.DoTarjanSort()
        varDepsChecker.UpdateSccUnit()
        let sortedVars = varDepsChecker.GetOrderElement()
        if (varDepsChecker.hasCircularDependency) {
            return initOrder
        }
        return MergeLocalConstVarInitOrder(initOrder, sortedVars)
    }

    private func AnalysisGlobalVarsAndLocalConstVarsDependency(initOrder: ArrayList<ArenaInitFileVars>,
        globalVarsAndLocalConstVarsDepMap: ArenaDeclDepMap): Unit {
        var previous: Option<AstDecl> = None
        for (element in initOrder) {
            for (globalVar in element.vars) {
                if (let Some(previousVar) <- previous) {
                    globalVarsAndLocalConstVarsDepMap.AddDep(globalVar, previousVar)
                }
                previous = globalVar
            }
        }
        for (localConstVar in localConstVars.stableOrderValue) {
            let visited = HashSet<AstDecl>()
            AnalysisGlobalVarsAndLocalConstVarsDependencyImpl(localConstVar, localConstVar, visited,
                globalVarsAndLocalConstVarsDepMap)
        }
    }

    private func AnalysisGlobalVarsAndLocalConstVarsDependencyImpl(rootDecl: AstDecl, curDecl: AstDecl,
        visited: HashSet<AstDecl>, globalVarsAndLocalConstVarsDepMap: ArenaDeclDepMap): Unit {
        CJC_ASSERT(funcsAndVarsDepMap.Contains(curDecl))
        let directDepsOfCurDecl = funcsAndVarsDepMap.GetDep(curDecl)
        for (dep in directDepsOfCurDecl) {
            if (visited.contains(dep)) {
                continue
            }
            visited.add(dep)
            if (dep.astKind == ASTKind.VAR_DECL || dep.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                globalVarsAndLocalConstVarsDepMap.AddDep(rootDecl, dep)
            } else {
                AnalysisGlobalVarsAndLocalConstVarsDependencyImpl(rootDecl, dep, visited,
                    globalVarsAndLocalConstVarsDepMap)
            }
        }
    }

    private func MergeLocalConstVarInitOrder(initOrder: ArrayList<ArenaInitFileVars>,
        sortedVars: ArrayList<AstDecl>): ArrayList<ArenaInitFileVars> {
        let finalInitOrder = ArrayList<ArenaInitFileVars>()
        var sortedIdx: Int64 = 0
        for (pair in initOrder) {
            let fileEntry = ArenaInitFileVars(pair.file)
            if (pair.vars.isEmpty()) {
                finalInitOrder.add(fileEntry)
                continue
            }

            var originalIdx: Int64 = 0
            while (sortedIdx < sortedVars.size) {
                if (pair.vars[originalIdx] == sortedVars[sortedIdx]) {
                    originalIdx++
                }
                fileEntry.vars.add(sortedVars[sortedIdx])
                sortedIdx++
                if (originalIdx == pair.vars.size) {
                    break
                }
            }
            while (originalIdx < pair.vars.size) {
                fileEntry.vars.add(pair.vars[originalIdx])
                originalIdx++
            }
            finalInitOrder.add(fileEntry)
        }
        if (sortedIdx < sortedVars.size) {
            if (finalInitOrder.isEmpty()) {
                let fileEntry = ArenaInitFileVars(RequireFile(sortedVars[sortedIdx]))
                while (sortedIdx < sortedVars.size) {
                    fileEntry.vars.add(sortedVars[sortedIdx])
                    sortedIdx++
                }
                finalInitOrder.add(fileEntry)
            } else {
                let fileEntry = finalInitOrder[finalInitOrder.size - 1]
                while (sortedIdx < sortedVars.size) {
                    fileEntry.vars.add(sortedVars[sortedIdx])
                    sortedIdx++
                }
            }
        }
        return finalInitOrder
    }
}
