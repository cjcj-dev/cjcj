package cjcj::frontend

import cjcj::ast.{Attribute, ClassDecl}
import cjcj::option.{OrderedInput, OutputMode}

// Consume the marker before macro expansion. The normal parser, type checker
// and linker handle the generated entry, including checking the base class.
func SynthesizePluginEntry(ci: CompilerInstance): Bool {
    let opts = ci.invocation.globalOptions
    for (pkg in ci.GetSourcePackages()) {
        var entry = ""
        for (file in pkg.files) {
            for (decl in file.decls) {
                let annotations = decl.GetAnnotationsOrNone() ?? continue
                for (i in 0..annotations.size where annotations[i].identifier.Val() == "CompilerPlugin") {
                    if (!entry.isEmpty() || !(decl is ClassDecl) || !decl.TestAttr(Attribute.PUBLIC)) {
                        ci.diag.Diagnose(DiagCategory.OTHER, decl.begin, "expected one public @CompilerPlugin class")
                        return false
                    }
                    entry = decl.identifier.Val()
                    annotations.remove(at: i)
                    break
                }
            }
        }
        if (entry.isEmpty()) { continue }
        let source = if (opts.target.IsWasm()) {
            "main() { PluginRuntime.run(${entry}()) }"
        } else if (opts.outputMode == OutputMode.SHARED_LIB) {
            "@C\npublic func cjcj_plugin_v2_dispatch(request: CString): CString {\n" +
                "    PluginRuntime.dispatchNative(${entry}(), request)\n}\n" +
            "@C\npublic func cjcj_plugin_v2_free(ptr: CString): Unit {\n" +
                "    PluginRuntime.freeNative(ptr)\n}"
        } else { continue }
        let header = if (pkg.fullPackageName == "default") { "" } else { "package ${pkg.fullPackageName}\n" }
        AddPluginSource(ci, pkg, "compiler", "entry.cj", header + "import cjcj.plugin.*\n" + source + "\n")
    }
    true
}

func LinkPluginSDK(ci: CompilerInstance): Unit {
    let opts = ci.invocation.globalOptions
    for (pkg in ci.importManager.getOrThrow().GetAllImportedPackages() where pkg.fullPackageName == "cjcj.plugin") {
        opts.inputLibraryOrder.add(OrderedInput("cjcj.plugin", UInt64.Max))
        return
    }
}
