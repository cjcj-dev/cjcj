package cjcj::sema.GenericInstantiation

import std.collection.*
import std.env.getVariable
import cjcj::ast.*
import cjcj::mangle.{BaseMangler, CHIRMangler, CJMangledCompression, MangleName, ManglerContext,
    MANGLE_CANGJIE_PREFIX, MANGLE_DOLLAR_PREFIX, MANGLE_FILE_ID_PREFIX, MANGLE_GENERIC_PREFIX, MANGLE_NESTED_PREFIX}
import cjcj::sema.*
import cjcj::sema.Test.MockManager
import cjcj::sema.Test.TestManager as RealTestManager
import cjcj::utils.BOX_DECL_PREFIX

// Call after type checking and desugaring, with the compilation's instantiation
// options, or inherit those installed by SetOptLevel. Publish at the fixed point.
public func CollectPackageMonoItems(pkg: Package, typeManager: TypeManager, mangler: BaseMangler,
    policy!: InstantiationPolicy = CurrentInstantiationPolicy(), testManager!: Option<RealTestManager> = None,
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

private func PrepareShadowMangler(pkg: Package, ci: CompilerInstance): CHIRMangler {
    let mangler = CHIRMangler(ci.globalOptions.enableCompileTest)
    mangler.CollectLocalDecls(mangler.PrepareContextForPackage(pkg, localVisits: true), pkg)
    if (let Some(importManager) <- ci.importManager) {
        for (decl in importManager.GetAllImportedPackages(false)) {
            let imported = decl.srcPackage
            if (refEq(imported, pkg)) { continue }
            let name = ManglerContext.ReduceUnitTestPackageName(imported.fullPackageName)
            let ctx = mangler.manglerCtxTable.get(name) ?? mangler.PrepareContextForPackage(imported, localVisits: true)
            mangler.CollectLocalDecls(ctx, imported)
        }
    }
    return mangler
}

// The frontend invokes both halves around the ordinary GI call. Leave the
// package's active catalog alone so downstream stages still see legacy input.
extend GenericInstantiationManager {
    public func CollectShadowCatalog(pkg: Package, ci: CompilerInstance): Option<MonoCatalog> {
        if (getVariable("CJCJ_ZERO_CLONE_GI") != Some("shadow")) { return None }
        let before = Node().objectId
        let mangler = PrepareShadowMangler(pkg, ci)
        let catalog = MonoCollector(pkg, ci.typeManager, mangler, InstantiationPolicy(ci.globalOptions)).Collect()
        let allocated = Node().objectId - before - 1
        if (allocated != 0) {
            throw IllegalStateException("shadow GI ${pkg.fullPackageName} allocated ${allocated} AST nodes")
        }
        return catalog
    }

    public func VerifyShadowCatalog(pkg: Package, catalog: MonoCatalog, ci: CompilerInstance): Unit {
        let mangler = PrepareShadowMangler(pkg, ci)
        let actual = HashSet<String>()
        for (item in catalog.items) {
            actual.add("${item.genericDecl.objectId} ${item.instTy.objectId} ${item.mangledName}")
        }
        let expected = HashSet<String>()
        for (root in pkg.genericInstantiatedDecls) {
            Walker(root, localVisits: true, visitPre: { node: Node =>
                if (node.TestAttr(Attribute.GENERIC)) { return VisitAction.SKIP_CHILDREN }
                if ((let Some(decl) <- (node as Decl)) && (decl.IsNominalDecl() || decl is FuncDecl)) {
                    var original = PartialInstantiation.GetGeneralDecl(decl)
                    while (IsInDeclWithAttribute(original, Attribute.GENERIC_INSTANTIATED)) {
                        let parent = PartialInstantiation.GetGeneralDecl(original)
                        if (SameDecl(parent, original)) { break }
                        original = parent
                    }
                    let ty = GetDeclTy(decl).getOrThrow()
                    expected.add("${original.objectId} ${ty.objectId} ${mangler.Mangle(decl)}")
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        let missing = expected - actual
        let extra = actual - expected
        println("shadow GI ${pkg.fullPackageName} catalog=${actual.size} legacy=${expected.size} " +
            "missing=${missing.size} extra=${extra.size} newASTNodes=0")
        if (!missing.isEmpty() || !extra.isEmpty()) {
            for (key in missing) { println("shadow GI missing " + key) }
            for (key in extra) { println("shadow GI extra " + key) }
            throw IllegalStateException("shadow GI set mismatch for " + pkg.fullPackageName)
        }
    }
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

// Steps run in source order. A step can push a child frame, which the driver
// drains before it advances this frame again.
private class MonoWalkFrame {
    let steps = ArrayList<() -> Unit>()
    var next = 0
    let activeDecl: Option<Decl>

    init(activeDecl: Option<Decl>) {
        this.activeDecl = activeDecl
    }
}

private class MonoCollector {
    private let policy: InstantiationPolicy
    private let pkg: Package
    private let tm: TypeManager
    private let mangler: BaseMangler
    private let catalog = MonoCatalog()
    private let frames = ArrayList<MonoWalkFrame>()
    // Source order and subtree pruning depend on the template and its enclosing
    // declaration. Keep the typed nodes once, then replay them with each substitution.
    private let walks = HashMap<Int64, (Int64, ArrayList<(Node, Option<Ty>)>)>()
    private let activeDeclCount = HashMap<Int64, Int64>()
    private let layouts = HashMap<Int64, Int64>()
    // Keep discoveries private so shadow collection cannot seed the legacy run.
    private let usedExtends = HashMap<Int64, ArrayList<ExtendDecl>>()
    private let normalizedTypes = HashMap<Int64, Ty>()
    private let concreteTypes = HashMap<SubstitutionCacheKey, Ty>()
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
        let empty = TypeSubst()
        for (file in pkg.files) { PushWalk(file, empty, None, recordOnly: true) }
        for (decl in pkg.srcImportedNonGenericDecls) { PushWalk(decl, empty, None, recordOnly: true) }
        for (file in pkg.files) { CollectRoot(file, empty) }
        return catalog
    }

    func CollectRoot(root: Node, subst: TypeSubst): Unit {
        PushWalk(root, subst, None)
        while (!frames.isEmpty()) {
            let frame = frames[frames.size - 1]
            if (frame.next < frame.steps.size) {
                let step = frame.steps[frame.next]
                frame.next++
                step()
            } else {
                frames.remove(at: frames.size - 1)
                if (let Some(decl) <- frame.activeDecl) {
                    let id = decl.objectId
                    let count = activeDeclCount[id] - 1
                    if (count == 0) { activeDeclCount.remove(id) }
                    else { activeDeclCount[id] = count }
                }
            }
        }
    }

    // Legacy specialization rebuilds generic signatures and tuples with their
    // ordinary calling convention before applying the concrete arguments.
    private func ConcreteTy(ty: Ty, subst: TypeSubst): Ty {
        if (subst.IsEmpty()) { return ty }
        if (!ty.HasTypeChildren() && !ty.IsGeneric()) { return ty }
        let key = SubstitutionCacheKey(ty.objectId, subst)
        if (let Some(concrete) <- concreteTypes.get(key)) { return concrete }
        let concrete = tm.GetInstantiatedTy(Normalize(ty), subst)
        // The collector never mutates a substitution after publishing its item.
        concreteTypes[key] = concrete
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
            var changed = fn.isC || fn.isClosureTy || fn.hasVariableLenArg || fn.noCast ||
                fn.retMode != ASTMode.NOT || !refEq(ret, fn.retTy)
            for (i in 0..params.size) {
                changed = changed || fn.ParamMode(i) != ASTMode.NOT || !refEq(params[i], fn.paramTys[i])
            }
            if (!changed) { return ty }
            return tm.GetFunctionTy(params, ret)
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

    private func Register(decl: Decl, subst: TypeSubst, owner: Option<MonoItem>): Option<MonoItem> {
        if (subst.IsEmpty() || (!decl.IsNominalDecl() && !(decl is FuncDecl))) { return None }
        if (let Some(existing) <- catalog.Find(decl, subst)) { return existing }
        let ty = GetDeclTy(decl) ?? return None
        let concrete = ConcreteTy(ty, subst)
        if (!Ty.IsTyCorrect(concrete) || concrete.HasGeneric()) { return None }
        let count = activeDeclCount.get(decl.objectId) ?? 0
        if (count >= 128) {
            throw IllegalStateException("monomorphization recursion limit at " + decl.identifier.Val())
        }
        var index: Option<Int64> = None
        if (decl is ExtendDecl) {
            let group = concrete.String()
            let first = pkg.files[0]
            let next = extendCounts.get(group) ?? (extendContext.CountExtendsInFile(first, group) +
                extendContext.CountExtendsInLaterSameNamedFiles(first, group))
            extendCounts[group] = next + 1
            extendIndices[MonoKey(decl, subst)] = next
            index = next
        } else if (let Some(parent) <- owner) {
            index = extendIndices.get(MonoKey(parent.genericDecl, parent.subst))
        }
        let outer = GetOuterStructDecl(decl)
        let file = if ((let Some(parent) <- outer) && parent.GetGeneric().isNone()) {
            parent.curFile ?? pkg.files[0]
        } else { pkg.files[0] }
        let symbols = MonoSymbolMangler(mangler, subst, file, index, { fn => LocalFuncOrdinal(fn, subst) })
        let prefixes = ArrayList<(String, String)>()
        let seen = HashSet<Int64>()
        let seenPrefixes = HashSet<String>()
        PrivateTypePrefixes(concrete, prefixes, seen, seenPrefixes)
        for (i in 0..subst.entries.size) { PrivateTypePrefixes(subst.entries.ValueAt(i), prefixes, seen, seenPrefixes) }
        let normalized: Option<FuncTy> = if (ty is FuncTy && !refEq(Normalize(ty), ty)) { concrete as FuncTy } else { None }
        // A cloned non-generic extend method gets its package prefix from
        // funcBody's concrete parent class/struct/enum when it has one.
        let packageOwner: Option<Decl> = if (decl is FuncDecl && decl.GetGeneric().isNone() &&
            (let Some(parent) <- owner) && parent.genericDecl is ExtendDecl &&
            (let Some(base) <- Ty.GetDeclPtrOfTy(parent.instTy)) && base.GetGeneric().isSome() &&
            base.fullPackageName != decl.fullPackageName) { Some(base) } else { None }
        let name = symbols.Symbol(decl, prefixes, normalized, packageOwner)
        let item = MonoItem(decl, subst, name, concrete, owner)
        catalog.Add(item)
        // Register before descending so recursive calls reuse this item and local
        // function ordinals follow the legacy manager's discovery order.
        activeDeclCount[decl.objectId] = count + 1
        PushWalk(decl, subst, Some(item))
        return item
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

    private func Instantiate(decl: Decl, args: ArrayList<Ty>, owner!: Option<MonoItem> = None,
        lexicalSubst!: Option<TypeSubst> = None, attachedHelper!: Bool = false): Option<MonoItem> {
        if (!attachedHelper && !policy.RequireInstantiation(decl)) { return None }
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

    private func PushFrame(activeDecl!: Option<Decl> = None): MonoWalkFrame {
        let frame = MonoWalkFrame(activeDecl)
        frames.add(frame)
        return frame
    }

    private func PushWalk(root: Node, subst: TypeSubst, item: Option<MonoItem>, recordOnly!: Bool = false): Unit {
        let frame = if (recordOnly) { MonoWalkFrame(None) }
            else { PushFrame(activeDecl: item.map({ current => current.genericDecl })) }
        let owner = if ((let Some(current) <- item) && current.genericDecl.IsNominalDecl()) {
            item
        } else { item.flatMap({ current => current.ownerMono }) }
        let initialReceiver: Option<Ty> = if (let Some(parent) <- owner) { parent.instTy }
            else if ((let Some(decl) <- (root as Decl)) && (let Some(outer) <- GetOuterStructDecl(decl))) {
                GetDeclTy(outer).map({ ty => ConcreteTy(ty, subst) })
            } else { None }
        let ownerId = owner.map({ parent => parent.genericDecl.objectId }) ?? -1
        if (item.isSome() && (let Some(plan) <- walks.get(root.objectId)) && plan[0] == ownerId) {
            for ((node, lexical) in plan[1]) {
                let receiver: Option<Ty> = if (let Some(ty) <- lexical) { ConcreteTy(ty, subst) } else { initialReceiver }
                ScheduleNode(node, root, item, owner, subst, receiver, frame, recordOnly)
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
            if ((let Some(cls) <- (node as ClassDecl)) && cls.identifier.Val().startsWith(BOX_DECL_PREFIX)) {
                return VisitAction.SKIP_CHILDREN
            }
            if ((let Some(decl) <- (node as Decl)) && decl.IsNominalDecl() && (let Some(ty) <- GetDeclTy(decl))) {
                receivers.add(ty)
                pushed.add(node.objectId)
            }
            let lexical: Option<Ty> = if (receivers.isEmpty()) { None } else { receivers[receivers.size - 1] }
            if (!recordOnly && !NeedsNode(node, seenTypes)) { return VisitAction.WALK_CHILDREN }
            if (item.isSome()) { plan.add((node, lexical)) }
            let receiver: Option<Ty> = if (let Some(ty) <- lexical) { ConcreteTy(ty, subst) } else { initialReceiver }
            ScheduleNode(node, root, item, owner, subst, receiver, frame, recordOnly)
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
        subst: TypeSubst, receiver: Option<Ty>, frame: MonoWalkFrame, recordOnly: Bool): VisitAction {
        if (let Some(ref) <- (node as NameReferenceExpr)) {
            RecordExtend(ref, subst, receiver, frame)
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
                // A retained property is cloned with both accessor lists,
                // even when only the property carries the Frozen annotation.
                for (getter in propDecl.getters) {
                    frame.steps.add({ => let _ = Register(getter, parent.subst, owner) })
                }
                for (setter in propDecl.setters) {
                    frame.steps.add({ => let _ = Register(setter, parent.subst, owner) })
                }
                return VisitAction.SKIP_CHILDREN
            }
            if (decl is FuncDecl) {
                frame.steps.add({ => let _ = Register(decl, parent.subst, owner) })
                return VisitAction.SKIP_CHILDREN
            }
        }
        if (item.isSome() && node != root && (let Some(local) <- (node as FuncDecl)) &&
            mangler.IsLocalFunc(local)) {
            frame.steps.add({ => let _ = Register(local, subst, owner) })
            return VisitAction.SKIP_CHILDREN
        }
        if ((let Some(param) <- (node as FuncParam)) && (let Some(helper) <- param.desugarDecl) &&
            (let Some(fn) <- (root as FuncDecl)) && item.isSome()) {
            frame.steps.add({ => CollectDefaultHelper(fn, helper, subst, owner, item.getOrThrow()) })
        }
        if (let Some(ty) <- node.GetTy()) {
            frame.steps.add({ => CollectTypedNode(node, ty, subst, receiver) })
        }
        return VisitAction.WALK_CHILDREN
    }

    private func CollectTypedNode(node: Node, ty: Ty, subst: TypeSubst, receiver: Option<Ty>): Unit {
        if (!subst.IsEmpty() && (let Some(call) <- (node as CallExpr)) && MockManager.IsMockCall(call)) {
            catalog.mockCalls.add((call, subst))
        }
        if (let Some(tuple) <- (node as TuplePattern)) {
            RecordPatternInputs(tuple.patterns, ty.typeArgs)
        } else if ((let Some(ep) <- (node as EnumPattern)) &&
            (let Some(sig) <- ep.constructor.flatMap({ c => c.GetTy() }).flatMap({ t => t as FuncTy }))) {
            RecordPatternInputs(ep.patterns, sig.paramTys)
        }
        let concrete = ConcreteTy(ty, subst)
        // Save the reference or initializer as the continuation of the type walk.
        if ((let Some(ref) <- (node as NameReferenceExpr)) && Ty.IsTyCorrect(concrete)) {
            PushFrame().steps.add({ => CollectReference(ref, subst, receiver) })
        } else if ((let Some(array) <- (node as ArrayExpr)) && concrete.IsArray() &&
            (let Some(initFunc) <- array.initFunc)) {
            PushFrame().steps.add({ => let _ = Instantiate(initFunc, concrete.typeArgs) })
        } else if ((let Some(lit) <- (node as ArrayLit)) && (let Some(initFunc) <- lit.initFunc)) {
            PushFrame().steps.add({ => let _ = Instantiate(initFunc, concrete.typeArgs) })
        }
        CollectType(concrete)
    }

    private func RecordPatternInputs(patterns: ArrayList<Pattern>, types: ArrayList<Ty>): Unit {
        for (i in 0..min(patterns.size, types.size) where patterns[i] is TypePattern) {
            catalog.patternInputTypes[patterns[i].objectId] = types[i]
        }
    }

    private func CollectDefaultHelper(fn: FuncDecl, helper: FuncDecl, subst: TypeSubst, owner: Option<MonoItem>, host: MonoItem): Unit {
        let args = ArrayList<Ty>()
        if (let Some(params) <- fn.GetGeneric()) {
            for (param in params.typeParameters) {
                args.add(ConcreteTy(param.GetTy().getOrThrow(), subst))
            }
        }
        let item = if (helper.GetGeneric().isSome()) {
            Instantiate(helper, args, owner: owner, lexicalSubst: subst, attachedHelper: true)
        } else { Register(helper, subst, owner) }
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
        let frame = PushFrame()
        if (previous < 0) {
            for (arg in ty.typeArgs) { frame.steps.add({ => CollectType(arg) }) }
            if ((let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) && decl.GetGeneric().isSome()) {
                frame.steps.add({ => let _ = Instantiate(decl, ty.typeArgs) })
            }
        }
        for (group in [existing, discovered]) {
            if (let Some(extendsUsed) <- group) {
                for (ext in extendsUsed where policy.RequireInstantiation(ext, eager: true)) {
                    frame.steps.add({ => let _ = CollectOwner(ext, ty) })
                }
            }
        }
    }

    private func Receiver(ref: NameReferenceExpr, subst: TypeSubst, context: Option<Ty>): Option<Ty> {
        if (let Some(access) <- (ref as MemberAccess)) {
            return access.baseExpr.flatMap({ base => base.GetTy() }).map({ ty => ConcreteTy(ty, subst) })
        }
        return context
    }

    private func RecordExtend(ref: NameReferenceExpr, subst: TypeSubst, context: Option<Ty>, frame: MonoWalkFrame): Unit {
        let target = ref.GetTarget() ?? return ()
        let outer = target.outerDecl ?? return ()
        if (!(outer is ExtendDecl || (ref is MemberAccess && outer is InterfaceDecl && target is FuncDecl))) { return }
        let base = Receiver(ref, subst, context) ?? return ()
        if (!Ty.IsTyCorrect(base) || base.HasGeneric()) { return }
        var ty = base
        let ext = if (let Some(ed) <- (outer as ExtendDecl)) {
            let promoted = Promotion(tm).Promote(base, GetDeclTy(ed) ?? return ())
            if (promoted.IsEmpty()) { return }
            ty = promoted.values[0]
            ed
        } else {
            let matched = ref.matchedParentTy.map({ t => ConcreteTy(t, subst) })
            FindImplementationExtend(tm, base, (target as FuncDecl).getOrThrow(), matched) ?? return ()
        }
        if (ext.GetGeneric().isNone() || ext.TestAttr(Attribute.GENERIC_INSTANTIATED)) { return }
        let group = usedExtends.get(ty.objectId) ?? ArrayList<ExtendDecl>()
        if (group.contains(ext) || (tm.FindTyUsedExtends(ty)?.contains(ext) ?? false)) { return }
        group.add(ext)
        usedExtends[ty.objectId] = group
        let recorded = ty
        if (layouts.contains(recorded.objectId)) { frame.steps.add({ => CollectType(recorded) }) }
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

    private func CollectReference(ref: NameReferenceExpr, subst: TypeSubst, context: Option<Ty>): Unit {
        let referenced = ref.GetTarget() ?? return ()
        if (ref is MemberAccess && RealTestManager.IsMockAccessor(referenced)) { return }
        let target = GetRealTarget(referenced)
        if (target.IsBuiltIn()) { return }
        let receiver = Receiver(ref, subst, context)
        let matched = ref.matchedParentTy.map({ ty => ConcreteTy(ty, subst) })
        let frame = PushFrame()
        frame.steps.add({ => CollectMember(ref, target, subst, matched, receiver) })
        if ((let Some(base) <- receiver) && Ty.IsTyCorrect(base) && !base.HasGeneric() &&
            (let Some(fn) <- (target as FuncDecl)) && IsVirtualMember(fn)) {
            let targetBase = if (Ty.IsTyCorrect(matched) && !matched.getOrThrow().HasGeneric()) {
                matched.getOrThrow()
            } else { base }
            frame.steps.add({ =>
                let impl = FindImplFuncForAbstractFunc(base, fn, targetBase) ?? fn
                catalog.RecordResolvedMethod(ref, subst, impl)
                if (impl != fn && (impl.TestAttr(Attribute.SRC_IMPORTED) || policy.RequireInstantiation(impl) ||
                    (impl.outerDecl.map({ outer => policy.RequireInstantiation(outer) }) ?? false))) {
                    // Derive the implementation's owner from the concrete receiver.
                    CollectMember(ref, impl, subst, None, receiver)
                }
            })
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

    private func CollectMember(ref: NameReferenceExpr, target: Decl, subst: TypeSubst, matched: Option<Ty>,
        receiver: Option<Ty>): Unit {
        if ((let Some(outer) <- GetOuterStructDecl(target)) && outer.GetGeneric().isSome()) {
            let base = if (Ty.IsTyCorrect(matched) && !matched.getOrThrow().HasGeneric()) { matched } else { receiver }
            let selected = base ?? return ()
            let frame = PushFrame()
            let owner = Box<Option<MonoItem>>(None)
            frame.steps.add({ => owner.value = CollectOwner(outer, selected) })
            let member = GetRealMemberDecl(target)
            let used = GetUsedMemberDecl(member.decl, member.isGetter)
            frame.steps.add({ =>
                if (let Some(parent) <- owner.value) {
                    if ((let Some(propDecl) <- (member.decl as PropDecl)) &&
                        policy.IsDeferredLocalFrozenMember(propDecl) && policy.RequireInstantiation(propDecl)) {
                        for (getter in propDecl.getters) { let _ = Register(getter, parent.subst, parent) }
                        for (setter in propDecl.setters) { let _ = Register(setter, parent.subst, parent) }
                    }
                    CollectTarget(ref, used, subst, parent)
                }
            })
        } else {
            CollectTarget(ref, target, subst, None)
        }
    }

    private func CollectImported(decl: Decl): Unit {
        if (decl.TestAttr(Attribute.SRC_IMPORTED) && catalog.usedSrcImportedDecls.add(decl)) {
            PushWalk(decl, TypeSubst(), None)
        }
    }

    private func CollectTarget(ref: NameReferenceExpr, target: Decl, subst: TypeSubst, owner: Option<MonoItem>): Unit {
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
            let ty = ConcreteTy(ref.GetTy().getOrThrow(), subst)
            let base = if (let Some(fn) <- (ty as FuncTy)) { fn.retTy } else { ty }
            CollectType(base)
            if ((let Some(parent) <- owner) && (let Some(ctor) <- catalog.FindFunc(target, parent.subst))) {
                catalog.RecordCallee(ref, subst, ctor)
            }
            return
        }
        if (target.GetGeneric().isNone() && owner.isNone()) {
            return
        }
        let args = ArrayList<Ty>()
        if (let Some(types) <- ref.GetInstantiationTypesOrNone()) {
            for (ty in types) { args.add(ConcreteTy(ty, subst)) }
        }
        if (let Some(item) <- Instantiate(target, args, owner: owner, lexicalSubst: subst)) {
            catalog.RecordCallee(ref, subst, item)
        }
    }
}
