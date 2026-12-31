package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import std.core.Box as CoreBox
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.Node as AstNode
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker
import cjcj::ast.IsStaticInitializer as AstIsStaticInitializer
import cjcj::incremental_compilation.IncreKind
import cjcj::utils.{CJC_ASSERT, STATIC_INIT_VAR}

extend ArenaAST2CHIR {
    func GlobalDeclAnalysis(instances: ArrayList<AstDecl>, workers: Int64): ArrayList<ArenaInitFileVars> {
        let funcsAndVars = ElementList()
        let fileAndVarMap = ArrayList<ArenaInitFileVars>()
        funcsAndVarsDepMap = ArenaDeclDepMap()
        localConstVarsDepMap = ArenaDeclDepMap()
        CollectStaticInitFuncInfo()
        CollectFuncsAndVars(funcsAndVars, fileAndVarMap)
        CollectLocalConstFuncAndVars(instances, workers)

        let nodesWithDeps = ElementList()
        for (element in funcsAndVars.stableOrderValue) {
            if (kind == IncreKind.INCR && !element.toBeCompiled && element.identifier.Val() != STATIC_INIT_VAR) {
                continue
            }
            nodesWithDeps.AddElement(element)
        }
        let initOrder = ComputeInitOrder(nodesWithDeps, fileAndVarMap, funcsAndVars, workers)
        FlattenLocalConstVars()
        return initOrder
    }

    private func CollectStaticInitFuncInfo(): Unit {
        for (funcDecl in globalAndMemberFuncs) {
            if (!AstIsStaticInitializer(funcDecl)) {
                continue
            }
            let staticVars = ArrayList<AstDecl>()
            var staticInitVar: Option<AstDecl> = None
            let outerDecl = funcDecl.outerDecl ?? throw IllegalStateException("static initializer has no owner")
            for (memberVar in MemberVars(outerDecl, true)) {
                if (memberVar.identifier.Val() == STATIC_INIT_VAR) {
                    staticInitVar = memberVar
                    continue
                }
                if (let Some(_) <- memberVar.initializer) {
                    continue
                }
                staticVars.add(memberVar)
                varsInitedByStaticInitFunc.add(memberVar)
            }
            staticInitFuncInfoMap[outerDecl] = ArenaStaticInitInfo(RequireFuncDecl(funcDecl), staticInitVar, staticVars)
        }
    }

    private func CollectFuncsAndVars(funcsAndVars: ElementList,
        fileAndVarMap: ArrayList<ArenaInitFileVars>): Unit {
        let fileIndex = ArenaInitFileVarsIndex(fileAndVarMap)
        for (varDecl in globalAndStaticVars) {
            if (varDecl.TestAttr(AstAttribute.STATIC) && varDecl.identifier.Val() != STATIC_INIT_VAR) {
                let fromCommon = varDecl.TestAttr(AstAttribute.FROM_COMMON_PART)
                let initedInStaticInit = varsInitedByStaticInitFunc.contains(varDecl)
                if (!fromCommon && initedInStaticInit) {
                    continue
                }
            }
            funcsAndVars.AddElement(varDecl)
            let file = RequireFile(varDecl)
            let entry = if (let Some(existing) <- fileIndex.Find(file)) {
                existing
            } else {
                let createdEntry = ArenaInitFileVars(file)
                fileAndVarMap.add(createdEntry)
                fileIndex.Add(createdEntry)
                createdEntry
            }
            entry.vars.add(varDecl)
        }
        for (funcDecl in globalAndMemberFuncs) {
            let isMainInvoke = (funcDecl as AstFuncDecl).map({ fn => fn.isMainInvoke }) ?? false
            if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || isMainInvoke) {
                continue
            }
            funcsAndVars.AddElement(funcDecl)
        }
    }

    private func ShouldSkipSelf(funcDecl: AstFuncDecl, funcStack: Int64): Bool {
        if (let Some(_) <- funcDecl.ownerFunc && funcStack == 1) {
            return true
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let genericDecl = funcDecl.genericDecl ??
                throw IllegalStateException("faithful CollectLocalConstDecl generic instantiated func has no generic decl")
            let genericFunc = (genericDecl as AstFuncDecl) ??
                throw IllegalStateException("faithful CollectLocalConstDecl generic decl is not FuncDecl")
            if (!localConstFuncs.HasElement(genericFunc)) {
                return true
            }
        }
        return false
    }

    private func ShouldSkipChildren(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (outerDecl.IsNominalDecl()) {
                return true
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            return true
        }
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (outerDecl.TestAttr(AstAttribute.GENERIC)) {
                return true
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) && IsLocalFunc(funcDecl)) {
            return true
        }
        return false
    }

    func GetOuterDecl(decl: AstDecl): Option<AstDecl> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
                return ownerFunc.outerDecl
            }
        }
        return decl.outerDecl
    }

    func IsLocalFunc(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- GetOuterDecl(funcDecl)) {
            return outerDecl.astKind == ASTKind.FUNC_DECL || outerDecl.astKind == ASTKind.VAR_DECL
        }
        return false
    }

    private func CollectLocalConstDeclSingle(decl: AstDecl, rootIsGlobalDecl: Bool): Unit {
        let funcStack = ArrayList<Int64>()
        funcStack.add(if (rootIsGlobalDecl) { 0 } else { 1 })
        let preVisit = { node: AstNode =>
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (ShouldSkipSelf(funcDecl, funcStack[0])) {
                    funcStack[0]++
                    return AstVisitAction.SKIP_CHILDREN
                }
            }
            if (funcStack[0] != 0) {
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.IsConst()) {
                        localConstVars.AddElement(varDecl)
                    }
                } else if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                    if (funcDecl.IsConst()) {
                        localConstFuncs.AddElement(funcDecl)
                        let funcBody = funcDecl.funcBody ??
                            throw IllegalStateException("faithful CollectLocalConstDecl const func has no FuncBody")
                        if (!funcBody.paramLists.isEmpty()) {
                            for (param in funcBody.paramLists[0].params) {
                                if (let Some(desugarDecl) <- param.desugarDecl) {
                                    localConstFuncs.AddElement(desugarDecl)
                                }
                            }
                        }
                    }
                }
            }
            if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                node.astKind == ASTKind.FUNC_DECL) {
                funcStack[0]++
            }
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (ShouldSkipChildren(funcDecl)) {
                    return AstVisitAction.SKIP_CHILDREN
                }
            }
            return AstVisitAction.WALK_CHILDREN
        }
        let postVisit = { node: AstNode =>
            if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                node.astKind == ASTKind.FUNC_DECL) {
                funcStack[0]--
                CJC_ASSERT(funcStack[0] >= 0)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        AstWalker(decl, localVisits: usesMono, visitPre: preVisit, visitPost: postVisit).Walk()
    }

    private func CollectLocalConstDecl(decls: ArrayList<AstDecl>, rootIsGlobalDecl: Bool, workers: Int64): Unit {
        let total = decls.size
        if (workers <= 1 || total <= 1) {
            for (decl in decls) {
                CollectLocalConstDeclSingle(decl, rootIsGlobalDecl)
            }
            return
        }
        let slotVars = Array<Option<ArrayList<AstDecl>>>(total, repeat: None)
        let slotFuncs = Array<Option<ArrayList<AstDecl>>>(total, repeat: None)
        let needsReplay = Array<Bool>(total, repeat: false)
        ArenaRunSlotWorkers(total, workers, { _ =>
            { i: Int64 =>
                let decl = decls[i]
                let funcStack = Array<Int64>(1, repeat: if (rootIsGlobalDecl) { 0 } else { 1 })
                let foundVars = CoreBox<Option<ArrayList<AstDecl>>>(None)
                let foundFuncs = CoreBox<Option<ArrayList<AstDecl>>>(None)
                let replay = CoreBox<Bool>(false)
                let preVisit = { node: AstNode =>
                    if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                        if (let Some(_) <- funcDecl.ownerFunc && funcStack[0] == 1) {
                            funcStack[0]++
                            return AstVisitAction.SKIP_CHILDREN
                        }
                        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
                            let genericDecl = funcDecl.genericDecl ??
                                throw IllegalStateException("faithful CollectLocalConstDecl generic instantiated func has no generic decl")
                            let genericFunc = (genericDecl as AstFuncDecl) ??
                                throw IllegalStateException("faithful CollectLocalConstDecl generic decl is not FuncDecl")
                            if (rootIsGlobalDecl) {
                                if (!genericFunc.IsConst()) {
                                    funcStack[0]++
                                    return AstVisitAction.SKIP_CHILDREN
                                }
                                replay.value = true
                                return AstVisitAction.STOP_NOW
                            } else if (!localConstFuncs.HasElement(genericFunc)) {
                                funcStack[0]++
                                return AstVisitAction.SKIP_CHILDREN
                            }
                        }
                    }
                    if (funcStack[0] != 0) {
                        if (let Some(varDecl) <- (node as AstVarDecl)) {
                            if (varDecl.IsConst()) {
                                let list = if (let Some(existing) <- foundVars.value) {
                                    existing
                                } else {
                                    let fresh = ArrayList<AstDecl>()
                                    foundVars.value = Some(fresh)
                                    fresh
                                }
                                list.add(varDecl)
                            }
                        } else if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                            if (funcDecl.IsConst()) {
                                let list = if (let Some(existing) <- foundFuncs.value) {
                                    existing
                                } else {
                                    let fresh = ArrayList<AstDecl>()
                                    foundFuncs.value = Some(fresh)
                                    fresh
                                }
                                list.add(funcDecl)
                                let funcBody = funcDecl.funcBody ??
                                    throw IllegalStateException("faithful CollectLocalConstDecl const func has no FuncBody")
                                if (!funcBody.paramLists.isEmpty()) {
                                    for (param in funcBody.paramLists[0].params) {
                                        if (let Some(desugarDecl) <- param.desugarDecl) {
                                            list.add(desugarDecl)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                        node.astKind == ASTKind.FUNC_DECL) {
                        funcStack[0]++
                    }
                    if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                        if (ShouldSkipChildren(funcDecl)) {
                            return AstVisitAction.SKIP_CHILDREN
                        }
                    }
                    return AstVisitAction.WALK_CHILDREN
                }
                let postVisit = { node: AstNode =>
                    if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                        node.astKind == ASTKind.FUNC_DECL) {
                        funcStack[0]--
                        CJC_ASSERT(funcStack[0] >= 0)
                    }
                    return AstVisitAction.WALK_CHILDREN
                }
                AstWalker(decl, localVisits: true, visitPre: preVisit, visitPost: postVisit).Walk()
                if (replay.value) {
                    needsReplay[i] = true
                } else {
                    slotVars[i] = foundVars.value
                    slotFuncs[i] = foundFuncs.value
                }
            }
        })
        for (i in 0..total) {
            if (needsReplay[i]) {
                CollectLocalConstDeclSingle(decls[i], rootIsGlobalDecl)
                continue
            }
            if (let Some(vars) <- slotVars[i]) {
                for (v in vars) { localConstVars.AddElement(v) }
            }
            if (let Some(fns) <- slotFuncs[i]) {
                for (f in fns) { localConstFuncs.AddElement(f) }
            }
        }
    }

    private func CollectLocalConstFuncAndVars(instances: ArrayList<AstDecl>, workers: Int64): Unit {
        let instanceMemberVars = ArrayList<AstDecl>()
        for (decl in nominalDecls) {
            for (member in decl.GetMemberDeclPtrs()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                    instanceMemberVars.add(member)
                }
            }
        }
        if (workers > 1) {
            let combined = ArrayList<AstDecl>(globalAndStaticVars.size + globalAndMemberFuncs.size +
                instanceMemberVars.size)
            for (d in globalAndStaticVars) { combined.add(d) }
            for (d in globalAndMemberFuncs) { combined.add(d) }
            for (d in instanceMemberVars) { combined.add(d) }
            CollectLocalConstDecl(combined, true, workers)
        } else {
            CollectLocalConstDecl(globalAndStaticVars, true, 1)
            CollectLocalConstDecl(globalAndMemberFuncs, true, 1)
            CollectLocalConstDecl(instanceMemberVars, true, 1)
        }

        let instLocalconstFuncs = ArrayList<AstDecl>()
        for (decl in instances) {
            if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
                if (funcDecl.IsConst() && IsLocalFunc(funcDecl)) {
                    instLocalconstFuncs.add(funcDecl)
                }
            }
        }
        CollectLocalConstDecl(instLocalconstFuncs, false, workers)
    }

    private func MarkLocalConstForCompilation(decl: AstDecl): Unit {
        if (!usesMono) { decl.toBeCompiled = true }
    }

    func WillCompile(decl: AstVarDecl): Bool {
        return decl.toBeCompiled || (usesMono && localConstVars.HasElement(decl))
    }

    private func FlattenLocalConstVars(): Unit {
        let flattenedLocalConstVars = ElementList()
        for (element in localConstVars.stableOrderValue) {
            if (element.astKind == ASTKind.VAR_DECL) {
                MarkLocalConstForCompilation(element)
                flattenedLocalConstVars.AddElement(element)
            } else if (let Some(varWithPattern) <- (element as AstVarWithPatternDecl)) {
                MarkLocalConstForCompilation(varWithPattern)
                let allPatterns = ArrayList<AstVarDecl>()
                declarations.FlattenGlobalVarWithPatternDecl(RequirePattern(varWithPattern.irrefutablePattern,
                    "local const var-with-pattern pattern"), allPatterns)
                for (varDecl in allPatterns) {
                    MarkLocalConstForCompilation(varDecl)
                    flattenedLocalConstVars.AddElement(varDecl)
                }
            }
        }
        localConstVars = flattenedLocalConstVars
    }
}
