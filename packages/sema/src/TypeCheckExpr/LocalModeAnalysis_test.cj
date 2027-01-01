package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, Position}
import cjcj::sema.{CallSiteMode, ExtendBoxMarker, TypeManager}
import cjcj::sema.Desugar.AddOptionBox
import cjcj::sema.Desugar.AfterTypeCheck.DesugarDeclsForPackage
import std.collection.{ArrayList, HashSet}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CopyReturnExclaveTest {
    private let tm = TypeManager()
    private let diag = DiagnosticEngine()
    private let pkg = Package("copy_return_test")
    private let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    private let nothingTy = TypeManager.GetNothingTy()

    private func OptionTy(payload: Ty): Ty {
        let decl = EnumDecl()
        decl.identifier = SrcIdentifier("Option")
        decl.fullPackageName = "std.core"
        let ty = tm.GetEnumTy(decl, typeArgs: [payload])
        let some = FuncDecl()
        some.identifier = SrcIdentifier("Some")
        some.outerDecl = decl
        some.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        some.SetTy(tm.GetFunctionTy([payload], ty))
        decl.constructors.add(some)
        return ty
    }

    private func Function(target: Ty, input!: Option<Ty> = None, inputMode!: ASTMode = ASTMode.NOT): FuncBody {
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let decl = FuncDecl()
        decl.identifier = SrcIdentifier("convert")
        decl.curFile = file
        file.decls.add(decl)
        let fnBody = FuncBody()
        fnBody.curFile = file
        fnBody.funcDecl = decl
        decl.funcBody = fnBody
        let block = Block()
        block.SetTy(target)
        fnBody.body = block
        let cfg = FuncTyConfig()
        cfg.retMode = ASTMode.FULL
        let params = FuncParamList()
        var types: Array<Ty> = []
        if (let Some(ty) <- input) {
            types = [ty]
            cfg.paramModes = [inputMode]
            let param = FuncParam()
            param.identifier = SrcIdentifier("value")
            param.SetTy(ty)
            params.params.add(param)
        }
        fnBody.paramLists.add(params)
        let signature = tm.GetFunctionTy(types, target, cfg: cfg)
        fnBody.SetTy(signature)
        decl.SetTy(signature)
        return fnBody
    }

    private func Call(result: Ty): CallExpr {
        let decl = FuncDecl()
        decl.identifier = SrcIdentifier("produce")
        decl.SetTy(tm.GetFunctionTy([], result))
        return CreateCallExpr(CreateRefExpr(decl), ArrayList<FuncArg>(), decl, result, CallKind.CALL_DECLARED_FUNCTION)
    }

    private func Return(fnBody: FuncBody, value: Expr): ReturnExpr {
        let ret = ReturnExpr()
        ret.refFuncBody = fnBody
        ret.expr = value
        ret.SetTy(nothingTy)
        return ret
    }

    private func Analyze(): Unit {
        AddCurFile(pkg)
        LocalModeAnalysis(diag, tm).Resolve(pkg)
    }

    private func capturedExclave(block: Block): (VarDecl, ExclaveExpr) {
        @Assert(block.body.size, 2)
        let temporary = (block.body[0] as VarDecl) ?? throw IllegalStateException("Expected capture temporary")
        let exclave = (block.body[1] as ExclaveExpr) ?? throw IllegalStateException("Expected exclave after capture")
        @Expect(exclave.TestAttr(Attribute.COMPILER_ADD), true)
        return (temporary, exclave)
    }

    @TestCase
    func ConditionalExplicitReturnBoxesSomeInsideExclave(): Unit {
        let optionTy = OptionTy(intTy)
        let fnBody = Function(optionTy, input: optionTy, inputMode: ASTMode.FULL)
        let value = Call(intTy)
        let ret = Return(fnBody, value)
        let arm = Block()
        arm.SetTy(nothingTy)
        arm.body.add(ret)
        let branch = IfExpr()
        branch.condExpr = Call(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        branch.thenBody = arm
        branch.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let block = fnBody.body.getOrThrow()
        block.body.add(branch)
        let existing = CreateRefExpr(fnBody.paramLists[0].params[0])
        block.body.add(existing)

        Analyze()
        @Assert(diag.GetErrorCount(), 0u64)
        DesugarDeclsForPackage(pkg, false)
        AddOptionBox(tm, pkg)

        @Assert(ret.desugarExpr.isSome(), true)
        @Expect(ret.expr.isNone(), true)
        @Expect(refEq(block.body[0], branch), true)
        @Expect(refEq(arm.body[0], ret), true)
        let captured = ret.desugarExpr.flatMap({ expr => expr as Block }) ??
            throw IllegalStateException("Expected a capture block on the return")
        let (temporary, exclave) = capturedExclave(captured)
        @Expect(refEq(temporary.initializer.getOrThrow(), value), true)
        @Expect(refEq(value.GetTy().getOrThrow(), intTy), true)
        let inner = exclave.body.getOrThrow().body
        @Assert(inner.size, 1)
        let boxed = (inner[0] as Expr) ?? throw IllegalStateException("Expected an exclave expression")
        let some = boxed.desugarExpr.flatMap({ expr => expr as CallExpr }) ??
            throw IllegalStateException("Expected a boxing call")
        @Expect(some.resolvedMode == ASTMode.FULL, true)
        @Expect(some.resolvedFunction.getOrThrow().identifier.Val(), "Some")
        @Assert(some.args.size, 1)
        @Expect(refEq(some.args[0].expr.getOrThrow().GetTarget().getOrThrow(), temporary), true)
        let last = (block.body[1] as ReturnExpr) ?? throw IllegalStateException("Expected a final return")
        @Expect(last.desugarExpr.isNone(), true)
    }

    @TestCase
    func ImplicitCopyableStructReturnSetsInterfaceTargetInsideExclave(): Unit {
        let copyable = InterfaceDecl()
        copyable.identifier = SrcIdentifier("Copyable")
        copyable.fullPackageName = "std.core"
        let view = InterfaceDecl()
        view.identifier = SrcIdentifier("View")
        let viewTy = tm.GetInterfaceTy(view, [])
        let data = StructDecl()
        data.identifier = SrcIdentifier("Value")
        for (parent in [tm.GetInterfaceTy(copyable, []), viewTy]) {
            let inherited = RefType()
            inherited.SetTy(parent)
            data.inheritedTypes.add(inherited)
        }
        let dataTy = tm.GetStructTy(data, [])
        @Assert(tm.IsModalCopyType(dataTy), true)
        let fnBody = Function(viewTy)
        let original = Call(dataTy)
        let block = fnBody.body.getOrThrow()
        block.body.add(original)

        Analyze()
        @Assert(diag.GetErrorCount(), 0u64)
        DesugarDeclsForPackage(pkg, false)
        AddOptionBox(tm, pkg)

        let (temporary, exclave) = capturedExclave(block)
        @Expect(refEq(temporary.initializer.getOrThrow(), original), true)
        ExtendBoxMarker.Mark(tm, pkg)
        @Expect(exclave.TestAttr(Attribute.NEED_AUTO_BOX), true)
        let conversion = exclave.body.getOrThrow()
        @Expect(refEq(conversion.GetTy().getOrThrow(), viewTy), true)
        @Expect(conversion.resolvedMode == ASTMode.FULL, true)
        @Assert(conversion.body.size, 1)
        let reference = (conversion.body[0] as RefExpr) ?? throw IllegalStateException("Expected a capture reference")
        @Expect(refEq(reference.GetTy().getOrThrow(), dataTy), true)
        @Expect(refEq(reference.GetTarget().getOrThrow(), temporary), true)
    }

    @TestCase
    func AlreadyLocalOptionReturnsDirectly(): Unit {
        let ty = OptionTy(intTy)
        let fnBody = Function(ty, input: ty, inputMode: ASTMode.FULL)
        let value = CreateRefExpr(fnBody.paramLists[0].params[0])
        let ret = Return(fnBody, value)
        fnBody.body.getOrThrow().body.add(ret)

        Analyze()
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(ret.desugarExpr.isNone(), true)
        @Expect(refEq(ret.expr.getOrThrow(), value), true)
    }

    @TestCase
    func CopyReturnInsideWrittenExclaveKeepsItsBoundary(): Unit {
        let fnBody = Function(OptionTy(intTy))
        let value = Call(intTy)
        let ret = Return(fnBody, value)
        let inside = Block()
        inside.SetTy(nothingTy)
        inside.body.add(ret)
        let exclave = ExclaveExpr()
        exclave.SetTy(nothingTy)
        exclave.body = inside
        fnBody.body.getOrThrow().body.add(exclave)

        Analyze()
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(ret.desugarExpr.isNone(), true)
        @Expect(refEq(ret.expr.getOrThrow(), value), true)
    }

    @TestCase
    func NonCopyableLocalValueCannotImplicitlyConvertToLocalOption(): Unit {
        let decl = ClassDecl()
        decl.identifier = SrcIdentifier("Payload")
        let payload = tm.GetClassTy(decl, [])
        @Assert(tm.IsModalCopyType(payload), false)
        let fnBody = Function(OptionTy(payload), input: payload, inputMode: ASTMode.FULL)
        let value = CreateRefExpr(fnBody.paramLists[0].params[0])
        value.DisableAttr(Attribute.COMPILER_ADD)
        value.begin = Position(2, 12)
        value.end = Position(2, 17)
        let ret = Return(fnBody, value)
        fnBody.body.getOrThrow().body.add(ret)

        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
        @Expect(ret.desugarExpr.isNone(), true)
        @Expect(refEq(ret.expr.getOrThrow(), value), true)
    }
}

@Test
class LocalModeSpecAlignmentTest {
    private var tm = TypeManager()
    private var diag = DiagnosticEngine()
    private var pkg = Package("local_mode_spec_test")
    private let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    private let nothingTy = TypeManager.GetNothingTy()

    private func Reset(): Unit {
        tm = TypeManager()
        diag = DiagnosticEngine()
        pkg = Package("local_mode_spec_test")
    }

    private func OptionTy(payload: Ty): Ty {
        let decl = EnumDecl()
        decl.identifier = SrcIdentifier("Option")
        decl.fullPackageName = "std.core"
        let ty = tm.GetEnumTy(decl, typeArgs: [payload])
        let some = FuncDecl()
        some.identifier = SrcIdentifier("Some")
        some.outerDecl = decl
        some.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        some.SetTy(tm.GetFunctionTy([payload], ty))
        decl.constructors.add(some)
        return ty
    }

    private func Function(target: Ty, input!: Option<Ty> = None, inputMode!: ASTMode = ASTMode.NOT): FuncBody {
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let decl = FuncDecl()
        decl.identifier = SrcIdentifier("fn")
        decl.curFile = file
        file.decls.add(decl)
        let fnBody = FuncBody()
        fnBody.curFile = file
        fnBody.funcDecl = decl
        decl.funcBody = fnBody
        let block = Block()
        block.SetTy(target)
        fnBody.body = block
        let cfg = FuncTyConfig()
        cfg.retMode = ASTMode.FULL
        let params = FuncParamList()
        var types: Array<Ty> = []
        if (let Some(ty) <- input) {
            types = [ty]
            cfg.paramModes = [inputMode]
            let param = FuncParam()
            param.identifier = SrcIdentifier("value")
            param.SetTy(ty)
            params.params.add(param)
        }
        fnBody.paramLists.add(params)
        let signature = tm.GetFunctionTy(types, target, cfg: cfg)
        fnBody.SetTy(signature)
        decl.SetTy(signature)
        return fnBody
    }

    private func Call(result: Ty): CallExpr {
        let decl = FuncDecl()
        decl.identifier = SrcIdentifier("produce")
        decl.SetTy(tm.GetFunctionTy([], result))
        return CreateCallExpr(CreateRefExpr(decl), ArrayList<FuncArg>(), decl, result, CallKind.CALL_DECLARED_FUNCTION)
    }

    private func Return(fnBody: FuncBody, value: Expr): ReturnExpr {
        let ret = ReturnExpr()
        ret.refFuncBody = fnBody
        ret.expr = value
        ret.SetTy(nothingTy)
        return ret
    }

    private func Analyze(): Unit {
        AddCurFile(pkg)
        LocalModeAnalysis(diag, tm).Resolve(pkg)
    }

    private func MakeClass(name: String): (ClassDecl, ClassTy) {
        let decl = ClassDecl()
        decl.identifier = SrcIdentifier(name)
        decl.body = ClassBody()
        let ty = tm.GetClassTy(decl, [])
        decl.SetTy(ty)
        return (decl, ty)
    }

    private func MakeCtor(owner: ClassDecl, mode: ASTMode): FuncDecl {
        let ctor = FuncDecl()
        ctor.identifier = SrcIdentifier("init")
        ctor.outerDecl = owner
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        let body = FuncBody()
        body.funcDecl = ctor
        let params = FuncParamList()
        if (mode != ASTMode.NOT) {
            params.receiverModal = Some(ASTModalInfo(mode, Position(1, 1), Position(1, 2), Position(1, 8)))
            ctor.modifiers.add(Modifier(TokenKind.EXCLAVE, Position(1, 1)))
        }
        body.paramLists.add(params)
        let block = Block()
        block.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        body.body = block
        let sig = tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        body.SetTy(sig)
        ctor.SetTy(sig)
        ctor.funcBody = body
        owner.body.getOrThrow().decls.add(ctor)
        return ctor
    }

    private func MarkPos(node: Node): Unit {
        node.DisableAttr(Attribute.COMPILER_ADD)
        node.begin = Position(2, 1)
        node.end = Position(2, 10)
    }

    @TestCase
    func BreakCrossingExclaveIsRejectedAndInnerLoopBreakIsAllowed(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(payloadTy)
        let outerLoop = WhileExpr()
        outerLoop.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let outerLoopBody = Block()
        outerLoopBody.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let exclave = ExclaveExpr()
        exclave.SetTy(nothingTy)
        let exclaveBody = Block()
        exclaveBody.SetTy(payloadTy)

        let badBreak = JumpExpr()
        badBreak.isBreak = true
        badBreak.refLoop = Some(outerLoop)
        badBreak.SetTy(nothingTy)
        MarkPos(badBreak)
        exclaveBody.body.add(badBreak)

        let innerLoop = WhileExpr()
        innerLoop.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let innerLoopBody = Block()
        innerLoopBody.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let goodBreak = JumpExpr()
        goodBreak.isBreak = true
        goodBreak.refLoop = Some(innerLoop)
        goodBreak.SetTy(nothingTy)
        MarkPos(goodBreak)
        innerLoopBody.body.add(goodBreak)
        innerLoop.body = innerLoopBody
        exclaveBody.body.add(innerLoop)

        exclave.body = exclaveBody
        outerLoopBody.body.add(exclave)
        outerLoop.body = outerLoopBody
        fnBody.body.getOrThrow().body.add(outerLoop)

        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func ExternalLocalInterfaceAssignmentForbidsStructBoxing(): Unit {
        Reset()
        let iface = InterfaceDecl()
        iface.identifier = SrcIdentifier("I")
        let ifaceTy = tm.GetInterfaceTy(iface, [])
        let structDecl = StructDecl()
        structDecl.identifier = SrcIdentifier("S")
        let structTy = tm.GetStructTy(structDecl, [])
        let (implDecl, implTy) = MakeClass("Impl")
        let _ = implDecl
        let (boxDecl, boxTy) = MakeClass("Box")
        let field = VarDecl()
        field.identifier = SrcIdentifier("f")
        field.outerDecl = boxDecl
        field.EnableAttr(Attribute.IN_CLASSLIKE)
        field.SetTy(ifaceTy)
        boxDecl.body.getOrThrow().decls.add(field)

        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("assignIface")
        file.decls.add(fn)
        let fb = FuncBody()
        fb.funcDecl = fn
        fn.funcBody = fb
        let pList = FuncParamList()
        let pBox = FuncParam(); pBox.identifier = SrcIdentifier("b"); pBox.SetTy(boxTy)
        let pStruct = FuncParam(); pStruct.identifier = SrcIdentifier("s"); pStruct.SetTy(structTy)
        let pClass = FuncParam(); pClass.identifier = SrcIdentifier("c"); pClass.SetTy(implTy)
        pList.params.add(all: [pBox, pStruct, pClass])
        fb.paramLists.add(pList)
        let cfg = FuncTyConfig()
        cfg.paramModes = [ASTMode.FULL, ASTMode.FULL, ASTMode.FULL]
        let sig = tm.GetFunctionTy([boxTy, structTy, implTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
        fb.SetTy(sig); fn.SetTy(sig)
        let block = Block(); block.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))

        // b.f = c (class -> interface): allowed
        let lhsOk = MemberAccess()
        lhsOk.baseExpr = CreateRefExpr(pBox)
        lhsOk.SetTarget(field); lhsOk.SetTy(ifaceTy)
        let rhsOk = CreateRefExpr(pClass)
        MarkPos(rhsOk)
        let assignOk = AssignExpr()
        assignOk.leftValue = lhsOk; assignOk.rightExpr = rhsOk
        assignOk.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        block.body.add(assignOk)

        // b.f = s (struct -> interface): rejected
        let lhsBad = MemberAccess()
        lhsBad.baseExpr = CreateRefExpr(pBox)
        lhsBad.SetTarget(field); lhsBad.SetTy(ifaceTy)
        let rhsBad = CreateRefExpr(pStruct)
        MarkPos(rhsBad)
        let assignBad = AssignExpr()
        assignBad.leftValue = lhsBad; assignBad.rightExpr = rhsBad
        assignBad.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        block.body.add(assignBad)

        fb.body = block
        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func callSiteJoinsCopyableBranchesLikeLifetimeAnalysis(): Unit {
        Reset()
        let (_, objTy) = MakeClass("Obj")
        let local = Call(objTy)
        local.modal = ASTModalInfo(ASTMode.FULL, Position(1, 1), Position(1, 2), Position(1, 8))
        let branch = Block()
        branch.SetTy(objTy)
        branch.body.add(local)
        let other = LitConstExpr()
        other.SetTy(intTy)
        let expr = IfExpr()
        expr.thenBody = branch
        expr.elseBody = other
        @Expect(CallSiteMode(tm, expr, ASTMode.NOT, HashSet<Decl>()) == Some(ASTMode.FULL))
        expr.elseBody = Call(objTy)
        @Expect(CallSiteMode(tm, expr, ASTMode.NOT, HashSet<Decl>()) == Some(ASTMode.HALF))
    }

    @TestCase
    func AsExprOnExternalLocalDowngradesToHalf(): Unit {
        Reset()
        let (_, objTy) = MakeClass("Obj")
        let (_, subTy) = MakeClass("Sub")
        let optSubTy = OptionTy(subTy)
        let fnBody = Function(optSubTy, input: objTy, inputMode: ASTMode.FULL)
        let cast = AsExpr()
        cast.leftExpr = CreateRefExpr(fnBody.paramLists[0].params[0])
        cast.SetTy(optSubTy)
        MarkPos(cast)
        fnBody.body.getOrThrow().body.add(cast)

        Analyze()
        @Expect(cast.resolvedMode == ASTMode.HALF, true)
        @Expect(diag.GetErrorCount() > 0u64, true)
    }

    @TestCase
    func FinalizerSupermodeCheckRejectsNarrowFinalizerAndAcceptsHalf(): Unit {
        Reset()
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)

        let (badCls, _) = MakeClass("BadFin")
        let _ = MakeCtor(badCls, ASTMode.NOT)
        let _ = MakeCtor(badCls, ASTMode.FULL)
        let badFin = FuncDecl()
        badFin.identifier = SrcIdentifier("~init")
        badFin.outerDecl = badCls
        MarkPos(badFin)
        let badFinBody = FuncBody(); badFinBody.funcDecl = badFin
        badFinBody.paramLists.add(FuncParamList())
        badFinBody.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
        badFin.SetTy(badFinBody.GetTy().getOrThrow())
        badFin.funcBody = badFinBody
        badCls.body.getOrThrow().decls.add(badFin)
        file.decls.add(badCls)

        let (okCls, _) = MakeClass("OkFin")
        let _ = MakeCtor(okCls, ASTMode.NOT)
        let _ = MakeCtor(okCls, ASTMode.FULL)
        let okFin = FuncDecl()
        okFin.identifier = SrcIdentifier("~init")
        okFin.outerDecl = okCls
        MarkPos(okFin)
        let okFinBody = FuncBody(); okFinBody.funcDecl = okFin
        let okParams = FuncParamList()
        okParams.receiverModal = Some(ASTModalInfo(ASTMode.HALF, Position(1, 1), Position(1, 2), Position(1, 8)))
        okFinBody.paramLists.add(okParams)
        okFinBody.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
        okFin.SetTy(okFinBody.GetTy().getOrThrow())
        okFin.funcBody = okFinBody
        okCls.body.getOrThrow().decls.add(okFin)
        file.decls.add(okCls)

        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func OptionalParamLocalFullDefaultMarksHelperExclave(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("withOpt")
        file.decls.add(fn)
        let fb = FuncBody(); fb.funcDecl = fn; fn.funcBody = fb
        let pList = FuncParamList()
        let param = FuncParam()
        param.identifier = SrcIdentifier("s")
        param.SetTy(payloadTy)
        let defExpr = Call(payloadTy)
        defExpr.expectedLocalMode = Some(ASTMode.FULL)
        defExpr.resolvedMode = ASTMode.FULL
        // Simulate a local!-returning helper call as default value
        let mkFn = FuncDecl(); mkFn.identifier = SrcIdentifier("mk")
        let mkCfg = FuncTyConfig(); mkCfg.retMode = ASTMode.FULL
        mkFn.SetTy(tm.GetFunctionTy([], payloadTy, cfg: mkCfg))
        let mkCall = CreateCallExpr(CreateRefExpr(mkFn), ArrayList<FuncArg>(), mkFn, payloadTy, CallKind.CALL_DECLARED_FUNCTION)
        param.assignment = mkCall

        let helper = FuncDecl()
        helper.identifier = SrcIdentifier("s.0")
        helper.ownerFunc = Some(fn)
        helper.EnableAttr(Attribute.HAS_INITIAL)
        let hBody = FuncBody(); hBody.funcDecl = helper; helper.funcBody = hBody
        hBody.paramLists.add(FuncParamList())
        let hBlock = Block(); hBlock.SetTy(payloadTy)
        let mkCall2 = CreateCallExpr(CreateRefExpr(mkFn), ArrayList<FuncArg>(), mkFn, payloadTy, CallKind.CALL_DECLARED_FUNCTION)
        hBlock.body.add(Return(hBody, mkCall2))
        hBody.body = hBlock
        let hCfg = FuncTyConfig(); hCfg.retMode = ASTMode.FULL
        let hSig = tm.GetFunctionTy([], payloadTy, cfg: hCfg)
        hBody.SetTy(hSig); helper.SetTy(hSig)
        param.desugarDecl = Some(helper)

        pList.params.add(param)
        fb.paramLists.add(pList)
        let block = Block(); block.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        fb.body = block
        let cfg = FuncTyConfig(); cfg.paramModes = [ASTMode.FULL]
        let sig = tm.GetFunctionTy([payloadTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
        fb.SetTy(sig); fn.SetTy(sig)

        Analyze()
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(HasLocalModifier(helper, TokenKind.EXCLAVE), true)
    }

    @TestCase
    func MemberVarInitializerChecksConstructorModes(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let mkFn = FuncDecl(); mkFn.identifier = SrcIdentifier("mk")
        let mkCfg = FuncTyConfig(); mkCfg.retMode = ASTMode.FULL
        mkFn.SetTy(tm.GetFunctionTy([], payloadTy, cfg: mkCfg))

        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)

        // Mixed-mode class with non-Copyable member initializer -> rejected
        let (mixed, _) = MakeClass("Mixed")
        let _ = MakeCtor(mixed, ASTMode.NOT)
        let _ = MakeCtor(mixed, ASTMode.FULL)
        let mixedField = VarDecl()
        mixedField.identifier = SrcIdentifier("s")
        mixedField.outerDecl = mixed
        mixedField.EnableAttr(Attribute.IN_CLASSLIKE)
        mixedField.SetTy(payloadTy)
        let mixedInit = Call(payloadTy)
        MarkPos(mixedInit)
        mixedField.initializer = mixedInit
        mixed.body.getOrThrow().decls.add(mixedField)
        file.decls.add(mixed)

        // Uniform local! class with local! member initializer -> allowed
        let (uniform, _) = MakeClass("Uniform")
        let _ = MakeCtor(uniform, ASTMode.FULL)
        let uniformField = VarDecl()
        uniformField.identifier = SrcIdentifier("s")
        uniformField.outerDecl = uniform
        uniformField.EnableAttr(Attribute.IN_CLASSLIKE)
        uniformField.SetTy(payloadTy)
        uniformField.initializer = CreateCallExpr(CreateRefExpr(mkFn), ArrayList<FuncArg>(), mkFn, payloadTy, CallKind.CALL_DECLARED_FUNCTION)
        uniform.body.getOrThrow().decls.add(uniformField)
        file.decls.add(uniform)

        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func ExternalLocalIfAndMatchPatternDowngradeToHalf(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(payloadTy, input: payloadTy, inputMode: ASTMode.FULL)
        let param = fnBody.paramLists[0].params[0]

        let branch = IfExpr()
        branch.condExpr = Call(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        let thenBlock = Block(); thenBlock.SetTy(payloadTy)
        thenBlock.body.add(CreateRefExpr(param))
        let elseBlock = Block(); elseBlock.SetTy(payloadTy)
        elseBlock.body.add(CreateRefExpr(param))
        branch.thenBody = thenBlock
        branch.elseBody = elseBlock
        branch.SetTy(payloadTy)
        MarkPos(branch)
        fnBody.body.getOrThrow().body.add(branch)

        Analyze()
        @Expect(branch.resolvedMode == ASTMode.HALF, true)
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func CFunctionRejectsLocalModeParamsAndReturn(): Unit {
        Reset()
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("cf")
        fn.EnableAttr(Attribute.C)
        file.decls.add(fn)
        let fb = FuncBody(); fb.funcDecl = fn; fn.funcBody = fb
        fb.EnableAttr(Attribute.C)
        let pList = FuncParamList()
        let p = FuncParam(); p.identifier = SrcIdentifier("x"); p.SetTy(intTy); MarkPos(p)
        pList.params.add(p)
        fb.paramLists.add(pList)
        let cfg = FuncTyConfig(); cfg.isC = true; cfg.paramModes = [ASTMode.FULL]; cfg.retMode = ASTMode.HALF
        let sig = tm.GetFunctionTy([intTy], intTy, cfg: cfg)
        fb.SetTy(sig); fn.SetTy(sig)
        let block = Block(); block.SetTy(intTy)
        fb.body = block

        Analyze()
        @Expect(diag.GetErrorCount(), 2u64)
    }

    @TestCase
    func NestedFuncLocalHalfModeAllowsLocalHalfCapture(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), input: payloadTy, inputMode: ASTMode.HALF)
        let param = fnBody.paramLists[0].params[0]
        let outerBlock = fnBody.body.getOrThrow()

        // @ local? func okInner() { let _ = param }
        let okInner = FuncDecl()
        okInner.identifier = SrcIdentifier("okInner")
        okInner.modal = Some(ASTModalInfo(ASTMode.HALF, Position(1, 1), Position(1, 2), Position(1, 8)))
        let okBody = FuncBody(); okBody.funcDecl = okInner; okInner.funcBody = okBody
        okBody.paramLists.add(FuncParamList())
        let okBlock = Block(); okBlock.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let okRef = CreateRefExpr(param); MarkPos(okRef)
        okBlock.body.add(okRef)
        okBody.body = okBlock
        let unitSig = tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        okBody.SetTy(unitSig); okInner.SetTy(unitSig)
        outerBlock.body.add(okInner)

        // @ ~local func badInner() { let _ = param }
        let badInner = FuncDecl()
        badInner.identifier = SrcIdentifier("badInner")
        let badBody = FuncBody(); badBody.funcDecl = badInner; badInner.funcBody = badBody
        badBody.paramLists.add(FuncParamList())
        let badBlock = Block(); badBlock.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let badRef = CreateRefExpr(param); MarkPos(badRef)
        badBlock.body.add(badRef)
        badBody.body = badBlock
        badBody.SetTy(unitSig); badInner.SetTy(unitSig)
        outerBlock.body.add(badInner)

        Analyze()
        @Expect(okInner.resolvedMode == ASTMode.HALF, true)
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func ExclaveInsideFinallyIsAllowedWhileExclaveInsideTryIsRejected(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(payloadTy)
        let block = fnBody.body.getOrThrow()

        let tryExpr = TryExpr()
        tryExpr.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let tryBlock = Block(); tryBlock.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let badEx = ExclaveExpr(); badEx.SetTy(nothingTy); MarkPos(badEx)
        let badExBody = Block(); badExBody.SetTy(payloadTy)
        badEx.body = badExBody
        tryBlock.body.add(badEx)
        tryExpr.tryBlock = tryBlock

        let finBlock = Block(); finBlock.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let goodEx = ExclaveExpr(); goodEx.SetTy(nothingTy); MarkPos(goodEx)
        let goodExBody = Block(); goodExBody.SetTy(payloadTy)
        goodEx.body = goodExBody
        finBlock.body.add(goodEx)
        tryExpr.finallyBlock = finBlock

        block.body.add(tryExpr)
        Analyze()
        @Expect(diag.GetErrorCount(), 1u64)
    }

    @TestCase
    func ReturnTerminatedIfBranchesAllowedInLocalFullFunction(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(payloadTy)
        fnBody.funcDecl.getOrThrow().modifiers.add(Modifier(TokenKind.EXCLAVE, Position(1, 1)))

        let mkFn = FuncDecl(); mkFn.identifier = SrcIdentifier("mk")
        let mkCfg = FuncTyConfig(); mkCfg.retMode = ASTMode.FULL
        mkFn.SetTy(tm.GetFunctionTy([], payloadTy, cfg: mkCfg))

        let noneDecl = VarDecl(); noneDecl.identifier = SrcIdentifier("None")
        noneDecl.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        noneDecl.SetTy(payloadTy)

        let branch = IfExpr()
        branch.condExpr = Call(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        let thenBlock = Block(); thenBlock.SetTy(nothingTy)
        let mkCall = CreateCallExpr(CreateRefExpr(mkFn), ArrayList<FuncArg>(), mkFn, payloadTy, CallKind.CALL_DECLARED_FUNCTION)
        thenBlock.body.add(Return(fnBody, mkCall))
        let elseBlock = Block(); elseBlock.SetTy(nothingTy)
        elseBlock.body.add(Return(fnBody, CreateRefExpr(noneDecl)))
        branch.thenBody = thenBlock
        branch.elseBody = elseBlock
        // Bidirectional sema types the if-expr with the target return type even when both arms return.
        branch.SetTy(payloadTy)
        MarkPos(branch)
        fnBody.body.getOrThrow().body.add(branch)

        Analyze()
        @Expect(diag.GetErrorCount(), 0u64)
    }

    @TestCase
    func InternalLocalAndNullaryEnumIfBranchesAllowedInLocalFullFunction(): Unit {
        Reset()
        let (_, payloadTy) = MakeClass("Payload")
        let fnBody = Function(payloadTy)
        fnBody.funcDecl.getOrThrow().modifiers.add(Modifier(TokenKind.EXCLAVE, Position(1, 1)))

        let mkFn = FuncDecl(); mkFn.identifier = SrcIdentifier("mk")
        let mkCfg = FuncTyConfig(); mkCfg.retMode = ASTMode.FULL
        mkFn.SetTy(tm.GetFunctionTy([], payloadTy, cfg: mkCfg))

        let noneDecl = VarDecl(); noneDecl.identifier = SrcIdentifier("None")
        noneDecl.EnableAttr(Attribute.ENUM_CONSTRUCTOR)
        noneDecl.SetTy(payloadTy)

        let branch = IfExpr()
        branch.condExpr = Call(TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN))
        let thenBlock = Block(); thenBlock.SetTy(payloadTy)
        let mkCall = CreateCallExpr(CreateRefExpr(mkFn), ArrayList<FuncArg>(), mkFn, payloadTy, CallKind.CALL_DECLARED_FUNCTION)
        thenBlock.body.add(mkCall)
        let elseBlock = Block(); elseBlock.SetTy(payloadTy)
        elseBlock.body.add(CreateRefExpr(noneDecl))
        branch.thenBody = thenBlock
        branch.elseBody = elseBlock
        branch.SetTy(payloadTy)
        MarkPos(branch)
        fnBody.body.getOrThrow().body.add(branch)

        Analyze()
        @Expect(diag.GetErrorCount(), 0u64)
    }

    @TestCase
    func NestedLambdaInsideExclaveRejectsOuterLocalVar(): Unit {
        Reset()
        let (_, boxTy) = MakeClass("Box")
        let fnBody = Function(intTy, input: boxTy, inputMode: ASTMode.FULL)
        let block = fnBody.body.getOrThrow()

        // Outer non-Copyable @local? local variable declared outside `exclave`.
        let outerVar = VarDecl()
        outerVar.identifier = SrcIdentifier("b")
        outerVar.SetTy(boxTy)
        outerVar.resolvedMode = ASTMode.HALF
        let varTypeNode = RefType()
        varTypeNode.SetTy(boxTy)
        varTypeNode.resolvedMode = ASTMode.HALF
        outerVar.typeNode = varTypeNode
        let initVal = Call(boxTy)
        initVal.resolvedMode = ASTMode.HALF
        outerVar.initializer = initVal
        block.body.add(outerVar)

        // ExclaveExpr containing a nested lambda that captures `b`.
        let lamBody = FuncBody()
        let lamBlock = Block()
        lamBlock.SetTy(intTy)
        let refB = CreateRefExpr(outerVar)
        MarkPos(refB)
        lamBlock.body.add(refB)
        lamBody.body = lamBlock
        lamBody.paramLists.add(FuncParamList())
        lamBody.SetTy(tm.GetFunctionTy([], intTy))
        let lam = LambdaExpr()
        lam.funcBody = lamBody
        lam.SetTy(tm.GetFunctionTy([], intTy))

        let exBlock = Block()
        exBlock.SetTy(intTy)
        exBlock.body.add(lam)
        let exclave = ExclaveExpr()
        exclave.body = exBlock
        exclave.SetTy(nothingTy)
        MarkPos(exclave)
        block.body.add(exclave)

        Analyze()
        @Expect(diag.GetErrorCount() > 0u64, true)
    }

    @TestCase
    func InstancePropAccessAndStoreRejectExternalLocalReceiver(): Unit {
        Reset()
        let (boxDecl, boxTy) = MakeClass("Box")
        let (_, itemTy) = MakeClass("Item")

        let propDecl = PropDecl()
        propDecl.identifier = SrcIdentifier("p")
        propDecl.outerDecl = boxDecl
        propDecl.EnableAttr(Attribute.IN_CLASSLIKE)
        propDecl.isVar = true
        propDecl.SetTy(itemTy)
        let propTypeNode = RefType()
        propTypeNode.SetTy(itemTy)
        propTypeNode.resolvedMode = ASTMode.FULL
        propDecl.typeNode = propTypeNode
        propDecl.resolvedMode = ASTMode.FULL

        // Case 1: MemberAccess `x.p` on external `x: Box @local!` outside exclave -> rejected.
        let fnBody = Function(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), input: boxTy, inputMode: ASTMode.FULL)
        let paramX = fnBody.paramLists[0].params[0]
        let getProp = MemberAccess()
        let baseRef = CreateRefExpr(paramX)
        MarkPos(baseRef)
        getProp.baseExpr = baseRef
        getProp.field = SrcIdentifier("p")
        getProp.target = propDecl
        getProp.SetTy(itemTy)
        MarkPos(getProp)
        fnBody.body.getOrThrow().body.add(getProp)

        Analyze()
        @Expect(diag.GetErrorCount() > 0u64, true)

        // Case 2: AssignExpr `x.p = inner` on external `x: Box @local!` with internal `inner: Item @local!` -> rejected.
        Reset()
        let (boxDecl2, boxTy2) = MakeClass("Box2")
        let (_, itemTy2) = MakeClass("Item2")
        let propDecl2 = PropDecl()
        propDecl2.identifier = SrcIdentifier("p")
        propDecl2.outerDecl = boxDecl2
        propDecl2.EnableAttr(Attribute.IN_CLASSLIKE)
        propDecl2.isVar = true
        propDecl2.SetTy(itemTy2)
        let propTypeNode2 = RefType()
        propTypeNode2.SetTy(itemTy2)
        propTypeNode2.resolvedMode = ASTMode.FULL
        propDecl2.typeNode = propTypeNode2
        propDecl2.resolvedMode = ASTMode.FULL

        let fnBody2 = Function(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), input: boxTy2, inputMode: ASTMode.FULL)
        let paramX2 = fnBody2.paramLists[0].params[0]
        let lhs = MemberAccess()
        let baseRef2 = CreateRefExpr(paramX2)
        MarkPos(baseRef2)
        lhs.baseExpr = baseRef2
        lhs.field = SrcIdentifier("p")
        lhs.target = propDecl2
        lhs.SetTy(itemTy2)
        MarkPos(lhs)
        let mkItem = FuncDecl()
        mkItem.identifier = SrcIdentifier("mkItem")
        let mkCfg = FuncTyConfig()
        mkCfg.retMode = ASTMode.FULL
        mkItem.SetTy(tm.GetFunctionTy([], itemTy2, cfg: mkCfg))
        let rhs = CreateCallExpr(CreateRefExpr(mkItem), ArrayList<FuncArg>(), mkItem, itemTy2, CallKind.CALL_DECLARED_FUNCTION)
        MarkPos(rhs)
        let assign = AssignExpr()
        assign.leftValue = lhs
        assign.rightExpr = rhs
        assign.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        MarkPos(assign)
        fnBody2.body.getOrThrow().body.add(assign)

        Analyze()
        @Expect(diag.GetErrorCount() > 0u64, true)
    }

    // `this.f = v` in `~init(this @local?)` or `exclave init(this @local?, v)`.
    private func FieldStoreErrors(finalizer: Bool, valueMode: ASTMode, ownField!: Bool = false): UInt64 {
        Reset()
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let (_, valueTy) = MakeClass("Value")
        let (owner, ownerTy) = MakeClass("Owner")
        file.decls.add(owner)
        let field = VarDecl()
        field.identifier = SrcIdentifier("f")
        field.outerDecl = owner
        field.EnableAttr(Attribute.IN_CLASSLIKE)
        field.SetTy(valueTy)
        owner.body.getOrThrow().decls.add(field)
        let fd = MakeCtor(owner, ASTMode.HALF)
        if (finalizer) {
            fd.identifier = SrcIdentifier("~init")
            fd.DisableAttr(Attribute.CONSTRUCTOR)
            fd.modifiers.clear()
        }
        MarkPos(fd)
        let body = fd.funcBody.getOrThrow()
        let param = FuncParam(); param.identifier = SrcIdentifier("v"); param.SetTy(valueTy)
        body.paramLists[0].params.add(param)
        let cfg = FuncTyConfig()
        cfg.paramModes = [valueMode]
        let sig = tm.GetFunctionTy([valueTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
        body.SetTy(sig); fd.SetTy(sig)
        func fieldOfThis(): MemberAccess {
            let receiver = CreateRefExpr("this")
            receiver.isThis = true
            receiver.SetTarget(owner); receiver.SetTy(ownerTy)
            let access = MemberAccess()
            access.baseExpr = receiver
            access.SetTarget(field); access.SetTy(valueTy)
            return access
        }
        let value: Expr = if (ownField) { fieldOfThis() } else { CreateRefExpr(param) }
        MarkPos(value)
        let assign = AssignExpr()
        assign.leftValue = fieldOfThis(); assign.rightExpr = value
        assign.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        body.body.getOrThrow().body.add(assign)
        Analyze()
        return diag.GetErrorCount()
    }

    @TestCase
    func FinalizerFieldStoreRejectsLocalValues(): Unit {
        // A finalizer also runs for heap objects, so only heap values and the object's own fields fit.
        @Expect(FieldStoreErrors(true, ASTMode.NOT), 0u64)
        @Expect(FieldStoreErrors(true, ASTMode.HALF), 1u64)
        @Expect(FieldStoreErrors(true, ASTMode.FULL), 1u64)
        @Expect(FieldStoreErrors(true, ASTMode.HALF, ownField: true), 0u64)
        // The object of a `@local?` constructor is itself `@local?`, so it may keep local arguments.
        @Expect(FieldStoreErrors(false, ASTMode.NOT), 0u64)
        @Expect(FieldStoreErrors(false, ASTMode.HALF), 0u64)
    }

    // `init(v) { this(v) }`, where the callee is `exclave init(this @local?, v: Value @local?)`.
    private func DelegationErrors(callerMode: ASTMode, valueMode: ASTMode): UInt64 {
        Reset()
        let file = File()
        file.curPackage = pkg
        pkg.files.add(file)
        let (_, valueTy) = MakeClass("Value")
        let (owner, _) = MakeClass("Owner")
        file.decls.add(owner)
        func ctor(receiver: ASTMode, paramMode: ASTMode): (FuncDecl, FuncParam) {
            let fd = MakeCtor(owner, receiver)
            fd.EnableAttr(Attribute.IN_CLASSLIKE)
            MarkPos(fd)
            let body = fd.funcBody.getOrThrow()
            let param = FuncParam(); param.identifier = SrcIdentifier("v"); param.SetTy(valueTy)
            body.paramLists[0].params.add(param)
            let cfg = FuncTyConfig()
            cfg.paramModes = [paramMode]
            let sig = tm.GetFunctionTy([valueTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
            body.SetTy(sig); fd.SetTy(sig)
            return (fd, param)
        }
        let (callee, _) = ctor(ASTMode.HALF, ASTMode.HALF)
        let (caller, param) = ctor(callerMode, valueMode)
        let base = CreateRefExpr(callee)
        base.isThis = true
        let value = CreateRefExpr(param)
        MarkPos(value)
        let call = CreateCallExpr(base, ArrayList<FuncArg>([CreateFuncArg(value)]), callee,
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), CallKind.CALL_DECLARED_FUNCTION)
        caller.funcBody.getOrThrow().body.getOrThrow().body.add(call)
        Analyze()
        return diag.GetErrorCount()
    }

    @TestCase
    func HeapConstructorDelegationRejectsLocalArguments(): Unit {
        @Expect(DelegationErrors(ASTMode.NOT, ASTMode.NOT), 0u64)
        @Expect(DelegationErrors(ASTMode.NOT, ASTMode.HALF), 1u64)
        @Expect(DelegationErrors(ASTMode.NOT, ASTMode.FULL), 1u64)
        @Expect(DelegationErrors(ASTMode.HALF, ASTMode.HALF), 0u64)
    }

    // `return synchronized(m) { value }`, as written or after DesugarSynchronizedExpr.
    private func SynchronizedReturnErrors(valueMode: ASTMode, desugared: Bool): UInt64 {
        Reset()
        let (_, ty) = MakeClass("Value")
        let fnBody = Function(ty, input: ty, inputMode: valueMode)
        let value = CreateRefExpr(fnBody.paramLists[0].params[0])
        MarkPos(value)
        let inner = Block(); inner.SetTy(ty)
        inner.body.add(value)
        MarkPos(inner)
        let sync = SynchronizedExpr(); sync.SetTy(ty)
        MarkPos(sync)
        if (desugared) {
            let tryExpr = TryExpr(); tryExpr.SetTy(ty)
            tryExpr.tryBlock = inner
            tryExpr.isDesugaredFromSyncBlock = true
            MarkPos(tryExpr)
            let lowered = Block(); lowered.SetTy(ty)
            lowered.body.add(tryExpr)
            MarkPos(lowered)
            sync.desugarExpr = lowered
        } else {
            sync.body = inner
        }
        fnBody.body.getOrThrow().body.add(Return(fnBody, sync))
        Analyze()
        if (valueMode == ASTMode.HALF) { @Expect(sync.resolvedMode == ASTMode.HALF, true) }
        return diag.GetErrorCount()
    }

    @TestCase
    func SynchronizedExprKeepsTheModeOfItsBody(): Unit {
        for (desugared in [false, true]) {
            // The function returns `@local!`: an external `@local!` value fits, `@local?` does not.
            @Expect(SynchronizedReturnErrors(ASTMode.FULL, desugared), 0u64)
            @Expect(SynchronizedReturnErrors(ASTMode.HALF, desugared) > 0u64, true)
        }
    }
}
