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
    func zeroBreakingKeywordIdentifiersStillWork(): Unit {
        let src = """
func asm(global_asm: Int64): Int64 {
    let asm = global_asm + 1
    return asm
}
"""
        let (file, diag) = parseAsmFile(src)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 1)
        let fn = (file.decls[0] as FuncDecl).getOrThrow()
        @Expect(fn.identifier.Val(), "asm")
    }

    @TestCase
    func parseBasicAndRichAsmOperandsOptionsClobberAbi(): Unit {
        let src = """
func demo(a: Int64, b: Int64): Int64 {
    var outVal: Int64 = 0
    var acc: Int64 = a
    unsafe {
        asm!(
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
    asm!("pause", options(nomem, nostack))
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
global_asm!(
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
global_asm!(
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
    func parseAsmRejectsEmptyAndInterpolatedTemplate(): Unit {
        let (_, diag1) = parseAsmFile("func f() { unsafe { asm!() } }")
        @Expect(diag1.GetErrorCount() > 0u64, true)

        let (_, diag2) = parseAsmFile("func f(x: Int64) { unsafe { asm!(\"mov rax, \${x}\") } }")
        @Expect(diag2.GetErrorCount() > 0u64, true)
    }
}
