package cjcj::meta_transformation

import cjcj::ast.Package
import cjcj::basic.SourceManager
import cjcj::chir.ChirArenaPackage
import cjcj::sema.TypeManager
import std.collection.HashMap
import std.sync.{AtomicInt64, Mutex}

public const PLUGIN_ABI_VERSION: UInt32 = 1u32
public const PLUGIN_STAGE_PARSE: UInt32 = 1u32
public const PLUGIN_STAGE_SEMA: UInt32 = 2u32
public const PLUGIN_STAGE_CHIR_PRE_OPT: UInt32 = 4u32
public const PLUGIN_STAGE_CHIR_POST_OPT: UInt32 = 8u32
public const PLUGIN_ALL_STAGES: UInt32 = 15u32

public class PluginDescriptor {
    public let id: String
    public let version: String
    public let abiVersion: UInt32
    public let priority: Int32
    public let stages: UInt32
    public let incremental: Bool

    public init(id: String, version: String, abiVersion: UInt32, priority: Int32, stages: UInt32,
        incremental!: Bool = true) {
        this.id = id
        this.version = version
        this.abiVersion = abiVersion
        this.priority = priority
        this.stages = stages
        this.incremental = incremental
    }
}

public enum PluginDiagSeverity { | ERROR | WARNING | NOTE }

public class PluginDiagnostic {
    public let severity: PluginDiagSeverity
    public let message: String
    public let filePath: String
    public let line: Int32
    public let column: Int32
    public let hint: Option<String>

    public init(severity: PluginDiagSeverity, message: String, filePath: String, line: Int32, column: Int32,
        hint: Option<String>) {
        this.severity = severity
        this.message = message
        this.filePath = filePath
        this.line = line
        this.column = column
        this.hint = hint
    }
}

// Contexts and compiler objects are borrowed for the duration of the hook.
public open class PluginContext {
    public let options: HashMap<String, String>
    public let packageName: String
    public let targetTriple: String
    public let emit: (PluginDiagnostic) -> Unit

    public init(options: HashMap<String, String>, packageName: String, targetTriple: String,
        emit: (PluginDiagnostic) -> Unit) {
        this.options = options
        this.packageName = packageName
        this.targetTriple = targetTriple
        this.emit = emit
    }

    public func emitError(message: String, filePath!: String = "", line!: Int32 = 0, column!: Int32 = 0,
        hint!: Option<String> = None): Unit {
        emit(PluginDiagnostic(PluginDiagSeverity.ERROR, message, filePath, line, column, hint))
    }

    public func emitWarning(message: String, filePath!: String = "", line!: Int32 = 0, column!: Int32 = 0,
        hint!: Option<String> = None): Unit {
        emit(PluginDiagnostic(PluginDiagSeverity.WARNING, message, filePath, line, column, hint))
    }

    public func emitNote(message: String, filePath!: String = "", line!: Int32 = 0, column!: Int32 = 0,
        hint!: Option<String> = None): Unit {
        emit(PluginDiagnostic(PluginDiagSeverity.NOTE, message, filePath, line, column, hint))
    }
}

public class AstPluginContext <: PluginContext {
    public let pkg: Package
    public let sources: SourceManager
    public let addSource: (String, String) -> Unit

    public init(ctx: PluginContext, pkg: Package, sources: SourceManager, addSource: (String, String) -> Unit) {
        super(ctx.options, ctx.packageName, ctx.targetTriple, ctx.emit)
        this.pkg = pkg
        this.sources = sources
        this.addSource = addSource
    }
}

public class SemaPluginContext <: PluginContext {
    public let pkg: Package
    public let sources: SourceManager
    public let typeManager: TypeManager

    public init(ctx: PluginContext, pkg: Package, sources: SourceManager, typeManager: TypeManager) {
        super(ctx.options, ctx.packageName, ctx.targetTriple, ctx.emit)
        this.pkg = pkg
        this.sources = sources
        this.typeManager = typeManager
    }
}

public class ChirPluginContext <: PluginContext {
    public var arena: ChirArenaPackage

    public init(ctx: PluginContext, arena: ChirArenaPackage) {
        super(ctx.options, ctx.packageName, ctx.targetTriple, ctx.emit)
        this.arena = arena
    }
}

public interface CompilerPlugin {
    func describe(): PluginDescriptor
    func onParse(ctx: AstPluginContext): Unit {}
    func onSema(ctx: SemaPluginContext): Unit {}
    func onChirPreOpt(ctx: ChirPluginContext): Unit {}
    func onChirPostOpt(ctx: ChirPluginContext): Unit {}
}

// @C entry points may only receive C-compatible values. A scoped handle roots
// the registry across registration without pinning managed pointers. No lock is
// held while calling plugin code, including recursively entered compilations.
public class PluginHostRegistry {
    private static let next = AtomicInt64(1)
    private static let lock = Mutex()
    private static let active = HashMap<Int64, PluginHostRegistry>()
    private var plugin: Option<CompilerPlugin> = None

    public init() {}

    public static func register(token: Int64, plugin: CompilerPlugin): Bool {
        synchronized(lock) {
            let host = active.get(token) ?? return false
            if (host.plugin.isSome()) { return false }
            host.plugin = Some(plugin)
            return true
        }
    }

    public static func load(entry: (Int64) -> Bool): CompilerPlugin {
        let host = PluginHostRegistry()
        let token = next.fetchAdd(1)
        synchronized(lock) { active[token] = host }
        try {
            if (!entry(token)) { throw IllegalArgumentException("plugin registration failed") }
        } finally {
            synchronized(lock) { active.remove(token) }
        }
        return host.plugin ?? throw IllegalArgumentException("no compiler plugin registered")
    }
}
