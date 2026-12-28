package cjcj.plugin

import std.collection.HashMap

public const PLUGIN_ABI_V1: UInt32 = 1u32

public enum IncrementalMode { | INPUT_HASHED | FULL_REBUILD }
public enum OptionType { | BOOL | INT | STRING }
public enum Severity { | ERROR | WARNING | NOTE }
public enum ConstValue {
    | BOOL(Bool) | INT(Int64) | FLOAT(Float64) | STRING(String) | IDENT(String) | LIST(Array<ConstValue>)
}

public class OptionSpec {
    public OptionSpec(public let name: String, public let kind: OptionType, public let defaultVal!: String = "",
        public let required!: Bool = false, public let doc!: String = "") {}
}


public class PluginMeta {
    public PluginMeta(public let id: String, public let version: String,
        public let abiVersion!: UInt32 = PLUGIN_ABI_V1, public let priority!: Int32 = 0,
        public let incremental!: IncrementalMode = IncrementalMode.INPUT_HASHED,
        public let options!: Array<OptionSpec> = []) {}
}

// One-based coordinates. The end of the range is exclusive.
public class Span {
    public Span(public let file: String, public let startLine: Int32, public let startCol: Int32,
        public let endLine: Int32, public let endCol: Int32) {}
}

public class RelatedSpan {
    public RelatedSpan(public let span: Span, public let message: String) {}
}

public class TextEdit {
    public TextEdit(public let span: Span, public let replacement: String) {}

    public static func insertBefore(span: Span, text: String): TextEdit {
        TextEdit(Span(span.file, span.startLine, span.startCol, span.startLine, span.startCol), text)
    }

    public static func insertAfter(span: Span, text: String): TextEdit {
        TextEdit(Span(span.file, span.endLine, span.endCol, span.endLine, span.endCol), text)
    }

    public static func replace(span: Span, text: String): TextEdit { TextEdit(span, text) }
    public static func delete(span: Span): TextEdit { TextEdit(span, "") }
}

public class QuickFix {
    public QuickFix(public let title: String, public let edits: Array<TextEdit>) {}
}

public class Diagnostic {
    public Diagnostic(public let severity: Severity, public let message: String, public let span: Span,
        public let code!: String = "", public let related!: Array<RelatedSpan> = [],
        public let fixes!: Array<QuickFix> = [], public let hint!: Option<String> = None) {}
}

public class AnnotationInfo {
    public AnnotationInfo(public let name: String, public let args: HashMap<String, ConstValue>,
        public let positionalArgs: Array<ConstValue>, public let span: Span) {}
}

public class TypeRef {
    public TypeRef(public let name: String, public let mangledName!: String = "",
        public let typeArgs!: Array<TypeRef> = [], public let isGeneric!: Bool = false) {}
}

public class SymbolRef {
    public SymbolRef(public let id: String, public let name: String, public let qualifiedName: String,
        public let mangledName: String, public let kind: String, public let signature: String, public let declSpan: Span,
        public let annotations: Array<AnnotationInfo>, public let paramTypes: Array<TypeRef>, public let returnType: TypeRef,
        public let pluginMeta: HashMap<String, String>) {}

    public func hasAnnotation(name: String): Bool { getAnnotation(name).isSome() }
    public func getAnnotation(name: String): Option<AnnotationInfo> {
        for (a in annotations where a.name == name) { return Some(a) }
        None
    }
    public func hasPluginMeta(key: String): Bool { pluginMeta.contains(key) }
    public func getPluginMeta(key: String): Option<String> { pluginMeta.get(key) }
    public prop userParamCount: Int64 { get() { paramTypes.size } }
}

public class CallSiteInfo {
    public CallSiteInfo(public let caller: SymbolRef, public let callee: SymbolRef, public let argTypes: Array<TypeRef>,
        public let span: Span) {}
}
