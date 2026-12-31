package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*

func HasForeignParent(body: FuncBody): Bool {
    body.parentClassLike.map({ parent => IsExternalForeign(parent) }) ?? false
}

func CollectPatternVars(pattern: Pattern, out: ArrayList<VarDecl>): Unit {
    match (pattern) {
        case binding: VarPattern =>
            if (let Some(variable) <- binding.varDecl) { out.add(variable) }
        case tuple: TuplePattern =>
            for (child in tuple.patterns) { CollectPatternVars(child, out) }
        case variant: EnumPattern =>
            for (child in variant.patterns) { CollectPatternVars(child, out) }
        case typed: TypePattern =>
            if (let Some(child) <- typed.pattern) { CollectPatternVars(child, out) }
            if (let Some(binding) <- typed.desugarVarPattern) { CollectPatternVars(binding, out) }
        case choice: VarOrEnumPattern =>
            if (let Some(child) <- choice.pattern) { CollectPatternVars(child, out) }
        case exception: ExceptTypePattern =>
            if (let Some(child) <- exception.pattern) { CollectPatternVars(child, out) }
        case command: CommandTypePattern =>
            if (let Some(child) <- command.pattern) { CollectPatternVars(child, out) }
        case _ => ()
    }
}

extend InitializationChecker {
    func CheckInitInFuncBody(body: FuncBody): Unit {
        let outerState = SaveFlow()
        let outerDecls = flowDecls
        let outerExits = flowExits
        let outerTryDepth = flowTryDepth
        let outerScopeTryDepth = tryDepth
        flowTryDepth = 0
        tryDepth = 0
        flowDecls = FlowDecls()
        flowExits = ArrayList<InitFlowExit>()
        flowReachable = true
        // Captured lets retain the enclosing point's possible assignments;
        // assignments made while checking this function never escape back out.
        flowWrites = HashSet<Decl>(0)
        TrackFlowDecls(body)
        if (let Some(funcDecl) <- body.funcDecl) {
            if (IsInstanceConstructor(funcDecl)) {
                if (let Some(owner) <- funcDecl.outerDecl) {
                    for (member in owner.GetMemberDeclPtrs()) {
                        if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(Attribute.INITIALIZED)) {
                            flowDecls.add(member)
                        }
                    }
                }
            }
        }
        currentFuncBodies.add(body)
        if (let Some(generic) <- body.generic) {
            for (typeParam in generic.typeParameters) {
                CheckInitialization(typeParam)
            }
            for (constraint in generic.genericConstraints) {
                CheckInitialization(constraint)
            }
        }
        for (paramList in body.paramLists) {
            CheckInitialization(paramList)
        }
        // Local functions and lambdas may run more than once. Their conditional
        // assignments cannot establish initialization in the enclosing scope.
        let needCheckInLoop = match (body.funcDecl) {
            case Some(fn) => fn.symbol.isSome() && IsDeclaredInsideEnclosingFuncBody(fn)
            case None => true
        }
        if (needCheckInLoop) {
            CheckInitInLoop(body.body)
        } else {
            CheckBlockOption(body.body)
        }
        if (let Some(funcDecl) <- body.funcDecl) {
            if (IsInstanceConstructor(funcDecl)) {
                var completion = SaveFlow()
                for (exit in flowExits) {
                    if (!exit.exceptional && exit.node.astKind == ASTKind.RETURN_EXPR) {
                        completion = MergeFlow(completion, exit.state)
                    }
                }
                RemoveCtorUninitVars(ctorUninitVars, funcDecl)
                let uninitialized = CtorUninitVars(funcDecl)
                if (let Some(owner) <- funcDecl.outerDecl) {
                    for (member in owner.GetMemberDeclPtrs()) {
                        if (member.astKind != ASTKind.VAR_DECL || member.TestAttr(Attribute.STATIC)) { continue }
                        let index = flowDecls.indices.get(member)
                        let initialized = if (let Some(i) <- index) { completion.IsDefinite(i) } else { false }
                        if (!completion.reachable || initialized) {
                            member.EnableAttr(Attribute.INITIALIZED)
                            uninitialized.initializedDecls.add(member)
                        } else if (let Some(_) <- index) {
                            member.DisableAttr(Attribute.INITIALIZED)
                            uninitialized.decls.add(member)
                        }
                    }
                }
                ctorUninitVars.add(uninitialized)
            }
        }
        currentFuncBodies.remove(at: currentFuncBodies.size - 1)
        flowDecls = outerDecls
        flowExits = outerExits
        flowTryDepth = outerTryDepth
        tryDepth = outerScopeTryDepth
        RestoreFlow(outerState)
    }

    func CheckInitInVarWithPatternDecl(vpd: VarWithPatternDecl): Unit {
        if (let Some(initExpr) <- vpd.initializer) {
            CheckInitInExpr(initExpr)
            vpd.EnableAttr(Attribute.INITIALIZED)
        }
        if (let Some(pattern) <- vpd.irrefutablePattern) {
            CheckInitInPattern(pattern)
            let vars = ArrayList<VarDecl>()
            CollectPatternVars(pattern, vars)
            for (varDecl in vars) {
                if (let Some(_) <- vpd.initializer) {
                    varDecl.EnableAttr(Attribute.INITIALIZED)
                } else {
                    varDecl.DisableAttr(Attribute.INITIALIZED)
                }
                varDecl.EnableAttr(Attribute.INITIALIZATION_CHECKED)
            }
        }
        if (let Some(array) <- vpd.annotationsArray) {
            CheckInitInExpr(array)
        }
    }

    func CheckInitInVarDecl(vd: VarDecl): Unit {
        if (let Some(initExpr) <- vd.initializer) {
            let collectingDependencies = IsInstanceMember(vd)
            if (collectingDependencies) {
                currentInitializingVarDependencies = ArrayList<Decl>()
            }
            CheckInitInExpr(initExpr)
            vd.EnableAttr(Attribute.INITIALIZED)
            if (let Some(deps) <- currentInitializingVarDependencies) {
                for (dep in deps) {
                    var foundDependency = false
                    if (let Some(dependencies) <- vd.GetDependenciesOrNone()) {
                        for (existingDependency in dependencies) {
                            if (let Some(existingDecl) <- existingDependency) {
                                if (SameDecl(existingDecl, dep)) {
                                    foundDependency = true
                                    break
                                }
                            }
                        }
                    }
                    if (!foundDependency) {
                        vd.dependencies.add(Some(dep))
                    }
                }
                currentInitializingVarDependencies = None
            }
        } else if (vd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            vd.EnableAttr(Attribute.INITIALIZED)
        }
        if (let Some(array) <- vd.annotationsArray) {
            CheckInitInExpr(array)
        }
    }
}
