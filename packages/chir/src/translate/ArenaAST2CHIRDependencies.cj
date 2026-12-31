package cjcj::chir.translate

import cjcj::ast.IsExternalForeign
import cjcj::option.OutputMode
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncParam as AstFuncParam
import cjcj::ast.IsPackageMemberAccess as AstIsPackageMemberAccess
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.Node as AstNode
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker

extend ArenaAST2CHIR {
    func CollectDirectDependencies(root: AstDecl, candidateSet: HashSet<AstDecl>,
        globalVarSet: HashSet<AstDecl>, patternOwnerMap: HashMap<AstDecl, AstDecl>,
        localVisits!: Bool = false): (ArrayList<AstDecl>, ArrayList<AstDecl>) {
        let dependencies = ArrayList<AstDecl>()
        let localConstVarDeps = ArrayList<AstDecl>()
        let dependencySet = HashSet<AstDecl>()
        let localConstVarDepSet = HashSet<AstDecl>()
        AnalysisDepOf(root, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet, candidateSet,
            globalVarSet, patternOwnerMap, localVisits: localVisits)
        return (dependencies, localConstVarDeps)
    }

    private func WalkAndCollectDep(root: AstNode, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: HashSet<AstDecl>,
        localConstVarDepSet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>,
        globalVarSet: HashSet<AstDecl>, patternOwnerMap: HashMap<AstDecl, AstDecl>,
        localVisits!: Bool = false): Unit {
        let visitor = { node: AstNode =>
            if (let Some(expr) <- (node as AstExpr)) {
                if (let Some(first) <- expr.desugarExpr) {
                    var realExpr = first
                    while (let Some(next) <- realExpr.desugarExpr) { realExpr = next }
                    WalkAndCollectDep(realExpr, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                        candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    return AstVisitAction.SKIP_CHILDREN
                }
                return VisitExprAction(expr, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                    candidateSet, globalVarSet, patternOwnerMap)
            }
            if (let Some(param) <- (node as AstFuncParam)) {
                if (let Some(_) <- param.assignment) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        WalkAndCollectDep(desugarDecl, dependencies, localConstVarDeps, dependencySet,
                            localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    }
                    return AstVisitAction.SKIP_CHILDREN
                }
                return AstVisitAction.WALK_CHILDREN
            }
            if (let Some(arg) <- (node as AstFuncArg)) {
                if (arg.TestAttr(AstAttribute.HAS_INITIAL)) {
                    return AstVisitAction.SKIP_CHILDREN
                }
                return AstVisitAction.WALK_CHILDREN
            }
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (let Some(lookup) <- clonesOf && funcDecl.TestAttr(AstAttribute.GENERIC)) {
                    for (instance in lookup(funcDecl)) {
                        WalkAndCollectDep(instance, dependencies, localConstVarDeps, dependencySet,
                            localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    }
                }
                return AstVisitAction.WALK_CHILDREN
            }
            return AstVisitAction.WALK_CHILDREN
        }
        AstWalker(root, localVisits: localVisits || usesMono, visitPre: visitor).Walk()
    }

    func BuildPatternDependencyOwnerMap(nodes: ArrayList<AstDecl>): HashMap<AstDecl, AstDecl> {
        let owners = HashMap<AstDecl, AstDecl>()
        // Global declarations take precedence when a binding appears in both lists.
        for (decls in [globalAndStaticVars, nodes]) {
            for (decl in decls) {
                let owner = (decl as AstVarWithPatternDecl) ?? continue
                let pattern = RequirePattern(owner.irrefutablePattern, "global var-with-pattern pattern")
                AddPatternDependencyOwners(pattern, owner, owners)
            }
        }
        return owners
    }

    private func AddPatternDependencyOwners(pattern: AstPattern, owner: AstDecl,
        out: HashMap<AstDecl, AstDecl>): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            if (let Some(varDecl) <- varPattern.varDecl) {
                if (!out.contains(varDecl)) { out[varDecl] = owner }
            }
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            for (subPattern in tuplePattern.patterns) {
                AddPatternDependencyOwners(subPattern, owner, out)
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            for (subPattern in enumPattern.patterns) {
                AddPatternDependencyOwners(subPattern, owner, out)
            }
        }
    }

    private func VisitExprAction(expr: AstExpr, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: HashSet<AstDecl>,
        localConstVarDepSet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>): AstVisitAction {
        if ((let Some(registry) <- mono) &&
            (let Some(targets) <- registry.catalog.methodTargets.get(expr.objectId))) {
            for (target in targets) {
                AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
        }
        if (let Some(callExpr) <- (expr as AstCallExpr)) {
            return CollectDepInCallExpr(callExpr, dependencies, dependencySet, candidateSet, globalVarSet,
                patternOwnerMap)
        }
        if (let Some(member) <- (expr as AstMemberAccess)) {
            if (let Some(target) <- member.target) {
                if (target.astKind == ASTKind.FUNC_DECL) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
                if (target.astKind == ASTKind.VAR_DECL && target.TestAttr(AstAttribute.STATIC)) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
                if (AstIsPackageMemberAccess(member) && target.astKind == ASTKind.VAR_DECL) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(refExpr) <- (expr as AstRefExpr)) {
            if (let Some(target) <- refExpr.ref.target) {
                let hasRefTarget = target.astKind == ASTKind.FUNC_DECL || target.astKind == ASTKind.VAR_DECL
                if (hasRefTarget && target.TestAnyAttr(AstAttribute.GLOBAL, AstAttribute.STATIC)) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                } else if (hasRefTarget && target.IsConst()) {
                    AddDependency(target, localConstVarDeps, localConstVarDepSet, candidateSet, globalVarSet,
                        patternOwnerMap)
                }
            }
            return AstVisitAction.SKIP_CHILDREN
        }
        if (let Some(arrayExpr) <- (expr as AstArrayExpr)) {
            if (let Some(initFunc) <- arrayExpr.initFunc) {
                AddDependency(initFunc, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(arrayLit) <- (expr as AstArrayLit)) {
            if (let Some(initFunc) <- arrayLit.initFunc) {
                AddDependency(initFunc, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(litConstExpr) <- (expr as AstLitConstExpr)) {
            return CollectDepInLitConstExpr(litConstExpr, dependencies, dependencySet, candidateSet, globalVarSet,
                patternOwnerMap)
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func CollectDepInCallExpr(callExpr: AstCallExpr, dependencies: ArrayList<AstDecl>,
        dependencySet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>): AstVisitAction {
        if (let Some(callee) <- callExpr.resolvedFunction) {
            AddDependency(callee, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
        }
        let argExprs = callExpr.desugarArgs ?? return AstVisitAction.WALK_CHILDREN
        for (argIndex in 0..argExprs.size) {
            let arg = argExprs[argIndex] ?? throw IllegalStateException("missing desugared argument")
            if (arg.TestAttr(AstAttribute.HAS_INITIAL)) {
                let resolved = callExpr.resolvedFunction ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg call has no resolved function")
                let funcBody = resolved.funcBody ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg function has no body")
                let param = funcBody.paramLists[0].params[argIndex]
                let desugarDecl = param.desugarDecl ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg has no desugar decl")
                AddDependency(desugarDecl, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func CollectDepInLitConstExpr(litConstExpr: AstLitConstExpr, dependencies: ArrayList<AstDecl>,
        dependencySet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>): AstVisitAction {
        if (litConstExpr.kind == AstLitConstKind.JSTRING || !litConstExpr.stringValue.isEmpty()) {
            return AstVisitAction.WALK_CHILDREN
        }
        let reference = litConstExpr.ref ?? return AstVisitAction.WALK_CHILDREN
        let target = reference.ref.target ?? return AstVisitAction.WALK_CHILDREN
        let structDecl = (target as AstStructDecl) ?? return AstVisitAction.WALK_CHILDREN
        let body = structDecl.body ?? return AstVisitAction.WALK_CHILDREN
        for (decl in body.decls) {
            if (decl.astKind == ASTKind.VAR_DECL && decl.identifier.Val() == "empty" &&
                decl.TestAttr(AstAttribute.STATIC)) {
                AddDependency(decl, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func AnalysisDepOf(rootDecl: AstDecl, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: HashSet<AstDecl>,
        localConstVarDepSet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>, localVisits!: Bool = false): Unit {
        WalkAndCollectDep(rootDecl, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet, candidateSet,
            globalVarSet, patternOwnerMap, localVisits: localVisits)
        if (let Some(funcDecl) <- (rootDecl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
                if (funcDecl.TestAttr(AstAttribute.STATIC)) {
                    AdditionalAnalysisDepOfStaticInit(funcDecl, dependencies, dependencySet)
                } else {
                    AdditionalAnalysisDepOfNonStaticCtor(funcDecl, dependencies, localConstVarDeps, dependencySet,
                        localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                }
            }
        }
    }

    private func AdditionalAnalysisDepOfNonStaticCtor(funcDecl: AstFuncDecl, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: HashSet<AstDecl>,
        localConstVarDepSet: HashSet<AstDecl>, candidateSet: HashSet<AstDecl>,
        globalVarSet: HashSet<AstDecl>, patternOwnerMap: HashMap<AstDecl, AstDecl>,
        localVisits!: Bool = false): Unit {
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful GlobalDeclAnalysis constructor has no body")
        let parentDecl: AstDecl = if (let Some(parentClassLike) <- funcBody.parentClassLike) {
            parentClassLike
        } else {
            funcBody.parentStruct ?? throw IllegalStateException("constructor has no enclosing type")
        }
        for (memberVar in MemberVars(parentDecl, false)) {
            if (let Some(_) <- memberVar.initializer) {
                WalkAndCollectDep(memberVar, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                    candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
            }
        }
    }

    private func AdditionalAnalysisDepOfStaticInit(staticInit: AstFuncDecl, dependencies: ArrayList<AstDecl>,
        dependencySet: HashSet<AstDecl>): Unit {
        let parentDecl = staticInit.outerDecl ??
            throw IllegalStateException("faithful GlobalDeclAnalysis static init has no outer decl")
        let staticVars = MemberVars(parentDecl, true)
        let filteredDependencies = ArrayList<AstDecl>()
        let filteredSet = HashSet<AstDecl>()
        for (dep in dependencies) {
            if (staticVars.any({ member => member == dep })) {
                continue
            }
            if (filteredSet.add(dep)) {
                filteredDependencies.add(dep)
            }
        }
        for (staticVar in staticVars) {
            if (DoesStaticInitDependOnStaticVar(staticInit, staticVar) && filteredSet.add(staticVar)) {
                filteredDependencies.add(staticVar)
            }
        }
        dependencies.clear()
        for (dep in filteredDependencies) {
            dependencies.add(dep)
            dependencySet.add(dep)
        }
    }

    private func DoesStaticInitDependOnStaticVar(staticInit: AstFuncDecl, staticVar: AstVarDecl): Bool {
        var staticVarInitializerFileId: Option<UInt64> = None
        if (let Some(specific) <- staticVar.specificImplementation) {
            if (let Some(specificStaticVar) <- (specific as AstVarDecl)) {
                if (let Some(initializer) <- specificStaticVar.initializer) {
                    staticVarInitializerFileId = UInt64(initializer.begin.fileID)
                }
            }
        } else if (let Some(initializer) <- staticVar.initializer) {
            staticVarInitializerFileId = UInt64(initializer.begin.fileID)
        }
        let staticInitFileId = UInt64(staticInit.begin.fileID)
        if (let Some(initializerFileId) <- staticVarInitializerFileId) {
            return staticInitFileId != initializerFileId
        }
        return true
    }

    func MemberVars(decl: AstDecl, isStatic: Bool): ArrayList<AstVarDecl> {
        let out = ArrayList<AstVarDecl>()
        for (member in decl.GetMemberDeclPtrs() where member.astKind == ASTKind.VAR_DECL) {
            let variable = RequireVarDecl(member)
            if (variable.TestAttr(AstAttribute.STATIC) == isStatic) { out.add(variable) }
        }
        return out
    }

    func ReplaceCommonDependenciesWithSpecific(dependencies: ArrayList<AstDecl>): Unit {
        var idx: Int64 = 0
        while (idx < dependencies.size) {
            if (let Some(specific) <- dependencies[idx].specificImplementation) {
                dependencies[idx] = specific
            }
            idx++
        }
    }

    func SaveCJMPDependencies(decl: AstDecl, dependencies: ArrayList<AstDecl>): Unit {
        for (dependency in dependencies) {
            decl.dependencies.add(dependency)
        }
    }

    func RestoreCJMPDependencies(decl: AstDecl, dependencies: ArrayList<AstDecl>): Unit {
        for (dependencyOpt in decl.dependencies) {
            if (let Some(dependency) <- dependencyOpt) {
                dependencies.add(dependency)
                if (let Some(specific) <- dependency.specificImplementation) {
                    dependencies.add(specific)
                }
            }
        }
    }

    func MergingSpecific(): Bool {
        return opts.IsCompilingCJMPSpecific()
    }

    func OutputCHIR(): Bool {
        return opts.outputMode == OutputMode.CHIR
    }

    private func AddDependency(dep: AstDecl, dependencies: ArrayList<AstDecl>, dependencySet: HashSet<AstDecl>,
        candidateSet: HashSet<AstDecl>, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>): Unit {
        if (let Some(varDecl) <- (dep as AstVarDecl) && varDecl.TestAttr(AstAttribute.STATIC) &&
            let None <- varDecl.initializer && let Some(outerDecl) <- varDecl.outerDecl &&
            let Some(info) <- staticInitFuncInfoMap.get(outerDecl)) {
            let staticInitVar = info.staticInitVar ??
                throw IllegalStateException("faithful GlobalDeclAnalysis missing static init var")
            AddDependencyImpl(staticInitVar, dependencies, dependencySet)
            return
        }
        let resolvedDep = ResolveVarWithPatternDependency(dep, globalVarSet, patternOwnerMap)
        if (!IsFuncOrVarCandidate(resolvedDep, candidateSet)) {
            return
        }
        AddDependencyImpl(resolvedDep, dependencies, dependencySet)
    }

    private func AddDependencyImpl(depDecl: AstDecl, dependencies: ArrayList<AstDecl>,
        dependencySet: HashSet<AstDecl>): Unit {
        if (dependencySet.add(depDecl)) {
            dependencies.add(depDecl)
        }
    }

    private func ResolveVarWithPatternDependency(dep: AstDecl, globalVarSet: HashSet<AstDecl>,
        patternOwnerMap: HashMap<AstDecl, AstDecl>): AstDecl {
        if (globalVarSet.contains(dep) || !(dep is AstVarDecl)) { return dep }
        return patternOwnerMap.get(dep) ?? dep
    }

    private func IsFuncOrVarCandidate(decl: AstDecl, candidateSet: HashSet<AstDecl>): Bool {
        if (IsExternalForeign(decl) || decl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ENUM_CONSTRUCTOR)) {
            return false
        }
        if (decl.TestAttr(AstAttribute.IMPORTED) && !decl.TestAttr(AstAttribute.SRC_IMPORTED)) {
            return false
        }
        return candidateSet.contains(decl)
    }
}
