package cjcj::basic

import std.collection.*

private let DIAG_JSON_DEEP: Int64 = 3
private let INDENT_WIDTH: Int64 = 4

private func jsonEscape(value: String): String {
    let escaped = StringConvertor.EscapeToJsonString(value)
    // The shared string converter only escapes the named JSON controls.
    let result = StringBuilder()
    let hex = "0123456789abcdef"
    var start: Int64 = 0
    for (i in 0..escaped.size) {
        let byte = Int64(escaped[i])
        if (byte >= 32) { continue }
        result.append(escaped[start..i])
        result.append("\\u00" + hex[byte / 16..byte / 16 + 1] + hex[byte % 16..byte % 16 + 1])
        start = i + 1
    }
    if (start == 0) { return escaped }
    result.append(escaped[start..])
    return result.toString()
}

private func jsonQuote(value: String): String {
    return "\"" + jsonEscape(value) + "\""
}

private func jsonSeverity(severity: DiagSeverity): String {
    return match (severity) {
        case DiagSeverity.DS_ERROR => "error"
        case DiagSeverity.DS_WARNING => "warning"
        case DiagSeverity.DS_NOTE => "note"
        case DiagSeverity.DS_HINT => "hint"
    }
}

private func jsonCategory(category: DiagCategory): String {
    return match (category) {
        case DiagCategory.LEX => "lex"
        case DiagCategory.PARSE => "parse"
        case DiagCategory.PARSE_QUERY => "parse_query"
        case DiagCategory.CONDITIONAL_COMPILATION => "conditional_compilation"
        case DiagCategory.IMPORT_PACKAGE => "import_package"
        case DiagCategory.MODULE => "module"
        case DiagCategory.MACRO_EXPAND => "macro_expand"
        case DiagCategory.SEMA => "sema"
        case DiagCategory.CHIR => "chir"
        case DiagCategory.OTHER => "other"
    }
}

private func jsonWarnGroup(group: WarnGroup): String {
    if (group == WarnGroup.NONE) {
        return "none"
    }
    if (group == WarnGroup.UNGROUPED) {
        return "ungrouped"
    }
    let index = WarnGroupIndex(group)
    if (index >= 0 && index < warnGroupDescrs.size) {
        return warnGroupDescrs[index]
    }
    return "unknown"
}

public class DiagnosticJsonFormatter {
    private let diag: DiagnosticEngine

    public init(diag: DiagnosticEngine) {
        this.diag = diag
    }

    private func byteOffset(source: Source, pos: Position): ?Int64 {
        if (pos.line < 1 || pos.line > source.lineOffsets.size || pos.column < 1) { return None }
        let start = source.lineOffsets[pos.line - 1]
        var end = source.buffer.size
        if (pos.line < source.lineOffsets.size) {
            end = source.lineOffsets[pos.line] - 1
            if (end > start && source.buffer[end - 1] == b'\r') { end-- }
        }
        if (pos.column - 1 > end - start) { return None }
        return Some(start + (pos.column - 1))
    }

    // Offsets refer to the original UTF-8 buffer and the end is exclusive.
    // Synthetic diagnostics can have coordinates without an associated file.
    private func spanJson(range: Range): String {
        let id = range.begin.fileID
        if (range.HasZero() || id != range.end.fileID || !diag.HasSourceManager() ||
            !diag.GetSourceManager().IsSourceFileExist(id)) {
            return "null"
        }
        let source = diag.GetSourceManager().GetSource(id)
        let lo = byteOffset(source, range.begin) ?? return "null"
        let hi = byteOffset(source, range.end) ?? return "null"
        if (hi < lo) { return "null" }
        return "{\"lo\": ${lo}, \"hi\": ${hi}}"
    }

    private func fileJson(pos: Position): String {
        if (diag.HasSourceManager() && diag.GetSourceManager().IsSourceFileExist(pos.fileID)) {
            return jsonQuote(diag.GetSourceManager().GetSource(pos.fileID).path)
        }
        return "null"
    }

