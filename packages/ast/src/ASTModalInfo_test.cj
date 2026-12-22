package cjcj::ast

import std.unittest.*
import std.unittest.testmacro.*

@Test
class ModalInputsTest {
    // A declaration without a parameter list, e.g. one known only by its function type.
    private func TypedOnly(modes: Array<ASTMode>): FuncDecl {
        let int = PrimitiveTy(TypeKind.TYPE_INT64)
        let cfg = FuncTyConfig()
        cfg.paramModes = modes
        let fd = FuncDecl()
        fd.SetTy(FuncTy(Array<Ty>(modes.size, repeat: int), int, cfg: cfg))
        return fd
    }

    private func WithParams(modes: Array<ASTMode>): FuncDecl {
        let fd = FuncDecl()
        let body = FuncBody()
        let list = FuncParamList()
        for (mode in modes) {
            let param = FuncParam()
            let node = RefType()
            node.modal = Some(ASTModalInfo(mode, INVALID_POSITION, INVALID_POSITION, INVALID_POSITION))
            param.typeNode = Some(node)
            list.params.add(param)
        }
        body.paramLists.add(list)
        fd.funcBody = Some(body)
        return fd
    }

    @TestCase
    func parameterModesComeFromTheFunctionType(): Unit {
        let half = TypedOnly([ASTMode.NOT, ASTMode.HALF])
        @Expect(HasModalInputs(half))
        @Expect(!HasModalInputs(TypedOnly([ASTMode.NOT, ASTMode.NOT])))
        @Expect(!SameModalInputs(half, TypedOnly([ASTMode.NOT, ASTMode.NOT])))
        @Expect(SameModalInputs(half, TypedOnly([ASTMode.NOT, ASTMode.HALF])))
        @Expect(SameModalInputs(half, WithParams([ASTMode.NOT, ASTMode.HALF])))
        @Expect(!SameModalInputs(half, WithParams([ASTMode.HALF, ASTMode.NOT])))
    }

    @TestCase
    func parameterCountsMustAgree(): Unit {
        let one = WithParams([ASTMode.NOT])
        let two = WithParams([ASTMode.NOT, ASTMode.HALF])
        @Expect(!SameModalInputs(one, two))
        @Expect(!SameModalInputs(two, one))
        @Expect(SameModalInputs(two, WithParams([ASTMode.NOT, ASTMode.HALF])))
        @Expect(SameModalInputs(WithParams([]), FuncDecl()))
    }
}
