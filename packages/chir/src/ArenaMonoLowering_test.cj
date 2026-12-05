package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    ArrayExpr, TokenKind, Attribute as AstAttr, CallExpr, CallKind, ClassBody, ClassDecl, CreateFuncArg, CreateIfExpr,
    CreateRefExpr, CreateTupleLit, Decl, Expr, FuncDecl, FuncTy, Generic, GenericParamDecl, GenericsTy,
    MemberAccess, MonoCatalog, MonoItem, Node, RefExpr, SrcIdentifier, StructBody, StructDecl,
    Ty, TypeSubst, VarDecl, VisitAction, Walker
}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import cjcj::basic.DiagnosticEngine
import cjcj::mangle.CHIRMangler
import cjcj::modules.{SemaImportManager, SemaCjoManager}
import cjcj::basic.DiagnosticBuilder
import cjcj::ast.{File as AstFile, Package as AstPackage, PackageDecl, ImportSpec, ExtendDecl as AstExtendDecl}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::sema.{CompilerInstance, TypeManager}
import cjcj::sema.GenericInstantiation.{CollectPackageMonoItems, GenericInstantiationManager, InstantiationPolicy}
import cjcj::sema.Test.TestManager

// The legacy manager requires a TestManager even for a package with no imports.
private class MonoTestImports <: SemaImportManager {
    let diag: DiagnosticEngine
    init(diag: DiagnosticEngine) { this.diag = diag }
    public func GetDiagnosticEngine(): DiagnosticEngine { return diag }
    public func ExportDeclsWithContent(_: Bool, _: AstPackage): Unit { throw IllegalStateException("unexpected import") }
    public func GetCjoManager(): SemaCjoManager { throw IllegalStateException("unexpected import") }
    public func GetAllImportedPackages(_: Bool): ArrayList<PackageDecl> { throw IllegalStateException("unexpected import") }
    public func GetPackageDecl(_: String): Option<PackageDecl> { return None }
    public func GetPackage(_: String): Option<AstPackage> { throw IllegalStateException("unexpected import") }
    public func GetDepPkgCjoPaths(): HashMap<String, String> { throw IllegalStateException("unexpected import") }
    public func GetImportedDecl<T>(_: String, _: String): Option<T> where T <: Decl { throw IllegalStateException("unexpected import") }
    public func GetAstDecl<T>(_: String): Option<T> where T <: Decl { throw IllegalStateException("unexpected import") }
    public func GetCoreDecl<T>(_: String): Option<T> where T <: Decl { throw IllegalStateException("unexpected import") }
    public func GetSyncDecl(_: String): Option<Decl> { throw IllegalStateException("unexpected import") }
    public func GetImportedPackageDecl(_: Node, _: String): (Option<PackageDecl>, Bool) { throw IllegalStateException("unexpected import") }
    public func GetAllImportedDecls(_: AstFile): ArrayList<Decl> { throw IllegalStateException("unexpected import") }
    public func GetUsedMacroDecls(_: AstFile): HashMap<String, ArrayList<Decl>> { throw IllegalStateException("unexpected import") }
    public func GetImportedDeclsByName(_: AstFile, _: String): ArrayList<Decl> { throw IllegalStateException("unexpected import") }
    public func GetPackageMembersByName(_: AstPackage, _: String): ArrayList<Decl> { throw IllegalStateException("unexpected import") }
    public func GetImportsOfDecl(_: String): HashMap<Decl, ArrayList<ImportSpec>> { throw IllegalStateException("unexpected import") }
    public func IsExtendAccessible(_: AstFile, _: AstExtendDecl, _: Option<DiagnosticBuilder>): Bool { throw IllegalStateException("unexpected import") }
    public func IsExtendMemberAccessible(_: AstFile, _: Decl, _: Ty,
        _: Option<DiagnosticBuilder>): Bool { throw IllegalStateException("unexpected import") }
}

