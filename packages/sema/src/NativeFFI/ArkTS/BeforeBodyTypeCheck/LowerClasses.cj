// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeBodyTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::sema.NativeFFI.ArkTS.Utils.*

private func Parent(t: Type): Option<Decl> {
    var target = Ty.GetDeclPtrOfTy(t.GetTy())
    let seen = HashSet<Decl>()
    while (let Some(d) <- target) {
        if (!seen.add(d)) { return None }
        if (let Some(alias) <- (d as TypeAliasDecl)) { target = Ty.GetDeclPtrOfTy(alias.typeNode?.GetTy() ?? None) }
        else { return d }
    }
    return None
}

private func ForeignAncestor(decl: InheritableDecl): Option<Decl> {
    let pending = ArrayList<InheritableDecl>([decl])
    let seen = HashSet<Decl>()
    while (!pending.isEmpty()) {
        let current = pending.remove(at: pending.size - 1)
        if (!seen.add(current)) { continue }
        for (t in current.inheritedTypes) {
            if (let Some(p) <- Parent(t)) {
                if (IsArkTSPreparedInterface(p)) { return p }
                if (let Some(parent) <- (p as InheritableDecl)) { pending.add(parent) }
            }
        }
    }
    return None
}

public func RejectArkTSForeignInterfaceExtend(ed: ExtendDecl, diag: DiagnosticEngine): Unit {
    if (!ed.TestAttr(Attribute.IS_BROKEN) && let Some(ancestor) <- ForeignAncestor(ed)) {
        let ty = ed.extendedType?.GetTy() ?? None
        let target = Ty.GetDeclPtrOfTy(ty)
        if (target?.TestAttr(Attribute.IS_BROKEN) ?? false) { return }
        let name = target?.identifier.Val() ?? if (Ty.IsTyCorrect(ty)) { Ty.ToString(ty) } else { "<extend>" }
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_interface_impl_invalid, ed, name, ancestor.identifier.Val()).Emit()
        ed.EnableAttr(Attribute.IS_BROKEN)
    }
}

private func Refuse(lower: ArkTSLoweringContext, owner: ClassLikeDecl, at: Decl, reason: String): Unit {
    let kind = if (owner is InterfaceDecl) { DiagKindRefactor.sema_arkts_foreign_interface_invalid }
        else { DiagKindRefactor.sema_arkts_foreign_class_invalid }
    DiagnoseRefactor(lower.diag, kind, at, owner.identifier.Val(), reason).Emit()
    at.EnableAttr(Attribute.IS_BROKEN)
    if (owner is InterfaceDecl) { owner.EnableAttr(Attribute.IS_BROKEN) }
}

private func OwnsField(owner: ClassLikeDecl): Bool {
    for (member in owner.GetMemberDecls()) {
        if (member is VarDecl && member.TestAttr(Attribute.COMPILER_ADD) &&
            member.identifier.Val() == ARKTS_CLASS_REF_FIELD) { return true }
    }
    return false
}

private func CheckParents(lower: ArkTSLoweringContext, owner: ClassLikeDecl): Bool {
    var parentWrapper = false
    for (t in owner.inheritedTypes) {
        if (owner is ClassDecl && t.TestAttr(Attribute.COMPILER_ADD)) { continue }
        let parent = Parent(t)
        if (owner is InterfaceDecl) {
            if (let Some(p) <- parent && IsArkTSPreparedInterface(p)) {
                if (p.TestAttr(Attribute.IS_BROKEN)) { owner.EnableAttr(Attribute.IS_BROKEN); return false }
            } else {
                Refuse(lower, owner, owner, "a foreign interface may only inherit another foreign interface")
                return false
            }
        } else if (let Some(p) <- parent) {
            if (!p.HasAnno(Anno.ARKTS) && !p.TestAttr(Attribute.ARKTS)) {
                Refuse(lower, owner, owner, "parent type '" + p.identifier.Val() + "' must be an @ArkTS class or interface")
                return false
            }
            if (IsArkTSClassWrapper(p)) { parentWrapper = true }
        }
    }
    if (owner is ClassDecl && !parentWrapper && !OwnsField(owner)) {
        Refuse(lower, owner, owner, "a wrapper class without its own reference field must have an @ArkTS wrapper parent")
        return false
    }
    return true
}

