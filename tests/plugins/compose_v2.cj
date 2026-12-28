package compose_v2

import cjcj.plugin.*

@CompilerPlugin
public class ComposePlugin <: CompilerPlugin {
    public override prop meta: PluginMeta {
        get() {
            PluginMeta("cangjie.compose", "2.0", options: [
                OptionSpec("metrics", OptionType.BOOL, defaultVal: "false"),
                OptionSpec("changed", OptionType.INT, defaultVal: "7"),
                OptionSpec("runtime", OptionType.STRING, defaultVal: "compose_rt")
            ])
        }
    }

    public override func registerGenerators(reg: DeclarationGeneratorRegistry): Unit {
        reg.onAnnotated("Stable", { ctx, sym =>
            ctx.writeSymbolMeta(sym, "compose.stable", "true")
            ctx.addMember(sym, "public func __isStable(): Bool { true }")
        })
    }

    public override func registerCheckers(reg: SemaCheckerRegistry): Unit {
        reg.onAnnotated("Stable", { ctx, sym =>
            if (let Some(ConstValue.STRING(tag)) <- sym.getAnnotation("Stable").getOrThrow().args.get("tag")) {
                if (ctx.packageName == "ui_lib") {
                    ctx.writeSymbolMeta(sym, "compose.tag", tag)
                } else if (tag != "theme" || ctx.readSymbolMeta(sym, "compose.tag") != Some(tag) ||
                    ctx.readSymbolMeta(sym, "compose.stable") != Some("true")) {
                    ctx.reportError("Missing imported metadata for " + sym.name)
                }
            } else {
                ctx.reportError("Missing annotation argument for " + sym.name)
            }
        })
        reg.onCall({ ctx, call =>
            if (call.callee.hasAnnotation("Composable") && !call.caller.hasAnnotation("Composable") &&
                !call.caller.hasAnnotation("Entry")) {
                let fix = QuickFix("Annotate the caller with @Composable",
                    [TextEdit.insertBefore(call.caller.declSpan, "@Composable\n")])
                ctx.report(Diagnostic(Severity.ERROR, "Only composable functions can call " + call.callee.name,
                    call.span, code: "COMPOSE001", related: [RelatedSpan(call.callee.declSpan, "Declared here")],
                    fixes: [fix], hint: Some("Use a composable caller")))
            }
        })
    }

    public override func registerLowering(reg: IrLoweringRegistry): Unit {
        reg.onPreOpt({ ctx, module =>
            let runtime = ctx.stringOption("runtime")
            for (fn in module.functionsWithAnnotation("Composable")) {
                let composer = fn.appendHiddenParam("$composer", ctx.types.resolveType(runtime + ".Composer"))
                fn.appendHiddenParam("$changed", ctx.types.int32)
                ctx.writeSymbolMeta(fn, "compose.arity", fn.userParamCount.toString())
                fn.wrapBody(before: Some(IrCall(IrParam(composer), "startRestartGroup", [IrConstInt32(fn.stableKey)])),
                    after: Some(IrCall(IrParam(composer), "endRestartGroup", [])))
            }
            for (call in module.callsWhere({ c => c.callee.hasPluginMeta("compose.arity") })) {
                if (call.caller.hasAnnotation("Entry")) {
                    call.appendArgs([IrStaticCall(runtime + ".currentComposer", []), IrConstInt32(Int32(ctx.intOption("changed")))])
                } else {
                    call.appendArgs([IrParam(call.enclosingFunc.hiddenParam("$composer")),
                        IrParam(call.enclosingFunc.hiddenParam("$changed"))])
                }
            }
        })
        reg.onPostOpt({ ctx, module =>
            if (ctx.boolOption("metrics")) { ctx.reportNote("functions=${module.functions().size}") }
        })
    }
}
