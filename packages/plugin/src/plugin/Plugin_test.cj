package cjcj.plugin

import std.collection.HashMap
import std.unittest.*
import std.unittest.testmacro.*

@Test
class PluginTest {
    @TestCase
    func editRanges(): Unit {
        let s = Span("a.cj", 2, 3, 4, 5)
        let start = TextEdit.insertBefore(s, "@Marker\n")
        let end = TextEdit.insertAfter(s, "tail")
        @Expect(start.span.endLine, 2)
        @Expect(start.span.endCol, 3)
        @Expect(end.span.startLine, 4)
        @Expect(end.span.startCol, 5)
        @Expect(TextEdit.delete(s).replacement, "")
        @Expect(TextEdit.replace(s, "new").replacement, "new")
    }

    @TestCase
    func diagnosticWire(): Unit {
        let s = Span("file", 1, 1, 2, 3)
        let d = Diagnostic(Severity.ERROR, "bad", s, code: "P1", related: [RelatedSpan(s, "related")],
            fixes: [QuickFix("fix", [TextEdit.insertBefore(s, "a\n")])])
        let j = PluginJsonReader(encodeDiagnostic(d).toArray()).parse()
        @Expect(str(j, "code"), "P1")
        @Expect(str(j.list("related")[0], "message"), "related")
        @Expect(str(j.list("fixes")[0].list("edits")[0], "replacement"), "a\n")
    }

    @TestCase
    func expressionWire(): Unit {
        let plan = IrPatchPlan()
        let e = IrStaticCall("rt.render", [IrConstBool(true), IrConstString("a\"b"), IrConstInt64(-9)])
        plan.add("before", "0", "", "", [e])
        let j = PluginJsonReader(plan.serialize().toArray()).parse()
        let args = j.list("patches")[0].list("args")[0].list("args")
        @Expect(str(args[0], "value"), "true")
        @Expect(str(args[1], "value"), "a\"b")
        @Expect(str(args[2], "value"), "-9")
    }

    @TestCase
    func constantWireFallbacksOnOverflowAndMalformedNumbers(): Unit {
        let json = """
            {"id":"0","name":"f","qualifiedName":"p.f","mangledName":"f","kind":"FUNC_DECL",
            "signature":"() -> Unit","span":{"file":"a.cj","startLine":1,"startCol":1,"endLine":1,"endCol":2},
            "annotations":[{"name":"Tag","span":{"file":"a.cj","startLine":1,"startCol":1,"endLine":1,"endCol":2},
            "args":[
              {"name":"okInt","kind":"int","value":"42","items":[]},
              {"name":"bigU64","kind":"int","value":"18446744073709551615","items":[]},
              {"name":"okFloat","kind":"float","value":"3.25","items":[]},
              {"name":"hexFloat","kind":"float","value":"0x1.fp3","items":[]},
              {"name":"badFloat","kind":"float","value":"1.2.3","items":[]}
            ]}],
            "paramTypes":[],"returnType":{"name":"Unit","typeArgs":[],"isGeneric":false,"mangledName":""},
            "pluginMeta":{}}
            """
        let sym = symbol(PluginJsonReader(json.toArray()).parse())
        let args = sym.annotations[0].args
        match (args["okInt"]) {
            case ConstValue.INT(v) => @Expect(v, 42)
            case _ => @Assert(false)
        }
        match (args["bigU64"]) {
            case ConstValue.IDENT(v) => @Expect(v, "18446744073709551615")
            case _ => @Assert(false)
        }
        match (args["okFloat"]) {
            case ConstValue.FLOAT(v) => @Expect(v, 3.25)
            case _ => @Assert(false)
        }
        match (args["hexFloat"]) {
            case ConstValue.FLOAT(v) => @Expect(v, 15.5)
            case _ => @Assert(false)
        }
        match (args["badFloat"]) {
            case ConstValue.IDENT(v) => @Expect(v, "1.2.3")
            case _ => @Assert(false)
        }
    }

    @TestCase
    func appendHiddenParamEncodesFullTypeRef(): Unit {
        let plan = IrPatchPlan()
        let sym = SymbolRef("7", "foo", "pkg.foo", "_CN3pkg3fooHv", "FUNC_DECL", "() -> Unit",
            Span("a.cj", 1, 1, 1, 5), [], [], TypeRef("Unit"), HashMap<String, String>())
        let fn = IrFuncHandle(plan, sym, 1)
        let elem = TypeRef("Int64")
        let boxTy = TypeRef("Box<Int64>", mangledName: "_CN3dep3Box", typeArgs: [elem], isGeneric: false)
        let _ = fn.appendHiddenParam("$ctx", boxTy)
        let j = PluginJsonReader(plan.serialize().toArray()).parse()
        let patch = j.list("patches")[0]
        @Expect(str(patch, "op"), "param")
        let tr = readType(patch.required("typeRef"))
        @Expect(tr.name, "Box<Int64>")
        @Expect(tr.mangledName, "_CN3dep3Box")
        @Assert(tr.typeArgs.size, 1)
        @Expect(tr.typeArgs[0].name, "Int64")
    }

    @TestCase
    func decodeFieldLengthRejectsOversizedFramesBeforeAllocation(): Unit {
        @Expect(decodeFieldLength([0x10u8, 0x00u8, 0x00u8, 0x00u8], MAX_JSON_FRAME), 16)
        var rejected = false
        try {
            let _ = decodeFieldLength([0xFFu8, 0xFFu8, 0xFFu8, 0x7Fu8], MAX_JSON_FRAME)
        } catch (e: IllegalArgumentException) {
            rejected = true
            @Expect(e.message, "plugin frame too large")
        }
        @Expect(rejected, true)
    }
}
