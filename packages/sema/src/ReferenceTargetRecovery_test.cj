package cjcj::sema

import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine, SourceManager}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ReferenceTargetRecoveryTest {
    @TestCase
    func macroScopeUsesOriginalBodyUntilDesugared(): Unit {
        let ctx = ASTContext(Package())
        let decl = MacroDecl()
        let gate = Symbol()
        gate.node = decl
        gate.scopeName = "a_b"
        ctx.invertedIndex.Index(gate, withTrie: false)
        let scope = GetChildScopeName(gate.scopeName)
        let body = FuncBody()
        decl.funcBody = body
        @Expect(refEq(GetCurFuncBody(ctx, scope).getOrThrow(), body))
        let lowered = FuncDecl()
        let replacement = FuncBody()
        lowered.funcBody = replacement
        decl.desugarDecl = lowered
        @Expect(refEq(GetCurFuncBody(ctx, scope).getOrThrow(), replacement))
    }

    @TestCase
    func patternKeepsValueConstructorOutOfFunctionTargets(): Unit {
        let access = MemberAccess()
        access.isPattern = true
        let value = VarDecl()
        value.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        access.target = value
        let fn = FuncDecl()
        AddFuncTargetsForMemberAccess(access, ArrayList<Decl>([value, fn, fn]))
        @Expect(refEq(access.target.getOrThrow(), value))
        @Assert(access.targets.size, 2)
        @Expect(refEq(access.targets[0].getOrThrow(), fn))
    }

    @TestCase
    func nullablePatternCandidatesSkipMissingAndNonFunctions(): Unit {
        let access = MemberAccess()
        access.isPattern = true
        let fn = FuncDecl()
        let candidates = ArrayList<Option<Decl>>([None, Some(VarDecl()), Some(fn)])
        AddFuncTargetsForMemberAccess(access, candidates)
        @Assert(access.targets.size, 1)
        @Expect(refEq(access.targets[0].getOrThrow(), fn))
    }

    @TestCase
    func uniquePatternTargetsKeepOnlyDistinctFunctions(): Unit {
        let access = MemberAccess()
        access.isPattern = true
        let fn = FuncDecl()
        TypeCheckReferenceAddFuncTargetsForMemberAccess(access, ArrayList<Decl>([VarDecl(), fn, fn]))
        @Assert(access.targets.size, 1)
        @Expect(refEq(access.targets[0].getOrThrow(), fn))
    }

    @TestCase
    func generatedTypeArgumentSkipsMissingCandidate(): Unit {
        let ref = RefExpr()
        let arg = RefType()
        arg.EnableAttr(Attribute.COMPILER_ADD)
        ref.typeArguments.add(arg)
        let decl = StructDecl()
        let generic = Generic()
        generic.typeParameters.add(GenericParamDecl())
        decl.generic = generic
        let candidates = ArrayList<Option<Decl>>([None, Some(decl)])
        @Expect(TypeCheckReferenceIsRefTypeArgSizeValid(DiagnosticEngine(), ref, candidates))
        @Assert(candidates.size, 1)
        @Expect(refEq(candidates[0].getOrThrow(), decl))
    }

    @TestCase
    func absentReferenceCandidateReportsUndeclaredIdentifier(): Unit {
        let sm = SourceManager()
        let id = sm.AddSource("reference.cj", "missing\n")
        let ref = CreateRefExpr("missing")
        ref.begin = Position(id, 1, 1)
        ref.end = Position(id, 1, 8)
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let recorder = BuiltinDiagRecorder(diag)
        diag.RegisterHandler(recorder)
        let candidates = ArrayList<Option<Decl>>([None])
        @Expect(!FilterAndCheckTargetsOfRef(diag, TypeManager(), ASTContext(Package()), ref, candidates,
            BuiltinStubImportManager(diag)))
        @Expect(candidates.isEmpty())
        @Assert(recorder.kinds.size, 1)
        @Expect(recorder.kinds[0] == DiagKindRefactor.sema_undeclared_identifier)
    }

    @TestCase
    func genericEnumReceiverDoesNotRequireGenericMethodOwner(): Unit {
        let ctor = FuncDecl()
        ctor.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        ctor.generic = Generic()
        let base = RefExpr()
        base.SetTarget(ctor)
        let access = MemberAccess()
        access.baseExpr = base
        let call = CallExpr()
        call.baseFunc = access
        let method = FuncDecl()
        method.outerDecl = StructDecl()
        let body = FuncBody()
        let generic = Generic()
        let param = GenericParamDecl()
        let ty = TypeManager().GetGenericsTy(param)
        param.SetTy(ty)
        generic.typeParameters.add(param)
        body.generic = generic
        method.funcBody = body
        let vars = GetTyVars(method, call, false)
        @Assert(vars.size, 1)
        @Expect(refEq(vars[0], ty))
    }
}
