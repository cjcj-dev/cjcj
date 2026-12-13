package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ArrayExpr, TokenKind, Attribute as AstAttr, ClassBody, ClassDecl, CreateFuncArg, CreateRefExpr,
    FuncDecl, MonoCatalog, MonoItem, SrcIdentifier, Ty, TypeSubst, VarDecl}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import cjcj::sema.TypeManager

@Test
class ArenaMonoLoweringTest {
    @TestCase
    func bodyLookupKeepsWrapperNamesAndFirstMatchingOverload(): Unit {
        let f = TranslationFixture("body_lookup")
        let types = f.types
        let record = f.Nominal(CustomDefKind.TYPE_STRUCT, "Record")
        let intSig = types.GetFuncTy([types.GetInt64Ty()], types.GetUnitTy())
        let boolSig = types.GetFuncTy([types.GetBoolTy()], types.GetUnitTy())
        let raw = f.Declare("raw", intSig, source: "apply")
        let method = { name: String, sig: ChirTypeId, source: String =>
            f.Declare(name, sig, source: source, owner: record, attrs: ArenaAttr(Attribute.STATIC))
        }
        let other = method("bool", boolSig, "apply")
        let wrapper = method("wrapped", intSig, "wrapped")
        method("second", intSig, "apply")
        var extra = WireDeclExtra()
        extra.annotations = f.pkg.wireMetadata.annotations.Append(
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(raw))])
        f.pkg.wireMetadata.funcs[wrapper] = extra
        let interners: Array<ChirTypeInterner> = [types, ArenaLocalInternPool(types)]
        for (interner in interners) {
            let lookup = { name: String, sig: ChirTypeId =>
                ArenaGetExpectedFunc(interner, record, name, sig, true, HashMap<ChirTypeId, ChirTypeId>(),
                    [], false, pkg: f.pkg)
            }
            @Expect(lookup("apply", intSig), Some(wrapper))
            @Expect(lookup("apply", boolSig), Some(other))
            @Expect(lookup("wrapped", intSig).isNone())
        }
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
        let lower = m.f.Lowerer()
        let built = lower.BuildArenaPackageWithStats(m.f.ast, workers: 4)
        @Expect(MonoCalls(ArenaASTBody(built.arena, "caller"), catalog.funcItems[0].mangledName), true)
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
        let arena = ChirArenaPackage(ChirTypeArena())
        let registry = ArenaMonoFunctions(arena, catalog, fresh)
        let a = arena.typeArena.AddFunction(FuncSlot())
        let b = arena.typeArena.AddFunction(FuncSlot())
        let c = arena.typeArena.AddFunction(FuncSlot())
        registry.Register(third, c)
        registry.Register(first, a)
        registry.Register(second, b)
        @Expect(registry.Find(fn, first.subst).getOrThrow(), a)
        @Expect(registry.Find(fn, second.subst).getOrThrow(), b)
        @Expect(registry.Find(fn, third.subst).getOrThrow(), c)
        let ambiguous = try { registry.Find(fn, TypeSubst([(t, nested(fresh, 1))])); "" }
            catch (e: IllegalStateException) { e.message }
        @Expect(ambiguous, "ambiguous catalog specialization of constant")
        @Expect(registry.Find(fn, TypeSubst([(t, nested(fresh, 2))])).getOrThrow(), b)
        @Expect(registry.Find(fn, TypeSubst([(t, nested(fresh, 3))])).isNone())

        let collision = MonoCatalog()
        collision.Add(first)
        collision.Add(MonoItem(fn, second.subst, first.mangledName, sig, None))
        let aliases = ArenaMonoFunctions(arena, collision, fresh)
        aliases.Register(first, a)
        @Expect(aliases.Find(fn, second.subst).getOrThrow(), a)
    }
}
