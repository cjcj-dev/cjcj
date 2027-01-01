package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateZeroValue, TyOf, WithinFile}
import cjcj::utils.CJC_ASSERT_WITH_MSG

private class ProxiedMembers {
    private let proxies = ArrayList<Decl>()
    private let byOrigin = HashMap<Decl, Decl>()

    public func Add(origin: Decl, proxy: Decl): Unit {
        byOrigin[origin] = proxy
        proxies.add(proxy)
    }

    public func Find(origin: Decl): Option<Decl> {
        return byOrigin.get(origin)
    }

    public func InDeclarationOrder(): ArrayList<Decl> {
        return proxies
    }
}

private class MoveTarget {
    public let impl: ClassDecl
    public let regCompanion: ClassDecl
    public let regCompField: VarDecl

    public init(impl: ClassDecl, regCompanion: ClassDecl, regCompField: VarDecl) {
        this.impl = impl
        this.regCompanion = regCompanion
        this.regCompField = regCompField
    }
}

private func OpenUpForRegCompanions(moved: Decl): Unit {
    moved.DisableAttr(Attribute.PRIVATE)
    moved.DisableAttr(Attribute.INTERNAL)
    moved.DisableAttr(Attribute.PUBLIC)
    moved.EnableAttr(Attribute.PROTECTED)
}

private func RewireMovedField(vd: VarDecl, target: MoveTarget, ctx: InteropContext,
    proxied: ProxiedMembers): Bool {
    if (IsObjCImplRegistryCompanionField(vd)) {
        return false
    }
    if (vd.TestAttr(Attribute.STATIC) && vd.isConst) {
        return false
    }
    let proxy = CreatePropDecl()
    ctx.astInserter.BindTo(target.impl, proxy)
    if (vd.TestAttr(Attribute.STATIC)) {
        ctx.astTransformer.TransformToObjCImplProxyProp(proxy, vd, target.regCompanion)
    } else {
        ctx.astTransformer.TransformToObjCImplProxyProp(proxy, vd, target.regCompField)
        vd.isVar = true
        if (vd.initializer.isNone()) {
            vd.initializer = Some(CreateZeroValue(ctx.importManager, ctx.typeManager, TyOf(vd)))
        }
    }
    OpenUpForRegCompanions(vd)
    proxied.Add(vd, proxy)
    return true
}

private func RewireMovedFunc(fd: FuncDecl, target: MoveTarget, ctx: InteropContext,
    proxied: ProxiedMembers): Bool {
    if (fd.IsFinalizer()) {
        return true
    }
    CJC_ASSERT_WITH_MSG(!IsStaticInitializer(fd), "@ObjCImpl static initializer is rejected by the parser")
    if (fd.TestAttr(Attribute.STATIC)) {
        let proxy = (ASTCloner.Clone(fd) as FuncDecl) ?? throw NoneValueException("Expected FuncDecl")
        ctx.astInserter.BindTo(target.impl, proxy)
        ctx.astTransformer.TransformToObjCImplStaticProxyFunc(proxy, fd, target.regCompanion)
        OpenUpForRegCompanions(fd)
        proxied.Add(fd, proxy)
        return true
    }
    return false
}

private enum Region <: Equatable<Region> {
    | ELSEWHERE
    | IMPL
    | REG_COMPANION
    public operator func ==(other: Region): Bool {
        return match ((this, other)) {
            case (ELSEWHERE, ELSEWHERE) | (IMPL, IMPL) | (REG_COMPANION, REG_COMPANION) => true
            case _ => false
        }
    }
    public operator func !=(other: Region): Bool { return !(this == other) }
}

private func RegionOf(cd: ClassDecl): Region {
    if (IsObjCImplRegistryCompanion(cd)) {
        return Region.REG_COMPANION
    }
    return if (IsObjCImpl(cd)) { Region.IMPL } else { Region.ELSEWHERE }
}

private func IsNamedOnAnotherInstance(node: Node): Bool {
    let maOpt = node as MemberAccess
    let ma = maOpt ?? return false
    let base = ma.baseExpr.getOrThrow() as RefExpr
    if (let Some(ref) <- base) {
        if (ref.isThis || ref.isSuper) {
            return false
        }
        let target = ref.ref.target ?? return true
        return !(target is ClassDecl)
    }
    return true
}

