package cjcj::sema.InheritanceChecker.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor}
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::sema.InheritanceChecker.{CheckInstMemberSignatures, DeclTySeqKey, StructInheritanceChecker}
import cjcj::sema.TypeManager

private func CheckAmbiguitySites(extended: Bool): Unit {
    // Both parameter type references go through the normal recursive AST walk.
    let header = if (extended) { "class Box<T> {}\nextend<T> Box<T> {" } else { "class Box<T> {" }
    let source = header + "\n    public func pick(x: T): Unit {}\n    public func pick(x: Int64): Unit {}\n}\n" +
        "func first(x: Box<Int64>): Unit {}\nfunc second(x: Box<Int64>): Unit {}"
    let result = CompileSource(source, stage: CompileStage.SEMA)
    let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
    let firstMember: Int64 = if (extended) { 3 } else { 2 }
    let firstUse = firstMember + 3
    let at = HashSet<Int64>()
    let errors = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
    @Expect(!result.ok)
    @Expect(result.diag.GetErrorCount(), 2u64)
    @Assert(errors.size, 2)
    for (error in errors) {
        @Expect(error.isRefactor && error.rKind == DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions)
        at.add(error.mainHint.range.begin.line)
        @Assert(error.subDiags.size, 2)
        for (i in 0..2) {
            @Expect(error.subDiags[i].subDiagMessage, "found candidate")
            @Expect(error.subDiags[i].mainHint.range.begin.line, firstMember + i)
        }
    }
    @Expect(at.contains(firstUse) && at.contains(firstUse + 1))
}

@Test
public class InstantiatedMemberDiagnosticsTest {
    @TestCase
    public func NominalReportsAtBothUses(): Unit {
        CheckAmbiguitySites(false)
    }

    @TestCase
    public func ExtendReportsAtBothUses(): Unit {
        CheckAmbiguitySites(true)
    }

