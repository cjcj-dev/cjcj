import cjcj::frontend.*
import cjcj::option.OutputMode
import std.env.getVariable

main(args: Array<String>) {
    let invocation = CompilerInvocation()
    let opts = invocation.globalOptions
    opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
    opts.executablePath = opts.cangjieHome + "/bin/cjc"
    opts.output = args[0] + "/"
    opts.outputMode = OutputMode.STATIC_LIB
    opts.disableCodeGen = true
    opts.importPaths.add(args[0])
    opts.SetCompilationCachedPath()
    opts.UpdateCachedDirName("probe")
    opts.srcFiles.add(args[1])
    opts.pluginPaths.add(args[2])
    let diag = DiagnosticEngine()
    let instance = CompilerInstance(invocation, diag)
    instance.buildTrie = false
    if (instance.Compile(stage: CompileStage.SEMA)) { throw IllegalStateException("bad() was accepted") }
    let record = diag.getPluginDiagnostics()[0]
    let edit = record.fixes[0].edits[0]
    println(record.code + " " + record.related[0].span.file + " " + edit.span.file + " ${edit.span.startLine}:${edit.span.startCol}-${edit.span.endLine}:${edit.span.endCol}")
    if (record.code != "COMPOSE001" || record.span.startLine != 5 || record.span.startCol != 20 ||
        record.related[0].span.startLine != 9 || !record.related[0].span.file.endsWith("ui_lib.cj") ||
        edit.span.file != args[1] || edit.span.startLine != 5 || edit.span.endLine != 5 ||
        edit.span.startCol != 1 || edit.span.endCol != 1 || edit.replacement != "@Composable\n") {
        throw IllegalStateException("wrong diagnostic")
    }
    println("verified insertion")
}
