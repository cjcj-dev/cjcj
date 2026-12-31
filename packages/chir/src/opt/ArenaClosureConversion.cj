package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.{GlobalOptions, OptimizationFlag, OptimizationLevel}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import cjcj::mangle.{MANGLE_CANGJIE_PREFIX as CcManglePrefix, MANGLE_FUNC_PARAM_TYPE_PREFIX as CcParamManglePrefix,
    MANGLE_GLOBAL_VARIABLE_INIT_PREFIX as CcGlobalInitPrefix, MANGLE_VOID_TY_SUFFIX as CcVoidMangleSuffix,
    MangleName as CcMangleName}

// All executable state stays in the arena. The package owns the generated
// declaration rows and the original lambda signatures used by debug emission.
public class ArenaClosureConversion {
    public static func InlineEarly(pkg: ChirArenaPackage, opts: GlobalOptions, jobs: Int64): Unit {
        ArenaClosureConversionPass(pkg, opts, jobs).InlineEarly()
    }

    public static func RunOnPackage(pkg: ChirArenaPackage, opts!: GlobalOptions = GlobalOptions(),
        jobs!: Int64 = 0): ArenaClosureConversionResult {
        let workers = if (jobs > 0) {
            jobs
        } else if (opts.chirDebugOptimizer) {
            1i64
        } else {
            let configured = Int64(opts.GetJobs())
            if (configured > 0) { configured } else { 1i64 }
        }
        return ArenaClosureConversionPass(pkg, opts, workers).Run()
    }
}

public class ArenaClosureConversionResult {
    public let uselessClasses = ArrayList<DefId>()
    public let uselessLambdas = ArrayList<FuncId>()
    public let changedRawMangles = HashSet<String>()
    var unfrozenBodies: Int64 = 0
    var refrozenBodies: Int64 = 0
}

private let ccFuncKind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
private let ccRefKind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
private let ccClassKind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
private let ccGenericKind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
private let ccBoxKind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
private let ccThisKind = UInt8(TypeKindIndex(TypeKind.TYPE_THIS))
private let ccGenericMethod = "$GenericVirtualFunc"
private let ccInstMethod = "$InstVirtualFunc"

private let ccApplyKind = UInt8(ExprKindIndex(ExprKind.APPLY))
private let ccTryApplyKind = UInt8(ExprKindIndex(ExprKind.TRY_APPLY))
private let ccInvokeKind = UInt8(ExprKindIndex(ExprKind.INVOKE))
private let ccTryInvokeKind = UInt8(ExprKindIndex(ExprKind.TRY_INVOKE))
private let ccInvokeStaticKind = UInt8(ExprKindIndex(ExprKind.INVOKESTATIC))
private let ccTryInvokeStaticKind = UInt8(ExprKindIndex(ExprKind.TRY_INVOKESTATIC))
private let ccLambdaKind = UInt8(ExprKindIndex(ExprKind.LAMBDA))
private let ccCastKind = UInt8(ExprKindIndex(ExprKind.CLASS_STATIC_CAST))
private let ccBoxExprKind = UInt8(ExprKindIndex(ExprKind.BOX))
private let ccUnboxExprKind = UInt8(ExprKindIndex(ExprKind.UNBOX_TO_VALUE))
private let ccFieldKind = UInt8(ExprKindIndex(ExprKind.FIELD))
private let ccGetElemRefKind = UInt8(ExprKindIndex(ExprKind.GET_ELEMENT_REF))
private let ccStoreKind = UInt8(ExprKindIndex(ExprKind.STORE))
private let ccStoreElemRefKind = UInt8(ExprKindIndex(ExprKind.STORE_ELEMENT_REF))
private let ccTupleKind = UInt8(ExprKindIndex(ExprKind.TUPLE))
private let ccRawArrayInitKind = UInt8(ExprKindIndex(ExprKind.RAW_ARRAY_INIT_BY_VALUE))
private let ccRawArrayLiteralKind = UInt8(ExprKindIndex(ExprKind.RAW_ARRAY_LITERAL_INIT))
private let ccIntrinsicKind = UInt8(ExprKindIndex(ExprKind.INTRINSIC))
private let ccTryIntrinsicKind = UInt8(ExprKindIndex(ExprKind.TRY_INTRINSIC))
private let ccSpawnKind = UInt8(ExprKindIndex(ExprKind.SPAWN))
private let ccTrySpawnKind = UInt8(ExprKindIndex(ExprKind.TRY_SPAWN))

// Zero-capture, non-generic closure environments are shared through one
// package-internal global (see AllocateEnv). Kept as a single switch so the
// optimization can be disabled in one place.
private let ccShareZeroCaptureEnvs = true

// Non-escaping lambdas that are only called directly pass their captures as
// leading parameters instead of allocating an environment class and instance at
// every call site.
private let ccLiftDirectCaptures = true
private let ccMaxLiftedCaptures = 6

private let ccDefFlagClosure: UInt8 = 1u8
private let ccDefFlagSpecialized: UInt8 = 2u8
private let ccDefFlagGeneric: UInt8 = 4u8
private let ccDefFlagModalBox: UInt8 = 8u8

private enum ClosureClassKind {
    | GENERIC_BASE
    | SPECIALIZED_BASE
    | ENV_IMPL
    | ADAPTER
    | CAPTURED_BOX
}

private let ccTypeHasCJFunc: UInt8 = 1u8
private let ccTypeArgsHaveCJFunc: UInt8 = 2u8

private let ccReconcileClosure: UInt8 = 1u8
private let ccReconcileSpecialized: UInt8 = 2u8
private let ccReconcileGeneric: UInt8 = 4u8

private func IsDirectCallCode(kind: UInt8): Bool {
    kind == ccApplyKind || kind == ccTryApplyKind
}

private func IsDispatchCode(kind: UInt8): Bool {
    kind == ccInvokeKind || kind == ccTryInvokeKind ||
        kind == ccInvokeStaticKind || kind == ccTryInvokeStaticKind
}

private struct PreparedIndirectCall {
    let expr: ExprId
    let invokeKind: ExprKind
    let method: FuncId
    let parent: ChirTypeId

    init(expr: ExprId, invokeKind: ExprKind, method: FuncId, parent: ChirTypeId) {
        this.expr = expr
        this.invokeKind = invokeKind
        this.method = method
        this.parent = parent
    }
}

private struct PreparedCastRewrite {
    let expr: ExprId
    let replacement: ExprKind

    init(expr: ExprId, replacement: ExprKind) {
        this.expr = expr
        this.replacement = replacement
    }
}

private let arenaClosureTypeKinds = [
    TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32, TypeKind.TYPE_INT64,
    TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16, TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT64,
    TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE,
    TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING, TypeKind.TYPE_VOID, TypeKind.TYPE_TUPLE,
    TypeKind.TYPE_STRUCT, TypeKind.TYPE_ENUM, TypeKind.TYPE_FUNC, TypeKind.TYPE_CLASS, TypeKind.TYPE_RAWARRAY,
    TypeKind.TYPE_VARRAY, TypeKind.TYPE_CPOINTER, TypeKind.TYPE_CSTRING, TypeKind.TYPE_GENERIC, TypeKind.TYPE_REFTYPE,
    TypeKind.TYPE_BOXTYPE, TypeKind.TYPE_THIS
]

private func AppendArrays<T>(first: Array<T>, second: Array<T>): Array<T> {
    return Array<T>(first.size + second.size, { i =>
        if (i < first.size) { first[i] } else { second[i - first.size] }
    })
}

private class ArenaClosureConversionPass {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let opts: GlobalOptions
    private let jobs: Int64
    private let result = ArenaClosureConversionResult()
    private var normalizedFunctions = 0u32
    private var normalizedDefinitions = 0u32
    private var normalizedGenerics = 0u32
    private let packageName: StrId
    private let genericMethodName: StrId
    private let unit: ChirTypeId
    private let object: ChirTypeId
    private let classes = HashMap<String, DefId>()
    private let adapterFactories = HashMap<DefId, FuncId>()
    private let preExistingClosureDefs = HashMap<String, ArrayList<DefId>>()
    private let defFlags = ArrayList<UInt8>()
    private let globalEnvs = HashMap<FuncId, DefId>()
    // Environment class type -> shared singleton global, in creation order.
    private let envSingletons = HashMap<ChirTypeId, GlobalId>()
    private let envSingletonOrder = ArrayList<(ChirTypeId, GlobalId)>()
    private var envSingletonProbe: Option<Bool> = None
    private let lambdaNames = HashMap<String, Int64>()
    private let liftedDefaultHelpers = HashSet<FuncId>()
    private let existingDefaultHosts = HashMap<UInt64, ArrayList<FuncId>>()
    private let genericRelatedCache = ArrayList<UInt8>()
    private let convertedCache = ArrayList<ChirTypeId>()
    private let specializedCache = ArrayList<ChirTypeId>()
    private let sigNormalCache = ArrayList<ChirTypeId>()
    private let sigGenericCache = ArrayList<ChirTypeId>()
    private var mutated = Array<Bool>()
    private var copyableStructExtensions: Option<HashSet<DefId>> = None
    private var inlineCallGraph: Option<ArenaCallGraph> = None

    init(pkg: ChirArenaPackage, opts: GlobalOptions, jobs: Int64) {
        this.pkg = pkg
        this.opts = opts
        this.jobs = if (jobs > 0) { jobs } else { 1i64 }
        types = pkg.typeArena
        packageName = types.strings.Intern(pkg.name)
        genericMethodName = types.strings.Intern(ccGenericMethod)
        var unitRow = TypeSlot()
        unitRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
        unit = types.InternType(unitRow, [])
        var objectType = ARENA_INVALID_ID
        let defCount = types.DefinitionCount()
        for (i in 0..defCount) {
            let def = types.ReadDefinition(i)
            var flags = 0u8
            if (def.kind == 2) {
                if (objectType == ARENA_INVALID_ID && def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
                    types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Object") {
                    objectType = def.typeId
                }
                if (pkg.IsAutoEnvClass(i)) {
                    flags |= ccDefFlagClosure
                    let isAbstract = (def.attrBits & ArenaAttr(Attribute.ABSTRACT)) != 0
                    if (isAbstract && def.superClass == ARENA_INVALID_ID) {
                        flags |= ccDefFlagGeneric
                    } else if (isAbstract && def.superClass != ARENA_INVALID_ID) {
                        flags |= ccDefFlagSpecialized
                    }
                    if (def.name != ARENA_INVALID_ID) {
                        let name = types.ReadString(def.name)
                        let existing = preExistingClosureDefs.get(name) ?? ArrayList<DefId>()
                        existing.add(i)
                        preExistingClosureDefs[name] = existing
                    }
                }
            }
            defFlags.add(flags)
        }
        object = objectType
    }

    private func EnsureUnfrozen(body: ChirFuncArena): Unit {
        let id = Int64(body.FunctionId())
        if (id < mutated.size && !mutated[id]) {
            body.Unfreeze()
            mutated[id] = true
        }
    }

    private func RunParallel(count: Int64, body: (Int64) -> Unit): Unit {
        ArenaRunSlotWorkers(count, max(1, jobs), { _ => body })
    }

    func InlineEarly(): Unit {
        let count = types.FunctionCount()
        let bodies = pkg.SnapshotBodies()
        mutated = Array<Bool>(Int64(count), repeat: false)
        let hasLambda = Array<Bool>(Int64(count), repeat: false)
        RunParallel(bodies.size, { i =>
            if (Skip(UInt32(i))) { return }
            let body = bodies[i] ?? return;
            for (expr in 0..body.ExprCount()) {
                if (!body.IsDeleted(expr) && body.ReadExpr(expr).kind == ccLambdaKind) {
                    hasLambda[i] = true
                    break
                }
            }
        })
        InlineLambdas(count, bodies, hasLambda, Array<Option<ArrayList<ExprId>>>(Int64(count), repeat: None))
        RunParallel(bodies.size, { i =>
            if (mutated[i]) {
                let body = bodies[i].getOrThrow()
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                body.Unfreeze()
            }
        })
    }

    func Run(): ArenaClosureConversionResult {
        let originalFunctions = types.FunctionCount()
        let originalDefinitions = types.DefinitionCount()
        mutated = Array<Bool>(Int64(originalFunctions), repeat: false)
        for ((helper, metadata) in pkg.wireMetadata.funcs) {
            if (metadata.hostFunc == ARENA_INVALID_ID || metadata.hostParam == ARENA_INVALID_ID) { continue }
            let key = (UInt64(metadata.hostFunc) << 32) | UInt64(metadata.hostParam)
            let helpers = existingDefaultHosts.get(key) ?? ArrayList<FuncId>()
            helpers.add(helper)
            existingDefaultHosts[key] = helpers
        }
        var bodies = pkg.SnapshotBodies()
        let skipOriginal = Array<Bool>(Int64(originalFunctions), { i => Skip(UInt32(i)) })
        let hasLambda = Array<Bool>(Int64(originalFunctions), repeat: false)
        ConvertGlobalUsesAndScanLambdas(originalFunctions, bodies, skipOriginal, hasLambda)
        let cachedLambdas = Array<Option<ArrayList<ExprId>>>(Int64(originalFunctions), repeat: None)
        if (!opts.enableCompileDebug && opts.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            InlineLambdas(originalFunctions, bodies, hasLambda, cachedLambdas)
        }
        for (id in 0..originalFunctions) {
            let idx = Int64(id)
            if (!hasLambda[idx]) { continue }
            if (idx < bodies.size && (let Some(body) <- bodies[idx]) && body.RootGroup() != ARENA_INVALID_ID) {
                let lambdas = if (let Some(saved) <- cachedLambdas[idx]) { saved } else {
                    let collected = ArrayList<ExprId>()
                    CollectLambdas(body, body.RootGroup(), collected, HashSet<ExprId>())
                    collected
                }
                if (!lambdas.isEmpty()) {
                    EnsureUnfrozen(body)
                    RecordChange(types.ReadFunction(id))
                    let defaults = ParameterDefaults(body)
                    let imported = pkg.srcCodeImportedFuncs.contains(id)
                    for (lambda in lambdas) { LiftLambda(body, lambda, defaults, imported) }
                    UpdateFunctionDefaults(body, body.RootGroup())
                }
            }
        }
        let beforeAdapters = types.FunctionCount()
        bodies = pkg.SnapshotBodies()
        let skipBeforeAdapters = Array<Bool>(Int64(beforeAdapters), { i => Skip(UInt32(i)) })
        ConvertInstructionsParallel(beforeAdapters, bodies, skipBeforeAdapters)
        ConvertGlobals()
        ConvertDeclarations()
        ConvertBodyTypesParallel()
        ConvertDeclarations()
        let beforeAdapterDefs = types.DefinitionCount()
        RegisterVTables(originalDefinitions, beforeAdapterDefs)
        bodies = pkg.SnapshotBodies()
        ReconcileABIAll(beforeAdapters, bodies, skipBeforeAdapters)
        RegisterVTables(beforeAdapterDefs, types.DefinitionCount())
        EmitEnvSingletonInitializer()
        let finalBodies = pkg.SnapshotBodies()
        let finalCount = types.FunctionCount()
        let toFreeze = ArrayList<ChirFuncArena>()
        var unfrozenCount = 0i64
        for (id in 0..finalCount) {
            let idx = Int64(id)
            let isMutated = id < originalFunctions && mutated[idx]
            if (isMutated) { unfrozenCount++ }
            if (idx < finalBodies.size && (let Some(body) <- finalBodies[idx])) {
                if (id >= originalFunctions && (let Some(metadata) <- pkg.wireMetadata.funcs.get(id))) {
                    var extra = metadata
                    extra.localCounter = UInt64(body.ValueCount())
                    extra.blockCounter = UInt64(body.BlockCount())
                    extra.groupCounter = UInt64(body.GroupCount())
                    pkg.wireMetadata.funcs[id] = extra
                }
                if (id >= originalFunctions || isMutated) { toFreeze.add(body) }
            }
        }
        result.unfrozenBodies = unfrozenCount
        result.refrozenBodies = toFreeze.size
        if (!toFreeze.isEmpty()) {
            let freezeArr = toFreeze.toArray()
            let shouldVerify = ChirArenaVerifier.ShouldVerifyByDefault()
            types.WithReadOnlyTypes({ =>
                RunParallel(freezeArr.size, { i => freezeArr[i].Freeze(verify: shouldVerify) })
            })
        }
        return result
    }

    private func RecordChange(fn: FuncSlot): Unit {
        if (opts.enIncrementalCompilation) {
            let name = Name(fn.linkageName)
            if (!name.isEmpty()) { result.changedRawMangles.add(name) }
        }
    }

