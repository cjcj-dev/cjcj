package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::ast.{Attribute as AstAttr, ArrayTy, ClassThisTy, ClassTy, Decl, EnumTy, FuncDecl, FuncTy,
    GenericsTy, InterfaceTy, IntersectionTy, IsInstanceConstructor, MemberAccess, MonoCatalog, MonoItem, MonoKey,
    NameReferenceExpr, RefEnumTy, StructTy, TupleTy, Ty, TypeAliasTy, TypeKind as AstTypeKind,
    TypeSubst, UnionTy, VArrayTy, VarDecl}
import cjcj::sema.{GenerateTypeMapping, Promotion, TypeManager}
import cjcj::option.GlobalOptions
import cjcj::sema.GenericInstantiation.{GetDeclTy, InstantiationPolicy}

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
    private let options: GlobalOptions
    let policy: InstantiationPolicy
    // Aliases of a specialization share a symbol and must agree on whether to emit it.
    let useGenericSymbol: HashSet<String>
    private var aliases: HashMap<MonoKey, MonoItem>
    private let shells: HashMap<MonoKey, FuncId>
    private let arena: ChirArenaPackage

    init(arena: ChirArenaPackage, catalog: MonoCatalog, manager: TypeManager, options!: GlobalOptions = GlobalOptions(),
        deferAliases!: Bool = false) {
        this.options = options
        policy = InstantiationPolicy(options)
        this.catalog = catalog
        useGenericSymbol = HashSet<String>()
        aliases = if (deferAliases) { HashMap<MonoKey, MonoItem>() } else { catalog.BuildFunctionAliases() }
        this.manager = manager
        shells = HashMap<MonoKey, FuncId>()
        this.arena = arena
    }

    // Deferred ABI names share one mangler lock. Keep them in catalog
    // order on one worker while the caller checks import dependencies.
    func BuildAliasesDuring(collect: () -> Unit): Unit {
        let task = spawn { catalog.BuildFunctionAliases() }
        try { collect() } finally { aliases = task.get() }
    }

    // Registration finishes before the body workers start. Substitution may intern
    // composite semantic types, so only the completed catalog indexes are shared.
    init(registry: ArenaMonoFunctions, slot: UInt64) {
        options = registry.options
        policy = InstantiationPolicy(options)
        catalog = registry.catalog
        useGenericSymbol = registry.useGenericSymbol
        aliases = registry.aliases
        shells = registry.shells
        arena = registry.arena
        manager = registry.manager.ForkForBodyLight(slot)
    }

    func IsAlias(item: MonoItem): Bool { aliases.contains(MonoKey(item.genericDecl, item.subst, snapshot: false)) }

    func IsNestedLambda(item: MonoItem): Bool {
        let decl = item.genericDecl
        let owner = (decl as FuncDecl).flatMap({ fn => fn.ownerFunc }).flatMap({ fn => fn.outerDecl }) ??
            decl.outerDecl ?? return false
        return !item.isConst && !decl.TestAttr(AstAttr.GLOBAL) && (owner is FuncDecl || owner is VarDecl)
    }

    func IsLoweredFunction(item: MonoItem): Bool {
        return !IsAlias(item) && !IsNestedLambda(item) && !item.genericDecl.TestAttr(AstAttr.ENUM_CONSTRUCTOR) &&
            (item.isConst || !useGenericSymbol.contains(item.mangledName))
    }

    // Imported const wrappers eligible for inlining can escape into runtime code.
    // Only initializers and evaluation-only imports may call a temporary instance.
    func CanUseInstance(item: MonoItem, caller: Option<FuncId>): Bool {
        if (useGenericSymbol.isEmpty() || !useGenericSymbol.contains(item.mangledName)) { return true }
        let fn = arena.typeArena.ReadFunction(caller ?? return false)
        return item.isConst && ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.CONST) &&
            (ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.INITIALIZER) ||
            (ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.IMPORTED) && ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.NO_INLINE)))
    }

    func DefaultHelper(host: MonoItem, helper: Decl, caller: FuncId): Option<MonoItem> {
        let item = catalog.DefaultHelper(host, helper) ?? return None
        return if (CanUseInstance(item, caller)) { item } else { None }
    }

    func MatchesLexicalScope(item: MonoItem, active: Option<TypeSubst>): Bool {
        var outer = item.genericDecl.outerDecl
        while (let Some(scope) <- outer) {
            if (let Some(generic) <- scope.GetGeneric()) {
                for (param in generic.typeParameters) {
                    let ty = param.GetTy().flatMap({ t => t as GenericsTy }) ?? continue
                    let expected = item.subst.Get(ty) ?? continue
                    let actual = active.flatMap({ mapping => mapping.Get(ty) }) ?? return false
                    if (!SameMonoType(actual, expected)) { return false }
                }
            }
            outer = scope.outerDecl
        }
        return true
    }

    func LinkDefaultParameters(registered: ArrayList<(MonoItem, FuncId)>): Unit {
        for ((item, fn) in registered) {
            let decl = (item.genericDecl as FuncDecl).getOrThrow()
            let body = decl.funcBody ?? continue
            if (body.paramLists.isEmpty()) { continue }
            let params = body.paramLists[0].params
            let offset = Int64(arena.typeArena.ReadFunction(fn).defaultHelpers.len) - params.size
            for (i in 0..params.size) {
                let helper = params[i].desugarDecl ?? continue
                if (let Some(defaultFn) <- DefaultHelper(item, helper, fn)) {
                    LinkDefaultHelper(arena, fn, UInt32(i + offset), Shell(defaultFn))
                }
            }
        }
    }

    func Register(item: MonoItem, fn: FuncId): Unit {
        let key = MonoKey(item.genericDecl, item.subst)
        if (shells.contains(key)) { throw IllegalStateException("duplicate catalog function key for " + item.mangledName) }
        shells[key] = fn
    }
    func Shell(item: MonoItem): FuncId {
        let canonical = aliases.get(MonoKey(item.genericDecl, item.subst, snapshot: false)) ?? item
        return shells[MonoKey(canonical.genericDecl, canonical.subst, snapshot: false)]
    }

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
                    else if ((let Some(site) <- ref) && site.GetTarget() != Some(target) &&
                        (let Some(member) <- (site as MemberAccess)) && (let Some(base) <- member.baseExpr) &&
                        (let Some(ty) <- base.GetTy()) && (let Some(ownerTy) <- GetDeclTy(scope))) {
                        // The matched parent belongs to the interface reference. Bind the
                        // implementation's parameters from the actual receiver.
                        let promoted = Promotion(manager).Promote(resolve(ty), ownerTy)
                        if (!promoted.IsEmpty()) { receiver = promoted.values[0] }
                    }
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

    func Find(decl: Decl, mapping: TypeSubst, caller!: Option<FuncId> = None,
        requireCatalogEntry!: Bool = false): Option<FuncId> {
        if (let Some(item) <- FindItem(decl, mapping)) {
            if (!CanUseInstance(item, caller)) { return None }
            return Shell(item)
        }
        if (requireCatalogEntry) {
            throw IllegalStateException("missing catalog specialization of " + decl.identifier.Val())
        }
        return None
    }

    func FindItem(decl: Decl, mapping: TypeSubst): Option<MonoItem> {
        if (let Some(item) <- catalog.Find(decl, mapping)) { return item }
        let items = catalog.FindByGenericDecl(decl)
        var found: Option<MonoItem> = None
        for (item in items where SameMonoBindings(item.subst, mapping)) {
            if ((let Some(previous) <- found) && previous.mangledName != item.mangledName) { throw IllegalStateException("ambiguous catalog specialization of " + decl.identifier.Val()) }
            found = item
        }
        return found
    }
}
