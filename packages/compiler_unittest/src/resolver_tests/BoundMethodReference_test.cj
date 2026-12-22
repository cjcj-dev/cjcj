package cjcj::compiler_unittest.resolver_tests

import std.collection.HashSet
import cjcj::sema.CallSiteMode
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor}
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::option.OutputMode

@Test
public class BoundMethodReferenceTest {
    private func CheckTargets(source: String, localMode: Bool, expected: Int64, importPath!: String = ""): Unit {
        let result = CompileResolverSource(source, stage: CompileStage.SEMA, localMode: localMode, importPath: importPath)
        @Assert(result.ok)
        let seen = [0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(ref) <- (node as NameReferenceExpr)) && (let Some(decl) <- ref.GetTarget()) &&
                (let Some(fd) <- (decl as FuncDecl)) && fd.identifier.Val() == "probe") {
                @Expect(GetReceiverMode(fd), ASTMode.NOT)
                seen[0]++
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(seen[0], expected)
    }

    @TestCase
    public func implicitThis(): Unit {
        CheckTargets("""
            public class Box {
                public func probe(this @local?): Bool { false }
                public func probe(): Bool { true }
                public func check(): Bool {
                    let f = probe
                    let g: () -> Bool = probe
                    f() && g()
                }
            }
            """, true, 2)
    }

    @TestCase
    public func importedReceiverWithAndWithoutLocalMode(): Unit {
        let library = CompileResolverSource("""
            package boundrefs
            public class MethodRefBox {
                public init() {}
                public func probe(this @local?): Bool { false }
                public func probe(): Bool { true }
            }
            """, localMode: true, stage: CompileStage.MANGLING, outputMode: OutputMode.CJO)
        @Assert(library.ok)
        let root = Directory.createTemp(".").toString()
        try {
            FSFile.writeTo(root + "/boundrefs.cjo", library.instance.ExportAST(false, RequireFirstPackage(library)))
            for (mode in [false, true]) {
                CheckTargets("""
                    import boundrefs.MethodRefBox
                    func apply(f: () -> Bool): Bool { f() }
                    public func check(box: MethodRefBox): Bool {
                        let f = box.probe
                        let g: () -> Bool = box.probe
                        apply(box.probe) && f() && g()
                    }
                    """, mode, 3, importPath: root)
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    public func compatibleSignaturePrecedesReceiverPreference(): Unit {
        let result = CompileResolverSource("""
            public class Box {
                public func probe(x: Int64): Bool { x == 0 }
                public func probe(this @local?): Bool { true }
            }
            public func check(box: Box): Bool {
                let f: () -> Bool = box.probe
                f()
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(result.ok)
    }

    @TestCase
    public func localBoundReceiverStillCannotEscape(): Unit {
        let result = CompileResolverSource("""
            public class Box {
                public func probe(): Bool { false }
                public func probe(this @local!): Bool { true }
            }
            public func check(box: Box @local!): () -> Bool { box.probe }
            """, localMode: true, stage: CompileStage.SEMA)
        @Assert(!result.ok)
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        var rejected = false
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (d.isRefactor && d.rKind == DiagKindRefactor.sema_mismatched_types) { rejected = true }
        }
        @Expect(rejected)
        let selected = [false]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(ma) <- (node as MemberAccess)) && ma.field.Val() == "probe" &&
                (let Some(fd) <- ma.GetTarget().flatMap({ d => d as FuncDecl }))) {
                selected[0] = GetReceiverMode(fd) == ASTMode.FULL
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(selected[0])
    }

    @TestCase
    public func equalReceiverModesRemainAmbiguous(): Unit {
        let result = CompileResolverSource("""
            public class Box {
                public func probe(x: Int64): Bool { x == 0 }
                public func probe(): Bool { true }
            }
            public func check(box: Box): Unit {
                let f = box.probe
            }
            """, stage: CompileStage.SEMA)
        @Assert(!result.ok)
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        var matches = 0
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (d.isRefactor && d.rKind == DiagKindRefactor.sema_ambiguous_use) { matches++ }
        }
        @Expect(matches, 1)
    }

    // `a ?? b` may be either operand, so different operand modes join to HALF.
    private func CheckJoinedReceiver(source: String, expected: ASTMode): Unit {
        let result = CompileResolverSource(source, localMode: true, stage: CompileStage.SEMA)
        let tm = result.instance.faithfulSemaInstance.getOrThrow().typeManager
        let seen = [0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(ma) <- (node as MemberAccess)) && ma.field.Val() == "probe") {
                @Expect(CallSiteMode(tm, ma.baseExpr.getOrThrow(), ASTMode.NOT, HashSet<Decl>()) == Some(ASTMode.HALF))
                let fd = ma.GetTarget().flatMap({ d => d as FuncDecl })
                @Expect(fd.map({ d => GetReceiverMode(d) == expected }) ?? false)
                seen[0]++
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(seen[0], 1)
    }

    @TestCase
    public func joinedReceiverRejectsFull(): Unit {
        let result = CompileResolverSource("""
            public class MethodRefBox {
                public func probe(this @local!): Bool { true }
                public func probe(x: Int64): Bool { false }
            }
            public func check(opt: ?MethodRefBox, fallback: MethodRefBox @local!): Unit {
                let f: () -> Bool = (opt ?? fallback).probe
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Expect(result.diag.GetErrorCount() > 0)
    }

    @TestCase
    public func joinedReceiverSelectsHalf(): Unit {
        CheckJoinedReceiver("""
            public class MethodRefBox {
                public func probe(): Bool { false }
                public func probe(this @local?): Bool { true }
            }
            public func check(opt: ?MethodRefBox, fallback: MethodRefBox @local!): Unit {
                let f = (opt ?? fallback).probe
            }
            """, ASTMode.HALF)
    }

    @TestCase
    public func joinedReceiverCallSelectsHalf(): Unit {
        CheckJoinedReceiver("""
            public class MethodRefBox {
                public func probe(): Bool { false }
                public func probe(this @local?): Bool { true }
            }
            public func check(opt: ?MethodRefBox, fallback: MethodRefBox @local!): Unit {
                let _ = (opt ?? fallback).probe()
            }
            """, ASTMode.HALF)
    }

    @TestCase
    public func nestedLambdaUsesOuterThis(): Unit {
        let result = CompileResolverSource("""
            public class MethodRefBox {
                public func probe(): Bool { false }
                public func probe(this @local!): Bool { true }
                public func check(this @local!): Unit {
                    let outer = { => let inner = { => let f: () -> Bool = probe; f() }; inner() }
                }
            }
            """, localMode: true, stage: CompileStage.SEMA)
        @Expect(!result.ok)
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
        var rejected = 0
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (d.isRefactor && d.rKind == DiagKindRefactor.sema_mismatched_types) { rejected++ }
        }
        @Expect(rejected, 1)
        let seen = [0]
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if ((let Some(ref) <- (node as RefExpr)) && ref.ref.identifier.Val() == "probe") {
                @Expect(ref.GetTarget().flatMap({ d => d as FuncDecl }).map({ fd => GetReceiverMode(fd) == ASTMode.FULL }) ?? false)
                seen[0]++
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(seen[0], 1)
    }
}
