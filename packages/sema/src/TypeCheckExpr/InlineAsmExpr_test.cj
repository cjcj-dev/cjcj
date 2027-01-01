package cjcj::sema.TypeCheckExpr

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine, GetDiagnoseCategory, SourceManager}
import cjcj::option.{ArchType, OSType}
import cjcj::parse.Parser
import cjcj::sema.*

private func makeSemaEnv(source: String, arch!: ArchType = ArchType.X86_64,
    os!: OSType = OSType.LINUX): (Package, TypeChecker, DiagnosticEngine, ASTContext) {
    let diag = DiagnosticEngine()
    let parser = Parser(source, diag, SourceManager()).EnableCustomAnno()
    let file = parser.ParseTopLevel()
    let pkg = Package("asm_sema_test")
    file.curPackage = pkg
    pkg.files.add(file)
    let ctx = ASTContext(pkg)
    let collector = Collector()
    collector.BuildSymbolTable(ctx, pkg, Some(diag), buildTrie: false)

    let ci = CompilerInstance()
    ci.globalOptions.target.arch = arch
    ci.globalOptions.target.os = os
    ci.diag = diag
    let checker = TypeChecker(Some(ci))
    checker.impl.diag = Some(diag)
    return (pkg, checker, diag, ctx)
}

private func asmFunction(pkg: Package): FuncDecl {
    return (pkg.files[0].decls[0] as FuncDecl) ?? throw IllegalStateException("Expected asm fixture function")
}

private func firstStatement(pkg: Package): Node {
    let body = asmFunction(pkg).funcBody.flatMap({ fn => fn.body }) ??
        throw IllegalStateException("Expected asm fixture body")
    return body.body[0]
}

private func globalAsmDecl(pkg: Package): GlobalAsmDecl {
    return (pkg.files[0].decls[1] as GlobalAsmDecl) ?? throw IllegalStateException("Expected globalAsm after function")
}

private func checkFirstAsm(pkg: Package, checker: TypeChecker, ctx: ASTContext): InlineAsmExpr {
    let block = (firstStatement(pkg) as Block) ?? throw IllegalStateException("Expected unsafe block")
    let expr = (block.body[0] as Expr) ?? throw IllegalStateException("Expected expression in unsafe block")
    let _ = checker.Synthesize(ctx, expr)
    return ((expr.desugarExpr ?? expr) as InlineAsmExpr) ?? throw IllegalStateException("Expected inline asm")
}

private func asmPairSource(args: String): String {
    return """
func f() { unsafe { asm(${args}) } }
globalAsm(${args})
"""
}

private func hasDiagKind(diag: DiagnosticEngine, kind: DiagKindRefactor): Bool {
    let list = diag.GetCategoryDiagnostic(GetDiagnoseCategory(kind))
    for (d in list) {
        if (d.rKind == kind) { return true }
    }
    return false
}

@Test
class InlineAsmSemaTest {
    @TestCase
    func explicitRegistersRespectInputAndOutputLifetimes(): Unit {
        for (operands in [#"in("rax") 1i64, in("rax") 2i64"#, #"in("eax") 1i32, in("rax") 2i64"#,
            #"out("rax") _, in("rax") 2i64"#, #"lateout("rax") _, lateout("rax") _"#]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv("func f() { unsafe { asm(\"nop\", ${operands}) } }")
            let expr = checkFirstAsm(pkg, checker, ctx)
            @Expect(expr.GetTy().getOrThrow().IsInvalid())
            @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_invalid_operand))
            @Expect(expr.loweredConstraints.isEmpty())
        }
        let source = #"func f() { unsafe { asm("nop", in("rax") 1i64, lateout("rax") _) } }"#
        let (pkg, checker, diag, ctx) = makeSemaEnv(source)
        let expr = checkFirstAsm(pkg, checker, ctx)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(expr.loweredConstraints.startsWith("={rax},{rax}"))