private func Promote(d: Decl): Unit {
    d.DisableAttr(Attribute.ABSTRACT)
    d.EnableAttr(Attribute.DEFAULT)
    d.EnableAttr(Attribute.INTERFACE_IMPL)
}

private func MemberName(member: Decl): String {
    for (a in member.annotations) {
        if (a.kind == Anno.FOREIGN_NAME && a.args.size == 1 && let Some(e) <- a.args[0].expr &&
            let Some(lit) <- (e as LitConstExpr)) { return lit.stringValue }
    }
    return member.identifier.Val()
}

private func IndexSource(lower: ArkTSLoweringContext, owner: ClassLikeDecl, fd: FuncDecl, sig: Signature,
    prefix: String, refs: HashMap<String, Decl>, kind: String): String {
    if (sig.rest != ARKTS_NO_REST) { Refuse(lower, owner, fd, "an index signature must not use a rest parameter"); return "" }
    let setter = sig.params.size == 2
    var value = sig.result
    if (setter) {
        if (!sig.params[1].isNamedParam) { Refuse(lower, owner, fd, "an index setter's value parameter must be named"); return "" }
        if (sig.result.kind != ArkTSTypeKind.SCALAR || sig.result.scalar != "Unit") {
            Refuse(lower, owner, fd, "an index setter must return Unit")
            return ""
        }
        value = sig.types[1]
    } else if (sig.params.size == 1) {
        if (sig.result.kind != ArkTSTypeKind.OPTIONAL || sig.result.elements.size != 1) {
            Refuse(lower, owner, fd, "an index getter must return Option<T>")
            return ""
        }
        value = sig.result.elements[0]
    } else {
        Refuse(lower, owner, fd, "an index signature takes one key or a key and a named value")
        return ""
    }
    return ArkTSInterfaceIndexSource(sig.types[0], value, setter, prefix, refs, kind)
}

