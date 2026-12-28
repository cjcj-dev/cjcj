package compose
import cjcj::ast.{CallExpr, Decl, FuncDecl, Node, VisitAction, Walker}
import cjcj::meta_transformation.*
import std.collection.ArrayList

private func composable(decl: Decl): Bool {
    for (annotation in decl.annotations) {
        if (annotation.identifier.Val() == "Composable") { return true }
    }
    return false
}

class Compose <: CompilerPlugin {
    public func describe(): PluginDescriptor {
        PluginDescriptor("compose", "1.0", PLUGIN_ABI_VERSION, 0, PLUGIN_ALL_STAGES)
    }

    public func onParse(ctx: AstPluginContext): Unit {
        if (ctx.options.get("generate") == Some("true")) {
            ctx.addSource("helper.cj", "public func composeHelper(render: () -> Int64): Int64 { render() }")
        }
    }

    public func onSema(ctx: SemaPluginContext): Unit {
        let stack = ArrayList<FuncDecl>()
        let _ = Walker(ctx.pkg, visitPre: { n: Node =>
            if (let Some(fn) <- (n as FuncDecl)) { stack.add(fn) }
            if (let Some(call) <- (n as CallExpr) && !stack.isEmpty() &&
                !composable(stack[stack.size - 1]) && (let Some(base) <- call.baseFunc) &&
                (let Some(target) <- base.GetTarget()) && composable(target)) {
                let p = call.begin
                ctx.emitError("non-@Composable function calls @Composable " + target.identifier.Val(),
                    filePath: ctx.sources.GetSource(p.fileID).path, line: Int32(p.line), column: Int32(p.column),
                    hint: Some("Annotate the caller with @Composable"))
            }
            VisitAction.WALK_CHILDREN
        }, visitPost: { n: Node =>
            if (n is FuncDecl) { stack.remove(at: stack.size - 1) }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }

    public func onChirPreOpt(ctx: ChirPluginContext): Unit { ctx.emitNote("pre") }
    public func onChirPostOpt(ctx: ChirPluginContext): Unit { ctx.emitNote("post") }
}

@C
public func cjcj_plugin_register_v1(token: Int64): Bool {
    PluginHostRegistry.register(token, Compose())
}
