package cjcj::parse

import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.{
    ASM_OPT_ATT_SYNTAX, ASM_OPT_NOMEM, ASM_OPT_NOSTACK,
    ASM_OPT_PRESERVES_FLAGS, ASM_OPT_PURE,
    AsmOperandKind, GlobalAsmDecl, InlineAsmExpr
}
import std.unittest.*
import std.unittest.testmacro.*

private func parseAsmFile(source: String): (File, DiagnosticEngine) {
    let diag = DiagnosticEngine()
    let parser = Parser(source, diag, SourceManager()).EnableCustomAnno()
    return (parser.ParseTopLevel(), diag)
}

@Test
public class InlineAsmParseTest {
    @TestCase
    func checkerValidatesExclaveBodyAndAsmTemplatePositions(): Unit {
        let exclave = ExclaveExpr()
        let inlineAsm = InlineAsmExpr()
        let globalAsm = GlobalAsmDecl()
        inlineAsm.templates.add("nop")
        globalAsm.templates.add("nop")
        let nodes: Array<Node> = [exclave, inlineAsm, globalAsm]
        for (node in nodes) {
            node.curFile = Some(File())
            let checker = ASTChecker()
            checker.CheckAST(node)
            @Expect(checker.HasErrors())
        }
        let body = Block()
        body.curFile = exclave.curFile
        exclave.body = Some(body)
        inlineAsm.templatePositions.add(Position(1, 1))
        globalAsm.templatePositions.add(Position(2, 1))
        let checker = ASTChecker()
        for (node in nodes) { checker.CheckAST(node) }
        @Expect(!checker.HasErrors())
    }

    @TestCase
    func bodyHashDistinguishesEqualWidthAsmOperands(): Unit {
        let source = """
func leaf(x: Int64): Int64 {
    var y: Int64 = 0
    unsafe { asm("mov {0}, {1}",     out(reg) y, in(reg) x, options(nostack, nomem)) }
    y
}
"""
        let (early, earlyDiag) = parseAsmFile(source)
        let (late, lateDiag) = parseAsmFile(source.replace("    out", "lateout"))
        @Assert(earlyDiag.GetErrorCount(), 0u64)
        @Assert(lateDiag.GetErrorCount(), 0u64)
        for (info in [(false, false), (true, true)]) {
            @Expect(ASTHasher.BodyHash(early.decls[0], srcInfo: info) != ASTHasher.BodyHash(late.decls[0], srcInfo: info))
        }
    }

