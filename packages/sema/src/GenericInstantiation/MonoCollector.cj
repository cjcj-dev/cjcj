package cjcj::sema.GenericInstantiation

import std.collection.*
import std.sync.Mutex
import cjcj::ast.*
import cjcj::mangle.{BaseMangler, CJMangledCompression, MangleName, ManglerContext,
    MANGLE_CANGJIE_PREFIX, MANGLE_DOLLAR_PREFIX, MANGLE_FILE_ID_PREFIX, MANGLE_GENERIC_PREFIX, MANGLE_NESTED_PREFIX}
import cjcj::sema.*
import cjcj::sema.Test.MockManager
import cjcj::sema.Test.TestManager as RealTestManager

// Call after type checking and desugaring, with the compilation's instantiation
// options. Publish at the fixed point.
public func CollectPackageMonoItems(pkg: Package, typeManager: TypeManager, mangler: BaseMangler,
    policy!: InstantiationPolicy = InstantiationPolicy(), testManager!: Option<RealTestManager> = None,
    recordAllocations!: Option<(Int64) -> Unit> = None): MonoCatalog {
    let collector = MonoCollector(pkg, typeManager, mangler, policy)
    let before = if (recordAllocations.isSome()) { Node().objectId } else { 0 }
    let catalog = collector.Collect()
    if (let Some(record) <- recordAllocations) { record(Node().objectId - before - 1) }
    pkg.monoCatalog = catalog
    if (let Some(manager) <- testManager) {
        manager.HandleCreateMock(pkg, collect: { root, subst =>
            let start = if (recordAllocations.isSome()) { Node().objectId } else { 0 }
            collector.CollectRoot(root, subst)
            if (let Some(record) <- recordAllocations) { record(Node().objectId - start - 1) }
        })
    }
    return catalog
}

// Compression assigns back-references to complete types. Substitute the
// instantiated file identity in the type encoding before assigning those IDs.
private class MonoSymbolMangler <: BaseMangler {
    private let base: BaseMangler

    init(base: BaseMangler, subst: TypeSubst, file: File, index: Option<Int64>, ordinal: (FuncDecl) -> Int64) {
        super(base, subst, file, index, localFuncOrdinal: ordinal)
        this.base = base
    }

    public override func MangleEntryFunction(fn: FuncDecl): Option<String> { return base.MangleEntryFunction(fn) }

    func Symbol(decl: Decl, typePrefixes: ArrayList<(String, String)>, normalized: Option<FuncTy>,
        packageOwner: Option<Decl>): String {
        if (decl.TestAttr(Attribute.NO_MANGLE)) { return decl.identifier.Val() }
        if (typePrefixes.isEmpty() && normalized.isNone() && packageOwner.isNone()) { return Mangle(decl) }
        let prefix = ArrayList<Node>()
        var outer = decl.outerDecl
        while (let Some(parent) <- outer) {
            prefix.add(parent, at: 0)
            outer = parent.outerDecl
        }
        let stack = ArrayList<String>()
        var name = if (let Some(fn) <- (decl as FuncDecl)) { MangleFunctionDecl(fn, prefix, stack, true) }
            else { DeclName(decl, prefix, stack, true) }
        if ((let Some(fn) <- (decl as FuncDecl)) && (let Some(sig) <- normalized) && !sig.paramTys.isEmpty()) {
            let suffix = MangleFuncParams(fn, stack, false)
            if (name.endsWith(suffix)) {
                name = name[0..name.size - suffix.size]
                for (param in sig.paramTys where param.kind != TypeKind.TYPE_INITIAL) {
                    name += MangleSemaType(param, stack)
                }
            }
        }
        if (let Some(parent) <- packageOwner) {
            let start = MANGLE_CANGJIE_PREFIX + MANGLE_NESTED_PREFIX
            let source = start + ManglePackage(decl)
            if (name.startsWith(source)) { name = start + ManglePackage(parent) + name[source.size..] }
        }
        for ((source, inst) in typePrefixes) { name = name.replace(source, inst) }
        return CJMangledCompression(name)
    }
}

// Defer ABI name generation until a consumer requests the symbol. The
// naming context does not retain the worklist or type resolution caches.
private class DeferredMonoItem <: MonoItem {
    private let names: MonoNames
    private let index: Option<Int64>
    private let normalized: Option<FuncTy>
    private var cachedName: Option<String> = None

    init(decl: Decl, subst: TypeSubst, ty: Ty, owner: Option<MonoItem>, names: MonoNames, index: Option<Int64>,
        normalized: Option<FuncTy>) {
        super(decl, subst, "", ty, owner)
        this.names = names
        this.index = index
        this.normalized = normalized
    }

    public override prop mangledName: String {
        get() {
            synchronized(names.lock) {
                if (let Some(name) <- cachedName) { return name }
                let name = names.Symbol(genericDecl, subst, index, instTy, ownerMono, normalized, { _ => 0 })
                cachedName = name
                return name
            }
        }
    }
}

private class MonoNames {
    let lock = Mutex()
    private let mangler: BaseMangler
    private let pkg: Package
    private let policy: InstantiationPolicy

    init(pkg: Package, mangler: BaseMangler, policy: InstantiationPolicy) {
        this.pkg = pkg
        this.mangler = mangler
        this.policy = policy
    }