private class MonoFixture {
    let f = ArenaASTFixture()
    let tm = TypeManager()
    let opts: GlobalOptions
    let mangler = CHIRMangler(false)

    init() { opts = f.options; opts.optimizationLevel = OptimizationLevel.O2 }

    func Formal(name: String): GenericsTy {
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier(name)
        param.mangledName = name
        let ty = tm.GetGenericsTy(param)
        param.SetTy(ty)
        return ty
    }

    func GenericDecl(decl: Decl, params: Array<GenericsTy>): Unit {
        let generic = Generic()
        for (p in params) {
            let param = p.decl.getOrThrow()
            param.outerDecl = decl
            generic.typeParameters.add(param)
        }
        decl.EnableAttr(AstAttr.GENERIC)
        if (let Some(fn) <- (decl as FuncDecl)) { fn.funcBody.getOrThrow().generic = generic }
        else { decl.generic = generic }
    }

    func Call(fn: FuncDecl, args: Array<Expr>, types: Array<Ty>, ret: Ty): CallExpr {
        let call = (f.Call(fn, ret, args) as CallExpr).getOrThrow()
        let ref = (call.baseFunc.getOrThrow() as RefExpr).getOrThrow()
        ref.SetTy(tm.GetFunctionTy(Array<Ty>(args.size, { i => args[i].GetTy().getOrThrow() }), ret))
        ref.instTys.add(all: types)
        return call
    }

    func Functions(): Unit {
        let t = Formal("T")
        let x = f.Parameter("x", t)
        let local = VarDecl()
        local.identifier = SrcIdentifier("temp")
        local.SetTy(t)
        local.initializer = CreateRefExpr(x)
        let id = f.Add("id", [local, CreateRefExpr(local)], t, params: [x])
        GenericDecl(id, [t])

        let u = Formal("U")
        let y = f.Parameter("y", u)
        let forward = f.Add("forward", [Call(id, [CreateRefExpr(y)], [u], u)], u, params: [y])
        GenericDecl(forward, [u])
        let condition = Call(forward, [f.Boolean(true)], [f.boolTy], f.boolTy)
        let value = Call(forward, [f.Integer(42)], [f.intTy], f.intTy)
        f.Add("answer", [CreateIfExpr(condition, f.Block([value], f.intTy),
            Some(f.Block([f.Integer(0)], f.intTy)), Some(f.intTy))], f.intTy)

        let a = Formal("A")
        let b = Formal("B")
        let lhs = f.Parameter("lhs", a)
        let rhs = f.Parameter("rhs", b)
        let pairTy = tm.GetTupleTy([a, b])
        let pair = f.Add("pair", [CreateTupleLit(ArrayList<Expr>([CreateRefExpr(lhs), CreateRefExpr(rhs)]),
            pairTy)], pairTy, params: [lhs, rhs])
        GenericDecl(pair, [a, b])
        let concrete = tm.GetTupleTy([f.intTy, f.boolTy])
        f.Add("tuple_result", [Call(pair, [f.Integer(17), f.Boolean(false)], [f.intTy, f.boolTy], concrete)], concrete)

        // This call rebuilds a composite type argument in the caller's TypeManager.
        let v = Formal("V")
        let elem = f.Parameter("elem", v)
        let tuple = tm.GetTupleTy([v, f.boolTy])
        let make = CreateTupleLit(ArrayList<Expr>([CreateRefExpr(elem), f.Boolean(true)]), tuple)
        let wrap = f.Add("wrap", [Call(id, [make], [tuple], tuple)], tuple, params: [elem])
        GenericDecl(wrap, [v])
        f.Add("wrapped", [Call(wrap, [f.Integer(9)], [f.intTy], concrete)], concrete)
    }

