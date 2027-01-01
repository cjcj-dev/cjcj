package cjcj::sema.TypeCheckExpr

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine}
import cjcj::option.EnvironmentType
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*
import cjcj::sema.Desugar.AfterTypeCheck.{CreateRuntimePreparedTypePattern, DesugarIntrinsicCallExpr}
import cjcj::sema.Interop.{ExperimentalEnabled, TargetSupported, SetExperimentalEnabled, SetTargetSupported,
    IsGatedArkTSDecl, arktsSupportRefs}
import cjcj::sema.NativeFFI.{BeginInteropTypeCheck, PrepareInteropDeclarations}

@Test
class ArkTSSemaHooksTest {
    @TestCase
    func interopPassSharesGatesAndClearsPreviousBindings(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        let pkg = Package("sample")
        let file = File()
        pkg.files.add(file)
        let owner = ClassDecl()
        let annotation = Annotation()
        annotation.kind = Anno.ARKTS
        owner.annotations.add(annotation)
        file.decls.add(owner)
        let member = FuncDecl()
        member.outerDecl = owner
        let options = OptionGlobalOptions()
        options.enableArktsInterop = true
        try {
            for ((enabled, env, expected) in [
                (false, EnvironmentType.OHOS, DiagKindRefactor.sema_arkts_requires_experimental),
                (true, EnvironmentType.GNU, DiagKindRefactor.sema_arkts_requires_ohos_target)
            ]) {
                options.experimentalMode = enabled
                options.target.env = env
                arktsSupportRefs[RefType()] = owner
                BeginInteropTypeCheck(options)
                @Expect(arktsSupportRefs.isEmpty())
                @Expect(IsGatedArkTSDecl(member))
                let diag = DiagnosticEngine()
                let _ = diag.DisableDiagnose()
                PrepareInteropDeclarations(pkg, diag)
                @Assert(diag.GetStoredDiags().size, 1)
                @Expect(diag.GetStoredDiags()[0].rKind == expected)
            }
            options.experimentalMode = true
            options.target.env = EnvironmentType.OHOS
            BeginInteropTypeCheck(options)
            @Expect(!IsGatedArkTSDecl(member))
            let diag = DiagnosticEngine()
            let _ = diag.DisableDiagnose()
            PrepareInteropDeclarations(pkg, diag)
            @Expect(diag.GetStoredDiags().isEmpty())
        } finally {
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }

    @TestCase
    func externPayloadAccessBindsField(): Unit {
        let tm = TypeManager()
        let payload = VarDecl()
        payload.identifier = SrcIdentifier("payload")
        let valueTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        payload.SetTy(valueTy)
        let carrier = StructDecl()
        let body = StructBody()
        body.decls.add(payload)
        carrier.body = body
        let receiver = RefExpr()
        receiver.SetTy(tm.GetStructTy(carrier, [valueTy]))
        let value = RefExpr()
        value.SetTy(valueTy)
        for (name in ["getExtern", "setExtern"]) {
            let fd = FuncDecl()
            fd.identifier = SrcIdentifier(name)
            let generic = FuncDecl()
            generic.fullPackageName = "std.core"
            fd.genericDecl = generic
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(receiver))
            let setter = name == "setExtern"
            if (setter) { args.add(CreateFuncArg(value)) }
            let ty = if (setter) { TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT) } else { valueTy }
            let call = CreateCallExpr(CreateRefExpr(fd), args, fd, ty, CallKind.CALL_INTRINSIC_FUNCTION)
            generic.fullPackageName = "user"
            DesugarIntrinsicCallExpr(call)
            @Expect(call.desugarExpr.isNone())
            generic.fullPackageName = "std.core"
            DesugarIntrinsicCallExpr(call)
            @Assert(call.desugarExpr.isSome())
            let lowered = call.desugarExpr ?? throw IllegalStateException("Expected a lowered intrinsic")
            let access = if (setter) {
                let assignment = (lowered as AssignExpr) ?? throw IllegalStateException("Expected a setter assignment")
                @Expect(refEq(assignment.rightExpr.getOrThrow(), value))
                @Expect(assignment.GetTy() == ty)
                assignment.leftValue ?? throw IllegalStateException("Expected a setter target")
            } else {
                lowered
            }
            let field = (access as MemberAccess) ?? throw IllegalStateException("Expected payload field access")
            @Expect(refEq(field.baseExpr.getOrThrow(), receiver) && refEq(field.target.getOrThrow(), payload))
            @Expect(field.GetTy() == valueTy)
            @Expect(field.TestAttr(Attribute.LEFT_VALUE) == setter)
        }
    }

    @TestCase
    func rootIsStaticOnlyAcrossCachedTupleQueries(): Unit {
        let tm = TypeManager()
        let foreignClass = ClassDecl()
        foreignClass.EnableAttr(Attribute.ARKTS)
        let leaf = tm.GetClassTy(foreignClass, [])
        let decl = InterfaceDecl()
        decl.identifier = SrcIdentifier("ArkTSType")
        decl.fullPackageName = "std.interop.arkts"
        let root = tm.GetInterfaceTy(decl, [])
        let carrier = StructDecl()
        carrier.identifier = SrcIdentifier("Extern")
        carrier.fullPackageName = "std.core"
        let boxed = tm.GetStructTy(carrier, [leaf])
        @Expect(tm.IsSubtype(boxed, root))
        @Expect(!tm.IsSubtype(boxed, root, implicitBoxed: false))
        @Expect(!tm.IsSubtype(tm.GetStructTy(carrier, [TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)]), root))
        let tupleLeaf = tm.GetTupleTy([leaf])
        let tupleRoot = tm.GetTupleTy([root])
        let selector = RefExpr()
        selector.SetTy(tupleLeaf)
        let written = RefType()
        written.SetTy(tupleRoot)
        for (_ in 0..2) {
            @Expect(tm.IsSubtype(tupleLeaf, tupleRoot))
            let pattern = CreateRuntimePreparedTypePattern(tm, WildcardPattern(), written, selector)
            @Expect(!pattern.matchBeforeRuntime)
        }
        let impostor = InterfaceDecl()
        impostor.identifier = decl.identifier
        impostor.fullPackageName = "user"
        @Expect(!tm.IsSubtype(leaf, tm.GetInterfaceTy(impostor, [])))
    }

    @TestCase
    func preparedClassMembersKeepOrdinaryLinkage(): Unit {
        for (prepared in [false, true]) {
            let owner = ClassDecl()
            owner.EnableAttr(Attribute.FOREIGN)
            if (prepared) { owner.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER) }
            let member = VarDecl()
            let body = ClassBody()
            body.decls.add(member)
            owner.body = body
            let _ = CheckDeclAttributesForDecl(owner, DiagnosticEngine())
            @Expect(member.TestAttr(Attribute.FOREIGN) == !prepared)
        }
    }

    @TestCase
    func writeOnlyReadReportsThroughUsageCheck(): Unit {
        let experimental = ExperimentalEnabled()
        let supported = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            let owner = ClassDecl()
            owner.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
            let property = PropDecl()
            property.EnableAttr(Attribute.ARKTS_WRITE_ONLY_PROP)
            property.outerDecl = owner
            let usage = RefExpr()
            usage.ref.target = property
            let diag = DiagnosticEngine()
            let _ = diag.DisableDiagnose()
            TypeCheckReferenceCheckUsageOfDeprecated(diag, TypeManager(), usage)
            @Assert(diag.GetStoredDiags().size, 1)
            @Expect(diag.GetStoredDiags()[0].rKind == DiagKindRefactor.sema_arkts_write_only_read)
            usage.EnableAttr(Attribute.LEFT_VALUE)
            TypeCheckReferenceCheckUsageOfDeprecated(diag, TypeManager(), usage)
            @Expect(diag.GetStoredDiags().size, 1)
        } finally {
            SetExperimentalEnabled(experimental)
            SetTargetSupported(supported)
        }
    }

    @TestCase
    func extendingArkTSDeclIsRejectedOnce(): Unit {
        let tm = TypeManager()
        let target = ClassDecl()
        target.EnableAttr(Attribute.ARKTS)
        let written = RefType()
        written.SetTy(tm.GetClassTy(target, []))
        let ed = ExtendDecl()
        ed.extendedType = written
        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        for (_ in 0..2) { let _ = PreCheckExtend(diag, tm, ASTContext(Package()), ed) }
        @Expect(ed.TestAttr(Attribute.IS_BROKEN))
        @Assert(diag.GetStoredDiags().size, 1)
        @Expect(diag.GetStoredDiags()[0].rKind == DiagKindRefactor.sema_arkts_decl_cannot_be_extended)
    }

    @TestCase
    func hasThisReportsAndPreservesSignature(): Unit {
        let ci = CompilerInstance()
        let diag = DiagnosticEngine()
        let _ = diag.DisableDiagnose()
        ci.diag = diag
        let checker = TypeChecker(ci)
        let fd = FuncDecl()
        fd.EnableAttr(Attribute.ARKTS_HAS_THIS)
        let body = FuncBody()
        body.paramLists.add(FuncParamList())
        let result = PrimitiveType()
        result.kind = TypeKind.TYPE_UNIT
        result.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        body.retType = result
        fd.funcBody = body
        body.funcDecl = fd
        let _ = checker.SynthesizeNode(ASTContext(Package()), body)
        @Assert(diag.GetStoredDiags().size, 1)
        @Expect(diag.GetStoredDiags()[0].rKind == DiagKindRefactor.sema_arkts_has_this_not_supported)
        @Expect(fd.GetTy().getOrThrow() is FuncTy)
    }
}
