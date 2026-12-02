package cjcj::sema.GenericInstantiation

import std.collection.*
import cjcj::ast.*
import cjcj::mangle.{BaseMangler, ManglerContext}
import cjcj::sema.*
import cjcj::utils.BOX_DECL_PREFIX

// Call after type checking and desugaring, with the compilation's instantiation
// options, or inherit those installed by SetOptLevel. Publish at the fixed point.
public func CollectPackageMonoItems(pkg: Package, typeManager: TypeManager, mangler: BaseMangler,
    policy!: InstantiationPolicy = CurrentInstantiationPolicy()): MonoCatalog {
    let catalog = MonoCollector(pkg, typeManager, mangler, policy).Collect()
    pkg.monoCatalog = catalog
    return catalog
}

private class MonoCollector {
    private let policy: InstantiationPolicy
    private let pkg: Package
    private let tm: TypeManager
    private let mangler: BaseMangler
    private let catalog = MonoCatalog()
    private let activeDecls = ArrayList<Decl>()
    private let importedRoots = HashSet<Int64>()
    private let layouts = HashSet<Int64>()
    private let extendContext: ManglerContext
    private let extendCounts = HashMap<String, Int64>()
    private let extendIndices = HashMap<MonoKey, Int64>()
    private let localFuncOrdinals = HashMap<MonoKey, Int64>()
    private let localFuncCounts = HashMap<MonoKey, HashMap<String, Int64>>()