private func LowerMethod(lower: ArkTSLoweringContext, owner: ClassLikeDecl, fd: FuncDecl, loc: ArkTSLocator,
    reported: HashSet<Decl>): Unit {
    let fb = fd.funcBody ?? return;
    let iface = owner is InterfaceDecl
    let wrappingConstructor = fd.TestAttr(Attribute.COMPILER_ADD) && fb.paramLists.size == 1 &&
        !fb.paramLists[0].params.isEmpty() && fb.paramLists[0].params[0].identifier.Val() == ARKTS_CLASS_CTOR_PARAM
    if (fb.body.isSome() || fd.TestAttr(Attribute.IS_BROKEN) || (!iface && wrappingConstructor) ||
        (!iface && fd.TestAttr(Attribute.ABSTRACT)) || fd.identifier.Val() == ARKTS_CLASS_REF_ACCESSOR) { return }
    let operatorMember = if (iface) { fd.TestAttr(Attribute.OPERATOR) } else { fd.op != TokenKind.ILLEGAL }
    let index = operatorMember && fd.identifier.Val() == "[]"
    let call = iface && operatorMember && fd.identifier.Val() == "()"
    for (p in Params(fb)) {
        if (p.assignment.isSome() && (iface || index)) {
            Refuse(lower, owner, fd, if (iface) { "optional parameters on foreign interface members are not supported" }
                else { "optional parameters on an index signature are not supported" })
            return
        }
    }
    let sig = Signature(lower, fd, fb)
    if (!sig.valid) {
        fd.EnableAttr(Attribute.IS_BROKEN)
        if (iface) { owner.EnableAttr(Attribute.IS_BROKEN) }
        return
    }
    if ((iface || !operatorMember) && sig.rest >= 0 &&
        (sig.rest + 1 != sig.types.size || sig.types[sig.rest].kind != ArkTSTypeKind.ARRAY_COPY)) {
        Refuse(lower, owner, fd, "unsupported rest parameter")
        return
    }
    let refs = HashMap<String, Decl>()
    let prefix = ArkTSForeignLocalPrefix(sig.params)
    let kind = if (iface) { "interface" } else { "class" }
    let depth = if (iface) { 0 } else { loc.depth }
    var code = ""
    if (index) { code = IndexSource(lower, owner, fd, sig, prefix, refs, kind) }
    else if (operatorMember && !iface) { Refuse(lower, owner, fd, "operator members on foreign class are not supported"); return }
    else if (call) {
        if (sig.rest != ARKTS_NO_REST) { Refuse(lower, owner, fd, "a call signature must not use a rest parameter"); return }
        code = ArkTSInterfaceCallSource(sig.types, sig.result, prefix, refs)
    } else if (fd.TestAttr(Attribute.CONSTRUCTOR)) {
        let form = if (OwnsField(owner)) { ArkTSConstructorForm.DIRECT } else { ArkTSConstructorForm.SUPER_THUNK }
        code = ArkTSClassConstructorSource(sig.types, depth, prefix, sig.rest, loc.receiver, sig.optionalStart, refs, form)
    } else {
        let recv = if (!iface && fd.TestAttr(Attribute.STATIC)) { ArkTSMemberReceiver.STATIC } else { ArkTSMemberReceiver.INSTANCE }
        code = ArkTSClassMethodSource(sig.types, sig.result, depth, prefix, sig.rest, recv, loc.receiver, sig.optionalStart, refs, kind)
    }
    if (code.isEmpty()) {
        if (!fd.TestAttr(Attribute.IS_BROKEN)) { Refuse(lower, owner, fd, "unsupported member signature") }
        return
    }
    loc.literals[ARKTS_PLACEHOLDER_MEMBER] = MemberName(fd)
    if (InstallArkTSBody(lower, fd, code, loc.literals, refs, owner: owner, reported: reported)) {
        fd.DisableAttr(Attribute.ABSTRACT)
        if (iface) { Promote(fd) }
    } else if (!fd.TestAttr(Attribute.IS_BROKEN)) { Refuse(lower, owner, fd, "cannot generate the wrapper body") }
}

private func LowerProperty(lower: ArkTSLoweringContext, owner: ClassLikeDecl, pd: PropDecl, loc: ArkTSLocator,
    reported: HashSet<Decl>): Unit {
    let iface = owner is InterfaceDecl
    if (!iface && pd.TestAttr(Attribute.ABSTRACT)) { return }
    for (accessors in [pd.getters, pd.setters]) {
        for (fd in accessors) { if ((fd.funcBody?.body ?? None).isSome()) { return } }
    }
    let desc = lower.classify(pd.typeNode, false)
    if (!ArkTSTypeDescGeneratable(desc) || ArkTSTypeDescContainsNothing(desc)) {
        if (let Some(t) <- pd.typeNode) {
            let name = ArkTSDeferredExternalTypeName(t.GetTy())
            if (!name.isEmpty()) { DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_external_type_deferred, t, name).Emit() }
            else if (pd.isVar) {
                DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_param_type_unsupported, t,
                    pd.identifier.Val(), pd.identifier.Val(), Ty.ToString(t.GetTy())).Emit()
            } else {
                DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported, t,
                    Ty.ToString(t.GetTy()), pd.identifier.Val()).Emit()
            }
        }
        pd.EnableAttr(Attribute.IS_BROKEN)
        if (iface) { owner.EnableAttr(Attribute.IS_BROKEN) }
        return
    }
    let recv = if (pd.TestAttr(Attribute.STATIC)) { ArkTSMemberReceiver.STATIC } else { ArkTSMemberReceiver.INSTANCE }
    loc.literals[ARKTS_PLACEHOLDER_MEMBER] = MemberName(pd)
    for (setter in [false, true]) {
        let accessors = if (setter) { pd.setters } else { pd.getters }
        for (fd in accessors) {
            let fb = fd.funcBody ?? continue
            if (setter && (fb.paramLists.isEmpty() || fb.paramLists[0].params.isEmpty())) { continue }
            let refs = HashMap<String, Decl>()
            let code = ArkTSClassPropertySource(desc, setter, recv, if (iface) { 0 } else { loc.depth },
                ArkTSForeignLocalPrefix(ArrayList<FuncParam>()), loc.receiver, refs)
            if (code.isEmpty()) { Refuse(lower, owner, fd, "unsupported property signature") }
            else if (InstallArkTSBody(lower, fd, code, loc.literals, refs, owner: owner, reported: reported)) {
                fd.DisableAttr(Attribute.ABSTRACT)
                if (iface) { Promote(fd) }
            } else if (!fd.TestAttr(Attribute.IS_BROKEN)) { Refuse(lower, owner, fd, "cannot generate the wrapper body") }
            if (iface && fd.TestAttr(Attribute.IS_BROKEN)) { pd.EnableAttr(Attribute.IS_BROKEN) }
        }
    }
    if (iface && !pd.TestAttr(Attribute.IS_BROKEN)) { Promote(pd) }
}