    func Methods(isClass: Bool): Unit {
        let t = Formal("T")
        let owner: Decl
        let general: Ty
        let concrete: Ty
        let members: ArrayList<Decl>
        let name = if (isClass) { "Holder" } else { "Record" }
        if (isClass) {
            let cls = ClassDecl()
            cls.identifier = SrcIdentifier(name)
            cls.body = ClassBody()
            owner = cls
            general = tm.GetClassTy(cls, [t])
            concrete = tm.GetClassTy(cls, [f.intTy])
            members = cls.body.getOrThrow().decls
        } else {
            let record = StructDecl()
            record.identifier = SrcIdentifier(name)
            record.body = StructBody()
            owner = record
            general = tm.GetStructTy(record, [t])
            concrete = tm.GetStructTy(record, [f.intTy])
            members = record.body.getOrThrow().decls
        }
        owner.SetTy(general)
        GenericDecl(owner, [t])
        f.Publish(owner, name)
        let ctor = f.Add("init" + name, [], f.unitTy)
        f.file.decls.remove(at: f.file.decls.size - 1)
        ctor.outerDecl = owner
        ctor.DisableAttr(AstAttr.GLOBAL)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        if (let Some(cls) <- (owner as ClassDecl)) {
            ctor.EnableAttr(AstAttr.IN_CLASSLIKE)
            ctor.funcBody.getOrThrow().parentClassLike = cls
        } else {
            ctor.EnableAttr(AstAttr.IN_STRUCT)
            ctor.funcBody.getOrThrow().parentStruct = (owner as StructDecl)
        }
        members.add(ctor)
        let u = Formal("U")
        let x = f.Parameter("x", t)
        let y = f.Parameter("y", u)
        let method = f.Add("select" + name, [CreateRefExpr(x)], t, params: [x, y])
        f.file.decls.remove(at: f.file.decls.size - 1)
        method.DisableAttr(AstAttr.GLOBAL)
        method.EnableAttr(if (isClass) { AstAttr.IN_CLASSLIKE } else { AstAttr.IN_STRUCT })
        method.outerDecl = owner
        members.add(method)
        GenericDecl(method, [u])
        let obj = f.Parameter("obj", concrete)
        let member = MemberAccess()
        member.field = method.identifier
        member.baseExpr = CreateRefExpr(obj)
        member.target = method
        member.matchedParentTy = concrete
        member.instTys.add(f.boolTy)
        member.SetTy(tm.GetFunctionTy([f.intTy, f.boolTy], f.intTy))
        let call = (f.Call(method, f.intTy, [f.Integer(31), f.Boolean(true)]) as CallExpr).getOrThrow()
        call.baseFunc = member
        member.callOrPattern = call
        let caller = f.Add("call" + name, [call], f.intTy, params: [obj])
        let make = (f.Call(ctor, concrete, []) as CallExpr).getOrThrow()
        make.callKind = if (isClass) { CallKind.CALL_OBJECT_CREATION } else { CallKind.CALL_STRUCT_CREATION }
        make.baseFunc.getOrThrow().SetTy(tm.GetFunctionTy([], concrete))
        f.Add("run" + name, [f.Call(caller, f.intTy, [make])], f.intTy)
    }

    func Prepare(): Unit {
        Walker(f.file, localVisits: true, visitPre: { node: Node =>
            node.curFile = f.file
            VisitAction.WALK_CHILDREN
        }).Walk()
        mangler.CollectLocalDecls(mangler.PrepareContextForPackage(f.ast), f.ast)
    }

    func Collect(): MonoCatalog {
        return CollectPackageMonoItems(f.ast, tm, mangler, policy: InstantiationPolicy(opts))
    }

