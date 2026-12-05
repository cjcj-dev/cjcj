package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import cjcj::sema.{BuildDisjointPackagePartitions, TypeManager}
import std.collection.ArrayList
import std.sync.AtomicInt64
import std.unittest.*
import std.unittest.testmacro.*

@Test
class UnsetBoxStatusTest {
    @TestCase
    func disjointValidationReplaysOneDiagnosticBeforeClearingBoxStatus(): Unit {
        let pkg = Package("validation")
        let roots = ArrayList<VarDecl>()
        for (i in 0..2) {
            let file = File()
            file.fileName = "invalid${i}.cj"
            file.curPackage = pkg
            let decl = VarDecl()
            decl.curFile = file
            decl.EnableAttr(Attribute.NEED_AUTO_BOX)
            roots.add(decl)
            file.decls.add(decl)
            pkg.files.add(file)
        }
        let diag = DiagnosticEngine()
        let partitions = AtomicInt64(0)
        let replaySawBothBoxed = [false]
        ValidateAndUnsetBoxStatus(pkg, 4, { =>
            replaySawBothBoxed[0] = roots[0].TestAttr(Attribute.NEED_AUTO_BOX) &&
                roots[1].TestAttr(Attribute.NEED_AUTO_BOX)
            ValidateUsedNodes(diag, pkg)
        }, validatePartitionFused: { part =>
            partitions.fetchAdd(1)
            ValidateAndCollectBoxNodes(part)
        })
        @Expect(partitions.load(), 2)
        @Expect(diag.GetErrorCount(), 1u64)
        @Expect(replaySawBothBoxed[0])
        for (root in roots) { @Expect(!root.TestAttr(Attribute.NEED_AUTO_BOX)) }
    }

    @TestCase
    func sharedSubtreeIsUnboxedWithoutChangingOtherAttributes(): Unit {
        let pkg = Package()
        let file = File()
        let shared = VarDecl()
        let leaf = LitConstExpr()
        shared.initializer = leaf
        file.decls.add(shared)
        pkg.files.add(file)
        pkg.files.add(File())
        pkg.genericInstantiatedDecls.add(shared)
        pkg.srcImportedNonGenericDecls.add(shared)
        for (jobs in [1, 8]) {
            let nodes: Array<Node> = [pkg, file, shared, leaf]
            for (node in nodes) {
                node.EnableAttr(Attribute.NEED_AUTO_BOX)
                node.EnableAttr(Attribute.UNSAFE)
            }
            let observed = [false]
            ValidateAndUnsetBoxStatus(pkg, jobs, { =>
                observed[0] = true
                for (node in nodes) {
                    if (!node.TestAttr(Attribute.NEED_AUTO_BOX)) { observed[0] = false }
                }
            })
            @Expect(observed[0])
            for (node in nodes) {
                @Expect(!node.TestAttr(Attribute.NEED_AUTO_BOX))
                @Expect(node.TestAttr(Attribute.UNSAFE))
            }
        }
    }

    @TestCase
    func instantiatedDeclsWithSameCurFileDistributeEvenlyAcrossPartitions(): Unit {
        let pkg = Package("skew_check")
        let file = File()
        file.fileName = "only.cj"
        file.curPackage = pkg
        pkg.files.add(file)
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let decls = ArrayList<VarDecl>()
        for (_ in 0..24) {
            let decl = VarDecl()
            decl.curFile = file
            decl.SetTy(intTy)
            decl.EnableAttr(Attribute.GENERIC_INSTANTIATED)
            decl.EnableAttr(Attribute.NEED_AUTO_BOX)
            pkg.genericInstantiatedDecls.add(decl)
            decls.add(decl)
        }
        let partitions = BuildDisjointPackagePartitions(pkg, 8).getOrThrow()
        @Assert(partitions.size, 8)
        var total = 0
        for (part in partitions) {
            @Expect(part.genericInstantiatedDecls.size, 3)
            total += part.genericInstantiatedDecls.size
        }
        @Expect(total, 24)
        let diag = DiagnosticEngine()
        ValidateAndUnsetBoxStatus(pkg, 8, { => ValidateUsedNodes(diag, pkg) },
            validatePartitionFused: ValidateAndCollectBoxNodes)
        @Expect(diag.GetErrorCount(), 0u64)
        for (decl in decls) { @Expect(!decl.TestAttr(Attribute.NEED_AUTO_BOX)) }
    }