private func RequalifyToRegCompanion(ctx: InteropContext, node: Node): Unit {
    if (let Some(ma) <- (node as MemberAccess)) {
        if (let Some(base) <- (ma.baseExpr.getOrThrow() as RefExpr)) {
            if (base.isThis || base.isSuper) { return }
            let target = base.ref.target ?? return ()
            if (let Some(named) <- ctx.implToRegCompanion.get(target)) {
                ma.baseExpr = Some(WithinFile<RefExpr>(CreateRefExpr(named), node.curFile))
            }
        }
    }
}

private func GetCalleeNamedOnSelf(call: CallExpr): Option<Decl> {
    if (let Some(ref) <- (call.baseFunc.getOrThrow() as RefExpr)) {
        return ref.ref.target
    }
    if (let Some(ma) <- (call.baseFunc.getOrThrow() as MemberAccess)) {
        if (let Some(base) <- (ma.baseExpr.getOrThrow() as RefExpr)) {
            if (base.isThis || base.isSuper) {
                return ma.target
            }
        }
    }
    return None
}

private func FindImportedMovedMember(ctx: InteropContext, impl: ClassDecl, proxy: Decl): Option<Decl> {
    let regCompanion = ctx.GetRegCompanion(impl) ?? return None
    if (let Some(accessor) <- (proxy as FuncDecl)) {
        if (let Some(proxyProperty) <- accessor.propDecl) {
            for (member in regCompanion.GetMemberDecls()) {
                if (member is VarDecl && member.identifier.Val() == proxyProperty.identifier.Val()) {
                    return Some(member)
                }
            }
            return None
        }
    }
    for (member in regCompanion.GetMemberDecls()) {
        if (member is FuncDecl && member.identifier.Val() == proxy.identifier.Val() &&
            member.GetTy() == proxy.GetTy()) {
            return Some(member)
        }
    }
    return None
}

private func RetargetCallee(call: CallExpr, callee: FuncDecl): Unit {
    match (call.baseFunc.getOrThrow()) {
        case ref: RefExpr => ref.ref.target = Some(callee)
        case access: MemberAccess => access.target = Some(callee)
        case _ => throw NoneValueException("Expected a reference or member access")
    }
    call.resolvedFunction = Some(callee)
}