    func Symbol(decl: Decl, subst: TypeSubst, index: Option<Int64>, concrete: Ty, owner: Option<MonoItem>,
        normalized: Option<FuncTy>, ordinal: (FuncDecl) -> Int64): String {
        let outer = GetOuterStructDecl(decl)
        let file = if ((let Some(parent) <- outer) && parent.GetGeneric().isNone()) {
            parent.curFile ?? pkg.files[0]
        } else { pkg.files[0] }
        let symbols = MonoSymbolMangler(mangler, subst, file, index, ordinal)
        let prefixes = ArrayList<(String, String)>()
        let seen = HashSet<Int64>()
        let seenPrefixes = HashSet<String>()
        PrivateTypePrefixes(concrete, prefixes, seen, seenPrefixes)
        for (i in 0..subst.entries.size) { PrivateTypePrefixes(subst.entries.ValueAt(i), prefixes, seen, seenPrefixes) }
        // A cloned non-generic extend method gets its package prefix from
        // funcBody's concrete parent class/struct/enum when it has one.
        let packageOwner: Option<Decl> = if (decl is FuncDecl && decl.GetGeneric().isNone() &&
            (let Some(parent) <- owner) && parent.genericDecl is ExtendDecl &&
            (let Some(base) <- Ty.GetDeclPtrOfTy(parent.instTy)) && base.GetGeneric().isSome() &&
            base.fullPackageName != decl.fullPackageName) { Some(base) } else { None }
        return symbols.Symbol(decl, prefixes, normalized, packageOwner)
    }

    private static func FileId(file: File): String {
        return if (BaseMangler.IsHashable(file.fileName)) { BaseMangler.HashToBase62(file.fileName) }
            else { BaseMangler.FileNameWithoutExtension(file.fileName) + MANGLE_DOLLAR_PREFIX }
    }

    private func PrivateTypePrefixes(ty: Ty, prefixes: ArrayList<(String, String)>, seen: HashSet<Int64>,
        seenPrefixes: HashSet<String>): Unit {
        if (!seen.add(ty.objectId)) { return }
        for (arg in ty.typeArgs) { PrivateTypePrefixes(arg, prefixes, seen, seenPrefixes) }
        if ((let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) && decl.TestAttr(Attribute.PRIVATE) &&
            decl.linkage == Linkage.INTERNAL && decl.GetGeneric().isSome() && policy.RequireInstantiation(decl) &&
            (let Some(file) <- decl.curFile) && file.fileName != pkg.files[0].fileName) {
            let prefix = mangler.GetPrefixOfType(ty) + MANGLE_NESTED_PREFIX + mangler.ManglePackage(decl) +
                MANGLE_FILE_ID_PREFIX
            let suffix = MangleName(decl.identifier.Val()) + MANGLE_GENERIC_PREFIX
            let source = prefix + FileId(file) + suffix
            if (seenPrefixes.add(source)) { prefixes.add((source, prefix + FileId(pkg.files[0]) + suffix)) }
        }
    }

}

// All work for a specialization shares one immutable mapping.
private class MonoBindings {
    let subst: TypeSubst
    var types: Option<HashMap<Int64, Ty>> = None
    init(subst: TypeSubst) { this.subst = subst }
}

// The LIFO worklist preserves depth-first discovery without nesting native calls
// when a body discovers another specialization.
private enum MonoStep {
    | Typed(Node, Ty, MonoBindings, Option<Ty>)
    | VisitReference(NameReferenceExpr, MonoBindings, Option<Ty>)
    | Initializer(FuncDecl, Ty)
    | Layout(Ty)
    | Nominal(Decl, Ty)
    | Owner(ExtendDecl, Ty)
    | Member(NameReferenceExpr, Decl, MonoBindings, MonoItem)
    | OverrideTarget(NameReferenceExpr, FuncDecl, MonoBindings, Ty, Ty)
    | RegisterDecl(Decl, MonoBindings, Option<MonoItem>)
    | DefaultHelper(FuncDecl, FuncDecl, MonoBindings, Option<MonoItem>, MonoItem)
    | Leave(Decl)
}

private class MonoCollector {
    private let policy: InstantiationPolicy
    private let pkg: Package
    private let tm: TypeManager
    private let mangler: BaseMangler
    private let names: MonoNames
    private let catalog = MonoCatalog()
    private let steps = ArrayList<MonoStep>()
    // Source order and subtree pruning depend on the template and its enclosing
    // declaration. Keep the typed nodes once, then replay them with each substitution.
    private let walks = HashMap<Int64, (Int64, ArrayList<(Node, Option<Ty>)>)>()
    private let activeDeclCount = HashMap<Int64, Int64>()
    private let layouts = HashMap<Int64, Int64>()
    private let usedExtends = HashMap<Int64, ArrayList<ExtendDecl>>()
    private let normalizedTypes = HashMap<Int64, Ty>()
    private let owners = HashMap<Int64, HashMap<Int64, Option<MonoItem>>>()
    private let resolver: OverrideFunctionResolver
    private let extendContext: ManglerContext
    private let extendCounts = HashMap<String, Int64>()
    private let extendIndices = HashMap<MonoKey, Int64>()
    private let localFuncOrdinals = HashMap<MonoKey, Int64>()
    private let localFuncCounts = HashMap<MonoKey, HashMap<String, Int64>>()

