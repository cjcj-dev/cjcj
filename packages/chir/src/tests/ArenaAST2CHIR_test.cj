package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.bchir.{BCHIR, BCHIRInterpreter, BCHIRLinker, CHIR2BCHIR, IResult, InterpreterValue}
import cjcj::chir.opt.ArenaUpdateMemberVarPath
import cjcj::chir.ser.{ArenaTestWireBytes, ChirArenaDeserializer, ChirArenaSerializer}
import cjcj::chir.translate.{ArenaAST2CHIR, ArenaAST2CHIRBuildResult, ArenaASTBody, ArenaASTFixture,
    ArenaASTShape, VerifyArenaASTTerminators}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.{ASTMode, ArrayExpr, ArrayTy, Attribute as AstAttr, CallExpr, CallKind, ClassBody, ClassDecl,
    ClassTy, ConstPattern, CreateArrayLit, CreateAssignExpr, CreateBinaryExpr, CreateCallExpr,
    CreateFuncArg, CreateFuncBody, CreateFuncDecl, CreateFuncParamList, CreateIfExpr, CreateRefExpr, CreateRefType,
    CreateReturnExpr, CreateTupleAccess, CreateTupleLit, EnumDecl, EnumPattern, EnumTy, ExclaveExpr, Expr,
    File as AstFile, ForInExpr, FuncArg, FuncDecl, FuncParam, FuncParamList, FuncTy, Generic, GenericParamDecl,
    GenericsTy, InterfaceBody, InterfaceDecl, InterfaceTy, JumpExpr, LambdaExpr, MatchCase, MatchCaseOther, MatchExpr,
    MemberAccess, Node, NothingTy, Package as AstPackage, Pattern, Position as AstPosition, RangeExpr, RefExpr,
    SpawnExpr, SrcIdentifier, StructBody, StructDecl, StructTy, SubscriptExpr, ThrowExpr, TokenKind, TryExpr, TupleTy,
    TypeKind as AstTypeKind, UnaryExpr, VArrayTy, ExtendDecl, IntersectionTy, UnionTy, VarDecl, VarPattern, WhileExpr,
    WildcardExpr, WildcardPattern}
import cjcj::basic.{Diagnostic, DiagnosticEngine, DiagnosticHandler, DiagHandlerKind, DiagKindRefactor,
    Linkage as BasicLinkage, LinkageToInt as BasicLinkageToInt}
import cjcj::sema.TypeManager
import cjcj::sema.Desugar.AfterTypeCheck.DesugarRangeExpr
import cjcj::option.OptimizationFlag
import cjcj::utils.OverflowStrategy

private class DependencyCycleHandler <: DiagnosticHandler {
    var stackDepth: Int64 = 0

    init(diag: DiagnosticEngine) { super(diag, DiagHandlerKind.HANDLER) }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        if (diagnostic.rKind == DiagKindRefactor.chir_file_might_circular_dependency) {
            stackDepth = Exception().getStackTrace().size
        }
    }
}

private func BuildNative(f: ArenaASTFixture, workers!: Int64 = 1): ArenaAST2CHIRBuildResult {
    let result = f.Lowerer().BuildArenaPackageWithStats(f.ast, workers: workers)
    for (body in result.arena.ToWirePackage().functions) { body.Freeze(verify: true) }
    return result
}

private func ArenaASTRun(f: ArenaASTFixture, pkg: ChirArenaPackage, name: String): IResult {
    let code = BCHIR()
    CHIR2BCHIR.CompilePackage(pkg.ToWirePackage(), code, f.sources)
    let linked = BCHIRLinker().Run(ArrayList<BCHIR>([code]))
    let cells = linked.GetLinkedByteCode()
    let diag = DiagnosticEngine()
    diag.SetSourceManager(f.sources)
    for (i in 0..cells.Size()) {
        if (cells.GetMangledNameAnnotation(i) == name && cells.Get(i) == OpCodeIndex(OpCode.FRAME)) {
            return BCHIRInterpreter(linked, diag).Run(baseIndex: i)
        }
    }
    throw IllegalStateException("BCHIR function was not linked")
}

func ArenaASTExecuteValue(f: ArenaASTFixture, pkg: ChirArenaPackage, name: String): InterpreterValue {
    if (let ISuccess(value) <- ArenaASTRun(f, pkg, name)) { return value }
    throw IllegalStateException("BCHIR execution failed")
}

func ArenaASTExecute(f: ArenaASTFixture, pkg: ChirArenaPackage, name: String): Int64 {
    return ArenaASTExecuteValue(f, pkg, name).GetInt()
}

