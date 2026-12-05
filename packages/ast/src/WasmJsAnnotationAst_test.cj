package cjcj::ast

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsAnnotationAstTest {
    @TestCase
    func cloneKeepsOptionsAndOwnsItsSourceArguments(): Unit {
        let anno = Annotation("JS", JS, Position(1, 1, 1))
        var info = WasmJsAnnotationInfo()
        info.name = Some("renamed")
        info.globalObject = Some(WasmJsGlobal.OBJECT("Math"))
        info.property = true
        info.getter = true
        info.isAsync = true
        anno.wasmJsInfo = Some(info)
        let arg = FuncArg()
        arg.expr = LitConstExpr(LitConstKind.STRING, "renamed")
        anno.args.add(arg)

        let copy = (ASTCloner.Clone(anno) as Annotation).getOrThrow()
        @Expect(copy.kind == anno.kind, true)
        @Expect(copy.identifier.Val(), "JS")
        @Expect(refEq(copy.args[0], arg), false)
        @Expect(refEq(copy.args[0].expr.getOrThrow(), arg.expr.getOrThrow()), false)
        @Assert(copy.wasmJsInfo.isSome(), true)
        let options = copy.wasmJsInfo.getOrThrow()
        @Expect(options.name.getOrThrow(), "renamed")
        @Expect(options.property && options.getter && options.isAsync, true)
        match (options.globalObject.getOrThrow()) {
            case WasmJsGlobal.OBJECT(name) => @Expect(name, "Math")
            case _ => @Expect(false, true)
        }
        info.name = Some("originalOnly")
        anno.wasmJsInfo = Some(info)
        @Expect(copy.wasmJsInfo.getOrThrow().name.getOrThrow(), "renamed")
    }

    @TestCase
    func walkAndPrintKeepAnnotationAndItsArgument(): Unit {
        let annotation = Annotation("JS", JS, Position(1, 1, 1))
        let arg = FuncArg()
        arg.expr = LitConstExpr(LitConstKind.BOOL, "true")
        annotation.args.add(arg)
        let walked = ArrayList<ASTKind>()
        let _ = Walker(annotation, visitPre: { node: Node =>
            walked.add(node.astKind)
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(walked.size, 3)
        @Expect(walked[0] == ASTKind.ANNOTATION, true)
        @Expect(walked[1] == ASTKind.FUNC_ARG, true)
        @Expect(walked[2] == ASTKind.LIT_CONST_EXPR, true)
        let printed = PrintNode(annotation)
        @Expect(printed.contains("Annotation: JS"), true)
        @Expect(printed.contains("true"), true)
    }

    @TestCase
    func attributesHaveIndependentBitsAndNames(): Unit {
        let pack = AttributePack()
        let kinds = [Attribute.JS_IMPORT, Attribute.JS_EXPORT, Attribute.JS_EXPORT_IGNORE, Attribute.JS_ASYNC]
        let names = ["JS_IMPORT", "JS_EXPORT", "JS_EXPORT_IGNORE", "JS_ASYNC"]
        for (i in 0..kinds.size) {
            pack.SetAttr(kinds[i], true)
            @Expect(pack.GetAllIdxOfAttr().size, 1)
            @Expect(pack.TestAttr(kinds[i]), true)
            @Expect(pack.Clone().ToString(), "[" + names[i] + "]")
            @Expect(pack.TestAttr(Attribute.ARKTS_HAS_THIS), false)
            pack.SetAttr(kinds[i], false)
        }
        @Expect(pack.GetRawAttrs()[1], 0u64)
        @Expect(AttributeIndex(Attribute.AST_ATTR_END), 97)
    }
}