    init(pkg: Package, tm: TypeManager, mangler: BaseMangler, policy: InstantiationPolicy) {
        this.policy = policy
        this.pkg = pkg
        this.tm = tm
        this.mangler = mangler
        let pkgName = ManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName)
        extendContext = mangler.manglerCtxTable.get(pkgName) ?? SourceExtendContext(pkg)
    }

    private static func SourceExtendContext(pkg: Package): ManglerContext {
        let ctx = ManglerContext()
        // All clones belong to the first file. Only later files sharing its name
        // can contribute to their offset when no prepared context was supplied.
        for (i in 1..pkg.files.size where pkg.files[i].fileName == pkg.files[0].fileName) {
            let file = pkg.files[i]
            Walker(file, localVisits: true, visitPre: { node: Node =>
                if (let Some(ext) <- (node as ExtendDecl)) { ctx.SaveExtend2CurFile(file, ext) }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        return ctx
    }

    func Collect(): MonoCatalog {
        let empty = TypeSubst()
        for (file in pkg.files) {
            // Walker also visits exported internal declarations in source order.
            Walk(file, empty, None)
        }
        return catalog
    }

    private func Register(decl: Decl, subst: TypeSubst, owner: Option<MonoItem>): Option<MonoItem> {
        if (subst.IsEmpty() || (!decl.IsNominalDecl() && !(decl is FuncDecl))) { return None }
        if (let Some(existing) <- catalog.Find(decl, subst)) { return existing }
        let ty = GetDeclTy(decl) ?? return None
        let concrete = tm.GetInstantiatedTy(ty, subst)
        if (!Ty.IsTyCorrect(concrete) || concrete.HasGeneric()) { return None }
        CheckRecursionLimit(decl)
        var index: Option<Int64> = None
        if (decl is ExtendDecl) {
            let group = concrete.String()
            let next = extendCounts.get(group) ?? extendContext.CountExtendsInLaterSameNamedFiles(pkg.files[0], group)
            extendCounts[group] = next + 1
            extendIndices[MonoKey(decl, subst)] = next
            index = next
        } else if (let Some(parent) <- owner) {
            index = extendIndices.get(MonoKey(parent.genericDecl, parent.subst))
        }
        let name = mangler.MangleDeclWithSubst(decl, subst, file: pkg.files[0], extendIndex: index,
            localFuncOrdinal: { fn => LocalFuncOrdinal(fn, subst) })
        let item = MonoItem(decl, subst, name, concrete, owner)
        catalog.Add(item)
        // Register before descending so recursive calls reuse this item and local
        // function ordinals follow the legacy manager's discovery order.
        activeDecls.add(decl)
        Walk(decl, subst, Some(item))
        activeDecls.remove(at: activeDecls.size - 1)
        return item
    }

    private func CheckRecursionLimit(decl: Decl): Unit {
        // Dedup terminates ordinary recursion. Count repeats along this path so
        // independent specializations and long acyclic call chains stay valid.
        if (activeDecls.size < 128) { return }
        var count = 0
        for (ancestor in activeDecls) {
            if (ancestor == decl) {
                count++
                if (count >= 128) {
                    throw IllegalStateException("monomorphization recursion limit at " + decl.identifier.Val())
                }
            }
        }
    }

    private func Instantiate(decl: Decl, args: ArrayList<Ty>, owner!: Option<MonoItem> = None,
        lexicalSubst!: Option<TypeSubst> = None): Option<MonoItem> {
        if (!policy.RequireInstantiation(decl)) { return None }
        let mapping = GenerateTypeMapping(decl, args)
        if ((let Some(params) <- decl.GetGeneric()) && mapping.entries.size != params.typeParameters.size) {
            return None
        }
        for (i in 0..mapping.entries.size) {
            if (mapping.entries.ValueAt(i).HasGeneric()) { return None }
        }
        if (let Some(parent) <- owner) {
            for (i in 0..parent.subst.entries.size) {
                mapping.Put(parent.subst.entries.KeyAt(i).value, parent.subst.entries.ValueAt(i))
            }
        }
        if (let Some(active) <- lexicalSubst) {
            // A default helper can be lifted out of its lexical scope. Its
            // owning function still identifies the enclosing type parameters.
            var outer = if ((let Some(fn) <- (decl as FuncDecl)) && fn.TestAttr(Attribute.HAS_INITIAL) &&
                (let Some(source) <- fn.ownerFunc)) {
                source.outerDecl
            } else { decl.outerDecl }
            while ((let Some(scope) <- outer) && !scope.IsNominalDecl()) {
                CopyScopeBindings(scope, active, mapping)
                outer = scope.outerDecl
            }
        }
        return Register(decl, mapping, owner)
    }

    private func CopyScopeBindings(scope: Decl, active: TypeSubst, into: TypeSubst): Unit {
        if (let Some(generic) <- scope.GetGeneric()) {
            for (param in generic.typeParameters) {
                if ((let Some(ty) <- param.GetTy().flatMap({ t => t as GenericsTy })) &&
                    (let Some(value) <- active.Get(ty))) {
                    into.Put(ty, value)
                }
            }
        }
    }

    // A local specialization is registered after the source functions of the
    // same name, in the scope of this particular enclosing specialization.
    private func LocalFuncOrdinal(fn: FuncDecl, active: TypeSubst): Int64 {
        let bindings = TypeSubst()
        var outer = fn.outerDecl
        while (let Some(scope) <- outer) {
            CopyScopeBindings(scope, active, bindings)
            outer = scope.outerDecl
        }
        let scopeKey = MonoKey(fn.outerDecl.getOrThrow(), bindings)
        CopyScopeBindings(fn, active, bindings)
        let key = MonoKey(fn, bindings)
        if (let Some(ordinal) <- localFuncOrdinals.get(key)) { return ordinal }
        let counts = localFuncCounts.get(scopeKey) ?? HashMap<String, Int64>()
        let name = fn.identifier.Val()
        let ordinal = counts.get(name) ?? 0
        counts[name] = ordinal + 1
        localFuncCounts[scopeKey] = counts
        localFuncOrdinals[key] = ordinal
        return ordinal
    }

    private func Walk(root: Node, subst: TypeSubst, item: Option<MonoItem>): Unit {
        let owner = if ((let Some(current) <- item) && current.genericDecl.IsNominalDecl()) {
            item
        } else { item.flatMap({ current => current.ownerMono }) }
        // Desugared expressions replace their original children for reachability.
        // Use the same local visit set for these explicit edges and Walker children.
        let walkerBox = Box<Option<Walker>>(None)
        let walker = Walker(root, localVisits: true, visitPre: { node: Node =>
            if ((let Some(expr) <- (node as Expr)) && (let Some(lowered) <- expr.desugarExpr)) {
                walkerBox.value.getOrThrow().WalkNode(lowered)
                return VisitAction.SKIP_CHILDREN
            }
            if (node != root && node.TestAttr(Attribute.GENERIC)) { return VisitAction.SKIP_CHILDREN }
            if (node.astKind == ASTKind.GENERIC_PARAM_DECL || node.astKind == ASTKind.GENERIC_CONSTRAINT ||
                node.astKind == ASTKind.PRIMARY_CTOR_DECL || node.astKind == ASTKind.MODIFIER ||
                (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
                return VisitAction.SKIP_CHILDREN
            }
            if ((let Some(cls) <- (node as ClassDecl)) && cls.identifier.Val().startsWith(BOX_DECL_PREFIX)) {
                return VisitAction.SKIP_CHILDREN
            }
            if ((let Some(parent) <- owner) && (let Some(decl) <- (node as Decl)) && decl != root &&
                decl.outerDecl == Some(parent.genericDecl)) {
                if (IsStaticVar(decl) || IsStaticInitializer(decl) ||
                    (!(decl is VarDecl) && !decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
                        !policy.RequireInstantiation(decl, eager: true))) {
                    return VisitAction.SKIP_CHILDREN
                }
                if (decl is FuncDecl) {
                    Register(decl, parent.subst, owner)
                    return VisitAction.SKIP_CHILDREN
                }
            }
            if ((let Some(param) <- (node as FuncParam)) && (let Some(helper) <- param.desugarDecl) &&
                (let Some(fn) <- (root as FuncDecl)) && item.isSome()) {
                CollectDefaultHelper(fn, helper, subst, owner)
            }
            if (let Some(ty) <- node.GetTy()) {
                let concrete = tm.GetInstantiatedTy(ty, subst)
                CollectType(concrete)
                if ((let Some(ref) <- (node as NameReferenceExpr)) && Ty.IsTyCorrect(concrete)) {
                    CollectReference(ref, subst, owner)
                } else if ((let Some(array) <- (node as ArrayExpr)) && concrete.IsArray() &&
                    (let Some(initFunc) <- array.initFunc)) {
                    Instantiate(initFunc, concrete.typeArgs)
                } else if ((let Some(lit) <- (node as ArrayLit)) && (let Some(initFunc) <- lit.initFunc)) {
                    Instantiate(initFunc, concrete.typeArgs)
                }
            }
            VisitAction.WALK_CHILDREN
        })
        walkerBox.value = walker
        let _ = walker.Walk()
    }

    private func CollectDefaultHelper(fn: FuncDecl, helper: FuncDecl, subst: TypeSubst, owner: Option<MonoItem>): Unit {
        let args = ArrayList<Ty>()
        if (let Some(params) <- fn.GetGeneric()) {
            for (param in params.typeParameters) {
                args.add(tm.GetInstantiatedTy(param.GetTy().getOrThrow(), subst))
            }
        }
        if (helper.GetGeneric().isSome()) { Instantiate(helper, args, owner: owner, lexicalSubst: subst) }
        else { Register(helper, subst, owner) }
    }

    private func CollectType(ty: Ty): Unit {
        if (!Ty.IsTyCorrect(ty) || ty.HasGeneric() || ty.HasIntersectionTy() || !layouts.add(ty.objectId)) { return }
        for (arg in ty.typeArgs) { CollectType(arg) }
        if ((let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) && decl.GetGeneric().isSome()) {
            Instantiate(decl, ty.typeArgs)
        }
        for (ext in tm.GetTyUsedExtends(ty)) { CollectOwner(ext, ty) }
    }

    private func CollectOwner(decl: Decl, base: Ty): Option<MonoItem> {
        if (decl.GetGeneric().isNone() || base.HasGeneric()) { return None }
        let targetTy = GetDeclTy(decl) ?? return None
        let promoted = Promotion(tm).Promote(base, targetTy)
        if (promoted.IsEmpty()) { return None }
        let receiver = promoted.values[0]
        if ((let Some(ext) <- (decl as ExtendDecl)) && !tm.CheckExtendWithConstraint(receiver, Some(ext))) {
            return None
        }
        return Instantiate(decl, tm.GetTypeArgs(receiver))
    }

    private func CollectReference(ref: NameReferenceExpr, subst: TypeSubst, context: Option<MonoItem>): Unit {
        let referenced = ref.GetTarget() ?? return
        let target = GetRealTarget(referenced)
        if (target.IsBuiltIn()) { return }
        var receiver = context.map({ item => item.instTy })
        if ((let Some(access) <- (ref as MemberAccess)) && (let Some(base) <- access.baseExpr)) {
            receiver = base.GetTy().map({ ty => tm.GetInstantiatedTy(ty, subst) })
        }
        let matched = ref.matchedParentTy.map({ ty => tm.GetInstantiatedTy(ty, subst) })
        var owner: Option<MonoItem> = None
        if (let Some(outer) <- GetOuterStructDecl(target)) {
            // The extend recorder resolves against the actual receiver. Its matched
            // parent may still mention a type parameter of an inherited method.
            if ((let Some(base) <- receiver) && Ty.IsTyCorrect(base) && !base.HasGeneric()) {
                if (outer is ExtendDecl) {
                    owner = CollectOwner(outer, base)
                } else if (outer is InterfaceDecl && (let Some(fn) <- (target as FuncDecl)) &&
                    (let Some(ext) <- FindImplementationExtend(tm, base, fn, matched))) {
                    CollectOwner(ext, base)
                }
            }
            if (outer.GetGeneric().isSome() && owner.isNone()) {
                if ((let Some(base) <- matched) && Ty.IsTyCorrect(base) && !base.HasGeneric()) {
                    owner = CollectOwner(outer, base)
                } else if (let Some(base) <- receiver) {
                    owner = CollectOwner(outer, base)
                }
                if (owner.isNone()) { return }
            }
        }
        if (!policy.RequireInstantiation(target)) { return }
        if (IsClassOrEnumConstructor(target)) {
            let ty = tm.GetInstantiatedTy(ref.GetTy().getOrThrow(), subst)
            let base = if (let Some(fn) <- (ty as FuncTy)) { fn.retTy } else { ty }
            CollectType(base)
            return
        }
        if (target.GetGeneric().isNone() && owner.isNone()) {
            if (target.TestAttr(Attribute.SRC_IMPORTED) && importedRoots.add(target.objectId)) {
                Walk(target, TypeSubst(), None)
            }
            return
        }
        let args = ArrayList<Ty>()
        if (let Some(types) <- ref.GetInstantiationTypesOrNone()) {
            for (ty in types) { args.add(tm.GetInstantiatedTy(ty, subst)) }
        }
        Instantiate(target, args, owner: owner, lexicalSubst: subst)
    }
}
