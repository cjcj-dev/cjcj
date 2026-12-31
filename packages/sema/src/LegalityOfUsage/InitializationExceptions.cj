package cjcj::sema.LegalityOfUsage

import std.collection.*
import cjcj::ast.*

extend InitializationChecker {
    private func ApplyFinallyState(input: InitFlowState, entry: InitFlowState,
        output: InitFlowState): InitFlowState {
        let definite = Array<Bool>(max(input.definite.size, output.definite.size),
            { i => input.IsDefinite(i) || (output.IsDefinite(i) && !entry.IsDefinite(i)) })
        let result = InitFlowState(input.reachable && output.reachable, definite: definite)
        CopyFlowSet(result.possible, input.possible)
        CopyFlowSet(result.writes, input.writes)
        for (decl in output.writes) {
            result.possible.add(decl)
            result.writes.add(decl)
        }
        return result
    }

    private func ClassDerivesFrom(ty: Ty, target: Decl): Bool {
        var current = ty as ClassTy
        while (let Some(classTy) <- current) {
            if (let Some(decl) <- classTy.decl) {
                if (SameDecl(decl, target)) { return true }
            }
            current = classTy.GetSuperClassTy()
        }
        return false
    }

    private func CatchTypes(pattern: Pattern): ArrayList<Ty> {
        let result = ArrayList<Ty>()
        if (let Some(exceptPattern) <- (pattern as ExceptTypePattern)) {
            for (typeNode in exceptPattern.types) {
                if (let Some(ty) <- typeNode.GetTy()) { result.add(ty) }
            }
        } else if (let Some(ty) <- pattern.GetTy()) {
            result.add(ty)
        }
        return result
    }

    private func IsCoreExceptionRoot(ty: Ty, name: String): Bool {
        let decl = Ty.GetDeclPtrOfTy(ty) ?? return false
        return decl.fullPackageName == "std.core" && decl.identifier.Val() == name
    }

    private func ExceptionRoot(ty: Ty): String {
        var current = ty as ClassTy
        while (let Some(classTy) <- current) {
            if (IsCoreExceptionRoot(classTy, "Exception")) { return "Exception" }
            if (IsCoreExceptionRoot(classTy, "Error")) { return "Error" }
            current = classTy.GetSuperClassTy()
        }
        return ""
    }

    private func CatchMayReceive(pattern: Pattern, exit: InitFlowExit): Bool {
        if (!(exit.node is ThrowExpr)) {
            for (ty in CatchTypes(pattern)) {
                let root = ExceptionRoot(ty)
                if ((root == "Exception" && exit.exceptions) || (root == "Error" && exit.errors) ||
                    root.isEmpty()) { return true }
            }
            return false
        }
        let throwExpr = (exit.node as ThrowExpr) ?? return true
        let thrown = throwExpr.expr ?? return true
        let thrownTy = thrown.GetTy() ?? return true
        let thrownDecl = Ty.GetDeclPtrOfTy(thrownTy) ?? return true
        for (caughtTy in CatchTypes(pattern)) {
            let caughtDecl = Ty.GetDeclPtrOfTy(caughtTy) ?? return true
            if (ClassDerivesFrom(thrownTy, caughtDecl) || ClassDerivesFrom(caughtTy, thrownDecl)) { return true }
        }
        return false
    }

    private func CatchCoversExit(pattern: Pattern, exit: InitFlowExit): Bool {
        if (!(exit.node is ThrowExpr)) {
            for (ty in CatchTypes(pattern)) {
                if (IsCoreExceptionRoot(ty, "Exception")) { exit.exceptions = false }
                if (IsCoreExceptionRoot(ty, "Error")) { exit.errors = false }
            }
            return !exit.exceptions && !exit.errors
        }
        let throwExpr = (exit.node as ThrowExpr) ?? return false
        let thrown = throwExpr.expr ?? return false
        let thrownTy = thrown.GetTy() ?? return false
        for (caughtTy in CatchTypes(pattern)) {
            let caughtDecl = Ty.GetDeclPtrOfTy(caughtTy) ?? continue
            if (ClassDerivesFrom(thrownTy, caughtDecl)) { return true }
        }
        return false
    }

    func CheckInitInTryExpr(tryExpr: TryExpr): Bool {
        TrackFlowDecls(tryExpr)
        var result = true
        let start = flowExits.size
        flowTryDepth++
        // Resource acquisition and the generated close calls are part of the
        // protected region. Keep acquisition failures separate from normal flow.
        for (resource in tryExpr.resourceSpec) { CheckInitialization(resource) }
        let entry = SaveFlow()
        tryDepth++
        if (let Some(lambda) <- tryExpr.tryLambda) {
            CheckInitialization(lambda)
            RecordFlowExit(tryExpr, exceptional: true, terminates: false)
        } else {
            CheckBlockOption(tryExpr.tryBlock)
        }
        tryDepth--
        if (!tryExpr.resourceSpec.isEmpty()) {
            RecordFlowExit(tryExpr, exceptional: true, terminates: false)
        }
        var normal = SaveFlow()
        let pending = ArrayList<InitFlowExit>()
        let exceptions = ArrayList<InitFlowExit>()
        for (exit in TakeFlowExits(start)) {
            if (exit.exceptional) { exceptions.add(exit) } else { pending.add(exit) }
            if (!tryExpr.resourceSpec.isEmpty() && !exit.exceptional) {
                // close() also runs on return/break/continue and can replace
                // that transfer with an exception consumed by this try's catch.
                exceptions.add(InitFlowExit(tryExpr, exit.state, true))
            }
        }
        for (idx in 0..tryExpr.catchBlocks.size) {
            var exceptional = InitFlowState(false)
            for (exit in exceptions) {
                if (idx >= tryExpr.catchPatterns.size || CatchMayReceive(tryExpr.catchPatterns[idx], exit)) {
                    exceptional = MergeFlow(exceptional, exit.state)
                }
            }
            RestoreFlow(exceptional)
            if (idx < tryExpr.catchPatterns.size) {
                let pattern = tryExpr.catchPatterns[idx]
                result = CheckInitInPattern(pattern) && result
                var i: Int64 = 0
                while (i < exceptions.size) {
                    if (CatchCoversExit(pattern, exceptions[i])) { exceptions.remove(at: i) } else { i++ }
                }
            }
            CheckInitialization(tryExpr.catchBlocks[idx])
            normal = MergeFlow(normal, SaveFlow())
            for (exit in TakeFlowExits(start)) { pending.add(exit) }
        }
        for (exit in exceptions) { pending.add(exit) }
        for (handler in tryExpr.handlers) {
            RestoreFlow(entry)
            result = CheckPatternOption(handler.commandPattern) && result
            if (let Some(lambda) <- handler.desugaredLambda) {
                CheckInitInExpr(lambda)
            } else {
                CheckBlockOption(handler.block)
            }
            // A handler is invoked through its own lambda, not by falling
            // through the surrounding try/catch. Its transfers remain local.
            let _ = TakeFlowExits(start)
            RestoreFlow(entry)
        }
        if (let Some(finallyBlock) <- tryExpr.finallyBlock) {
            var finallyEntry = normal
            for (exit in pending) { finallyEntry = MergeFlow(finallyEntry, exit.state) }
            RestoreFlow(finallyEntry)
            flowWrites = HashSet<Decl>(0)
            CheckInitialization(finallyBlock)
            let finallyOutput = SaveFlow()
            for (exit in pending) {
                let state = ApplyFinallyState(exit.state, finallyEntry, finallyOutput)
                if (state.reachable) {
                    let outgoing = InitFlowExit(exit.node, state, exit.exceptional)
                    outgoing.exceptions = exit.exceptions
                    outgoing.errors = exit.errors
                    flowExits.add(outgoing)
                }
            }
            RestoreFlow(ApplyFinallyState(normal, finallyEntry, finallyOutput))
        } else {
            for (exit in pending) { flowExits.add(exit) }
            RestoreFlow(normal)
        }
        flowTryDepth--
        return result
    }
}
