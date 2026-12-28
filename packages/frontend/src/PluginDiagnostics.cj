package cjcj::frontend

import cjcj::meta_transformation.{PluginDiagnostic, PluginDiagSeverity}
import std.collection.ArrayList

public class PluginSpan {
    public PluginSpan(public let file: String, public let startLine: Int32, public let startCol: Int32,
        public let endLine: Int32, public let endCol: Int32) {}
}

public class PluginRelatedSpan {
    public PluginRelatedSpan(public let span: PluginSpan, public let message: String) {}
}

public class PluginTextEdit {
    public PluginTextEdit(public let span: PluginSpan, public let replacement: String) {}
}

public class PluginQuickFix {
    public PluginQuickFix(public let title: String, public let edits: Array<PluginTextEdit>) {}
}

public class PluginDiagnosticRecord {
    public PluginDiagnosticRecord(public let pluginId: String, public let severity: PluginDiagSeverity,
        public let code: String, public let message: String, public let span: PluginSpan,
        public let related: Array<PluginRelatedSpan>, public let fixes: Array<PluginQuickFix>,
        public let hint: Option<String>) {}
}

extend PluginJson {
    func text(key: String): String { required(key).stringValue() }

    private func coordinate(key: String): Int32 {
        let n = required(key).numberValue()
        if (n < 0 || n > Int64(Int32.Max)) { throw IllegalArgumentException("invalid plugin coordinate") }
        Int32(n)
    }

    func span(): PluginSpan {
        let s = required("span")
        PluginSpan(s.text("file"), s.coordinate("startLine"), s.coordinate("startCol"),
            s.coordinate("endLine"), s.coordinate("endCol"))
    }
}

func ReportPluginReply(diag: DiagnosticEngine, id: String, reply: PluginJson): Unit {
    for (d in reply.list("diagnostics")) {
        let severity = match (d.text("severity")) {
            case "error" => PluginDiagSeverity.ERROR
            case "warning" => PluginDiagSeverity.WARNING
            case "note" => PluginDiagSeverity.NOTE
            case _ => throw IllegalArgumentException("invalid diagnostic severity")
        }
        let hint = match (d.field("hint")) {
            case Some(PluginJson.Null) | None => None<String>
            case Some(v) => Some(v.stringValue())
        }
        let related = d.list("related").toArray().map({ r => PluginRelatedSpan(r.span(), r.text("message")) })
        let fixes = d.list("fixes").toArray().map({ f =>
            let edits = f.list("edits").toArray().map({ e => PluginTextEdit(e.span(), e.text("replacement")) })
            PluginQuickFix(f.text("title"), edits)
        })
        let s = d.span()
        let code = d.text("code")
        let message = d.text("message")
        diag.pluginRecords.add(PluginDiagnosticRecord(id, severity, code, message, s, related, fixes, hint))
        let help = ArrayList<String>()
        if (let Some(h) <- hint) { help.add(h) }
        for (r in related) {
            help.add("${r.span.file}:${r.span.startLine}:${r.span.startCol}: ${r.message}")
        }
        for (fix in fixes) { help.add("fix: " + fix.title) }
        let prefix = if (code.isEmpty()) { "" } else { "[${code}] " }
        diag.EmitPluginDiagnostic(id, PluginDiagnostic(severity, prefix + message, s.file, s.startLine, s.startCol,
            if (help.isEmpty()) { None } else { Some(String.join(help.toArray(), delimiter: "\n")) }))
    }
}
