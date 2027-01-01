package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

internal func BoundMethodEnclosingMode(ctx: ASTContext, scopeName: String): ASTMode {
    // `this` belongs to the nearest instance member: lambdas, nested and static functions have none.
    let owner = ScopeManager.GetCurSatisfiedSymbolUntilTopLevel(ctx, scopeName, { sym: Symbol =>
        sym.node.flatMap({ node => node as FuncDecl }).map({ fd => OwnsThis(fd) }) ?? false
    }).flatMap({ sym => sym.node }).flatMap({ node => node as FuncDecl })
    match (owner) {
        case Some(fd) => GetReceiverMode(fd)
        case None => ASTMode.NOT
    }
}

// Rank bound methods only after generic/type matching has established which
// signatures are viable. Equal receiver modes never break an overload tie.
internal func FilterBoundMethodReceivers(tm: TypeManager, ctx: ASTContext, expr: NameReferenceExpr,
    targets: ArrayList<FuncDecl>): Unit {
    if (expr.callOrPattern.isSome()) { return }
    var hasMethod = false
    for (fd in targets) {
        if (IsInstanceMember(fd) && !fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
            hasMethod = true
            break
        }
    }
    if (!hasMethod) { return }
    let enclosing = BoundMethodEnclosingMode(ctx, expr.scopeName)
    let base = (expr as MemberAccess).flatMap({ ma => ma.baseExpr })
    let actualMode: Option<ASTMode> = if (let Some(obj) <- base) {
        CallSiteMode(tm, obj, enclosing, HashSet<Decl>())
    } else { Some(enclosing) }
    let actual = KnownReceiverMode(tm, actualMode)
    let receiverTy = if (let Some(obj) <- base) { obj.GetTy() }
        else { GetCurInheritableDecl(ctx, expr.scopeName).flatMap({ d => d.GetTy() }) }
    let copy = IsModalCopyType(tm, receiverTy)
    var best = 0
    let ranks = ArrayList<Int64>()
    for (fd in targets) {
        let mode = GetReceiverMode(fd)
        let rank: Int64 = if (!IsInstanceMember(fd) || fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
            -1 // No bound receiver to compare.
        } else if (let Some(m) <- actual) {
            if (m == mode) { 3 } else if (m.IsSubMode(mode)) { 2 } else if (copy) { 1 } else { 0 }
        } else {
            // Without a known mode every viable signature stays legal. Prefer the ordinary
            // receiver when it competes, as constructor calls do.
            if (mode == ASTMode.NOT) { 2 } else { 1 }
        }
        ranks.add(rank)
        if (rank > best) { best = rank }
    }
    var i = targets.size
    while (i > 0) {
        i--
        if (ranks[i] >= 0 && (ranks[i] == 0 || ranks[i] < best)) { targets.remove(at: i) }
    }
}

internal func IsModalCopyType(tm: TypeManager, ty: Option<Ty>): Bool {
    match (ty) {
        case Some(value) => tm.IsModalCopyType(value)
        case None => false
    }
}

// Without the local mode API every value is ordinary, so an unknown receiver is NOT.
internal func KnownReceiverMode(tm: TypeManager, actual: Option<ASTMode>): Option<ASTMode> {
    if (actual.isNone() && !tm.localModeEnabled) { return Some(ASTMode.NOT) }
    return actual
}

// Keep the properties which admit the receiver mode, then drop HALF next to a more specific one.
// Unlike a method call, a Copyable receiver does not make a mismatched accessor viable.
internal func FilterPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext, expr: Expr,
    base: Option<Expr>, targets: ArrayList<Option<Decl>>): Bool {
    var firstProperty: Option<Decl> = None
    for (candidate in targets) {
        if ((let Some(t) <- candidate) && t is PropDecl && IsInstanceMember(t)) {
            firstProperty = Some(t)
            break
        }
    }
    let first = firstProperty ?? return true
    // Diagnose a missing implicit receiver before ranking its accessor overloads.
    if ((let Some(re) <- (expr as RefExpr)) && !IsLegalAccessFromStaticFunc(tm, Some(diag), ctx, re, first)) {
        return false
    }
    let before = ArrayList<Option<Decl>>(targets)
    let enclosing = BoundMethodEnclosingMode(ctx, expr.scopeName)
    let actualMode = if (let Some(b) <- base) { CallSiteMode(tm, b, enclosing, HashSet<Decl>()) } else { Some(enclosing) }
    let actual = KnownReceiverMode(tm, actualMode)
    let admits = { mode: ASTMode => actual.map({ m => m.IsSubMode(mode) }) ?? true }
    var hasSpecific = false
    for (candidate in targets) {
        if ((let Some(t) <- candidate) && (let Some(pd) <- (t as PropDecl)) && IsInstanceMember(t)) {
            let mode = PropertyMode(pd)
            if (mode != ASTMode.HALF && admits(mode)) { hasSpecific = true }
        }
    }
    let specificAdmitted = hasSpecific
    targets.removeIf({ target =>
        if ((let Some(t) <- target) && (let Some(pd) <- (t as PropDecl)) && IsInstanceMember(t)) {
            let mode = PropertyMode(pd)
            !admits(mode) || (mode == ASTMode.HALF && specificAdmitted)
        } else {
            false
        }
    })
    return CheckPropertyReceivers(diag, tm, expr, first, before, targets)
}

// Report properties of the right name whose accessors all reject the receiver, or stay equally specific.
private func CheckPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, expr: Expr, first: Decl,
    before: ArrayList<Option<Decl>>, after: ArrayList<Option<Decl>>): Bool {
    let kept = ArrayList<PropDecl>()
    for (candidate in after) {
        let decl = candidate ?? continue
        let pd = (decl as PropDecl) ?? return true
        kept.add(pd)
    }
    var ambiguous = false
    for (pd in kept) { if (PropertyMode(pd) != PropertyMode(kept[0])) { ambiguous = true } }
    if (!kept.isEmpty() && !ambiguous) { return true }
    if (kept.isEmpty() && !tm.localModeEnabled) {
        for (candidate in before) {
            if ((let Some(decl) <- candidate) && IsDisabledLocalAPI(decl)) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, expr,
                    arguments: [decl.identifier.Val()]).Emit()
                return false
            }
        }
    }
    let kind = if (ambiguous) { BasicDiagKindRefactor.sema_ambiguous_match } else {
        BasicDiagKindRefactor.sema_no_match_prop_accessor_for_call }
    let builder = DiagnoseRefactor(diag, kind, expr, arguments: [first.identifier.Val()])
    for (candidate in (if (ambiguous) { after } else { before })) {
        if (let Some(decl) <- candidate) {
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl), "found candidate")
        }
    }
    builder.Emit()
    return false
}

// Member access on a value receiver, including a generic receiver resolved through its upper bounds.
public func TypeCheckReferenceFilterPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext,
    ma: MemberAccess, targets: ArrayList<Decl>): Bool {
    let candidates = ArrayList<Option<Decl>>()
    for (candidate in targets) { candidates.add(Some(candidate)) }
    let valid = FilterPropertyReceivers(diag, tm, ctx, ma, ma.baseExpr, candidates)
    targets.clear()
    if (!valid) { return false }
    for (candidate in candidates) { if (let Some(decl) <- candidate) { targets.add(decl) } }
    return true
}
