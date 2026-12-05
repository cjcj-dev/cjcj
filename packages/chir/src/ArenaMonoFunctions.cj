package cjcj::chir

import std.collection.*
import std.core.Box as CoreBox
import cjcj::ast.{ASTKind, Attribute as AstAttr, ArrayExpr, ArrayLit, ArrayTy, CallExpr, ClassThisTy,
    ClassTy, Decl, EnumTy, Expr, FuncDecl, FuncTy, GenericsTy, InterfaceTy, IntersectionTy, IsInstanceConstructor,
    MemberAccess, MonoCatalog, MonoItem, MonoKey, NameReferenceExpr, Node, RefEnumTy, StructTy, TupleTy, Ty,
    TypeAliasTy, TypeKind as AstTypeKind, TypeSubst, UnionTy, VArrayTy, VarDecl, VisitAction, Walker}
import cjcj::sema.{GenerateTypeMapping, GetRealTarget, TypeManager}

private func SameMonoType(left: Ty, right: Ty): Bool {
    if (refEq(left, right)) { return true }
    if (left.kindIndex != right.kindIndex || left.name != right.name || left.TypeArgCount() != right.TypeArgCount() ||
        left.HasGeneric() || right.HasGeneric()) { return false }
    if ((left is ClassThisTy) != (right is ClassThisTy) || (left is RefEnumTy) != (right is RefEnumTy)) { return false }
    if ((left.IsNominal() || left.kind == AstTypeKind.TYPE) && MonoNominalId(left) != MonoNominalId(right)) {
        return false
    }
    match (left) {
        case u: UnionTy => return SameMonoMembers(u.tys, ((right as UnionTy) ?? return false).tys)
        case i: IntersectionTy => return SameMonoMembers(i.tys, ((right as IntersectionTy) ?? return false).tys)
        case f: FuncTy =>
            let r = (right as FuncTy) ?? return false
            if (!f.SameModes(r) || f.isClosureTy != r.isClosureTy || f.isC != r.isC ||
                f.hasVariableLenArg != r.hasVariableLenArg || f.noCast != r.noCast) { return false }
        case t: TupleTy => if (t.isClosureTy != ((right as TupleTy) ?? return false).isClosureTy) { return false }
        case a: ArrayTy => if (a.dims != ((right as ArrayTy) ?? return false).dims) { return false }
        case a: VArrayTy => if (a.size != ((right as VArrayTy) ?? return false).size) { return false }
        case _ => ()
    }
    for (i in 0..left.TypeArgCount()) {
        if (!SameMonoType(left.TypeArgAt(i), right.TypeArgAt(i))) { return false }
    }
    return true
}

// Sema can rebind decl to an instance. The interning key uses the original declPtr.
private func MonoNominalId(ty: Ty): Option<Int64> {
    match (ty) {
        case c: ClassTy => c.declPtr.map({ d => d.objectId })
        case i: InterfaceTy => i.declPtr.map({ d => d.objectId })
        case s: StructTy => s.declPtr.map({ d => d.objectId })
        case e: EnumTy => e.declPtr.map({ d => d.objectId })
        case a: TypeAliasTy => a.declPtr.map({ d => d.objectId })
        case _ => None
    }
}

private func SameMonoMembers(left: ArrayList<Ty>, right: ArrayList<Ty>): Bool {
    if (left.size != right.size) { return false }
    let used = Array<Bool>(right.size, repeat: false)
    for (ty in left) {
        var i = 0
        while (i < right.size && (used[i] || !SameMonoType(ty, right[i]))) { i++ }
        if (i == right.size) { return false }
        used[i] = true
    }
    return true
}

private func SameMonoBindings(left: TypeSubst, right: TypeSubst): Bool {
    if (left.entries.size != right.entries.size) { return false }
    for (i in 0..left.entries.size) {
        if (left.entries.KeyAt(i) != right.entries.KeyAt(i) ||
            !SameMonoType(left.entries.ValueAt(i), right.entries.ValueAt(i))) { return false }
    }
    return true
}

class ArenaMonoFunctions {
    let catalog: MonoCatalog
    let manager: TypeManager
    private let shells: HashMap<MonoKey, Function>
    private let byId: HashMap<FuncId, Function>
    private let byDecl: HashMap<Int64, ArrayList<MonoItem>>