    init(pkg: Package, tm: TypeManager, mangler: BaseMangler, policy: InstantiationPolicy) {
        this.policy = policy
        this.pkg = pkg
        this.tm = tm
        names = MonoNames(pkg, mangler, policy)
        resolver = OverrideFunctionResolver(tm)
        this.mangler = mangler
        let pkgName = ManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName)
        extendContext = mangler.LookupContext(pkgName) ?? SourceExtendContext(pkg)
    }

    private static func SourceExtendContext(pkg: Package): ManglerContext {
        let ctx = ManglerContext()
        // All clones belong to the first file and share extend indices with
        // source extends in that file and later files with the same name.
        for (i in 0..pkg.files.size where pkg.files[i].fileName == pkg.files[0].fileName) {
            let file = pkg.files[i]
            Walker(file, localVisits: true, visitPre: { node: Node =>
                if (let Some(ext) <- (node as ExtendDecl)) { ctx.SaveExtend2CurFile(file, ext) }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        return ctx
    }

    func Collect(): MonoCatalog {
        let empty = MonoBindings(TypeSubst())
        // Record extends across all roots before processing the queued layouts.
        for (file in pkg.files) { QueueWalk(file, empty, None) }
        for (decl in pkg.srcImportedNonGenericDecls) { QueueWalk(decl, empty, None, recordOnly: true) }
        ReverseSteps(0)
        Drain()
        return catalog
    }

    func CollectRoot(root: Node, subst: TypeSubst): Unit {
        PushWalk(root, MonoBindings(subst), None)
        Drain()
    }

    private func ReverseSteps(start: Int64): Unit {
        var left = start
        var right = steps.size - 1
        while (left < right) {
            let tmp = steps[left]
            steps[left] = steps[right]
            steps[right] = tmp
            left++
            right--
        }
    }

    private func Drain(): Unit {
        while (!steps.isEmpty()) {
            match (steps.remove(at: steps.size - 1)) {
                case Typed(node, ty, ctx, receiver) => CollectTypedNode(node, ty, ctx, receiver)
                case VisitReference(ref, ctx, receiver) => CollectReference(ref, ctx, receiver)
                case Initializer(fn, ty) => let _ = Instantiate(fn, ty.typeArgs)
                case Layout(ty) => CollectType(ty)
                case Nominal(decl, ty) => let _ = Instantiate(decl, ty.typeArgs)
                case Owner(ext, ty) => let _ = CollectOwner(ext, ty)
                case Member(ref, target, ctx, parent) => CollectOwnedMember(ref, target, ctx, parent)
                case OverrideTarget(ref, fn, ctx, base, targetBase) => CollectOverride(ref, fn, ctx, base, targetBase)
                case RegisterDecl(decl, ctx, owner) => let _ = Register(decl, ctx, owner)
                case DefaultHelper(fn, helper, ctx, owner, host) => CollectDefaultHelper(fn, helper, ctx, owner, host)
                case Leave(decl) =>
                    let count = activeDeclCount[decl.objectId] - 1
                    if (count == 0) { activeDeclCount.remove(decl.objectId) }
                    else { activeDeclCount[decl.objectId] = count }
            }
        }
    }

    // Specialization rebuilds generic signatures and tuples with their
    // ordinary calling convention before applying the concrete arguments.
    private func ConcreteTy(ty: Ty, ctx: MonoBindings): Ty {
        if (!ty.MayNeedInstantiation() || ctx.subst.IsEmpty()) { return ty }
        let cache = ctx.types ?? HashMap<Int64, Ty>()
        if (let Some(concrete) <- cache.get(ty.objectId)) { return concrete }
        let concrete = tm.GetInstantiatedTy(Normalize(ty), ctx.subst)
        cache[ty.objectId] = concrete
        ctx.types = cache
        return concrete
    }

    private func Normalize(ty: Ty): Ty {
        if (!ty.HasGeneric() || ty.IsGeneric()) { return ty }
        if (let Some(value) <- normalizedTypes.get(ty.objectId)) { return value }
        let value = NormalizeComposite(ty)
        normalizedTypes[ty.objectId] = value
        return value
    }

    private func NormalizeComposite(ty: Ty): Ty {
        if (let Some(fn) <- (ty as FuncTy)) {
            let params = Array<Ty>(fn.paramTys.size, { i => Normalize(fn.paramTys[i]) })
            let ret = Normalize(fn.retTy)
            var changed = fn.isClosureTy || fn.noCast || !refEq(ret, fn.retTy)
            for (i in 0..params.size) {
                changed = changed || !refEq(params[i], fn.paramTys[i])
            }
            if (!changed) { return ty }
            // Parameter and return modes are part of a specialized signature.
            // Dropping them can make a forwarding overload call itself.
            let cfg = fn.CopyConfig()
            cfg.isClosureTy = false
            cfg.noCast = false
            return tm.GetFunctionTy(params, ret, cfg: cfg)
        }
        let args = Array<Ty>(ty.TypeArgCount(), { i => Normalize(ty.TypeArgAt(i)) })
        var changed = ty is RefEnumTy || ((ty as TupleTy)?.isClosureTy ?? false)
        for (i in 0..args.size) { changed = changed || !refEq(args[i], ty.TypeArgAt(i)) }
        if (!changed) { return ty }
        if (ty is TupleTy) { return tm.GetTupleTy(args) }
        match (Ty.GetDeclPtrOfTy(ty)) {
            case Some(cd: ClassDecl) => if (ty is ClassThisTy) { return tm.GetClassThisTy(cd, args) }
                return tm.GetClassTy(cd, args)
            case Some(ed: EnumDecl) => return tm.GetEnumTy(ed, typeArgs: args)
            case Some(id: InterfaceDecl) => return tm.GetInterfaceTy(id, args)
            case Some(sd: StructDecl) => return tm.GetStructTy(sd, args)
            case _ => return ty
        }
    }

    private func Register(decl: Decl, ctx: MonoBindings, owner: Option<MonoItem>): Option<MonoItem> {
        let subst = ctx.subst
        if (subst.IsEmpty() || (!decl.IsNominalDecl() && !(decl is FuncDecl))) { return None }
        if (let Some(existing) <- catalog.Find(decl, subst)) { return existing }
        let ty = GetDeclTy(decl) ?? return None
        let concrete = ConcreteTy(ty, ctx)
        if (!Ty.IsTyCorrect(concrete) || concrete.HasGeneric()) { return None }
        let count = activeDeclCount.get(decl.objectId) ?? 0
        if (count >= 128) {
            throw IllegalStateException("monomorphization recursion limit at " + decl.identifier.Val())
        }
        let index: Option<Int64> = if (decl is ExtendDecl) {
            let group = concrete.String()
            let first = pkg.files[0]
            let next = extendCounts.get(group) ?? (extendContext.CountExtendsInFile(first, group) +
                extendContext.CountExtendsInLaterSameNamedFiles(first, group))
            extendCounts[group] = next + 1
            extendIndices[MonoKey(decl, subst)] = next
            Some(next)
        } else if (let Some(parent) <- owner) {
            extendIndices.get(MonoKey(parent.genericDecl, parent.subst, snapshot: false))
        } else {
            None
        }
        let normalized: Option<FuncTy> = if (ty is FuncTy && !refEq(Normalize(ty), ty)) { concrete as FuncTy } else { None }
        // A local function ordinal is assigned in discovery order. Freeze names
        // that can depend on that order while the enclosing scope is active.
        let item = if (HasLocalFunctionPrefix(decl)) {
            let name = names.Symbol(decl, subst, index, concrete, owner, normalized, { fn => LocalFuncOrdinal(fn, subst) })
            MonoItem(decl, subst, name, concrete, owner)
        } else { DeferredMonoItem(decl, subst, concrete, owner, names, index, normalized) }
        catalog.Add(item)
        // Register before descending so recursive calls reuse this item and local
        // function ordinals follow discovery order.
        activeDeclCount[decl.objectId] = count + 1
        steps.add(Leave(decl))
        PushWalk(decl, ctx, Some(item))
        return item
    }

    private func HasLocalFunctionPrefix(decl: Decl): Bool {
        var prefix: Option<Decl> = decl
        while (let Some(parent) <- prefix) {
            if ((let Some(fn) <- (parent as FuncDecl)) && mangler.IsLocalFunc(fn)) { return true }
            prefix = parent.outerDecl
        }
        return false
    }

    private func Instantiate(decl: Decl, args: ArrayList<Ty>, owner!: Option<MonoItem> = None,
        lexicalSubst!: Option<TypeSubst> = None, attachedHelper!: Bool = false): Option<MonoItem> {
        if (!attachedHelper && !policy.RequireInstantiation(decl)) { return None }
        let mapping = TryGenerateTypeMapping(decl, args) ?? return None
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
        return Register(decl, MonoBindings(mapping), owner)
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

    private func PushWalk(root: Node, ctx: MonoBindings, item: Option<MonoItem>): Unit {
        let start = steps.size
        QueueWalk(root, ctx, item)
        ReverseSteps(start)
    }

    private func QueueWalk(root: Node, ctx: MonoBindings, item: Option<MonoItem>, recordOnly!: Bool = false): Unit {
        let owner = if ((let Some(current) <- item) && current.genericDecl.IsNominalDecl()) {
            item
        } else { item.flatMap({ current => current.ownerMono }) }
        let initialReceiver: Option<Ty> = if (let Some(parent) <- owner) { parent.instTy }
            else if ((let Some(decl) <- (root as Decl)) && (let Some(outer) <- GetOuterStructDecl(decl))) {
                GetDeclTy(outer).map({ ty => ConcreteTy(ty, ctx) })
            } else { None }
        let ownerId = owner.map({ parent => parent.genericDecl.objectId }) ?? -1
        if (item.isSome() && (let Some(plan) <- walks.get(root.objectId)) && plan[0] == ownerId) {
            for ((node, lexical) in plan[1]) {
                let receiver: Option<Ty> = if (let Some(ty) <- lexical) { ConcreteTy(ty, ctx) } else { initialReceiver }
                ScheduleNode(node, root, item, owner, ctx, receiver, recordOnly)
            }
            return
        }
        let plan = ArrayList<(Node, Option<Ty>)>()
        let seenTypes = HashSet<Int64>()
        let receivers = ArrayList<Ty>()
        let pushed = HashSet<Int64>()
        // Desugared expressions replace their original children for reachability.
        // Use the same local visit set for these explicit edges and Walker children.
        let walkerBox = Box<Option<Walker>>(None)
        let walker = Walker(root, localVisits: true, visitPre: { node: Node =>
            if ((let Some(expr) <- (node as Expr)) && (let Some(lowered) <- expr.desugarExpr)) {
                walkerBox.value.getOrThrow().WalkNode(lowered)
                return VisitAction.SKIP_CHILDREN
            }
            if ((node != root || item.isNone()) && node.TestAttr(Attribute.GENERIC)) { return VisitAction.SKIP_CHILDREN }
            if (node.astKind == ASTKind.GENERIC_PARAM_DECL || node.astKind == ASTKind.GENERIC_CONSTRAINT ||
                node.astKind == ASTKind.PRIMARY_CTOR_DECL || node.astKind == ASTKind.MODIFIER ||
                (node.astKind == ASTKind.FUNC_ARG && node.TestAttr(Attribute.HAS_INITIAL))) {
                return VisitAction.SKIP_CHILDREN
            }
            if ((let Some(decl) <- (node as Decl)) && decl.IsNominalDecl() && (let Some(ty) <- GetDeclTy(decl))) {
                receivers.add(ty)
                pushed.add(node.objectId)
            }
            let lexical: Option<Ty> = if (receivers.isEmpty()) { None } else { receivers[receivers.size - 1] }
            if (!recordOnly && !NeedsNode(node, seenTypes)) { return VisitAction.WALK_CHILDREN }
            if (item.isSome()) { plan.add((node, lexical)) }
            let receiver: Option<Ty> = if (let Some(ty) <- lexical) { ConcreteTy(ty, ctx) } else { initialReceiver }
            ScheduleNode(node, root, item, owner, ctx, receiver, recordOnly)
        }, visitPost: { node: Node =>
            if (pushed.remove(node.objectId)) { receivers.remove(at: receivers.size - 1) }
            VisitAction.KEEP_DECISION
        })
        walkerBox.value = walker
        let _ = walker.Walk()
        if (item.isSome()) { walks[root.objectId] = (ownerId, plan) }
    }

    private func NeedsNode(node: Node, seenTypes: HashSet<Int64>): Bool {
        // Declarations can prune their subtrees or enqueue helpers. References to
        // local variables contribute only their type when there is no nominal owner.
        if (node.IsDecl() || node is ArrayExpr || node is ArrayLit || node is TuplePattern || node is EnumPattern) { return true }
        if ((let Some(call) <- (node as CallExpr)) && MockManager.IsMockCall(call)) { return true }
        if (let Some(ref) <- (node as NameReferenceExpr)) {
            if (let Some(target) <- ref.GetTarget()) {
                if (!(target is VarDecl) || target.TestAnyAttr(Attribute.IMPORTED, Attribute.SRC_IMPORTED) ||
                    GetOuterStructDecl(target).isSome()) { return true }
            }
        }
        return node.GetTy().map({ ty => seenTypes.add(ty.objectId) }) ?? false
    }

    private func ScheduleNode(node: Node, root: Node, item: Option<MonoItem>, owner: Option<MonoItem>,
        ctx: MonoBindings, receiver: Option<Ty>, recordOnly: Bool): VisitAction {
        if (let Some(ref) <- (node as NameReferenceExpr)) {
            RecordExtend(ref, ctx, receiver)
        }
        if (recordOnly) { return VisitAction.WALK_CHILDREN }
        if ((let Some(parent) <- owner) && (let Some(decl) <- (node as Decl)) && decl != root &&
            decl.outerDecl == Some(parent.genericDecl)) {
            if (IsStaticVar(decl) || IsStaticInitializer(decl) ||
                (decl.astKind != ASTKind.VAR_DECL && !decl.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
                    !policy.RequireInstantiation(decl, eager: true))) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(propDecl) <- (decl as PropDecl)) {
                // A retained property contributes both accessor lists,
                // even when only the property carries the Frozen annotation.
                for (getter in propDecl.getters) {
                    steps.add(RegisterDecl(getter, ctx, owner))
                }
                for (setter in propDecl.setters) {
                    steps.add(RegisterDecl(setter, ctx, owner))
                }
                return VisitAction.SKIP_CHILDREN
            }
            if (decl is FuncDecl) {
                steps.add(RegisterDecl(decl, ctx, owner))
                return VisitAction.SKIP_CHILDREN
            }
        }
        if (item.isSome() && node != root && (let Some(local) <- (node as FuncDecl)) &&
            mangler.IsLocalFunc(local)) {
            steps.add(RegisterDecl(local, ctx, owner))
            return VisitAction.SKIP_CHILDREN
        }
        if ((let Some(param) <- (node as FuncParam)) && (let Some(helper) <- param.desugarDecl) &&
            (let Some(fn) <- (root as FuncDecl)) && (let Some(current) <- item)) {
            steps.add(DefaultHelper(fn, helper, ctx, owner, current))
        }
        if (let Some(ty) <- node.GetTy()) {
            steps.add(Typed(node, ty, ctx, receiver))
        }
        return VisitAction.WALK_CHILDREN
    }

    private func CollectTypedNode(node: Node, ty: Ty, ctx: MonoBindings, receiver: Option<Ty>): Unit {
        if (!ctx.subst.IsEmpty() && (let Some(call) <- (node as CallExpr)) && MockManager.IsMockCall(call)) {
            catalog.mockCalls.add((call, ctx.subst))
        }
        if (let Some(tuple) <- (node as TuplePattern)) {
            RecordPatternInputs(tuple.patterns, ty.typeArgs)
        } else if ((let Some(ep) <- (node as EnumPattern)) &&
            (let Some(sig) <- ep.constructor.flatMap({ c => c.GetTy() }).flatMap({ t => t as FuncTy }))) {
            RecordPatternInputs(ep.patterns, sig.paramTys)
        }
        let concrete = ConcreteTy(ty, ctx)
        let start = steps.size
        CollectType(concrete)
        if ((let Some(ref) <- (node as NameReferenceExpr)) && Ty.IsTyCorrect(concrete)) {
            if (start == steps.size) { CollectReference(ref, ctx, receiver) }
            else { steps.add(VisitReference(ref, ctx, receiver), at: start) }
        } else if ((let Some(array) <- (node as ArrayExpr)) && concrete.IsArray() &&
            (let Some(initFunc) <- array.initFunc)) {
            steps.add(Initializer(initFunc, concrete), at: start)
        } else if ((let Some(lit) <- (node as ArrayLit)) && (let Some(initFunc) <- lit.initFunc)) {
            steps.add(Initializer(initFunc, concrete), at: start)
        }
    }

    private func RecordPatternInputs(patterns: ArrayList<Pattern>, types: ArrayList<Ty>): Unit {
        for (i in 0..min(patterns.size, types.size) where patterns[i] is TypePattern) {
            catalog.patternInputTypes[patterns[i].objectId] = types[i]
        }
    }

    private func CollectDefaultHelper(fn: FuncDecl, helper: FuncDecl, ctx: MonoBindings, owner: Option<MonoItem>, host: MonoItem): Unit {
        let args = ArrayList<Ty>()
        if (let Some(params) <- fn.GetGeneric()) {
            for (param in params.typeParameters) {
                args.add(ConcreteTy(param.GetTy().getOrThrow(), ctx))
            }
        }
        let item = if (helper.GetGeneric().isSome()) {
            Instantiate(helper, args, owner: owner, lexicalSubst: ctx.subst, attachedHelper: true)
        } else { Register(helper, ctx, owner) }
        if (let Some(found) <- item) { catalog.RecordDefaultHelper(host, found) }
    }

    private func CollectType(ty: Ty): Unit {
        if (!Ty.IsTyCorrect(ty) || ty.HasGeneric() || ty.HasIntersectionTy()) { return }
        let existing = tm.FindTyUsedExtends(ty)
        let discovered = usedExtends.get(ty.objectId)
        let count = (existing?.size ?? 0) + (discovered?.size ?? 0)
        let previous = layouts.get(ty.objectId) ?? -1
        if (previous >= count) { return }
        layouts[ty.objectId] = count
        let start = steps.size
        if (previous < 0) {
            for (arg in ty.typeArgs) { steps.add(Layout(arg)) }
            if ((let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) && decl.GetGeneric().isSome()) {
                steps.add(Nominal(decl, ty))
            }
        }
        QueueExtends(existing, ty)
        QueueExtends(discovered, ty)
        ReverseSteps(start)
    }

    private func QueueExtends(group: Option<ArrayList<ExtendDecl>>, ty: Ty): Unit {
        if (let Some(extensions) <- group) {
            for (ext in extensions where policy.RequireInstantiation(ext, eager: true)) { steps.add(Owner(ext, ty)) }
        }
    }

    private func Receiver(ref: NameReferenceExpr, ctx: MonoBindings, context: Option<Ty>): Option<Ty> {
        if (let Some(access) <- (ref as MemberAccess)) {
            return access.baseExpr.flatMap({ base => base.GetTy() }).map({ ty => ConcreteTy(ty, ctx) })
        }
        return context
    }

    private func RecordExtend(ref: NameReferenceExpr, ctx: MonoBindings, context: Option<Ty>): Unit {
        let target = ref.GetTarget() ?? return ()
        let outer = target.outerDecl ?? return ()
        if (!(outer is ExtendDecl || (ref is MemberAccess && outer is InterfaceDecl && target is FuncDecl))) { return }
        let base = Receiver(ref, ctx, context) ?? return ()
        if (!Ty.IsTyCorrect(base) || base.HasGeneric()) { return }
        var ty = base
        let ext = if (let Some(ed) <- (outer as ExtendDecl)) {
            if (ed.GetGeneric().isNone() || ed.TestAttr(Attribute.GENERIC_INSTANTIATED)) { return }
            let promoted = Promotion(tm).Promote(base, GetDeclTy(ed) ?? return ())
            if (promoted.IsEmpty()) { return }
            ty = promoted.values[0]
            ed
        } else {
            let matched = ref.matchedParentTy.map({ t => ConcreteTy(t, ctx) })
            FindImplementationExtend(base, (target as FuncDecl).getOrThrow(), matched) ?? return ()
        }
        if (ext.GetGeneric().isNone() || ext.TestAttr(Attribute.GENERIC_INSTANTIATED)) { return }
        if (tm.FindTyUsedExtends(ty)?.contains(ext) ?? false) { return }
        let group = usedExtends.get(ty.objectId) ?? ArrayList<ExtendDecl>()
        if (group.contains(ext)) { return }
        group.add(ext)
        usedExtends[ty.objectId] = group
        let recorded = ty
        if (layouts.contains(recorded.objectId)) { steps.add(Layout(recorded)) }
    }

    private func CollectOwner(decl: Decl, base: Ty): Option<MonoItem> {
        if (decl.GetGeneric().isNone() || base.HasGeneric()) { return None }
        if (!owners.contains(decl.objectId)) { owners[decl.objectId] = HashMap<Int64, Option<MonoItem>>() }
        let entries = owners[decl.objectId]
        if (let Some(item) <- entries.get(base.objectId)) { return item }
        let owner = InstantiateOwner(decl, base)
        entries[base.objectId] = owner
        return owner
    }

    private func InstantiateOwner(decl: Decl, base: Ty): Option<MonoItem> {
        let targetTy = GetDeclTy(decl) ?? return None
        let promoted = Promotion(tm).Promote(base, targetTy)
        if (promoted.IsEmpty()) { return None }
        let receiver = promoted.values[0]
        if ((let Some(ext) <- (decl as ExtendDecl)) && !tm.CheckExtendWithConstraint(receiver, Some(ext))) {
            return None
        }
        return Instantiate(decl, tm.GetTypeArgs(receiver))
    }

    private func ConcreteTargetBase(matched: Option<Ty>, base: Ty): Ty {
        let ty = matched ?? return base
        return if (Ty.IsTyCorrect(ty) && !ty.HasGeneric()) { ty } else { base }
    }

    private func CollectReference(ref: NameReferenceExpr, ctx: MonoBindings, context: Option<Ty>): Unit {
        let referenced = ref.GetTarget() ?? return ()
        if (ref is MemberAccess && RealTestManager.IsMockAccessor(referenced)) { return }
        let target = GetRealTarget(referenced)
        if (target.IsBuiltIn()) { return }
        let receiver = Receiver(ref, ctx, context)
        let matched = ref.matchedParentTy.map({ ty => ConcreteTy(ty, ctx) })
        if ((let Some(base) <- receiver) && Ty.IsTyCorrect(base) && !base.HasGeneric() &&
            (let Some(fn) <- (target as FuncDecl)) && IsVirtualMember(fn)) {
            steps.add(OverrideTarget(ref, fn, ctx, base, ConcreteTargetBase(matched, base)))
        }
        CollectMember(ref, target, ctx, matched, receiver)
    }

    private func CollectOverride(ref: NameReferenceExpr, fn: FuncDecl, ctx: MonoBindings, base: Ty, targetBase: Ty): Unit {
        let impl = FindImplFuncForAbstractFunc(base, fn, targetBase) ?? fn
        catalog.RecordResolvedMethod(ref, ctx.subst, impl)
        if (impl != fn && (impl.TestAttr(Attribute.SRC_IMPORTED) || policy.RequireInstantiation(impl) ||
            (impl.outerDecl.map({ outer => policy.RequireInstantiation(outer) }) ?? false))) {
            CollectMember(ref, impl, ctx, None, base)
        }
    }

    private func FindImplFuncForAbstractFunc(base: Ty, target: FuncDecl, targetBase: Ty): Option<FuncDecl> {
        let outer = target.outerDecl ?? return None
        if ((base.IsInterface() && !target.TestAttr(Attribute.STATIC)) ||
            (base.IsClass() && Ty.GetDeclPtrOfTy(outer.GetTy()) == Ty.GetDeclPtrOfTy(base))) {
            return None
        }
        for (candidate in resolver.GetInstMemberFuncWithInstTyReadOnly(base, target.identifier.Val())) {
            let impl = candidate[0]
            let ancestor = impl.outerDecl ?? continue
            if (SameDecl(outer, ancestor)) { continue }
            if ((let Some(inheritable) <- (outer as InheritableDecl)) &&
                (let Some(superClass) <- (ancestor as ClassLikeDecl)) && inheritable.GetAllSuperDecls().contains(superClass)) { continue }
            if (Ty.IsTyCorrect(resolver.GetMatchedFuncInstTyByGivenTarget(candidate, target, targetBase))) { return impl }
        }
        return None
    }

    private func IsClosedConcreteReceiver(ty: Ty): Bool {
        if (!Ty.IsTyCorrect(ty) || ty.HasGeneric() || ty.IsInterface()) { return false }
        if (let Some(cls) <- (ty as ClassTy)) {
            if (let Some(decl) <- cls.declPtr) {
                return !decl.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)
            }
            return false
        }
        return true
    }

    private func CollectInterfaceDefaultMethod(ref: NameReferenceExpr, fn: FuncDecl, outer: Decl,
        ctx: MonoBindings, matched: Option<Ty>, receiver: Option<Ty>): Unit {
        if (!IsDefaultImplementation(fn) || !policy.RequireInstantiation(fn)) { return }
        let base = receiver ?? return ()
        if (!IsClosedConcreteReceiver(base)) { return }
        let targetBase = ConcreteTargetBase(matched, base)
        if (FindImplFuncForAbstractFunc(base, fn, targetBase).isSome()) { return }
        let outerTy = GetDeclTy(outer) ?? return ()
        let promoted = Promotion(tm).Promote(targetBase, outerTy)
        if (promoted.values.size != 1) { return }
        let ifaceTy = promoted.values[0]
        if (!Ty.IsTyCorrect(ifaceTy) || ifaceTy.HasGeneric()) { return }
        let mapping = GenerateTypeMapping(outer, tm.GetTypeArgs(ifaceTy))
        if ((let Some(outerGeneric) <- outer.GetGeneric()) &&
            mapping.entries.size != outerGeneric.typeParameters.size) {
            return
        }
        let fnArgs = ArrayList<Ty>()
        if (let Some(types) <- ref.GetInstantiationTypesOrNone()) {
            for (ty in types) { fnArgs.add(ConcreteTy(ty, ctx)) }
        }
        let fnMapping = GenerateTypeMapping(fn, fnArgs)
        if ((let Some(fnGeneric) <- fn.GetGeneric()) &&
            fnMapping.entries.size != fnGeneric.typeParameters.size) {
            return
        }
        for (i in 0..fnMapping.entries.size) {
            mapping.Put(fnMapping.entries.KeyAt(i).value, fnMapping.entries.ValueAt(i))
        }
        for (i in 0..mapping.entries.size) {
            if (mapping.entries.ValueAt(i).HasGeneric()) { return }
        }
        if (let Some(item) <- Register(fn, MonoBindings(mapping), None)) {
            catalog.RecordCallee(ref, ctx.subst, item)
        }
    }

    private func CollectMember(ref: NameReferenceExpr, target: Decl, ctx: MonoBindings, matched: Option<Ty>,
        receiver: Option<Ty>): Unit {
        if ((let Some(outer) <- GetOuterStructDecl(target)) && outer.GetGeneric().isSome()) {
            if (outer.astKind == ASTKind.INTERFACE_DECL) {
                if (let Some(fn) <- (target as FuncDecl)) {
                    CollectInterfaceDefaultMethod(ref, fn, outer, ctx, matched, receiver)
                }
                return
            }
            var base = if (Ty.IsTyCorrect(matched) && !matched.getOrThrow().HasGeneric()) { matched } else { receiver }
            if (IsClassOrEnumConstructor(target)) {
                // A constructor reference inside Box<A> can construct Box<B>. Its
                // result is in the caller's scope and determines the callee's owner.
                let result: Option<Ty> = ref.callOrPattern.flatMap({ n => n as CallExpr }).flatMap({ c => c.GetTy() }) ??
                    ref.GetTy().map({ ty: Ty => if (let Some(fn) <- (ty as FuncTy)) { fn.retTy } else { ty } })
                if (Ty.GetDeclPtrOfTy(result) == Some(outer)) {
                    base = result.map({ ty => ConcreteTy(ty, ctx) })
                }
            }
            let selected = base ?? return ()
            let start = steps.size
            let parent = CollectOwner(outer, selected) ?? return ()
            if (start == steps.size) { CollectOwnedMember(ref, target, ctx, parent) }
            else { steps.add(Member(ref, target, ctx, parent), at: start) }
        } else {
            CollectTarget(ref, target, ctx, None)
        }
    }

    private func CollectOwnedMember(ref: NameReferenceExpr, target: Decl, ctx: MonoBindings, parent: MonoItem): Unit {
        let member = GetRealMemberDecl(target)
        if ((let Some(propDecl) <- (member.decl as PropDecl)) &&
            policy.IsDeferredLocalFrozenMember(propDecl) && policy.RequireInstantiation(propDecl)) {
            let bindings = MonoBindings(parent.subst)
            for (getter in propDecl.getters) { let _ = Register(getter, bindings, parent) }
            for (setter in propDecl.setters) { let _ = Register(setter, bindings, parent) }
        }
        CollectTarget(ref, GetUsedMemberDecl(member.decl, member.isGetter), ctx, parent)
    }

    private func CollectImported(decl: Decl): Unit {
        if (decl.TestAttr(Attribute.SRC_IMPORTED) && catalog.usedSrcImportedDecls.add(decl)) {
            PushWalk(decl, MonoBindings(TypeSubst()), None)
            if (IsInstanceConstructor(decl) && (let Some(owner) <- GetOuterStructDecl(decl)) &&
                owner.GetGeneric().isNone()) {
                // Non-generic imported constructors are lowered with their field
                // initializers, which are outside the function's AST subtree.
                for (member in owner.GetMemberDeclPtrs()) {
                    if ((let Some(field) <- (member as VarDecl)) && !IsStaticVar(field) &&
                        field.initializer.isSome()) {
                        CollectImported(field)
                    }
                }
            }
        }
    }

    private func CollectTarget(ref: NameReferenceExpr, target: Decl, ctx: MonoBindings, owner: Option<MonoItem>): Unit {
        if ((target.GetGeneric().isNone() || !policy.RequireInstantiation(target)) && owner.isNone() &&
            target.TestAnyAttr(Attribute.IMPORTED, Attribute.SRC_IMPORTED, Attribute.GENERATED_TO_MOCK)) {
            if ((let Some(fn) <- (target as FuncDecl)) && (let Some(body) <- fn.funcBody) && !body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(helper) <- param.desugarDecl) { CollectImported(helper) }
                }
            }
            CollectImported(target)
        }
        if (!policy.RequireInstantiation(target)) { return }
        if (IsClassOrEnumConstructor(target)) {
            let ty = ConcreteTy(ref.GetTy().getOrThrow(), ctx)
            let base = if (let Some(fn) <- (ty as FuncTy)) { fn.retTy } else { ty }
            CollectType(base)
            if ((let Some(parent) <- owner) && (let Some(ctor) <- catalog.FindFunc(target, parent.subst))) {
                catalog.RecordCallee(ref, ctx.subst, ctor)
            }
            return
        }
        if (target.GetGeneric().isNone() && owner.isNone()) {
            return
        }
        let args = ArrayList<Ty>()
        if (let Some(types) <- ref.GetInstantiationTypesOrNone()) {
            for (ty in types) { args.add(ConcreteTy(ty, ctx)) }
        }
        if (let Some(item) <- Instantiate(target, args, owner: owner, lexicalSubst: ctx.subst)) {
            catalog.RecordCallee(ref, ctx.subst, item)
        }
    }

    private func FindImplementationExtend(ty: Ty, target: FuncDecl, upper: Option<Ty>): Option<ExtendDecl> {
        let candidates = resolver.GetInstMemberFuncWithInstTyReadOnly(ty, target.identifier.Val())
        let base = if ((let Some(bound) <- upper) && Ty.IsTyCorrect(bound)) { bound } else { ty }
        var selected: Option<ExtendDecl> = None
        for (candidate in candidates) {
            let ext = candidate[0].outerDecl.flatMap({ outer => outer as ExtendDecl }) ?? continue
            if (!Ty.IsTyCorrect(resolver.GetMatchedFuncInstTyByGivenTarget(candidate, target, base))) { continue }
            selected = ext
            if (Ty.IsTyCorrect(upper)) {
                for (inherited in ext.inheritedTypes) {
                    if ((let Some(parent) <- inherited.GetTy()) && tm.IsSubtype(parent, base)) { return ext }
                }
            }
        }
        return selected
    }
}
