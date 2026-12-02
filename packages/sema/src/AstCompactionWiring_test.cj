package cjcj::sema

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagnosticEngine
import cjcj::basic.INVALID_POSITION
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class AstCompactionWiringTest {
    @TestCase
    func referenceTypeAndDeclarationKeepCollectionsUnallocated(): Unit {
        let manager = TypeManager()
        let refType = RefType()
        let decl = VarDecl()
        decl.typeNode = refType
        let _ = TypeCheckTypeCheckReferenceTypeLegality(DiagnosticEngine(), manager, refType)
        @Expect(FindModifier(decl, TokenKind.PUBLIC).isNone())
        @Expect(FindFirstAnnotation(decl, AstAnnotationKind.DEPRECATED).isNone())
        @Expect(!decl.HasModifiers())
        @Expect(!decl.HasAnnotations())
        @Expect(!decl.HasDependencies())
        @Expect(!refType.HasTypeArguments())
        @Expect(!refType.ref.HasTargets())
    }

    @TestCase
    func nonGenericReferenceFixtureCountsUnallocatedLists(): Unit {
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let references = 2048
        var unallocated = 0
        for (_ in 0..references) {
            let expr = RefExpr()
            expr.SetTy(intTy)
            let _ = UpdateInstTysWithTypeArgs(expr)
            let _ = GetFuncTargets(expr)
            if (!expr.HasTypeArguments()) { unallocated++ }
            if (!expr.HasInstantiationTypes()) { unallocated++ }
            if (!expr.ref.HasTargets()) { unallocated++ }
        }
        println("Sema reference fixture: ${unallocated}/${references * 3} collections unallocated")
        @Expect(unallocated, references * 3)
    }

    @TestCase
    func getInstanationTysFirstAppendPersistsOnNode(): Unit {
        let reference = RefExpr()
        let ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        GetInstanationTys(reference).add(ty)
        @Assert(reference.HasNonEmptyInstantiationTypes())
        @Expect(refEq(reference.instTys[0], ty))
    }

    @TestCase
    func modifyTargetOfRefPreservesHeldTargetsReference(): Unit {
        let reference = RefExpr()
        let held = reference.ref.targets
        held.add(Some(VarDecl()))
        let replacement = VarDecl()
        let updated = ArrayList<Option<Decl>>()
        updated.add(Some(replacement))

        ModifyTargetOfRef(reference, replacement, updated)

        @Expect(refEq(held, reference.ref.targets))
        @Assert(held.size, 1)
        @Expect(refEq(held[0].getOrThrow(), replacement))
    }

    @TestCase
    func workerModifyTargetOfRefPreservesHeldTargetsOnCommitAndDefer(): Unit {
        let pkg = Package("retainedTargets")
        let file = File()
        pkg.files.add(file)
        let committed = RefExpr()
        let deferred = RefExpr()
        for (reference in [committed, deferred]) {
            let root = VarDecl()
            root.initializer = Some(reference)
            file.decls.add(root)
        }
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        let committedId = Int64(ctx.GetNodeId(committed).raw)
        let deferredId = Int64(ctx.GetNodeId(deferred).raw)
        let saved = committed.ref.targets
        let savedDeferred = deferred.ref.targets
        let original = VarDecl()
        let replacement = VarDecl()
        saved.add(Some(original))
        savedDeferred.add(Some(original))
        let updated = ArrayList<Option<Decl>>()
        updated.add(Some(replacement))
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        slots[deferredId] = 1
        let commitResults = BodyTypeckResults(committed, committedId, 1, 0, slots)
        let deferResults = BodyTypeckResults(deferred, deferredId, 1, 1, slots)

        WithParallelBodySema({ =>
            commitResults.Run<Unit>({ => ModifyTargetOfRef(committed, replacement, updated) })
            var rejected = false
            try {
                deferResults.Run<Unit>({ =>
                    ModifyTargetOfRef(deferred, replacement, updated)
                    @Expect(refEq(deferred.ref.targets[0].getOrThrow(), replacement))
                    RequirePrivateBodySyntax(deferred)
                })
            } catch (_: ForeignBodyWriteException) {
                rejected = true
            }
            @Assert(rejected)
        })
        @Assert(saved.size, 1)
        @Expect(refEq(saved[0].getOrThrow(), original))
        commitResults.ApplyToAST()
        @Expect(refEq(saved, committed.ref.targets))
        @Assert(saved.size, 1)
        @Expect(refEq(saved[0].getOrThrow(), replacement))

        @Expect(refEq(savedDeferred, deferred.ref.targets))
        @Assert(savedDeferred.size, 1)
        @Expect(refEq(savedDeferred[0].getOrThrow(), original))
        ModifyTargetOfRef(deferred, replacement, updated)
        @Expect(refEq(savedDeferred, deferred.ref.targets))
        @Assert(savedDeferred.size, 1)
        @Expect(refEq(savedDeferred[0].getOrThrow(), replacement))
    }

    @TestCase
    func workerVarPatternDefersPackageNameChange(): Unit {
        let pkg = Package("patternPackage")
        let file = File()
        file.curPackage = Some(pkg)
        pkg.files.add(file)
        let root = VarWithPatternDecl()
        let pattern = VarPattern(SrcIdentifier("value", INVALID_POSITION, INVALID_POSITION, false))
        root.irrefutablePattern = Some(pattern)
        file.decls.add(root)
        pattern.curFile = Some(file)
        let decl = pattern.varDecl.getOrThrow()
        decl.fullPackageName = pkg.fullPackageName
        let ctx = ASTContext(pkg)
        ctx.AssignPackageNodeIds(pkg)
        ctx.AddDeclName(Names("value", TOPLEVEL_SCOPE_NAME), VarDecl())
        let base = Int64(ctx.GetNodeId(pattern).raw)
        let count = Int64(ctx.GetNodeId(decl).raw) - base + 1
        let slots = Array<Int32>(ctx.GetAssignedNodeCount(), repeat: 0)
        let matching = BodyTypeckResults(pattern, base, count, 0, slots)
        let stale = BodyTypeckResults(pattern, base, count, 0, slots)
        let ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)

        WithParallelBodySema({ =>
            @Expect(!matching.Run<Bool>({ => ChkVarPattern(ctx, ty, pattern) }))
        })
        decl.fullPackageName = "stale"
        WithParallelBodySema({ =>
            var rejected = false
            try {
                stale.Run<Bool>({ => ChkVarPattern(ctx, ty, pattern) })
            } catch (_: ForeignBodyWriteException) {
                rejected = true
            }
            @Expect(rejected)
        })
        @Expect(decl.fullPackageName, "stale")
        @Expect(!ChkVarPattern(ctx, ty, pattern))
        @Expect(decl.fullPackageName, pkg.fullPackageName)
    }
}
