package cjcj::chir

import std.collection.*
import cjcj::basic.{Linkage, LinkageToInt}
import cjcj::option.{GlobalOptions, OptimizationFlag}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

// All executable state stays in the arena. The package owns the generated
// declaration rows and the original lambda signatures used by debug emission.
public class ArenaClosureConversion {
    public static func RunOnPackage(pkg: ChirArenaPackage, opts!: GlobalOptions = GlobalOptions()): ArenaClosureConversionResult {
        return ArenaClosureConversionPass(pkg, opts).Run()
    }
}

public class ArenaClosureConversionResult {
    public let uselessClasses = ArrayList<DefId>()
    public let uselessLambdas = ArrayList<FuncId>()
    public let changedRawMangles = HashSet<String>()
}

private let ccFuncKind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
private let ccRefKind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
private let ccClassKind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
private let ccGenericKind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
private let ccBoxKind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
private let ccThisKind = UInt8(TypeKindIndex(TypeKind.TYPE_THIS))
private let ccGenericMethod = "$GenericVirtualFunc"
private let ccInstMethod = "$InstVirtualFunc"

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
    private let result = ArenaClosureConversionResult()
    private var normalizedFunctions = 0u32
    private var normalizedDefinitions = 0u32
    private var normalizedGenerics = 0u32
    private let packageName: StrId
    private let unit: ChirTypeId
    private let object: ChirTypeId
    private let classes = HashMap<String, DefId>()
    private let globalEnvs = HashMap<FuncId, DefId>()
    private let lambdaNames = HashMap<String, Int64>()
    private let liftedDefaultHelpers = HashSet<FuncId>()
    private let existingDefaultHosts = HashMap<UInt64, ArrayList<FuncId>>()
    private let genericRelated = HashMap<ChirTypeId, Bool>()
    private let converted = HashMap<ChirTypeId, ChirTypeId>()
    private let specialized = HashMap<ChirTypeId, ChirTypeId>()
    private var copyableStructExtensions: Option<HashSet<DefId>> = None
    private var inlineCallGraph: Option<ArenaCallGraph> = None

    init(pkg: ChirArenaPackage, opts: GlobalOptions) {
        this.pkg = pkg
        this.opts = opts
        types = pkg.typeArena
        packageName = types.strings.Intern(pkg.name)
        var unitRow = TypeSlot()
        unitRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
        unit = types.InternType(unitRow, [])
        var objectType = ARENA_INVALID_ID
        for (i in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(i)
            if (def.kind == 2 && def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
                types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Object") {
                objectType = def.typeId
                break
            }
        }
        object = objectType
    }

    func Run(): ArenaClosureConversionResult {
        let originalFunctions = types.FunctionCount()
        let originalDefinitions = types.DefinitionCount()
        for ((helper, metadata) in pkg.wireMetadata.funcs) {
            if (metadata.hostFunc == ARENA_INVALID_ID || metadata.hostParam == ARENA_INVALID_ID) { continue }
            let key = (UInt64(metadata.hostFunc) << 32) | UInt64(metadata.hostParam)
            let helpers = existingDefaultHosts.get(key) ?? ArrayList<FuncId>()
            helpers.add(helper)
            existingDefaultHosts[key] = helpers
        }
        for (id in 0..originalFunctions) {
            if (let Some(body) <- pkg.GetBody(id)) { body.Unfreeze() }
        }
        ConvertGlobalUses(originalFunctions)
        if (!opts.enableCompileDebug && opts.IsOptimizationExisted(OptimizationFlag.FUNC_INLINING)) {
            InlineLambdas(originalFunctions)
        }
        for (id in 0..originalFunctions) {
            if (Skip(id)) { continue }
            if (let Some(body) <- pkg.GetBody(id) && body.RootGroup() != ARENA_INVALID_ID) {
                let lambdas = ArrayList<ExprId>()
                CollectLambdas(body, body.RootGroup(), lambdas, HashSet<ExprId>())
                if (!lambdas.isEmpty()) {
                    RecordChange(types.ReadFunction(id))
                    let defaults = ParameterDefaults(body)
                    for (lambda in lambdas) { LiftLambda(body, lambda, defaults) }
                    UpdateFunctionDefaults(body, body.RootGroup())
                }
            }
        }
        let beforeAdapters = types.FunctionCount()
        for (id in 0..beforeAdapters) {
            if (let Some(body) <- pkg.GetBody(id) && !Skip(id)) { ConvertInstructions(body) }
        }
        ConvertGlobals()
        ConvertDeclarations()
        var id = 0u32
        while (id < types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) { ConvertBodyTypes(body) }
            id++
        }
        ConvertDeclarations()
        let beforeAdapterDefs = types.DefinitionCount()
        RegisterVTables(originalDefinitions, beforeAdapterDefs)
        for (id in 0..beforeAdapters) {
            if (let Some(body) <- pkg.GetBody(id) && !Skip(id)) { ReconcileABI(body) }
        }
        RegisterVTables(beforeAdapterDefs, types.DefinitionCount())
        for (id in 0..types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(id)) {
                if (id >= originalFunctions && (let Some(metadata) <- pkg.wireMetadata.funcs.get(id))) {
                    var extra = metadata
                    extra.localCounter = UInt64(body.ValueCount())
                    extra.blockCounter = UInt64(body.BlockCount())
                    extra.groupCounter = UInt64(body.GroupCount())
                    pkg.wireMetadata.funcs[id] = extra
                }
                body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
            }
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
        if (let Some(result) <- genericRelated.get(ty)) { return result }
        let row = types.ReadType(ty)
        var result = row.kind == ccGenericKind || row.kind == ccThisKind
        for (arg in Args(ty)) {
            if (HasGenerics(arg)) { result = true; break }
        }
        genericRelated[ty] = result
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
        let old = UInt32(Word(body, expr, 1))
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
        abstractClass!: Bool = false, captured!: Bool = false): DefId {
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
        lambda!: Bool = false, loc!: UInt64 = 0): FuncId {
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
        row.linkage = UInt8(LinkageToInt(if (defined) { Linkage.INTERNAL } else { Linkage.EXTERNAL }))
        row.genericParams = types.StoreDeclarationIds(generics)
        row.defined = defined
        row.kind = if (lambda) { UInt8(FuncKindIndex(FuncKind.LAMBDA)) } else { 0u8 }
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
        let def = AddClass(name, params, ARENA_INVALID_ID, abstractClass: true)
        let methodTypes = Array<ChirTypeId>(args.size, { i => WithMode(params[i], types.ReadType(StripRefs(args[i])).modal) })
        AbstractMethod(def, ccGenericMethod, "$vg", methodTypes)
        return def
    }

    private func Base(sig: ChirTypeId): DefId {
        let generic = GenericBase(sig)
        if (HasGenerics(sig)) { return generic }
        let name = ConcreteBaseName(sig)
        if (let Some(def) <- classes.get(name)) { return def }
        let def = AddClass(name, [], BaseType(generic, WithMode(sig, 0)), abstractClass: true)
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

    private func IsClosureClass(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        if (row.kind != ccClassKind) { return false }
        let def = types.ReadDefinition(row.defId)
        let name = Name(def.name)
        return if (let Some(id) <- classes.get(name)) { id == row.defId && !name.startsWith("$Captured_") }
            else { name.startsWith("$Cg") || name.startsWith("$Ci") || name.startsWith("$Cl") ||
                name.startsWith("$Cf") || name.startsWith("$Cw") }
    }

    private func IsClosureValue(ty: ChirTypeId): Bool {
        return ty != ARENA_INVALID_ID && types.ReadType(ty).kind == ccRefKind &&
            types.ReadType(types.TypeArgument(ty, 0)).kind == ccClassKind && IsClosureClass(ty)
    }

    private func IsSpecializedBase(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(StripRefs(ty))
        return row.kind == ccClassKind && Name(types.ReadDefinition(row.defId).name).startsWith("$Ci")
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
        for (param in Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))) {
            let helper = body.ParameterDefaultValue(param)
            if (ArenaValueTag(helper) == ARENA_LOCAL) {
                CollectLambda(body, body.ReadValue(helper).defExpr, out, seen)
            }
        }
        for (expr in Expressions(body, group)) {
            if (ArenaKind(body, expr) == ExprKind.LAMBDA) { CollectLambda(body, expr, out, seen) }
            else {
                for (child in Ids(body, body.OwnedGroups(expr))) { CollectLambdas(body, child, out, seen) }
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

    private func InlineLambdas(count: UInt32): Unit {
        for (id in 0..count) {
            if (Skip(id)) { continue }
            let body = pkg.GetBody(id) ?? continue
            let root = body.RootGroup()
            if (root == ARENA_INVALID_ID) { continue }
            let lambdas = ArrayList<ExprId>()
            CollectLambdas(body, root, lambdas, HashSet<ExprId>())
            if (lambdas.isEmpty()) { continue }
            let defaults = ParameterDefaults(body)
            var changed = false
            for (lambda in lambdas) {
                if (TryInlineLambda(body, lambda, defaults)) { changed = true }
            }
            if (changed) {
                RecordChange(types.ReadFunction(id))
                ArenaOptClearWirePredecessors(pkg, body)
                pkg.MarkGlobalUsesDirty()
            }
        }
    }

    // Count operand occurrences, including repeated arguments of the same call.
    // A use in a different group could run in a closure or on another thread.
    private func SingleCall(body: ChirFuncArena, value: ValId, group: GroupId): ExprId {
        if (IsReturnSlot(body, value)) { return ARENA_INVALID_ID }
        var call = ARENA_INVALID_ID
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if (call != ARENA_INVALID_ID || !DirectCall(kind) ||
                body.ReadBlock(body.ReadLink(user).parent).group != group || Word(body, user, 2) != 0) {
                return ARENA_INVALID_ID
            }
            call = user
        }
        return call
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
        if (!InlineSignature(sig) || defaults.contains(value) || ArenaSpan.Unpack(Word(body, lambda, 4)).len != 0 ||
            Word(body, lambda, 5) != UInt64(ARENA_INVALID_ID) || (Word(body, lambda, 3) & 1) != 0) {
            return false
        }
        let lambdaGroup = body.IdAt(body.OwnedGroups(lambda), 0)
        if (ArenaHasAttr(body.ValueAttributes(body.ReadGroup(lambdaGroup).value), Attribute.NO_INLINE)) { return false }
        let lambdaBlock = body.ReadLink(lambda).parent
        let outer = body.ReadBlock(lambdaBlock).group
        let call = SingleCall(body, value, outer)
        if (call == ARENA_INVALID_ID) { return false }

        let callee = body.Operand(call, 0)
        let captures = HashMap<ValId, ValId>()
        for (capture in CollectCaptures(body, lambdaGroup, value, ArrayList<GroupId>())) {
            captures[capture] = capture
        }
        let lambdaReturn = CallReturn(sig)
        if (ArenaOptKind(types, StripRefs(lambdaReturn), TypeKind.TYPE_NOTHING)) { return false }
        let outerHandler = ArenaKind(body, call) == ExprKind.TRY_APPLY
        if (callee == value) {
            if (!InlineCompatible(body, lambdaGroup, body, call, lambdaReturn, outerHandler)) {
                return false
            }
            InlineGroup(body, lambdaGroup, body, call, lambdaReturn, captures)
        } else {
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
            // The array initializer arrives as a concrete free function.
            // A method body can use the receiver's hidden This type info.
            if (helperGroup == ARENA_INVALID_ID || fn.owner != ARENA_INVALID_ID || Skip(id) ||
                !InlineSignature(fn.signature) ||
                fn.genericParams.len != 0 || ArenaSpan.Unpack(Word(body, call, 0)).len != 0 ||
                ArenaHasAttr(attrs, Attribute.NO_INLINE) || ArenaHasAttr(attrs, Attribute.EXCLAVE) ||
                ArenaHasAttr(attrs, Attribute.SYSTEM_STACK) || ArenaHasAttr(attrs, Attribute.FOREIGN) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MACRO_FUNC)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return false }
            let helperParams = ArenaOptParameters(helper, helper.ReadGroup(helperGroup))
            if (UInt32(helperParams.size) + 1 != body.FirstSuccessor(call)) { return false }
            var index = 1u32
            while (index < body.FirstSuccessor(call) && body.Operand(call, index) != value) { index++ }
            if (index == body.FirstSuccessor(call)) { return false }
            let formal = helperParams[Int64(index - 1)]
            let callback = SingleCall(helper, formal, helperGroup)
            if (callback == ARENA_INVALID_ID || helper.Operand(callback, 0) != formal) { return false }
            let callbackHandler = outerHandler || ArenaKind(helper, callback) == ExprKind.TRY_APPLY
            if (!InlineCompatible(body, lambdaGroup, helper, callback, lambdaReturn, callbackHandler)) {
                return false
            }
            let helperReturn = CallReturn(fn.signature)
            let parameters = HashMap<ValId, ValId>()
            if (!InlineCompatible(helper, helperGroup, body, call, helperReturn, outerHandler)) {
                return false
            }
            let graph = inlineCallGraph ?? ArenaCallGraph(pkg)
            inlineCallGraph = Some(graph)
            if (graph.IsRecursive(id)) { return false }
            InlineGroup(helper, helperGroup, body, call, helperReturn, parameters)
            let expandedCall = SingleCall(body, value, outer)
            ArenaRequire(expandedCall != ARENA_INVALID_ID && body.Operand(expandedCall, 0) == value,
                "inlined helper must use its callback exactly once")
            InlineGroup(body, lambdaGroup, body, expandedCall, lambdaReturn, captures)
        }
        for (user in Users(body, value)) {
            ArenaRequire(ArenaKind(body, user) == ExprKind.DEBUGEXPR, "inlined lambda still has a runtime user")
            body.RemoveExpr(user)
        }
        EraseLambdaBody(body, lambda, ArrayList<GroupId>([lambdaGroup]))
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
            let block = dst.ReadLink(expr).parent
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

    // Existing exception edges are cloned with their handlers. An escaping
    // operation needs a TRY equivalent when the call supplied a landing pad.
    private func InlineThrowingForm(body: ChirFuncArena, expr: ExprId, kind: ExprKind): ExprKind {
        if (body.IsTerminator(expr)) { return kind }
        return match (kind) {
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
                let ty = UInt32(Word(body, expr, 0))
                if (ArenaOptKind(types, ty, TypeKind.TYPE_CLASS)) { ExprKind.TRY_ALLOCATE }
                else if (HasGenerics(ty)) { ExprKind.INVALID }
                else { kind }
            case ExprKind.INTRINSIC =>
                match (ArenaIntrinsicKind(UInt16(Word(body, expr, 1)))) {
                    case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_SET | IntrinsicKind.VARRAY_GET |
                        IntrinsicKind.VARRAY_SET => ExprKind.TRY_INTRINSIC
                    case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.ARRAY_GET_UNCHECKED |
                        IntrinsicKind.ARRAY_SET_UNCHECKED | IntrinsicKind.ARRAY_GET_REF_UNCHECKED |
                        IntrinsicKind.BEGIN_CATCH => kind
                    case _ => ExprKind.INVALID
                }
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
                ExprKind.START_REGION | ExprKind.END_REGION => kind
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
        let outer = if (row.owner == ARENA_INVALID_ID) { Array<ChirTypeId>() }
            else { Decls(types.ReadDefinition(row.owner).genericParams) }
        return AppendArrays(outer, Decls(row.genericParams))
    }

    private func LambdaGenerics(body: ChirFuncArena, lambda: ExprId): Array<ChirTypeId> {
        let owner = body.FunctionId()
        let scopes = ArrayList<Array<ChirTypeId>>()
        var inCFunc = !IsCJFunction(types.ReadFunction(owner).signature)
        var current = lambda
        while (current != ARENA_INVALID_ID) {
            if (ArenaKind(body, current) == ExprKind.LAMBDA) {
                inCFunc = inCFunc || !IsCJFunction(UInt32(Word(body, current, 0)))
                scopes.add(Ids(body, ArenaSpan.Unpack(Word(body, current, 4))))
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
        let owner = types.ReadFunction(fn).owner
        if (owner == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let def = types.ReadDefinition(owner)
        let ty = if (def.kind == 3) { def.extendedType } else { def.typeId }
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
        return (AddClass(name, params, parent), mapping)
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

    private func LiftLambda(source: ChirFuncArena, lambda: ExprId,
        defaults: HashMap<ValId, ArrayList<ValId>>): Unit {
        let value = source.ReadExpr(lambda).result
        let payload = Words(source, lambda)
        let sig = UInt32(payload[0])
        let cfunc = !IsCJFunction(sig)
        let group = source.IdAt(source.OwnedGroups(lambda), 0)
        let groups = ArrayList<GroupId>()
        let rawCaptures = CollectCaptures(source, group, value, groups)
        ArenaRequire(!cfunc || rawCaptures.size == 0, "CFunc lambda cannot capture local values")
        let captures = rawCaptures.map({ capture => BoxMutableCapture(source, capture) })
        let inLambda = HashSet<GroupId>()
        for (child in groups) { inLambda.add(child) }
        let hasEnv = captures.size != 0 || (!cfunc && LambdaEscapes(source, value, scope: Some(inLambda)))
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
        let lifted = if (cfunc) { sig } else { FunctionType(if (hasEnv) { AppendArrays([envRef], argTypes) } else { argTypes }, ret) }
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
        }
        let fnRef = FuncRef(source, fn)
        RewriteLambdaUses(source, value, sig, fnRef, def, visible, captures, selfEnv, inLambda, [])
        if (let Some(params) <- defaults.get(value)) {
            for (param in params) { source.SetParameterDefaultValue(param, fnRef) }
        }
        let typeMap = CloneTypes(source, groups, mapping)
        ChirArenaClone.CloneGroupInto(source, group, target, entry, substitutions, typeMap: Some(typeMap))
        let original = source.ReadGroup(group)
        UpdateFunctionDefaults(target, root, oldHost: source.FunctionId(),
            oldParams: Ids(source, ArenaSpan(start: original.paramStart, len: original.paramLen)))
        pkg.AddFunctionBody(fn, target)
        if (requiresClass) {
            if (pkg.srcCodeImportedFuncs.contains(source.FunctionId())) {
                result.uselessClasses.add(def)
                result.uselessLambdas.add(fn)
            }
            MakeOverrides(def, fn, Substitute(sig, mapping), generics, hasEnv,
                ARENA_INVALID_ID, name)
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
                    case ArenaPayloadFormat.Type => record(UInt32(Word(body, expr, 0)))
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
        instantiated: Array<ChirTypeId>): Unit {
        for (user in Users(body, value)) {
            if (body.IsDeleted(user)) { continue }
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                let result = body.ReadExpr(user).result
                RewriteLambdaUses(body, result, ValueType(body, result), fn, def, generics, captures, selfEnv, inside,
                    Ids(body, ArenaSpan.Unpack(Word(body, user, 0))))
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
                let target = if (selfEnv == ARENA_INVALID_ID) { [fn] } else { [fn, env] }
                let (thisType, superCall) = (Word(body, user, 1), Word(body, user, 2))
                Rewrite(body, user, kind, AppendArrays(target, Operands(body, user, start: 1)),
                    [body.StoreIds(args).Pack(), thisType, superCall])
            }
        }
    }

    private func AllocateEnv(body: ChirFuncArena, user: ExprId, def: DefId, args: Array<ChirTypeId>,
        captures: Array<ValId>, mode: UInt8): ValId {
        return PopulateEnv(body, body.ReadLink(user).parent, user, ClassType(def, args, mode: mode), captures)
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
                for (i in 0..row.auxBits) { name = "RawArray<" + name + ">" }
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
            let id = AddClass(name, visible.toArray(), object, captured: true)
            AddMember(id, "value", valueType)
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

    private func ConvertGlobalUses(count: UInt32): Unit {
        let usesByFunction = pkg.funcUses
        pkg.MarkGlobalUsesDirty()
        for (fn in 0..count) {
            let row = types.ReadFunction(fn)
            if (row.isCFFIWrapper || !IsCJFunction(row.signature) || StripGlobal(Name(row.name)).startsWith("_CC")) { continue }
            if (let Some(uses) <- usesByFunction.get(fn)) {
                var converted = false
                let seen = HashSet<UInt64>()
                for ((owner, expr) in uses) {
                    let key = (UInt64(owner) << 32) | UInt64(expr)
                    if (seen.contains(key)) { continue }
                    seen.add(key)
                    let body = pkg.GetBody(owner).getOrThrow()
                    if (body.IsDeleted(expr)) { continue }
                    let kind = ArenaKind(body, expr)
                    var closure = ARENA_INVALID_ID
                    for (i in 0..body.FirstSuccessor(expr)) {
                        let value = body.Operand(expr, i)
                        if (IsDirectOperand(body, expr, i) || ArenaValueTag(value) != ARENA_FUNCTION ||
                            body.ReadValue(value).meta != fn) { continue }
                        if (closure == ARENA_INVALID_ID) { closure = WrapGlobalFunction(body, expr, fn, value) }
                        converted = true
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
            let thisType = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else {
                let outer = types.ReadDefinition(owner)
                Substitute(if (outer.kind == 3) { outer.extendedType } else { outer.typeId }, mapping)
            }
            MakeOverrides(env, fn, Substitute(sig, mapping), functionArgs, false, thisType, StripGlobal(Name(row.name)))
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
        if (fn.owner == ARENA_INVALID_ID || args.size == 0) { return InstantiateTail(visible, args) }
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
        thisType: ChirTypeId, name: String): Unit {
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
            FunctionType(AppendArrays([env], genericParams), genericRet), attrs.toArray(), owner: def)
        Forward(generic, target, params, ret, inst, hasEnv, thisType)
        if (!HasGenerics(sig)) {
            let specialized = NewFunction(prefix + "$i", types.strings.Intern(ccInstMethod),
                FunctionType(AppendArrays([env], params), ret), attrs.toArray(), owner: def)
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
        let cache = if (concrete) { specialized } else { converted }
        if (let Some(id) <- cache.get(ty)) { return id }
        let row = types.ReadType(ty)
        var result = ty
        if (IsCJFunction(ty)) {
            let def = if (concrete) { Base(ty) } else { GenericBase(ty) }
            let args = if (types.ReadDefinition(def).genericParams.len == 0) { Array<ChirTypeId>() }
                else { Args(ty).map({ arg => WithMode(ConvertType(arg, concrete: false), 0) }) }
            result = Ref(ClassType(def, args, mode: row.modal))
        } else if (row.argLen != 0) {
            let args = Args(ty)
            let updated = args.map({ arg => ConvertType(arg, concrete: concrete && row.kind == ccRefKind) })
            if (args != updated) { result = types.InternType(row, updated) }
        }
        cache[ty] = result
        return result
    }

    private func ConvertSignature(ty: ChirTypeId, genericMethod!: Bool = false): ChirTypeId {
        if (ty == ARENA_INVALID_ID) { return ty }
        let row = types.ReadType(ty)
        let args = Args(ty)
        let updated = Array<ChirTypeId>(args.size, { i =>
            ConvertType(args[i], concrete: !(genericMethod && i + 1 < args.size && IsCJFunction(args[i])))
        })
        return if (args == updated) { ty } else { types.InternType(row, updated) }
    }

    private func ConvertInstructions(body: ChirFuncArena): Unit {
        let count = body.ExprCount()
        for (expr in 0..count) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaKind(body, expr)
            let result = body.ReadExpr(expr).result
            if (DirectCall(kind)) {
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION) { continue }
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
                let invoke = if (kind == ExprKind.APPLY) { ExprKind.INVOKE } else { ExprKind.TRY_INVOKE }
                let overflow = UInt64(OverflowStrategyIndex(OverflowStrategy.NA))
                Rewrite(body, expr, invoke, AppendArrays([FuncRef(body, method)], Operands(body, expr)),
                    [0u64, UInt64(parent), overflow, 1u64, 0u64])
                continue
            }
            if (kind != ExprKind.CLASS_STATIC_CAST && kind != ExprKind.BOX && kind != ExprKind.UNBOX_TO_VALUE) { continue }
            let sourceType = ValueType(body, body.Operand(expr, 0))
            let targetType = ValueType(body, result)
            let source = IsCJFunction(sourceType) || IsClosureValue(sourceType)
            let target = IsCJFunction(targetType) || IsClosureValue(targetType)
            let replacement = match (kind) {
                case ExprKind.CLASS_STATIC_CAST => if (target && !source) { ExprKind.BOX }
                    else if (source && !target) { ExprKind.UNBOX_TO_VALUE } else { kind }
                case ExprKind.BOX => if (source) { ExprKind.CLASS_STATIC_CAST } else { kind }
                case _ => if (target) { ExprKind.CLASS_STATIC_CAST } else { kind }
            }
            if (replacement != kind) { Rewrite(body, expr, replacement, Operands(body, expr), []) }
        }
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

    private func ConvertDeclarations(): Unit {
        while (normalizedFunctions < types.FunctionCount() || normalizedDefinitions < types.DefinitionCount() ||
            normalizedGenerics < types.TypeCount()) {
            while (normalizedFunctions < types.FunctionCount()) {
                let funcId = normalizedFunctions
                var row = types.ReadFunction(funcId)
                row.signature = ConvertSignature(row.signature, genericMethod: Name(row.sourceName) == ccGenericMethod)
                row.sourceSignature = ConvertSignature(row.sourceSignature)
                types.SetFunction(funcId, row)
                normalizedFunctions++
            }
            while (normalizedDefinitions < types.DefinitionCount()) {
                let defId = normalizedDefinitions
                var row = types.ReadDefinition(defId)
                if (!ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    row.superClass = ConvertType(row.superClass)
                    row.extendedType = ConvertType(row.extendedType)
                    row.parents = types.StoreDeclarationIds(Decls(row.parents).map({ ty => ConvertType(ty) }))
                    row.extendInterfaces = types.StoreDeclarationIds(Decls(row.extendInterfaces).map({ ty => ConvertType(ty) }))
                    for (member in Decls(row.members)) { types.UpdateMemberType(member, ConvertType(types.ReadMember(member).typeId)) }
                    row.constructors = types.StoreDeclarationIds(Decls(row.constructors).map({ ctor =>
                        var constructor = types.ReadEnumConstructor(ctor)
                        let signature = ConvertSignature(constructor.signature)
                        let payloads = Decls(constructor.payloadTypes).map({ ty => ConvertType(ty) })
                        if (signature == constructor.signature && payloads == Decls(constructor.payloadTypes)) { return ctor }
                        constructor.signature = signature
                        constructor.payloadTypes = types.StoreDeclarationIds(payloads)
                        let id = types.AddEnumConstructor(constructor)
                        if (let Some(extra) <- pkg.wireMetadata.ctors.get(ctor)) { pkg.wireMetadata.ctors[id] = extra }
                        return id
                    }))
                    row.vtables = types.StoreDeclarationIds(Decls(row.vtables).map(ConvertVTable))
                    types.SetDefinition(defId, row)
                }
                normalizedDefinitions++
            }
            while (normalizedGenerics < types.TypeCount()) {
                let typeId = normalizedGenerics
                let row = types.ReadType(typeId)
                if (row.kind == ccGenericKind && row.auxLen != 0) {
                    let bounds = Array<ChirTypeId>(Int64(row.auxLen), { i => ConvertType(types.TypeAuxiliary(typeId, UInt32(i)), concrete: false) })
                    types.SetTypeAuxiliary(typeId, bounds)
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
        let methods = ArrayList<UInt32>()
        for (slot in Decls(table.methods)) {
            var row = types.ReadVirtualMethod(slot)
            let sig = ConvertSignature(row.signature)
            let original = ConvertSignature(row.originalType, genericMethod: Name(row.name) == ccGenericMethod)
            let parent = ConvertType(row.parent)
            let ret = ConvertType(row.returnType)
            if (sig == row.signature && original == row.originalType && parent == row.parent && ret == row.returnType) {
                methods.add(slot)
                continue
            }
            changed = true
            row.signature = sig
            row.originalType = original
            row.parent = parent
            row.returnType = ret
            methods.add(types.AddVirtualMethod(row))
        }
        if (!changed) { return id }
        table.methods = types.StoreDeclarationIds(methods.toArray())
        return types.AddVTable(table)
    }

    private func ConvertBodyTypes(body: ChirFuncArena): Unit {
        let fn = types.ReadFunction(body.FunctionId())
        let genericMethod = Name(fn.sourceName) == ccGenericMethod
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let row = body.ReadValue(value)
            if (row.typeId == ARENA_INVALID_ID || (ArenaValueTag(value) == ARENA_LOCAL &&
                row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
            let ty = match (ArenaValueTag(value)) {
                case 4 => ConvertSignature(row.typeId, genericMethod: Name(types.ReadFunction(row.meta).sourceName) == ccGenericMethod)
                case 3 => types.ReadGlobal(row.meta).typeId
                case 1 => ConvertType(row.typeId, concrete: !(genericMethod && IsCJFunction(row.typeId)))
                case _ => ConvertType(row.typeId)
            }
            if (ty != row.typeId) { body.UpdateValueType(value, ty) }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len == 0) { continue }
            let old = Ids(body, span)
            let updated = old.map({ ty => ConvertType(ty) })
            if (old != updated) { body.SetCatchTypes(block, updated) }
        }
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaKind(body, expr)
            let span = body.Payload(expr)
            if (span.len == 0) { continue }
            let format = ArenaOpcodePayload(kind)
            match (format) {
                case ArenaPayloadFormat.Type =>
                    let old = UInt32(Word(body, expr, 0))
                    let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                    let ty = ConvertType(old, concrete: !genericArray)
                    if (old != ty) { body.SetExprPayload(expr, [UInt64(ty)]) }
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
                    if (words != old) { body.SetExprPayload(expr, words) }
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
        let boxed = if (IsSpecializedBase(wanted) && !InheritsClosureBase(have, types.ReadType(wanted).defId)) {
            WrapSpecializedBase(body, block, before, input, wanted)
        } else { input }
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

    private func WrapSpecializedBase(body: ChirFuncArena, block: BlockId, before: ExprId, input: ValId,
        base: ChirTypeId): ValId {
        let adapter = Adapter(base)
        let mode = types.ReadType(StripRefs(ValueType(body, input))).modal
        return PopulateEnv(body, block, before, ClassType(adapter, [], mode: mode), [input])
    }

    private func Adapter(specialized: ChirTypeId): DefId {
        let def = types.ReadDefinition(types.ReadType(specialized).defId)
        let name = "$Cw" + Name(def.name)
        if (let Some(existing) <- classes.get(name)) { return existing }
        let parent = Parent(def.typeId)
        let adapter = AddClass(name, [], def.typeId)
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
            FunctionType(AppendArrays([self], genericParams), genericRet), attrs, owner: adapter)
        let (body, entry, values, returnType, slot) = CreateMethodBody(generic)
        let field = Insert(body, entry, ARENA_INVALID_ID, ExprKind.GET_ELEMENT_REF, [values[0]],
            ty: Ref(Ref(parent)), payload: [0u64])
        let target = Insert(body, entry, ARENA_INVALID_ID, ExprKind.LOAD, [field], ty: Ref(parent))
        let invoked = Insert(body, entry, ARENA_INVALID_ID, ExprKind.INVOKE,
            AppendArrays([FuncRef(body, parentMethod), target], values[1..values.size]), ty: returnType,
            payload: [0u64, UInt64(parent), UInt64(OverflowStrategyIndex(OverflowStrategy.NA)), 1u64, 0u64])
        Return(body, entry, invoked, slot)
        let method = NewFunction("_CC" + name + "$i", types.strings.Intern(ccInstMethod),
            FunctionType(AppendArrays([self], params), ret), attrs, owner: adapter)
        let (directBody, directEntry, directParams, directRet, directSlot) = CreateMethodBody(method)
        let boxed = Array<ValId>(params.size, { i =>
            ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, directParams[i + 1], genericParams[i])
        })
        let called = Insert(directBody, directEntry, ARENA_INVALID_ID, ExprKind.APPLY,
            AppendArrays([FuncRef(directBody, generic), directParams[0]], boxed),
            ty: genericRet, payload: [0u64, UInt64(types.ReadDefinition(adapter).typeId), 0u64])
        let unboxed = ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, called, directRet)
        Return(directBody, directEntry, unboxed, directSlot)
        return adapter
    }

    private func CastOperand(body: ChirFuncArena, expr: ExprId, index: UInt32, expected: ChirTypeId): Unit {
        let value = body.Operand(expr, index)
        let replacement = Adapt(body, body.ReadLink(expr).parent, expr, value, expected)
        if (replacement != value) { body.ReplaceOperand(expr, index, replacement) }
    }

    private func CastArguments(body: ChirFuncArena, expr: ExprId, start: UInt32, args: Array<ChirTypeId>): Unit {
        let count = min(body.FirstSuccessor(expr) - start, UInt32(args.size))
        for (i in 0..count) { CastOperand(body, expr, start + i, args[Int64(i)]) }
    }

    private func ReconcileCall(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Unit {
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let fn = types.ReadFunction(body.ReadValue(callee).meta)
        let original = Args(fn.signature)
        let thisType = UInt32(Word(body, expr, 1))
        let mapping = GenericMap(Decls(fn.genericParams), Ids(body, ArenaSpan.Unpack(Word(body, expr, 0))))
        if (fn.owner != ARENA_INVALID_ID && thisType != ARENA_INVALID_ID) {
            let def = types.ReadDefinition(fn.owner)
            for ((key, value) in GenericMap(Decls(def.genericParams), Args(StripRefs(thisType)))) { mapping[key] = value }
        }
        let params = original.map({ ty => Substitute(ty, mapping) })
        let isDispatch = Dispatch(kind)
        let staticDispatch = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
        let drop = if (isDispatch && !staticDispatch) { 1 } else { 0 }
        CastArguments(body, expr, if (isDispatch) { 2u32 } else { 1u32 }, params[drop..params.size - 1])
        let result = body.ReadExpr(expr).result
        if (result == ARENA_INVALID_ID) { return }
        if (isDispatch && thisType != ARENA_INVALID_ID && IsClosureClass(thisType)) {
            let parent = StripRefs(thisType)
            let parentDef = types.ReadDefinition(types.ReadType(parent).defId)
            if (Name(parentDef.name).startsWith("$Cg")) {
                let expected = Args(parent)
                let actual = ValueType(body, result)
                let block = body.ReadLink(expr).parent
                for (i in 0..expected.size - 1) {
                    let value = body.Operand(expr, UInt32(i + 2))
                    let ty = expected[i]
                    if (!IsReferenceABI(ty)) {
                        let boxed = ConvertABIValue(body, block, expr, value, BoxRef(ty))
                        body.ReplaceOperand(expr, UInt32(i + 2), boxed)
                    }
                }
                let ret = expected[expected.size - 1]
                let abiType = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
                if (actual != abiType) { RewriteResult(body, expr, abiType, actual, adaptClosure: IsClosureClass(actual)) }
                return
            }
        }
        let actual = ValueType(body, result)
        if (IsSpecializedBase(actual) && !IsSpecializedBase(original[original.size - 1])) {
            let base = StripRefs(actual)
            let generic = Ref(WithMode(Parent(base), types.ReadType(base).modal))
            RewriteResult(body, expr, generic, actual, adaptClosure: true)
        }
    }

    private func RewriteResult(body: ChirFuncArena, expr: ExprId, newType: ChirTypeId, oldType: ChirTypeId,
        adaptClosure!: Bool): Unit {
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

    private func ReconcileOverride(body: ChirFuncArena): Unit {
        let fn = types.ReadFunction(body.FunctionId())
        if (fn.sourceSignature == ARENA_INVALID_ID) { return }
        let root = body.ReadGroup(body.RootGroup())
        let inherited = Args(fn.sourceSignature)
        for (i in 0..min(root.paramLen, UInt32(inherited.size - 1))) {
            let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
            let actual = ValueType(body, param)
            let ancestor = inherited[Int64(i)]
            if (!IsSpecializedBase(actual) || !IsClosureClass(ancestor) ||
                !Name(types.ReadDefinition(types.ReadType(StripRefs(ancestor)).defId).name).startsWith("$Cg")) { continue }
            let users = Users(body, param)
            if (users.isEmpty()) { continue }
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

    private func ReconcileABI(body: ChirFuncArena): Unit {
        if (body.RootGroup() == ARENA_INVALID_ID) { return }
        let groups = ArrayList<GroupId>()
        Groups(body, body.RootGroup(), groups)
        for (group in groups) {
            for (expr in Expressions(body, group)) {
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
                            if (!InheritsClosureBase(StripRefs(source), types.ReadType(base).defId)) {
                                let block = body.ReadLink(expr).parent
                                body.ReplaceOperand(expr, 0, WrapSpecializedBase(body, block, expr, value, base))
                            }
                        }
                    case ExprKind.STORE =>
                        let dest = ValueType(body, body.Operand(expr, 1))
                        if (types.ReadType(dest).kind == ccRefKind) { CastOperand(body, expr, 0, types.TypeArgument(dest, 0)) }
                    case ExprKind.STORE_ELEMENT_REF =>
                        let field = FieldType(ValueType(body, body.Operand(expr, 1)), Words(body, expr))
                        if (field != ARENA_INVALID_ID) { CastOperand(body, expr, 0, field) }
                    case ExprKind.TUPLE =>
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
                                    CastArguments(body, expr, 1, Decls(ctor.payloadTypes))
                                }
                            }
                        }
                    case ExprKind.RAW_ARRAY_INIT_BY_VALUE =>
                        let ty = StripRefs(ValueType(body, body.Operand(expr, 0)))
                        CastOperand(body, expr, 2, types.TypeArgument(ty, 0))
                    case ExprKind.SPAWN | ExprKind.TRY_SPAWN =>
                        let execute = UInt32(Word(body, expr, 0))
                        if (execute != ARENA_INVALID_ID) {
                            let args = Args(types.ReadFunction(execute).signature)
                            CastArguments(body, expr, 0, args[0..args.size - 1])
                        }
                    case _ => ()
                }
            }
        }
        ReconcileOverride(body)
    }
}