    private func Name(id: StrId): String {
        if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) }
    }

    private func StripGlobal(name: String): String {
        if (name.startsWith("@")) { name[1..] } else { name }
    }

    private func DefinitionName(ty: TypeSlot): String {
        let name = Name(types.ReadDefinition(ty.defId).name)
        return if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
    }

    private func Mangled(name: String, prefix: String): String {
        let bare = StripGlobal(name)
        return if (bare.startsWith("_C")) { ReplaceManglePrefixWith(bare, prefix) } else { prefix + bare }
    }

    private func PackageSymbolTag(): String {
        return ArenaPackageSymbolTag(Name(packageName))
    }

    private func Attrs(attrs: Array<Attribute>): (UInt64, UInt64) {
        var low = 0u64
        var high = 0u64
        for (attr in attrs) {
            let index = AttributeIndex(attr)
            if (index < 64) { low |= 1u64 << UInt64(index) }
            else { high |= 1u64 << UInt64(index - 64) }
        }
        return (low, high)
    }

    private func Skip(id: FuncId): Bool {
        let row = types.ReadFunction(id)
        return ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.SKIP_ANALYSIS)
    }

    private func MakeType(kind: UInt8, args: Array<ChirTypeId>): ChirTypeId {
        var row = TypeSlot()
        row.kind = kind
        return types.InternType(row, args)
    }

    private func Args(id: ChirTypeId): Array<ChirTypeId> {
        return Array<ChirTypeId>(Int64(types.ReadType(id).argLen), { i => types.TypeArgument(id, UInt32(i)) })
    }

    private func Decls(span: ArenaSpan): Array<UInt32> {
        return Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
    }

    private func Ids(body: ChirBodyReader, span: ArenaSpan): Array<UInt32> {
        return Array<UInt32>(Int64(span.len), { i => body.IdAt(span, UInt32(i)) })
    }

    private func Ref(ty: ChirTypeId): ChirTypeId { MakeType(ccRefKind, [ty]) }

    private func StripRefs(ty: ChirTypeId): ChirTypeId {
        var current = ty
        while (types.ReadType(current).kind == ccRefKind) { current = types.TypeArgument(current, 0) }
        return current
    }

    private func FunctionType(args: Array<ChirTypeId>, ret: ChirTypeId): ChirTypeId {
        MakeType(ccFuncKind, AppendArrays(args, [ret]))
    }

    private func WithMode(ty: ChirTypeId, modal: UInt8): ChirTypeId {
        var row = types.ReadType(ty)
        if (row.modal == modal) { return ty }
        if (row.kind == ccRefKind) { return Ref(WithMode(types.TypeArgument(ty, 0), modal)) }
        row.modal = modal
        let id = types.InternType(row, Args(ty))
        if (row.kind == ccGenericKind && row.auxLen != 0) {
            types.SetTypeAuxiliary(id, Array<ChirTypeId>(Int64(row.auxLen), { i => types.TypeAuxiliary(ty, UInt32(i)) }))
        }
        return id
    }

    private func IsCJFunction(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        return row.kind == ccFuncKind && (row.flags & 2) == 0
    }

    private func HasGenerics(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let idx = Int64(ty)
        if (idx < genericRelatedCache.size) {
            let cached = genericRelatedCache[idx]
            if (cached != 0u8) { return cached == 2u8 }
        }
        let row = types.ReadType(ty)
        var result = row.kind == ccGenericKind || row.kind == ccThisKind
        if (!result) {
            for (i in 0..row.argLen) {
                if (HasGenerics(types.TypeArgument(ty, i))) { result = true; break }
            }
        }
        while (genericRelatedCache.size <= idx) { genericRelatedCache.add(0u8) }
        genericRelatedCache[idx] = if (result) { 2u8 } else { 1u8 }
        return result
    }

    private func Substitute(ty: ChirTypeId, mapping: HashMap<ChirTypeId, ChirTypeId>,
        callThisType!: Bool = false): ChirTypeId {
        if (ty == ARENA_INVALID_ID || mapping.isEmpty()) { return ty }
        if (let Some(replacement) <- mapping.get(ty)) { return replacement }
        let row = types.ReadType(ty)
        if (row.kind == ccThisKind || (callThisType && row.kind == ccRefKind)) {
            let base = StripRefs(ty)
            let baseRow = types.ReadType(base)
            if (baseRow.kind == ccThisKind && (let Some(replacement) <- mapping.get(WithMode(base, 0)))) {
                return WithMode(replacement, baseRow.modal)
            }
        }
        if (row.kind == ccGenericKind) {
            for ((from, to) in mapping) {
                let candidate = types.ReadType(from)
                if (candidate.kind == ccGenericKind && candidate.nameId == row.nameId && candidate.auxBits == row.auxBits) {
                    return WithMode(to, row.modal)
                }
            }
        }
        let args = Args(ty)
        if (args.isEmpty()) { return ty }
        let updated = args.map({ arg => Substitute(arg, mapping, callThisType: callThisType) })
        return if (updated == args) { ty } else { types.InternType(row, updated) }
    }

    private func SubstituteCallThisType(body: ChirFuncArena, expr: ExprId,
        mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        // Rewrite the payload separately from types shared with values in the clone map.
        let old = ArenaCallPayload(body, body.Payload(expr)).receiver
        let updated = Substitute(old, mapping, callThisType: true)
        if (old == updated) { return }
        let words = Words(body, expr)
        words[1] = UInt64(updated)
        body.SetExprPayload(expr, words)
    }

    private func GenericMap(params: Array<ChirTypeId>, args: Array<ChirTypeId>): HashMap<ChirTypeId, ChirTypeId> {
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        for (i in 0..min(params.size, args.size)) { mapping[params[i]] = args[i] }
        return mapping
    }

    private func ClassType(def: DefId, args: Array<ChirTypeId>, mode!: UInt8 = 0): ChirTypeId {
        var row = TypeSlot()
        row.kind = ccClassKind
        row.defId = def
        row.modal = mode
        return types.InternType(row, args)
    }

    private func Parent(ty: ChirTypeId): ChirTypeId {
        let row = types.ReadDefinition(types.ReadType(ty).defId)
        return Substitute(row.superClass, GenericMap(Decls(row.genericParams), Args(ty)))
    }

    private func AddClass(name: String, genericParams: Array<ChirTypeId>, parent: ChirTypeId,
        classKind: ClosureClassKind): DefId {
        let abstractClass = match (classKind) {
            case ClosureClassKind.GENERIC_BASE | ClosureClassKind.SPECIALIZED_BASE => true
            case _ => false
        }
        let captured = match (classKind) {
            case ClosureClassKind.CAPTURED_BOX => true
            case _ => false
        }
        let attrs = ArrayList<Attribute>([Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO])
        if (abstractClass) { attrs.add(Attribute.ABSTRACT) }
        if (!genericParams.isEmpty()) { attrs.add(Attribute.GENERIC) }
        let (low, high) = Attrs(attrs.toArray())
        var row = DefSlot()
        row.kind = 2
        row.attrBits = low
        row.attrHigh = high
        row.name = types.strings.Intern(name)
        row.sourceName = if (abstractClass || captured) { row.name } else { ARENA_INVALID_ID }
        row.packageName = packageName
        row.genericParams = types.StoreDeclarationIds(genericParams)
        row.superClass = parent
        if (parent != ARENA_INVALID_ID) { row.parents = types.StoreDeclarationIds([parent]) }
        let id = types.ReserveDefinition(row)
        row.typeId = ClassType(id, genericParams)
        types.SetDefinition(id, row)
        pkg.AddDefinition(id)
        classes[name] = id
        if (let Some(prev) <- preExistingClosureDefs.get(name)) {
            for (oldId in prev) { defFlags[Int64(oldId)] &= !ccDefFlagClosure }
        }
        let flags = match (classKind) {
            case ClosureClassKind.GENERIC_BASE => ccDefFlagClosure | ccDefFlagGeneric
            case ClosureClassKind.SPECIALIZED_BASE => ccDefFlagClosure | ccDefFlagSpecialized
            case ClosureClassKind.ENV_IMPL | ClosureClassKind.ADAPTER => ccDefFlagClosure
            case ClosureClassKind.CAPTURED_BOX => 0u8
        }
        while (defFlags.size <= Int64(id)) { defFlags.add(0u8) }
        defFlags[Int64(id)] = flags
        let kind = if (captured) { CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC } else { CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS }
        var extra = WireDeclExtra()
        let annotations = ArrayList<ArenaAnnotationSlot>([ArenaAnnotationSlot(kind, 1)])
        if (!captured) {
            annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(LinkageToInt(Linkage.INTERNAL))))
        }
        extra.annotations = pkg.wireMetadata.annotations.Append(annotations.toArray())
        pkg.wireMetadata.defs[id] = extra
        return id
    }

    private func AddMember(def: DefId, name: String, ty: ChirTypeId): Unit {
        var member = ArenaMemberSlot()
        member.typeId = ty
        member.name = types.strings.Intern(name)
        member.linkageName = member.name
        member.owner = def
        member.attrBits = Attrs([Attribute.PUBLIC])[0]
        var row = types.ReadDefinition(def)
        row.members = types.StoreDeclarationIds(AppendArrays(Decls(row.members), [types.AddMember(member)]))
        types.SetDefinition(def, row)
    }

    private func NewGeneric(name: String, source: String): ChirTypeId {
        var row = TypeSlot()
        row.kind = ccGenericKind
        row.binderId = types.ReserveBinder()
        row.nameId = types.strings.Intern(name)
        row.auxBits = UInt64(types.strings.Intern(source))
        return types.InternType(row, [])
    }

    private func NewFunction(name: String, source: StrId, signature: ChirTypeId, attrs: Array<Attribute>,
        owner!: DefId = ARENA_INVALID_ID, generics!: Array<ChirTypeId> = [], defined!: Bool = true,
        lambda!: Bool = false, loc!: UInt64 = 0, linkage!: Option<Linkage> = None,
        closureAdapterKind!: UInt8 = CLOSURE_ADAPTER_NONE): FuncId {
        let (low, high) = Attrs(attrs)
        var row = FuncSlot()
        row.attrBits = low
        row.attrHigh = high
        row.signature = signature
        row.name = types.strings.Intern("@" + StripGlobal(name))
        row.linkageName = types.strings.Intern(StripGlobal(name))
        row.sourceName = source
        row.packageName = packageName
        row.owner = owner
        let effectiveLinkage = linkage ?? (if (defined) { Linkage.INTERNAL } else { Linkage.EXTERNAL })
        row.linkage = UInt8(LinkageToInt(effectiveLinkage))
        row.genericParams = types.StoreDeclarationIds(generics)
        row.defined = defined
        row.kind = if (lambda) { UInt8(FuncKindIndex(FuncKind.LAMBDA)) } else { 0u8 }
        row.closureAdapterKind = closureAdapterKind
        row.isClosureConversionFunc = true
        row.propLoc = loc
        let id = types.AddFunction(row)
        if (defined) {
            var extra = WireDeclExtra()
            extra.loc = loc
            extra.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(row.linkage))
            ])
            pkg.wireMetadata.funcs[id] = extra
        }
        if (owner != ARENA_INVALID_ID) { types.AddDefMethod(owner, id) }
        return id
    }

    private func ConcreteBaseName(sig: ChirTypeId): String { "$Ci" + Mangle(WithMode(sig, 0)) }

    private func MangleNumber(value: UInt64): String {
        if (value == 0) { return "_" }
        let alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        var number = value - 1
        var result = ""
        while (true) {
            let digit = Int64(number % 62)
            result += alphabet[digit..digit + 1]
            number /= 62
            if (number == 0) { break }
        }
        return result + "_"
    }

    private func Mangle(ty: ChirTypeId): String {
        let row = types.ReadType(ty)
        let args = Args(ty)
        let items = { => String.join(Array<String>(args.size, { i => Mangle(args[i]) }), delimiter: "") }
        let primitive = ManglePrimitive(arenaClosureTypeKinds[Int64(row.kind)])
        let token = if (!primitive.isEmpty()) { primitive } else {
            match (arenaClosureTypeKinds[Int64(row.kind)]) {
                case TypeKind.TYPE_TUPLE => "T" + MangleNumber(UInt64(args.size)) + items() + "E"
                case TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT =>
                    let prefix = if (row.kind == ccClassKind) { "C" }
                        else if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) { "N" } else { "R" }
                    prefix + StripCangjiePrefix(DefinitionName(row)) + items()
                case TypeKind.TYPE_FUNC =>
                    let prefix = if ((row.flags & 2) != 0) { "FC" } else { "F0" }
                    let params = Array<String>(args.size - 1, { i => Mangle(args[i]) })
                    prefix + Mangle(args[args.size - 1]) +
                        (if (params.size == 0) { "v" } else { String.join(params, delimiter: "") }) + "E"
                case TypeKind.TYPE_RAWARRAY => "A" + MangleNumber(row.auxBits) + items()
                case TypeKind.TYPE_VARRAY => "V" + MangleNumber(row.auxBits) + items()
                case TypeKind.TYPE_REFTYPE => Mangle(args[0])
                case TypeKind.TYPE_CPOINTER => "P" + items()
                case _ => throw IllegalArgumentException("cannot mangle arena closure signature type " +
                    TypeKindName(arenaClosureTypeKinds[Int64(row.kind)]))
            }
        }
        return token + (if (row.modal == 0) { "" } else if (row.modal == 1) { "QlE" } else { "QLE" })
    }

    private func GenericBase(sig: ChirTypeId): DefId {
        let args = Args(sig)
        let arity = args.size - 1
        var name = GenerateGenericBaseClassMangleName(arity)
        for (i in 0..args.size) {
            let mode = types.ReadType(StripRefs(args[i])).modal
            if (mode != 0) {
                let suffix = if (mode == 2) { "L_" } else { "l_" }
                name += (if (i == arity) { "r" } else { i.toString() }) + suffix
            }
        }
        if (let Some(id) <- classes.get(name)) { return id }
        let params = Array<ChirTypeId>(args.size, { i =>
            let genericName = if (i == arity) { "ccbase_r${arity}" } else { "ccbase_p${arity}_${i}" }
            NewGeneric(genericName, genericName)
        })
        let def = AddClass(name, params, ARENA_INVALID_ID, ClosureClassKind.GENERIC_BASE)
        let methodTypes = Array<ChirTypeId>(args.size, { i => WithMode(params[i], types.ReadType(StripRefs(args[i])).modal) })
        AbstractMethod(def, ccGenericMethod, "$vg", methodTypes)
        return def
    }

    private func Base(sig: ChirTypeId): DefId {
        let generic = GenericBase(sig)
        if (HasGenerics(sig)) { return generic }
        let name = ConcreteBaseName(sig)
        if (let Some(def) <- classes.get(name)) { return def }
        let def = AddClass(name, [], BaseType(generic, WithMode(sig, 0)), ClosureClassKind.SPECIALIZED_BASE)
        AbstractMethod(def, ccInstMethod, "$vi", Args(sig))
        return def
    }

    private func BaseType(def: DefId, sig: ChirTypeId): ChirTypeId {
        let params = types.ReadDefinition(def).genericParams
        let args = if (params.len == 0) { Array<ChirTypeId>() } else { Args(sig).map({ ty => WithMode(ty, 0) }) }
        return ClassType(def, args, mode: types.ReadType(sig).modal)
    }

    private func AbstractMethod(owner: DefId, name: String, suffix: String, args: Array<ChirTypeId>): Unit {
        let self = Ref(types.ReadDefinition(owner).typeId)
        let sig = FunctionType(AppendArrays([self], args[0..args.size - 1]), args[args.size - 1])
        let id = NewFunction("_CC" + Name(types.ReadDefinition(owner).name) + suffix, types.strings.Intern(name), sig,
            [Attribute.ABSTRACT, Attribute.PUBLIC, Attribute.NO_DEBUG_INFO], owner: owner, defined: false)
        // Publish a declaration arena as well, for packages with an explicit function catalog.
        let declaration = ChirFuncArena(types, functionId: id)
        let params = Args(sig)
        for (i in 0..params.size - 1) { declaration.CreateValue(ARENA_PARAMETER, params[i], meta: UInt32(i)) }
        pkg.AddFunctionBody(id, declaration)
    }

    private func RegisterVTables(start: DefId, end: DefId): Unit {
        for (id in start..end) {
            if (IsClosureClass(types.ReadDefinition(id).typeId)) { RegisterVTables(id) }
        }
    }

    private func RegisterVTables(def: DefId): Unit {
        let row = types.ReadDefinition(def)
        let methods = Decls(row.methods)
        let tables = ArrayList<UInt32>()
        let isBase = ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.ABSTRACT)
        var parent = if (isBase) { row.typeId } else { row.superClass }
        while (parent != ARENA_INVALID_ID && IsClosureClass(parent)) {
            let parentRow = types.ReadDefinition(types.ReadType(parent).defId)
            let parentMethods = Decls(parentRow.methods)
            if (parentMethods.size == 0) { break }
            let original = types.ReadFunction(parentMethods[0])
            var fn = parentMethods[0]
            for (candidate in methods) {
                if (types.ReadFunction(candidate).sourceName == original.sourceName) { fn = candidate; break }
            }
            var method = ArenaVirtualMethodSlot()
            method.name = original.sourceName
            let implementationRow = types.ReadFunction(fn)
            method.attrBits = implementationRow.attrBits
            method.attrHigh = implementationRow.attrHigh
            method.originalType = implementationRow.signature
            method.parent = if (fn == parentMethods[0]) { parent } else { row.typeId }
            method.implementation = fn
            let instantiated = Substitute(original.signature, GenericMap(Decls(parentRow.genericParams), Args(parent)))
            let args = Args(instantiated)
            method.signature = FunctionType(args[0..args.size - 1], unit)
            method.returnType = if (fn == parentMethods[0]) { args[args.size - 1] }
                else { types.TypeArgument(implementationRow.signature, types.ReadType(implementationRow.signature).argLen - 1) }
            var table = ArenaVTableSlot()
            table.parent = parent
            table.methods = types.StoreDeclarationIds([types.AddVirtualMethod(method)])
            tables.add(types.AddVTable(table))
            if (!isBase && fn != parentMethods[0]) {
                var implementationRow = types.ReadFunction(fn)
                implementationRow.sourceSignature = original.signature
                types.SetFunction(fn, implementationRow)
            }
            parent = Parent(parent)
        }
        let ancestorOrder = Array<UInt32>(tables.size, { i => tables[tables.size - 1 - i] })
        types.UpdateDefVTable(def, ancestorOrder)
    }

    private func IsClosureClassDef(defId: DefId): Bool {
        Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & ccDefFlagClosure) != 0
    }

    private func IsSpecializedBaseDef(defId: DefId): Bool {
        Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & ccDefFlagSpecialized) != 0
    }

    private func IsGenericBaseDef(defId: DefId): Bool {
        let mask = ccDefFlagClosure | ccDefFlagGeneric
        return Int64(defId) < defFlags.size && (defFlags[Int64(defId)] & mask) == mask
    }

    private func IsClosureClass(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsClosureClassDef(row.defId)
    }

    private func IsClosureValue(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        if (row.kind != ccRefKind) { return false }
        let inner = types.ReadType(types.TypeArgument(ty, 0))
        return inner.kind == ccClassKind && IsClosureClassDef(inner.defId)
    }

    private func IsSpecializedBase(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsSpecializedBaseDef(row.defId)
    }

    private func IsGenericBase(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && IsGenericBaseDef(row.defId)
    }

    private func Users(body: ChirBodyReader, value: ValId): Array<ExprId> {
        let seen = HashSet<ExprId>()
        let result = ArrayList<ExprId>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (seen.contains(user)) { continue }
            seen.add(user)
            result.add(user)
        }
        return result.toArray()
    }

    private func ReplaceOperands(body: ChirFuncArena, expr: ExprId, from: ValId, to: ValId, start!: UInt32 = 0): Unit {
        for (i in start..body.FirstSuccessor(expr)) {
            if (body.Operand(expr, i) == from) { body.ReplaceOperand(expr, i, to) }
        }
    }

    private func ValueType(body: ChirBodyReader, value: ValId): ChirTypeId { body.ReadValue(value).typeId }

    private func FuncRef(body: ChirFuncArena, id: FuncId): ValId {
        return body.CreateValue(ARENA_FUNCTION, types.ReadFunction(id).signature, meta: id)
    }

    private func Operands(body: ChirBodyReader, expr: ExprId, start!: UInt32 = 0): Array<ValId> {
        return Array<ValId>(Int64(body.OperandCount(expr) - start), { i => body.Operand(expr, start + UInt32(i)) })
    }

    private func Words(body: ChirBodyReader, expr: ExprId): Array<UInt64> {
        let span = body.Payload(expr)
        return Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
    }

    private func Word(body: ChirBodyReader, expr: ExprId, index: UInt32): UInt64 {
        body.WordAt(body.Payload(expr), index)
    }

    private func Insert(body: ChirFuncArena, block: BlockId, before: ExprId, kind: ExprKind, operands: Array<ValId>,
        ty!: ChirTypeId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0,
        valueMeta!: UInt32 = ARENA_INVALID_ID): ValId {
        EnsureUnfrozen(body)
        let resultType = if (ty == ARENA_INVALID_ID &&
            (kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF)) { unit } else { ty }
        let result = if (resultType == ARENA_INVALID_ID) { ARENA_INVALID_ID }
            else { body.CreateValue(ARENA_LOCAL, resultType, meta: valueMeta) }
        if (before == ARENA_INVALID_ID) {
            body.AppendExpr(block, kind, operands, result: result, payload: payload, loc: loc)
        } else {
            body.InsertBefore(before, kind, operands, result: result, payload: payload, loc: loc)
        }
        return result
    }

    private func Rewrite(body: ChirFuncArena, expr: ExprId, kind: ExprKind, operands: Array<ValId>,
        payload: Array<UInt64>): ExprId {
        EnsureUnfrozen(body)
        let row = body.ReadExpr(expr)
        let link = body.ReadLink(expr)
        let (low, high) = body.ExprAttributes(expr)
        let span = body.ExprAnnotations(expr)
        let annotations = Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) })
        let result = if (row.result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else {
            let old = row.result
            let replacement = body.CreateValue(ARENA_LOCAL, ValueType(body, old), meta: body.ReadValue(old).meta)
            let (name, source) = body.ValueNames(old)
            let (attrs, extraAttrs) = body.ValueAttributes(old)
            body.SetValueMetadata(replacement, ValueType(body, old), attrs, extraAttrs,
                name: name, sourceName: source, loc: body.ValueLocation(old))
            let extra = body.ValueAnnotations(old)
            if (extra.len != 0) {
                body.SetValueAnnotations(replacement,
                    Array<ArenaAnnotationSlot>(Int64(extra.len), { i => body.ReadAnnotation(extra, UInt32(i)) }))
            }
            let group = body.ReadBlock(link.parent).group
            let groupRow = body.ReadGroup(group)
            if (groupRow.returnValue == old) {
                body.SetGroupParameters(group, Ids(body, ArenaSpan(start: groupRow.paramStart, len: groupRow.paramLen)),
                    returnValue: replacement)
            }
            body.ReplaceUses(old, replacement)
            replacement
        }
        body.RemoveExpr(expr)
        let replacement = if (link.next == ARENA_INVALID_ID) {
            body.AppendExpr(link.parent, kind, operands, result: result, payload: payload, loc: row.packedLoc)
        } else { body.InsertBefore(link.next, kind, operands, result: result, payload: payload, loc: row.packedLoc) }
        if (low != 0 || high != 0) { body.SetExprAttributes(replacement, low, high) }
        if (annotations.size != 0) { body.SetExprAnnotations(replacement, annotations) }
        return replacement
    }

    private func Groups(body: ChirBodyReader, group: GroupId, all: ArrayList<GroupId>): Unit {
        all.add(group)
        for (expr in Expressions(body, group)) {
            for (child in Ids(body, body.OwnedGroups(expr))) { Groups(body, child, all) }
        }
    }

    private func Blocks(body: ChirBodyReader, group: GroupId): Array<BlockId> {
        let row = body.ReadGroup(group)
        return Ids(body, ArenaSpan(start: row.blockStart, len: row.blockLen))
    }

    private func Expressions(body: ChirBodyReader, group: GroupId): Array<ExprId> {
        let result = ArrayList<ExprId>()
        for (block in Blocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                result.add(expr)
                expr = body.ReadLink(expr).next
            }
        }
        return result.toArray()
    }

    private func CollectLambdas(body: ChirFuncArena, group: GroupId, out: ArrayList<ExprId>,
        seen: HashSet<ExprId>): Unit {
        let row = body.ReadGroup(group)
        let paramSpan = ArenaSpan(start: row.paramStart, len: row.paramLen)
        for (i in 0..paramSpan.len) {
            let param = body.IdAt(paramSpan, i)
            let helper = body.ParameterDefaultValue(param)
            if (ArenaValueTag(helper) == ARENA_LOCAL) {
                CollectLambda(body, body.ReadValue(helper).defExpr, out, seen)
            }
        }
        let blockSpan = ArenaSpan(start: row.blockStart, len: row.blockLen)
        for (i in 0..blockSpan.len) {
            let block = body.IdAt(blockSpan, i)
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (body.ReadExpr(expr).kind == ccLambdaKind) {
                    CollectLambda(body, expr, out, seen)
                } else {
                    let owned = body.OwnedGroups(expr)
                    for (j in 0..owned.len) { CollectLambdas(body, body.IdAt(owned, j), out, seen) }
                }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func CollectLambda(body: ChirFuncArena, expr: ExprId, out: ArrayList<ExprId>,
        seen: HashSet<ExprId>): Unit {
        if (seen.contains(expr)) { return }
        seen.add(expr)
        CollectLambdas(body, body.IdAt(body.OwnedGroups(expr), 0), out, seen)
        out.add(expr)
    }

    private func InlineLambdas(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        hasLambda: Array<Bool>, cachedLambdas: Array<Option<ArrayList<ExprId>>>): Unit {
        for (id in 0..count) {
            let idx = Int64(id)
            if (!hasLambda[idx]) { continue }
            if (idx >= bodies.size) { continue }
            let body = bodies[idx] ?? continue
            let root = body.RootGroup()
            if (root == ARENA_INVALID_ID) { hasLambda[idx] = false; continue }
            let lambdas = ArrayList<ExprId>()
            CollectLambdas(body, root, lambdas, HashSet<ExprId>())
            if (lambdas.isEmpty()) { hasLambda[idx] = false; continue }
            let defaults = ParameterDefaults(body)
            var inlinedCount = 0
            for (lambda in lambdas) {
                if (TryInlineLambda(body, lambda, defaults)) { inlinedCount++ }
            }
            if (inlinedCount == 0) {
                cachedLambdas[idx] = Some(lambdas)
            } else {
                if (inlinedCount == lambdas.size) { hasLambda[idx] = false }
                RecordChange(types.ReadFunction(id))
                ArenaOptClearWirePredecessors(pkg, body)
                pkg.MarkGlobalUsesDirty()
            }
        }
    }

    // Count operand occurrences, including repeated arguments of the same call.
    // A use in a different group could run in a closure or on another thread.
    private func CallSites(body: ChirFuncArena, value: ValId, group: GroupId): Option<ArrayList<ExprId>> {
        if (IsReturnSlot(body, value)) { return None }
        let calls = ArrayList<ExprId>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if (calls.size == 4 || calls.contains(user) || !DirectCall(kind) ||
                body.ReadBlock(body.ReadLink(user).parent).group != group || Word(body, user, 2) != 0) {
                return None
            }
            calls.add(user)
        }
        return Some(calls)
    }

    private func IsReturnSlot(body: ChirFuncArena, value: ValId): Bool {
        for (id in 0..body.GroupCount()) {
            if (body.ReadGroup(id).returnValue == value) { return true }
        }
        return false
    }

    private func TryInlineLambda(body: ChirFuncArena, lambda: ExprId,
        defaults: HashMap<ValId, ArrayList<ValId>>): Bool {
        let value = body.ReadExpr(lambda).result
        let sig = ValueType(body, value)
        // AST lowering also sets the local-function flag on lambda literals.
        // Named local functions keep their separate linkage and defaults.
        let payload = ArenaLambdaPayload(body, body.Payload(lambda))
        let namedLocal = (payload.flags & 1) != 0 && Name(payload.sourceName) != "$lambda"
        if (!InlineSignature(sig) || defaults.contains(value) || payload.generics.len != 0 ||
            payload.defaultHost != ARENA_INVALID_ID || namedLocal) {
            return false
        }
        let lambdaGroup = body.IdAt(body.OwnedGroups(lambda), 0)
        let lambdaBlock = body.ReadLink(lambda).parent
        let outer = body.ReadBlock(lambdaBlock).group
        let calls = CallSites(body, value, outer) ?? return TryEraseUnusedLambda(body, lambda, value, lambdaGroup)
        if (calls.isEmpty()) { return TryEraseUnusedLambda(body, lambda, value, lambdaGroup) }
        if (ArenaHasAttr(body.ValueAttributes(body.ReadGroup(lambdaGroup).value), Attribute.NO_INLINE)) { return false }

        let call = calls[0]
        let callee = body.Operand(call, 0)
        let captures = HashMap<ValId, ValId>()
        for (capture in CollectCaptures(body, lambdaGroup, value, ArrayList<GroupId>())) {
            captures[capture] = capture
        }
        let lambdaReturn = CallReturn(sig)
        if (ArenaOptKind(types, StripRefs(lambdaReturn), TypeKind.TYPE_NOTHING)) { return false }
        if (callee == value) {
            if (calls.size > 1 && Expressions(body, lambdaGroup).size > 32) { return false }
            for (site in calls) {
                if (body.Operand(site, 0) != value || !InlineCompatible(body, lambdaGroup, body, site,
                    lambdaReturn, ArenaKind(body, site) == ExprKind.TRY_APPLY)) { return false }
            }
            EnsureUnfrozen(body)
            for (site in calls) { InlineGroup(body, lambdaGroup, body, site, lambdaReturn, captures) }
        } else {
            if (calls.size != 1) { return false }
            let outerHandler = ArenaKind(body, call) == ExprKind.TRY_APPLY
            let ret = types.ReadType(StripRefs(lambdaReturn))
            if (ret.kind == ccClassKind) {
                let def = types.ReadDefinition(ret.defId)
                if (Name(def.packageName) == "std.core" && Name(def.sourceName) == "Future") { return false }
            }
            if (ArenaValueTag(callee) != ARENA_FUNCTION) { return false }
            let id = body.ReadValue(callee).meta
            if (id == body.FunctionId()) { return false }
            let helper = pkg.GetBody(id) ?? return false
            let helperGroup = helper.RootGroup()
            let fn = types.ReadFunction(id)
            let attrs = (fn.attrBits, fn.attrHigh)
            // The callback preflight compares the original types and InlineGroup copies the body
            // without a substitution map. Concrete type arguments still require specialization.
            if (helperGroup == ARENA_INVALID_ID || Skip(id) || HasGenerics(fn.signature) ||
                !InlineSignature(fn.signature) ||
                fn.genericParams.len != 0 || ArenaSpan.Unpack(Word(body, call, 0)).len != 0 ||
                ArenaHasAttr(attrs, Attribute.NO_INLINE) || ArenaHasAttr(attrs, Attribute.EXCLAVE) ||
                ArenaHasAttr(attrs, Attribute.SYSTEM_STACK) || ArenaHasAttr(attrs, Attribute.FOREIGN) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MACRO_FUNC)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return false }
            let method = fn.owner != ARENA_INVALID_ID
            if (method && fn.kind != UInt8(FuncKindIndex(FuncKind.DEFAULT)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR))) { return false }
            let helperParams = ArenaOptParameters(helper, helper.ReadGroup(helperGroup))
            if (UInt32(helperParams.size) + 1 != body.FirstSuccessor(call)) { return false }
            var index = 1u32
            while (index < body.FirstSuccessor(call) && body.Operand(call, index) != value) { index++ }
            if (index == body.FirstSuccessor(call)) { return false }
            let formal = helperParams[Int64(index - 1)]
            let callbacks = CallSites(helper, formal, helperGroup) ?? return false
            if (callbacks.isEmpty() || (callbacks.size > 1 && Expressions(body, lambdaGroup).size > 32)) { return false }
            for (callback in callbacks) {
                let callbackHandler = outerHandler || ArenaKind(helper, callback) == ExprKind.TRY_APPLY
                if (helper.Operand(callback, 0) != formal ||
                    !InlineCompatible(body, lambdaGroup, helper, callback, lambdaReturn, callbackHandler)) { return false }
            }
            let helperReturn = CallReturn(fn.signature)
            if (!InlineCompatible(helper, helperGroup, body, call, helperReturn, outerHandler)) {
                return false
            }
            let graph = inlineCallGraph ?? ArenaCallGraph(pkg)
            inlineCallGraph = Some(graph)
            if (graph.IsRecursive(id)) { return false }
            if (method) {
                // Instance methods may read This from the receiver's runtime type info.
                // The callback graft requires a body independent of that hidden ABI.
                let expansion = ArenaInlineExpansion(types, body, call, helper, [])
                if (!expansion.Prepare(concreteBody: true)) { return false }
                EnsureUnfrozen(body)
                expansion.Run()
            } else {
                EnsureUnfrozen(body)
                InlineGroup(helper, helperGroup, body, call, helperReturn, HashMap<ValId, ValId>())
            }
            let expandedCalls = CallSites(body, value, outer).getOrThrow()
            ArenaRequire(expandedCalls.size == callbacks.size, "inlined helper changed its callback uses")
            for (site in expandedCalls) {
                InlineGroup(body, lambdaGroup, body, site, lambdaReturn, captures)
            }
        }
        for (user in Users(body, value)) {
            ArenaRequire(ArenaKind(body, user) == ExprKind.DEBUGEXPR, "inlined lambda still has a runtime user")
            body.RemoveExpr(user)
        }
        EraseLambdaBody(body, lambda, ArrayList<GroupId>([lambdaGroup]))
        return true
    }

    private func TryEraseUnusedLambda(body: ChirFuncArena, lambda: ExprId, value: ValId, group: GroupId): Bool {
        if (IsReturnSlot(body, value)) { return false }
        let debug = ArrayList<ExprId>()
        for (user in Users(body, value)) {
            var scope = body.ReadBlock(body.ReadLink(user).parent).group
            while (scope != group) {
                let owner = body.ReadGroup(scope).ownerExpr
                if (owner == ARENA_INVALID_ID) { break }
                scope = body.ReadBlock(body.ReadLink(owner).parent).group
            }
            if (scope == group) { continue }
            if (ArenaKind(body, user) != ExprKind.DEBUGEXPR) { return false }
            debug.add(user)
        }
        EnsureUnfrozen(body)
        for (user in debug) { body.RemoveExpr(user) }
        let groups = ArrayList<GroupId>()
        Groups(body, group, groups)
        EraseLambdaBody(body, lambda, groups)
        return true
    }

    private func CallReturn(signature: ChirTypeId): ChirTypeId {
        types.TypeArgument(signature, types.ReadType(signature).argLen - 1)
    }

    private func InlineSignature(signature: ChirTypeId): Bool {
        IsCJFunction(signature) && (types.ReadType(signature).flags & 1) == 0
    }

    private func InlineCompatible(src: ChirFuncArena, group: GroupId, dst: ChirFuncArena, call: ExprId,
        returnType: ChirTypeId, withHandler: Bool): Bool {
        let source = src.ReadGroup(group)
        let result = dst.ReadExpr(call).result
        if (source.entry == ARENA_INVALID_ID || source.paramLen + 1 != dst.FirstSuccessor(call) ||
            ArenaOptKind(types, returnType, TypeKind.TYPE_NOTHING) ||
            (result != ARENA_INVALID_ID && ValueType(dst, result) != returnType)) { return false }
        let params = ArenaOptParameters(src, source)
        for (i in 0..params.size) {
            if (ValueType(src, params[i]) != ValueType(dst, dst.Operand(call, UInt32(i + 1)))) { return false }
        }
        let slot = source.returnValue
        if (slot != ARENA_INVALID_ID) {
            let ty = ValueType(src, slot)
            let def = src.ReadValue(slot).defExpr
            if (def == ARENA_INVALID_ID || src.ReadBlock(src.ReadLink(def).parent).group != group ||
                (ty != returnType && ty != Ref(returnType))) { return false }
        }
        for (expr in Expressions(src, group)) {
            let kind = ArenaKind(src, expr)
            if (src.OwnedGroups(expr).len != 0 || kind == ExprKind.EXCLAVE ||
                kind == ExprKind.SPAWN || kind == ExprKind.TRY_SPAWN ||
                (withHandler && InlineThrowingForm(src, expr, kind) == ExprKind.INVALID)) { return false }
            if (kind == ExprKind.EXIT && slot == ARENA_INVALID_ID && returnType != unit &&
                (src.FirstSuccessor(expr) != 1 || ValueType(src, src.Operand(expr, 0)) != returnType)) { return false }
        }
        return true
    }

    private func InlineGroup(src: ChirFuncArena, group: GroupId, dst: ChirFuncArena, call: ExprId,
        returnType: ChirTypeId, mapped: HashMap<ValId, ValId>): Unit {
        let callRow = dst.ReadExpr(call)
        let callBlock = dst.ReadLink(call).parent
        let targetGroup = dst.ReadBlock(callBlock).group
        let target = dst.ReadGroup(targetGroup)
        let source = src.ReadGroup(group)
        let loc = callRow.packedLoc
        let entry = dst.CreateBlock(targetGroup)
        let continuation = dst.CreateBlock(targetGroup)
        let dataEnd = dst.FirstSuccessor(call)
        let handler = if (dst.IsTerminator(call)) { dst.Operand(call, dataEnd + 1) } else { ARENA_INVALID_ID }
        if (handler != ARENA_INVALID_ID) {
            dst.AppendExpr(continuation, ExprKind.GOTO, [dst.Operand(call, dataEnd)], loc: loc)
        } else {
            MoveInlineSuffix(dst, call, continuation)
        }
        let params = ArenaOptParameters(src, source)
        for (i in 0..params.size) { mapped[params[i]] = dst.Operand(call, UInt32(i + 1)) }
        let targetParams = ArenaOptParameters(dst, target)
        let used = callRow.result != ARENA_INVALID_ID &&
            (dst.ReadValue(callRow.result).userLen != 0 || IsReturnSlot(dst, callRow.result))
        // Let the graft allocate its return slot in the cloned entry. Restore
        // the caller's ABI before consuming the callee slot in the continuation.
        if (source.returnValue != ARENA_INVALID_ID) { dst.SetGroupParameters(targetGroup, targetParams) }
        let first = dst.ExprCount()
        ChirArenaClone.CloneGroupInto(src, group, dst, entry, mapped)
        let end = dst.ExprCount()
        var slot = dst.ReadGroup(targetGroup).returnValue
        var load = false
        if (source.returnValue != ARENA_INVALID_ID) {
            dst.SetGroupParameters(targetGroup, targetParams, returnValue: target.returnValue)
            load = ValueType(dst, slot) != returnType
        } else if (used && returnType != unit) {
            slot = Insert(dst, callBlock, call, ExprKind.ALLOCATE, [], ty: Ref(returnType),
                payload: [UInt64(returnType)], loc: loc)
            load = true
        }
        for (expr in first..end) {
            let kind = ArenaKind(dst, expr)
            let exprLoc = dst.ReadExpr(expr).packedLoc
            if (kind == ExprKind.EXIT) {
                if (source.returnValue == ARENA_INVALID_ID && used && returnType != unit) {
                    dst.InsertBefore(expr, ExprKind.STORE, [dst.Operand(expr, 0), slot], loc: exprLoc)
                }
                ArenaOptRewrite(dst, expr, ExprKind.GOTO, [dst.ReadBlock(continuation).value], [])
            } else if (handler != ARENA_INVALID_ID && kind == ExprKind.RAISE_EXCEPTION &&
                dst.OperandCount(expr) == dst.FirstSuccessor(expr)) {
                ArenaOptRewrite(dst, expr, kind, [dst.Operand(expr, 0), handler], [])
            } else if (handler != ARENA_INVALID_ID) {
                let replacement = InlineThrowingForm(dst, expr, kind)
                ArenaRequire(replacement != ExprKind.INVALID, "inline exception preflight disagrees with clone")
                if (replacement == kind) { continue }
                let success = dst.CreateBlock(targetGroup)
                MoveInlineSuffix(dst, expr, success)
                let operands = ArenaOptOperands(dst, expr).concat([dst.ReadBlock(success).value, handler])
                ArenaOptRewrite(dst, expr, replacement, operands, Words(dst, expr))
            }
        }
        if (used) {
            let before = dst.ReadBlock(continuation).firstExpr
            let result = if (returnType == unit) {
                Insert(dst, continuation, before, ExprKind.CONSTANT, [ArenaOptLiteral(dst, unit, LiteralKind.UNIT)],
                    ty: unit, loc: loc)
            } else if (load) {
                Insert(dst, continuation, before, ExprKind.LOAD, [slot], ty: returnType, loc: loc)
            } else { slot }
            dst.ReplaceUses(callRow.result, result)
            ArenaOptRetargetReturnSlots(dst, callRow.result, result)
        }
        dst.RemoveExpr(call)
        dst.AppendExpr(callBlock, ExprKind.GOTO, [dst.ReadBlock(entry).value], loc: loc)
    }

    private func MoveInlineSuffix(body: ChirFuncArena, after: ExprId, to: BlockId): Unit {
        var next = body.ReadLink(after).next
        while (next != ARENA_INVALID_ID) {
            let expr = next
            next = body.ReadLink(expr).next
            body.MoveExpr(expr, to)
        }
    }

    // Non-throwing terminators and unguarded raises can be rewired to the caller's
    // handler; existing TRY_* terminators and guarded raises need handler composition.
    private func InlineThrowingForm(body: ChirFuncArena, expr: ExprId, kind: ExprKind): ExprKind {
        return match (kind) {
            case ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.EXIT => kind
            case ExprKind.RAISE_EXCEPTION =>
                if (body.OperandCount(expr) == body.FirstSuccessor(expr)) { kind } else { ExprKind.INVALID }
            case ExprKind.APPLY =>
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                    let fn = types.ReadFunction(body.ReadValue(callee).meta)
                    let attrs = (fn.attrBits, fn.attrHigh)
                    if (ArenaHasAttr(attrs, Attribute.DOES_NOT_THROW)) { return kind }
                    if (ArenaHasAttr(attrs, Attribute.FOREIGN)) { return ExprKind.INVALID }
                }
                if (InlineSignature(ValueType(body, callee)) && Word(body, expr, 2) == 0) { ExprKind.TRY_APPLY }
                else { ExprKind.INVALID }
            case ExprKind.INVOKE => ExprKind.TRY_INVOKE
            case ExprKind.INVOKESTATIC => ExprKind.TRY_INVOKESTATIC
            case ExprKind.RAW_ARRAY_ALLOCATE => ExprKind.TRY_RAW_ARRAY_ALLOCATE
            case ExprKind.ALLOCATE =>
                let ty = ArenaPayloadType(body, expr)
                if (ArenaOptKind(types, ty, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (HasGenerics(ty)) { ExprKind.INVALID }
                else { kind }
            case ExprKind.INTRINSIC => ArenaInlineIntrinsicThrowingForm(body, expr)
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                if (!InlineIntegerResult(body, expr) ||
                    Word(body, expr, 0) != UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))) { kind }
                else {
                    match (kind) {
                        case ExprKind.NEG => ExprKind.TRY_NEG
                        case ExprKind.ADD => ExprKind.TRY_ADD
                        case ExprKind.SUB => ExprKind.TRY_SUB
                        case ExprKind.MUL => ExprKind.TRY_MUL
                        case _ => ExprKind.TRY_EXP
                    }
                }
            case ExprKind.LSHIFT => ExprKind.TRY_LSHIFT
            case ExprKind.RSHIFT => ExprKind.TRY_RSHIFT
            case ExprKind.DIV | ExprKind.MOD =>
                if (!InlineIntegerResult(body, expr)) { kind }
                else if (Word(body, expr, 0) != UInt64(OverflowStrategyIndex(OverflowStrategy.THROWING))) { ExprKind.INVALID }
                else if (kind == ExprKind.DIV) { ExprKind.TRY_DIV } else { ExprKind.TRY_MOD }
            case ExprKind.LOAD | ExprKind.STORE | ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF |
                ExprKind.GET_ELEMENT_BY_NAME | ExprKind.STORE_ELEMENT_BY_NAME | ExprKind.TUPLE | ExprKind.FIELD |
                ExprKind.FIELD_BY_NAME | ExprKind.INSTANCEOF | ExprKind.CLASS_STATIC_CAST | ExprKind.GET_EXCEPTION |
                ExprKind.CONSTANT | ExprKind.DEBUGEXPR | ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND |
                ExprKind.BITOR | ExprKind.BITXOR | ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE |
                ExprKind.EQUAL | ExprKind.NOTEQUAL | ExprKind.AND | ExprKind.OR |
                ExprKind.UNBOX_TO_VALUE | ExprKind.UNBOX_TO_REF => kind
            case _ => ExprKind.INVALID
        }
    }

    private func InlineIntegerResult(body: ChirFuncArena, expr: ExprId): Bool {
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID) { return false }
        let kind = Int64(types.ReadType(ValueType(body, result)).kind)
        return kind >= TypeKindIndex(TypeKind.TYPE_INT8) && kind <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
    }

    private func CollectCaptures(body: ChirFuncArena, group: GroupId, self: ValId,
        groups: ArrayList<GroupId>): Array<ValId> {
        Groups(body, group, groups)
        let defined = HashSet<ValId>()
        for (child in groups) {
            let row = body.ReadGroup(child)
            for (param in Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))) { defined.add(param) }
            for (expr in Expressions(body, child)) { defined.add(body.ReadExpr(expr).result) }
        }
        let seen = HashSet<ValId>()
        let captures = ArrayList<ValId>()
        for (child in groups) {
            for (expr in Expressions(body, child)) {
                for (i in 0..body.FirstSuccessor(expr)) {
                    let value = body.Operand(expr, i)
                    if (ArenaValueTag(value) > ARENA_PARAMETER || value == self ||
                        defined.contains(value) || seen.contains(value)) { continue }
                    seen.add(value)
                    captures.add(value)
                }
            }
        }
        return captures.toArray()
    }

    private func EraseLambdaBody(body: ChirFuncArena, lambda: ExprId, groups: ArrayList<GroupId>): Unit {
        // Break data dependencies within the discarded tree before removing its
        // rows. Block order can differ from dominance order.
        let dead = HashSet<ExprId>()
        for (group in groups) {
            for (expr in Expressions(body, group)) { dead.add(expr) }
        }
        var unused = ARENA_INVALID_ID
        for (expr in dead) {
            let value = body.ReadExpr(expr).result
            if (value == ARENA_INVALID_ID || body.ReadValue(value).userLen == 0) { continue }
            for (user in Users(body, value)) {
                ArenaRequire(dead.contains(user), "discarded lambda local has an external user")
            }
            if (unused == ARENA_INVALID_ID) { unused = body.CreateValue(ARENA_LOCAL, unit) }
            body.ReplaceUses(value, unused)
        }
        body.DetachOwnedGroups(lambda)
        for (i in 0..groups.size) {
            let group = groups[groups.size - 1 - i]
            for (expr in Expressions(body, group)) {
                if (body.OwnedGroups(expr).len != 0) { body.DetachOwnedGroups(expr) }
                body.RemoveExpr(expr)
            }
        }
        // Discard child groups only after removing their owner expressions.
        for (group in groups) {
            for (block in Blocks(body, group)) { body.RemoveBlock(block) }
            body.RemoveGroup(group)
        }
        body.RemoveExpr(lambda)
    }

    private func VisibleGenerics(fn: FuncId): Array<ChirTypeId> {
        let row = types.ReadFunction(fn)
        let outer = if (HasVisibleOwnerGenerics(row)) { Decls(types.ReadDefinition(row.owner).genericParams) }
            else { Array<ChirTypeId>() }
        return AppendArrays(outer, Decls(row.genericParams))
    }

    // A monomorphized member still points at its generic owner row (e.g. SocketCommon<NS>) while its
    // signature and body are substituted. Returns the concrete owner instantiation (receiver for
    // instance members, owner pattern bound against genericDecl's signature for statics), or
    // ARENA_INVALID_ID when the member still depends on the owner's parameters (e.g. a deserialized
    // partial instantiation Box<T>.foo<Int64>) or the instantiation cannot be recovered.
    private func MonomorphizedOwnerType(row: FuncSlot): ChirTypeId {
        if (row.owner == ARENA_INVALID_ID || row.genericDecl == ARENA_INVALID_ID ||
            ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.GENERIC)) { return ARENA_INVALID_ID }
        let def = types.ReadDefinition(row.owner)
        let pattern = if (def.kind == 3) { def.extendedType } else { def.typeId }
        if (def.genericParams.len == 0 || pattern == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let params = Args(row.signature)
        var candidate = ARENA_INVALID_ID
        if (!ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.STATIC) && params.size > 1) {
            candidate = WithMode(StripRefs(params[0]), 0)
        } else {
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            BindPattern(types.ReadFunction(row.genericDecl).signature, row.signature, bindings)
            for (param in Decls(def.genericParams)) {
                if (!bindings.contains(param)) { return ARENA_INVALID_ID }
            }
            candidate = Substitute(pattern, bindings)
        }
        if (candidate == ARENA_INVALID_ID || HasGenerics(candidate)) { return ARENA_INVALID_ID }
        let expected = types.ReadType(pattern)
        let actual = types.ReadType(candidate)
        return if (actual.kind == expected.kind && actual.defId == expected.defId) { candidate } else { ARENA_INVALID_ID }
    }

    private func HasVisibleOwnerGenerics(row: FuncSlot): Bool {
        row.owner != ARENA_INVALID_ID && MonomorphizedOwnerType(row) == ARENA_INVALID_ID
    }

    private func LambdaGenerics(body: ChirFuncArena, lambda: ExprId): Array<ChirTypeId> {
        let owner = body.FunctionId()
        let scopes = ArrayList<Array<ChirTypeId>>()
        var inCFunc = !IsCJFunction(types.ReadFunction(owner).signature)
        var current = lambda
        while (current != ARENA_INVALID_ID) {
            if (ArenaKind(body, current) == ExprKind.LAMBDA) {
                let payload = ArenaLambdaPayload(body, body.Payload(current))
                inCFunc = inCFunc || !IsCJFunction(payload.signature)
                scopes.add(Ids(body, payload.generics.span))
            }
            let block = body.ReadLink(current).parent
            current = body.ReadGroup(body.ReadBlock(block).group).ownerExpr
        }
        let args = ArrayList<ChirTypeId>(VisibleGenerics(owner))
        for (i in 0..scopes.size) { args.add(all: scopes[scopes.size - 1 - i]) }
        let outside = HostClass(owner)
        if (!inCFunc && outside != ARENA_INVALID_ID) {
            let parent = types.ReadDefinition(types.ReadType(outside).defId)
            if (parent.isInterface || ArenaHasAttr((parent.attrBits, parent.attrHigh), Attribute.VIRTUAL) ||
                ArenaHasAttr((parent.attrBits, parent.attrHigh), Attribute.ABSTRACT)) {
                args.add(MakeType(ccThisKind, []), at: 0)
            }
        }
        return args.toArray()
    }

    private func HostClass(fn: FuncId): ChirTypeId {
        let row = types.ReadFunction(fn)
        if (row.owner == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let def = types.ReadDefinition(row.owner)
        let concrete = MonomorphizedOwnerType(row)
        let ty = if (concrete != ARENA_INVALID_ID) { concrete } else if (def.kind == 3) { def.extendedType }
            else { def.typeId }
        return if (ty != ARENA_INVALID_ID && types.ReadType(ty).kind == ccClassKind) { ty }
            else { ARENA_INVALID_ID }
    }

    private func ImplClass(name: String, sig: ChirTypeId, visible: Array<ChirTypeId>, host: FuncId): (DefId, HashMap<ChirTypeId, ChirTypeId>) {
        let params = Array<ChirTypeId>(visible.size, { i =>
            let row = types.ReadType(visible[i])
            let source = if (row.kind == ccThisKind) { "This" } else { Name(UInt32(row.auxBits)) }
            NewGeneric(name + "_" + i.toString(), source)
        })
        let mapping = GenericMap(visible, params)
        for (i in 0..params.size) {
            let generic = visible[i]
            let row = types.ReadType(generic)
            let bounds = if (row.kind == ccThisKind) {
                [Ref(Substitute(HostClass(host), mapping))]
            } else {
                Array<ChirTypeId>(Int64(row.auxLen), { j => Substitute(types.TypeAuxiliary(generic, UInt32(j)), mapping) })
            }
            if (bounds.size != 0) { types.SetTypeAuxiliary(params[i], bounds) }
        }
        let parent = BaseType(Base(sig), Substitute(WithMode(sig, 0), mapping))
        return (AddClass(name, params, parent, ClosureClassKind.ENV_IMPL), mapping)
    }

    private func DirectCall(kind: ExprKind): Bool { kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY }

    private func Dispatch(kind: ExprKind): Bool {
        kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE ||
            kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
    }

    private func IsDirectOperand(body: ChirFuncArena, expr: ExprId, index: UInt32): Bool {
        let kind = ArenaKind(body, expr)
        return index == 0 && (DirectCall(kind) || Dispatch(kind))
    }

    private func LambdaEscapes(body: ChirFuncArena, value: ValId, scope!: Option<HashSet<GroupId>> = None): Bool {
        for (user in Users(body, value)) {
            if (ArenaKind(body, user) == ExprKind.GET_INSTANTIATE_VALUE) {
                if (LambdaEscapes(body, body.ReadExpr(user).result, scope: scope)) { return true }
                continue
            }
            if (ArenaKind(body, user) == ExprKind.DEBUGEXPR) { continue }
            if (let Some(groups) <- scope) {
                let block = body.ReadLink(user).parent
                if (!groups.contains(body.ReadBlock(block).group)) { continue }
            }
            for (i in 0..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value && !IsDirectOperand(body, user, i)) { return true }
            }
        }
        return false
    }

    private func HasModalType(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        if (row.modal != 0) { return true }
        // A previous lambda may already have rewritten this capture to its shared box.
        if (row.kind == ccClassKind && Int64(row.defId) < defFlags.size &&
            (defFlags[Int64(row.defId)] & ccDefFlagModalBox) != 0) { return true }
        for (i in 0..row.argLen) {
            if (HasModalType(types.TypeArgument(ty, i))) { return true }
        }
        return false
    }

    private func OnlyDirectCallUses(body: ChirFuncArena, value: ValId): Bool {
        if (IsReturnSlot(body, value)) { return false }
        for (user in Users(body, value)) {
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                if (body.FirstSuccessor(user) != 1 || body.Operand(user, 0) != value) { return false }
                if (!OnlyDirectCallUses(body, body.ReadExpr(user).result)) { return false }
                continue
            }
            if (!DirectCall(kind) || Word(body, user, 2) != 0) { return false }
            if (body.FirstSuccessor(user) == 0 || body.Operand(user, 0) != value) { return false }
            for (i in 1u32..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value) { return false }
            }
        }
        return true
    }

    private func CanLiftDirectCaptures(source: ChirFuncArena, value: ValId, sig: ChirTypeId,
        captures: Array<ValId>, defaults: HashMap<ValId, ArrayList<ValId>>, payload: Array<UInt64>): Bool {
        if (!ccLiftDirectCaptures || captures.isEmpty() || captures.size > ccMaxLiftedCaptures) { return false }
        if (opts.enableCompileDebug) { return false }
        match (opts.optimizationLevel) {
            case OptimizationLevel.O0 => return false
            case _ => ()
        }
        if (defaults.contains(value) || payload[5] != UInt64(ARENA_INVALID_ID)) { return false }
        if (HasModalType(sig)) { return false }
        for (capture in captures) {
            let ty = ValueType(source, capture)
            if (ty == ARENA_INVALID_ID || HasModalType(ty)) { return false }
        }
        return OnlyDirectCallUses(source, value)
    }

    private func LiftLambda(source: ChirFuncArena, lambda: ExprId,
        defaults: HashMap<ValId, ArrayList<ValId>>, imported: Bool): Unit {
        let value = source.ReadExpr(lambda).result
        let payload = Words(source, lambda)
        let sig = UInt32(payload[0])
        let cfunc = !IsCJFunction(sig)
        let group = source.IdAt(source.OwnedGroups(lambda), 0)
        let groups = ArrayList<GroupId>()
        let rawCaptures = CollectCaptures(source, group, value, groups)
        ArenaRequire(!cfunc || rawCaptures.size == 0, "CFunc lambda cannot capture local values")
        // A copyable @local? var is boxed with a non-modal reference.
        let liftCaptures = !cfunc && CanLiftDirectCaptures(source, value, sig, rawCaptures, defaults, payload)
        let captures = rawCaptures.map({ capture => BoxMutableCapture(source, capture) })
        let inLambda = HashSet<GroupId>()
        for (child in groups) { inLambda.add(child) }
        let hasEnv = (!liftCaptures && captures.size != 0) ||
            (!cfunc && LambdaEscapes(source, value, scope: Some(inLambda)))
        let requiresClass = !cfunc && (hasEnv || LambdaEscapes(source, value))
        let rawName = Name(UInt32(payload[1]))
        let count = lambdaNames.get(rawName) ?? 0
        lambdaNames[rawName] = count + 1
        let name = if (count == 0) { rawName } else { rawName + "$" + count.toString() }
        let originalGenerics = Ids(source, ArenaSpan.Unpack(payload[4]))
        let visible = if (cfunc) { originalGenerics } else { LambdaGenerics(source, lambda) }
        let (def, mapping) = if (requiresClass) {
            ImplClass(Mangled(rawName, "$Cl") + "$" + count.toString(), sig, visible, source.FunctionId())
        } else { (ARENA_INVALID_ID, HashMap<ChirTypeId, ChirTypeId>()) }
        if (!requiresClass && visible.size != 0 && types.ReadType(visible[0]).kind == ccThisKind) {
            let generic = NewGeneric(name + "_This", "This")
            types.SetTypeAuxiliary(generic, [Ref(HostClass(source.FunctionId()))])
            mapping[visible[0]] = generic
        }
        let classTy = if (requiresClass) { types.ReadDefinition(def).typeId } else { ARENA_INVALID_ID }
        let envRef = if (hasEnv) { Ref(classTy) } else { ARENA_INVALID_ID }
        let oldArgs = Args(sig)
        let argTypes = oldArgs[0..oldArgs.size - 1].map({ ty => Substitute(ty, mapping) })
        let ret = Substitute(oldArgs[oldArgs.size - 1], mapping)
        let capTypes = if (liftCaptures) {
            captures.map({ capture => Substitute(ValueType(source, capture), mapping) })
        } else { Array<ChirTypeId>() }
        let lifted = if (cfunc) { sig }
            else if (hasEnv) { FunctionType(AppendArrays([envRef], argTypes), ret) }
            else if (liftCaptures) { FunctionType(AppendArrays(capTypes, argTypes), ret) }
            else { FunctionType(argTypes, ret) }
        let generics = visible.map({ ty => mapping.get(ty) ?? ty })
        let attrs = ArrayList<Attribute>([Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL])
        if (generics.size != 0) { attrs.add(Attribute.GENERIC) }
        if ((payload[3] & 2) != 0) { attrs.add(Attribute.CONST) }
        let groupValue = source.ReadGroup(group).value
        if (ArenaHasAttr(source.ValueAttributes(groupValue), Attribute.NO_INLINE)) { attrs.add(Attribute.NO_INLINE) }
        let loc = types.EncodeFunctionLocation(source.DecodeLocation(source.ReadExpr(lambda).packedLoc))
        let fn = NewFunction(name, UInt32(payload[2]), lifted, attrs.toArray(), generics: generics, lambda: true, loc: loc)
        var extra = pkg.wireMetadata.funcs.get(fn).getOrThrow()
        extra.originalName = UInt32(payload[2])
        extra.originalSig = sig
        extra.originalGenerics = types.StoreDeclarationIds(originalGenerics)
        if (payload[5] != UInt64(ARENA_INVALID_ID)) { liftedDefaultHelpers.add(fn) }
        pkg.wireMetadata.funcs[fn] = extra
        let (target, root, entry) = NewBody(fn)
        let substitutions = HashMap<ValId, ValId>()
        let selfEnv = if (hasEnv) { source.CreateValue(ARENA_LOCAL, Ref(ClassType(def, visible))) } else { ARENA_INVALID_ID }
        if (hasEnv) {
            let env = target.CreateValue(ARENA_PARAMETER, envRef, meta: 0)
            target.SetGroupParameters(root, [env])
            substitutions[selfEnv] = env
            let envName = types.strings.Intern("$env")
            target.SetValueMetadata(env, envRef, 0, 0, sourceName: envName)
            Insert(target, entry, ARENA_INVALID_ID, ExprKind.DEBUGEXPR, [env], ty: unit, payload: [UInt64(envName)])
            for (i in 0..captures.size) {
                let capture = captures[i]
                let ty = Substitute(ValueType(source, capture), mapping)
                AddMember(def, CaptureName(source, capture, i), ty)
                let field = Insert(target, entry, ARENA_INVALID_ID, ExprKind.GET_ELEMENT_REF, [env],
                    ty: Ref(ty), payload: [UInt64(i)])
                substitutions[capture] = Insert(target, entry, ARENA_INVALID_ID, ExprKind.LOAD, [field], ty: ty)
            }
        } else if (liftCaptures) {
            let capParams = Array<ValId>(captures.size, { i =>
                let capParam = target.CreateValue(ARENA_PARAMETER, capTypes[i], meta: UInt32(i))
                substitutions[captures[i]] = capParam
                let capName = types.strings.Intern(CaptureName(source, captures[i], i))
                target.SetValueMetadata(capParam, capTypes[i], 0, 0, sourceName: capName)
                capParam
            })
            target.SetGroupParameters(root, capParams)
        }
        let fnRef = FuncRef(source, fn)
        RewriteLambdaUses(source, value, sig, fnRef, def, visible, captures, selfEnv, inLambda, [], liftCaptures)
        if (let Some(params) <- defaults.get(value)) {
            for (param in params) { source.SetParameterDefaultValue(param, fnRef) }
        }
        let typeMap = CloneTypes(source, groups, mapping)
        ChirArenaClone.CloneGroupInto(source, group, target, entry, substitutions, typeMap: Some(typeMap))
        let original = source.ReadGroup(group)
        UpdateFunctionDefaults(target, root, oldHost: source.FunctionId(),
            oldParams: Ids(source, ArenaSpan(start: original.paramStart, len: original.paramLen)))
        pkg.AddFunctionBody(fn, target)
        // A direct-call lambda can allocate a nested closure's environment even
        // when it needs no class of its own. Drop both with the imported body.
        if (imported) {
            result.uselessLambdas.add(fn)
            if (requiresClass) { result.uselessClasses.add(def) }
        }
        if (requiresClass) {
            // The lambda identifier is not unique across packages when this body is a
            // package-local instantiation of an imported generic (e.g. a devirtualized
            // `$devirt$` clone): every package numbers its copies `$1`, `$2`, ... while
            // binding different type arguments. Multi-CGU codegen (--apc > 1) also
            // promotes cross-CGU internal vtable methods to external linkage within a
            // package. Qualify non-imported wrapper symbols with the owning package tag
            // and keep them internal so they neither merge across packages (ODR clash)
            // nor collide as duplicate symbols when promoted across CGUs.
            let wrapperLinkage = if (imported) { Linkage.LINKONCE_ODR } else { Linkage.INTERNAL }
            let wrapperName = if (imported) { name } else { name + "$P" + PackageSymbolTag() }
            MakeOverrides(def, fn, Substitute(sig, mapping), generics, hasEnv,
                ARENA_INVALID_ID, wrapperName, wrapperLinkage: wrapperLinkage)
        }
        EraseLambdaBody(source, lambda, groups)
    }

    private func ParameterDefaults(body: ChirFuncArena): HashMap<ValId, ArrayList<ValId>> {
        let parameters = HashMap<ValId, ArrayList<ValId>>()
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) != ARENA_PARAMETER) { continue }
            let helper = body.ParameterDefaultValue(value)
            if (helper == ARENA_INVALID_ID) { continue }
            let users = parameters.get(helper) ?? ArrayList<ValId>()
            users.add(value)
            parameters[helper] = users
        }
        return parameters
    }

    private func CloneTypes(body: ChirFuncArena, groups: ArrayList<GroupId>,
        substitutions: HashMap<ChirTypeId, ChirTypeId>): HashMap<ChirTypeId, ChirTypeId> {
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        if (substitutions.isEmpty()) { return mapping }
        let record = { ty: ChirTypeId =>
            if (ty != ARENA_INVALID_ID && !mapping.contains(ty)) { mapping[ty] = Substitute(ty, substitutions) }
        }
        let valueType = { value: ValId =>
            if (value != ARENA_INVALID_ID) { record(ValueType(body, value)) }
        }
        let annotations = { span: ArenaSpan =>
            for (i in 0..span.len) {
                let row = body.ReadAnnotation(span, i)
                if (row.present && row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) { record(UInt32(row.bits)) }
            }
        }
        for (group in groups) {
            let row = body.ReadGroup(group)
            valueType(row.returnValue)
            for (param in Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))) {
                valueType(param)
                valueType(body.ParameterDefaultValue(param))
                annotations(body.ValueAnnotations(param))
            }
            for (block in Blocks(body, group)) {
                annotations(body.ValueAnnotations(body.ReadBlock(block).value))
                for (ty in Ids(body, body.CatchTypes(block))) { record(ty) }
            }
            for (expr in Expressions(body, group)) {
                let result = body.ReadExpr(expr).result
                valueType(result)
                if (result != ARENA_INVALID_ID) { annotations(body.ValueAnnotations(result)) }
                annotations(body.ExprAnnotations(expr))
                for (i in 0..body.FirstSuccessor(expr)) { valueType(body.Operand(expr, i)) }
                let kind = ArenaKind(body, expr)
                match (ArenaOpcodePayload(kind)) {
                    case ArenaPayloadFormat.Type => record(ArenaPayloadType(body, expr))
                    case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                        ArenaPayloadFormat.Instantiation =>
                        for (ty in Ids(body, ArenaSpan.Unpack(Word(body, expr, 0)))) { record(ty) }
                        if (DirectCall(kind) || Dispatch(kind)) { SubstituteCallThisType(body, expr, substitutions) }
                    case _ => ()
                }
            }
        }
        return mapping
    }

    private func UpdateFunctionDefaults(body: ChirFuncArena, group: GroupId, oldHost!: FuncId = ARENA_INVALID_ID,
        oldParams!: Array<ValId> = []): Unit {
        let row = body.ReadGroup(group)
        let params = Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))
        var fn = types.ReadFunction(body.FunctionId())
        let helpers = params.map({ param => body.ParameterDefault(param) })
        fn.defaultHelpers = types.StoreDeclarationIds(helpers)
        types.SetFunction(body.FunctionId(), fn)
        let offset = params.size - oldParams.size
        for (i in 0..params.size) {
            let oldParam = if (i >= offset) { oldParams[i - offset] } else { ARENA_INVALID_ID }
            if (oldParam != ARENA_INVALID_ID) {
                let key = (UInt64(oldHost) << 32) | UInt64(oldParam)
                if (let Some(metadata) <- pkg.wireMetadata.params.get(key)) {
                    pkg.wireMetadata.params[(UInt64(body.FunctionId()) << 32) | UInt64(params[i])] = metadata
                }
                if (let Some(existing) <- existingDefaultHosts.get(key)) {
                    for (helper in existing) { SetDefaultHelperHost(helper, body.FunctionId(), params[i]) }
                }
            }
            let helper = helpers[i]
            if (liftedDefaultHelpers.contains(helper)) { SetDefaultHelperHost(helper, body.FunctionId(), params[i]) }
        }
    }

    private func SetDefaultHelperHost(helper: FuncId, host: FuncId, param: ValId): Unit {
        var extra = pkg.wireMetadata.funcs.get(helper).getOrThrow()
        extra.hostFunc = host
        extra.hostParam = param
        pkg.wireMetadata.funcs[helper] = extra
    }

    private func CaptureName(body: ChirFuncArena, value: ValId, index: Int64): String {
        let (name, source) = body.ValueNames(value)
        if (!Name(source).isEmpty()) { return Name(source) }
        let def = body.ReadValue(value).defExpr
        if (def != ARENA_INVALID_ID && ArenaKind(body, def) == ExprKind.LOAD) {
            let sourceName = Name(body.ValueNames(body.Operand(def, 0))[1])
            if (!sourceName.isEmpty()) { return sourceName }
        }
        return if (Name(name).isEmpty()) { "$" + index.toString() } else { Name(name) }
    }

    private func NewBody(fn: FuncId): (ChirFuncArena, GroupId, BlockId) {
        let body = ChirFuncArena(types, functionId: fn)
        let root = body.CreateGroup()
        body.SetRootGroup(root)
        let entry = body.CreateBlock(root)
        body.SetGroupEntry(root, entry)
        return (body, root, entry)
    }

    private func InstantiateTail(params: Array<ChirTypeId>, args: Array<ChirTypeId>): Array<ChirTypeId> {
        let count = min(params.size, args.size)
        return AppendArrays(params[0..params.size - count], args[args.size - count..args.size])
    }

    private func RewriteLambdaUses(body: ChirFuncArena, value: ValId, sig: ChirTypeId, fn: ValId, def: DefId,
        generics: Array<ChirTypeId>, captures: Array<ValId>, selfEnv: ValId, inside: HashSet<GroupId>,
        instantiated: Array<ChirTypeId>, liftCaptures: Bool): Unit {
        for (user in Users(body, value)) {
            if (body.IsDeleted(user)) { continue }
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                let result = body.ReadExpr(user).result
                RewriteLambdaUses(body, result, ValueType(body, result), fn, def, generics, captures, selfEnv, inside,
                    Ids(body, ArenaSpan.Unpack(Word(body, user, 0))), liftCaptures)
                body.RemoveExpr(user)
                continue
            }
            let block = body.ReadLink(user).parent
            let recursive = inside.contains(body.ReadBlock(block).group)
            let direct = DirectCall(kind) && body.Operand(user, 0) == value
            let instArgs = if (direct && instantiated.size == 0) { Ids(body, ArenaSpan.Unpack(Word(body, user, 0))) }
                else { instantiated }
            let args = InstantiateTail(generics, instArgs)
            if (kind == ExprKind.DEBUGEXPR && def == ARENA_INVALID_ID) {
                ReplaceOperands(body, user, value, fn)
                continue
            }
            var escape = false
            for (i in (if (direct) { 1u32 } else { 0u32 })..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value) { escape = true }
            }
            let env = if (selfEnv == ARENA_INVALID_ID && !escape || def == ARENA_INVALID_ID) { ARENA_INVALID_ID }
                else if (recursive && selfEnv != ARENA_INVALID_ID) { selfEnv }
                else { AllocateEnv(body, user, def, args, captures, types.ReadType(sig).modal) }
            if (escape) {
                let closure = if (env == ARENA_INVALID_ID) { fn } else { ClosureView(body, user, env, sig) }
                ReplaceOperands(body, user, value, closure, start: if (direct) { 1u32 } else { 0u32 })
            }
            if (direct) {
                let target = if (liftCaptures) { AppendArrays([fn], captures) }
                    else if (selfEnv == ARENA_INVALID_ID) { [fn] }
                    else { [fn, env] }
                let (thisType, superCall) = (Word(body, user, 1), Word(body, user, 2))
                Rewrite(body, user, kind, AppendArrays(target, Operands(body, user, start: 1)),
                    [body.StoreIds(args).Pack(), thisType, superCall])
            }
        }
    }

    private func AllocateEnv(body: ChirFuncArena, user: ExprId, def: DefId, args: Array<ChirTypeId>,
        captures: Array<ValId>, mode: UInt8): ValId {
        let ty = ClassType(def, args, mode: mode)
        let block = body.ReadLink(user).parent
        if (captures.size == 0 && args.size == 0 && mode == 0 && CanShareEnv(body, def)) {
            let global = EnvSingleton(def, ty)
            let storage = body.CreateValue(ARENA_GLOBAL, types.ReadGlobal(global).typeId, meta: global)
            return Insert(body, block, user, ExprKind.LOAD, [storage], ty: Ref(ty))
        }
        return PopulateEnv(body, block, user, ty, captures)
    }

    // An environment without captured fields or type arguments is immutable and its
    // exact class (and TypeInfo) is fixed at compile time, so all uses may share one
    // instance. The instance is still built by an ordinary ALLOCATE (codegen writes the
    // TypeInfo header and the callable method slots) in an INTERNAL initializer that the
    // package initializer runs right after its once-flag store, i.e. before imported,
    // annotation or file initializers can create a closure. The global holding it has an
    // initializer function, so codegen emits it like a user global with a function
    // initializer (zero-initialized, tagged with its GC type metadata).
    // Fail closed: imported, const-evaluated or initializer hosts (which run once anyway),
    // debug/incremental/CJMP builds and packages without a recognizable package
    // initializer keep the per-use ALLOCATE.
    private func CanShareEnv(body: ChirFuncArena, def: DefId): Bool {
        if (!ccShareZeroCaptureEnvs || def == ARENA_INVALID_ID) { return false }
        let defRow = types.ReadDefinition(def)
        if (defRow.genericParams.len != 0) { return false }
        let host = body.FunctionId()
        let row = types.ReadFunction(host)
        if (ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.CONST) || pkg.srcCodeImportedFuncs.contains(host) ||
            pkg.initFuncsForConstVar.contains(host) || host == pkg.initFunc ||
            row.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))) {
            return false
        }
        if (let Some(ok) <- envSingletonProbe) { return ok }
        let ok = !opts.enableCompileDebug && !opts.enIncrementalCompilation && opts.commonPartCjos.isEmpty() &&
            EnvSingletonInitSite().isSome()
        envSingletonProbe = Some(ok)
        return ok
    }

    // The expression right after `$has_applied_pkg_init_func = true` in the package initializer.
    private func EnvSingletonInitSite(): Option<(ChirFuncArena, BlockId, ExprId)> {
        let initFn = pkg.initFunc
        if (initFn == ARENA_INVALID_ID) { return None }
        let packageInit = pkg.GetBody(initFn) ?? return None
        for (expr in 0..packageInit.ExprCount()) {
            if (packageInit.IsDeleted(expr) || ArenaKind(packageInit, expr) != ExprKind.STORE) { continue }
            let location = packageInit.Operand(expr, 1)
            if (ArenaValueTag(location) != ARENA_GLOBAL) { continue }
            let flag = types.ReadGlobal(packageInit.ReadValue(location).meta)
            if (Name(flag.sourceName) != GV_PKG_INIT_ONCE_FLAG) { continue }
            let link = packageInit.ReadLink(expr)
            if (link.next == ARENA_INVALID_ID) { return None }
            return Some((packageInit, link.parent, link.next))
        }
        return None
    }

    private func EnvSingleton(def: DefId, ty: ChirTypeId): GlobalId {
        if (let Some(existing) <- envSingletons.get(ty)) { return existing }
        let name = StripGlobal(Name(types.ReadDefinition(def).name)) + "$singleton$P" + PackageSymbolTag()
        var row = GlobalSlot()
        row.name = types.strings.Intern("@" + name)
        row.sourceName = types.strings.Intern(name)
        row.linkageName = types.strings.Intern("")
        row.packageName = packageName
        row.typeId = Ref(Ref(ty))
        row.attrBits = ArenaAttr(Attribute.READONLY) | ArenaAttr(Attribute.COMPILER_ADD) |
            ArenaAttr(Attribute.NO_REFLECT_INFO)
        row.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        envSingletons[ty] = id
        envSingletonOrder.add((ty, id))
        return id
    }

    private func EmitEnvSingletonInitializer(): Unit {
        if (envSingletonOrder.isEmpty()) { return }
        let (packageInit, block, before) = EnvSingletonInitSite() ??
            throw IllegalStateException("closure environment singletons need a package initializer")
        let name = "zero_capture_closure_envs$P" + PackageSymbolTag()
        let symbol = CcManglePrefix + CcGlobalInitPrefix + CcMangleName("default") + CcMangleName("0." + name) +
            CcParamManglePrefix + CcVoidMangleSuffix
        var fnRow = FuncSlot()
        fnRow.name = types.strings.Intern("@" + symbol)
        fnRow.sourceName = types.strings.Intern(symbol)
        fnRow.linkageName = types.strings.Intern("")
        fnRow.packageName = packageName
        fnRow.signature = FunctionType([], ArenaPrimitive(types, TypeKind.TYPE_VOID))
        fnRow.defined = true
        fnRow.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        fnRow.attrBits = ArenaAttr(Attribute.NO_INLINE) | ArenaAttr(Attribute.NO_REFLECT_INFO) |
            ArenaAttr(Attribute.COMPILER_ADD)
        fnRow.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let initFn = types.AddFunction(fnRow)
        ArenaSetFunctionLinkage(pkg, initFn, fnRow.linkage)
        let (body, entry, _) = ArenaCreateFunctionBody(pkg, initFn)
        for ((ty, global) in envSingletonOrder) {
            let env = body.CreateValue(ARENA_LOCAL, Ref(ty))
            body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: env, payload: [UInt64(ty)])
            var row = types.ReadGlobal(global)
            let storage = body.CreateValue(ARENA_GLOBAL, row.typeId, meta: global)
            body.AppendExpr(entry, ExprKind.STORE, [env, storage], result: body.CreateValue(ARENA_LOCAL, unit))
            row.initializerKind = 2
            row.initializer = initFn
            types.SetGlobal(global, row)
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(initFn, body)
        EnsureUnfrozen(packageInit)
        RecordChange(types.ReadFunction(pkg.initFunc))
        ArenaEmitCall(packageInit, block, initFn, [], before: before)
        pkg.MarkGlobalUsesDirty()
    }

    private func PopulateEnv(body: ChirFuncArena, block: BlockId, before: ExprId, ty: ChirTypeId, fields: Array<ValId>): ValId {
        let env = Insert(body, block, before, ExprKind.ALLOCATE, [], ty: Ref(ty), payload: [UInt64(ty)])
        for (i in 0..fields.size) {
            Insert(body, block, before, ExprKind.STORE_ELEMENT_REF, [fields[i], env], payload: [UInt64(i)])
        }
        return env
    }

    private func ClosureView(body: ChirFuncArena, user: ExprId, env: ValId, sig: ChirTypeId): ValId {
        let block = body.ReadLink(user).parent
        let expected = ConvertType(sig)
        return Adapt(body, block, user, env, expected)
    }

    private func CollectGenerics(ty: ChirTypeId, result: ArrayList<ChirTypeId>): Unit {
        let row = types.ReadType(ty)
        if (row.kind == ccGenericKind || row.kind == ccThisKind) {
            if (!result.contains(ty)) { result.add(ty) }
            return
        }
        for (arg in Args(ty)) { CollectGenerics(arg, result) }
    }

    private func TypeName(ty: ChirTypeId): String {
        let row = types.ReadType(ty)
        let kind = arenaClosureTypeKinds[Int64(row.kind)]
        let mode = if (row.modal == 1) { " @local?" } else if (row.modal == 2) { " @local!" } else { "" }
        let args = Args(ty)
        let name = match (kind) {
            case TypeKind.TYPE_GENERIC => "Generic-" + Name(row.nameId)
            case TypeKind.TYPE_REFTYPE => TypeName(args[0]) + "&"
            case TypeKind.TYPE_TUPLE => "Tuple(" + String.join(args.map(TypeName), delimiter: ",") + ")"
            case TypeKind.TYPE_FUNC =>
                let params = args[0..args.size - 1].map(TypeName)
                let variadic = if ((row.flags & 3) == 3) { AppendArrays(params, ["..."]) } else { params }
                let text = "(" + String.join(variadic, delimiter: ", ") + ") -> " + TypeName(args[args.size - 1])
                if ((row.flags & 2) != 0) { "CFunc<" + text + ">" } else { text }
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT =>
                TypeKindName(kind) + "-" + DefinitionName(row) +
                    (if (args.size == 0) { "" } else { "<" + String.join(args.map(TypeName), delimiter: ", ") + ">" })
            case TypeKind.TYPE_RAWARRAY =>
                var name = TypeName(args[0])
                for (_ in 0..row.auxBits) { name = "RawArray<" + name + ">" }
                name
            case TypeKind.TYPE_VARRAY => "VArray<" + TypeName(args[0]) + ", $" + row.auxBits.toString() + ">"
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_BOXTYPE => TypeKindName(kind) + "<" + TypeName(args[0]) + ">"
            case _ => TypeKindName(kind)
        }
        return name + mode
    }

    private func HasCopyableInterface(ty: ChirTypeId): Bool {
        let row = types.ReadType(StripRefs(ty))
        if (row.kind != ccClassKind) { return false }
        let def = types.ReadDefinition(row.defId)
        if (Name(def.packageName) == "std.core" && Name(def.sourceName) == "Copyable") { return true }
        for (parent in Decls(def.parents)) {
            if (parent != def.superClass && HasCopyableInterface(parent)) { return true }
        }
        return false
    }

    private func CopyableStructExtensions(): HashSet<DefId> {
        if (let Some(defs) <- copyableStructExtensions) { return defs }
        let defs = HashSet<DefId>()
        // CR01 carries extension rows separately from the extended definitions.
        for (id in 0..types.DefinitionCount()) {
            let extension = types.ReadDefinition(id)
            if (extension.kind != 3 || extension.extendedType == ARENA_INVALID_ID) { continue }
            let target = types.ReadType(extension.extendedType)
            if (target.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { continue }
            for (parent in Decls(extension.parents)) {
                if (HasCopyableInterface(parent)) { defs.add(target.defId); break }
            }
        }
        copyableStructExtensions = Some(defs)
        return defs
    }

    // Match Type.IsCopyable using the arena's type and declaration rows.
    private func IsCopyable(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        let kind = arenaClosureTypeKinds[Int64(row.kind)]
        if (row.kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) &&
            row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { return true }
        match (kind) {
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING | TypeKind.TYPE_VOID | TypeKind.TYPE_VARRAY => return true
            case TypeKind.TYPE_TUPLE =>
                for (arg in Args(ty)) { if (!IsCopyable(arg)) { return false } }
                return true
            case TypeKind.TYPE_STRUCT =>
                let def = types.ReadDefinition(row.defId)
                if (def.isCStruct) { return true }
                for (parent in Decls(def.parents)) { if (HasCopyableInterface(parent)) { return true } }
                for (parent in Decls(def.extendInterfaces)) { if (HasCopyableInterface(parent)) { return true } }
                return CopyableStructExtensions().contains(row.defId)
            case TypeKind.TYPE_GENERIC =>
                for (i in 0..row.auxLen) { if (HasCopyableInterface(types.TypeAuxiliary(ty, i))) { return true } }
            case _ => ()
        }
        return false
    }

    private func ReachableAfterAllocation(body: ChirFuncArena, alloc: ExprId, edge: UInt32): HashSet<BlockId> {
        let start = body.ReadValue(body.Operand(alloc, body.FirstSuccessor(alloc) + edge)).meta
        let pending = ArrayList<BlockId>([start])
        let reached = HashSet<BlockId>()
        reached.add(start)
        var i = 0
        while (i < pending.size) {
            let term = body.ReadBlock(pending[i]).lastExpr
            i++
            // A retry starts a new allocation, with its own success and exception paths.
            if (term == ARENA_INVALID_ID || term == alloc) { continue }
            for (j in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let successor = body.ReadValue(body.Operand(term, j)).meta
                if (reached.add(successor)) { pending.add(successor) }
            }
        }
        return reached
    }

    private func ReturnCopyPoints(body: ChirFuncArena, group: GroupId, alloc: ExprId, box: ValId): Array<(ExprId, ValId)> {
        let normal = ReachableAfterAllocation(body, alloc, 0)
        let exceptional = ReachableAfterAllocation(body, alloc, 1)
        let copies = ArrayList<(ExprId, ValId)>()
        var hasBox = ARENA_INVALID_ID
        var boxSlot = ARENA_INVALID_ID
        for (block in Blocks(body, group)) {
            let term = body.ReadBlock(block).lastExpr
            if (!normal.contains(block) || term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.EXIT) {
                continue
            }
            var currentBox = box
            if (exceptional.contains(block)) {
                if (hasBox == ARENA_INVALID_ID) { (hasBox, boxSlot) = TrackReturnBox(body, group, alloc, box) }
                let loc = body.ReadExpr(term).packedLoc
                let flag = Insert(body, block, term, ExprKind.LOAD, [hasBox],
                    ty: types.TypeArgument(ValueType(body, hasBox), 0), loc: loc)
                let copyExit = body.CreateBlock(group)
                let rawExit = body.CreateBlock(group)
                // Keep the copy after all effects in the original exit block.
                body.MoveExpr(term, copyExit)
                currentBox = Insert(body, copyExit, term, ExprKind.LOAD, [boxSlot], ty: ValueType(body, box), loc: loc)
                body.AppendExpr(rawExit, ExprKind.EXIT, [], loc: loc)
                body.AppendExpr(block, ExprKind.BRANCH, [flag, body.ReadBlock(copyExit).value,
                    body.ReadBlock(rawExit).value], payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))], loc: loc)
            }
            copies.add((term, currentBox))
        }
        return copies.toArray()
    }

    private func TrackReturnBox(body: ChirFuncArena, group: GroupId, alloc: ExprId, box: ValId): (ValId, ValId) {
        let allocBlock = body.ReadLink(alloc).parent
        let loc = body.ReadExpr(alloc).packedLoc
        let originalEntry = body.ReadGroup(group).entry
        let entryRow = body.ReadBlock(originalEntry)
        // Allocate the slots once even when a backedge targets the original entry.
        let entry = if (entryRow.predLen == 0) { originalEntry } else {
            let preheader = body.CreateBlock(group)
            body.SetGroupEntry(group, preheader)
            body.AppendExpr(preheader, ExprKind.GOTO, [entryRow.value], loc: loc)
            preheader
        }
        let boolType = MakeType(UInt8(TypeKindIndex(TypeKind.TYPE_BOOLEAN)), [])
        let firstEntry = body.ReadBlock(entry).firstExpr
        let hasBox = Insert(body, entry, firstEntry, ExprKind.ALLOCATE, [],
            ty: Ref(boolType), payload: [UInt64(boolType)], loc: loc)
        // Both lowerers initialize an allocated reference slot to null.
        let boxType = ValueType(body, box)
        let boxSlot = Insert(body, entry, firstEntry, ExprKind.ALLOCATE, [],
            ty: Ref(boxType), payload: [UInt64(boxType)], loc: loc)
        // Reset for each attempt, including a retry after a successful allocation.
        let clear = BoolConstant(body, allocBlock, alloc, boolType, false, loc)
        Insert(body, allocBlock, alloc, ExprKind.STORE, [clear, hasBox], loc: loc)
        let first = body.FirstSuccessor(alloc)
        let normal = body.Operand(alloc, first)
        let successor = body.ReadValue(normal).meta
        let row = body.ReadBlock(successor)
        let success = if (row.predLen > 1 || normal == body.Operand(alloc, first + 1)) {
            let edge = body.CreateBlock(group)
            body.ReplaceSuccessor(alloc, 0, edge)
            body.AppendExpr(edge, ExprKind.GOTO, [normal], loc: loc)
            edge
        } else { successor }
        let firstSuccess = body.ReadBlock(success).firstExpr
        Insert(body, success, firstSuccess, ExprKind.STORE, [box, boxSlot], loc: loc)
        let set = BoolConstant(body, success, firstSuccess, boolType, true, loc)
        Insert(body, success, firstSuccess, ExprKind.STORE, [set, hasBox], loc: loc)
        return (hasBox, boxSlot)
    }

    private func BoolConstant(body: ChirFuncArena, block: BlockId, before: ExprId, ty: ChirTypeId, value: Bool,
        loc: UInt64): ValId {
        var row = ConstSlot()
        row.kind = UInt8(LiteralKindIndex(LiteralKind.BOOL))
        row.typeId = ty
        row.bits = if (value) { 1u64 } else { 0u64 }
        let literal = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternConstant(row))
        return Insert(body, block, before, ExprKind.CONSTANT, [literal], ty: ty, loc: loc)
    }

    private func BoxMutableCapture(body: ChirFuncArena, capture: ValId): ValId {
        let row = body.ReadValue(capture)
        let ty = row.typeId
        if (ArenaValueTag(capture) != ARENA_LOCAL || types.ReadType(ty).kind != ccRefKind ||
            row.defExpr == ARENA_INVALID_ID) { return capture }
        let alloc = row.defExpr
        let op = ArenaKind(body, alloc)
        if (op != ExprKind.ALLOCATE && op != ExprKind.TRY_ALLOCATE) { return capture }
        let valueType = types.TypeArgument(ty, 0)
        let kind = types.ReadType(valueType).kind
        if (kind == ccClassKind || kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))) { return capture }
        let name = "$Captured_" + TypeName(valueType)
        let visible = ArrayList<ChirTypeId>()
        CollectGenerics(valueType, visible)
        let def = if (let Some(existing) <- classes.get(name)) { existing } else {
            let id = AddClass(name, visible.toArray(), object, ClosureClassKind.CAPTURED_BOX)
            AddMember(id, "value", valueType)
            if (HasModalType(valueType)) { defFlags[Int64(id)] |= ccDefFlagModalBox }
            id
        }
        let block = body.ReadLink(alloc).parent
        let underlying = StripRefs(valueType)
        let modal = types.ReadType(underlying).modal
        let mode = if (modal != 0 && !IsCopyable(underlying)) { modal } else { 0u8 }
        let classTy = ClassType(def, visible.toArray(), mode: mode)
        let loc = body.ReadExpr(alloc).packedLoc
        let box = if (op == ExprKind.TRY_ALLOCATE) {
            // Keep the existing success and exception edges on the boxed allocation.
            body.UpdateValueType(capture, Ref(classTy))
            body.SetExprPayload(alloc, [UInt64(classTy)])
            capture
        } else {
            let box = Insert(body, block, alloc, ExprKind.ALLOCATE, [], ty: Ref(classTy),
                payload: [UInt64(classTy)], loc: loc, valueMeta: 0)
            let (nameId, sourceName) = body.ValueNames(capture)
            body.SetValueMetadata(box, Ref(classTy), 0, 0, name: nameId, sourceName: sourceName)
            box
        }
        for (user in Users(body, capture)) {
            let parent = body.ReadLink(user).parent
            if (ArenaKind(body, user) == ExprKind.STORE && body.Operand(user, 1) == capture &&
                body.Operand(user, 0) != capture) {
                Rewrite(body, user, ExprKind.STORE_ELEMENT_REF, [body.Operand(user, 0), box], [0u64])
            } else {
                let field = Insert(body, parent, user, ExprKind.GET_ELEMENT_REF, [box], ty: ty, payload: [0u64])
                ReplaceOperands(body, user, capture, field)
            }
        }
        let group = body.ReadBlock(block).group
        let groupRow = body.ReadGroup(group)
        if (groupRow.returnValue == capture) {
            let slot = if (op == ExprKind.TRY_ALLOCATE) {
                let slot = Insert(body, block, alloc, ExprKind.ALLOCATE, [], ty: ty, payload: [UInt64(valueType)], loc: loc)
                body.SetGroupParameters(group, Ids(body, ArenaSpan(start: groupRow.paramStart, len: groupRow.paramLen)),
                    returnValue: slot)
                slot
            } else { capture }
            let copies = if (op == ExprKind.TRY_ALLOCATE) { ReturnCopyPoints(body, group, alloc, box) }
                else { Expressions(body, group).map({ point => (point, box) }) }
            for ((point, currentBox) in copies) {
                if (op == ExprKind.ALLOCATE && ArenaKind(body, point) != ExprKind.EXIT) { continue }
                let parent = body.ReadLink(point).parent
                let loc = body.ReadExpr(point).packedLoc
                let field = Insert(body, parent, point, ExprKind.GET_ELEMENT_REF, [currentBox], ty: ty,
                    payload: [0u64], loc: loc)
                let current = Insert(body, parent, point, ExprKind.LOAD, [field], ty: valueType, loc: loc)
                Insert(body, parent, point, ExprKind.STORE, [current, slot], loc: loc)
            }
        } else if (op == ExprKind.ALLOCATE) { body.RemoveExpr(alloc) }
        return box
    }

    private func ConvertGlobalUsesAndScanLambdas(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        skipOriginal: Array<Bool>, hasLambda: Array<Bool>): Unit {
        let countInt = Int64(count)
        let eligibleGlobal = Array<Bool>(countInt, repeat: false)
        for (fn in 0..count) {
            let row = types.ReadFunction(fn)
            if (!row.isCFFIWrapper && !row.isClosureConversionFunc && IsCJFunction(row.signature)) {
                eligibleGlobal[Int64(fn)] = true
            }
        }
        let scanCount = min(countInt, bodies.size)
        let perBodyUses = Array<Option<ArrayList<(FuncId, ExprId)>>>(scanCount, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { ownerIdx =>
                let body = bodies[ownerIdx] ?? return
                let skip = skipOriginal[ownerIdx]
                var foundLambda = false
                var uses: Option<ArrayList<(FuncId, ExprId)>> = None
                let exprCount = body.ExprCount()
                for (expr in 0..exprCount) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (!skip && kind == ccLambdaKind) { foundLambda = true }
                    let firstSucc = body.FirstSuccessor(expr)
                    let start = if (IsDirectCallCode(kind) || IsDispatchCode(kind)) { 1u32 } else { 0u32 }
                    if (start >= firstSucc) { continue }
                    for (i in start..firstSucc) {
                        let value = body.Operand(expr, i)
                        if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                        let fn = body.ReadValue(value).meta
                        if (fn < count && eligibleGlobal[Int64(fn)]) {
                            let list = if (let Some(existing) <- uses) { existing } else {
                                let created = ArrayList<(FuncId, ExprId)>()
                                uses = Some(created)
                                created
                            }
                            list.add((fn, expr))
                        }
                    }
                }
                if (foundLambda) { hasLambda[ownerIdx] = true }
                if (uses.isSome()) { perBodyUses[ownerIdx] = uses }
            })
        })
        let usesByFunction = Array<Option<ArrayList<(FuncId, ExprId)>>>(countInt, repeat: None)
        for (ownerIdx in 0..scanCount) {
            if (let Some(list) <- perBodyUses[ownerIdx]) {
                let owner = UInt32(ownerIdx)
                for ((fn, expr) in list) {
                    let fnIdx = Int64(fn)
                    let bucket = if (let Some(existing) <- usesByFunction[fnIdx]) { existing } else {
                        let created = ArrayList<(FuncId, ExprId)>()
                        usesByFunction[fnIdx] = Some(created)
                        created
                    }
                    bucket.add((owner, expr))
                }
            }
        }
        var anyConverted = false
        for (fn in 0..count) {
            if (let Some(uses) <- usesByFunction[Int64(fn)]) {
                let row = types.ReadFunction(fn)
                var converted = false
                var prevOwner = ARENA_INVALID_ID
                var prevExpr = ARENA_INVALID_ID
                for ((owner, expr) in uses) {
                    if (owner == prevOwner && expr == prevExpr) { continue }
                    prevOwner = owner
                    prevExpr = expr
                    let body = bodies[Int64(owner)].getOrThrow()
                    if (body.IsDeleted(expr)) { continue }
                    let kind = ArenaKind(body, expr)
                    var closure = ARENA_INVALID_ID
                    for (i in 0..body.FirstSuccessor(expr)) {
                        let value = body.Operand(expr, i)
                        if (IsDirectOperand(body, expr, i) || ArenaValueTag(value) != ARENA_FUNCTION ||
                            body.ReadValue(value).meta != fn) { continue }
                        EnsureUnfrozen(body)
                        if (closure == ARENA_INVALID_ID) { closure = WrapGlobalFunction(body, expr, fn, value) }
                        converted = true
                        anyConverted = true
                        if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                            body.ReplaceUses(body.ReadExpr(expr).result, closure)
                            body.RemoveExpr(expr)
                            break
                        }
                        body.ReplaceOperand(expr, i, closure)
                    }
                }
                if (converted) { RecordChange(row) }
            }
        }
        if (anyConverted) { pkg.MarkGlobalUsesDirty() }
    }

    private func WrapGlobalFunction(body: ChirFuncArena, user: ExprId, fn: FuncId, value: ValId): ValId {
        let row = types.ReadFunction(fn)
        let sig = ValueType(body, value)
        let visible = VisibleGenerics(fn)
        let owner = row.owner
        let def = if (let Some(existing) <- globalEnvs.get(fn)) { existing } else {
            let (env, mapping) = ImplClass(Mangled(Name(row.name), "$Cf"), sig, visible, fn)
            let inst = Decls(types.ReadDefinition(env).genericParams)
            let functionArgs = inst[inst.size - Int64(row.genericParams.len)..inst.size]
            let concrete = MonomorphizedOwnerType(row)
            let thisType = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else if (concrete != ARENA_INVALID_ID) {
                concrete
            } else {
                let outer = types.ReadDefinition(owner)
                Substitute(if (outer.kind == 3) { outer.extendedType } else { outer.typeId }, mapping)
            }
            // Forwarders to package-local targets must not be merged across packages.
            let isLocal = pkg.FunctionLinkTypeInfo(fn) == BasicLinkage.INTERNAL
            let name = StripGlobal(Name(row.name))
            let wrapperName = if (isLocal) { name + "$P" + PackageSymbolTag() } else { name }
            let wrapperLinkage = if (isLocal) { Linkage.INTERNAL } else { Linkage.LINKONCE_ODR }
            MakeOverrides(env, fn, Substitute(sig, mapping), functionArgs, false, thisType, wrapperName,
                wrapperLinkage: wrapperLinkage)
            globalEnvs[fn] = env
            env
        }
        let instantiate = ArenaKind(body, user) == ExprKind.GET_INSTANTIATE_VALUE
        let args = if (instantiate) { Ids(body, ArenaSpan.Unpack(Word(body, user, 0))) } else { Array<ChirTypeId>() }
        let actual = GlobalInstantiation(row, visible, args)
        let view = if (instantiate) { ValueType(body, body.ReadExpr(user).result) } else { sig }
        let env = AllocateEnv(body, user, def, actual, [], types.ReadType(view).modal)
        return ClosureView(body, user, env, view)
    }

    private func BindPattern(pattern: ChirTypeId, actual: ChirTypeId,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Unit {
        let row = types.ReadType(pattern)
        if (row.kind == ccGenericKind) {
            if (!bindings.contains(pattern)) { bindings[pattern] = actual }
            return
        }
        let other = types.ReadType(actual)
        if (row.kind != other.kind || row.defId != other.defId || row.argLen != other.argLen) { return }
        for (i in 0..row.argLen) { BindPattern(types.TypeArgument(pattern, i), types.TypeArgument(actual, i), bindings) }
    }

    private func GlobalInstantiation(fn: FuncSlot, visible: Array<ChirTypeId>, args: Array<ChirTypeId>): Array<ChirTypeId> {
        if (fn.owner == ARENA_INVALID_ID || args.size == 0 || !HasVisibleOwnerGenerics(fn)) {
            return InstantiateTail(visible, args)
        }
        let owner = types.ReadDefinition(fn.owner)
        if (owner.kind != 3 || owner.extendedType == ARENA_INVALID_ID) { return InstantiateTail(visible, args) }
        let patterns = Args(owner.extendedType)
        let binders = HashMap<ChirTypeId, ChirTypeId>()
        let outerCount = args.size - min(Int64(fn.genericParams.len), args.size)
        for (i in 0..min(patterns.size, outerCount)) { BindPattern(patterns[i], args[i], binders) }
        let actual = InstantiateTail(visible, args[outerCount..args.size])
        for (i in 0..Int64(owner.genericParams.len)) { actual[i] = Substitute(visible[i], binders) }
        return actual
    }

    private func IsReferenceABI(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        return row.kind == ccRefKind || row.kind == ccGenericKind || IsCJFunction(ty)
    }

    private func BoxRef(ty: ChirTypeId): ChirTypeId {
        if (types.ReadType(ty).kind == ccRefKind) { ty } else { Ref(MakeType(ccBoxKind, [ty])) }
    }

    private func ConvertABIValue(body: ChirFuncArena, block: BlockId, before: ExprId, value: ValId,
        expected: ChirTypeId): ValId {
        let actual = ValueType(body, value)
        if (actual == expected) { return value }
        let actualRow = types.ReadType(actual)
        let expectedRow = types.ReadType(expected)
        let kind = if (expectedRow.kind == ccGenericKind) { ExprKind.CAST_TO_GENERIC }
            else if (actualRow.kind == ccGenericKind) { ExprKind.CAST_TO_CONCRETE }
            else if (expectedRow.kind == ccRefKind && types.ReadType(types.TypeArgument(expected, 0)).kind == ccBoxKind) { ExprKind.BOX }
            else if (actualRow.kind == ccRefKind && types.ReadType(types.TypeArgument(actual, 0)).kind == ccBoxKind) { ExprKind.UNBOX_TO_VALUE }
            else { ExprKind.CLASS_STATIC_CAST }
        return Insert(body, block, before, kind, [value], ty: expected)
    }

    private func CreateMethodBody(method: FuncId): (ChirFuncArena, BlockId, Array<ValId>, ChirTypeId, ValId) {
        let (body, root, entry) = NewBody(method)
        let args = Args(types.ReadFunction(method).signature)
        let ret = args[args.size - 1]
        let params = Array<ValId>(args.size - 1, { i => body.CreateValue(ARENA_PARAMETER, args[i], meta: UInt32(i)) })
        let slot = Insert(body, entry, ARENA_INVALID_ID, ExprKind.ALLOCATE, [], ty: Ref(ret),
            payload: [UInt64(ret)], valueMeta: 1u32)
        body.SetGroupParameters(root, params, returnValue: slot)
        return (body, entry, params, ret, slot)
    }

    private func Return(body: ChirFuncArena, entry: BlockId, value: ValId, slot: ValId): Unit {
        Insert(body, entry, ARENA_INVALID_ID, ExprKind.STORE, [value, slot])
        Insert(body, entry, ARENA_INVALID_ID, ExprKind.EXIT, [])
        pkg.AddFunctionBody(body.FunctionId(), body)
    }

    private func MakeOverrides(def: DefId, target: FuncId, sig: ChirTypeId, inst: Array<ChirTypeId>, hasEnv: Bool,
        thisType: ChirTypeId, name: String, wrapperLinkage!: Linkage): Unit {
        let source = types.ReadFunction(target)
        let attrs = ArrayList<Attribute>([Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.PUBLIC, Attribute.NO_DEBUG_INFO])
        if (ArenaHasAttr((source.attrBits, source.attrHigh), Attribute.CONST)) { attrs.add(Attribute.CONST) }
        let data = Args(sig)
        let params = data[0..data.size - 1]
        let ret = data[data.size - 1]
        let env = Ref(types.ReadDefinition(def).typeId)
        let prefix = Mangled(name, "_CC")
        let genericParams = params.map({ ty => if (IsReferenceABI(ty)) { ty } else { BoxRef(ty) } })
        let genericRet = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
        let generic = NewFunction(prefix + "$g", types.strings.Intern(ccGenericMethod),
            FunctionType(AppendArrays([env], genericParams), genericRet), attrs.toArray(), owner: def,
            linkage: Some(wrapperLinkage))
        Forward(generic, target, params, ret, inst, hasEnv, thisType)
        if (!HasGenerics(sig)) {
            let specialized = NewFunction(prefix + "$i", types.strings.Intern(ccInstMethod),
                FunctionType(AppendArrays([env], params), ret), attrs.toArray(), owner: def,
                linkage: Some(wrapperLinkage))
            Forward(specialized, target, params, ret, inst, hasEnv, thisType)
        }
    }

    private func Forward(method: FuncId, target: FuncId, argTypes: Array<ChirTypeId>, resultType: ChirTypeId,
        inst: Array<ChirTypeId>, hasEnv: Bool, thisType: ChirTypeId): Unit {
        let (body, entry, params, ret, slot) = CreateMethodBody(method)
        let callee = FuncRef(body, target)
        let args = Array<ValId>(argTypes.size, { i =>
            ConvertABIValue(body, entry, ARENA_INVALID_ID, params[i + 1], argTypes[i])
        })
        let operands = AppendArrays(if (hasEnv) { [callee, params[0]] } else { [callee] }, args)
        let called = Insert(body, entry, ARENA_INVALID_ID, ExprKind.APPLY, operands, ty: resultType,
            payload: [body.StoreIds(inst).Pack(), UInt64(thisType), 0u64])
        let result = ConvertABIValue(body, entry, ARENA_INVALID_ID, called, ret)
        Return(body, entry, result, slot)
    }

    private func ConvertType(ty: ChirTypeId, concrete!: Bool = true): ChirTypeId {
        if (ty == ARENA_INVALID_ID) { return ty }
        let idx = Int64(ty)
        let cache = if (concrete) { specializedCache } else { convertedCache }
        if (idx < cache.size) {
            let cached = cache[idx]
            if (cached != ARENA_INVALID_ID) { return cached }
        }
        let row = types.ReadType(ty)
        var result = ty
        if (IsCJFunction(ty)) {
            let def = if (concrete) { Base(ty) } else { GenericBase(ty) }
            let args = if (types.ReadDefinition(def).genericParams.len == 0) { Array<ChirTypeId>() }
                else { Args(ty).map({ arg => WithMode(ConvertType(arg, concrete: false), 0) }) }
            result = Ref(ClassType(def, args, mode: row.modal))
        } else if (row.argLen != 0) {
            let childConcrete = concrete && row.kind == ccRefKind
            var changed = false
            for (i in 0..row.argLen) {
                let arg = types.TypeArgument(ty, i)
                if (ConvertType(arg, concrete: childConcrete) != arg) { changed = true; break }
            }
            if (changed) {
                let updated = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    ConvertType(types.TypeArgument(ty, UInt32(i)), concrete: childConcrete)
                })
                result = types.InternType(row, updated)
            }
        }
        while (cache.size <= idx) { cache.add(ARENA_INVALID_ID) }
        cache[idx] = result
        return result
    }

    private func ConvertSignature(ty: ChirTypeId, genericMethod!: Bool = false): ChirTypeId {
        if (ty == ARENA_INVALID_ID) { return ty }
        let idx = Int64(ty)
        let cache = if (genericMethod) { sigGenericCache } else { sigNormalCache }
        if (idx < cache.size) {
            let cached = cache[idx]
            if (cached != ARENA_INVALID_ID) { return cached }
        }
        let row = types.ReadType(ty)
        var result = ty
        if (row.argLen != 0) {
            var changed = false
            for (i in 0..row.argLen) {
                let arg = types.TypeArgument(ty, i)
                let c = !(genericMethod && i + 1 < row.argLen && IsCJFunction(arg))
                if (ConvertType(arg, concrete: c) != arg) { changed = true; break }
            }
            if (changed) {
                let updated = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    let arg = types.TypeArgument(ty, UInt32(i))
                    ConvertType(arg, concrete: !(genericMethod && UInt32(i) + 1 < row.argLen && IsCJFunction(arg)))
                })
                result = types.InternType(row, updated)
            }
        }
        while (cache.size <= idx) { cache.add(ARENA_INVALID_ID) }
        cache[idx] = result
        return result
    }

    private func ConvertInstructionsParallel(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        skip: Array<Bool>): Unit {
        let countInt = min(Int64(count), bodies.size)
        let indirectCalls = Array<Option<ArrayList<ExprId>>>(countInt, repeat: None)
        let castRewrites = Array<Option<ArrayList<PreparedCastRewrite>>>(countInt, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(countInt, { id =>
                if (skip[id]) { return }
                let body = bodies[id] ?? return
                var calls: Option<ArrayList<ExprId>> = None
                var casts: Option<ArrayList<PreparedCastRewrite>> = None
                let exprCount = body.ExprCount()
                for (expr in 0..exprCount) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (kind == ccApplyKind || kind == ccTryApplyKind) {
                        let callee = body.Operand(expr, 0)
                        if (ArenaValueTag(callee) == ARENA_FUNCTION) { continue }
                        let original = ValueType(body, callee)
                        if (!IsCJFunction(StripRefs(original)) && !IsClosureClass(original)) { continue }
                        let list = if (let Some(existing) <- calls) { existing } else {
                            let created = ArrayList<ExprId>()
                            calls = Some(created)
                            created
                        }
                        list.add(expr)
                        continue
                    }
                    if (kind != ccCastKind && kind != ccBoxExprKind && kind != ccUnboxExprKind) { continue }
                    let sourceType = ValueType(body, body.Operand(expr, 0))
                    let targetType = ValueType(body, row.result)
                    let source = IsCJFunction(sourceType) || IsClosureValue(sourceType)
                    let target = IsCJFunction(targetType) || IsClosureValue(targetType)
                    let replacement = if (kind == ccCastKind) {
                        if (target && !source) { Some(ExprKind.BOX) }
                        else if (source && !target) { Some(ExprKind.UNBOX_TO_VALUE) }
                        else { None<ExprKind> }
                    } else if (kind == ccBoxExprKind) {
                        if (source) { Some(ExprKind.CLASS_STATIC_CAST) } else { None<ExprKind> }
                    } else {
                        if (target) { Some(ExprKind.CLASS_STATIC_CAST) } else { None<ExprKind> }
                    }
                    if (let Some(rep) <- replacement) {
                        let list = if (let Some(existing) <- casts) { existing } else {
                            let created = ArrayList<PreparedCastRewrite>()
                            casts = Some(created)
                            created
                        }
                        list.add(PreparedCastRewrite(expr, rep))
                    }
                }
                if (calls.isSome()) { indirectCalls[id] = calls }
                if (casts.isSome()) { castRewrites[id] = casts }
            })
        })
        let preparedCalls = Array<Option<ArrayList<PreparedIndirectCall>>>(countInt, repeat: None)
        let editIds = ArrayList<Int64>()
        for (id in 0..countInt) {
            if (let Some(calls) <- indirectCalls[id]) {
                let body = bodies[id].getOrThrow()
                let prepared = ArrayList<PreparedIndirectCall>(calls.size)
                for (expr in calls) {
                    let kind = body.ReadExpr(expr).kind
                    let result = body.ReadExpr(expr).result
                    let callee = body.Operand(expr, 0)
                    let original = ValueType(body, callee)
                    let closure = ConvertType(original)
                    if (!IsClosureClass(closure)) { continue }
                    var parent = StripRefs(closure)
                    var def = types.ReadDefinition(types.ReadType(parent).defId)
                    while (!ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.ABSTRACT)) {
                        parent = Parent(parent)
                        def = types.ReadDefinition(types.ReadType(parent).defId)
                    }
                    if (IsCJFunction(original) && HasGenerics(original) && types.ReadType(parent).argLen != 0) {
                        let args = Array<ChirTypeId>(Int64(body.FirstSuccessor(expr)), { i =>
                            if (i + 1 == Int64(body.FirstSuccessor(expr))) { ValueType(body, result) }
                            else { ValueType(body, body.Operand(expr, UInt32(i + 1))) }
                        })
                        let old = Args(parent)
                        parent = ClassType(types.ReadType(parent).defId,
                            Array<ChirTypeId>(old.size, { i => if (HasGenerics(old[i])) { ConvertType(args[i], concrete: false) } else { old[i] } }),
                            mode: types.ReadType(parent).modal)
                    }
                    let method = types.DeclarationIdAt(def.methods, 0)
                    let invoke = if (kind == ccApplyKind) { ExprKind.INVOKE } else { ExprKind.TRY_INVOKE }
                    prepared.add(PreparedIndirectCall(expr, invoke, method, parent))
                }
                if (!prepared.isEmpty()) { preparedCalls[id] = Some(prepared) }
            }
            if (preparedCalls[id].isSome() || castRewrites[id].isSome()) { editIds.add(id) }
        }
        if (editIds.isEmpty()) { return }
        let editArr = editIds.toArray()
        let overflow = UInt64(OverflowStrategyIndex(OverflowStrategy.NA))
        types.WithReadOnlyTypes({ =>
            RunParallel(editArr.size, { k =>
                let id = editArr[k]
                let body = bodies[id].getOrThrow()
                EnsureUnfrozen(body)
                let callsOpt = preparedCalls[id]
                let castsOpt = castRewrites[id]
                let callsLen = if (let Some(c) <- callsOpt) { c.size } else { 0 }
                let castsLen = if (let Some(c) <- castsOpt) { c.size } else { 0 }
                var ci = 0
                var ki = 0
                while (ci < callsLen || ki < castsLen) {
                    let takeCall = if (ci < callsLen && ki < castsLen) {
                        callsOpt.getOrThrow()[ci].expr < castsOpt.getOrThrow()[ki].expr
                    } else { ci < callsLen }
                    if (takeCall) {
                        let item = callsOpt.getOrThrow()[ci]
                        ci++
                        Rewrite(body, item.expr, item.invokeKind,
                            AppendArrays([FuncRef(body, item.method)], Operands(body, item.expr)),
                            [0u64, UInt64(item.parent), overflow, 1u64, 0u64])
                    } else {
                        let item = castsOpt.getOrThrow()[ki]
                        ki++
                        Rewrite(body, item.expr, item.replacement, Operands(body, item.expr), [])
                    }
                }
            })
        })
    }

    private func ConvertGlobals(): Unit {
        for (id in 0..types.GlobalCount()) {
            var row = types.ReadGlobal(id)
            row.typeId = ConvertType(row.typeId)
            if (row.initializerKind == 1) {
                var constant = types.ReadConstant(row.initializer)
                constant.typeId = ConvertType(constant.typeId)
                row.initializer = types.InternConstant(constant)
            }
            types.SetGlobal(id, row)
        }
    }

    private func ConvertDeclTypesSpan(span: ArenaSpan): ArenaSpan {
        if (span.len == 0) { return span }
        var changed = false
        for (i in 0..span.len) {
            let ty = types.DeclarationIdAt(span, i)
            if (ConvertType(ty) != ty) { changed = true; break }
        }
        if (!changed) { return span }
        let updated = Array<UInt32>(Int64(span.len), { i => ConvertType(types.DeclarationIdAt(span, UInt32(i))) })
        return types.StoreDeclarationIds(updated)
    }

    private func ConvertDeclarations(): Unit {
        while (normalizedFunctions < types.FunctionCount() || normalizedDefinitions < types.DefinitionCount() ||
            normalizedGenerics < types.TypeCount()) {
            while (normalizedFunctions < types.FunctionCount()) {
                let funcId = normalizedFunctions
                var row = types.ReadFunction(funcId)
                let newSig = ConvertSignature(row.signature, genericMethod: row.sourceName == genericMethodName)
                let newSrcSig = ConvertSignature(row.sourceSignature)
                if (newSig != row.signature || newSrcSig != row.sourceSignature) {
                    row.signature = newSig
                    row.sourceSignature = newSrcSig
                    types.SetFunction(funcId, row)
                }
                normalizedFunctions++
            }
            while (normalizedDefinitions < types.DefinitionCount()) {
                let defId = normalizedDefinitions
                var row = types.ReadDefinition(defId)
                if (!ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    let oldSuper = row.superClass
                    let oldExt = row.extendedType
                    let oldParents = row.parents
                    let oldExtIfaces = row.extendInterfaces
                    let oldCtors = row.constructors
                    let oldVtables = row.vtables
                    row.superClass = ConvertType(row.superClass)
                    row.extendedType = ConvertType(row.extendedType)
                    row.parents = ConvertDeclTypesSpan(row.parents)
                    row.extendInterfaces = ConvertDeclTypesSpan(row.extendInterfaces)
                    for (i in 0..row.members.len) {
                        let member = types.DeclarationIdAt(row.members, i)
                        let oldTy = types.ReadMember(member).typeId
                        let newTy = ConvertType(oldTy)
                        if (newTy != oldTy) { types.UpdateMemberType(member, newTy) }
                    }
                    if (row.constructors.len != 0) {
                        var ctorChanged = false
                        let ctors = Array<UInt32>(Int64(row.constructors.len), repeat: 0u32)
                        for (i in 0..row.constructors.len) {
                            let ctor = types.DeclarationIdAt(row.constructors, i)
                            var constructor = types.ReadEnumConstructor(ctor)
                            let signature = ConvertSignature(constructor.signature)
                            let payloads = ConvertDeclTypesSpan(constructor.payloadTypes)
                            if (signature == constructor.signature &&
                                payloads.start == constructor.payloadTypes.start &&
                                payloads.len == constructor.payloadTypes.len) {
                                ctors[Int64(i)] = ctor
                            } else {
                                ctorChanged = true
                                constructor.signature = signature
                                constructor.payloadTypes = payloads
                                let id = types.AddEnumConstructor(constructor)
                                if (let Some(extra) <- pkg.wireMetadata.ctors.get(ctor)) { pkg.wireMetadata.ctors[id] = extra }
                                ctors[Int64(i)] = id
                            }
                        }
                        if (ctorChanged) { row.constructors = types.StoreDeclarationIds(ctors) }
                    }
                    if (row.vtables.len != 0) {
                        var vtChanged = false
                        let vts = Array<UInt32>(Int64(row.vtables.len), repeat: 0u32)
                        for (i in 0..row.vtables.len) {
                            let vt = types.DeclarationIdAt(row.vtables, i)
                            let convertedVt = ConvertVTable(vt)
                            if (convertedVt != vt) { vtChanged = true }
                            vts[Int64(i)] = convertedVt
                        }
                        if (vtChanged) { row.vtables = types.StoreDeclarationIds(vts) }
                    }
                    if (row.superClass != oldSuper || row.extendedType != oldExt ||
                        row.parents.start != oldParents.start || row.extendInterfaces.start != oldExtIfaces.start ||
                        row.constructors.start != oldCtors.start || row.vtables.start != oldVtables.start) {
                        types.SetDefinition(defId, row)
                    }
                }
                normalizedDefinitions++
            }
            while (normalizedGenerics < types.TypeCount()) {
                let typeId = normalizedGenerics
                let row = types.ReadType(typeId)
                if (row.kind == ccGenericKind && row.auxLen != 0) {
                    var changed = false
                    for (i in 0..row.auxLen) {
                        let bound = types.TypeAuxiliary(typeId, i)
                        if (ConvertType(bound, concrete: false) != bound) { changed = true; break }
                    }
                    if (changed) {
                        let bounds = Array<ChirTypeId>(Int64(row.auxLen), { i => ConvertType(types.TypeAuxiliary(typeId, UInt32(i)), concrete: false) })
                        types.SetTypeAuxiliary(typeId, bounds)
                    }
                }
                normalizedGenerics++
            }
        }
    }

    private func ConvertVTable(id: UInt32): UInt32 {
        var table = types.ReadVTable(id)
        let parent = ConvertType(table.parent)
        var changed = parent != table.parent
        table.parent = parent
        let methods = ArrayList<UInt32>(Int64(table.methods.len))
        for (i in 0..table.methods.len) {
            let slot = types.DeclarationIdAt(table.methods, i)
            var row = types.ReadVirtualMethod(slot)
            let sig = ConvertSignature(row.signature)
            let original = ConvertSignature(row.originalType, genericMethod: row.name == genericMethodName)
            let mParent = ConvertType(row.parent)
            let ret = ConvertType(row.returnType)
            if (sig == row.signature && original == row.originalType && mParent == row.parent && ret == row.returnType) {
                methods.add(slot)
                continue
            }
            changed = true
            row.signature = sig
            row.originalType = original
            row.parent = mParent
            row.returnType = ret
            methods.add(types.AddVirtualMethod(row))
        }
        if (!changed) { return id }
        table.methods = types.StoreDeclarationIds(methods.toArray())
        return types.AddVTable(table)
    }

    private func ComputeCJFuncFlags(): Array<UInt8> {
        let typeCount = Int64(types.TypeCount())
        let flags = Array<UInt8>(typeCount, repeat: 0u8)
        let done = Array<Bool>(typeCount, repeat: false)
        func visit(ty: ChirTypeId): UInt8 {
            let idx = Int64(ty)
            if (done[idx]) { return flags[idx] }
            let row = types.ReadType(ty)
            var f = if (row.kind == ccFuncKind && (row.flags & 2) == 0) { ccTypeHasCJFunc } else { 0u8 }
            var argsHave = false
            for (i in 0..row.argLen) {
                let child = types.TypeArgument(ty, i)
                if ((visit(child) & ccTypeHasCJFunc) != 0) { argsHave = true }
            }
            if (argsHave) { f |= ccTypeHasCJFunc | ccTypeArgsHaveCJFunc }
            flags[idx] = f
            done[idx] = true
            return f
        }
        for (ty in 0..types.TypeCount()) {
            if (!done[Int64(ty)]) { visit(ty) }
        }
        return flags
    }

    private func ConvertBodyTypesParallel(): Unit {
        let fnCount = types.FunctionCount()
        let bodies = pkg.SnapshotBodies()
        let scanCount = min(Int64(fnCount), bodies.size)
        let cjFuncFlags = ComputeCJFuncFlags()
        let preSpec = specializedCache.toArray()
        let preConv = convertedCache.toArray()
        let preSigNorm = sigNormalCache.toArray()
        let preSigGen = sigGenericCache.toArray()
        let bodyDirty = Array<Bool>(scanCount, repeat: false)
        let neededTypes = Array<Option<ArrayList<(ChirTypeId, UInt8)>>>(scanCount, repeat: None)
        let literalRetypes = Array<Option<ArrayList<(ValId, ChirTypeId)>>>(scanCount, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { id =>
                let body = bodies[id] ?? return
                let genericMethod = types.ReadFunction(UInt32(id)).sourceName == genericMethodName
                var dirty = false
                var needed: Option<ArrayList<(ChirTypeId, UInt8)>> = None
                var litRetypes: Option<ArrayList<(ValId, ChirTypeId)>> = None
                func recordNeed(ty: ChirTypeId, mode: UInt8): Unit {
                    if (ty == ARENA_INVALID_ID) { return }
                    let idx = Int64(ty)
                    if (mode <= 1u8) {
                        if ((cjFuncFlags[idx] & ccTypeHasCJFunc) == 0) { return }
                        dirty = true
                        let cached = if (mode == 0u8) {
                            idx < preSpec.size && preSpec[idx] != ARENA_INVALID_ID
                        } else {
                            idx < preConv.size && preConv[idx] != ARENA_INVALID_ID
                        }
                        if (!cached) {
                            let list = if (let Some(existing) <- needed) { existing } else {
                                let created = ArrayList<(ChirTypeId, UInt8)>()
                                needed = Some(created)
                                created
                            }
                            list.add((ty, mode))
                        }
                    } else {
                        if ((cjFuncFlags[idx] & ccTypeArgsHaveCJFunc) == 0) { return }
                        dirty = true
                        let cached = if (mode == 2u8) {
                            idx < preSigNorm.size && preSigNorm[idx] != ARENA_INVALID_ID
                        } else {
                            idx < preSigGen.size && preSigGen[idx] != ARENA_INVALID_ID
                        }
                        if (!cached) {
                            let list = if (let Some(existing) <- needed) { existing } else {
                                let created = ArrayList<(ChirTypeId, UInt8)>()
                                needed = Some(created)
                                created
                            }
                            list.add((ty, mode))
                        }
                    }
                }
                for (i in 0..body.ValueCount()) {
                    let value = body.ValueIdAt(i)
                    let row = body.ReadValue(value)
                    let tag = ArenaValueTag(value)
                    if (row.typeId == ARENA_INVALID_ID || (tag == ARENA_LOCAL &&
                        row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
                    match (tag) {
                        case 4 =>
                            let isGen = types.ReadFunction(row.meta).sourceName == genericMethodName
                            recordNeed(row.typeId, if (isGen) { 3u8 } else { 2u8 })
                        case 3 =>
                            if (types.ReadGlobal(row.meta).typeId != row.typeId) { dirty = true }
                        case 2 =>
                            if ((cjFuncFlags[Int64(row.typeId)] & ccTypeHasCJFunc) != 0) {
                                recordNeed(row.typeId, 0u8)
                                let list = if (let Some(existing) <- litRetypes) { existing } else {
                                    let created = ArrayList<(ValId, ChirTypeId)>()
                                    litRetypes = Some(created)
                                    created
                                }
                                list.add((value, row.typeId))
                            }
                        case 1 =>
                            recordNeed(row.typeId, if (genericMethod && IsCJFunction(row.typeId)) { 1u8 } else { 0u8 })
                        case _ => recordNeed(row.typeId, 0u8)
                    }
                }
                for (block in 0..body.BlockCount()) {
                    let span = body.CatchTypes(block)
                    for (k in 0..span.len) { recordNeed(body.IdAt(span, k), 0u8) }
                }
                for (expr in 0..body.ExprCount()) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let span = body.Payload(expr)
                    if (span.len == 0) { continue }
                    let kind = ArenaExprKind(row.kind)
                    match (ArenaOpcodePayload(kind)) {
                        case ArenaPayloadFormat.Type =>
                            let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                            recordNeed(UInt32(body.WordAt(span, 0)), if (genericArray) { 1u8 } else { 0u8 })
                        case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                            ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                            let index = if (kind == ExprKind.LAMBDA) { 4u32 } else { 0u32 }
                            let argSpan = ArenaSpan.Unpack(body.WordAt(span, index))
                            for (k in 0..argSpan.len) { recordNeed(body.IdAt(argSpan, k), 0u8) }
                            if (DirectCall(kind) || Dispatch(kind)) { recordNeed(UInt32(body.WordAt(span, 1)), 0u8) }
                            if (kind == ExprKind.LAMBDA) { recordNeed(UInt32(body.WordAt(span, 0)), 2u8) }
                        case _ => ()
                    }
                }
                if (dirty) { bodyDirty[id] = true }
                if (needed.isSome()) { neededTypes[id] = needed }
                if (litRetypes.isSome()) { literalRetypes[id] = litRetypes }
            })
        })
        let rewriteIds = ArrayList<Int64>()
        for (id in 0..scanCount) {
            if (let Some(list) <- neededTypes[id]) {
                for ((ty, mode) in list) {
                    match (mode) {
                        case 0u8 => ConvertType(ty, concrete: true)
                        case 1u8 => ConvertType(ty, concrete: false)
                        case 2u8 => ConvertSignature(ty, genericMethod: false)
                        case _ => ConvertSignature(ty, genericMethod: true)
                    }
                }
            }
            if (let Some(lits) <- literalRetypes[id]) {
                let body = bodies[id].getOrThrow()
                for ((valId, oldTy) in lits) {
                    let newTy = ConvertType(oldTy, concrete: true)
                    if (newTy != oldTy) {
                        EnsureUnfrozen(body)
                        body.UpdateValueType(valId, newTy)
                    }
                }
            }
            if (bodyDirty[id]) { rewriteIds.add(id) }
        }
        if (!rewriteIds.isEmpty()) {
            let rewriteArr = rewriteIds.toArray()
            let specArr = specializedCache.toArray()
            let convArr = convertedCache.toArray()
            let sigNormArr = sigNormalCache.toArray()
            let sigGenArr = sigGenericCache.toArray()
            types.WithReadOnlyTypes({ =>
                RunParallel(rewriteArr.size, { k =>
                    let id = rewriteArr[k]
                    let body = bodies[id].getOrThrow()
                    ConvertBodyTypesFast(body, cjFuncFlags, specArr, convArr, sigNormArr, sigGenArr)
                })
            })
        }
        var tailId = fnCount
        while (tailId < types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(tailId)) { ConvertBodyTypes(body) }
            tailId++
        }
    }

    private func ConvertBodyTypesFast(body: ChirFuncArena, cjFuncFlags: Array<UInt8>,
        specArr: Array<ChirTypeId>, convArr: Array<ChirTypeId>,
        sigNormArr: Array<ChirTypeId>, sigGenArr: Array<ChirTypeId>): Unit {
        let fastType = { ty: ChirTypeId, concrete: Bool =>
            if (ty == ARENA_INVALID_ID) { return ty }
            let idx = Int64(ty)
            if (idx >= cjFuncFlags.size || (cjFuncFlags[idx] & ccTypeHasCJFunc) == 0) { return ty }
            if (concrete) { specArr[idx] } else { convArr[idx] }
        }
        let fastSig = { ty: ChirTypeId, genericMethod: Bool =>
            if (ty == ARENA_INVALID_ID) { return ty }
            let idx = Int64(ty)
            if (idx >= cjFuncFlags.size || (cjFuncFlags[idx] & ccTypeArgsHaveCJFunc) == 0) { return ty }
            if (genericMethod) { sigGenArr[idx] } else { sigNormArr[idx] }
        }
        let genericMethod = types.ReadFunction(body.FunctionId()).sourceName == genericMethodName
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let row = body.ReadValue(value)
            let tag = ArenaValueTag(value)
            if (row.typeId == ARENA_INVALID_ID || tag == ARENA_LITERAL || (tag == ARENA_LOCAL &&
                row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
            let ty = match (tag) {
                case 4 => fastSig(row.typeId, types.ReadFunction(row.meta).sourceName == genericMethodName)
                case 3 => types.ReadGlobal(row.meta).typeId
                case 1 => fastType(row.typeId, !(genericMethod && IsCJFunction(row.typeId)))
                case _ => fastType(row.typeId, true)
            }
            if (ty != row.typeId) {
                EnsureUnfrozen(body)
                body.UpdateValueType(value, ty)
            }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len == 0) { continue }
            var changed = false
            for (k in 0..span.len) {
                let oldTy = body.IdAt(span, k)
                if (fastType(oldTy, true) != oldTy) { changed = true; break }
            }
            if (changed) {
                EnsureUnfrozen(body)
                let updated = Array<UInt32>(Int64(span.len), { k => fastType(body.IdAt(span, UInt32(k)), true) })
                body.SetCatchTypes(block, updated)
            }
        }
        for (expr in 0..body.ExprCount()) {
            let row = body.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0) { continue }
            let span = body.Payload(expr)
            if (span.len == 0) { continue }
            let kind = ArenaExprKind(row.kind)
            match (ArenaOpcodePayload(kind)) {
                case ArenaPayloadFormat.Type =>
                    let old = UInt32(body.WordAt(span, 0))
                    let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                    let ty = fastType(old, !genericArray)
                    if (old != ty) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, [UInt64(ty)])
                    }
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                    ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                    let index = if (kind == ExprKind.LAMBDA) { 4u32 } else { 0u32 }
                    let argSpan = ArenaSpan.Unpack(body.WordAt(span, index))
                    var argsChanged = false
                    for (k in 0..argSpan.len) {
                        let oldArg = body.IdAt(argSpan, k)
                        if (fastType(oldArg, true) != oldArg) { argsChanged = true; break }
                    }
                    let isCallOrDispatch = DirectCall(kind) || Dispatch(kind)
                    let oldThis = if (isCallOrDispatch) { UInt32(body.WordAt(span, 1)) } else { ARENA_INVALID_ID }
                    let newThis = if (isCallOrDispatch) { fastType(oldThis, true) } else { ARENA_INVALID_ID }
                    let oldLambdaSig = if (kind == ExprKind.LAMBDA) { UInt32(body.WordAt(span, 0)) } else { ARENA_INVALID_ID }
                    let newLambdaSig = if (kind == ExprKind.LAMBDA) { fastSig(oldLambdaSig, false) } else { ARENA_INVALID_ID }
                    if (argsChanged || newThis != oldThis || newLambdaSig != oldLambdaSig) {
                        EnsureUnfrozen(body)
                        let words = Words(body, expr)
                        if (argsChanged) {
                            let updated = Array<UInt32>(Int64(argSpan.len), { k => fastType(body.IdAt(argSpan, UInt32(k)), true) })
                            words[Int64(index)] = body.StoreIds(updated).Pack()
                        }
                        if (isCallOrDispatch) { words[1] = UInt64(newThis) }
                        if (kind == ExprKind.LAMBDA) { words[0] = UInt64(newLambdaSig) }
                        body.SetExprPayload(expr, words)
                    }
                case _ => ()
            }
        }
    }

    private func ConvertBodyTypes(body: ChirFuncArena): Unit {
        let genericMethod = types.ReadFunction(body.FunctionId()).sourceName == genericMethodName
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let row = body.ReadValue(value)
            if (row.typeId == ARENA_INVALID_ID || (ArenaValueTag(value) == ARENA_LOCAL &&
                row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
            let ty = match (ArenaValueTag(value)) {
                case 4 => ConvertSignature(row.typeId, genericMethod: types.ReadFunction(row.meta).sourceName == genericMethodName)
                case 3 => types.ReadGlobal(row.meta).typeId
                case 1 => ConvertType(row.typeId, concrete: !(genericMethod && IsCJFunction(row.typeId)))
                case _ => ConvertType(row.typeId)
            }
            if (ty != row.typeId) {
                EnsureUnfrozen(body)
                body.UpdateValueType(value, ty)
            }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len == 0) { continue }
            let old = Ids(body, span)
            let updated = old.map({ ty => ConvertType(ty) })
            if (old != updated) {
                EnsureUnfrozen(body)
                body.SetCatchTypes(block, updated)
            }
        }
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaKind(body, expr)
            let span = body.Payload(expr)
            if (span.len == 0) { continue }
            let format = ArenaOpcodePayload(kind)
            match (format) {
                case ArenaPayloadFormat.Type =>
                    let old = ArenaPayloadType(body, expr)
                    let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                    let ty = ConvertType(old, concrete: !genericArray)
                    if (old != ty) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, [UInt64(ty)])
                    }
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                    ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                    let words = Words(body, expr)
                    let old = words.clone()
                    let index = if (kind == ExprKind.LAMBDA) { 4 } else { 0 }
                    let args = Ids(body, ArenaSpan.Unpack(words[index]))
                    let updated = args.map({ ty => ConvertType(ty) })
                    if (args != updated) { words[index] = body.StoreIds(updated).Pack() }
                    if (DirectCall(kind) || Dispatch(kind)) { words[1] = UInt64(ConvertType(UInt32(words[1]))) }
                    if (kind == ExprKind.LAMBDA) { words[0] = UInt64(ConvertSignature(UInt32(words[0]))) }
                    if (words != old) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, words)
                    }
                case _ => ()
            }
        }
    }

    private func Adapt(body: ChirFuncArena, block: BlockId, before: ExprId, input: ValId, needed: ChirTypeId): ValId {
        let actual = ValueType(body, input)
        if (actual == needed) { return input }
        if (!IsClosureClass(actual) || !IsClosureClass(needed)) { return input }
        let wanted = StripRefs(needed)
        let have = StripRefs(actual)
        let boxed = if (IsSpecializedBase(wanted) && !CanDirectCastSpecializedClosure(have, wanted)) {
            WrapSpecializedBase(body, block, before, input, wanted)
        } else { input }
        if (ValueType(body, boxed) == needed) { return boxed }
        return Insert(body, block, before, ExprKind.CLASS_STATIC_CAST, [boxed], ty: needed)
    }

    private func InheritsClosureBase(derived: ChirTypeId, base: DefId): Bool {
        var current = derived
        while (IsClosureClass(current)) {
            if (types.ReadType(current).defId == base) { return true }
            current = Parent(current)
        }
        return false
    }

    // Mirrors C++ CHIR/Transformation/ClosureConversion.cpp:705-707,2880-2890:
    // Only wrap $Cg-only closures (or ABI-incompatible specialized bases) in $Cw.
    // Preserving the original closure object across variance upcasts keeps its runtime
    // TypeInfo intact for `is` checks while reusing the ABI-identical inline $i slot.
    private func CanDirectCastSpecializedClosure(derived: ChirTypeId, wantedBase: ChirTypeId): Bool {
        let wantedDefId = types.ReadType(wantedBase).defId
        if (InheritsClosureBase(derived, wantedDefId)) { return true }
        let wantedModal = types.ReadType(wantedBase).modal
        if (types.ReadType(derived).modal != wantedModal) { return false }
        var current = derived
        var haveSpec = ARENA_INVALID_ID
        while (IsClosureClass(current)) {
            if (IsSpecializedBase(current)) {
                haveSpec = current
                break
            }
            current = Parent(current)
        }
        if (haveSpec == ARENA_INVALID_ID || types.ReadType(haveSpec).modal != wantedModal) { return false }
        let haveDef = types.ReadDefinition(types.ReadType(haveSpec).defId)
        let wantedDef = types.ReadDefinition(wantedDefId)
        if (haveDef.methods.len == 0 || wantedDef.methods.len == 0) { return false }
        let haveSig = Args(types.ReadFunction(types.DeclarationIdAt(haveDef.methods, 0)).signature)
        let wantedSig = Args(types.ReadFunction(types.DeclarationIdAt(wantedDef.methods, 0)).signature)
        if (haveSig.size != wantedSig.size || haveSig.size < 1) { return false }
        for (i in 1..haveSig.size) {
            if (!SamePhysicalClosureSlotABI(haveSig[i], wantedSig[i])) { return false }
        }
        return true
    }

    private func SamePhysicalClosureSlotABI(a: ChirTypeId, b: ChirTypeId): Bool {
        if (a == b) { return true }
        let rowA = types.ReadType(a)
        let rowB = types.ReadType(b)
        if (rowA.kind == ccRefKind && rowB.kind == ccRefKind) {
            // Nested specialized functions are called through their own inline slot.
            if (IsSpecializedBase(a) && IsSpecializedBase(b)) {
                return CanDirectCastSpecializedClosure(StripRefs(a), StripRefs(b))
            }
            return true
        }
        let tupleKind = UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))
        if (rowA.kind == tupleKind && rowB.kind == tupleKind && rowA.argLen == rowB.argLen) {
            for (i in 0..rowA.argLen) {
                if (!SamePhysicalClosureSlotABI(types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
            }
            return true
        }
        return false
    }

    private func WrapSpecializedBase(body: ChirFuncArena, block: BlockId, before: ExprId, input: ValId,
        base: ChirTypeId): ValId {
        let adapter = Adapter(base)
        let have = StripRefs(ValueType(body, input))
        let mode = types.ReadType(have).modal
        if (mode == 0 && types.ReadType(base).modal == 0 && IsGenericBase(have)) {
            if (let Some(factory) <- adapterFactories.get(adapter)) {
                let expectedParam = types.TypeArgument(types.ReadFunction(factory).signature, 0)
                let arg = if (ValueType(body, input) == expectedParam) { input } else {
                    Insert(body, block, before, ExprKind.CLASS_STATIC_CAST, [input], ty: expectedParam)
                }
                return Insert(body, block, before, ExprKind.APPLY, [FuncRef(body, factory), arg],
                    ty: Ref(base), payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
            }
        }
        return PopulateEnv(body, block, before, ClassType(adapter, [], mode: mode), [input])
    }

    private func Adapter(specialized: ChirTypeId): DefId {
        let def = types.ReadDefinition(types.ReadType(specialized).defId)
        let name = "$Cw" + Name(def.name)
        if (let Some(existing) <- classes.get(name)) { return existing }
        let parent = Parent(def.typeId)
        let adapter = AddClass(name, [], def.typeId, ClosureClassKind.ADAPTER)
        AddMember(adapter, "v", Ref(parent))
        let parentDef = types.ReadDefinition(types.ReadType(parent).defId)
        let parentMethod = types.DeclarationIdAt(parentDef.methods, 0)
        let data = Args(types.ReadFunction(types.DeclarationIdAt(def.methods, 0)).signature)
        let params = data[1..data.size - 1]
        let ret = data[data.size - 1]
        let self = Ref(types.ReadDefinition(adapter).typeId)
        let attrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL, Attribute.PUBLIC, Attribute.NO_DEBUG_INFO]
        let genericParams = params.map({ ty => if (IsReferenceABI(ty)) { ty } else { BoxRef(ty) } })
        let genericRet = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
        let generic = NewFunction("_CC" + name + "$g", types.strings.Intern(ccGenericMethod),
            FunctionType(AppendArrays([self], genericParams), genericRet), attrs, owner: adapter,
            linkage: Some(Linkage.LINKONCE_ODR))
        let (body, entry, values, returnType, slot) = CreateMethodBody(generic)
        let field = Insert(body, entry, ARENA_INVALID_ID, ExprKind.GET_ELEMENT_REF, [values[0]],
            ty: Ref(Ref(parent)), payload: [0u64])
        let target = Insert(body, entry, ARENA_INVALID_ID, ExprKind.LOAD, [field], ty: Ref(parent))
        let invoked = Insert(body, entry, ARENA_INVALID_ID, ExprKind.INVOKE,
            AppendArrays([FuncRef(body, parentMethod), target], values[1..values.size]), ty: returnType,
            payload: [0u64, UInt64(parent), UInt64(OverflowStrategyIndex(OverflowStrategy.NA)), 1u64, 0u64])
        Return(body, entry, invoked, slot)
        let method = NewFunction("_CC" + name + "$i", types.strings.Intern(ccInstMethod),
            FunctionType(AppendArrays([self], params), ret), attrs, owner: adapter,
            linkage: Some(Linkage.LINKONCE_ODR))
        let (directBody, directEntry, directParams, directRet, directSlot) = CreateMethodBody(method)
        let boxed = Array<ValId>(params.size, { i =>
            ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, directParams[i + 1], genericParams[i])
        })
        let called = Insert(directBody, directEntry, ARENA_INVALID_ID, ExprKind.APPLY,
            AppendArrays([FuncRef(directBody, generic), directParams[0]], boxed),
            ty: genericRet, payload: [0u64, UInt64(types.ReadDefinition(adapter).typeId), 0u64])
        let unboxed = ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, called, directRet)
        Return(directBody, directEntry, unboxed, directSlot)
        let adaptSig = FunctionType([Ref(parent)], Ref(def.typeId))
        let slowAttrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.NO_DEBUG_INFO, Attribute.NO_INLINE]
        let slowWrap = NewFunction("_CC" + name + "$w", types.strings.Intern("_CC" + name + "$w"),
            adaptSig, slowAttrs, linkage: Some(Linkage.LINKONCE_ODR),
            closureAdapterKind: CLOSURE_ADAPTER_SLOW_WRAPPER)
        let (slowBody, slowEntry, slowParams, slowRet, slowSlot) = CreateMethodBody(slowWrap)
        let slowEnv = PopulateEnv(slowBody, slowEntry, ARENA_INVALID_ID, ClassType(adapter, []), [slowParams[0]])
        let slowCast = Insert(slowBody, slowEntry, ARENA_INVALID_ID, ExprKind.CLASS_STATIC_CAST, [slowEnv], ty: slowRet)
        Return(slowBody, slowEntry, slowCast, slowSlot)
        let fastAttrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.NO_DEBUG_INFO]
        let fastAdapt = NewFunction("_CC" + name + "$a", types.strings.Intern("_CC" + name + "$a"),
            adaptSig, fastAttrs, linkage: Some(Linkage.LINKONCE_ODR),
            closureAdapterKind: CLOSURE_ADAPTER_FACTORY)
        let (adaptBody, adaptEntry, adaptParams, adaptRet, adaptSlot) = CreateMethodBody(fastAdapt)
        let wrapped = Insert(adaptBody, adaptEntry, ARENA_INVALID_ID, ExprKind.APPLY,
            [FuncRef(adaptBody, slowWrap), adaptParams[0]], ty: adaptRet,
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        Return(adaptBody, adaptEntry, wrapped, adaptSlot)
        adapterFactories[adapter] = fastAdapt
        return adapter
    }

    private func CastOperand(body: ChirFuncArena, expr: ExprId, index: UInt32, expected: ChirTypeId): Unit {
        let value = body.Operand(expr, index)
        let replacement = Adapt(body, body.ReadLink(expr).parent, expr, value, expected)
        if (replacement != value) {
            EnsureUnfrozen(body)
            body.ReplaceOperand(expr, index, replacement)
        }
    }

    private func CastArguments(body: ChirFuncArena, expr: ExprId, start: UInt32, args: Array<ChirTypeId>): Unit {
        let count = min(body.FirstSuccessor(expr) - start, UInt32(args.size))
        for (i in 0..count) { CastOperand(body, expr, start + i, args[Int64(i)]) }
    }

    private func HasClosureOperand(body: ChirBodyReader, expr: ExprId, start: UInt32): Bool {
        let end = body.FirstSuccessor(expr)
        if (start >= end) { return false }
        for (i in start..end) {
            if (IsClosureClass(ValueType(body, body.Operand(expr, i)))) { return true }
        }
        return false
    }

    private func ReconcileCall(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Unit {
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let isDispatch = Dispatch(kind)
        let argStart = if (isDispatch) { 2u32 } else { 1u32 }
        let hasClosureArg = HasClosureOperand(body, expr, argStart)
        let thisType = ArenaCallPayload(body, body.Payload(expr)).receiver
        let isCgDispatch = isDispatch && thisType != ARENA_INVALID_ID && IsGenericBase(thisType)
        let result = body.ReadExpr(expr).result
        let actualRet = if (result != ARENA_INVALID_ID) { ValueType(body, result) } else { ARENA_INVALID_ID }
        let needsRetCheck = actualRet != ARENA_INVALID_ID && IsSpecializedBase(actualRet)
        if (!hasClosureArg && !isCgDispatch && !needsRetCheck) { return }
        let fn = types.ReadFunction(body.ReadValue(callee).meta)
        if (hasClosureArg) {
            let original = Args(fn.signature)
            let mapping = GenericMap(Decls(fn.genericParams), Ids(body, ArenaSpan.Unpack(Word(body, expr, 0))))
            if (fn.owner != ARENA_INVALID_ID && thisType != ARENA_INVALID_ID) {
                let def = types.ReadDefinition(fn.owner)
                for ((key, value) in GenericMap(Decls(def.genericParams), Args(StripRefs(thisType)))) { mapping[key] = value }
            }
            let params = original.map({ ty => Substitute(ty, mapping) })
            let staticDispatch = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
            let drop = if (isDispatch && !staticDispatch) { 1 } else { 0 }
            CastArguments(body, expr, argStart, params[drop..params.size - 1])
        }
        if (result == ARENA_INVALID_ID) { return }
        if (isCgDispatch) {
            let parent = StripRefs(thisType)
            let expected = Args(parent)
            let block = body.ReadLink(expr).parent
            for (i in 0..expected.size - 1) {
                let value = body.Operand(expr, UInt32(i + 2))
                let ty = expected[i]
                if (!IsReferenceABI(ty)) {
                    let boxed = ConvertABIValue(body, block, expr, value, BoxRef(ty))
                    EnsureUnfrozen(body)
                    body.ReplaceOperand(expr, UInt32(i + 2), boxed)
                }
            }
            let ret = expected[expected.size - 1]
            let abiType = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
            if (actualRet != abiType) { RewriteResult(body, expr, abiType, actualRet, adaptClosure: IsClosureClass(actualRet)) }
            return
        }
        if (needsRetCheck) {
            let sigRow = types.ReadType(fn.signature)
            let origRet = types.TypeArgument(fn.signature, sigRow.argLen - 1)
            if (!IsSpecializedBase(origRet)) {
                let base = StripRefs(actualRet)
                let generic = Ref(WithMode(Parent(base), types.ReadType(base).modal))
                RewriteResult(body, expr, generic, actualRet, adaptClosure: true)
            }
        }
    }

    private func RewriteResult(body: ChirFuncArena, expr: ExprId, newType: ChirTypeId, oldType: ChirTypeId,
        adaptClosure!: Bool): Unit {
        EnsureUnfrozen(body)
        let result = body.ReadExpr(expr).result
        let users = Users(body, result)
        body.UpdateValueType(result, newType)
        let adapt = { block: BlockId, before: ExprId =>
            if (adaptClosure) { Adapt(body, block, before, result, oldType) }
            else { ConvertABIValue(body, block, before, result, oldType) }
        }
        var replacement = ARENA_INVALID_ID
        for (user in users) {
            if (ArenaKind(body, user) == ExprKind.INSTANCEOF) { continue }
            if (body.IsTerminator(expr)) {
                // The result of a throwing operation is available only on success.
                ReplaceOperands(body, user, result, adapt(body.ReadLink(user).parent, user))
            } else {
                if (replacement == ARENA_INVALID_ID) {
                    let link = body.ReadLink(expr)
                    replacement = adapt(link.parent, link.next)
                }
                ReplaceOperands(body, user, result, replacement)
            }
        }
    }

    private func FieldType(start: ChirTypeId, path: Array<UInt64>): ChirTypeId {
        var ty = start
        for (index in path) {
            let base = StripRefs(ty)
            let row = types.ReadType(base)
            if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))) {
                if (index >= UInt64(row.argLen)) { return ARENA_INVALID_ID }
                ty = types.TypeArgument(base, UInt32(index))
                continue
            }
            if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))) {
                ty = types.TypeArgument(base, 0)
                continue
            }
            if (row.defId == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
            var owner = base
            var member = UInt32(index)
            while (owner != ARENA_INVALID_ID) {
                let def = types.ReadDefinition(types.ReadType(owner).defId)
                let parent = if (def.superClass == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { Parent(owner) }
                let inherited = MemberCount(parent)
                if (member >= inherited) {
                    member -= inherited
                    if (member >= def.members.len) { return ARENA_INVALID_ID }
                    let field = types.ReadMember(types.DeclarationIdAt(def.members, member))
                    ty = Substitute(field.typeId, GenericMap(Decls(def.genericParams), Args(owner)))
                    break
                }
                owner = parent
            }
        }
        return ty
    }

    private func MemberCount(ty: ChirTypeId): UInt32 {
        if (ty == ARENA_INVALID_ID) { return 0 }
        let def = types.ReadDefinition(types.ReadType(ty).defId)
        return def.members.len + MemberCount(def.superClass)
    }

    private func ReconcileField(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Unit {
        let value = body.ReadExpr(expr).result
        let old = ValueType(body, value)
        if (!IsSpecializedBase(old)) { return }
        let base = StripRefs(old)
        let generic = Ref(WithMode(Parent(base), types.ReadType(base).modal))
        let field = FieldType(ValueType(body, body.Operand(expr, 0)), Words(body, expr))
        if (field != ARENA_INVALID_ID && IsSpecializedBase(field)) { return }
        if (kind == ExprKind.FIELD) {
            RewriteResult(body, expr, generic, old, adaptClosure: true)
            return
        }
        EnsureUnfrozen(body)
        let updated = Ref(generic)
        let users = Users(body, value)
        body.UpdateValueType(value, updated)
        for (user in users) {
            if (ArenaKind(body, user) == ExprKind.LOAD) {
                RewriteResult(body, user, generic, types.TypeArgument(old, 0), adaptClosure: true)
            } else if (ArenaKind(body, user) == ExprKind.STORE && body.Operand(user, 1) == value) {
                CastOperand(body, user, 0, generic)
            }
        }
    }

    // Inlining Array<T> operations exposes the RawArray storage ABI. Its
    // elements can still use the generic base after the result is specialized.
    private func ArrayAccess(body: ChirBodyReader, expr: ExprId, kind: UInt8): (ChirTypeId, Bool) {
        var read = false
        if (kind == ccIntrinsicKind || kind == ccTryIntrinsicKind) {
            match (ArenaPayloadIntrinsic(body, expr)) {
                case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED => read = true
                case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED => ()
                case _ => return (ARENA_INVALID_ID, false)
            }
        }
        let array = StripRefs(ValueType(body, body.Operand(expr, 0)))
        if (!ArenaOptKind(types, array, TypeKind.TYPE_RAWARRAY)) { return (ARENA_INVALID_ID, false) }
        (types.TypeArgument(array, 0), read)
    }

    private func ReconcileArray(body: ChirFuncArena, expr: ExprId): Unit {
        let row = body.ReadExpr(expr)
        let (element, read) = ArrayAccess(body, expr, row.kind)
        if (!IsClosureClass(element)) { return }
        if (read) {
            if (row.result == ARENA_INVALID_ID || !IsGenericBase(element)) { return }
            let actual = ValueType(body, row.result)
            if (IsSpecializedBase(actual)) { RewriteResult(body, expr, element, actual, adaptClosure: true) }
        } else if (row.kind == ccRawArrayLiteralKind) {
            for (i in 1u32..body.FirstSuccessor(expr)) { CastOperand(body, expr, i, element) }
        } else {
            CastOperand(body, expr, 2, element)
        }
    }

    private func ReconcileOverride(body: ChirFuncArena): Unit {
        let fn = types.ReadFunction(body.FunctionId())
        if (fn.sourceSignature == ARENA_INVALID_ID) { return }
        let root = body.ReadGroup(body.RootGroup())
        let sigRow = types.ReadType(fn.sourceSignature)
        let limit = min(root.paramLen, sigRow.argLen - 1)
        for (i in 0..limit) {
            let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
            let actual = ValueType(body, param)
            let ancestor = types.TypeArgument(fn.sourceSignature, i)
            if (!IsSpecializedBase(actual) || !IsGenericBase(ancestor)) { continue }
            let users = Users(body, param)
            if (users.isEmpty()) { continue }
            EnsureUnfrozen(body)
            let base = StripRefs(actual)
            body.UpdateValueType(param, Ref(WithMode(Parent(base), types.ReadType(base).modal)))
            var before = body.ReadBlock(root.entry).firstExpr
            if (types.ReadType(base).modal != 0) {
                var cursor = before
                while (cursor != ARENA_INVALID_ID) {
                    let kind = ArenaKind(body, cursor)
                    if (kind == ExprKind.END_REGION) { break }
                    if (kind == ExprKind.START_REGION) { before = body.ReadLink(cursor).next; break }
                    cursor = body.ReadLink(cursor).next
                }
            }
            let wrapped = Adapt(body, root.entry, before, param, actual)
            for (user in users) {
                if (ArenaKind(body, user) != ExprKind.INSTANCEOF) { ReplaceOperands(body, user, param, wrapped) }
            }
        }
    }

    private func ComputeReconcileTypeFlags(): Array<UInt8> {
        let typeCount = types.TypeCount()
        let flags = Array<UInt8>(Int64(typeCount), repeat: 0u8)
        for (ty in 0..typeCount) {
            let row = types.ReadType(StripRefs(ty))
            if (row.kind == ccClassKind) {
                let dIdx = Int64(row.defId)
                if (dIdx < defFlags.size) {
                    let df = defFlags[dIdx]
                    if (df != 0u8) {
                        var rf = 0u8
                        if ((df & ccDefFlagClosure) != 0) { rf |= ccReconcileClosure }
                        if ((df & ccDefFlagSpecialized) != 0) { rf |= ccReconcileSpecialized }
                        if ((df & (ccDefFlagClosure | ccDefFlagGeneric)) == (ccDefFlagClosure | ccDefFlagGeneric)) {
                            rf |= ccReconcileGeneric
                        }
                        flags[Int64(ty)] = rf
                    }
                }
            }
        }
        return flags
    }

    private func ReconcileABIAll(count: UInt32, bodies: Array<Option<ChirFuncArena>>, skip: Array<Bool>): Unit {
        let scanCount = min(Int64(count), bodies.size)
        let typeFlags = ComputeReconcileTypeFlags()
        let needsReconcile = Array<Bool>(scanCount, repeat: false)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { id =>
                if (skip[id]) { return }
                let body = bodies[id] ?? return
                let rootId = body.RootGroup()
                if (rootId == ARENA_INVALID_ID) { return }
                var hasClosureVal = false
                for (i in 0..body.ValueCount()) {
                    let ty = body.ReadValue(body.ValueIdAt(i)).typeId
                    if (ty != ARENA_INVALID_ID &&
                        (typeFlags[Int64(ty)] & (ccReconcileClosure | ccReconcileSpecialized)) != 0) {
                        hasClosureVal = true
                        break
                    }
                }
                if (!hasClosureVal) { return }
                let fn = types.ReadFunction(UInt32(id))
                if (fn.sourceSignature != ARENA_INVALID_ID) {
                    let root = body.ReadGroup(rootId)
                    let sigRow = types.ReadType(fn.sourceSignature)
                    let limit = min(root.paramLen, sigRow.argLen - 1)
                    for (i in 0..limit) {
                        let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
                        let actual = ValueType(body, param)
                        let ancestor = types.TypeArgument(fn.sourceSignature, i)
                        if (actual != ARENA_INVALID_ID && ancestor != ARENA_INVALID_ID &&
                            (typeFlags[Int64(actual)] & ccReconcileSpecialized) != 0 &&
                            (typeFlags[Int64(ancestor)] & ccReconcileGeneric) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    }
                }
                for (expr in 0..body.ExprCount()) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (IsDirectCallCode(kind) || IsDispatchCode(kind)) {
                        let callee = body.Operand(expr, 0)
                        if (ArenaValueTag(callee) != ARENA_FUNCTION) { continue }
                        let isDisp = IsDispatchCode(kind)
                        let argStart = if (isDisp) { 2u32 } else { 1u32 }
                        let firstSucc = body.FirstSuccessor(expr)
                        for (i in argStart..firstSucc) {
                            let ty = ValueType(body, body.Operand(expr, i))
                            if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileClosure) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                        if (isDisp) {
                            let thisType = ArenaCallPayload(body, body.Payload(expr)).receiver
                            if (thisType != ARENA_INVALID_ID && (typeFlags[Int64(thisType)] & ccReconcileGeneric) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                        if (row.result != ARENA_INVALID_ID) {
                            let retTy = ValueType(body, row.result)
                            if (retTy != ARENA_INVALID_ID && (typeFlags[Int64(retTy)] & ccReconcileSpecialized) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccFieldKind || kind == ccGetElemRefKind) {
                        let ty = ValueType(body, row.result)
                        if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileSpecialized) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccCastKind) {
                        let target = ValueType(body, row.result)
                        let source = ValueType(body, body.Operand(expr, 0))
                        if (target != ARENA_INVALID_ID && source != ARENA_INVALID_ID &&
                            (typeFlags[Int64(target)] & ccReconcileSpecialized) != 0 &&
                            (typeFlags[Int64(source)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccStoreKind) {
                        let srcTy = ValueType(body, body.Operand(expr, 0))
                        if (srcTy != ARENA_INVALID_ID && (typeFlags[Int64(srcTy)] & ccReconcileClosure) != 0) {
                            let dest = ValueType(body, body.Operand(expr, 1))
                            if (types.ReadType(dest).kind == ccRefKind && types.TypeArgument(dest, 0) != srcTy) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccStoreElemRefKind) {
                        let srcTy = ValueType(body, body.Operand(expr, 0))
                        if (srcTy != ARENA_INVALID_ID && (typeFlags[Int64(srcTy)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccTupleKind || kind == ccSpawnKind || kind == ccTrySpawnKind) {
                        let firstSucc = body.FirstSuccessor(expr)
                        for (i in 0..firstSucc) {
                            let ty = ValueType(body, body.Operand(expr, i))
                            if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileClosure) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccRawArrayInitKind || kind == ccRawArrayLiteralKind ||
                        kind == ccIntrinsicKind || kind == ccTryIntrinsicKind) {
                        let (elemTy, _) = ArrayAccess(body, expr, kind)
                        if (elemTy != ARENA_INVALID_ID && (typeFlags[Int64(elemTy)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    }
                }
            })
        })
        for (id in 0..scanCount) {
            if (needsReconcile[id]) { ReconcileABI(bodies[id].getOrThrow()) }
        }
    }

    private func ReconcileABI(body: ChirFuncArena): Unit {
        let rootId = body.RootGroup()
        if (rootId == ARENA_INVALID_ID) { return }
        let exprs = ArrayList<ExprId>()
        let groups = ArrayList<GroupId>([rootId])
        var gi = 0
        while (gi < groups.size) {
            let row = body.ReadGroup(groups[gi])
            let blockSpan = ArenaSpan(start: row.blockStart, len: row.blockLen)
            for (i in 0..blockSpan.len) {
                let block = body.IdAt(blockSpan, i)
                var expr = body.ReadBlock(block).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    exprs.add(expr)
                    let owned = body.OwnedGroups(expr)
                    for (j in 0..owned.len) { groups.add(body.IdAt(owned, j)) }
                    expr = body.ReadLink(expr).next
                }
            }
            gi++
        }
        for (expr in exprs) {
            let kind = ArenaKind(body, expr)
            match (kind) {
                case ExprKind.APPLY | ExprKind.TRY_APPLY | ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                    ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC => ReconcileCall(body, expr, kind)
                case ExprKind.FIELD | ExprKind.GET_ELEMENT_REF => ReconcileField(body, expr, kind)
                case ExprKind.CLASS_STATIC_CAST =>
                    let value = body.Operand(expr, 0)
                    let target = ValueType(body, body.ReadExpr(expr).result)
                    let source = ValueType(body, value)
                    if (IsSpecializedBase(target) && IsClosureClass(source)) {
                        let base = StripRefs(target)
                        if (!CanDirectCastSpecializedClosure(StripRefs(source), base)) {
                            let block = body.ReadLink(expr).parent
                            EnsureUnfrozen(body)
                            body.ReplaceOperand(expr, 0, WrapSpecializedBase(body, block, expr, value, base))
                        }
                    }
                case ExprKind.STORE =>
                    let srcTy = ValueType(body, body.Operand(expr, 0))
                    if (IsClosureClass(srcTy)) {
                        let dest = ValueType(body, body.Operand(expr, 1))
                        if (types.ReadType(dest).kind == ccRefKind) { CastOperand(body, expr, 0, types.TypeArgument(dest, 0)) }
                    }
                case ExprKind.STORE_ELEMENT_REF =>
                    if (IsClosureClass(ValueType(body, body.Operand(expr, 0)))) {
                        let field = FieldType(ValueType(body, body.Operand(expr, 1)), Words(body, expr))
                        if (field != ARENA_INVALID_ID) { CastOperand(body, expr, 0, field) }
                    }
                case ExprKind.TUPLE =>
                    if (HasClosureOperand(body, expr, 0)) {
                        let tuple = ValueType(body, body.ReadExpr(expr).result)
                        let row = types.ReadType(tuple)
                        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))) {
                            CastArguments(body, expr, 0, Args(tuple))
                        } else if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
                            let def = types.ReadDefinition(row.defId)
                            let selector = body.ReadValue(body.Operand(expr, 0)).defExpr
                            if (selector != ARENA_INVALID_ID && ArenaKind(body, selector) == ExprKind.CONSTANT) {
                                let literal = types.ReadConstant(body.ReadValue(body.Operand(selector, 0)).meta)
                                if (literal.bits < UInt64(def.constructors.len)) {
                                    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, UInt32(literal.bits)))
                                    let mapping = GenericMap(Decls(def.genericParams), Args(tuple))
                                    let expected = Decls(ctor.payloadTypes).map({ ty => Substitute(ty, mapping) })
                                    CastArguments(body, expr, 1, expected)
                                }
                            }
                        }
                    }
                case ExprKind.RAW_ARRAY_INIT_BY_VALUE | ExprKind.RAW_ARRAY_LITERAL_INIT |
                    ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC => ReconcileArray(body, expr)
                case ExprKind.SPAWN | ExprKind.TRY_SPAWN =>
                    if (HasClosureOperand(body, expr, 0)) {
                        let execute = ArenaSpawnClosure(body, body.Payload(expr))
                        if (execute != ARENA_INVALID_ID) {
                            let args = Args(types.ReadFunction(execute).signature)
                            CastArguments(body, expr, 0, args[0..args.size - 1])
                        }
                    }
                case _ => ()
            }
        }
        ReconcileOverride(body)
    }
}