private func ResolveToImportedMovedMember(ctx: InteropContext, call: CallExpr): Unit {
    let proxy = GetCalleeNamedOnSelf(call) ?? return ()
    if (!IsObjCImplMovedMemberProxy(proxy)) { return }
    let impl = GetOwnerClass(proxy) ?? return ()
    if (impl.fullPackageName == ctx.pkg.fullPackageName) { return }
    let moved = FindImportedMovedMember(ctx, impl, proxy) ?? return ()
    if (let Some(fd) <- (moved as FuncDecl)) {
        RetargetCallee(call, fd)
        return
    }
    let field = (moved as VarDecl) ?? throw NoneValueException("Expected a moved field")
    let accessor = (proxy as FuncDecl) ?? throw NoneValueException("Expected a field accessor")
    var access: Expr = WithinFile<RefExpr>(CreateRefExpr(field), call.curFile)
    if (accessor.isSetter) {
        CJC_ASSERT_WITH_MSG(!call.args.isEmpty(), "expected the value a property setter is called with")
        access = CreateAssignExpr(access, call.args[0].expr.getOrThrow(),
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
        access.curFile = call.curFile
    }
    access.sourceExpr = Some(call)
    call.desugarExpr = Some(access)
}

private func RewriteAsDirectFieldAccess(node: Node, userField: VarDecl, proxy: Decl): Bool {
    let isStatic = userField.TestAttr(Attribute.STATIC)
    let curFile = node.curFile
    let receiver: Expr = if (isStatic) {
        WithinFile<RefExpr>(CreateRefExpr(GetOwnerClass(userField).getOrThrow()), curFile)
    } else {
        WithinFile<RefExpr>(CreateRefExpr(GetObjCImplRegCompanionField(GetOwnerClass(proxy).getOrThrow()).getOrThrow()), curFile)
    }
    let fieldAccess = WithinFile<MemberAccess>(CreateMemberAccess(receiver, userField), curFile)
    if (let Some(ref) <- (node as RefExpr)) {
        fieldAccess.sourceExpr = Some(ref)
        ref.desugarExpr = Some(fieldAccess)
        return true
    }
    let ma = (node as MemberAccess) ?? throw NoneValueException("Expected member access")
    let baseRef = ma.baseExpr.getOrThrow() as RefExpr
    if (isStatic || (baseRef?.isThis ?? false)) {
        fieldAccess.sourceExpr = Some(ma)
        ma.desugarExpr = Some(fieldAccess)
        return true
    }
    return false
}

private func RewriteObjCImplMembersAccess(ctx: InteropContext, proxied: ProxiedMembers): Unit {
    let region = Box<Region>(Region.ELSEWHERE)
    let hasPropsResolved = Box<Bool>(false)
    let walker = Walker(ctx.pkg, visitPre: {node: Node =>
        if (!node.IsSamePackage(ctx.pkg)) {
            return VisitAction.SKIP_CHILDREN
        }
        if (let Some(cd) <- (node as ClassDecl)) {
            region.value = RegionOf(cd)
        }
        if (let Some(call) <- (node as CallExpr)) {
            if (let Some(callee) <- call.resolvedFunction) {
                if (region.value == Region.REG_COMPANION) {
                    ResolveToImportedMovedMember(ctx, call)
                } else if (let Some(proxy) <- proxied.Find(callee)) {
                    call.resolvedFunction = proxy as FuncDecl
                }
            }
        }
        let target = match (node) {
            case ref: RefExpr => ref.ref.target ?? return VisitAction.WALK_CHILDREN
            case ma: MemberAccess => ma.target ?? return VisitAction.WALK_CHILDREN
            case _ => return VisitAction.WALK_CHILDREN
        }
        let proxy = proxied.Find(target) ?? return VisitAction.WALK_CHILDREN
        if (region.value == Region.REG_COMPANION && !IsNamedOnAnotherInstance(node)) {
            RequalifyToRegCompanion(ctx, node)
            return VisitAction.WALK_CHILDREN
        }
        if (region.value == Region.IMPL && let Some(field) <- (target as VarDecl) &&
            RewriteAsDirectFieldAccess(node, field, proxy)) {
            return VisitAction.SKIP_CHILDREN
        }
        if (let Some(ref) <- (node as RefExpr)) {
            ref.ref.target = Some(proxy)
        } else if (let Some(ma) <- (node as MemberAccess)) {
            ma.target = Some(proxy)
        }
        hasPropsResolved.value = hasPropsResolved.value || target is VarDecl
        return VisitAction.WALK_CHILDREN
    }, visitPost: {node: Node =>
        if (node is ClassDecl) {
            region.value = Region.ELSEWHERE
        }
        return VisitAction.KEEP_DECISION
    })
    let _ = walker.Walk()
    if (hasPropsResolved.value) {
        ctx.desugarPropRef(ctx.pkg)
    }
}

public class MoveImplMembersToRegCompanion <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        let proxied = ProxiedMembers()
        for (impl in ctx.impls) {
            if (impl.TestAttr(Attribute.IS_BROKEN)) {
                continue
            }
            let regCompanion = ctx.implToRegCompanion.get(impl).getOrThrow()
            let field = GetObjCImplRegCompanionField(impl).getOrThrow()
            let target = MoveTarget(impl, regCompanion, field)
            let members = impl.GetMemberDecls()
            var i: Int64 = 0
            while (i < members.size) {
                let member = members[i]
                var shouldMove = false
                if (let Some(vd) <- (member as VarDecl)) {
                    shouldMove = RewireMovedField(vd, target, ctx, proxied)
                } else if (let Some(fd) <- (member as FuncDecl)) {
                    shouldMove = RewireMovedFunc(fd, target, ctx, proxied)
                }
                if (shouldMove) {
                    ctx.astInserter.InsertInto(regCompanion, member)
                    members.remove(at: i)
                } else {
                    i++
                }
            }
        }
        RewriteObjCImplMembersAccess(ctx, proxied)
        for (proxy in proxied.InDeclarationOrder()) {
            let owner = proxy.outerDecl.flatMap({ decl => decl as ClassDecl }) ??
                throw NoneValueException("Expected a proxy owner class")
            ctx.astInserter.InsertInto(owner, proxy)
        }
    }
}