    init(catalog: MonoCatalog, manager: TypeManager) {
        this.catalog = catalog
        this.manager = manager
        shells = HashMap<MonoKey, Function>()
        byId = HashMap<FuncId, Function>()
        byDecl = HashMap<Int64, ArrayList<MonoItem>>()
        let names = HashSet<String>()
        for (item in catalog.funcItems) {
            if (!names.add(item.mangledName)) {
                throw IllegalStateException("duplicate catalog function name " + item.mangledName)
            }
            let id = item.genericDecl.objectId
            if (!byDecl.contains(id)) { byDecl[id] = ArrayList<MonoItem>() }
            byDecl[id].add(item)
        }
    }

    // Registration finishes before the body workers start. Substitution may intern
    // composite semantic types, so only the completed catalog indexes are shared.
    init(registry: ArenaMonoFunctions, chunk: UInt64) {
        catalog = registry.catalog
        shells = registry.shells
        byId = registry.byId
        byDecl = registry.byDecl
        manager = registry.manager.ForkForBodyLight(chunk)
    }

    func Register(item: MonoItem, fn: Function): Unit {
        let key = MonoKey(item.genericDecl, item.subst)
        if (shells.contains(key)) { throw IllegalStateException("duplicate catalog function key for " + item.mangledName) }
        shells[key] = fn
    }
    func Bind(id: FuncId, fn: Function): Unit { byId[id] = fn }
    func Shell(id: FuncId): Function { return byId[id] }
    func Shell(item: MonoItem): Function { return shells[MonoKey(item.genericDecl, item.subst)] }

    // None means that this reference has no concrete specialization to dispatch to.
    // An empty or incomplete mapping for a generic target still requires a catalog hit.
    func ConcreteBindings(ref: Option<NameReferenceExpr>, target: FuncDecl, result: Option<Ty>,
        active: Option<TypeSubst>): Option<TypeSubst> {
        if (target.TestAttr(AstAttr.INTRINSIC) ||
            (target.TestAttr(AstAttr.GENERIC_INSTANTIATED) && !target.TestAttr(AstAttr.GENERIC))) { return None }
        let args = ArrayList<Ty>()
        let resolve = { ty: Ty => if (let Some(subst) <- active) { manager.GetInstantiatedTy(ty, subst) } else { ty } }
        if (let Some(inst) <- ref.flatMap({ r => r.GetInstantiationTypesOrNone() })) {
            for (ty in inst) {
                let arg = resolve(ty)
                if (arg.HasGeneric()) { return None }
                args.add(arg)
            }
        }
        var required = !args.isEmpty() || target.GetGeneric().isSome() || target.TestAttr(AstAttr.GENERIC)
        if (!required && target.outerDecl.isNone()) { return None }
        let mapping = GenerateTypeMapping(target, args)
        var outer = target.outerDecl
        while (let Some(scope) <- outer) {
            if (let Some(generic) <- scope.GetGeneric()) {
                var receiver: Option<Ty> = None
                if (scope.IsNominalDecl()) {
                    let matched = ref.flatMap({ r => r.matchedParentTy }).map(resolve)
                    if (IsInstanceConstructor(target)) { receiver = result.map(resolve) }
                    else if ((let Some(ty) <- matched) && Ty.IsTyCorrect(ty) && !ty.HasGeneric()) { receiver = matched }
                    else if (let Some(member) <- ref.flatMap({ r => r as MemberAccess })) {
                        receiver = member.baseExpr.flatMap({ e => e.GetTy() }).map(resolve)
                    } else { receiver = scope.GetTy().map(resolve) }
                    if ((let Some(ty) <- receiver) && ty.HasGeneric()) { return None }
                    required = true
                }
                let ownerMapping = receiver.map({ ty => GenerateTypeMapping(scope, ty.typeArgs) })
                for (param in generic.typeParameters) {
                    let formal = param.GetTy().flatMap({ ty => ty as GenericsTy }) ?? continue
                    var binding = ownerMapping.flatMap({ m => m.Get(formal) })
                    if (binding.isNone()) { binding = active.flatMap({ m => m.Get(formal) }) }
                    if (let Some(value) <- binding) {
                        if (value.HasGeneric()) { return None }
                        mapping.Put(formal, value)
                        required = true
                    }
                }
            }
            outer = scope.outerDecl
        }
        return if (required) { Some(mapping) } else { None }
    }

