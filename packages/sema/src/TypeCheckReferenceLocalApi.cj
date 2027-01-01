package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

// Function types carry their parameter and return types in typeArgs.
public func HasLocalSignature(ty: Ty): Bool {
    if (ty.typeArgs.isEmpty() && !ty.IsFunc()) { return false }
    return HasLocalSignature(ty, HashSet<Ptr<Ty>>())
}

private func HasLocalSignature(ty: Ty, seen: HashSet<Ptr<Ty>>): Bool {
    if (!seen.add(Ptr<Ty>(ty))) { return false }
    if (let Some(ft) <- (ty as FuncTy)) {
        if (ft.retMode != ASTMode.NOT) { return true }
        for (i in 0..ft.paramTys.size) {
            if (ft.ParamMode(i) != ASTMode.NOT) { return true }
        }
    }
    for (arg in ty.typeArgs) {
        if (HasLocalSignature(arg, seen)) { return true }
    }
    return false
}

// An API which only a client with local mode enabled can name: its own mode or its signature is local.
public func IsDisabledLocalAPI(decl: Decl): Bool {
    let mode = if (let Some(pd) <- (decl as PropDecl)) {
        PropertyMode(pd)
    } else if (let Some(fd) <- (decl as FuncDecl)) {
        GetReceiverMode(fd)
    } else if (decl is VarDecl) {
        decl.resolvedMode
    } else { ASTMode.NOT }
    return mode == ASTMode.FULL || (decl.GetTy().map({ ty => HasLocalSignature(ty) }) ?? false)
}

private func HasLocalSignatureCached(ty: Ty, signatures: HashMap<Ptr<Ty>, Bool>): Bool {
    if (ty.typeArgs.isEmpty() && !ty.IsFunc()) { return false }
    let key = Ptr<Ty>(ty)
    if (let Some(found) <- signatures.get(key)) { return found }
    let found = HasLocalSignature(ty)
    signatures[key] = found
    return found
}

internal func LocalModeEnabled(impl: TypeCheckerImpl): Bool {
    return if (let Some(instance) <- impl.ci) { instance.globalOptions.enableLocalMode } else { false }
}

// ResolveNames has expanded aliases on the use-site Type. Visit the source
// files, not the imported declarations, and include signatures without bodies
// or expression references (and children skipped by expression legality).
public func CheckLocalTypeReferences(diag: BasicDiagnosticEngine, impl: TypeCheckerImpl, pkg: Package): Unit {
    if (LocalModeEnabled(impl)) { return }
    let signatures = HashMap<Ptr<Ty>, Bool>()
    for (file in pkg.files) {
        let _ = Walker(file, visitPre: { node: Node =>
            if (node.astKind == ASTKind.REF_TYPE || node.astKind == ASTKind.QUALIFIED_TYPE) {
                if ((let Some(ty) <- node.GetTy()) && HasLocalSignatureCached(ty, signatures)) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, node,
                        arguments: [node.ToString()]).Emit()
                    return VisitAction.SKIP_CHILDREN
                }
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    }
}
