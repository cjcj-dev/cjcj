package cjcj.plugin

import std.collection.*
import std.convert.*

public open class CompilerPlugin {
    public open prop meta: PluginMeta { get() { PluginMeta("", "") } }
    public open func registerGenerators(_: DeclarationGeneratorRegistry): Unit {}
    public open func registerCheckers(_: SemaCheckerRegistry): Unit {}
    public open func registerLowering(_: IrLoweringRegistry): Unit {}
}

public open class PluginContext {
    let plan: IrPatchPlan
    let options: HashMap<String, String>
    public let packageName: String
    public let targetTriple: String

    init(req: PluginJson, plan: IrPatchPlan) {
        this.plan = plan
        this.options = readMap(req.required("options"))
        packageName = req.required("packageName").stringValue()
        targetTriple = req.required("targetTriple").stringValue()
    }

    public func boolOption(key: String): Bool { options[key] == "true" }
    public func intOption(key: String): Int64 { Int64.parse(options[key]) }
    public func stringOption(key: String): String { options[key] }
    public func report(d: Diagnostic): Unit { plan.diagnostics.add(encodeDiagnostic(d)) }
    public func reportNote(message: String, span: Span): Unit { report(Diagnostic(Severity.NOTE, message, span)) }
    public func reportWarning(message: String, span: Span): Unit { report(Diagnostic(Severity.WARNING, message, span)) }
    public func reportError(message: String, span: Span): Unit { report(Diagnostic(Severity.ERROR, message, span)) }
    public func reportNote(message: String): Unit { reportNote(message, Span("", 0, 0, 0, 0)) }
    public func reportWarning(message: String): Unit { reportWarning(message, Span("", 0, 0, 0, 0)) }
    public func reportError(message: String): Unit { reportError(message, Span("", 0, 0, 0, 0)) }

    public func writeSymbolMeta(sym: SymbolRef, key: String, value: String): Unit {
        sym.pluginMeta[key] = value
        plan.add("meta", sym.id, key, value, [])
    }

    public func readSymbolMeta(sym: SymbolRef, key: String): Option<String> { sym.getPluginMeta(key) }
}

public class DeclGenContext <: PluginContext {
    init(req: PluginJson, plan: IrPatchPlan) { super(req, plan) }
    public func addFile(fileName: String, source: String): Unit { plan.add("file", "", fileName, source, []) }
    public func addTopLevelDecl(source: String): Unit { plan.add("decl", "", "", source, []) }
    public func addMember(target: SymbolRef, memberSource: String): Unit {
        plan.add("member", target.id, "", memberSource, [])
    }
    public func replaceBody(target: SymbolRef, newBodySource: String): Unit {
        plan.add("body", target.id, "", newBodySource, [])
    }
}

public class SemaCheckContext <: PluginContext {
    init(req: PluginJson, plan: IrPatchPlan) { super(req, plan) }
}

public class DeclarationGeneratorRegistry {
    let hooks = ArrayList<(DeclGenContext, Array<SymbolRef>) -> Unit>()
    public func onPackage(f: (DeclGenContext) -> Unit): Unit { hooks.add({ ctx, _ => f(ctx) }) }
    public func onAnnotated(name: String, f: (DeclGenContext, SymbolRef) -> Unit): Unit {
        hooks.add({ ctx, decls => for (d in decls where d.hasAnnotation(name)) { f(ctx, d) } })
    }
}

public class SemaCheckerRegistry {
    let hooks = ArrayList<(SemaCheckContext, Array<SymbolRef>, Array<CallSiteInfo>) -> Unit>()
    public func onPackage(f: (SemaCheckContext) -> Unit): Unit { hooks.add({ ctx, _, _ => f(ctx) }) }
    public func onDecl(f: (SemaCheckContext, SymbolRef) -> Unit): Unit {
        hooks.add({ ctx, decls, _ => for (d in decls) { f(ctx, d) } })
    }
    public func onAnnotated(name: String, f: (SemaCheckContext, SymbolRef) -> Unit): Unit {
        onDecl({ ctx, d => if (d.hasAnnotation(name)) { f(ctx, d) } })
    }
    public func onCall(f: (SemaCheckContext, CallSiteInfo) -> Unit): Unit {
        hooks.add({ ctx, _, calls => for (call in calls) { f(ctx, call) } })
    }
}

public class IrLoweringRegistry {
    let pre = ArrayList<(IrContext, IrModuleView) -> Unit>()
    let post = ArrayList<(IrContext, IrModuleView) -> Unit>()
    public func onPreOpt(f: (IrContext, IrModuleView) -> Unit): Unit { pre.add(f) }
    public func onPostOpt(f: (IrContext, IrModuleView) -> Unit): Unit { post.add(f) }
}