    private func CheckFallbackCallee(ref: Option<NameReferenceExpr>, target: Option<FuncDecl>, result: Option<Ty>,
        initTypeArgs!: Option<ArrayList<Ty>> = None): Unit {
        if ((let Some(args) <- initTypeArgs) && args.any({ ty => ty.HasGeneric() })) { return }
        if ((let Some(fn) <- target) && !fn.TestAttr(AstAttr.ENUM_CONSTRUCTOR) &&
            ConcreteBindings(ref, fn, result, None).isSome()) {
            throw IllegalStateException("compatibility lowering cannot bind catalog specialization of " + fn.identifier.Val())
        }
    }

    func CheckFallbackBody(root: Node): Unit {
        let body: Node = if (let Some(fn) <- (root as FuncDecl)) {
            if (IsInstanceConstructor(fn) && (let Some(owner) <- fn.outerDecl) &&
                (owner.astKind == ASTKind.CLASS_DECL || owner.astKind == ASTKind.STRUCT_DECL)) {
                for (member in owner.GetMemberDeclPtrs() where !member.TestAttr(AstAttr.STATIC)) {
                    if ((let Some(field) <- (member as VarDecl)) && (let Some(expr) <- field.initializer)) {
                        CheckFallbackBody(expr)
                    }
                }
            }
            fn.funcBody.flatMap({ b => b.body }) ?? return
        } else if (let Some(field) <- (root as VarDecl)) { field.initializer ?? return } else { root }
        let walkerBox = CoreBox<Option<Walker>>(None)
        let walker = Walker(body, localVisits: true, visitPre: { node: Node =>
            if ((let Some(expr) <- (node as Expr)) && (let Some(lowered) <- expr.desugarExpr)) {
                walkerBox.value.getOrThrow().WalkNode(lowered)
                return VisitAction.SKIP_CHILDREN
            }
            match (node) {
                case call: CallExpr =>
                    let ref = call.baseFunc.flatMap({ base => base as NameReferenceExpr })
                    var callee = call.resolvedFunction
                    if (callee.isNone()) { callee = ref.flatMap({ r => r.GetTarget() }).flatMap({ d => d as FuncDecl }) }
                    if (let Some(fn) <- callee) {
                        CheckFallbackCallee(ref, fn, call.GetTy())
                        let args = Translator.ActiveCallArgs(call)
                        for (i in 0..args.size where args[i].map({ a => a.TestAttr(AstAttr.HAS_INITIAL) }) ?? false) {
                            CheckFallbackCallee(ref, Translator.DefaultValueFuncDecl(fn, i), call.GetTy())
                        }
                    }
                case ref: NameReferenceExpr =>
                    CheckFallbackCallee(ref, GetRealTarget(ref.GetTarget()).flatMap({ d => d as FuncDecl }), ref.GetTy())
                case array: ArrayExpr =>
                    let ty = array.GetTy()
                    CheckFallbackCallee(None, array.initFunc, ty, initTypeArgs: ty.map({ t => t.typeArgs }))
                case lit: ArrayLit =>
                    let ty = lit.GetTy()
                    CheckFallbackCallee(None, lit.initFunc, ty, initTypeArgs: ty.map({ t => t.typeArgs }))
                case _ => ()
            }
            VisitAction.WALK_CHILDREN
        })
        walkerBox.value = walker
        walker.Walk()
    }

    func Find(decl: Decl, mapping: TypeSubst): Option<Function> {
        if (let Some(fn) <- shells.get(MonoKey(decl, mapping))) { return fn }
        let items = byDecl.get(decl.objectId) ?? return None
        var found: Option<Function> = None
        for (item in items where SameMonoBindings(item.subst, mapping)) {
            if (found.isSome()) { throw IllegalStateException("ambiguous catalog specialization of " + decl.identifier.Val()) }
            found = Shell(item)
        }
        return found
    }
}
