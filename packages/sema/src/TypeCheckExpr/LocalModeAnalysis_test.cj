package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, Position}
import cjcj::sema.{ExtendBoxMarker, TypeManager}
import cjcj::sema.Desugar.AddOptionBox
import cjcj::sema.Desugar.AfterTypeCheck.DesugarDeclsForPackage
import std.collection.ArrayList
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
        let captured = (ret.desugarExpr.getOrThrow() as Block).getOrThrow()
        @Assert(captured.body.size, 2)
        let temporary = (captured.body[0] as VarDecl).getOrThrow()
        @Expect(refEq(temporary.initializer.getOrThrow(), value), true)
        @Expect(refEq(value.GetTy().getOrThrow(), intTy), true)
        let exclave = (captured.body[1] as ExclaveExpr).getOrThrow()
        @Expect(exclave.TestAttr(Attribute.COMPILER_ADD), true)
        let inner = exclave.body.getOrThrow().body
        @Assert(inner.size, 1)
        let some = ((inner[0] as Expr).getOrThrow().desugarExpr.getOrThrow() as CallExpr).getOrThrow()
        @Expect(some.resolvedMode == ASTMode.FULL, true)
        @Expect(some.resolvedFunction.getOrThrow().identifier.Val(), "Some")
        @Assert(some.args.size, 1)
        @Expect(refEq(some.args[0].expr.getOrThrow().GetTarget().getOrThrow(), temporary), true)
        @Expect((block.body[1] as ReturnExpr).getOrThrow().desugarExpr.isNone(), true)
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

        @Assert(block.body.size, 2)
        let temporary = (block.body[0] as VarDecl).getOrThrow()
        @Expect(refEq(temporary.initializer.getOrThrow(), original), true)
        let exclave = (block.body[1] as ExclaveExpr).getOrThrow()
        @Expect(exclave.TestAttr(Attribute.COMPILER_ADD), true)
        ExtendBoxMarker.Mark(tm, pkg)
        @Expect(exclave.TestAttr(Attribute.NEED_AUTO_BOX), true)
        let conversion = exclave.body.getOrThrow()
        @Expect(refEq(conversion.GetTy().getOrThrow(), viewTy), true)
        @Expect(conversion.resolvedMode == ASTMode.FULL, true)
        @Assert(conversion.body.size, 1)
        let reference = (conversion.body[0] as RefExpr).getOrThrow()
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
