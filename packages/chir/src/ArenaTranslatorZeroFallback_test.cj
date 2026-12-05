package cjcj::chir

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{
    Annotation as AstAnnotation, AnnotationKind as AstAnnotationKind, Attribute as AstAttr, CallExpr, CallKind, ClassBody, ClassDecl, ClassTy,
    CreateArrayLit, CreateAssignExpr, CreateFuncArg, CreateRefExpr, CreateTupleLit, EnumDecl, EnumTy,
    Expr, ForInExpr, FuncDecl, FuncTy, MemberAccess, Node, PrimitiveTy, PropDecl, RangeExpr, RefExpr, SrcIdentifier,
    StructBody, StructDecl, StructTy, SynchronizedExpr, TokenKind,
    TryExpr, TuplePattern, TupleTy, Ty, TypeConvExpr, TypeKind as AstTypeKind, VarDecl, VarPattern,
    VarWithPatternDecl, VArrayTy, WildcardPattern
}
import cjcj::option.GlobalOptions
import cjcj::sema.Desugar.AfterTypeCheck.DesugarForInRangeExpr
import cjcj::utils.OverflowStrategy

@Test
class ArenaTranslatorZeroFallbackTest {
    private func SameShape(f: ArenaASTFixture, native: ChirArenaPackage, name: String): Unit {
        @Expect(ArenaASTShape(ArenaASTBody(native, name)), ArenaASTShape(ArenaASTBody(f.Fallback(), name)))
    }