    private func fixJson(helps: ArrayList<DiagHelp>): String {
        // Each help is an alternative. Keep all edits of the first actionable
        // suggestion together, including insertions and empty replacements.
        for (help in helps) {
            if (help.substitutions.isEmpty()) { continue }
            let edits = ArrayList<String>()
            for (edit in help.substitutions) {
                edits.add("{\"file\": " + fileJson(edit.range.begin) + ", \"span\": " + spanJson(edit.range) +
                    ", \"replacement\": " + jsonQuote(edit.str) + "}")
            }
            return "{\"message\": " + jsonQuote(help.helpMes) + ", \"edits\": [" +
                String.join(edits.toArray(), delimiter: ", ") + "]}"
        }
        return "null"
    }

    // Count distinct error sites explicitly pointing to an error through a
    // note or secondary hint. Resolve the whole batch before rendering so a
    // caller can precede its callee in source order.
    public func FormatDiagnosticsToJson(batch: Array<Diagnostic>, counts: String): String {
        let callers = HashMap<Range, HashSet<Range>>()
        for (diagnostic in batch) {
            let site = diagnostic.mainHint.range
            if (diagnostic.diagSeverity != DiagSeverity.DS_ERROR || site.HasZero()) { continue }
            let link = { target: Range =>
                if (!target.HasZero() && target != site) {
                    if (!callers.contains(target)) { callers[target] = HashSet<Range>() }
                    callers[target].add(site)
                }
            }
            for (note in diagnostic.subDiags) {
                link(note.mainHint.range)
                for (hint in note.otherHints) { link(hint.range) }
            }
            for (hint in diagnostic.otherHints) { link(hint.range) }
        }
        let entries = batch.map { diagnostic =>
            var blocked: Int64 = 0
            if (diagnostic.diagSeverity == DiagSeverity.DS_ERROR) {
                if (let Some(sites) <- callers.get(diagnostic.mainHint.range)) { blocked = sites.size }
            }
            formatEntry(diagnostic, DIAG_JSON_DEEP, blocked)
        }
        return AssembleDiagnosticJsonString(entries, counts)
    }

    private func structuredFields(deep: Int64, diagnostic: Diagnostic, blocked: Int64): String {
        let indent = Whitespace(deep * INDENT_WIDTH)
        let args = diagnostic.messageArguments.map { arg => jsonQuote(arg) }
        let notes = ArrayList<String>()
        for (note in diagnostic.subDiags) {
            let range = note.mainHint.range
            notes.add("{\"message\": " + jsonQuote(note.subDiagMessage) + ", \"file\": " +
                fileJson(range.begin) + ", \"span\": " + spanJson(range) + "}")
        }
        return indent + "\"schema_version\": 2,\n" +
            indent + "\"span\": " + spanJson(diagnostic.mainHint.range) + ",\n" +
            indent + "\"args\": [" + String.join(args, delimiter: ", ") + "],\n" +
            indent + "\"notes\": [" + String.join(notes.toArray(), delimiter: ", ") + "],\n" +
            indent + "\"fix\": " + fixJson(diagnostic.helps) + ",\n" +
            indent + "\"blocked_callers\": ${blocked},\n"
    }

    public func FormatDiagnosticToJson(diagnostic: Diagnostic, deep!: Int64 = DIAG_JSON_DEEP): String {
        return formatEntry(diagnostic, deep, 0)
    }

