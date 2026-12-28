package metrics
import cjcj::meta_transformation.*

class Metrics <: CompilerPlugin {
    public func describe(): PluginDescriptor {
        PluginDescriptor("metrics", "1.0", PLUGIN_ABI_VERSION, 10, PLUGIN_STAGE_CHIR_PRE_OPT | PLUGIN_STAGE_CHIR_POST_OPT)
    }

    private func count(ctx: ChirPluginContext, stage: String): Unit {
        if (ctx.options.size != 1 || ctx.options.get("mode") != Some("count")) {
            ctx.emitError("expected only metrics:mode=count")
        } else {
            ctx.emitNote("${stage} functions=${ctx.arena.FunctionCount()}")
        }
    }

    public func onChirPreOpt(ctx: ChirPluginContext): Unit { count(ctx, "pre") }
    public func onChirPostOpt(ctx: ChirPluginContext): Unit { count(ctx, "post") }
}

@C
public func cjcj_plugin_register_v1(token: Int64): Bool {
    PluginHostRegistry.register(token, Metrics())
}
