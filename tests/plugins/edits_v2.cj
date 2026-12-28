package ops
import cjcj.plugin.*

@CompilerPlugin
public class Ops <: CompilerPlugin {
    public override prop meta: PluginMeta { get() { PluginMeta("ops", "1") } }
    public override func registerGenerators(reg: DeclarationGeneratorRegistry): Unit {
        reg.onPackage({ ctx =>
            ctx.addFile("print.cj", "func extra(): Unit { println(\"file\") }")
            ctx.addTopLevelDecl("func generated(): Unit { println(\"decl\") }")
        })
        reg.onAnnotated("Marker", { ctx, sym => ctx.replaceBody(sym, "extra()\ngenerated()\nfirst(1)\nsecond(false)") })
    }
    public override func registerLowering(reg: IrLoweringRegistry): Unit {
        reg.onPreOpt({ _, view =>
            for (call in view.callsWhere({ c => c.callee.name == "first" })) {
                call.rewriteCallArgs([IrConstInt64(42)])
            }
            for (call in view.callsWhere({ c => c.callee.name == "second" })) {
                call.replaceCall("sample.third", [IrConstString("replaced"), IrConstBool(true)])
            }
        })
        reg.onPostOpt({ _, view =>
            for (fn in view.functionsWithAnnotation("Marker")) {
                fn.insertAfter(IrStaticCall("sample.extra", []))
            }
        })
    }
}