        let bytes = #"func f() { unsafe { asm("nop", in("al") 1i8, in("ah") 2i8) } }"#
        let (bp, bc, bd, bx) = makeSemaEnv(bytes)
        @Expect(checkFirstAsm(bp, bc, bx).TyKind() == TypeKind.TYPE_UNIT)
        @Expect(bd.GetErrorCount(), 0u64)
    }

    @TestCase
    func wasmRejectsX86RegisterAndClobberConstraints(): Unit {
        let source = #"func f() { unsafe { asm("nop", in("rax") 1i64) } }"#
        let (pkg, checker, diag, ctx) = makeSemaEnv(source, arch: ArchType.WASM32, os: OSType.WASI)
        let expr = checkFirstAsm(pkg, checker, ctx)
        @Expect(expr.GetTy().getOrThrow().IsInvalid())
        @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_invalid_register))
        let clobber = #"func f() { unsafe { asm("nop", clobber_abi("C")) } }"#
        let (pkg2, checker2, diag2, ctx2) = makeSemaEnv(clobber, arch: ArchType.WASM32, os: OSType.WASI)
        @Expect(checkFirstAsm(pkg2, checker2, ctx2).GetTy().getOrThrow().IsInvalid())
        @Expect(hasDiagKind(diag2, DiagKindRefactor.sema_inline_asm_invalid_option))
    }

    @TestCase
    func globalAsmUsesBackendNamesBeforeAndAfterMangling(): Unit {
        let (pkg, checker, _, _) = makeSemaEnv("func f(x: Int32): Int32 { x }")
        let fn = asmFunction(pkg)
        fn.fullPackageName = "asmsym"
        fn.funcBody.getOrThrow().paramLists[0].params[0].SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32))
        fn.rawMangleName = "6asmsym1f_cache"
        @Expect(checker.GlobalAsmLinkageName(fn), "_CN6asmsym1fHi")
        fn.mangledName = "f"
        @Expect(checker.GlobalAsmLinkageName(fn), "_CN6asmsym1fHi")
        fn.rawMangleName = "_CN6asmsym1fHi"
        @Expect(checker.GlobalAsmLinkageName(fn), "_CN6asmsym1fHi")
        fn.EnableAttr(Attribute.C)
        @Expect(checker.GlobalAsmLinkageName(fn), "f")
        fn.DisableAttr(Attribute.C)
        fn.EnableAttr(Attribute.FOREIGN)
        @Expect(checker.GlobalAsmLinkageName(fn), "f")

        let field = VarDecl()
        field.identifier = SrcIdentifier("field")
        field.fullPackageName = "asmsym"
        field.EnableAttr(Attribute.STATIC)
        let owner = StructDecl()
        owner.identifier = SrcIdentifier("Box")
        owner.fullPackageName = "asmsym"
        field.outerDecl = owner
        @Expect(checker.GlobalAsmLinkageName(field), "_CN6asmsym3Box5fieldE")
    }

    @TestCase
    func rejectsUnquotedSemicolonsInInlineAndGlobalAsm(): Unit {
        let multiline = ##"#"// don't let this apostrophe hide a separator
nop; ret"#"##
        for (args in [#""nop; nop; ret""#, #""nop\nnop; ret""#, #""nop", "nop; ret""#, multiline]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv(asmPairSource(args), arch: ArchType.AARCH64, os: OSType.DARWIN)
            @Assert(diag.GetErrorCount(), 0u64)
            let decl = globalAsmDecl(pkg)
            @Expect(checkFirstAsm(pkg, checker, ctx).GetTy().getOrThrow().IsInvalid(), true)
            @Expect(checker.SynthesizeGlobalAsmDecl(ctx, decl).IsInvalid(), true)
            let kind = DiagKindRefactor.sema_inline_asm_invalid_template
            let errors = diag.GetCategoryDiagnostic(GetDiagnoseCategory(kind))
            @Assert(errors.size, 2)
            for (label in ["asm", "globalAsm"]) {
                @Expect(errors.any({ err => err.errorMessage.contains(label + #"("inst1", "inst2")"#) }), true)
            }
            for (err in errors) {
                @Expect(err.rKind == kind, true)
                @Expect(err.errorMessage.contains("';'"), true)
                @Expect(err.errorMessage.contains("Darwin"), true)
                @Expect(err.errorMessage.contains("\\n"), true)
            }
        }
    }

    @TestCase
    func acceptsSeparateTemplateArgumentsAndNewlines(): Unit {
        for (args in [#""nop", "ret""#, #""nop\nret""#]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv(asmPairSource(args), arch: ArchType.ARM64, os: OSType.DARWIN)
            let expr = checkFirstAsm(pkg, checker, ctx)
            let decl = globalAsmDecl(pkg)
            @Expect(expr.TyKind() == TypeKind.TYPE_UNIT, true)
            @Expect(checker.SynthesizeGlobalAsmDecl(ctx, decl).kind == TypeKind.TYPE_UNIT, true)
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(expr.loweredTemplate, "nop\nret")
            @Expect(decl.loweredAsm, "nop\nret")
        }
    }

    @TestCase
    func preservesQuotedSemicolonsButChecksAfterClosingQuote(): Unit {
        let data = #".ascii "a\";b""# + "\n.byte ';'"
        let (pkg, checker, diag, ctx) = makeSemaEnv(asmPairSource("#\"${data}\"#, options(att_syntax)"))
        let expr = checkFirstAsm(pkg, checker, ctx)
        let decl = globalAsmDecl(pkg)
        @Expect(expr.TyKind() == TypeKind.TYPE_UNIT, true)
        @Expect(checker.SynthesizeGlobalAsmDecl(ctx, decl).kind == TypeKind.TYPE_UNIT, true)
        @Expect(expr.loweredTemplate, data)
        @Expect(decl.loweredAsm, data)
        @Expect(diag.GetErrorCount(), 0u64)

        let bad = GlobalAsmDecl()
        bad.templates.add(#".ascii "a;b"; ret"#)
        @Expect(checker.SynthesizeGlobalAsmDecl(ctx, bad).IsInvalid(), true)
        @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_invalid_template), true)
    }

    @TestCase
    func wasm32KeepsNativeAssemblySyntax(): Unit {
        let src = """
func f() { unsafe { asm("nop") } }
globalAsm(".globl foo", "foo:", ".functype foo () -> ()", "end_function")
"""
        let (pkg, checker, diag, ctx) = makeSemaEnv(src, arch: ArchType.WASM32, os: OSType.WASI)
        let expr = checkFirstAsm(pkg, checker, ctx)
        let decl = globalAsmDecl(pkg)
        @Expect(expr.TyKind() == TypeKind.TYPE_UNIT, true)
        @Expect(expr.isIntelDialect, false)
        @Expect(expr.loweredConstraints, "~{memory}")
        @Expect(checker.SynthesizeGlobalAsmDecl(ctx, decl).kind == TypeKind.TYPE_UNIT, true)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(decl.loweredAsm, ".globl foo\nfoo:\n.functype foo () -> ()\nend_function")
    }

    @TestCase
    func templateOnlyAssemblyRequiresUnsafeAndPlainStrings(): Unit {
        let (pkg, checker, diag, ctx) = makeSemaEnv(#"func f() { asm("nop") }"#)
        let call = (firstStatement(pkg) as CallExpr) ?? throw IllegalStateException("Expected template-only asm call")
        @Expect(checker.Synthesize(ctx, call).IsInvalid())
        @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_requires_unsafe))

        for (args in ["", "x", #""mov rax, ${x}""#]) {
            let (p, tc, d, c) = makeSemaEnv("func f(x: Int64) { unsafe { asm(${args}) } }")
            @Assert(d.GetErrorCount(), 0u64)
            @Expect(checkFirstAsm(p, tc, c).GetTy().getOrThrow().IsInvalid())
            let kind = DiagKindRefactor.sema_inline_asm_invalid_template
            let errors = d.GetCategoryDiagnostic(GetDiagnoseCategory(kind))
            @Assert(errors.size, 1)
            @Expect(errors[0].rKind == kind)
            if (args.isEmpty()) {
                @Expect(errors[0].errorMessage.contains("'asm' requires at least one assembly template string"))
            }
        }
    }

    @TestCase
    func unboundAsmLowersInsideUnsafe(): Unit {
        let multiline = "\"\"\"\nnop\n\"\"\""
        for (literal in [#""nop""#, multiline, ##"#"nop"#"##, #"J"nop""#]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv("func f() { unsafe { asm(\n${literal}) } }")
            let expr = checkFirstAsm(pkg, checker, ctx)
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(expr.TestAttr(Attribute.UNSAFE))
            @Expect(expr.TyKind() == TypeKind.TYPE_UNIT)
            @Expect(expr.loweredTemplate, if (literal == multiline) { "nop\n" } else { "nop" })
        }
    }

    @TestCase
    func rejectsAsmOutsideUnsafe(): Unit {
        let src = """
func f(): Unit {
    asm("pause", options(nomem, nostack))
}
"""
        let (pkg, checker, diag, ctx) = makeSemaEnv(src)
        let asmExpr = (firstStatement(pkg) as InlineAsmExpr) ?? throw IllegalStateException("Expected inline asm")
        let resTy = checker.SynthesizeInlineAsmExpr(ctx, asmExpr)
        @Expect(resTy.IsInvalid(), true)
        @Expect(diag.GetErrorCount() > 0u64, true)
        @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_requires_unsafe), true)
    }

    @TestCase
    func allowsPrimitivesCPointerAndCFuncInsideUnsafe(): Unit {
        let diag = DiagnosticEngine()
        let ci = CompilerInstance()
        ci.globalOptions.target.arch = ArchType.X86_64
        ci.globalOptions.target.os = OSType.LINUX
        ci.diag = diag
        let checker = TypeChecker(Some(ci))
        checker.impl.diag = Some(diag)
        let tm = checker.impl.typeManager

        let pkg = Package("asm_valid")
        let ctx = ASTContext(pkg)

        let asmExpr = InlineAsmExpr()
        asmExpr.EnableAttr(Attribute.UNSAFE)
        asmExpr.templates.add("add {0}, {1}")
        asmExpr.templates.add("mov {ptr}, {0}")

        let inVar = VarDecl()
        inVar.identifier = SrcIdentifier("a", "a", INVALID_POSITION, INVALID_POSITION, false)
        inVar.isVar = true
        inVar.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))

        let outVar = VarDecl()
        outVar.identifier = SrcIdentifier("b", "b", INVALID_POSITION, INVALID_POSITION, false)
        outVar.isVar = true
        outVar.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))

        let ptrVar = VarDecl()
        ptrVar.identifier = SrcIdentifier("p", "p", INVALID_POSITION, INVALID_POSITION, false)
        ptrVar.isVar = false
        ptrVar.SetTy(tm.GetPointerTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT8)))

        let cfnVar = VarDecl()
        cfnVar.identifier = SrcIdentifier("cfn", "cfn", INVALID_POSITION, INVALID_POSITION, false)
        cfnVar.isVar = false
        let cfnCfg = FuncTyConfig()
        cfnCfg.isC = true
        cfnVar.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfnCfg))

        let op0 = AsmOperand()
        op0.kind = AsmOperandKind.INLATEOUT
        op0.regSpec = "reg"
        let r0 = RefExpr()
        r0.ref.target = Some(outVar)
        r0.SetTy(outVar.GetTy().getOrThrow())
        op0.inExpr = Some(r0)

        let op1 = AsmOperand()
        op1.kind = AsmOperandKind.IN
        op1.regSpec = "reg"
        let r1 = RefExpr()
        r1.ref.target = Some(inVar)
        r1.SetTy(inVar.GetTy().getOrThrow())
        op1.inExpr = Some(r1)

        let op2 = AsmOperand()
        op2.name = "ptr"
        op2.kind = AsmOperandKind.IN
        op2.regSpec = "reg"
        let r2 = RefExpr()
        r2.ref.target = Some(ptrVar)
        r2.SetTy(ptrVar.GetTy().getOrThrow())
        op2.inExpr = Some(r2)

        let op3 = AsmOperand()
        op3.kind = AsmOperandKind.IN
        op3.regSpec = "rax"
        let r3 = RefExpr()
        r3.ref.target = Some(cfnVar)
        r3.SetTy(cfnVar.GetTy().getOrThrow())
        op3.inExpr = Some(r3)

        asmExpr.operands.add(op0)
        asmExpr.operands.add(op1)
        asmExpr.operands.add(op2)
        asmExpr.operands.add(op3)
        asmExpr.optionEntries.add(AsmOptionEntry("nomem", INVALID_POSITION))
        asmExpr.optionEntries.add(AsmOptionEntry("nostack", INVALID_POSITION))
        asmExpr.optionEntries.add(AsmOptionEntry("preserves_flags", INVALID_POSITION))

        let ty = checker.SynthesizeInlineAsmExpr(ctx, asmExpr)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(ty.kind == TypeKind.TYPE_UNIT, true)
        @Expect(asmExpr.isIntelDialect, true)
        @Expect(asmExpr.loweredTemplate, "add \${0}, \${2}\nmov \${3}, \${0}")
        @Expect(asmExpr.loweredConstraints, "=r,0,r,r,{rax}")
    }

    @TestCase
    func rejectsManagedClassRefAndManagedStructAndRawArrayAndClosure(): Unit {
        let diag = DiagnosticEngine()
        let ci = CompilerInstance()
        ci.globalOptions.target.arch = ArchType.X86_64
        ci.diag = diag
        let checker = TypeChecker(Some(ci))
        checker.impl.diag = Some(diag)
        let tm = checker.impl.typeManager
        let pkg = Package("asm_zgc_guard")
        let ctx = ASTContext(pkg)

        // 1. Class ref
        let clsDecl = ClassDecl()
        clsDecl.identifier = SrcIdentifier("Boxed", "Boxed", INVALID_POSITION, INVALID_POSITION, false)
        let clsTy = tm.GetClassTy(clsDecl)

        // 2. Struct containing managed class ref
        let wrapperDecl = StructDecl()
        wrapperDecl.identifier = SrcIdentifier("ManagedWrap", "ManagedWrap", INVALID_POSITION, INVALID_POSITION, false)
        let body = StructBody()
        let field = VarDecl()
        field.identifier = SrcIdentifier("inner", "inner", INVALID_POSITION, INVALID_POSITION, false)
        field.SetTy(clsTy)
        body.decls.add(field)
        wrapperDecl.body = Some(body)
        let wrapperTy = tm.GetStructTy(wrapperDecl)

        // 3. std.core.String struct
        let strDecl = StructDecl()
        strDecl.fullPackageName = "std.core"
        strDecl.identifier = SrcIdentifier("String", "String", INVALID_POSITION, INVALID_POSITION, false)
        let strTy = tm.GetStructTy(strDecl)

        // 4. RawArray (ArrayTy)
        let rawArrTy = tm.GetArrayTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64), 1u64)

        // 5. Non-C closure FuncTy
        let closureTy = tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))

        // The reference is in the constructor payload, not in the enum's type arguments.
        let enumDecl = EnumDecl()
        enumDecl.identifier = SrcIdentifier("Payload")
        let enumTy = tm.GetEnumTy(enumDecl)
        let ctor = FuncDecl()
        ctor.SetTy(tm.GetFunctionTy([clsTy], enumTy))
        enumDecl.constructors.add(ctor)

        let badTys: Array<Ty> = [clsTy, wrapperTy, strTy, rawArrTy, closureTy, enumTy]
        for (badTy in badTys) {
            let localDiag = DiagnosticEngine()
            checker.impl.diag = Some(localDiag)
            let asmExpr = InlineAsmExpr()
            asmExpr.EnableAttr(Attribute.UNSAFE)
            asmExpr.templates.add("mov rax, {0}")
            let op = AsmOperand()
            op.kind = AsmOperandKind.IN
            op.regSpec = "reg"
            let e = RefExpr()
            e.SetTy(badTy)
            let v = VarDecl()
            v.identifier = SrcIdentifier("x", "x", INVALID_POSITION, INVALID_POSITION, false)
            v.SetTy(badTy)
            e.ref.target = Some(v)
            op.inExpr = Some(e)
            asmExpr.operands.add(op)

            let resTy = checker.SynthesizeInlineAsmExpr(ctx, asmExpr)
            @Expect(resTy.IsInvalid(), true)
            let kind = DiagKindRefactor.sema_inline_asm_invalid_operand_type
            @Expect(hasDiagKind(localDiag, kind), true)
            if (badTy is EnumTy) {
                for (d in localDiag.GetCategoryDiagnostic(GetDiagnoseCategory(kind)) where d.rKind == kind) {
                    @Expect(d.GetErrorMessage().contains("managed GC reference"))
                }
            }
        }
    }

    @TestCase
    func rejectsInvalidRegisterInvalidOptionAndBadTemplate(): Unit {
        let diag = DiagnosticEngine()
        let ci = CompilerInstance()
        ci.globalOptions.target.arch = ArchType.X86_64
        ci.diag = diag
        let checker = TypeChecker(Some(ci))
        checker.impl.diag = Some(diag)
        let ctx = ASTContext(Package("asm_neg"))

        // Invalid register name "r99"
        let badReg = InlineAsmExpr()
        badReg.EnableAttr(Attribute.UNSAFE)
        badReg.templates.add("nop")
        let op = AsmOperand()
        op.kind = AsmOperandKind.OUT
        op.regSpec = "r99"
        op.isWildcardOut = true
        badReg.operands.add(op)
        let ty1 = checker.SynthesizeInlineAsmExpr(ctx, badReg)
        @Expect(ty1.IsInvalid(), true)
        @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_invalid_register), true)

        // Invalid option "bogus"
        let diag2 = DiagnosticEngine()
        checker.impl.diag = Some(diag2)
        let badOpt = InlineAsmExpr()
        badOpt.EnableAttr(Attribute.UNSAFE)
        badOpt.templates.add("nop")
        badOpt.optionEntries.add(AsmOptionEntry("bogus", INVALID_POSITION))
        let ty2 = checker.SynthesizeInlineAsmExpr(ctx, badOpt)
        @Expect(ty2.IsInvalid(), true)
        @Expect(hasDiagKind(diag2, DiagKindRefactor.sema_inline_asm_invalid_option), true)

        // Pure without nomem/readonly
        let diag3 = DiagnosticEngine()
        checker.impl.diag = Some(diag3)
        let badPure = InlineAsmExpr()
        badPure.EnableAttr(Attribute.UNSAFE)
        badPure.templates.add("nop")
        badPure.optionEntries.add(AsmOptionEntry("pure", INVALID_POSITION))
        let ty3 = checker.SynthesizeInlineAsmExpr(ctx, badPure)
        @Expect(ty3.IsInvalid(), true)
        @Expect(hasDiagKind(diag3, DiagKindRefactor.sema_inline_asm_invalid_option), true)

        // Bad template placeholder {missing}
        let diag4 = DiagnosticEngine()
        checker.impl.diag = Some(diag4)
        let badTpl = InlineAsmExpr()
        badTpl.EnableAttr(Attribute.UNSAFE)
        badTpl.templates.add("mov rax, {missing}")
        let ty4 = checker.SynthesizeInlineAsmExpr(ctx, badTpl)
        @Expect(ty4.IsInvalid(), true)
        @Expect(hasDiagKind(diag4, DiagKindRefactor.sema_inline_asm_invalid_template), true)
    }

    @TestCase
    func supportsAArch64RegistersNoreturnClobberAbiAndGlobalAsm(): Unit {
        let diag = DiagnosticEngine()
        let ci = CompilerInstance()
        ci.globalOptions.target.arch = ArchType.AARCH64
        ci.globalOptions.target.os = OSType.LINUX
        ci.diag = diag
        let checker = TypeChecker(Some(ci))
        checker.impl.diag = Some(diag)
        let ctx = ASTContext(Package("asm_a64"))

        // AArch64 vreg + explicit x0 + clobber_abi("C") excludes x0 from clobbers
        let a64 = InlineAsmExpr()
        a64.EnableAttr(Attribute.UNSAFE)
        a64.templates.add("add {0}, {0}, #1")
        let op = AsmOperand()
        op.kind = AsmOperandKind.OUT
        op.regSpec = "x0"
        op.isWildcardOut = true
        a64.operands.add(op)
        a64.clobberAbis.add(AsmClobberAbiEntry("C", INVALID_POSITION))
        let ty = checker.SynthesizeInlineAsmExpr(ctx, a64)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(ty.kind == TypeKind.TYPE_UNIT, true)
        @Expect(a64.isIntelDialect, false)
        @Expect(a64.loweredConstraints.contains("~{x1}"), true)
        @Expect(a64.loweredConstraints.contains("~{x0}"), false)
        @Expect(a64.loweredConstraints.contains("~{cc}"), true)
        @Expect(a64.loweredConstraints.contains("~{memory}"), true)

        // noreturn returns Nothing
        let nr = InlineAsmExpr()
        nr.EnableAttr(Attribute.UNSAFE)
        nr.templates.add("brk #0")
        nr.optionEntries.add(AsmOptionEntry("noreturn", INVALID_POSITION))
        let nrTy = checker.SynthesizeInlineAsmExpr(ctx, nr)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(nrTy.kind == TypeKind.TYPE_NOTHING, true)

        // x86_64 globalAsm wraps Intel dialect
        ci.globalOptions.target.arch = ArchType.X86_64
        let gasm = GlobalAsmDecl()
        gasm.templates.add(".globl foo")
        gasm.templates.add("foo:")
        gasm.templates.add("mov rax, {0}")
        gasm.templates.add("ret")
        let cop = AsmOperand()
        cop.kind = AsmOperandKind.CONST
        let lit = LitConstExpr(LitConstKind.INTEGER, "77")
        lit.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
        cop.inExpr = Some(lit)
        gasm.operands.add(cop)
        let gTy = checker.SynthesizeGlobalAsmDecl(ctx, gasm)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(gTy.kind == TypeKind.TYPE_UNIT, true)
        @Expect(gasm.loweredAsm, ".intel_syntax noprefix\n.globl foo\nfoo:\nmov rax, 77\nret\n.att_syntax")
    }

    @TestCase
    func registerNumbersRejectLeadingZeros(): Unit {
        for ((operand, valid) in [(#"in("xmm01") 1.0f64"#, false), (#"in("r08d") 1i32"#, false),
            (#"in("xmm0") 1.0f64"#, true), (#"in("xmm1") 1.0f64"#, true), (#"in("xmm10") 1.0f64"#, true),
            (#"in("r8d") 1i32"#, true)]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv("func f() { unsafe { asm(\"nop\", ${operand}) } }")
            @Assert(diag.GetErrorCount(), 0u64)
            checkFirstAsm(pkg, checker, ctx)
            @Expect(hasDiagKind(diag, DiagKindRefactor.sema_inline_asm_invalid_register), !valid)
        }
    }

    @TestCase
    func templatesPreserveNonAsciiBytes(): Unit {
        let (pkg, checker, diag, ctx) = makeSemaEnv(asmPairSource("\"# é 中文\""))
        let expr = checkFirstAsm(pkg, checker, ctx)
        let decl = globalAsmDecl(pkg)
        checker.SynthesizeGlobalAsmDecl(ctx, decl)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(expr.loweredTemplate.contains("# é 中文"))
        @Expect(decl.loweredAsm.contains("# é 中文"))
    }

    @TestCase
    func constOperandsEvaluateNot(): Unit {
        for ((source, expected) in [("!1i64", "-2"), ("!0u8", "255"), ("!true", "0")]) {
            let (pkg, checker, diag, ctx) = makeSemaEnv(
                "func f() { unsafe { asm(\"mov rax, {0}\", const ${source}) } }")
            let expr = checkFirstAsm(pkg, checker, ctx)
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(expr.operands[0].constEvalValue, Some(expected))
        }
    }

    @TestCase
    func compoundModuloIsAFieldOperator(): Unit {
        @Expect(IsFieldOperator("%="))
        @Expect(!IsFieldOperator("%/"))
    }

    @TestCase
    func arrayElementLimitUsesTargetPointerWidth(): Unit {
        for ((arch, errors) in [(ArchType.WASM32, 0u64), (ArchType.X86_64, 1u64)]) {
            let (pkg, checker, diag, _) = makeSemaEnv("let data = 1", arch: arch)
            let native = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT_NATIVE)
            pkg.files[0].decls[0].SetTy(ArrayTy(VArrayTy(native, 268435456), 1))
            checker.impl.CheckArrayElementSizeLimit(pkg)
            @Expect(diag.GetErrorCount(), errors)
        }
    }
}
