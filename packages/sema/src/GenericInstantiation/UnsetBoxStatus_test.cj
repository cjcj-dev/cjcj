package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class UnsetBoxStatusTest {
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
}

@Test
class PartialInstantiationCompactionTest {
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