@Test
class ArenaAST2CHIRTest {
    @TestCase
    func unusedImportedSignaturesDoNotScheduleOptionalBodies(): Unit {
        let f = ArenaASTFixture()
        let lower = ArenaAST2CHIR(f.sources,
            directImportedPkgs: ArrayList<AstPackage>([AstPackage("provider")]), chirOptOverO2: true)
        let getter = f.Add("getter", [f.Integer(1)], f.intTy)
        let frozen = f.Add("frozen", [f.Integer(2)], f.intTy)
        let constant = f.Add("constant", [f.Integer(3)], f.intTy)
        for (fn in [getter, frozen, constant]) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.fullPackageName = "provider"
        }
        getter.isInline = true
        frozen.isFrozen = true
        constant.isConst = true
        @Expect(!lower.NeedsImportedFunctionBody(getter))
        @Expect(!lower.NeedsImportedFunctionBody(frozen))
        @Expect(lower.NeedsImportedFunctionBody(constant))
    }

    @TestCase
    func inlineSourceRequiresDirectDependencies(): Unit {
        let f = ArenaASTFixture()
        let leaf = f.Add("leaf", [f.Integer(1)], f.intTy)
        let wrapper = f.Add("wrapper", [f.Call(leaf, f.intTy, [])], f.intTy)
        let simple = f.Add("simple", [f.Integer(2)], f.intTy)
        let builderType = ClassDecl()
        builderType.fullPackageName = "pkgC"
        let field = VarDecl()
        field.fullPackageName = "pkgB"
        field.SetTy(ClassTy("Builder", builderType, []))
        let read = f.Add("read", [CreateRefExpr(field), f.Integer(3)], f.intTy)
        let owner = ClassDecl()
        owner.body = ClassBody()
        let initialized = VarDecl()
        initialized.initializer = f.Call(leaf, f.intTy, [])
        owner.GetMemberDecls().add(initialized)
        let ctor = f.Add("init", [], f.unitTy)
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        ctor.outerDecl = owner
        for (fn in [leaf, wrapper, simple, read, ctor]) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.isUsedImports = true
            fn.isInline = true
            fn.fullPackageName = "pkgB"
        }
        leaf.fullPackageName = "pkgC"
        let lower = { direct: Array<AstPackage> =>
            ArenaAST2CHIR(f.sources,
                directImportedPkgs: ArrayList<AstPackage>(direct), chirOptOverO2: true)
        }
        let indirect = lower([AstPackage("pkgB")])
        @Expect(indirect.IsSrcCodeImportedGlobalDecl(simple))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(wrapper))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(read))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(ctor))
        @Expect(!indirect.IsSrcCodeImportedGlobalDecl(leaf))
        let direct = lower([AstPackage("pkgB"), AstPackage("pkgC")])
        @Expect(direct.IsSrcCodeImportedGlobalDecl(wrapper))
        @Expect(direct.IsSrcCodeImportedGlobalDecl(read))
        @Expect(direct.IsSrcCodeImportedGlobalDecl(ctor))
    }

    @TestCase
    func inlineSourceChecksResolvedCallsAndCompositeTypes(): Unit {
        let f = ArenaASTFixture()
        let leaf = f.Add("leaf", [f.Integer(1)], f.intTy)
        leaf.fullPackageName = "pkgC"
        let base = f.Add("base", [f.Integer(2)], f.intTy)
        base.fullPackageName = "pkgB"
        let call = (f.Call(base, f.intTy, []) as CallExpr).getOrThrow()
        call.resolvedFunction = leaf
        let wrapper = f.Add("wrapper", [call], f.intTy)
        wrapper.isConst = true

        let hidden = ClassDecl()
        hidden.fullPackageName = "pkgC"
        let hiddenTy = ClassTy("Hidden", hidden, [])
        let ext = ExtendDecl()
        ext.fullPackageName = "pkgB"
        ext.extendedType = CreateRefType(hidden, hiddenTy)
        let method = f.Add("method", [f.Integer(3)], f.intTy)
        method.outerDecl = ext
        let union = f.Add("unionArg", [], f.unitTy, params: [f.Parameter("x", UnionTy([f.intTy, hiddenTy]))])
        let intersection = f.Add("intersectionArg", [], f.unitTy,
            params: [f.Parameter("x", IntersectionTy([f.intTy, hiddenTy]))])

        let owner = ClassDecl()
        owner.fullPackageName = "pkgB"
        owner.body = ClassBody()
        let nodeTy = ClassTy("Node", owner, [f.intTy])
        let next = VarDecl()
        next.SetTy(nodeTy)
        owner.GetMemberDecls().add(next)
        let recursive = f.Add("recursive", [], f.unitTy, params: [f.Parameter("x", nodeTy)])
        let functions = [wrapper, method, union, intersection, recursive]
        for (fn in functions) {
            fn.EnableAttr(AstAttr.IMPORTED)
            fn.isUsedImports = true
            fn.isInline = true
            fn.fullPackageName = "pkgB"
        }
        for (direct in [false, true]) {
            let imports = ArrayList<AstPackage>([AstPackage("pkgB")])
            if (direct) { imports.add(AstPackage("pkgC")) }
            let lower = ArenaAST2CHIR(f.sources,
                directImportedPkgs: imports, chirOptOverO2: true)
            @Expect(lower.NeedsImportedFunctionBody(wrapper))
            for (fn in functions) {
                @Expect(lower.IsSrcCodeImportedGlobalDecl(fn), direct || fn == recursive)
            }
        }
    }

    @TestCase
    func preparedArkTSWrapperExecutesAsManagedFunction(): Unit {
        let f = ArenaASTFixture()
        let wrapper = f.Add("wrapper", [f.Integer(42)], f.intTy)
        wrapper.EnableAttr(AstAttr.FOREIGN)
        wrapper.EnableAttr(AstAttr.ARKTS_FUNCTION_WRAPPER)
        f.Add("caller", [f.Call(wrapper, f.intTy, [])], f.intTy)
        let arena = BuildNative(f).arena
        @Expect(wrapper.TestAttr(AstAttr.FOREIGN), true)
        @Expect(ArenaASTExecute(f, arena, "caller"), 42)
    }

    @TestCase
    func hasThisWrapperUsesCheckedBodySignature(): Unit {
        let f = ArenaASTFixture()
        let wrapper = f.Add("withThis", [f.Integer(7)], f.intTy)
        wrapper.EnableAttr(AstAttr.ARKTS_HAS_THIS)
        wrapper.SetTy(f.boolTy)
        wrapper.funcBody.getOrThrow().resolvedMode = ASTMode.FULL
        let lower = ArenaAST2CHIR(f.sources, localSlots: true, chirWFC: true)
        let arena = lower.BuildArenaPackage(f.ast)
        let symbol = lower.GetGlobalCache().Get(wrapper).FunctionId().getOrThrow()
        let sig = arena.typeArena.ReadFunction(symbol).signature
        @Expect(arena.typeArena.ReadType(sig).modal, UInt8(ModalInfo(CHIRMode.MUST).HashIndex()))
        @Expect(wrapper.GetTy().getOrThrow(), f.boolTy)
        @Expect(ArenaASTExecute(f, arena, "withThis"), 7)
    }

    private func Shape(f: ArenaASTFixture, name: String): Unit {
        let native = BuildNative(f).arena
        let legacy = f.IncrementalArena()
        @Expect(ArenaASTShape(ArenaASTBody(native, name)), ArenaASTShape(ArenaASTBody(legacy, name)))
    }

    @TestCase
    func publishDirectBodyPreservesDefinitionLinkage(): Unit {
        let f = ArenaASTFixture()
        let stubParam = f.Parameter("input", f.intTy)
        let stubParams = CreateFuncParamList(ArrayList<FuncParam>([stubParam]), None)
        let stubType = FuncTy([f.intTy], f.intTy)
        let stubBody = CreateFuncBody(ArrayList<FuncParamList>([stubParams]), None, None, Some(stubType))
        let stubDecl = CreateFuncDecl("identity", Some(stubBody), None)
        stubDecl.EnableAttr(AstAttr.FOREIGN)
        stubDecl.linkage = BasicLinkage.EXTERNAL_WEAK
        f.Publish(stubDecl, "identity")

        let param = f.Parameter("input", f.intTy)
        let decl = f.Add("identity", [CreateRefExpr(param)], f.intTy, params: [param])
        decl.linkage = BasicLinkage.INTERNAL
        let lower = f.Lowerer()
        let stats = lower.BuildArenaPackageWithStats(f.ast)
        @Assert(stats.directTranslatedCount > 0)

        let cache = lower.GetGlobalCache()
        let stub = cache.Get(stubDecl).FunctionId().getOrThrow()
        let id = cache.Get(decl).FunctionId().getOrThrow()
        let types = stats.arena.typeArena
        @Assert(stub, id)
        @Assert(types.ReadFunction(id).defaultHelpers.len, 1u32)
        @Assert(stats.arena.HasBody(id))
        @Assert(!ArenaOptAttr(types.ReadFunction(id).attrBits, types.ReadFunction(id).attrHigh, Attribute.IMPORTED))
        @Expect(types.ReadFunction(id).linkage, UInt8(BasicLinkageToInt(BasicLinkage.INTERNAL)))
    }

    @TestCase
    func lptBodySchedulingPreservesWireAndTextAcrossUnevenSizes(): Unit {
        let build = { jobs: Int64 =>
            let f = ArenaASTFixture()
            let leaf = f.Add("leaf", [f.Integer(7)], f.intTy)
            for (i in 0..79) {
                let nodes = Array<Node>(Int64(i % 17 + 1), { j =>
                    let call = f.Call(leaf, f.intTy, [])
                    f.Binary(TokenKind.ADD, call, f.Integer(i * 100 + j))
                })
                f.Add("body${i}", nodes, f.intTy)
            }
            f.Add("tail", [f.Integer(42)], f.intTy)
            let arena = BuildNative(f, workers: jobs).arena
            (ArenaTestWireBytes(arena), ChirArenaPrinter.PrintPackage(arena.ToWirePackage()))
        }
        let (wire, text) = build(1)
        let (parallelWire, parallelText) = build(8)
        @Expect(wire == parallelWire)
        @Expect(text, parallelText)
    }

    @TestCase
    func compactArithmeticPreservesExecutionAndNames(): Unit {
        let f = ArenaASTFixture()
        f.Add("product", [f.Binary(TokenKind.MUL, f.Integer(6), f.Integer(7))], f.intTy)
        let arena = BuildNative(f).arena
        let body = ArenaASTBody(arena, "product")
        let text = ChirArenaPrinter.PrintPackage(arena.ToWirePackage())
        let bytes = ArenaTestWireBytes(arena)
        @Expect(text.contains("%0"))
        @Expect(text.contains("#0"))
        let count = body.ValueCount()
        body.Unfreeze()
        let root = body.RootGroup()
        let entry = body.ReadGroup(root).entry
        let term = body.ReadBlock(entry).lastExpr
        for (_ in 0..body.ExprCount()) {
            let tmp = body.CreateValue(ARENA_LOCAL, ARENA_INVALID_ID)
            let unused = body.InsertBefore(term, ExprKind.GET_EXCEPTION, [], result: tmp)
            body.RemoveExpr(unused)
        }
        @Assert(body.Compact())
        @Expect(body.ValueCount(), count)
        ChirArenaVerifier.Verify(body)
        @Expect(ChirArenaPrinter.PrintPackage(arena.ToWirePackage()), text)
        @Expect(ArenaTestWireBytes(arena) == bytes)
        @Expect(ArenaASTExecute(f, arena, "product"), 42)
    }

    @TestCase
    func arithmeticProducesEquivalentBCHIR(): Unit {
        let f = ArenaASTFixture()
        let product = f.Binary(TokenKind.MUL, f.Integer(6), f.Integer(7))
        f.Add("arithmetic", [product], f.intTy)
        Shape(f, "arithmetic")
        let arena = BuildNative(f).arena
        @Expect(ArenaASTExecute(f, arena, "arithmetic"), 42)
        @Expect(ArenaASTExecute(f, f.IncrementalArena(), "arithmetic"), 42)
    }

    @TestCase
    func integerBitwiseOpsMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let shifted = f.Binary(TokenKind.LSHIFT, f.Integer(2), f.Integer(3))
        let masked = f.Binary(TokenKind.BITAND, shifted, f.Integer(31))
        f.Add("bitwise", [f.Binary(TokenKind.BITXOR, masked, f.Integer(6))], f.intTy)
        Shape(f, "bitwise")
    }

    @TestCase
    func unaryParameterMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let parameter = f.Parameter("input", f.intTy)
        let neg = UnaryExpr()
        neg.op = TokenKind.SUB
        neg.expr = CreateRefExpr(parameter)
        neg.SetTy(f.intTy)
        f.Add("negate", [neg], f.intTy, params: [parameter])
        Shape(f, "negate")
    }

    @TestCase
    func shortCircuitAndUsesTheRightHandSideOnlyOnTheTrueEdge(): Unit {
        let f = ArenaASTFixture()
        let lhs = f.Parameter("enabled", f.boolTy)
        let conjunction = f.Binary(TokenKind.AND, CreateRefExpr(lhs), f.Boolean(true), ty: Some(f.boolTy))
        f.Add("short_circuit", [conjunction], f.boolTy, params: [lhs])
        let fallback = f.Parameter("fallback", f.boolTy)
        let disjunction = f.Binary(TokenKind.OR, CreateRefExpr(fallback), f.Boolean(false), ty: Some(f.boolTy))
        f.Add("short_or", [disjunction], f.boolTy, params: [fallback])
        Shape(f, "short_circuit")
        Shape(f, "short_or")
    }

    @TestCase
    func explicitReturnMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let exit = CreateReturnExpr(f.Integer(13))
        exit.SetTy(NothingTy())
        f.Add("returns", [exit], f.intTy)
        Shape(f, "returns")
    }

    @TestCase
    func tupleAndFieldMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let ty = TupleTy([f.intTy, f.boolTy])
        let tuple = CreateTupleLit(ArrayList<Expr>([f.Integer(8), f.Boolean(false)]), ty)
        let field = CreateTupleAccess(tuple, 0, indexTy: Some(f.intTy))
        f.Add("field", [field], f.intTy)
        Shape(f, "field")
    }

    @TestCase
    func ifElseMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let cond = f.Parameter("choose", f.boolTy)
        let branch = CreateIfExpr(CreateRefExpr(cond), f.Block([f.Integer(3)], f.intTy),
            Some(f.Block([f.Integer(5)], f.intTy)), Some(f.intTy))
        f.Add("choose", [branch], f.intTy, params: [cond])
        Shape(f, "choose")
    }

    @TestCase
    func whileWithBreakMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let loop = WhileExpr()
        loop.SetTy(f.unitTy)
        loop.condExpr = f.Boolean(true)
        let stop = JumpExpr()
        stop.isBreak = true
        stop.refLoop = loop
        stop.SetTy(NothingTy())
        loop.body = f.Block([stop], f.unitTy)
        f.Add("loop", [loop, f.Integer(4)], f.intTy)
        Shape(f, "loop")
    }

    @TestCase
    func directCallsAndOverloadSelectionMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let a = f.Parameter("arg", f.intTy)
        let integer = f.Add("choose_int", [CreateRefExpr(a)], f.intTy, params: [a])
        let b = f.Parameter("arg", f.boolTy)
        f.Add("choose_bool", [CreateRefExpr(b)], f.boolTy, params: [b])
        f.Add("selected", [f.Call(integer, f.intTy, [f.Integer(41)])], f.intTy)
        Shape(f, "selected")
        let arena = BuildNative(f).arena
        @Expect(ArenaASTExecute(f, arena, "selected"), 41)
    }

    @TestCase
    func explicitGenericCallMatchesLegacyInstantiation(): Unit {
        let f = ArenaASTFixture()
        AddGenericCall(f)
        Shape(f, "identity")
        Shape(f, "instantiate")
    }

    private func AddGenericCall(f: ArenaASTFixture): Unit {
        let paramDecl = GenericParamDecl()
        paramDecl.identifier = SrcIdentifier("T")
        paramDecl.mangledName = "_CN13arena_payload8identity1TE"
        let t = GenericsTy("T", paramDecl)
        paramDecl.SetTy(t)
        let generic = Generic()
        generic.typeParameters.add(paramDecl)
        let value = f.Parameter("value", t)
        let identity = f.Add("identity", [CreateRefExpr(value)], t, params: [value])
        identity.EnableAttr(AstAttr.GENERIC)
        identity.funcBody.getOrThrow().generic = generic
        let call = f.Call(identity, f.intTy, [f.Integer(17)]) as CallExpr
        let resolved = call.getOrThrow()
        let base = (resolved.baseFunc.getOrThrow() as RefExpr).getOrThrow()
        // Sema specializes the reference's function type and records its type arguments.
        base.SetTy(FuncTy([f.intTy], f.intTy))
        base.instTys.add(f.intTy)
        f.Add("instantiate", [resolved], f.intTy)
    }

    @TestCase
    func globalInitializationAndMutationMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let global = AddGlobalInitializer(f, f.Binary(TokenKind.ADD, f.Integer(40), f.Integer(2)))
        let assign = CreateAssignExpr(CreateRefExpr(global), f.Integer(43), Some(f.unitTy))
        f.Add("write_global", [assign, CreateRefExpr(global)], f.intTy)
        Shape(f, "write_global")
        let arena = BuildNative(f).arena
        let legacy = f.IncrementalArena()
        @Expect(arena.globals.size, legacy.globals.size)
        @Expect(ArenaASTShape(arena.GetBody(arena.initFunc).getOrThrow()),
            ArenaASTShape(legacy.GetBody(legacy.initFunc).getOrThrow()))
    }

    @TestCase
    func packageInitSkipsImportedConstFile(): Unit {
        let f = ArenaASTFixture()
        let (arena, importedGlobal) = BuildWithImportedConst(f, f.Integer(0x61c8864680b583eb))
        let types = arena.typeArena
        let foreignFileInit = GLOBAL_VALUE_PREFIX + "_CGFatUthread_local$iiHv"
        let localFileInit = "_CGF13arena_payloadUbody$iiHv"
        let functionNames = Array<String>(Int64(types.FunctionCount()), { i =>
            types.ReadString(types.ReadFunction(UInt32(i)).name)
        })
        let calls = InitializerCalls(arena.GetBody(arena.initFunc).getOrThrow())
        @Expect(functionNames.contains(foreignFileInit), false)
        @Expect(calls.contains(foreignFileInit), false)
        @Expect(InitializerCalls(ArenaASTBody(arena, localFileInit)).size, 1)
        @Expect(calls.contains(GLOBAL_VALUE_PREFIX + localFileInit))
        @Expect(InitializerCalls(arena.GetBody(arena.importsInitFunc).getOrThrow()).toArray(),
            [GLOBAL_VALUE_PREFIX + "_CGPatiiHv"])
        @Expect(types.ReadGlobal(importedGlobal).initializerKind, 1u8)
    }

    @TestCase
    func importedNonLiteralConstKeepsCompileTimeInitializer(): Unit {
        let f = ArenaASTFixture()
        let (arena, importedGlobal) = BuildWithImportedConst(f, f.Binary(TokenKind.ADD, f.Integer(40), f.Integer(2)))
        let row = arena.typeArena.ReadGlobal(importedGlobal)
        @Assert(row.initializerKind, 2u8)
        @Expect(arena.initFuncsForConstVar.contains(row.initializer))
        @Expect(arena.HasBody(row.initializer))
        let packageInit = arena.GetBody(arena.initFunc).getOrThrow()
        @Expect(InitializerCalls(packageInit).contains(GLOBAL_VALUE_PREFIX + "_CGFatUthread_local$iiHv"), false)
    }

    @TestCase
    func mainLocalConstKeepsInitializerAfterImportedConst(): Unit {
        let f = ArenaASTFixture()
        let (core, alpha) = CreateImportedConst(f, f.Binary(TokenKind.ADD, f.Integer(40), f.Integer(2)))
        let local = VarDecl()
        local.identifier = SrcIdentifier("x")
        local.mangledName = "_CN13arena_payload4mainHvE1xK_E"
        local.rawMangleName = local.mangledName
        local.fullPackageName = f.ast.fullPackageName
        local.curFile = f.file
        local.isConst = true
        local.SetTy(f.intTy)
        local.initializer = f.Binary(TokenKind.ADD, CreateRefExpr(alpha), f.Integer(1))
        // The lowered main is excluded from global dependency analysis, leaving only the imported file entry.
        f.Add("main", [local, CreateRefExpr(local)], f.intTy).EnableAttr(AstAttr.MAIN_ENTRY)

        let lower = LowerWithImport(f, core)
        let arena = lower.BuildArenaPackage(f.ast)
        let cache = lower.GetGlobalCache()
        let types = arena.typeArena
        let importedRow = types.ReadGlobal(cache.Get(alpha).GlobalIdOf().getOrThrow())
        let localRow = types.ReadGlobal(cache.Get(local).GlobalIdOf().getOrThrow())
        @Assert(localRow.initializerKind, 2u8)
        @Expect(arena.HasBody(localRow.initializer))
        @Expect(arena.initFuncsForConstVar.toArray(), [importedRow.initializer, localRow.initializer])
        let calls = InitializerCalls(arena.GetBody(arena.initFunc).getOrThrow())
        let localInitName = types.ReadString(types.ReadFunction(localRow.initializer).name)
        let importedInitName = types.ReadString(types.ReadFunction(importedRow.initializer).name)
        @Expect(calls.contains(localInitName))
        @Expect(calls.contains(GLOBAL_VALUE_PREFIX + "_CGFatUthread_local$iiHv"), false)
        @Expect(calls.contains(importedInitName), false)
    }

    private func CreateImportedConst(f: ArenaASTFixture, initializer: Expr): (AstPackage, VarDecl) {
        let core = AstPackage("std.core")
        let threadLocal = AstFile()
        threadLocal.fileName = "thread_local.cj"
        threadLocal.filePath = "std/core/thread_local.cj"
        threadLocal.curPackage = core
        let fileId = f.sources.AddSource(threadLocal.filePath, "", packageName: Some(core.fullPackageName))
        threadLocal.begin = AstPosition(fileId, 1, 1)
        threadLocal.end = threadLocal.begin
        core.files.add(threadLocal)

        let alpha = VarDecl()
        alpha.identifier = SrcIdentifier("ALPHA")
        alpha.SetTy(f.intTy)
        alpha.initializer = initializer
        alpha.isConst = true
        alpha.isUsedImports = true
        alpha.EnableAttr(AstAttr.GLOBAL)
        alpha.EnableAttr(AstAttr.IMPORTED)
        alpha.EnableAttr(AstAttr.SRC_IMPORTED)
        alpha.curFile = threadLocal
        alpha.fullPackageName = core.fullPackageName
        alpha.begin = threadLocal.begin
        alpha.end = threadLocal.end
        alpha.mangledName = "_CNat5ALPHAE"
        alpha.rawMangleName = alpha.mangledName
        threadLocal.decls.add(alpha)
        return (core, alpha)
    }

    private func LowerWithImport(f: ArenaASTFixture, core: AstPackage): ArenaAST2CHIR {
        let imports = ArrayList<AstPackage>([core])
        return ArenaAST2CHIR(f.sources, importedPkgs: imports, directImportedPkgs: imports, chirWFC: true)
    }

    private func BuildWithImportedConst(f: ArenaASTFixture, initializer: Expr): (ChirArenaPackage, GlobalId) {
        let (core, alpha) = CreateImportedConst(f, initializer)
        AddGlobalInitializer(f, f.Binary(TokenKind.ADD, CreateRefExpr(alpha), f.Integer(1)))
        let lower = LowerWithImport(f, core)
        let arena = lower.BuildArenaPackage(f.ast)
        let importedGlobal = lower.GetGlobalCache().Get(alpha).GlobalIdOf().getOrThrow()
        return (arena, importedGlobal)
    }

    private func InitializerCalls(body: ChirFuncArena): ArrayList<String> {
        let names = ArrayList<String>()
        for (i in 0..body.ExprCount()) {
            if (ArenaKind(body, i) == ExprKind.APPLY) {
                let callee = body.ReadValue(body.Operand(i, 0)).meta
                names.add(body.Types().ReadString(body.Types().ReadFunction(callee).name))
            }
        }
        return names
    }

    @TestCase
    func deepGlobalFileDependencies(): Unit {
        let shallow = DependencyCycleDepth(8)
        let deep = DependencyCycleDepth(256)
        @Assert(shallow > 0 && deep > 0)
        @Expect(deep <= shallow + 2)
    }

    private func DependencyCycleDepth(count: Int64): Int64 {
        let f = ArenaASTFixture()
        let globals = ArrayList<VarDecl>()
        for (i in 0..count) {
            let file = AstFile()
            file.fileName = "dep${i}.cj"
            file.filePath = file.fileName
            file.curPackage = f.ast
            file.begin = AstPosition(f.sources.AddSource(file.filePath, "", packageName: Some(f.ast.fullPackageName)), 1, 1)
            file.end = file.begin
            f.ast.files.add(file)
            let decl = VarDecl()
            decl.identifier = SrcIdentifier("v${i}")
            decl.begin = file.begin
            decl.end = file.end
            decl.SetTy(f.intTy)
            decl.isVar = true
            decl.curFile = file
            decl.fullPackageName = f.ast.fullPackageName
            decl.mangledName = "_CN13arena_payload${decl.identifier.Val().size}v${i}E"
            decl.rawMangleName = decl.mangledName
            decl.toBeCompiled = true
            decl.EnableAttr(AstAttr.GLOBAL)
            file.decls.add(decl)
            globals.add(decl)
        }
        for (i in 0..globals.size - 1) {
            globals[i].initializer = CreateRefExpr(globals[i + 1])
        }
        // The last two files form an SCC. Sample the stack when the sorter reports it.
        globals[count - 1].initializer = CreateRefExpr(globals[count - 2])
        let diag = DiagnosticEngine()
        let handler = DependencyCycleHandler(diag)
        diag.RegisterHandler(handler)
        let lower = ArenaAST2CHIR(f.sources, chirWFC: true, diag: diag)
        let _ = lower.BuildArenaPackage(f.ast)
        return handler.stackDepth
    }

    private func AddGlobalInitializer(f: ArenaASTFixture, initializer: Expr): VarDecl {
        let global = VarDecl()
        global.identifier = SrcIdentifier("answer")
        global.begin = f.file.begin
        global.end = f.file.end
        global.isVar = true
        global.toBeCompiled = true
        global.SetTy(f.intTy)
        global.initializer = initializer
        f.Publish(global, "_CN13arena_payload6answerE")
        return global
    }

    @TestCase
    func routineAnnotationsAllowDirectCallsAndGlobalInitializers(): Unit {
        let f = ArenaASTFixture()
        let callee = f.Add("ordinary", [f.Integer(42)], f.intTy)
        f.Add("caller", [f.Call(callee, f.intTy, [])], f.intTy)
        f.Add("ordinary_value", [CreateRefExpr(callee)], callee.GetTy().getOrThrow())
        AddGenericCall(f)
        let global = AddGlobalInitializer(f, f.Binary(TokenKind.ADD, f.Integer(40), f.Integer(2)))
        f.Add("read_global", [CreateRefExpr(global)], f.intTy)
        let result = BuildNative(f)
        @Expect(result.directTranslatedCount, 12)
        @Expect(ArenaASTExecute(f, result.arena, "caller"), 42)
        @Expect(ArenaASTExecute(f, result.arena, "instantiate"), 17)
        for ((name, tag) in [("caller", ARENA_FUNCTION), ("instantiate", ARENA_FUNCTION),
            ("read_global", ARENA_GLOBAL)]) {
            let body = ArenaASTBody(result.arena, name)
            var annotated = false
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                if (ArenaValueTag(value) == tag && body.ValueAnnotations(value).len > 0) { annotated = true }
            }
            @Expect(annotated, true)
        }
    }

    @TestCase
    func inheritedGenericStaticMethodValuePreservesGetInstantiateValueArgs(): Unit {
        let f = ArenaASTFixture()
        let base = ClassDecl()
        base.identifier = SrcIdentifier("Base")
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier("T")
        param.mangledName = "_CN13arena_payload4Base1TE"
        let t = GenericsTy("T", param)
        param.SetTy(t)
        let generic = Generic()
        generic.typeParameters.add(param)
        base.generic = generic
        base.EnableAttr(AstAttr.GENERIC)
        base.SetTy(ClassTy("Base", base, [t]))
        f.Publish(base, "Base")

        let sub = ClassDecl()
        sub.identifier = SrcIdentifier("Sub")
        sub.SetTy(ClassTy("Sub", sub, []))
        sub.inheritedTypes.add(CreateRefType(base, Some(ClassTy("Base", base, [f.intTy]))))
        f.Publish(sub, "Sub")

        let lambdaSig = FuncTy([t], f.boolTy)
        let params = CreateFuncParamList(ArrayList<FuncParam>([f.Parameter("value", t)]))
        let lambdaBody = f.Block([f.Boolean(true)], f.boolTy)
        let lambda = LambdaExpr(CreateFuncBody(ArrayList<FuncParamList>([params]), None, lambdaBody, lambdaSig))
        lambda.SetTy(lambdaSig)
        let method = f.Add("base_static", [lambda, f.Boolean(true)], f.boolTy)
        let get = f.Add("get_method", [CreateRefExpr(method)], method.GetTy().getOrThrow())
        for ((owner, member) in [(sub, get), (base, method)]) {
            f.file.decls.remove(at: f.file.decls.size - 1)
            member.DisableAttr(AstAttr.GLOBAL)
            member.EnableAttr(AstAttr.IN_CLASSLIKE)
            member.EnableAttr(AstAttr.STATIC)
            member.outerDecl = owner
            let contents = ClassBody()
            contents.decls.add(member)
            owner.body = contents
        }

        let arena = BuildNative(f).arena
        for (pkg in [f.IncrementalArena(), arena]) {
            let body = ArenaASTBody(pkg, "get_method")
            var instantiations = 0
            for (i in 0..body.ExprCount()) {
                if (ArenaKind(body, i) != ExprKind.GET_INSTANTIATE_VALUE) { continue }
                instantiations++
                let args = ArenaSpan.Unpack(body.WordAt(body.Payload(i), 0))
                @Assert(args.len, 1u32)
                let arg = pkg.typeArena.ReadType(body.IdAt(args, 0))
                @Expect(arg.kind, UInt8(TypeKindIndex(TypeKind.TYPE_INT64)))
            }
            @Expect(instantiations, 1)
        }
    }

    @TestCase
    func varrayLiteralAndIndexMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let array = CreateArrayLit(ArrayList<Expr>([f.Integer(11), f.Integer(23)]), VArrayTy(f.intTy, 2))
        let index = SubscriptExpr()
        index.baseExpr = array
        index.indexExprs.add(f.Integer(1))
        index.SetTy(f.intTy)
        f.Add("varray", [index], f.intTy)
        Shape(f, "varray")
    }

    @TestCase
    func capturedLambdaGroupMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let capture = f.Parameter("captured", f.intTy)
        let sig = FuncTy([], f.intTy)
        let args = CreateFuncParamList(ArrayList<FuncParam>())
        let astBody = f.Block([CreateRefExpr(capture)], f.intTy)
        let body = CreateFuncBody(ArrayList<FuncParamList>([args]), None, astBody, sig)
        let lambda = LambdaExpr(body)
        lambda.SetTy(sig)
        f.Add("captured_lambda", [lambda], sig, params: [capture])
        Shape(f, "captured_lambda")
    }

    @TestCase
    func conditionMatchMatchesLegacy(): Unit {
        let f = ArenaASTFixture()
        let test = f.Parameter("condition", f.boolTy)
        let expr = MatchExpr()
        expr.SetTy(f.intTy)
        let yes = MatchCaseOther()
        yes.matchExpr = CreateRefExpr(test)
        yes.exprOrDecls = f.Block([f.Integer(5)], f.intTy)
        let no = MatchCaseOther()
        no.matchExpr = WildcardExpr()
        no.exprOrDecls = f.Block([f.Integer(7)], f.intTy)
        expr.matchCaseOthers.add(yes)
        expr.matchCaseOthers.add(no)
        f.Add("match_condition", [expr], f.intTy, params: [test])
        Shape(f, "match_condition")
    }

    @TestCase
    func closedRangeLoopMatchesLegacyExecution(): Unit {
        let f = ArenaASTFixture()
        let range = RangeExpr()
        range.startExpr = f.Integer(1)
        range.stopExpr = f.Integer(4)
        CheckRangeSum(f, range)
    }

    @TestCase
    func afterTypeCheckClosedRangeTranslatesDirectly(): Unit {
        let f = ArenaASTFixture()
        let decl = StructDecl()
        decl.identifier = SrcIdentifier("Range")
        decl.fullPackageName = "std.core"
        let param = GenericParamDecl()
        param.SetTy(GenericsTy("T", param))
        let generic = Generic()
        generic.typeParameters.add(param)
        decl.generic = generic
        let params = [f.Parameter("start", f.intTy), f.Parameter("stop", f.intTy), f.Parameter("step", f.intTy),
            f.Parameter("hasStart", f.boolTy), f.Parameter("hasStop", f.boolTy), f.Parameter("closed", f.boolTy)]
        let signature = FuncTy([f.intTy, f.intTy, f.intTy, f.boolTy, f.boolTy, f.boolTy], f.unitTy)
        let args = CreateFuncParamList(ArrayList<FuncParam>(params), None)
        let fnBody = CreateFuncBody(ArrayList<FuncParamList>([args]), None, None, Some(signature))
        let ctor = CreateFuncDecl("init", Some(fnBody), Some(signature))
        ctor.EnableAttr(AstAttr.CONSTRUCTOR)
        ctor.outerDecl = decl
        let contents = StructBody()
        contents.decls.add(ctor)
        decl.body = contents

        let range = RangeExpr()
        range.decl = decl
        range.SetTy(StructTy("Range", decl, [f.intTy]))
        range.startExpr = f.Integer(1)
        range.stopExpr = f.Integer(4)
        DesugarRangeExpr(TypeManager(), range)
        let constructor = (range.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Expect(constructor.callKind == CallKind.CALL_OBJECT_CREATION, true)
        CheckRangeSum(f, range)
    }

    private func AddRangeSum(f: ArenaASTFixture, range: RangeExpr): Unit {
        let total = VarDecl()
        total.identifier = SrcIdentifier("total")
        total.isVar = true
        total.initializer = f.Integer(0)
        total.SetTy(f.intTy)
        let binding = VarPattern(SrcIdentifier("item"), false)
        let item = binding.varDecl.getOrThrow()
        item.SetTy(f.intTy)
        let loop = ForInExpr()
        loop.pattern = binding
        loop.SetTy(f.unitTy)
        loop.inExpression = range
        let next = f.Binary(TokenKind.ADD, CreateRefExpr(total), CreateRefExpr(item))
        let accumulate = CreateAssignExpr(CreateRefExpr(total), next, Some(f.unitTy))
        loop.body = f.Block([accumulate], f.unitTy)
        f.Add("range_sum", [total, loop, CreateRefExpr(total)], f.intTy)
    }

    private func CheckRangeSum(f: ArenaASTFixture, range: RangeExpr): Unit {
        AddRangeSum(f, range)
        let result = BuildNative(f)
        @Expect(result.directTranslatedCount, 5)
        @Expect(ArenaASTExecute(f, result.arena, "range_sum"), 10)
        @Expect(ArenaASTExecute(f, f.IncrementalArena(), "range_sum"), 10)
    }

    private func AddExceptionBodies(f: ArenaASTFixture): Unit {
        let object = ClassDecl()
        object.identifier = SrcIdentifier("Object")
        object.body = ClassBody()
        object.SetTy(ClassTy("Object", object, []))
        f.Publish(object, "Object")
        let divisor = f.Parameter("divisor", f.intTy)
        let expr = TryExpr()
        expr.SetTy(f.intTy)
        expr.tryBlock = f.Block([f.Binary(TokenKind.DIV, f.Integer(45), CreateRefExpr(divisor))], f.intTy)
        let pattern = WildcardPattern()
        pattern.SetTy(object.GetTy().getOrThrow())
        expr.catchPatterns.add(pattern)
        expr.catchBlocks.add(f.Block([f.Integer(9)], f.intTy))
        expr.finallyBlock = f.Block([], f.unitTy)
        f.Add("guarded_divide", [expr], f.intTy, params: [divisor])
        let failure = f.Parameter("failure", object.GetTy().getOrThrow())
        let raised = ThrowExpr()
        raised.expr = CreateRefExpr(failure)
        raised.SetTy(NothingTy())
        f.Add("raise_error", [raised], f.unitTy, params: [failure])
    }

    private func MixedFunctionWire(jobs: Int64): Array<UInt8> {
        let f = ArenaASTFixture()
        AddGenericCall(f)
        AddExceptionBodies(f)
        let range = RangeExpr()
        range.startExpr = f.Integer(1)
        range.stopExpr = f.Integer(4)
        AddRangeSum(f, range)
        for (i in 0..32) {
            let param = f.Parameter("n", f.intTy)
            let sig = FuncTy([f.intTy], f.intTy)
            let args = CreateFuncParamList(ArrayList<FuncParam>([param]), None)
            let result = f.Binary(TokenKind.ADD, CreateRefExpr(param), f.Integer(i))
            let block = f.Block([result], f.intTy)
            let closure = LambdaExpr(CreateFuncBody(ArrayList<FuncParamList>([args]), None, Some(block), Some(sig)))
            closure.SetTy(sig)
            f.Add("constClosure${i}", [closure], sig).isConst = true
        }
        let stats = BuildNative(f, workers: jobs)
        @Expect(ArenaASTExecute(f, stats.arena, "range_sum"), 10)
        @Expect(ArenaASTExecute(f, stats.arena, "instantiate"), 17)
        let closure = ArenaASTBody(stats.arena, "constClosure0")
        var constLambdas = 0
        for (id in 0..closure.ExprCount()) {
            if (ArenaKind(closure, id) == ExprKind.LAMBDA) {
                @Expect(closure.WordAt(closure.Payload(id), 3) & 2u64, 2u64)
                constLambdas++
            }
        }
        @Expect(constLambdas, 1)
        return ArenaTestWireBytes(stats.arena)
    }

    @TestCase
    func sourceOrderedFunctionWorkersPreserveWireBytes(): Unit {
        let serial = MixedFunctionWire(1)
        @Assert(!serial.isEmpty())
        @Expect(MixedFunctionWire(8) == serial)
    }

    @TestCase
    func importedInstanceDiscoveryOrderPreservesWireBytes(): Unit {
        let serialize = { jobs: Int64 =>
            let f = ArenaASTFixture()
            let a = f.Add("instance_a", [f.Integer(1)], f.intTy)
            let b = f.Add("instance_b", [f.Integer(2)], f.intTy)
            f.file.decls.clear()
            f.ast.genericInstantiatedDecls.add(if (jobs == 1) { a } else { b })
            f.ast.genericInstantiatedDecls.add(if (jobs == 1) { b } else { a })
            let result = BuildNative(f, workers: jobs)
            @Assert(result.directTranslatedCount, 6)
            ArenaTestWireBytes(result.arena)
        }
        let serial = serialize(1)
        @Expect(serialize(8) == serial)
    }

    @TestCase
    func exclaveOwnsTheReturnRegion(): Unit {
        let f = ArenaASTFixture()
        let ex = ExclaveExpr()
        ex.SetTy(NothingTy())
        ex.body = f.Block([f.Integer(23)], f.intTy)
        f.Add("exclaveReturn", [ex], f.intTy)
        let stats = BuildNative(f)
        @Expect(stats.directTranslatedCount, 5)
        let body = ArenaASTBody(stats.arena, "exclaveReturn")
        @Expect(body.GroupCount(), 2)
        @Expect(ArenaASTShape(body), ArenaASTShape(ArenaASTBody(f.IncrementalArena(), "exclaveReturn")))
    }

    @TestCase
    func tryCatchFinallyHasVerifiedExceptionEdges(): Unit {
        let f = ArenaASTFixture()
        AddExceptionBodies(f)
        Shape(f, "raise_error")
        let arena = BuildNative(f).arena
        let body = ArenaASTBody(arena, "guarded_divide")
        let legacy = ArenaASTBody(f.IncrementalArena(), "guarded_divide")
        @Expect(ArenaASTShape(body), ArenaASTShape(legacy))
        var found = false
        for (id in 0..body.ExprCount()) {
            if (ArenaExprKind(body.ReadExpr(id).kind) == ExprKind.TRY_DIV) {
                let handler = body.Operand(id, body.FirstSuccessor(id) + 1)
                @Expect(body.ReadBlock(body.ReadValue(handler).meta).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
                found = true
            }
        }
        @Expect(found, true)
    }

    @TestCase
    func nominalDeclarationsAndFieldMutationMatchLegacy(): Unit {
        let f = ArenaASTFixture()
        let point = StructDecl()
        point.identifier = SrcIdentifier("Point")
        let pointTy = StructTy("Point", point, [])
        point.SetTy(pointTy)
        let coordinate = VarDecl()
        coordinate.identifier = SrcIdentifier("x")
        coordinate.SetTy(f.intTy)
        coordinate.outerDecl = point
        coordinate.EnableAttr(AstAttr.IN_STRUCT)
        let pointBody = StructBody()
        pointBody.decls.add(coordinate)
        point.body = pointBody
        f.Publish(point, "Point")

        let box = ClassDecl()
        box.identifier = SrcIdentifier("Box")
        let boxTy = ClassTy("Box", box, [])
        box.SetTy(boxTy)
        let field = VarDecl()
        field.identifier = SrcIdentifier("value")
        field.SetTy(f.intTy)
        field.outerDecl = box
        field.isVar = true
        field.EnableAttr(AstAttr.IN_CLASSLIKE)
        let contents = ClassBody()
        contents.decls.add(field)
        box.body = contents
        f.Publish(box, "Box")

        let iface = InterfaceDecl()
        iface.identifier = SrcIdentifier("Measured")
        iface.body = InterfaceBody()
        iface.SetTy(InterfaceTy("Measured", iface, []))
        f.Publish(iface, "Measured")

        let state = EnumDecl()
        state.identifier = SrcIdentifier("State")
        state.SetTy(EnumTy("State", state, []))
        let ctor = VarDecl()
        ctor.identifier = SrcIdentifier("Active")
        ctor.outerDecl = state
        ctor.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
        state.constructors.add(ctor)
        f.Publish(state, "State")

        let pointParam = f.Parameter("point", pointTy)
        let boxParam = f.Parameter("box", boxTy)
        let update = CreateAssignExpr(Member(boxParam, field), Member(pointParam, coordinate), Some(f.unitTy))
        f.Add("update_value", [update, Member(boxParam, field)], f.intTy, params: [pointParam, boxParam])
        let fieldRead = Member(boxParam, field)
        let self = RefExpr()
        self.isThis = true
        self.SetTy(boxTy)
        fieldRead.baseExpr = self
        let method = f.Add("read_box_value", [fieldRead], f.intTy)
        f.file.decls.remove(at: f.file.decls.size - 1)
        method.DisableAttr(AstAttr.GLOBAL)
        method.EnableAttr(AstAttr.IN_CLASSLIKE)
        method.outerDecl = box
        contents.decls.add(method)
        Shape(f, "update_value")
        Shape(f, "read_box_value")
        let direct = BuildNative(f).arena
        let legacy = f.IncrementalArena()
        @Expect(direct.definitions.size, legacy.definitions.size)
        @Expect(direct.definitions.size, 4)
    }

    private func Member(base: FuncParam, field: VarDecl): MemberAccess {
        let member = MemberAccess()
        member.baseExpr = CreateRefExpr(base)
        member.target = field
        member.field = field.identifier
        member.SetTy(field.GetTy().getOrThrow())
        return member
    }

    @TestCase
    func genericUpperBoundFieldUsesTheDeclaringClass(): Unit {
        let f = ArenaASTFixture()
        let base = ClassDecl()
        base.identifier = SrcIdentifier("Base")
        let baseTy = ClassTy("Base", base, [])
        base.SetTy(baseTy)
        let field = VarDecl()
        field.identifier = SrcIdentifier("field")
        field.outerDecl = base
        field.SetTy(f.intTy)
        field.EnableAttr(AstAttr.IN_CLASSLIKE)
        let contents = ClassBody()
        contents.decls.add(field)
        base.body = contents
        f.Publish(base, "Base")

        let param = GenericParamDecl()
        param.identifier = SrcIdentifier("T")
        param.mangledName = "_CN13arena_payload10read_bound1TE"
        let t = GenericsTy("T", param)
        t.upperBounds.add(baseTy)
        param.SetTy(t)
        let generic = Generic()
        generic.typeParameters.add(param)
        let receiver = f.Parameter("receiver", t)
        let read = f.Add("read_bound", [Member(receiver, field)], f.intTy, params: [receiver])
        read.EnableAttr(AstAttr.GENERIC)
        read.funcBody.getOrThrow().generic = generic

        let result = BuildNative(f)
        @Expect(result.directTranslatedCount, 5)
        let body = ArenaASTBody(result.arena, "read_bound")
        @Expect(ArenaASTShape(body), ArenaASTShape(ArenaASTBody(f.IncrementalArena(), "read_bound")))
        let types = result.arena.typeArena
        var fields = 0
        for (i in 0..body.ExprCount()) {
            if (ArenaKind(body, i) != ExprKind.GET_ELEMENT_BY_NAME) { continue }
            fields++
            let operand = body.ReadValue(body.Operand(i, 0))
            @Expect(ArenaKind(body, operand.defExpr) == ExprKind.CAST_TO_CONCRETE, true)
            let source = body.ReadValue(body.Operand(operand.defExpr, 0))
            @Expect(types.ReadType(source.typeId).kind, UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)))
            @Expect(types.ReadType(operand.typeId).kind, UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)))
            let declaringType = types.ReadType(types.TypeArgument(operand.typeId, 0))
            @Expect(declaringType.kind, UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)))
            @Expect(types.ReadString(types.ReadDefinition(declaringType.defId).sourceName), "Base")
        }
        @Expect(fields, 1)

        let bytes = ChirArenaSerializer.Serialize(result.arena.ToWirePackage())
        let restored = try {
            ChirArenaDeserializer.DeserializePackage(bytes.GetBufferPointer(), bytes.size)
        } finally { bytes.close() }
        ArenaUpdateMemberVarPath().RunOnPackage(restored)
        ChirArenaVerifier.Verify(ArenaASTBody(restored, "read_bound"))
    }

    @TestCase
    func spawnPreservesTheFutureOperandAndResult(): Unit {
        let f = ArenaASTFixture()
        let decl = ClassDecl()
        decl.identifier = SrcIdentifier("Future")
        decl.body = ClassBody()
        let ty = ClassTy("Future", decl, [])
        decl.SetTy(ty)
        f.Publish(decl, "Future")
        let future = f.Parameter("future", ty)
        let desugared = VarDecl()
        desugared.initializer = CreateRefExpr(future)
        let launch = SpawnExpr()
        launch.futureObj = desugared
        launch.SetTy(ty)
        f.Add("launch", [launch], ty, params: [future])
        Shape(f, "launch")
    }

    @TestCase
    func eightWorkersEmitIdenticalWireBytes(): Unit {
        let f = ArenaASTFixture()
        let record = StructDecl()
        record.identifier = SrcIdentifier("Record")
        let ty = StructTy("Record", record, [])
        record.SetTy(ty)
        let field = VarDecl()
        field.identifier = SrcIdentifier("value")
        field.outerDecl = record
        field.SetTy(f.intTy)
        field.EnableAttr(AstAttr.IN_STRUCT)
        let contents = StructBody()
        contents.decls.add(field)
        record.body = contents
        f.Publish(record, "Record")
        for (i in 0..80) {
            let name = "parallel_" + i.toString()
            if (i == 65 || i == 76) {
                let local = VarDecl()
                local.identifier = SrcIdentifier("temporary")
                local.isVar = true
                local.SetTy(f.intTy)
                let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(i), Some(f.unitTy))
                f.Add(name, [local, assign, CreateRefExpr(local)], f.intTy)
            } else if (i % 2 == 0) {
                let param = f.Parameter("record", ty)
                f.Add(name, [Member(param, field)], f.intTy, params: [param])
            } else {
                f.Add(name, [f.Binary(TokenKind.ADD, f.Integer(i), f.Integer(97 - i))], f.intTy)
            }
        }
        let serialBuild = BuildNative(f)
        let parallelBuild = BuildNative(f, workers: 8)
        for (result in [serialBuild, parallelBuild]) {
            @Expect(result.directTranslatedCount, 84)
        }
        let serial = serialBuild.arena
        let parallel = parallelBuild.arena
        let bytes = ArenaTestWireBytes(parallel)
        @Expect(ArenaTestWireBytes(serial), bytes)
        @Expect(serial.typeArena.TypeCount(), parallel.typeArena.TypeCount())
        let restored = ChirArenaPackage.BuildFromWirePackage(ChirArenaDeserializer.Deserialize(bytes))
        for (name in ["parallel_63", "parallel_64", "parallel_65", "parallel_78", "parallel_79"]) {
            @Expect(ArenaASTShape(ArenaASTBody(restored, name)), ArenaASTShape(ArenaASTBody(serial, name)))
        }
    }

    @TestCase
    func directArithmeticExecutesExplicitOverflowStrategies(): Unit {
        let f = ArenaASTFixture()
        for ((name, strategy) in [("throwing", OverflowStrategy.THROWING), ("wrapping", OverflowStrategy.WRAPPING),
            ("saturating", OverflowStrategy.SATURATING)]) {
            let add = CreateBinaryExpr(f.Integer(Int64.Max), f.Integer(1), TokenKind.ADD)
            add.SetTy(f.intTy)
            add.overflowStrategy = strategy
            f.Add(name + "_above_max", [add], f.intTy)
            let sub = CreateBinaryExpr(f.Integer(Int64.Min), f.Integer(1), TokenKind.SUB)
            sub.SetTy(f.intTy)
            sub.overflowStrategy = strategy
            f.Add(name + "_below_min", [sub], f.intTy)
        }
        let result = BuildNative(f)
        @Expect(result.directTranslatedCount, 10)
        for (arena in [result.arena, f.IncrementalArena()]) {
            @Expect(match (ArenaASTRun(f, arena, "throwing_above_max")) { case IException(_) => true case _ => false }, true)
            @Expect(match (ArenaASTRun(f, arena, "throwing_below_min")) { case IException(_) => true case _ => false }, true)
            @Expect(ArenaASTExecute(f, arena, "wrapping_above_max"), Int64.Min)
            @Expect(ArenaASTExecute(f, arena, "wrapping_below_min"), Int64.Max)
            @Expect(ArenaASTExecute(f, arena, "saturating_above_max"), Int64.Max)
            @Expect(ArenaASTExecute(f, arena, "saturating_below_min"), Int64.Min)
        }
    }

    @TestCase
    func verifierRejectsAnUnterminatedNonEmptyBlock(): Unit {
        let types = ChirTypeArena()
        let ty = types.GetInt64Ty()
        var constant = ConstSlot()
        constant.kind = UInt8(LiteralKindIndex(LiteralKind.INT))
        constant.typeId = ty
        constant.bits = 1
        let body = ChirFuncArena(types)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        let block = body.CreateBlock(group)
        body.SetGroupEntry(group, block)
        VerifyArenaASTTerminators(body)
        let literal = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternConstant(constant))
        let result = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(block, ExprKind.CONSTANT, [literal], result: result)
        ChirArenaVerifier.Verify(body)
        @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = VerifyArenaASTTerminators(body) }))
        body.AppendExpr(block, ExprKind.EXIT, [])
        VerifyArenaASTTerminators(body)
    }

    private func UndesugaredResourceTry(f: ArenaASTFixture): TryExpr {
        let resource = VarDecl()
        resource.identifier = SrcIdentifier("resource")
        resource.SetTy(f.intTy)
        resource.initializer = f.Integer(1)
        let expr = TryExpr()
        expr.SetTy(f.intTy)
        expr.resourceSpec.add(resource)
        expr.tryBlock = f.Block([f.Integer(42)], f.intTy)
        return expr
    }

    private func CheckResourceTranslationThrows(f: ArenaASTFixture, lower: ArenaAST2CHIR): Unit {
        var failure = ""
        try {
            let _ = lower.BuildArenaPackage(f.ast)
        } catch (e: IllegalArgumentException) {
            failure = e.message
        }
        @Assert(failure, "faithful AST2CHIR try-with-resources reached CHIR without after-type-check desugar")
    }

    @TestCase
    func failedUserBodyLeavesPackageUnpublished(): Unit {
        let f = ArenaASTFixture()
        let decl = f.Add("bad_resource", [UndesugaredResourceTry(f)], f.intTy)
        let lower = f.Lowerer()
        CheckResourceTranslationThrows(f, lower)
        @Expect(lower.GetPackage().isNone())
        @Expect(lower.GetGlobalCache().Get(decl).FunctionId().isSome())
    }

    @TestCase
    func failedBodyWithEarlyReturnDiscardsUnpublishedArena(): Unit {
        let f = ArenaASTFixture()
        let condition = f.Parameter("condition", f.boolTy)
        let earlyReturn = CreateReturnExpr(f.Integer(7))
        let nothing = NothingTy()
        earlyReturn.SetTy(nothing)
        let branch = CreateIfExpr(CreateRefExpr(condition), f.Block([earlyReturn], nothing), None, Some(f.unitTy))
        let decl = f.Add("bad_resource_after_return", [branch, UndesugaredResourceTry(f)], f.intTy, params: [condition])
        let lower = f.Lowerer()
        CheckResourceTranslationThrows(f, lower)
        @Expect(lower.GetGlobalCache().Get(decl).FunctionId().isSome())
        @Expect(lower.GetPackage().isNone())
    }

    @TestCase
    func failedInitializerLeavesPackageUnpublished(): Unit {
        let f = ArenaASTFixture()
        let decl = AddGlobalInitializer(f, UndesugaredResourceTry(f))
        let lower = f.Lowerer()
        CheckResourceTranslationThrows(f, lower)
        @Expect(lower.GetGlobalCache().Get(decl).GlobalIdOf().isSome())
        @Expect(lower.GetPackage().isNone())
    }

    @TestCase
    func standaloneInitialTypeAssignmentLowersDirectly(): Unit {
        let f = ArenaASTFixture()
        let local = VarDecl()
        local.identifier = SrcIdentifier("value")
        local.isVar = true
        local.SetTy(f.intTy)
        local.initializer = f.Integer(0)
        let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(42))
        @Assert(assign.GetTy().getOrThrow().kind == AstTypeKind.TYPE_INITIAL, true)
        f.Add("assign", [local, assign, CreateRefExpr(local)], f.intTy)

        let stats = BuildNative(f)
        @Expect(stats.directTranslatedCount, 5)
        @Expect(ArenaASTExecute(f, stats.arena, "assign"), 42)
    }

    @TestCase
    func publishedBodiesBelongToTheirArenaFunctions(): Unit {
        let f = ArenaASTFixture()
        let local = VarDecl()
        local.identifier = SrcIdentifier("temporary")
        local.isVar = true
        local.SetTy(f.intTy)
        let assign = CreateAssignExpr(CreateRefExpr(local), f.Integer(9), Some(f.unitTy))
        let parameter = f.Parameter("offset", f.intTy)
        let signature = FuncTy([f.intTy], f.intTy)
        let args = CreateFuncParamList(ArrayList<FuncParam>([parameter]), None)
        let sum = f.Binary(TokenKind.ADD, CreateRefExpr(local), CreateRefExpr(parameter))
        let lambdaBody = CreateFuncBody(ArrayList<FuncParamList>([args]), None, f.Block([sum], f.intTy), signature)
        let capture = LambdaExpr(lambdaBody)
        capture.SetTy(signature)
        capture.EnableAttr(AstAttr.MOCK_SUPPORTED)
        f.Add("compatibility", [local, assign, capture, CreateRefExpr(local)], f.intTy)
        f.Add("native", [f.Integer(8)], f.intTy)
        let stats = BuildNative(f, workers: 8)
        @Expect(stats.directTranslatedCount, 6)
        let arena = stats.arena
        for (id in 0..arena.FunctionCount()) {
            let fn = arena.typeArena.ReadFunction(id)
            @Expect(arena.HasBody(id), fn.defined)
            if (fn.defined) {
                let body = arena.GetBody(id).getOrThrow()
                @Expect(body.FunctionId(), id)
                @Expect(refEq((body.Types() as ChirTypeArena).getOrThrow(), arena.typeArena))
            }
        }
        @Expect(ArenaASTBody(arena, "compatibility").GroupCount() > 1)
        @Expect(ArenaASTBody(arena, "native").GroupCount(), 1u32)
    }

    @TestCase
    func enumSwitchTablePreservesEarlierWildcardBeforeLaterConst(): Unit {
        let f = ArenaASTFixture()
        f.options.SelectCHIROpt(OptimizationFlag.SWITCH_OPT)

        let eDecl = EnumDecl()
        eDecl.identifier = SrcIdentifier("Choice")
        eDecl.hasArguments = true
        let eTy = EnumTy("Choice", eDecl, [])
        eDecl.SetTy(eTy)

        let makeCtor = { name: String =>
            let sig = FuncTy([f.intTy], eTy)
            let p = f.Parameter("v", f.intTy)
            let pl = CreateFuncParamList(ArrayList<FuncParam>([p]), None)
            let body = CreateFuncBody(ArrayList<FuncParamList>([pl]), None, None, Some(sig))
            let ctor = CreateFuncDecl(name, Some(body), Some(sig))
            ctor.outerDecl = eDecl
            ctor.EnableAttr(AstAttr.ENUM_CONSTRUCTOR)
            eDecl.constructors.add(ctor)
            ctor
        }
        let fooCtor = makeCtor("Foo")
        let barCtor = makeCtor("Bar")
        f.Publish(eDecl, "Choice")

        let makeEnumPat = { ctor: FuncDecl, sub: Pattern =>
            let ep = EnumPattern()
            ep.SetTy(eTy)
            ep.constructor = CreateRefExpr(ctor)
            ep.patterns.add(sub)
            ep
        }
        let makeWild = { =>
            let w = WildcardPattern()
            w.SetTy(f.intTy)
            w
        }
        let makeConst = { n: Int64 =>
            let cp = ConstPattern()
            cp.SetTy(f.intTy)
            cp.literal = f.Integer(n)
            cp
        }
        let makeMatch = { sel: Expr, cases: Array<(Array<Pattern>, Int64)> =>
            let m = MatchExpr()
            m.SetTy(f.intTy)
            m.matchMode = true
            m.selector = sel
            for ((pats, ret) in cases) {
                let mc = MatchCase()
                for (p in pats) { mc.patterns.add(p) }
                mc.exprOrDecls = f.Block([f.Integer(ret)], f.intTy)
                m.matchCases.add(mc)
            }
            let fallWild = WildcardPattern()
            fallWild.SetTy(eTy)
            let fall = MatchCase()
            fall.patterns.add(fallWild)
            fall.exprOrDecls = f.Block([f.Integer(0)], f.intTy)
            m.matchCases.add(fall)
            m
        }

        // Case 1: case Foo(_) => 1; case Bar(1) | Foo(1) => 2; case _ => 0
        let p1 = f.Parameter("e", eTy)
        let fn1 = f.Add("match_wild_before_or_const", [
            makeMatch(CreateRefExpr(p1), [
                ([makeEnumPat(fooCtor, makeWild())], 1),
                ([makeEnumPat(barCtor, makeConst(1)), makeEnumPat(fooCtor, makeConst(1))], 2)
            ])
        ], f.intTy, params: [p1])

        // Case 2: case Foo(1) => 1; case Foo(_) => 2; case Foo(2) => 3; case _ => 0
        let p2 = f.Parameter("e", eTy)
        let fn2 = f.Add("match_const_wild_const", [
            makeMatch(CreateRefExpr(p2), [
                ([makeEnumPat(fooCtor, makeConst(1))], 1),
                ([makeEnumPat(fooCtor, makeWild())], 2),
                ([makeEnumPat(fooCtor, makeConst(2))], 3)
            ])
        ], f.intTy, params: [p2])

        // Case 3: duplicate single-arg wildcard verifies well-formed CFG
        let p3 = f.Parameter("e", eTy)
        let fn3 = f.Add("match_dup_wild", [
            makeMatch(CreateRefExpr(p3), [
                ([makeEnumPat(fooCtor, makeWild())], 1),
                ([makeEnumPat(fooCtor, makeWild())], 2)
            ])
        ], f.intTy, params: [p3])

        let makeCallCtor = { ctor: FuncDecl, n: Int64 =>
            let arg = CreateFuncArg(f.Integer(n))
            let call = CreateCallExpr(CreateRefExpr(ctor), ArrayList<FuncArg>([arg]), Some(ctor), Some(eTy),
                CallKind.CALL_DECLARED_FUNCTION)
            call.desugarArgs = Some(ArrayList<Option<FuncArg>>([Some(arg)]))
            call
        }

        f.Add("run_wild_foo1", [f.Call(fn1, f.intTy, [makeCallCtor(fooCtor, 1)])], f.intTy)
        f.Add("run_wild_bar1", [f.Call(fn1, f.intTy, [makeCallCtor(barCtor, 1)])], f.intTy)
        f.Add("run_cwc_foo1", [f.Call(fn2, f.intTy, [makeCallCtor(fooCtor, 1)])], f.intTy)
        f.Add("run_cwc_foo2", [f.Call(fn2, f.intTy, [makeCallCtor(fooCtor, 2)])], f.intTy)
        f.Add("run_dup_foo1", [f.Call(fn3, f.intTy, [makeCallCtor(fooCtor, 1)])], f.intTy)

        let stats = BuildNative(f)
        @Expect(ArenaASTExecute(f, stats.arena, "run_wild_foo1"), 1)
        @Expect(ArenaASTExecute(f, stats.arena, "run_wild_bar1"), 2)
        @Expect(ArenaASTExecute(f, stats.arena, "run_cwc_foo1"), 1)
        @Expect(ArenaASTExecute(f, stats.arena, "run_cwc_foo2"), 2)
        @Expect(ArenaASTExecute(f, stats.arena, "run_dup_foo1"), 1)
    }

    @TestCase
    public func varrayRepeatFuncAndTryRawArrayAllocateLowerCorrectly(): Unit {
        let f = ArenaASTFixture()
        let fnTy = FuncTy([f.intTy], f.intTy)
        let varrayFnTy = VArrayTy(fnTy, 2)
        let varrayIntTy = VArrayTy(f.intTy, 2)

        // Subcase A (R6E-S3-1): VArray<(Int64)->Int64, $2>(repeat: fnParam) puts fnParam in operand 1 (item)
        // and a null constant in operand 2 (initFunc); unnamed generator puts null in operand 1 and fnParam in operand 2.
        let pRepeat = f.Parameter("fnParam", fnTy)
        let repeatArg = CreateFuncArg(CreateRefExpr(pRepeat))
        repeatArg.name = SrcIdentifier("repeat")
        let repeatExpr = ArrayExpr()
        repeatExpr.isValueArray = true
        repeatExpr.SetTy(varrayFnTy)
        repeatExpr.args.add(repeatArg)
        f.Add("varray_repeat_func", [repeatExpr], varrayFnTy, params: [pRepeat])

        let pGen = f.Parameter("gen", fnTy)
        let genArg = CreateFuncArg(CreateRefExpr(pGen))
        let genExpr = ArrayExpr()
        genExpr.isValueArray = true
        genExpr.SetTy(varrayIntTy)
        genExpr.args.add(genArg)
        f.Add("varray_gen_func", [genExpr], varrayIntTy, params: [pGen])

        // Subcase B (R6E-S3-2): RawArray allocation inside try emits TRY_RAW_ARRAY_ALLOCATE; outside emits RAW_ARRAY_ALLOCATE.
        let object = ClassDecl()
        object.identifier = SrcIdentifier("Object")
        object.body = ClassBody()
        object.SetTy(ClassTy("Object", object, []))
        f.Publish(object, "Object")

        let rawIntTy = ArrayTy(f.intTy, 1u64)
        let makeRawByItem = { sizeExpr: Expr =>
            let arr = ArrayExpr()
            arr.isValueArray = false
            arr.SetTy(rawIntTy)
            arr.args.add(CreateFuncArg(sizeExpr))
            arr.args.add(CreateFuncArg(f.Integer(7)))
            arr
        }
        let nTry = f.Parameter("n", f.intTy)
        let tryExpr = TryExpr()
        tryExpr.SetTy(f.intTy)
        tryExpr.tryBlock = f.Block([makeRawByItem(CreateRefExpr(nTry)), f.Integer(1)], f.intTy)
        let pat = WildcardPattern()
        pat.SetTy(object.GetTy().getOrThrow())
        tryExpr.catchPatterns.add(pat)
        tryExpr.catchBlocks.add(f.Block([f.Integer(2)], f.intTy))
        f.Add("raw_array_in_try", [tryExpr], f.intTy, params: [nTry])

        let nPlain = f.Parameter("n", f.intTy)
        f.Add("raw_array_plain", [makeRawByItem(CreateRefExpr(nPlain)), f.Integer(1)], f.intTy, params: [nPlain])

        let stats = BuildNative(f)
        let isConstExpr = { body: ChirFuncArena, valId: ValId =>
            var found = false
            for (ei in 0..body.ExprCount()) {
                let row = body.ReadExpr(ei)
                if ((row.flags & ARENA_DELETED) == 0 && row.result == valId &&
                    ArenaKind(body, ei) == ExprKind.CONSTANT) {
                    found = true
                }
            }
            found
        }

        let checkVArray = { fnName: String, expectItemConst: Bool, expectInitConst: Bool =>
            let body = ArenaASTBody(stats.arena, fnName)
            var seen = false
            for (ei in 0..body.ExprCount()) {
                let er = body.ReadExpr(ei)
                if ((er.flags & ARENA_DELETED) == 0 && ArenaKind(body, ei) == ExprKind.VARRAY_BUILDER) {
                    seen = true
                    @Expect(isConstExpr(body, body.Operand(ei, 1u32)), expectItemConst)
                    @Expect(isConstExpr(body, body.Operand(ei, 2u32)), expectInitConst)
                }
            }
            @Expect(seen, true)
        }
        checkVArray("varray_repeat_func", false, true)
        checkVArray("varray_gen_func", true, false)

        let countKind = { fnName: String, targetKind: ExprKind =>
            let body = ArenaASTBody(stats.arena, fnName)
            var cnt = 0
            for (ei in 0..body.ExprCount()) {
                let er = body.ReadExpr(ei)
                if ((er.flags & ARENA_DELETED) == 0 && ArenaKind(body, ei) == targetKind) {
                    cnt += 1
                }
            }
            cnt
        }
        @Expect(countKind("raw_array_in_try", ExprKind.TRY_RAW_ARRAY_ALLOCATE), 1)
        @Expect(countKind("raw_array_in_try", ExprKind.RAW_ARRAY_ALLOCATE), 0)
        @Expect(countKind("raw_array_plain", ExprKind.RAW_ARRAY_ALLOCATE), 1)
        @Expect(countKind("raw_array_plain", ExprKind.TRY_RAW_ARRAY_ALLOCATE), 0)
    }

    @TestCase
    func arktsInteropPackageUsesItsShortMangling(): Unit {
        let f = ArenaASTFixture()
        f.ast.fullPackageName = "std.interop.arkts"
        f.Add("value", [f.Integer(7)], f.intTy)
        let types = BuildNative(f).arena.typeArena
        var short = false
        for (i in 0..types.FunctionCount()) {
            let name = types.ReadString(types.ReadFunction(UInt32(i)).name)
            @Expect(!name.contains("std.interop.arkts"))
            if (name == GLOBAL_VALUE_PREFIX + "_CGPcsiiHv") { short = true }
        }
        @Expect(short)
    }
}