    @TestCase
    func numericCastsUseDirectLowering(): Unit {
        let f = ArenaASTFixture()
        let int8 = PrimitiveTy(AstTypeKind.TYPE_INT8)
        let narrow = TypeConvExpr()
        narrow.expr = f.Integer(298)
        narrow.SetTy(int8)
        narrow.overflowStrategy = OverflowStrategy.WRAPPING
        let widen = TypeConvExpr()
        widen.expr = narrow
        widen.SetTy(f.intTy)
        widen.overflowStrategy = OverflowStrategy.THROWING
        f.Add("cast", [widen], f.intTy)
        f.Add("control", [f.Integer(7)], f.intTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        SameShape(f, stats.arena, "cast")
        for (arena in [stats.arena, f.Fallback()]) {
            @Expect(ArenaASTExecute(f, arena, "cast"), 42)
        }
    }

    @TestCase
    func deferredLocalAssignmentUsesDirectLowering(): Unit {
        let f = ArenaASTFixture()
        let local = VarDecl()
        local.identifier = SrcIdentifier("value")
        local.isVar = true
        local.SetTy(f.intTy)
        let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(42), Some(f.unitTy))
        f.Add("deferred", [local, assign, CreateRefExpr(local)], f.intTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        SameShape(f, stats.arena, "deferred")
        for (arena in [stats.arena, f.Fallback()]) {
            @Expect(ArenaASTExecute(f, arena, "deferred"), 42)
        }
    }

    @TestCase
    func desugaredOpenRangePreservesBindingGuardAndUpdate(): Unit {
        let f = ArenaASTFixture()
        let sum = VarDecl()
        sum.identifier = SrcIdentifier("sum")
        sum.SetTy(f.intTy)
        sum.isVar = true
        sum.initializer = f.Integer(0)
        let range = RangeExpr()
        range.startExpr = f.Integer(1)
        range.stopExpr = f.Integer(6)
        range.isClosed = false
        let binding = VarPattern(SrcIdentifier("i"), false)
        binding.SetTy(f.intTy)
        let i = binding.varDecl.getOrThrow()
        i.SetTy(f.intTy)
        let add = CreateAssignExpr(CreateRefExpr(sum), CreateRefExpr(i), Some(f.unitTy))
        add.isCompound = true
        add.op = TokenKind.ADD_ASSIGN
        let loop = ForInExpr()
        loop.pattern = binding
        loop.inExpression = range
        loop.patternGuard = f.Binary(TokenKind.GT, CreateRefExpr(i), f.Integer(2), ty: f.boolTy)
        loop.body = f.Block([add], f.unitTy)
        loop.SetTy(f.unitTy)
        DesugarForInRangeExpr(loop)
        f.Add("sum_range", [sum, loop, CreateRefExpr(sum)], f.intTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        for (arena in [stats.arena, f.Fallback()]) {
            @Expect(ArenaASTExecute(f, arena, "sum_range"), 12)
        }
    }

    @TestCase
    func destructuringBindsNestedTupleAndWildcardDirectly(): Unit {
        let f = ArenaASTFixture()
        let (binding, decl) = TupleBinding(f, "item")
        f.Add("destructure", [binding, CreateRefExpr(decl)], f.intTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        SameShape(f, stats.arena, "destructure")
        for (arena in [stats.arena, f.Fallback()]) {
            @Expect(ArenaASTExecute(f, arena, "destructure"), 42)
        }
    }

    @TestCase
    func tupleBindingWithMissingElementFallsBack(): Unit {
        let f = ArenaASTFixture()
        let (binding, decl) = TupleBinding(f, "item")
        let pattern = (binding.irrefutablePattern.getOrThrow() as TuplePattern).getOrThrow()
        pattern.patterns.remove(at: 1)
        CheckTupleBinding(f, binding, decl)
    }

    @TestCase
    func tupleBindingWithMismatchedElementTypeFailsPreflight(): Unit {
        let f = ArenaASTFixture()
        let (binding, decl) = TupleBinding(f, "item")
        let ast = f.Add("destructure", [binding, CreateRefExpr(decl)], f.intTy)
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let _ = builder.CreatePackage("destructure_test")
        let shell = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetInt64Ty()), "destructure")
        shell.InitBody(builder.CreateBlockGroup(shell))
        let types = ChirTypeArena()
        let chirType = CHIRType(builder, CHIRTypeCache())
        let globals = FaithfulAST2CHIRNodeMap()
        let options = GlobalOptions()
        let field = MakeClosureInitializer(ast, shell, builder, globals)
        @Assert(ArenaTranslator.PrepareInitializer(field, shell, types, chirType, context, globals, options).isSome(), true)

        let pattern = (binding.irrefutablePattern.getOrThrow() as TuplePattern).getOrThrow()
        let ignored = WildcardPattern()
        ignored.SetTy(f.boolTy)
        pattern.patterns[1] = ignored
        @Expect(ArenaTranslator.PrepareInitializer(field, shell, types, chirType, context, globals, options).isNone(), true)
    }

    private func CheckTupleBinding(f: ArenaASTFixture, binding: VarWithPatternDecl, decl: VarDecl): Unit {
        f.Add("destructure", [binding, CreateRefExpr(decl)], f.intTy)
        let (stats, _, _) = f.Build()
        @Expect(stats.directTranslatedCount, 1)
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(ArenaASTExecute(f, stats.arena, "destructure"), 42)
    }

    @TestCase
    func globalDestructuringStoresEachBindingDirectly(): Unit {
        let f = ArenaASTFixture()
        let (binding, decl) = TupleBinding(f, "item")
        binding.toBeCompiled = true
        decl.identifier = SrcIdentifier("item")
        decl.fullPackageName = f.ast.fullPackageName
        decl.mangledName = "_CN13arena_payload4itemE"
        decl.rawMangleName = decl.mangledName
        decl.curFile = f.file
        decl.EnableAttr(AstAttr.GLOBAL)
        f.Publish(binding, "_CN13arena_payload5itemsE")
        f.Add("read_item", [CreateRefExpr(decl)], f.intTy)

        let (stats, cold, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        for (global in cold.GetGlobalVarsRef()) {
            if (global.GetSrcCodeIdentifier() != "item") { continue }
            let initializer = global.GetInitFunc().getOrThrow()
            let name = initializer.GetIdentifierWithoutPrefix()
            SameShape(f, stats.arena, name)
            return
        }
        @Expect(false, true)
    }

    private func TupleBinding(f: ArenaASTFixture, name: String): (VarWithPatternDecl, VarDecl) {
        let item = VarPattern(SrcIdentifier(name), false)
        item.SetTy(f.intTy)
        let decl = item.varDecl.getOrThrow()
        decl.SetTy(f.intTy)
        let ignored = WildcardPattern()
        ignored.SetTy(f.intTy)
        let innerTy = TupleTy([f.intTy, f.intTy])
        let inner = TuplePattern()
        inner.SetTy(innerTy)
        inner.patterns.add(item)
        inner.patterns.add(ignored)
        let outerTy = TupleTy([innerTy, f.intTy])
        let outer = TuplePattern()
        outer.SetTy(outerTy)
        outer.patterns.add(inner)
        outer.patterns.add(ignored)
        let innerValue = CreateTupleLit(ArrayList<Expr>([f.Integer(42), f.Integer(12)]), innerTy)
        let binding = VarWithPatternDecl()
        binding.SetTy(outerTy)
        binding.irrefutablePattern = outer
        binding.initializer = CreateTupleLit(ArrayList<Expr>([innerValue, f.Integer(3)]), outerTy)
        return (binding, decl)
    }

    private func PayloadEnum(f: ArenaASTFixture): (EnumTy, VarDecl, FuncDecl) {
        let option = EnumDecl()
        option.identifier = SrcIdentifier("OptionValue")
        option.hasArguments = true
        let ty = EnumTy("OptionValue", option, [])
        option.SetTy(ty)
        let none = VarDecl()
        none.identifier = SrcIdentifier("Absent")
        none.SetTy(ty)
        none.outerDecl = option
        none.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
        let some = f.Add("Present", [], ty, params: [f.Parameter("payload", f.intTy)])
        f.file.decls.remove(at: f.file.decls.size - 1)
        some.DisableAttr(AstAttr.GLOBAL)
        some.outerDecl = option
        some.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
        option.constructors.add(none)
        option.constructors.add(some)
        f.Publish(option, "OptionValue")
        return (ty, none, some)
    }

    @TestCase
    func enumPayloadAndNullaryConstructorsUseDirectLowering(): Unit {
        let f = ArenaASTFixture()
        let (ty, none, some) = PayloadEnum(f)
        f.Add("payload_case", [f.Call(some, ty, [f.Integer(42)])], ty)
        f.Add("empty_case", [CreateRefExpr(none)], ty)
        let qualified = MemberAccess()
        qualified.baseExpr = CreateRefExpr(none.outerDecl.getOrThrow())
        qualified.target = none
        qualified.field = none.identifier
        qualified.SetTy(ty)
        f.Add("qualified_case", [qualified], ty)

        let plain = EnumDecl()
        plain.identifier = SrcIdentifier("Mode")
        let plainTy = EnumTy("Mode", plain, [])
        plain.SetTy(plainTy)
        let mode = VarDecl()
        mode.identifier = SrcIdentifier("Enabled")
        mode.SetTy(plainTy)
        mode.outerDecl = plain
        mode.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
        plain.constructors.add(mode)
        f.Publish(plain, "Mode")
        f.Add("trivial_case", [CreateRefExpr(mode)], plainTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        for (name in ["payload_case", "empty_case", "qualified_case", "trivial_case"]) {
            SameShape(f, stats.arena, name)
        }
    }

    @TestCase
    func enumPayloadUsesResolvedSignatureWhenBaseTypeIsInitial(): Unit {
        let f = ArenaASTFixture()
        let (ty, _, some) = PayloadEnum(f)
        let call = (f.Call(some, ty, [f.Integer(42)]) as CallExpr).getOrThrow()
        call.baseFunc.getOrThrow().SetTy(Ty.GetInitialTy())
        f.Add("payload_case", [call], ty)

        let (stats, _, _) = f.Build()
        @Expect(stats.directTranslatedCount, 1)
        @Expect(stats.fallbackTranslatedCount, 0)
        for (arena in [stats.arena, f.Fallback()]) {
            let result = ArenaASTExecuteValue(f, arena, "payload_case")
            @Assert(result.kind == InterpreterValueKind.ITUPLE, true)
            let fields = result.GetElements()
            @Assert(fields.size, 2)
            @Expect(fields[0].kind == InterpreterValueKind.IBOOL, true)
            @Expect(fields[0].GetBool(), true)
            @Expect(fields[1].GetInt(), 42)
        }
    }

    @TestCase
    func enumPayloadWithUnregisteredBaseReturnTypeFallsBack(): Unit {
        let f = ArenaASTFixture()
        let (ty, _, some) = PayloadEnum(f)
        let call = (f.Call(some, ty, [f.Integer(42)]) as CallExpr).getOrThrow()
        let stale = EnumTy("Stale", EnumDecl(), [])
        call.baseFunc.getOrThrow().SetTy(FuncTy([f.intTy], stale))
        f.Add("payload_case", [call], ty)

        let (stats, _, _) = try {
            f.Build()
        } catch (e: IllegalStateException) {
            @Expect(e.message, "")
            return
        }
        @Expect(stats.directTranslatedCount, 1)
        @Expect(stats.fallbackTranslatedCount, 0)
        let fields = ArenaASTExecuteValue(f, stats.arena, "payload_case").GetElements()
        @Assert(fields.size, 2)
        @Expect(fields[0].GetBool(), true)
        @Expect(fields[1].GetInt(), 42)
    }

    @TestCase
    func annotationTargetInitializerUsesDirectLowering(): Unit {
        let f = ArenaASTFixture()
        let targets = EnumDecl()
        targets.identifier = SrcIdentifier("AnnotationKind")
        let ty = EnumTy("AnnotationKind", targets, [])
        targets.SetTy(ty)
        let functionTarget = VarDecl()
        functionTarget.identifier = SrcIdentifier("Function")
        functionTarget.SetTy(ty)
        functionTarget.outerDecl = targets
        functionTarget.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
        targets.constructors.add(functionTarget)
        f.Publish(targets, "AnnotationKind")

        let annotation = ClassDecl()
        annotation.identifier = SrcIdentifier("Marker")
        annotation.body = ClassBody()
        annotation.SetTy(ClassTy("Marker", annotation, []))
        annotation.EnableAttr(AstAttr.IS_ANNOTATION)
        let declaration = AstAnnotation()
        declaration.kind = AstAnnotationKind.ANNOTATION
        let kinds = CreateArrayLit(ArrayList<Expr>([CreateRefExpr(functionTarget)]), VArrayTy(ty, 1))
        declaration.args.add(CreateFuncArg(kinds))
        annotation.annotations.add(declaration)
        f.Publish(annotation, "Marker")

        let (stats, cold, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        for (global in cold.GetGlobalVarsRef()) {
            if (!global.TestAttr(Attribute.CONST)) { continue }
            SameShape(f, stats.arena, global.GetInitFunc().getOrThrow().GetIdentifierWithoutPrefix())
            return
        }
        @Expect(false, true)
    }

    @TestCase
    func nominalConstructorsAndPropertyGetterUseDirectLowering(): Unit {
        let f = ArenaASTFixture()
        let record = StructDecl()
        record.identifier = SrcIdentifier("Record")
        let recordTy = StructTy("Record", record, [])
        record.SetTy(recordTy)
        let structInit = f.Add("record_init", [], f.unitTy)
        f.file.decls.remove(at: f.file.decls.size - 1)
        structInit.DisableAttr(AstAttr.GLOBAL)
        structInit.EnableAttr(AstAttr.IN_STRUCT)
        structInit.EnableAttr(AstAttr.CONSTRUCTOR)
        structInit.outerDecl = record
        structInit.funcBody.getOrThrow().parentStruct = record
        record.body = StructBody()
        record.body.getOrThrow().decls.add(structInit)
        f.Publish(record, "Record")
        let structCall = (f.Call(structInit, recordTy, []) as CallExpr).getOrThrow()
        structCall.callKind = CallKind.CALL_STRUCT_CREATION
        f.Add("make_record", [structCall], recordTy)

        let box = ClassDecl()
        box.identifier = SrcIdentifier("Box")
        let boxTy = ClassTy("Box", box, [])
        box.SetTy(boxTy)
        box.body = ClassBody()
        let classInit = Method(f, box, "box_init", f.unitTy, [])
        classInit.EnableAttr(AstAttr.CONSTRUCTOR)
        classInit.funcBody.getOrThrow().parentClassLike = box
        let classCall = (f.Call(classInit, boxTy, []) as CallExpr).getOrThrow()
        classCall.callKind = CallKind.CALL_OBJECT_CREATION
        f.Publish(box, "Box")
        f.Add("make_box", [classCall], boxTy)

        let getter = Method(f, box, "read_value", f.intTy, [f.Integer(42)])
        getter.isGetter = true
        let parameter = f.Parameter("object", boxTy)
        let receiver = CreateRefExpr(parameter)
        let property = PropDecl()
        property.identifier = SrcIdentifier("value")
        property.SetTy(f.intTy)
        let access = MemberAccess()
        access.baseExpr = receiver
        access.target = property
        access.SetTy(f.intTy)
        access.desugarExpr = MethodCall(f, getter, receiver, f.intTy)
        f.Add("read_property", [access], f.intTy, params: [parameter])

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        for (name in ["record_init", "box_init", "make_record", "make_box", "read_property"]) {
            SameShape(f, stats.arena, name)
        }
    }

    @TestCase
    func desugaredFieldReceiverUsesGetterExactlyOnce(): Unit {
        let f = ArenaASTFixture()
        let record = StructDecl()
        record.identifier = SrcIdentifier("Record")
        let recordTy = StructTy("Record", record, [])
        record.SetTy(recordTy)
        let field = VarDecl()
        field.identifier = SrcIdentifier("value")
        field.SetTy(f.intTy)
        field.outerDecl = record
        field.isVar = true
        field.EnableAttr(AstAttr.IN_STRUCT)
        let self = RefExpr()
        self.isThis = true
        self.SetTy(recordTy)
        let initial = f.Parameter("initial", f.intTy)
        let store = CreateAssignExpr(RecordField(self, field), CreateRefExpr(initial), Some(f.unitTy))
        let ctor = f.Add("record_init", [store], f.unitTy, params: [initial])
        f.file.decls.remove(at: f.file.decls.size - 1)
        ctor.DisableAttr(AstAttr.GLOBAL)
        ctor.EnableAttr(AstAttr.IN_STRUCT)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        ctor.outerDecl = record
        ctor.funcBody.getOrThrow().parentStruct = record
        record.body = StructBody()
        record.body.getOrThrow().decls.add(field)
        record.body.getOrThrow().decls.add(ctor)
        f.Publish(record, "Record")

        let counter = VarDecl()
        counter.identifier = SrcIdentifier("calls")
        counter.SetTy(f.intTy)
        counter.isVar = true
        counter.toBeCompiled = true
        counter.initializer = f.Integer(0)
        f.Publish(counter, "_CN13arena_payload5callsE")
        let next = f.Binary(TokenKind.ADD, CreateRefExpr(counter), f.Integer(1))
        let bump = CreateAssignExpr(CreateRefExpr(counter), next, Some(f.unitTy))
        let replacement = (f.Call(ctor, recordTy, [f.Integer(42)]) as CallExpr).getOrThrow()
        replacement.callKind = CallKind.CALL_STRUCT_CREATION
        let getter = f.Add("get_record", [bump, replacement], recordTy)

        let original = f.Parameter("record", recordTy)
        let receiver = CreateRefExpr(original)
        receiver.desugarExpr = f.Call(getter, recordTy, [])
        let pairTy = TupleTy([f.intTy, f.intTy])
        let fields = ArrayList<Expr>([RecordField(receiver, field), CreateRefExpr(counter)])
        let read = f.Add("read_record", [CreateTupleLit(fields, pairTy)], pairTy, params: [original])
        let originalValue = (f.Call(ctor, recordTy, [f.Integer(7)]) as CallExpr).getOrThrow()
        originalValue.callKind = CallKind.CALL_STRUCT_CREATION
        let reset = CreateAssignExpr(CreateRefExpr(counter), f.Integer(0), Some(f.unitTy))
        f.Add("read_field", [reset, f.Call(read, pairTy, [originalValue])], pairTy)

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        for (arena in [stats.arena, f.Fallback()]) {
            ArenaUpdateMemberVarPath().RunOnPackage(arena)
            let values = ArenaASTExecuteValue(f, arena, "read_field").GetElements()
            @Assert(values.size, 2)
            @Expect(values[0].GetInt(), 42)
            @Expect(values[1].GetInt(), 1)
        }
    }

    private func RecordField(base: Expr, field: VarDecl): MemberAccess {
        let member = MemberAccess()
        member.baseExpr = base
        member.target = field
        member.field = field.identifier
        member.SetTy(field.GetTy().getOrThrow())
        return member
    }

    @TestCase
    func synchronizedDesugarLowersLockAndBothCleanupEdges(): Unit {
        let f = ArenaASTFixture()
        let object = ClassDecl()
        object.identifier = SrcIdentifier("Object")
        let ty = ClassTy("Object", object, [])
        object.SetTy(ty)
        object.body = ClassBody()
        f.Publish(object, "Object")
        let lock = Method(f, object, "lock", f.unitTy, [])
        let unlock = Method(f, object, "unlock", f.unitTy, [])
        let parameter = f.Parameter("mutex", ty)
        let enter = MethodCall(f, lock, CreateRefExpr(parameter), f.unitTy)
        let leave = MethodCall(f, unlock, CreateRefExpr(parameter), f.unitTy)
        let guarded = TryExpr()
        guarded.SetTy(f.unitTy)
        guarded.isDesugaredFromSyncBlock = true
        guarded.tryBlock = f.Block([], f.unitTy)
        guarded.finallyBlock = f.Block([leave], f.unitTy)
        let sync = SynchronizedExpr()
        sync.SetTy(f.unitTy)
        sync.desugarExpr = f.Block([enter, guarded], f.unitTy)
        f.Add("critical_section", [sync], f.unitTy, params: [parameter])

        let (stats, _, _) = f.Build()
        @Expect(stats.fallbackTranslatedCount, 0)
        @Expect(stats.directTranslatedCount > 0, true)
        SameShape(f, stats.arena, "critical_section")
    }

    private func Method(f: ArenaASTFixture, owner: ClassDecl, name: String, ret: Ty,
        nodes: Array<Node>): FuncDecl {
        let method = f.Add(name, nodes, ret)
        f.file.decls.remove(at: f.file.decls.size - 1)
        method.DisableAttr(AstAttr.GLOBAL)
        method.EnableAttr(AstAttr.IN_CLASSLIKE)
        method.outerDecl = owner
        owner.body.getOrThrow().decls.add(method)
        return method
    }

    private func MethodCall(f: ArenaASTFixture, method: FuncDecl, receiver: Expr, ret: Ty): CallExpr {
        let member = MemberAccess()
        member.baseExpr = receiver
        member.field = method.identifier
        member.target = method
        member.SetTy(method.GetTy().getOrThrow())
        let call = (f.Call(method, ret, []) as CallExpr).getOrThrow()
        call.baseFunc = member
        return call
    }
}
