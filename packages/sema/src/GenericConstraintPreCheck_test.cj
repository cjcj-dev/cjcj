package cjcj::sema

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{
    DiagHandlerKind, DiagKindRefactor, Diagnostic, DiagnosticEngine, DiagnosticHandler, SourceManager
}
import cjcj::parse.Parser

private class GenericConstraintDiagRecorder <: DiagnosticHandler {
    public let records = ArrayList<(DiagKindRefactor, String)>()

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        records.add((diagnostic.rKind, diagnostic.errorMessage))
        diag.IncreaseErrorCount(diagnostic.diagCategory)
    }
}

private func RunPreCheckAssumptions(source: String): (Package, GenericConstraintDiagRecorder) {
    let sm = SourceManager()
    let fileId = sm.AddSource("generic_constraint_test.cj", source)
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sm)
    let recorder = GenericConstraintDiagRecorder(diag)
    diag.RegisterHandler(recorder)

    let parser = Parser(fileId, source, diag, sm)
    let file = parser.ParseTopLevel()
    let pkg = Package()
    pkg.fullPackageName = "test_generic_constraints"
    pkg.files.add(file)
    file.curPackage = pkg

    let ctx = ASTContext(pkg)
    let collector = Collector()
    collector.BuildSymbolTable(ctx, pkg, Some(diag))
    let tm = TypeManager()
    let _ = PreCheckPackage(ctx, pkg, typeManager: tm, diag: Some(diag))
    let impl = TypeCheckerImpl(typeManager: tm, diag: diag)
    impl.CollectAndCheckAssumption(ctx)
    return (pkg, recorder)
}

@Test
public class GenericConstraintPreCheckTest {
    @TestCase
    func writtenAndResolvedArgumentsCheckTheSameBounds(): Unit {
        let tm = TypeManager()
        let checker = TypeCheckerImpl(typeManager: tm)
        let param = GenericParamDecl()
        let parameterTy = tm.GetGenericsTy(param)
        param.SetTy(parameterTy)
        let generic = Generic()
        generic.typeParameters.add(param)
        let decl = StructDecl()
        decl.generic = generic
        decl.SetTy(tm.GetStructTy(decl, [parameterTy]))
        let site = RefType("Box")
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let written = RefType("Int64")
        written.SetTy(integer)
        let syntax = ArrayList<Type>([written])
        let resolved = ArrayList<Ty>([integer])
        @Expect(checker.CheckGenericDeclInstantiation(decl, syntax, site))
        @Expect(checker.CheckGenericDeclInstantiation(decl, resolved, site))

        let constraint = GenericConstraint()
        let refType = RefType("T")
        refType.SetTy(parameterTy)
        constraint.refType = refType
        let bound = RefType()
        constraint.upperBounds.add(bound)
        generic.genericConstraints.add(constraint)
        for ((ty, expected) in [(integer, true), (TypeManager.GetBoolTy(), false)]) {
            bound.SetTy(ty)
            @Expect(checker.CheckGenericDeclInstantiation(decl, syntax, site), expected)
            @Expect(checker.CheckGenericDeclInstantiation(decl, resolved, site), expected)
        }
    }

    @TestCase
    func acceptsAnyVisibleImplementingInterface(): Unit {
        let tm = TypeManager()
        let file = File()
        file.curPackage = Package("client")
        let member = FuncDecl()
        member.identifier = SrcIdentifier("run")
        let ext = ExtendDecl()
        ext.fullPackageName = "extension"
        member.outerDecl = ext
        for (name in ["hidden", "client"]) {
            let iface = InterfaceDecl()
            iface.identifier = SrcIdentifier(name)
            iface.fullPackageName = name
            let body = InterfaceBody()
            let method = FuncDecl()
            method.identifier = member.identifier
            method.outerDecl = iface
            body.decls.add(method)
            iface.body = body
            let inherited = RefType(name)
            inherited.ref.target = iface
            inherited.SetTy(InterfaceTy(name, iface, []))
            ext.inheritedTypes.add(inherited)
        }
        @Expect(AccessIsExtendMemberImported(tm, ext, file, member))
        let hidden = ext.inheritedTypes[0]
        let visible = ext.inheritedTypes[1]
        ext.inheritedTypes.clear()
        ext.inheritedTypes.add(visible)
        ext.inheritedTypes.add(hidden)
        @Expect(AccessIsExtendMemberImported(tm, ext, file, member))
        ext.inheritedTypes.clear()
        ext.inheritedTypes.add(hidden)
        @Expect(!AccessIsExtendMemberImported(tm, ext, file, member))
    }

