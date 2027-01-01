package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine
import cjcj::modules.SemaImportManager
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*

public class StructInheritanceChecker {
    public let diag: DiagnosticEngine
    public let typeManager: TypeManager
    public let pkg: Package
    public let importManager: SemaImportManager
    public let opts: OptionGlobalOptions

    internal let structInheritedMembers: HashMap<InheritableDecl, MemberMap> = HashMap<InheritableDecl, MemberMap>()
    internal let checkingDecls: ArrayList<InheritableDecl> = ArrayList<InheritableDecl>()
    private let extendVisibility = HashMap<ExtendDecl, Bool>()
    internal let visibleInstantiatedExtends = HashMap<DeclTySeqKey, ArrayList<ExtendDecl>>()
    internal let activeExtensions = HashMap<Decl, ExtendDecl>()
    internal var signatureTarget: Option<Decl> = None
    internal let checkedBounds = HashMap<Node, Bool>()
    internal let instantiatedOverloads = HashMap<InheritableDecl, ArrayList<InstantiatedOverloadGroup>>()
    private let instantiatedKeys: HashSet<DeclTySeqKey> = HashSet<DeclTySeqKey>()
    // A completed signature scan (including a visible extend) is independent of AST visitation.
    internal let checkedInstantiatedMemberKeys = HashSet<DeclTySeqKey>()
    internal let instantiatedMemberDiagnostics:
        HashMap<DeclTySeqKey, ArrayList<InstantiatedMemberDiagnosticPair>> =
        HashMap<DeclTySeqKey, ArrayList<InstantiatedMemberDiagnosticPair>>()
    private let instantiationTriggers: ArrayList<InstantiationTriggerInfo> = ArrayList<InstantiationTriggerInfo>()
    private let instantiationTypeMaps: ArrayList<TypeSubst> = ArrayList<TypeSubst>()
    private var infiniteInstantiationOccurred: Bool = false

    public init(
        diag: DiagnosticEngine,
        typeManager: TypeManager,
        pkg: Package,
        importManager: SemaImportManager,
        opts!: OptionGlobalOptions
    ) {
        this.diag = diag
        this.typeManager = typeManager
        this.pkg = pkg
        this.importManager = importManager
        this.opts = opts
    }

    public func IsExtendVisibleInCurpkg(extendDecl: ExtendDecl): Bool {
        if (pkg.files.isEmpty()) {
            return false
        }
        if (let Some(visible) <- extendVisibility.get(extendDecl)) { return visible }
        let visible = pkg.files.iterator().any({ file => importManager.IsExtendAccessible(file, extendDecl, None) })
        extendVisibility[extendDecl] = visible
        return visible
    }

    public func HasInstantiatedKey(key: DeclTySeqKey): Bool {
        return instantiatedKeys.contains(key)
    }

    public func AddInstantiatedKey(key: DeclTySeqKey): Unit {
        instantiatedKeys.add(key)
    }

    internal func ReplayInstantiatedMemberDiagnostics(key: DeclTySeqKey): Unit {
        if (let Some(pairs) <- instantiatedMemberDiagnostics.get(key)) {
            for (pair in pairs) {
                EmitInstantiatedMemberConflictDiagnostic(this, pair.parentDecl, pair.childDecl)
            }
        }
    }

    internal func RecordInstantiatedMemberDiagnostic(
        key: DeclTySeqKey,
        parent: Decl,
        child: Decl
    ): Unit {
        if (let Some(pairs) <- instantiatedMemberDiagnostics.get(key)) {
            pairs.add(InstantiatedMemberDiagnosticPair(parent, child))
            return
        }
        let pairs = ArrayList<InstantiatedMemberDiagnosticPair>()
        pairs.add(InstantiatedMemberDiagnosticPair(parent, child))
        instantiatedMemberDiagnostics[key] = pairs
    }

    public func HasInstantiationTrigger(): Bool {
        return !instantiationTriggers.isEmpty()
    }

    public func PushInstantiationTrigger(node: Node, decl: Decl, instTys: ArrayList<Ty>): Unit {
        instantiationTriggers.add(InstantiationTriggerInfo(node, decl, instTys))
    }

    public func PopInstantiationTrigger(): Unit {
        if (!instantiationTriggers.isEmpty()) {
            instantiationTriggers.remove(at: instantiationTriggers.size - 1)
        }
    }

    public func CurrentInstantiationTrigger(): Option<InstantiationTriggerInfo> {
        if (instantiationTriggers.isEmpty()) {
            return None
        }
        return instantiationTriggers[instantiationTriggers.size - 1]
    }

    public func HasInstantiationTypeMap(): Bool {
        return !instantiationTypeMaps.isEmpty()
    }

    public func PushInstantiationTypeMap(typeMapping: TypeSubst): Unit {
        instantiationTypeMaps.add(typeMapping.Clone())
    }

    public func PopInstantiationTypeMap(): Unit {
        if (!instantiationTypeMaps.isEmpty()) {
            instantiationTypeMaps.remove(at: instantiationTypeMaps.size - 1)
        }
    }

    public func CurrentInstantiationTypeMap(): Option<TypeSubst> {
        if (instantiationTypeMaps.isEmpty()) {
            return None
        }
        return instantiationTypeMaps[instantiationTypeMaps.size - 1]
    }

    public func HasInfiniteInstantiationOccurred(): Bool {
        return infiniteInstantiationOccurred
    }

    public func MarkInfiniteInstantiationOccurred(): Unit {
        infiniteInstantiationOccurred = true
    }
}
