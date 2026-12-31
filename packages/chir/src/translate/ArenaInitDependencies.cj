package cjcj::chir.translate

import std.collection.*
import cjcj::ast.Decl as AstDecl
import cjcj::ast.File as AstFile
import cjcj::ast.FuncDecl as AstFuncDecl

class ArenaInitFileVars {
    public let file: AstFile
    public let vars: ArrayList<AstDecl> = ArrayList<AstDecl>()

    public init(file: AstFile) {
        this.file = file
    }
}

func ArenaInitSameFile(left: AstFile, right: AstFile): Bool {
    return left.objectId == right.objectId
}

/// Lookup index over per-file init entries, keyed by `AstFile` node identity (`objectId`),
/// matching `ArenaFileDepMap` and `ArenaTarjanSort`. Preserves first-inserted entry semantics.
class ArenaInitFileVarsIndex {
    private let byId = HashMap<Int64, ArenaInitFileVars>()

    public init() {}

    public init(values: ArrayList<ArenaInitFileVars>) {
        for (value in values) {
            Add(value)
        }
    }

    public func Add(value: ArenaInitFileVars): Unit {
        let key = value.file.objectId
        if (!byId.contains(key)) {
            byId[key] = value
        }
    }

    public func Find(file: AstFile): Option<ArenaInitFileVars> {
        return byId.get(file.objectId)
    }
}

class ArenaStaticInitInfo {
    public let staticInitFunc: AstFuncDecl
    public let staticInitVar: Option<AstDecl>
    public let vars: ArrayList<AstDecl>

    public init(staticInitFunc: AstFuncDecl, staticInitVar: Option<AstDecl>, vars: ArrayList<AstDecl>) {
        this.staticInitFunc = staticInitFunc
        this.staticInitVar = staticInitVar
        this.vars = vars
    }
}

class ArenaInitDepsEntry {
    public let decl: AstDecl
    public let deps: ArrayList<AstDecl>

    public init(decl: AstDecl, deps: ArrayList<AstDecl>) {
        this.decl = decl
        this.deps = deps
    }
}

class ArenaDeclDepMap {
    public let stableOrderValue: ArrayList<ArenaInitDepsEntry> = ArrayList<ArenaInitDepsEntry>()
    private let byDecl = HashMap<AstDecl, ArrayList<AstDecl>>()

    public init() {}

    public func AddDeps(root: AstDecl, deps: ArrayList<AstDecl>): Unit {
        if (Contains(root)) { return }
        let copy = ArrayList<AstDecl>(deps)
        byDecl[root] = copy
        stableOrderValue.add(ArenaInitDepsEntry(root, copy))
    }

    public func AddDep(root: AstDecl, dep: AstDecl): Unit {
        if (let Some(deps) <- byDecl.get(root)) {
            if (!deps.contains(dep)) { deps.add(dep) }
        } else {
            let deps = ArrayList<AstDecl>([dep])
            byDecl[root] = deps
            stableOrderValue.add(ArenaInitDepsEntry(root, deps))
        }
    }

    public func GetDep(root: AstDecl): ArrayList<AstDecl> {
        return byDecl.get(root) ?? ArrayList<AstDecl>()
    }

    public func Contains(root: AstDecl): Bool {
        return byDecl.contains(root)
    }
}

class ArenaFileDepMapEntry {
    public let file: AstFile
    public let deps = ArrayList<AstFile>()
    private let depIds = HashSet<Int64>(0)

    public init(file: AstFile) {
        this.file = file
    }

    public func AddDep(dep: AstFile): Unit {
        if (depIds.add(dep.objectId)) {
            deps.add(dep)
        }
    }
}

class ArenaFileDepMap {
    public let stableOrderValue: ArrayList<ArenaFileDepMapEntry> = ArrayList<ArenaFileDepMapEntry>()
    private let entriesById = HashMap<Int64, ArenaFileDepMapEntry>()

    public init() {}

    public func InitDeps(root: AstFile): Unit {
        let _ = GetOrCreate(root)
    }

    public func AddDep(root: AstFile, dep: AstFile): Unit {
        GetOrCreate(root).AddDep(dep)
    }

    public func GetDep(root: AstFile): ArrayList<AstFile> {
        if (let Some(entry) <- entriesById.get(root.objectId)) { return entry.deps }
        return ArrayList<AstFile>()
    }

    private func GetOrCreate(root: AstFile): ArenaFileDepMapEntry {
        if (let Some(entry) <- entriesById.get(root.objectId)) { return entry }
        let entry = ArenaFileDepMapEntry(root)
        entriesById[root.objectId] = entry
        stableOrderValue.add(entry)
        return entry
    }
}