    @TestCase
    func bodyHashIncludesGlobalAsmTemplates(): Unit {
        let (a, diagA) = parseAsmFile(#"globalAsm(".globl audit_A", "audit_A:", "nop")"#)
        let (b, diagB) = parseAsmFile(#"globalAsm(".globl audit_B", "audit_B:", "nop")"#)
        @Assert(diagA.GetErrorCount(), 0u64)
        @Assert(diagB.GetErrorCount(), 0u64)
        @Expect(ASTHasher.BodyHash(a.decls[0]) != ASTHasher.BodyHash(b.decls[0]))
    }

    @TestCase
    func contextualNamesRemainOrdinaryIdentifiers(): Unit {
        let (vars, varDiag) = parseAsmFile("let asm = 1\nlet globalAsm = 2")
        @Assert(varDiag.GetErrorCount(), 0u64)
        @Assert(vars.decls.size, 2)
        @Expect(vars.decls[0] is VarDecl, true)
        @Expect(vars.decls[1] is VarDecl, true)

        let src = """
func asm(x: Int64) { x }
func asm() {}
func globalAsm(x: String) { x }
func demo() {
    let asm = 1
    let globalAsm = 2
    asm + globalAsm
}
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 4)
        @Expect(file.decls[0].identifier.Val(), "asm")
        @Expect(file.decls[1].identifier.Val(), "asm")
        @Expect(file.decls[2].identifier.Val(), "globalAsm")
    }

    @TestCase
    func ordinaryCallsRemainCalls(): Unit {
        let src = """
func demo(obj: Obj, x: String) {
    asm(1)
    asm(x)
    obj.asm("x")
    globalAsm("x")
    `asm`("x")
    `asm`()
    asm("a", sym + 1)
    asm("a", x = "b")
    asm("a", options)
}
"""
        let (file, diag) = parseAsmFile(src)
        @Assert(diag.GetErrorCount(), 0u64)
        let fn = (file.decls[0] as FuncDecl).getOrThrow()
        let body = fn.funcBody.getOrThrow().body.getOrThrow().body
        @Assert(body.size, 9)
        for (expr in body) {
            @Expect(expr is CallExpr, true)
        }
        let memberCall = (body[2] as CallExpr).getOrThrow()
        @Expect(memberCall.baseFunc.getOrThrow() is MemberAccess, true)
    }

    @TestCase
    func deferTemplateOnlyCallsToNameLookup(): Unit {
        let (file, diag) = parseAsmFile("""
func asm(s: String): Int64 { 7 }
main() {
    asm("hello")
    unsafe { asm("hello") }
    `asm`("hello")
    asm("a", "b")
    asm("a", x)
    asm("a" + x)
    asm()
    let asm = { s: String => 9 }
    asm("hi")
}
""")
        @Assert(diag.GetErrorCount(), 0u64)
        let mainDecl = (file.decls[1] as MainDecl).getOrThrow()
        let body = mainDecl.funcBody.getOrThrow().body.getOrThrow().body
        @Assert(body.size, 9)
        for (i in [0, 2, 3, 4, 5, 6, 8]) {
            @Expect(body[i] is CallExpr)
        }
        let inside = (body[1] as Block).getOrThrow().body[0]
        @Expect(inside is CallExpr && inside.TestAttr(Attribute.UNSAFE))
        let raw = (body[2] as CallExpr).getOrThrow().baseFunc.getOrThrow()
        @Expect((raw as RefExpr).getOrThrow().ref.identifier.IsRaw())
    }

    @TestCase
    func explicitClausesAlwaysSelectAssembly(): Unit {
        let (file, diag) = parseAsmFile("""
func asm(s: String): Int64 { 7 }
func test() {
    unsafe {
        asm("mov {0}, {1}", out(reg) x, in(reg) y)
        asm("a", "b", inout(reg) x)
        asm("a", const 1)
        asm("a", sym test)
        asm("a", options())
        asm("a", clobber_abi("C"))
        asm("a", clobber("C"))
    }
}
""")
        @Assert(diag.GetErrorCount(), 0u64)
        let fn = (file.decls[1] as FuncDecl).getOrThrow()
        let block = (fn.funcBody.getOrThrow().body.getOrThrow().body[0] as Block).getOrThrow()
        @Assert(block.body.size, 7)
        for (expr in block.body) {
            @Expect(expr is InlineAsmExpr)
        }
    }

    @TestCase
    func contextualAsmSyntaxRoundTrips(): Unit {
        let src = """
globalAsm(".globl foo")
func f() { unsafe { asm("pause", options(nomem, nostack)) } }
"""
        let (file, diag) = parseAsmFile(src)
        @Assert(diag.GetErrorCount(), 0u64)
        let decl = (file.decls[0] as GlobalAsmDecl).getOrThrow()
        @Expect(decl.ToString(), #"globalAsm(".globl foo")"#)
        let fn = (file.decls[1] as FuncDecl).getOrThrow()
        let block = (fn.funcBody.getOrThrow().body.getOrThrow().body[0] as Block).getOrThrow()
        let expr = (block.body[0] as InlineAsmExpr).getOrThrow()
        @Expect(expr.ToString(), #"asm("pause", options(nomem, nostack))"#)
    }

    @TestCase
    func globalAsmInTopLevelMacroExpansionIsADeclaration(): Unit {
        let sm = SourceManager()
        let diag = DiagnosticEngine()
        let file = Parser(#"@Pass(globalAsm(".globl foo"))"#, diag, sm).ParseTopLevel()
        let call = (file.decls[0] as MacroExpandDecl).getOrThrow()
        let expansion = Parser(call.invocation.args.toArray(), diag, sm)
        let nodes = expansion.ParseNodes(ScopeKind.TOPLEVEL, call)
        @Assert(diag.GetErrorCount(), 0u64)
        @Assert(nodes.size, 1)
        @Expect(nodes[0] is GlobalAsmDecl, true)
    }

    @TestCase
    func acceptsAllTemplateLiteralKinds(): Unit {
        let multiline = "\"\"\"\nnop\n\"\"\""
        for (literal in [#""nop""#, multiline, ##"#"nop"#"##, #"J"nop""#]) {
            let (file, diag) = parseAsmFile("func f() { unsafe { asm(\n${literal}, options()) } }")
            @Assert(diag.GetErrorCount(), 0u64)
            let fn = (file.decls[0] as FuncDecl).getOrThrow()
            let block = (fn.funcBody.getOrThrow().body.getOrThrow().body[0] as Block).getOrThrow()
            let expr = (block.body[0] as InlineAsmExpr).getOrThrow()
            @Expect(expr.templates[0], if (literal == multiline) { "nop\n" } else { "nop" })
        }
    }

    @TestCase
    func rejectsLegacyBangSyntax(): Unit {
        let (_, inlineDiag) = parseAsmFile(#"func f() { unsafe { asm!("pause") } }"#)
        @Expect(inlineDiag.GetErrorCount() > 0u64, true)
        let (_, globalDiag) = parseAsmFile(#"global_asm!(".globl foo")"#)
        @Expect(globalDiag.GetErrorCount() > 0u64, true)
    }

    @TestCase
    func parseBasicAndRichAsmOperandsOptionsClobberAbi(): Unit {
        let src = """
func demo(a: Int64, b: Int64): Int64 {
    var outVal: Int64 = 0
    var acc: Int64 = a
    unsafe {
        asm(
            "add {acc}, {rhs}",
            "mov {dst}, {acc}",
            acc = inlateout(reg) acc,
            rhs = in(reg) b,
            dst = out("rax") outVal,
            out("rcx") _,
            inout(reg) a => _,
            const 42,
            sym demo,
            options(nomem, nostack, preserves_flags),
            clobber_abi("C"),
        )
    }
    return outVal
}
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        let fn = (file.decls[0] as FuncDecl).getOrThrow()
        let body = fn.funcBody.getOrThrow().body.getOrThrow()
        let unsafeBlock = (body.body[2] as Block).getOrThrow()
        let asmExpr = (unsafeBlock.body[0] as InlineAsmExpr).getOrThrow()

        @Expect(asmExpr.TestAttr(Attribute.UNSAFE), true)
        @Expect(asmExpr.templates.size, 2)
        @Expect(asmExpr.templates[0], "add {acc}, {rhs}")
        @Expect(asmExpr.templates[1], "mov {dst}, {acc}")
        @Assert(asmExpr.operands.size, 7)

        @Expect(asmExpr.operands[0].name, "acc")
        @Expect(asmExpr.operands[0].kind == AsmOperandKind.INLATEOUT, true)
        @Expect(asmExpr.operands[0].regSpec, "reg")
        @Expect(asmExpr.operands[0].isSplitInOut, false)

        @Expect(asmExpr.operands[1].name, "rhs")
        @Expect(asmExpr.operands[1].kind == AsmOperandKind.IN, true)
        @Expect(asmExpr.operands[1].regSpec, "reg")

        @Expect(asmExpr.operands[2].name, "dst")
        @Expect(asmExpr.operands[2].kind == AsmOperandKind.OUT, true)
        @Expect(asmExpr.operands[2].regSpec, "rax")
        @Expect(asmExpr.operands[2].regIsQuoted, true)
        @Expect(asmExpr.operands[2].isWildcardOut, false)

        @Expect(asmExpr.operands[3].kind == AsmOperandKind.OUT, true)
        @Expect(asmExpr.operands[3].regSpec, "rcx")
        @Expect(asmExpr.operands[3].isWildcardOut, true)

        @Expect(asmExpr.operands[4].kind == AsmOperandKind.INOUT, true)
        @Expect(asmExpr.operands[4].isSplitInOut, true)
        @Expect(asmExpr.operands[4].isWildcardOut, true)

        @Expect(asmExpr.operands[5].kind == AsmOperandKind.CONST, true)
        @Expect(asmExpr.operands[6].kind == AsmOperandKind.SYM, true)

        @Expect(asmExpr.HasOption(ASM_OPT_NOMEM), true)
        @Expect(asmExpr.HasOption(ASM_OPT_NOSTACK), true)
        @Expect(asmExpr.HasOption(ASM_OPT_PRESERVES_FLAGS), true)
        @Expect(asmExpr.HasOption(ASM_OPT_PURE), false)
        @Assert(asmExpr.clobberAbis.size, 1)
        @Expect(asmExpr.clobberAbis[0].abi, "C")
    }

    @TestCase
    func parseAsmOutsideUnsafeDoesNotHaveUnsafeAttr(): Unit {
        let src = """
func f(): Unit {
    asm("pause", options(nomem, nostack))
}
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        let fn = (file.decls[0] as FuncDecl).getOrThrow()
        let asmExpr = (fn.funcBody.getOrThrow().body.getOrThrow().body[0] as InlineAsmExpr).getOrThrow()
        @Expect(asmExpr.TestAttr(Attribute.UNSAFE), false)
    }

    @TestCase
    func parseGlobalAsmWithWhenAnnotation(): Unit {
        let src = """
@When[arch == "x86_64"]
globalAsm(
    ".globl my_asm_add",
    "my_asm_add:",
    "mov rax, rdi",
    "add rax, rsi",
    "ret",
)
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 1)
        let gasm = (file.decls[0] as GlobalAsmDecl).getOrThrow()
        @Expect(gasm.IsDecl(), true)
        @Assert(gasm.annotations.size, 1)
        @Expect(gasm.annotations[0].kind == AstAnnotationKind.WHEN, true)
        @Expect(gasm.templates.size, 5)
        @Expect(gasm.templates[0], ".globl my_asm_add")
    }

    @TestCase
    func parseGlobalAsmWithAttSyntaxAndConst(): Unit {
        let src = """
globalAsm(
    ".globl ret_magic",
    "ret_magic:",
    #"movq \${0}, %rax"#,
    "ret",
    const 123,
    options(att_syntax)
)
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        let gasm = (file.decls[0] as GlobalAsmDecl).getOrThrow()
        @Expect(gasm.HasOption(ASM_OPT_ATT_SYNTAX), true)
        @Expect(gasm.templates[2], "movq \${0}, %rax")
        @Expect(gasm.operands.size, 1)
        @Expect(gasm.operands[0].kind == AsmOperandKind.CONST, true)
    }

    @TestCase
    func explicitAssemblyRejectsInterpolatedTemplates(): Unit {
        let (_, diag) = parseAsmFile("func f(x: Int64) { unsafe { asm(\"mov rax, \${x}\", options()) } }")
        @Expect(diag.GetErrorCount() > 0u64)
    }
}