    @TestCase
    public func directCyclesAreDiagnosedButRecursiveInterfacesAreLegal(): Unit {
        for ((source, expected) in [
            ("class C<T> where T <: T {}", 1),
            ("class C<T, U> where T <: U, U <: T {}", 1),
            ("interface I<T> {}\nclass C<T> where T <: I<T> {}", 0)
        ]) {
            let (_, recorder) = RunPreCheckAssumptions(source)
            var cycles = 0
            for ((kind, _) in recorder.records) {
                if (kind == DiagKindRefactor.sema_generic_param_directly_recursive) { cycles++ }
            }
            @Expect(cycles, expected)
        }
    }

    @TestCase
    public func syntheticConstrainedArgumentDoesNotBlameEqualWrittenArgument(): Unit {
        let tm = TypeManager()
        let params = ArrayList<Ty>([tm.GetGenericsTy(GenericParamDecl()), tm.GetGenericsTy(GenericParamDecl())])
        let site = RefType("Box")
        let args = ArrayList<Type>([RefType("Bool"), RefType("Bool")])
        for (arg in args) { arg.SetTy(TypeManager.GetBoolTy()) }
        @Expect(refEq(getGenericConstraintDiagNode(site, args, params, params[1]), args[1]))
        args[1].EnableAttr(Attribute.COMPILER_ADD)
        @Expect(refEq(getGenericConstraintDiagNode(site, args, params, params[1]), site))
        @Expect(refEq(getGenericConstraintDiagNode(site, args, params, params[0]), args[0]))
    }

    @TestCase
    public func extendWithWhereConstraintHasPopulatedSyntheticIdentifierAndNoSpuriousError(): Unit {
        let source = """
interface A {}
class R<T> {}
extend<T> R<T> <: A where T <: A {}
"""
        let (pkg, recorder) = RunPreCheckAssumptions(source)
        let undefErrors = ArrayList<String>()
        for ((kind, msg) in recorder.records) {
            if (kind == DiagKindRefactor.sema_generics_type_variable_not_defined) {
                undefErrors.add(msg)
            }
        }
        @Expect(undefErrors.size, 0)

        var sawSynthetic = false
        for (decl in pkg.files[0].decls) {
            if (let Some(ed) <- (decl as ExtendDecl)) {
                let generic = ed.generic.getOrThrow()
                for (gc in generic.genericConstraints) {
                    if (gc.isImplicitlyIntroduced) {
                        sawSynthetic = true
                        let sub = gc.refType.getOrThrow()
                        @Expect(sub.ref.identifier.Val(), "T")
                    }
                }
            }
        }
        @Expect(sawSynthetic, true)
    }

    @TestCase
    public func extendOfConstrainedClassInheritsUpperBoundWithMatchingParamName(): Unit {
        let source = """
interface A {}
class C<T> where T <: A {}
extend<U> C<U> {}
"""
        let (pkg, recorder) = RunPreCheckAssumptions(source)
        let undefErrors = ArrayList<String>()
        for ((kind, msg) in recorder.records) {
            if (kind == DiagKindRefactor.sema_generics_type_variable_not_defined) {
                undefErrors.add(msg)
            }
        }
        @Expect(undefErrors.size, 0)

        var sawSynthetic = false
        for (decl in pkg.files[0].decls) {
            if (let Some(ed) <- (decl as ExtendDecl)) {
                let generic = ed.generic.getOrThrow()
                for (gc in generic.genericConstraints) {
                    if (gc.isImplicitlyIntroduced) {
                        sawSynthetic = true
                        let sub = gc.refType.getOrThrow()
                        @Expect(sub.ref.identifier.Val(), "U")
                    }
                }
            }
        }
        @Expect(sawSynthetic, true)
    }

    @TestCase
    public func extendWithUndefinedWhereTypeVariableStillReportsError(): Unit {
        let source = """
interface A {}
class R<T> {}
extend<T> R<T> <: A where U <: A {}
"""
        let (_, recorder) = RunPreCheckAssumptions(source)
        var undefCount: Int64 = 0
        var sawU = false
        for ((kind, msg) in recorder.records) {
            if (kind == DiagKindRefactor.sema_generics_type_variable_not_defined) {
                undefCount++
                if (msg.contains("'U'")) {
                    sawU = true
                }
            }
        }
        @Expect(undefCount >= 1, true)
        @Expect(sawU, true)
    }
}