    @TestCase
    public func DistinctOverloadsDoNotRetainDiagnostics(): Unit {
        let result = CompileSource("""
            interface StaticSide<T> { static func scope(x: T): Unit {} }
            interface InstanceSide { func scope(x: Int64): Unit {} }
            class Legal<T> <: StaticSide<T> & InstanceSide {
                public func mode(this @local!, x: T): Unit {}
                public func mode(this @local?, x: Int64): Unit {}
                public func typed(x: T): Unit {}
                public func typed(x: Bool): Unit {}
            }
            func use(x: Legal<Int64>): Unit {}
            """, stage: CompileStage.SEMA, localMode: true)
        @Assert(result.ok)
        @Expect(result.diag.GetErrorCount(), 0u64)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        let checker = StructInheritanceChecker(ci.diag.getOrThrow(), ci.typeManager, pkg, ci.importManager.getOrThrow(),
            opts: ci.globalOptions)
        checker.Check()
        let legal = (pkg.files[0].decls[2] as ClassDecl).getOrThrow()
        let members = checker.GetStoredMembersForDecl(legal)
        for (name in ["scope", "mode", "typed"]) { @Expect(members.Get(name).size, 2) }
        let key = DeclTySeqKey(legal, [TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)])
        @Assert(checker.checkedInstantiatedMemberKeys.contains(key))
        @Expect(checker.instantiatedMemberDiagnostics.size, 0)
        @Expect(ci.diag.getOrThrow().GetErrorCount(), 0u64)
    }

    @TestCase
    public func InstantiatedOverloadDiagnosticsPreserveCandidateOrder(): Unit {
        let result = CompileSource("class OrderedProbe<A, B> {\n" +
            "    public func pick(x: A): Unit {}\n" +
            "    public func pick(x: Int64): Unit {}\n" +
            "    public func pick(x: B): Unit {}\n" +
            "    public prop extra: Int64 { get() { 0 } }\n" +
            "}\nfunc use(): Unit {}\nfunc nextUse(): Unit {}",
            stage: CompileStage.SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        let diag = ci.diag.getOrThrow()
        let checker = StructInheritanceChecker(diag, ci.typeManager, pkg, ci.importManager.getOrThrow(),
            opts: ci.globalOptions)
        let decl = (pkg.files[0].decls[0] as ClassDecl).getOrThrow()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let args = ArrayList<Ty>([integer, integer])
        let key = DeclTySeqKey(decl, args.toArray())
        checker.PushInstantiationTrigger(RequireTopLevelFunc(pkg, "use"), decl, args)
        CheckInstMemberSignatures(checker, decl, args)
        checker.PopInstantiationTrigger()
        let pairs = checker.instantiatedMemberDiagnostics.get(key).getOrThrow()
        @Assert(pairs.size, 3)
        let candidates: Array<(Int64, Int64)> = [(3, 2), (3, 4), (2, 4)]
        for (i in 0..pairs.size) {
            @Expect(pairs[i].parentDecl.begin.line, candidates[i][0])
            @Expect(pairs[i].childDecl.begin.line, candidates[i][1])
        }
        // Diagnostics at the same use site deduplicate. The first pair is observable.
        let errors = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
        @Assert(errors.size, 1)
        let error = errors[0]
        @Expect(error.rKind, DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions)
        @Expect(error.mainHint.range.begin.line, 7)
        @Assert(error.subDiags.size, 2)
        @Expect(error.subDiags[0].mainHint.range.begin.line, 2)
        @Expect(error.subDiags[1].mainHint.range.begin.line, 3)

        // The second substitution conflicts only between the two open overloads.
        let boolean = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let nextArgs = ArrayList<Ty>([boolean, boolean])
        checker.PushInstantiationTrigger(RequireTopLevelFunc(pkg, "nextUse"), decl, nextArgs)
        CheckInstMemberSignatures(checker, decl, nextArgs)
        checker.PopInstantiationTrigger()
        let nextPairs = checker.instantiatedMemberDiagnostics.get(DeclTySeqKey(decl, nextArgs.toArray())).getOrThrow()
        @Assert(nextPairs.size, 1)
        @Expect(nextPairs[0].parentDecl.begin.line, 2)
        @Expect(nextPairs[0].childDecl.begin.line, 4)
        let allErrors = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
        @Assert(allErrors.size, 2)
        // The diagnostic handler returns the most recently saved site first.
        @Expect(allErrors[1].mainHint.range.begin.line, 7)
        @Expect(allErrors[0].mainHint.range.begin.line, 8)
        @Assert(allErrors[0].subDiags.size, 2)
        @Expect(allErrors[0].subDiags[0].mainHint.range.begin.line, 2)
        @Expect(allErrors[0].subDiags[1].mainHint.range.begin.line, 4)
    }

    @TestCase
    public func InstantiationRetainsAllClosedMembers(): Unit {
        let result = CompileSource("""
            class RetainProbe<T> {
                public func a(): Unit {}
                public func b(): Unit {}
                public func c(): Unit {}
                public func d(): Unit {}
                public func overload(x: Bool): Unit {}
                public func overload(x: Int64): Unit {}
                public func y(): Unit {}
                public func z(): Unit {}
            }
            func use(x: RetainProbe<Int64>): Unit {}
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        let checker = StructInheritanceChecker(ci.diag.getOrThrow(), ci.typeManager, pkg, ci.importManager.getOrThrow(),
            opts: ci.globalOptions)
        checker.Check()
        let decl = (pkg.files[0].decls[0] as ClassDecl).getOrThrow()
        let members = checker.GetStoredMembersForDecl(decl)
        @Expect(members.Size(), 8)
        @Expect(members.Get("overload").size, 2)
        let key = DeclTySeqKey(decl, [TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)])
        @Expect(checker.checkedInstantiatedMemberKeys.contains(key))
        @Expect(!checker.instantiatedMemberDiagnostics.contains(key))
    }

    @TestCase
    public func RepeatedExtendScanKeepsOneConflict(): Unit {
        // Instantiate explicitly so the checker and its cache remain observable after each use.
        let result = CompileSource("""
            class Box<T> {}
            extend<T> Box<T> {
                public func pick(x: T): Unit {}
                public func pick(x: Int64): Unit {}
            }
            func first(): Unit {}
            func second(): Unit {}
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        let checker = StructInheritanceChecker(ci.diag.getOrThrow(), ci.typeManager, pkg, ci.importManager.getOrThrow(),
            opts: ci.globalOptions)
        let decl = (pkg.files[0].decls[1] as ExtendDecl).getOrThrow()
        let args = ArrayList<Ty>([TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)])
        let key = DeclTySeqKey(decl, args.toArray())
        for (site in [RequireTopLevelFunc(pkg, "first"), RequireTopLevelFunc(pkg, "second")]) {
            checker.PushInstantiationTrigger(site, decl, args)
            CheckInstMemberSignatures(checker, decl, args)
            checker.PopInstantiationTrigger()
            @Expect(checker.checkedInstantiatedMemberKeys.contains(key))
            @Expect(checker.instantiatedMemberDiagnostics.get(key).getOrThrow().size, 1)
        }
    }
}