    @TestCase
    func fusedValidatorMatchesASTTypeValidatorAndUnboxesPrunedSubtrees(): Unit {
        let pkg = Package("fused_validate")
        let file = File()
        file.fileName = "fused.cj"
        file.curPackage = pkg
        pkg.files.add(file)
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)

        // Valid AssignExpr with a Block desugarExpr: Walker still walks leftValue
        // (untouched by ASTTypeValidator because desugarExpr skips original children),
        // so fused validation must pass while still collecting NEED_AUTO_BOX on leftValue.
        let origChild = LitConstExpr()
        origChild.EnableAttr(Attribute.NEED_AUTO_BOX)
        let desugar = Block()
        desugar.SetTy(intTy)
        desugar.EnableAttr(Attribute.NEED_AUTO_BOX)
        let assign = AssignExpr()
        assign.SetTy(intTy)
        assign.leftValue = origChild
        assign.desugarExpr = desugar
        let validDecl = VarDecl()
        validDecl.SetTy(intTy)
        validDecl.curFile = file
        validDecl.initializer = assign
        file.decls.add(validDecl)

        // GENERIC subtree is skipped by validation but must still be unboxed.
        let genericChild = LitConstExpr()
        genericChild.EnableAttr(Attribute.NEED_AUTO_BOX)
        let genericDecl = VarDecl()
        genericDecl.curFile = file
        genericDecl.EnableAttr(Attribute.GENERIC)
        genericDecl.EnableAttr(Attribute.NEED_AUTO_BOX)
        genericDecl.initializer = genericChild
        file.decls.add(genericDecl)

        // Type node is validated itself while its children are pruned, yet unboxed.
        let innerArg = RefType()
        innerArg.EnableAttr(Attribute.NEED_AUTO_BOX)
        let outerType = RefType()
        outerType.SetTy(intTy)
        outerType.typeArguments.add(innerArg)
        let typedDecl = VarDecl()
        typedDecl.SetTy(intTy)
        typedDecl.curFile = file
        typedDecl.typeNode = outerType
        file.decls.add(typedDecl)

        let (okBefore, markedBefore) = ValidateAndCollectBoxNodes(pkg)
        @Expect(okBefore)
        @Expect(ValidateUsedNodes(pkg))
        @Expect(markedBefore.size, 5)

        // Add an invalid node followed by another boxed node: fused walk must fail
        // validation AND still collect the trailing NEED_AUTO_BOX node without mutating
        // attributes before replay.
        let invalidDecl = VarDecl()
        invalidDecl.curFile = file
        file.decls.add(invalidDecl)
        let trailingBoxed = VarDecl()
        trailingBoxed.SetTy(intTy)
        trailingBoxed.curFile = file
        trailingBoxed.EnableAttr(Attribute.NEED_AUTO_BOX)
        file.decls.add(trailingBoxed)

        let diag = DiagnosticEngine()
        let replaySawAllBoxed = [false]
        ValidateAndUnsetBoxStatus(pkg, 4, { =>
            replaySawAllBoxed[0] = origChild.TestAttr(Attribute.NEED_AUTO_BOX) &&
                desugar.TestAttr(Attribute.NEED_AUTO_BOX) &&
                genericChild.TestAttr(Attribute.NEED_AUTO_BOX) &&
                innerArg.TestAttr(Attribute.NEED_AUTO_BOX) &&
                trailingBoxed.TestAttr(Attribute.NEED_AUTO_BOX)
            ValidateUsedNodes(diag, pkg)
        }, validatePartitionFused: ValidateAndCollectBoxNodes)
        @Expect(diag.GetErrorCount(), 1u64)
        @Expect(replaySawAllBoxed[0])
        let boxedNodes: Array<Node> = [origChild, desugar, genericDecl, genericChild, innerArg, trailingBoxed]
        for (node in boxedNodes) {
            @Expect(!node.TestAttr(Attribute.NEED_AUTO_BOX))
        }
    }
}