    private func formatEntry(diagnostic: Diagnostic, deep: Int64, blocked: Int64): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "{\n")
        let nextDepth = deep + 1
        builder.append(structuredFields(nextDepth, diagnostic, blocked))
        appendField(builder, nextDepth, "DiagKind", diagnosticName(diagnostic), comma: true)
        appendField(builder, nextDepth, "Severity", jsonSeverity(diagnostic.diagSeverity), comma: true)
        appendField(builder, nextDepth, "WarnGroup", jsonWarnGroup(diagnostic.warnGroup), comma: true)
        appendField(builder, nextDepth, "DiagCategory", jsonCategory(diagnostic.diagCategory), comma: true)
        builder.append(FormatDiagnosticMainContentJson(nextDepth, diagnostic))
        builder.append(",\n")
        builder.append(FormatDiagnosticNotesJson(nextDepth, diagnostic.subDiags))
        builder.append(",\n")
        builder.append(FormatDiagnosticHelpsJson(nextDepth, diagnostic.helps))
        builder.append("\n" + Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    public func FormatDiagnosticCountToJsonString(): String {
        let builder = StringBuilder()
        builder.append(Whitespace(INDENT_WIDTH) + "\"Num\":{\n")
        let deep: Int64 = 2
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Errors\": ${diag.GetErrorCount()},\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"PrintedErrors\": ${diag.GetErrorPrintCount()},\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Warnings\": ${diag.GetWarningCount()},\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"PrintedWarnings\": ${diag.GetWarningPrintCount()}\n")
        builder.append(Whitespace(INDENT_WIDTH) + "}")
        return builder.toString()
    }

    public static func AssembleDiagnosticJsonString(diagsJsonBuff: Array<String>, diagNumJsonBuff: String): String {
        if (diagsJsonBuff.isEmpty()) {
            return ""
        }
        let builder = StringBuilder()
        builder.append("{\n")
        builder.append(Whitespace(INDENT_WIDTH) + "\"schema_version\": 2,\n")
        builder.append(AssembleDiagnosticsJsonString(diagsJsonBuff))
        if (diagNumJsonBuff.isEmpty()) {
            builder.append("\n}\n")
        } else {
            builder.append(",\n" + diagNumJsonBuff + "\n}\n")
        }
        return builder.toString()
    }

    private static func Whitespace(num: Int64): String {
        return repeatString(" ", num)
    }

    private static func AssembleDiagnosticsJsonString(diagsJsonBuff: Array<String>): String {
        if (diagsJsonBuff.isEmpty()) {
            return "\"Diags\":[]"
        }
        let builder = StringBuilder()
        builder.append(Whitespace(INDENT_WIDTH) + "\"Diags\":[")
        var idx: Int64 = 0
        for (entry in diagsJsonBuff) {
            if (idx == 0) {
                builder.append("\n")
            } else {
                builder.append(",\n")
            }
            builder.append(entry)
            idx++
        }
        builder.append("\n" + Whitespace(INDENT_WIDTH) + "]")
        return builder.toString()
    }

    private func diagnosticName(diagnostic: Diagnostic): String {
        return DiagKindRefactorName(diagnostic.rKind)
    }

    private static func appendField(
        builder: StringBuilder,
        deep: Int64,
        name: String,
        value: String,
        comma!: Bool = false
    ): Unit {
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"" + name + "\": \"" + jsonEscape(value) + "\"")
        if (comma) {
            builder.append(",\n")
        }
    }

    private func FormatPostionJson(deep: Int64, pos: Position): String {
        let builder = StringBuilder()
        var fileStr = "${pos.fileID}"
        if (diag.HasSourceManager() && diag.GetSourceManager().IsSourceFileExist(pos.fileID)) {
            let source = diag.GetSourceManager().GetSource(pos.fileID)
            if (let Some(pkgName) <- source.packageName) {
                fileStr = tr("(package ", "(包 ") + pkgName + ")" + BasicGetFileName(source.path)
            } else {
                fileStr = source.path
            }
        }
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"File\": \"" + jsonEscape(fileStr) + "\",\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Line\": ${pos.line},\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Column\": ${pos.column}")
        return builder.toString()
    }

    private func FormatRangeJson(deep: Int64, range: Range): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Range\": {\n")
        let nextDepth = deep + 1
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Begin\": {\n")
        builder.append(FormatPostionJson(nextDepth + 1, range.begin) + "\n")
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "},\n")
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"End\": {\n")
        builder.append(FormatPostionJson(nextDepth + 1, range.end) + "\n")
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "}\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    private func FormatHintJson(deep: Int64, hint: IntegratedString, newLine!: Bool = true): String {
        let builder = StringBuilder()
        if (newLine) {
            builder.append(Whitespace(deep * INDENT_WIDTH))
        }
        builder.append("{\n")
        let nextDepth = deep + 1
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Content\": \"" + jsonEscape(hint.str) + "\",\n")
        builder.append(FormatRangeJson(nextDepth, hint.range) + "\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    private func FormatHintsJson(deep: Int64, hints: ArrayList<IntegratedString>): String {
        if (hints.isEmpty()) {
            return "[]"
        }
        let builder = StringBuilder()
        builder.append("[\n")
        var idx: Int64 = 0
        for (hint in hints) {
            builder.append(FormatHintJson(deep + 1, hint))
            builder.append(if (idx == hints.size - 1) { "\n" } else { ",\n" })
            idx++
        }
        builder.append(Whitespace(deep * INDENT_WIDTH) + "]")
        return builder.toString()
    }

    private func FormatSubstitutionJson(deep: Int64, substitution: Substitution): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "{\n")
        let nextDepth = deep + 1
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Content\": \"" +
            jsonEscape(substitution.str) + "\",\n")
        builder.append(FormatRangeJson(nextDepth, substitution.range) + "\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    private func FormatDiagnosticMainContentJson(deep: Int64, diagnostic: Diagnostic): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Message\": \"" +
            jsonEscape(diagnostic.errorMessage) + "\",\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Location\": {\n")
        builder.append(FormatPostionJson(deep + 1, diagnostic.mainHint.range.begin) + "\n")
        builder.append(Whitespace(deep * INDENT_WIDTH) + "},\n")
        if (diagnostic.mainHint.IsDefault()) {
            builder.append(Whitespace(deep * INDENT_WIDTH) + "\"MainHint\": null,\n")
        } else {
            builder.append(Whitespace(deep * INDENT_WIDTH) + "\"MainHint\": ")
            builder.append(FormatHintJson(deep, diagnostic.mainHint, newLine: false) + ",\n")
        }
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"OtherHints\": " +
            FormatHintsJson(deep, diagnostic.otherHints))
        return builder.toString()
    }

    private func FormatDiagnosticDiagHelpJson(deep: Int64, help: DiagHelp, newLine!: Bool = true): String {
        let builder = StringBuilder()
        if (newLine) {
            builder.append(Whitespace(deep * INDENT_WIDTH))
        }
        builder.append("{\n")
        let nextDepth = deep + 1
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Message\": \"" + jsonEscape(help.helpMes) + "\",\n")
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Substitutions\": [")
        if (help.substitutions.isEmpty()) {
            builder.append("]")
        } else {
            builder.append("\n")
            var idx: Int64 = 0
            for (substitution in help.substitutions) {
                builder.append(FormatSubstitutionJson(nextDepth + 1, substitution))
                builder.append(if (idx == help.substitutions.size - 1) { "\n" } else { ",\n" })
                idx++
            }
            builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "]")
        }
        builder.append("\n" + Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    private func FormatDiagnosticSubDiagJson(deep: Int64, subDiag: SubDiagnostic): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "{\n")
        let nextDepth = deep + 1
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Message\": \"" +
            jsonEscape(subDiag.subDiagMessage) + "\",\n")
        if (subDiag.mainHint.IsDefault()) {
            builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"MainHint\": null,\n")
        } else {
            builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"MainHint\": ")
            builder.append(FormatHintJson(nextDepth, subDiag.mainHint, newLine: false) + ",\n")
        }
        builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"OtherHints\": " +
            FormatHintsJson(nextDepth, subDiag.otherHints) + ",\n")
        if (subDiag.help.IsDefault()) {
            builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Help\": null")
        } else {
            builder.append(Whitespace(nextDepth * INDENT_WIDTH) + "\"Help\": ")
            builder.append(FormatDiagnosticDiagHelpJson(nextDepth, subDiag.help, newLine: false))
        }
        builder.append("\n" + Whitespace(deep * INDENT_WIDTH) + "}")
        return builder.toString()
    }

    private func FormatDiagnosticNotesJson(deep: Int64, subDiags: ArrayList<SubDiagnostic>): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Notes\": [")
        if (subDiags.isEmpty()) {
            builder.append("]")
            return builder.toString()
        }
        builder.append("\n")
        var idx: Int64 = 0
        for (subDiag in subDiags) {
            builder.append(FormatDiagnosticSubDiagJson(deep + 1, subDiag))
            builder.append(if (idx == subDiags.size - 1) { "\n" } else { ",\n" })
            idx++
        }
        builder.append(Whitespace(deep * INDENT_WIDTH) + "]")
        return builder.toString()
    }

    private func FormatDiagnosticHelpsJson(deep: Int64, helps: ArrayList<DiagHelp>): String {
        let builder = StringBuilder()
        builder.append(Whitespace(deep * INDENT_WIDTH) + "\"Helps\": [")
        if (helps.isEmpty()) {
            builder.append("]")
            return builder.toString()
        }
        builder.append("\n")
        var idx: Int64 = 0
        for (help in helps) {
            builder.append(FormatDiagnosticDiagHelpJson(deep + 1, help))
            builder.append(if (idx == helps.size - 1) { "\n" } else { ",\n" })
            idx++
        }
        builder.append(Whitespace(deep * INDENT_WIDTH) + "]")
        return builder.toString()
    }
}