private func MarkImpl(lower: ArkTSLoweringContext, id: InterfaceDecl): Unit {
    if (let Some(cd) <- ArkTSInterfaceImpl(id, lower.imports)) {
        cd.EnableAttr(Attribute.IS_BROKEN)
        cd.EnableAttr(Attribute.HAS_BROKEN)
        for (member in cd.GetMemberDecls()) { member.EnableAttr(Attribute.HAS_BROKEN) }
    }
}

private func Propagate(lower: ArkTSLoweringContext, interfaces: ArrayList<ClassLikeDecl>): Unit {
    var changed = true
    while (changed) {
        changed = false
        for (d in interfaces) {
            if (let Some(id) <- (d as InterfaceDecl) && !id.TestAttr(Attribute.IS_BROKEN)) {
                for (t in id.inheritedTypes) {
                    if (let Some(p) <- Parent(t) && p.TestAttr(Attribute.IS_BROKEN) && p is InterfaceDecl &&
                        (IsArkTSPreparedInterface(p) || p.TestAttr(Attribute.FOREIGN))) {
                        id.EnableAttr(Attribute.IS_BROKEN)
                        MarkImpl(lower, id)
                        changed = true
                        break
                    }
                }
            }
        }
    }
}

// The checker's normal default-argument desugaring owns the synthetic declaration
// and function type interning. The ArkTS pass owns the None return and its binding.
public func LowerArkTSClasses(lower: ArkTSLoweringContext, desugarDefaults: (FuncDecl) -> Unit,
    makeNone: (Ty) -> Expr, functionTy: (Array<Ty>, Ty) -> Ty): Unit {
    let pkg = lower.ctx.curPackage ?? return;
    if (!PassEnabled(pkg)) { return }
    ArkTSDeclOptionsDiagnose(pkg, lower.diag)
    let classes = ArrayList<ClassLikeDecl>()
    let interfaces = ArrayList<ClassLikeDecl>()
    for (file in pkg.files) {
        for (d in file.decls) {
            if (d.TestAttr(Attribute.IS_BROKEN)) { continue }
            if (let Some(c) <- (d as ClassLikeDecl) && IsArkTSClassWrapper(c)) { classes.add(c) }
            else if (let Some(id) <- (d as InterfaceDecl) && IsArkTSPreparedInterface(id)) { interfaces.add(id) }
            else if (!IsArkTSInterfaceImpl(d) && !(d is InterfaceDecl) && !(d is ExtendDecl) &&
                let Some(inheritable) <- (d as InheritableDecl) && let Some(p) <- ForeignAncestor(inheritable)) {
                DiagnoseRefactor(lower.diag, DiagKindRefactor.sema_arkts_foreign_interface_impl_invalid, d,
                    d.identifier.Val(), p.identifier.Val()).Emit()
                d.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }
    for (owners in [classes, interfaces]) {
        Propagate(lower, interfaces)
        for (owner in owners) {
            if (!owner.TestAttr(Attribute.IS_BROKEN) && CheckParents(lower, owner) &&
                let Some(loc) <- GetArkTSLocator(owner, pkg, lower.diag)) {
                let reported = HashSet<Decl>()
                for (member in owner.GetMemberDecls()) {
                    if (let Some(f) <- (member as FuncDecl)) { LowerMethod(lower, owner, f, loc, reported) }
                }
                for (member in owner.GetMemberDecls()) {
                    if (let Some(p) <- (member as PropDecl) && (owner is InterfaceDecl ||
                        !p.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.IS_BROKEN))) { LowerProperty(lower, owner, p, loc, reported) }
                }
            }
            if (let Some(id) <- (owner as InterfaceDecl) && id.TestAttr(Attribute.IS_BROKEN)) { MarkImpl(lower, id) }
        }
    }
    Propagate(lower, interfaces)
    for (cd in classes) {
        if (cd.TestAttr(Attribute.IS_BROKEN)) { continue }
        for (member in cd.GetMemberDecls()) {
            if (let Some(fd) <- (member as FuncDecl) && !fd.TestAttr(Attribute.IS_BROKEN) && let Some(fb) <- fd.funcBody) {
                let params = Params(fb)
                var defaults = false
                for (p in params) {
                    if (p.assignment.isSome()) {
                        defaults = true
                        if (p.desugarDecl.isNone()) { p.DisableAttr(Attribute.HAS_INITIAL) }
                    }
                }
                if (!defaults) { continue }
                for (p in params) { if (let Some(t) <- (p.typeNode?.GetTy() ?? None)) { p.SetTy(t) } }
                if (fd.TestAnyAttr(Attribute.OPEN, Attribute.DEFAULT)) { fd.EnableAttr(Attribute.IS_BROKEN); continue }
                desugarDefaults(fd)
                for (p in params) {
                    if (let Some(d) <- p.desugarDecl && let Some(body) <- d.funcBody && let Some(block) <- body.body) {
                        let ty = p.typeNode?.GetTy() ?? None
                        if (let Some(t) <- ty && t.IsCoreOptionType() && !t.typeArgs.isEmpty() &&
                            let Some(e) <- p.assignment && let Some(ref) <- (e as RefExpr) && ref.ref.identifier.Val() == "None") {
                            for (statement in block.body) {
                                if (let Some(r) <- (statement as ReturnExpr)) {
                                    let none = makeNone(t.typeArgs[0])
                                    CopyNodeScopeInfo(none, e)
                                    Walker(none, visitPre: { node => node.curFile = fd.curFile; VisitAction.WALK_CHILDREN }).Walk()
                                    r.expr = none
                                    r.refFuncBody = body
                                    none.SetTy(t)
                                    r.SetTy(t)
                                }
                            }
                            if (let Some(ret) <- body.retType) { ret.SetTy(t) }
                            block.SetTy(t)
                            let prior = ArrayList<Ty>()
                            for (arg in Params(body)) {
                                lower.classify(arg.typeNode, false)
                                if (let Some(pt) <- (arg.typeNode?.GetTy() ?? None)) { prior.add(pt); arg.SetTy(pt) }
                            }
                            let ft = functionTy(prior.toArray(), t)
                            d.SetTy(ft)
                            body.SetTy(ft)
                            d.EnableAttr(Attribute.IS_CHECK_VISITED)
                            body.EnableAttr(Attribute.IS_CHECK_VISITED)
                        } else { Refuse(lower, cd, fd, "optional member parameters must default to None") }
                    }
                }
            }
        }
    }
}