@Test
class PartialInstantiationCompactionTest {
    @TestCase
    func nestedLambdaFixupsAndDesugaredArgumentsReferToClones(): Unit {
        let source = FuncDecl()
        let outer = FuncBody()
        source.funcBody = outer
        outer.funcDecl = source
        let inner = FuncBody()
        inner.outerFunc = outer
        let lambda = LambdaExpr(inner)
        let argument = FuncArg()
        argument.expr = lambda
        let fallback = FuncArg()
        let call = CallExpr()
        call.args.add(argument)
        call.defaultArgs.add(fallback)
        call.desugarArgs = ArrayList<Option<FuncArg>>([Some(fallback), None, Some(argument)])
        call.resolvedFunction = source
        let innerReturn = ReturnExpr()
        innerReturn.refFuncBody = inner
        let innerBlock = Block()
        innerBlock.body.add(innerReturn)
        inner.body = innerBlock
        let outerBlock = Block()
        outerBlock.body.add(call)
        outer.body = outerBlock

        let cloned = (PartialInstantiation.Instantiate(source) as FuncDecl).getOrThrow()
        let clonedOuter = cloned.funcBody.getOrThrow()
        let clonedCall = (clonedOuter.body.getOrThrow().body[0] as CallExpr).getOrThrow()
        let clonedLambda = (clonedCall.args[0].expr.getOrThrow() as LambdaExpr).getOrThrow()
        let clonedInner = clonedLambda.funcBody.getOrThrow()
        let clonedReturn = (clonedInner.body.getOrThrow().body[0] as ReturnExpr).getOrThrow()
        let args = clonedCall.desugarArgs.getOrThrow()

        @Expect(refEq(clonedOuter.funcDecl.getOrThrow(), cloned))
        @Expect(refEq(clonedInner.outerFunc.getOrThrow(), clonedOuter))
        @Expect(refEq(clonedReturn.refFuncBody.getOrThrow(), clonedInner))
        @Expect(refEq(clonedCall.resolvedFunction.getOrThrow(), cloned))
        @Expect(!refEq(clonedCall.args[0], argument))
        @Expect(refEq(args[0].getOrThrow(), clonedCall.defaultArgs[0]))
        @Expect(args[1].isNone())
        @Expect(refEq(args[2].getOrThrow(), clonedCall.args[0]))
    }

    @TestCase
    func partialInstantiationLeavesReferenceTypeArgumentsUnallocated(): Unit {
        let source = RefExpr()
        let copy = (PartialInstantiation.Instantiate(source) as RefExpr).getOrThrow()
        @Expect(!source.HasTypeArguments())
        @Expect(!copy.HasTypeArguments())
        @Expect(!source.HasInstantiationTypes() && !copy.HasInstantiationTypes())
        @Expect(!source.ref.HasTargets() && !copy.ref.HasTargets())
    }

    @TestCase
    func partialInstantiationLeavesMemberAndCallCollectionsUnallocated(): Unit {
        let source = MemberAccess()
        let call = CallExpr()
        call.baseFunc = source
        // A matched call can have desugared arguments without any default arguments.
        call.desugarArgs = Some(ArrayList<Option<FuncArg>>())
        let copy = (PartialInstantiation.Instantiate(call) as CallExpr).getOrThrow()
        let memberCopy = (copy.baseFunc.getOrThrow() as MemberAccess).getOrThrow()
        for (member in [source, memberCopy]) {
            @Expect(!member.HasTypeArguments())
            @Expect(!member.HasInstantiationTypes())
            @Expect(!member.HasTargets())
            @Expect(!member.HasFoundUpperBoundMap())
        }
        @Expect(copy.desugarArgs.isSome())
        @Expect(!call.HasDefaultArgs() && !copy.HasDefaultArgs())
    }

    @TestCase
    func partialInstantiationLeavesTypeAndDeclarationCollectionsUnallocated(): Unit {
        let refType = RefType()
        let decl = VarDecl()
        decl.typeNode = refType
        let copy = (PartialInstantiation.Instantiate(decl) as VarDecl).getOrThrow()
        let typeCopy = (copy.typeNode.getOrThrow() as RefType).getOrThrow()
        for (node in [decl, copy]) {
            @Expect(!node.HasModifiers())
            @Expect(!node.HasAnnotations())
            @Expect(!node.HasDependencies())
        }
        @Expect(!refType.HasTypeArguments() && !typeCopy.HasTypeArguments())
        @Expect(!refType.ref.HasTargets() && !typeCopy.ref.HasTargets())
    }
}
