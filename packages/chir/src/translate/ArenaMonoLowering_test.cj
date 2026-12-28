package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ArrayExpr, TokenKind, Attribute as AstAttr, ClassBody, ClassDecl, ClassTy, CreateFuncArg,
    CreateRefExpr, FuncDecl, FuncTy, MonoCatalog, MonoItem, Package as AstPackage, SrcIdentifier, Ty, TypeSubst, VarDecl}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import cjcj::sema.TypeManager

@Test
class ArenaMonoLoweringTest {
    @TestCase
    func indexedReceiverMissContinuesToInheritedWrapper(): Unit {
        let f = TranslationFixture("receiver_lookup")
        let types = f.types
        let parent = f.Nominal(CustomDefKind.TYPE_CLASS, "Parent")
        let child = f.Nominal(CustomDefKind.TYPE_CLASS, "Child")
        let parentTy = types.ReadDefinition(parent).typeId
        var def = types.ReadDefinition(child)
        def.superClass = parentTy
        types.SetDefinition(child, def)
        let childTy = def.typeId
        let sig = types.GetFuncTy([types.GetInt64Ty()], types.GetUnitTy())
        let raw = f.Declare("raw", sig, source: "apply")
        let wrapper = f.Declare("wrapper", sig, source: "wrapped", owner: parent, attrs: ArenaAttr(Attribute.STATIC))
        var extra = WireDeclExtra()
        extra.annotations = f.pkg.wireMetadata.annotations.Append(
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(raw))])
        f.pkg.wireMetadata.funcs[wrapper] = extra
        // The child has the same source name, but only as an instance method.
        f.Reader(child, "instance", "apply")
        let decl = FuncDecl()
        decl.outerDecl = ClassDecl()
        decl.EnableAttr(AstAttr.STATIC)
        let host = f.Declare("host", types.GetFuncTy([], types.GetUnitTy()))
        let (trans, _, _) = TestInitializerTranslator(f.pkg, ArenaCHIRType(types), FaithfulAST2CHIRNodeMap(), host)
        let lookup = { name: String =>
            decl.identifier = SrcIdentifier(name)
            trans.GetExactParentType(childTy, decl, sig, ArrayList<ChirTypeId>(), false)
        }
        f.pkg.WithMethodIndex({ =>
            @Expect(lookup("apply"), Some(parentTy))
            @Expect(lookup("wrapped").isNone())
        })
        // Initializers outside the frozen phase must see newly added declarations.
        f.Declare("late", sig, source: "apply", owner: child, attrs: ArenaAttr(Attribute.STATIC))
        @Expect(lookup("apply"), Some(childTy))
    }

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

    private func ImportedClass(pkg: String, name: String, field!: Option<Ty> = None): ClassDecl {
        let decl = ClassDecl()
        decl.identifier = SrcIdentifier(name)
        decl.body = ClassBody()
        decl.fullPackageName = pkg
        if (let Some(ty) <- field) {
            let member = VarDecl()
            member.fullPackageName = pkg
            member.SetTy(ty)
            decl.GetMemberDecls().add(member)
        }
        return decl
    }

    // Lower specializations of one pkgB template in a package that imports only pkgB.
    private func LowerImported(m: MonoFixture, cases: Array<(String, Ty)>, isConst!: Bool = false,
        owner!: Option<MonoItem> = None): HashMap<String, FuncSlot> {
        let fn = m.f.Add("constant", [m.f.Integer(7)], m.f.intTy)
        let t = m.Formal("T")
        m.GenericDecl(fn, [t])
        fn.fullPackageName = "pkgB"
        fn.isConst = isConst
        fn.EnableAttr(AstAttr.IMPORTED)
        m.f.ast.files[0].decls.clear()
        let catalog = MonoCatalog()
        for ((name, ty) in cases) {
            catalog.Add(MonoItem(fn, TypeSubst([(t, ty)]), name, fn.GetTy().getOrThrow(), owner))
        }
        m.f.ast.monoCatalog = catalog
        let lower = ArenaAST2CHIR(m.f.sources, opts: m.opts, chirWFC: true,
            directImportedPkgs: ArrayList<AstPackage>([AstPackage("pkgB")]))
        let types = lower.BuildArenaPackage(m.f.ast).typeArena
        let lowered = HashMap<String, FuncSlot>()
        for (i in 0..types.FunctionCount()) {
            let fn = types.ReadFunction(i)
            lowered[types.ReadString(fn.name)] = fn
        }
        return lowered
    }

    @TestCase
    func importedSpecializationsRequireAvailableTypes(): Unit {
        let m = MonoFixture()
        let current = m.f.ast.fullPackageName
        let hidden = ClassTy("Item", ImportedClass("pkgC", "Item"), [])
        let visible = ClassTy("Item", ImportedClass("pkgB", "Item"), [])
        let local = ClassTy("Local", ImportedClass(current, "Local"), [])
        let box = ImportedClass("pkgB", "Box")
        let node = ImportedClass("pkgB", "Node")
        let recursive = ClassTy("Node", node, [m.f.intTy])
        let link = VarDecl()
        link.SetTy(recursive)
        node.GetMemberDecls().add(link)

        let rejected: Array<(String, Ty)> = [
            ("item", hidden),
            ("box_item", ClassTy("Box", box, [hidden])),
            ("nested_item", ClassTy("Box", box, [ClassTy("Box", box, [hidden])])),
            ("tuple_item", m.tm.GetTupleTy([m.f.intTy, hidden])),
            ("varray_item", m.tm.GetVArrayTy(hidden, 2)),
            ("param_item", FuncTy([hidden], m.f.intTy)),
            ("return_item", FuncTy([], hidden)),
            ("field_item", ClassTy("Carrier", ImportedClass("pkgB", "Carrier", field: hidden), [m.f.intTy]))
        ]
        let accepted: Array<(String, Ty)> = [
            ("int", m.f.intTy),
            ("visible", visible),
            ("box_visible", ClassTy("Box", box, [visible])),
            ("local", local),
            ("box_local", ClassTy("Box", box, [local])),
            ("local_with_hidden_field", ClassTy("Own", ImportedClass(current, "Own", field: hidden), [m.f.intTy])),
            ("recursive", recursive)
        ]
        let lowered = LowerImported(m, rejected.concat(accepted))
        let leaked = ArrayList<String>()
        for ((name, _) in rejected where lowered.contains(GLOBAL_VALUE_PREFIX + name)) { leaked.add(name) }
        let missing = ArrayList<String>()
        for ((name, _) in accepted where !lowered.contains(GLOBAL_VALUE_PREFIX + name)) { missing.add(name) }
        @Expect(String.join(leaked.toArray(), delimiter: ","), "")
        @Expect(String.join(missing.toArray(), delimiter: ","), "")
    }

    @TestCase
    func importedConstSpecializationWithHiddenTypeIsEvaluationOnly(): Unit {
        let m = MonoFixture()
        let hidden = ClassTy("Item", ImportedClass("pkgC", "Item"), [])
        let lowered = LowerImported(m, [("hidden", hidden), ("visible", m.f.intTy)], isConst: true)
        let imported = { name: String =>
            let fn = lowered[GLOBAL_VALUE_PREFIX + name]
            ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.IMPORTED)
        }
        @Expect(imported("hidden"))
        @Expect(!imported("visible"))
    }

    @TestCase
    func importedMemberSpecializationChecksOwner(): Unit {
        let m = MonoFixture()
        let owner = ImportedClass("pkgB", "Box")
        let t = m.Formal("O")
        m.GenericDecl(owner, [t])
        let hidden = ClassTy("Item", ImportedClass("pkgC", "Item"), [])
        let host = MonoItem(owner, TypeSubst([(t, hidden)]), "host", ClassTy("Box", owner, [hidden]), None)
        let lowered = LowerImported(m, [("member", m.f.intTy)], owner: host)
        @Expect(!lowered.contains(GLOBAL_VALUE_PREFIX + "member"))
    }
}