    func Legacy(): ChirArenaPackage {
        let ci = CompilerInstance()
        ci.typeManager = tm
        ci.globalOptions = opts
        let diag = DiagnosticEngine()
        diag.SetSourceManager(f.sources)
        ci.diag = diag
        let manager = GenericInstantiationManager(ci, TestManager(MonoTestImports(diag), tm, diag, opts))
        ci.importedPackageDecls.add(PackageDecl(f.ast))
        manager.ResetGenericInstantiationStage()
        manager.GenericInstantiatePackage(f.ast)
        let names = CHIRMangler(false)
        names.CollectLocalDecls(names.PrepareContextForPackage(f.ast), f.ast)
        for (decl in f.ast.genericInstantiatedDecls) {
            Walker(decl, localVisits: true, visitPre: { node: Node =>
                if (let Some(d) <- (node as Decl)) {
                    if (d.TestAttr(AstAttr.GENERIC)) { return VisitAction.SKIP_CHILDREN }
                    if (d.IsNominalDecl() || d is FuncDecl) {
                        d.mangledName = names.Mangle(d)
                        d.rawMangleName = d.mangledName
                    }
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        let builder = CHIRBuilder(CHIRContext())
        let lower = ArenaAST2CHIR(builder, CHIRType(builder, CHIRTypeCache()), f.sources, clonedDecls: f.ast.genericInstantiatedDecls,
            clonesOf: Some({ decl => manager.GetInstantiatedDecls(decl) }), diag: diag)
        return lower.BuildArenaPackage(f.ast)
    }
}

@Test
class ArenaMonoLoweringTest {
    private func Bytes(pkg: ChirArenaPackage): Array<UInt8> {
        let data = ChirArenaSerializer.Serialize(pkg.ToWirePackage())
        try { return Array<UInt8>(data.size, { i => unsafe { data.GetBufferPointer().read(i) } }) }
        finally { data.close() }
    }

    private func Calls(body: ChirFuncArena, name: String): Bool {
        for (i in 0..body.ValueCount()) {
            let slot = body.ReadValue(body.ValueIdAt(i))
            if (ArenaValueTag(body.ValueIdAt(i)) == ARENA_FUNCTION && body.Types().ReadString(body.Types().ReadFunction(slot.meta).name) ==
                GLOBAL_VALUE_PREFIX + name) { return true }
        }
        return false
    }

    private func BuildOrReportApply(m: MonoFixture, caller: String): String {
        return try {
            let (stats, _, _) = m.f.Build()
            let body = ArenaASTBody(stats.arena, caller)
            var result = "accepted without an Apply"
            for (i in 0..body.ExprCount() where ArenaExprKind(body.ReadExpr(i).kind) == ExprKind.APPLY) {
                let callee = body.ReadValue(body.Operand(i, 0))
                result = "emitted Apply to " + body.Types().ReadString(body.Types().ReadFunction(callee.meta).name)
            }
            result
        } catch (e: IllegalStateException) { e.message }
    }

    @TestCase
    func missingConcreteCalleeRejectsGenericTemplate(): Unit {
        let m = MonoFixture()
        let constant = m.f.Add("constant", [m.f.Integer(7)], m.f.intTy)
        m.GenericDecl(constant, [m.Formal("T")])
        m.f.Add("caller", [m.Call(constant, [], [m.f.intTy], m.f.intTy)], m.f.intTy)
        m.Prepare()
        m.f.ast.monoCatalog = MonoCatalog()
        let reason = BuildOrReportApply(m, "caller")
        @Expect(reason.startsWith("missing catalog specialization of constant from "))

        // The constructor has no type parameters of its own. Its concrete receiver requires the shell.
        let record = MonoFixture()
        record.Methods(false)
        record.Prepare()
        let incomplete = MonoCatalog()
        for (item in record.Collect().items where !item.genericDecl.TestAttr(AstAttr.CONSTRUCTOR)) { incomplete.Add(item) }
        record.f.ast.monoCatalog = incomplete
        let ownerReason = try { record.f.Build(); "" } catch (e: IllegalStateException) { e.message }
        @Expect(ownerReason.startsWith("missing catalog specialization of initRecord from "))
    }

    @TestCase
    func concreteArithmeticInheritsEnclosingOverflow(): Unit {
        for (strategy in [OverflowStrategy.WRAPPING, OverflowStrategy.SATURATING, OverflowStrategy.THROWING]) {
            let m = MonoFixture()
            let add = m.f.Binary(TokenKind.ADD, m.f.Integer(1), m.f.Integer(2))
            add.overflowStrategy = OverflowStrategy.NA
            let fn = m.f.Add("add", [add], m.f.intTy)
            fn.overflowStrategy = strategy
            m.GenericDecl(fn, [m.Formal("T")])
            m.f.Add("caller", [m.Call(fn, [], [m.f.intTy], m.f.intTy)], m.f.intTy)
            m.Prepare()
            let item = m.Collect().FindByGenericDecl(fn)[0]
            let (result, _, _) = m.f.Build()
            let body = ArenaASTBody(result.arena, item.mangledName)
            var count = 0
            for (i in 0..body.ExprCount() where ArenaExprKind(body.ReadExpr(i).kind) == ExprKind.ADD) {
                @Expect(body.WordAt(body.Payload(i), 0), UInt64(OverflowStrategyIndex(strategy)))
                count++
            }
            @Expect(count, 1)
            @Expect(add.overflowStrategy == OverflowStrategy.NA)
        }
    }

    @TestCase
    func unsafeCallUsesRegisteredSpecialization(): Unit {
        let m = MonoFixture()
        let constant = m.f.Add("constant", [m.f.Integer(7)], m.f.intTy)
        m.GenericDecl(constant, [m.Formal("T")])
        let call = m.Call(constant, [], [m.f.intTy], m.f.intTy)
        call.EnableAttr(AstAttr.UNSAFE)
        m.f.Add("caller", [call], m.f.intTy)
        m.Prepare()
        @Assert(m.Collect().funcItems.size, 1)
        @Expect(BuildOrReportApply(m, "caller"), "emitted Apply to " + GLOBAL_VALUE_PREFIX + m.Collect().funcItems[0].mangledName)
    }

    @TestCase
    func constructorUsesSpecializedFieldInitializer(): Unit {
        let m = MonoFixture()
        let f = m.f
        let constant = f.Add("constant", [f.Integer(7)], f.intTy)
        m.GenericDecl(constant, [m.Formal("T")])
        let cls = ClassDecl()
        cls.identifier = SrcIdentifier("Holder")
        cls.SetTy(m.tm.GetClassTy(cls, []))
        cls.body = ClassBody()
        f.Publish(cls, "Holder")
        let field = VarDecl()
        field.identifier = SrcIdentifier("value")
        field.SetTy(f.intTy)
        field.outerDecl = cls
        field.EnableAttr(AstAttr.IN_CLASSLIKE)
        field.initializer = m.Call(constant, [], [f.intTy], f.intTy)
        cls.body.getOrThrow().decls.add(field)
        let ctor = f.Add("initHolder", [], f.unitTy)
        f.file.decls.remove(at: f.file.decls.size - 1)
        ctor.DisableAttr(AstAttr.GLOBAL)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        ctor.EnableAttr(AstAttr.IN_CLASSLIKE)
        ctor.outerDecl = cls
        ctor.funcBody.getOrThrow().parentClassLike = cls
        cls.body.getOrThrow().decls.add(ctor)
        m.Prepare()
        @Assert(m.Collect().funcItems.size, 1)
        @Expect(BuildOrReportApply(m, "initHolder"), "emitted Apply to " + GLOBAL_VALUE_PREFIX + m.Collect().funcItems[0].mangledName)
    }

    private func AddMakeArray(m: MonoFixture, element: Ty): FuncDecl {
        let f = m.f
        let e = m.Formal("E")
        let buffer = f.Parameter("buffer", m.tm.GetArrayTy(e, 1))
        let initFn = f.Parameter("initFn", m.tm.GetFunctionTy([f.intTy], e))
        let helper = f.Add("initArray", [CreateRefExpr(buffer)], buffer.GetTy().getOrThrow(), params: [buffer, initFn])
        m.GenericDecl(helper, [e])
        let callback = f.Parameter("callback", m.tm.GetFunctionTy([f.intTy], element))
        let array = ArrayExpr()
        let arrayTy = m.tm.GetArrayTy(element, 1)
        array.SetTy(arrayTy)
        array.args.add(CreateFuncArg(f.Integer(2)))
        array.args.add(CreateFuncArg(CreateRefExpr(callback)))
        array.initFunc = helper
        return f.Add("makeArray", [array], arrayTy, params: [callback])
    }

    @TestCase
    func arrayUsesSpecializedInitFunction(): Unit {
        let m = MonoFixture()
        AddMakeArray(m, m.f.intTy)
        m.Prepare()
        @Assert(m.Collect().funcItems.size, 1)
        @Expect(BuildOrReportApply(m, "makeArray"), "emitted Apply to " + GLOBAL_VALUE_PREFIX + m.Collect().funcItems[0].mangledName)
        m.f.ast.monoCatalog = None
        @Expect(BuildOrReportApply(m, "makeArray"), "emitted Apply to @initArray")
    }

    @TestCase
    func fallbackArrayAllowsGenericTemplateInitFunc(): Unit {
        let m = MonoFixture()
        let t = m.Formal("T")
        m.GenericDecl(AddMakeArray(m, t), [t])
        m.Prepare()
        @Assert(m.Collect().funcItems.size, 0)
        @Expect(BuildOrReportApply(m, "makeArray"), "emitted Apply to @initArray")
    }

    @TestCase
    func globalInitializerCallsCatalogSpecialization(): Unit {
        let m = MonoFixture()
        let f = m.f
        let constant = f.Add("constant", [f.Integer(7)], f.intTy)
        m.GenericDecl(constant, [m.Formal("T")])
        let call = m.Call(constant, [], [f.intTy], f.intTy)
        call.EnableAttr(AstAttr.UNSAFE)
        let global = VarDecl()
        global.identifier = SrcIdentifier("answer")
        global.SetTy(f.intTy)
        global.isVar = true
        global.toBeCompiled = true
        global.initializer = call
        f.Publish(global, "_CN13arena_payload6answerE")
        m.Prepare()
        @Assert(m.Collect().funcItems.size, 1)
        @Expect(BuildOrReportApply(m, "_CGV13arena_payload6answerHv"),
            "emitted Apply to " + GLOBAL_VALUE_PREFIX + m.Collect().funcItems[0].mangledName)
    }

    @TestCase
    func unsafeExpressionIsLoweredInSpecializedBody(): Unit {
        let m = MonoFixture()
        let value = m.f.Integer(7)
        value.EnableAttr(AstAttr.UNSAFE)
        let constant = m.f.Add("constant", [value], m.f.intTy)
        m.GenericDecl(constant, [m.Formal("T")])
        m.f.Add("caller", [m.Call(constant, [], [m.f.intTy], m.f.intTy)], m.f.intTy)
        m.Prepare()
        let catalog = m.Collect()
        @Assert(catalog.funcItems.size, 1)
        let lower = m.f.Lowerer(CHIRContext())
        let built = lower.BuildArenaPackageWithStats(m.f.ast, workers: 4)
        @Expect(built.fallbackTranslatedCount, 0)
        @Expect(Calls(ArenaASTBody(built.arena, "caller"), catalog.funcItems[0].mangledName), true)
    }

    @TestCase
    func catalogShellsUseCompleteSubstitutions(): Unit {
        let m = MonoFixture()
        let fn = m.f.Add("constant", [m.f.Integer(7)], m.f.intTy)
        let t = m.Formal("T")
        m.GenericDecl(fn, [t])
        let fresh = TypeManager()
        let nested = { tm: TypeManager, width: Int64 =>
            let array = tm.GetVArrayTy(m.f.intTy, width)
            let reverse = refEq(tm, fresh)
            let intersection = tm.GetIntersectionTy(if (reverse) { [m.f.boolTy, array] } else { [array, m.f.boolTy] })
            let union = tm.GetUnionTy(if (reverse) { [intersection, m.f.intTy] } else { [m.f.intTy, intersection] })
            tm.GetTupleTy([union])
        }
        let catalog = MonoCatalog()
        let sig = fn.GetTy().getOrThrow()
        let first = MonoItem(fn, TypeSubst([(t, nested(m.tm, 1))]), "first", sig, None)
        let second = MonoItem(fn, TypeSubst([(t, nested(m.tm, 2))]), "second", sig, None)
        catalog.Add(first)
        catalog.Add(second)
        let third = MonoItem(fn, TypeSubst([(t, nested(TypeManager(), 1))]), "third", sig, None)
        catalog.Add(third)
        let registry = ArenaMonoFunctions(catalog, fresh)
        let ctx = CHIRContext()
        let builder = CHIRBuilder(ctx)
        builder.CreatePackage("lookup")
        let fnTy = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetInt64Ty())
        let a = builder.CreateFunction(fnTy, "first")
        let b = builder.CreateFunction(fnTy, "second")
        let c = builder.CreateFunction(fnTy, "third")
        registry.Register(third, c)
        registry.Register(first, a)
        registry.Register(second, b)
        @Expect(refEq(registry.Find(fn, first.subst).getOrThrow(), a))
        @Expect(refEq(registry.Find(fn, second.subst).getOrThrow(), b))
        @Expect(refEq(registry.Find(fn, third.subst).getOrThrow(), c))
        let ambiguous = try { registry.Find(fn, TypeSubst([(t, nested(fresh, 1))])); "" }
            catch (e: IllegalStateException) { e.message }
        @Expect(ambiguous, "ambiguous catalog specialization of constant")
        @Expect(refEq(registry.Find(fn, TypeSubst([(t, nested(fresh, 2))])).getOrThrow(), b))
        @Expect(registry.Find(fn, TypeSubst([(t, nested(fresh, 3))])).isNone())

        let collision = MonoCatalog()
        collision.Add(first)
        collision.Add(MonoItem(fn, second.subst, first.mangledName, sig, None))
        let aliases = ArenaMonoFunctions(collision, fresh)
        aliases.Register(first, a)
        @Expect(refEq(aliases.Find(fn, second.subst).getOrThrow(), a))
    }

    @TestCase
    func sharedBodiesAndConcreteCallEdges(): Unit {
        let m = MonoFixture()
        m.Functions()
        m.Prepare()
        let source = ArrayList<(Node, Int64, UInt32)>()
        Walker(m.f.file, localVisits: true, visitPre: { n: Node =>
            source.add((n, n.GetTy().map({ ty => ty.objectId }) ?? -1, n.visitedByWalkerID))
            VisitAction.WALK_CHILDREN
        }).Walk()
        let before = Node().objectId
        let catalog = m.Collect()
        let (one, _, _) = m.f.Build()
        let (four, _, _) = m.f.Build(workers: 4)
        let allocated = Node().objectId - before - 1
        @Expect(allocated, 0)
        for ((node, ty, visited) in source) {
            @Expect(node.GetTy().map({ t => t.objectId }) ?? -1, ty)
            @Expect(node.visitedByWalkerID, visited)
            if (let Some(call) <- (node as CallExpr)) { @Expect(!call.HasDefaultArgs()) }
        }
        @Assert(catalog.funcItems.size, 7)
        @Expect(m.f.ast.genericInstantiatedDecls.size, 0)
        @Expect(one.directTranslatedCount, 18)
        @Expect(one.fallbackTranslatedCount, 0)
        @Expect(four.directTranslatedCount, one.directTranslatedCount)
        @Expect(four.fallbackTranslatedCount, 0)
        @Expect(Bytes(one.arena), Bytes(four.arena))
        let entry = ArenaASTBody(four.arena, "answer")
        for (item in catalog.funcItems) {
            let body = ArenaASTBody(four.arena, item.mangledName)
            ChirArenaVerifier.Verify(body)
            let sig = body.Types().ReadFunction(body.FunctionId())
            @Expect(sig.genericParams.len, 0u32)
            if (item.genericDecl.identifier.Val() == "forward") {
                @Expect(Calls(entry, item.mangledName))
                let target = (m.f.file.decls[0] as FuncDecl).getOrThrow()
                let concreteCallees = ArrayList<String>()
                for (callee in catalog.funcItems where callee.genericDecl == target &&
                    refEq((callee.instTy as FuncTy).getOrThrow().retTy, (item.instTy as FuncTy).getOrThrow().retTy)) {
                    concreteCallees.add(callee.mangledName)
                }
                @Assert(concreteCallees.size, 1)
                @Expect(Calls(body, concreteCallees[0]))
            }
        }
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "wrap") {
            let id = m.f.file.decls[0]
            let tuple = (item.instTy as FuncTy).getOrThrow().retTy
            let arg = (id.GetGeneric().getOrThrow().typeParameters[0].GetTy().getOrThrow() as GenericsTy).getOrThrow()
            let callee = catalog.FindFunc(id, TypeSubst([(arg, tuple)])).getOrThrow()
            @Expect(Calls(ArenaASTBody(four.arena, item.mangledName), callee.mangledName))
        }
        let legacy = MonoFixture()
        legacy.Functions()
        legacy.Prepare()
        let old = legacy.Legacy()
        @Expect(legacy.f.ast.genericInstantiatedDecls.size, 7)
        let expected = ArenaASTExecute(legacy.f, old, "answer")
        @Expect(expected, 42)
        @Expect(ArenaASTExecute(m.f, four.arena, "answer"), expected)
        for (name in ["tuple_result", "wrapped"]) {
            let pair = ArenaASTExecuteValue(m.f, four.arena, name).GetElements()
            let oldPair = ArenaASTExecuteValue(legacy.f, old, name).GetElements()
            @Assert(pair.size, 2)
            @Expect(pair[0].GetInt(), oldPair[0].GetInt())
            @Expect(pair[1].GetBool(), oldPair[1].GetBool())
        }
    }

    @TestCase
    func methodOwnerAndMethodArguments(): Unit {
        let m = MonoFixture()
        m.Methods(false)
        m.Methods(true)
        m.Prepare()
        let before = Node().objectId
        let catalog = m.Collect()
        let (stats, _, _) = m.f.Build(workers: 4)
        let allocated = Node().objectId - before - 1
        @Expect(allocated, 0)
        @Assert(catalog.funcItems.size, 4)
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount, 16)
        for (item in catalog.funcItems where !item.genericDecl.TestAttr(AstAttr.CONSTRUCTOR)) {
            @Expect(item.subst.entries.size, 2)
            let owner = item.ownerMono.getOrThrow().genericDecl.identifier.Val()
            let body = ArenaASTBody(stats.arena, item.mangledName)
            ChirArenaVerifier.Verify(body)
            @Expect(Calls(ArenaASTBody(stats.arena, "call" + owner), item.mangledName))
        }
        let legacy = MonoFixture()
        legacy.Methods(false)
        legacy.Methods(true)
        legacy.Prepare()
        let old = legacy.Legacy()
        for (name in ["runRecord", "runHolder"]) {
            let expected = ArenaASTExecute(legacy.f, old, name)
            @Expect(expected, 31)
            @Expect(ArenaASTExecute(m.f, stats.arena, name), expected)
        }
    }
}
