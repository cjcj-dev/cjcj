package cjcj::codegen

import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::mangle.DecimalToManglingNumber
import cjcj::chir.*

// Declaration IDs and spans belong to one package. Keep them in the arena's
// original order: vtable indices and inherited field positions are ABI data.
public class ArenaCGDeclarations {
    let pkg: ChirArenaPackage
    public let types: ChirTypeReader

    let localTypes: Option<ArenaLocalInternPool>

    public init(pkg: ChirArenaPackage, localTypes!: Option<ArenaLocalInternPool> = None) {
        this.localTypes = localTypes
        this.pkg = pkg
        types = pkg.typeArena
    }

    public func Name(id: StrId): String {
        if (id == ARENA_INVALID_ID) { return "" }
        if (ArenaIsProvisionalId(id)) { return localTypes.getOrThrow().ReadString(id) }
        return types.ReadString(id)
    }

    func TypeRow(id: ChirTypeId): TypeSlot {
        if (ArenaIsProvisionalId(id)) { return localTypes.getOrThrow().ReadType(id) }
        return types.ReadType(id)
    }

    func Argument(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (ArenaIsProvisionalId(id)) { return localTypes.getOrThrow().TypeArgument(id, index) }
        return types.TypeArgument(id, index)
    }

    func Bound(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (ArenaIsProvisionalId(id)) { return localTypes.getOrThrow().TypeAuxiliary(id, index) }
        return types.TypeAuxiliary(id, index)
    }

    func IsDynamic(id: ChirTypeId): Bool {
        let row = TypeRow(id)
        if (row.typeKind == TypeKind.TYPE_GENERIC || row.typeKind == TypeKind.TYPE_THIS) { return true }
        for (i in 0..row.argLen) { if (IsDynamic(Argument(id, i))) { return true } }
        return false
    }

    public func DefinitionOf(id: ChirTypeId): DefSlot {
        types.ReadDefinition(TypeRow(id).defId)
    }

    public func MemberAt(fields: ArenaSpan, index: UInt32): ArenaMemberSlot {
        types.ReadMember(types.DeclarationIdAt(fields, index))
    }

    public func ConstructorAt(constructors: ArenaSpan, index: UInt32): ArenaEnumConstructorSlot {
        types.ReadEnumConstructor(types.DeclarationIdAt(constructors, index))
    }

    // The type of an inherited member is expressed in the declaring type's
    // binders. Supply its owner along with the member so callers can specialize it.
    public func VisitDeclaredFields(id: DefId, visit: (DefId, ArenaMemberSlot) -> Unit): Unit {
        let def = types.ReadDefinition(id)
        if (def.superClass != ARENA_INVALID_ID) {
            VisitDeclaredFields(types.ReadType(def.superClass).defId, visit)
        }
        for (i in 0..def.members.len) { visit(id, MemberAt(def.members, i)) }
    }

    public func DirectInterfaces(id: DefId): ArrayList<ChirTypeId> {
        let def = types.ReadDefinition(id)
        let result = ArrayList<ChirTypeId>()
        for (i in 0..def.parents.len) {
            let parent = types.DeclarationIdAt(def.parents, i)
            if (parent != def.superClass) { result.add(parent) }
        }
        return result
    }

    public func VTableSizeOf(id: DefId): UInt16 {
        var def = types.ReadDefinition(id)
        if (def.isInterface) { return 0 }
        var count = 1u16
        while (def.superClass != ARENA_INVALID_ID) {
            def = DefinitionOf(def.superClass)
            count++
        }
        return count
    }

    public func VirtualMethods(id: DefId, parent: ChirTypeId): ArenaSpan {
        let tables = types.ReadDefinition(id).vtables
        for (i in 0..tables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(tables, i))
            if (table.parent == parent) { return table.methods }
        }
        return ArenaSpan()
    }

    public func VirtualMethodAt(methods: ArenaSpan, index: UInt32): ArenaVirtualMethodSlot {
        types.ReadVirtualMethod(types.DeclarationIdAt(methods, index))
    }

    // References to coalesced declarations can carry their own symbol name.
    public func FunctionName(id: FuncId, referenceName!: StrId = ARENA_INVALID_ID): String {
        Name(if (referenceName == ARENA_INVALID_ID) { types.ReadFunction(id).name } else { referenceName })
    }

    public func GlobalName(id: GlobalId, referenceName!: StrId = ARENA_INVALID_ID): String {
        Name(if (referenceName == ARENA_INVALID_ID) { types.ReadGlobal(id).name } else { referenceName })
    }
}

// A field of an instantiated nominal can have a type which was never interned
// in the input. Keep the original row and resolve its arguments in the declaring
// type's binder environment, including when crossing a parameterized superclass.
class ArenaCGTypeUse {
    let decls: ArenaCGDeclarations
    let id: ChirTypeId
    let row: TypeSlot
    private let originalModal: UInt8
    private let explicitArgs: Option<Array<ArenaCGTypeUse>>
    let bindings: Option<HashMap<ChirTypeId, ArenaCGTypeUse>>
    prop kind: TypeKind { get() { row.typeKind } }

    init(decls: ArenaCGDeclarations, id: ChirTypeId,
        bindings!: Option<HashMap<ChirTypeId, ArenaCGTypeUse>> = None) {
        this.decls = decls
        this.id = id
        row = decls.TypeRow(id)
        originalModal = row.modal
        this.bindings = bindings
        explicitArgs = None
    }

    init(decls: ArenaCGDeclarations, kind: TypeKind, args!: Array<ArenaCGTypeUse> = [], auxBits!: UInt64 = 0) {
        this.decls = decls
        id = ARENA_INVALID_ID
        var descriptor = TypeSlot()
        descriptor.auxBits = auxBits
        descriptor.kind = UInt8(TypeKindIndex(kind))
        descriptor.argLen = UInt32(args.size)
        row = descriptor
        originalModal = row.modal
        explicitArgs = Some(args)
        bindings = None
    }

    private init(original: ArenaCGTypeUse, modal: UInt8, args: Option<Array<ArenaCGTypeUse>>) {
        decls = original.decls
        id = original.id
        bindings = original.bindings
        var descriptor = original.row
        descriptor.modal = modal
        row = descriptor
        originalModal = original.originalModal
        explicitArgs = args
    }

    prop cacheable: Bool {
        get() { id != ARENA_INVALID_ID && bindings.isNone() && explicitArgs.isNone() && row.modal == originalModal }
    }

    func WithModal(modal: UInt8): ArenaCGTypeUse {
        if (kind == TypeKind.TYPE_REFTYPE || kind == TypeKind.TYPE_BOXTYPE) {
            let base = Arg(0)
            let actual = base.WithModal(modal)
            if (!refEq(base, actual)) { return ArenaCGTypeUse(this, 0, Some([actual])) }
            return this
        }
        if (row.modal == modal) { return this }
        return ArenaCGTypeUse(this, modal, explicitArgs)
    }

    func RuntimeName(): String {
        if (row.defId == ARENA_INVALID_ID) { return TypeString() }
        let def = decls.types.ReadDefinition(row.defId)
        let pkg = decls.Name(def.packageName)
        let base = (if (pkg.isEmpty()) { "" } else { pkg + ":" }) + decls.Name(def.sourceName)
        if (row.argLen == 0) { return base }
        let args = Array<String>(Int64(row.argLen), { i => Arg(UInt32(i)).RuntimeName() })
        return base + "<" + String.join(args, delimiter: ",") + ">"
    }

    func Matches(candidate: ArenaCGTypeUse): Bool {
        if (candidate.kind == TypeKind.TYPE_GENERIC) { return true }
        if (row.kind != candidate.row.kind || row.defId != candidate.row.defId || row.argLen != candidate.row.argLen) { return false }
        for (i in 0..row.argLen) { if (!Arg(i).Matches(candidate.Arg(i))) { return false } }
        return true
    }

    func Super(): Option<ArenaCGTypeUse> {
        let def = decls.types.ReadDefinition(row.defId)
        if (def.superClass == ARENA_INVALID_ID) { return None }
        return Member(def.superClass, MemberBindings(def))
    }

    private func MemberBindings(def: DefSlot): Option<HashMap<ChirTypeId, ArenaCGTypeUse>> {
        if (def.genericParams.len == 0) { return None }
        let env = HashMap<ChirTypeId, ArenaCGTypeUse>()
        for (i in 0..def.genericParams.len) { env[decls.types.DeclarationIdAt(def.genericParams, i)] = Arg(i) }
        return Some(env)
    }

    private func Member(member: ChirTypeId, bindings: Option<HashMap<ChirTypeId, ArenaCGTypeUse>>): ArenaCGTypeUse {
        if (let Some(env) <- bindings) {
            let row = decls.types.ReadType(member)
            if (let Some(actual) <- env.get(member)) { return actual.WithModal(row.modal) }
            // Modal views of a binder have separate type IDs. Within this
            // definition the unique CHIR identifier selects its data binder.
            if (row.typeKind == TypeKind.TYPE_GENERIC && row.modal != 0) {
                for ((formal, actual) in env where decls.types.ReadType(formal).nameId == row.nameId) {
                    return actual.WithModal(row.modal)
                }
            }
        }
        return ArenaCGTypeUse(decls, member, bindings: bindings)
    }

    func Arg(index: UInt32): ArenaCGTypeUse {
        if (let Some(args) <- explicitArgs) { return args[Int64(index)] }
        let arg = decls.Argument(id, index)
        return Member(arg, bindings)
    }

    func Instantiate(member: ChirTypeId): ArenaCGTypeUse {
        Member(member, MemberBindings(decls.types.ReadDefinition(row.defId)))
    }

    func StripRefs(): ArenaCGTypeUse {
        if (kind == TypeKind.TYPE_REFTYPE) { return Arg(0).StripRefs() }
        return this
    }

    func TypeString(): String {
        let args = Array<String>(Int64(row.argLen), { i => Arg(UInt32(i)).TypeString() })
        let text = match (kind) {
            case TypeKind.TYPE_REFTYPE => args[0] + "&"
            case TypeKind.TYPE_GENERIC => "Generic-" + decls.Name(row.nameId)
            case TypeKind.TYPE_FUNC =>
                let params = ArrayList<String>(args[0..args.size - 1])
                if ((row.flags & 3) == 3) { params.add("...") }
                let fn = "(" + String.join(params.toArray(), delimiter: ", ") + ") -> " + args[args.size - 1]
                if ((row.flags & 2) != 0) { "CFunc<" + fn + ">" } else { fn }
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                TypeKindName(kind) + "-" + NominalIdentifier(decls.types.ReadDefinition(row.defId)) +
                    (if (args.isEmpty()) { "" } else { "<" + String.join(args, delimiter: ", ") + ">" })
            case TypeKind.TYPE_TUPLE => "Tuple(" + String.join(args, delimiter: ",") + ")"
            case TypeKind.TYPE_BOXTYPE | TypeKind.TYPE_CPOINTER => TypeKindName(kind) + "<" + args[0] + ">"
            case TypeKind.TYPE_VARRAY => "VArray<" + args[0] + ", $" + row.auxBits.toString() + ">"
            case TypeKind.TYPE_RAWARRAY =>
                var nested = args[0]
                for (_ in 0..row.auxBits) { nested = "RawArray<" + nested + ">" }
                nested
            case _ => TypeKindName(kind)
        }
        if (row.modal == 0) { return text }
        return text + " " + ModalInfo(if (row.modal == 1) { CHIRMode.MAYBE } else { CHIRMode.MUST }).ToString()
    }

    func Fields(): ArrayList<ArenaCGTypeUse> {
        let fields = ArrayList<ArenaCGTypeUse>()
        AppendFields(fields)
        return fields
    }

    private func AppendFields(fields: ArrayList<ArenaCGTypeUse>): Unit {
        let def = decls.types.ReadDefinition(row.defId)
        let env = MemberBindings(def)
        if (def.superClass != ARENA_INVALID_ID) {
            let parent = Member(def.superClass, env)
            (if (row.modal == 0) { parent } else { parent.WithModal(row.modal) }).AppendFields(fields)
        }
        for (i in 0..def.members.len) {
            let field = decls.MemberAt(def.members, i)
            let ty = Member(field.typeId, env)
            fields.add(if (row.modal != 0 && !ArenaDeclAttr(field.attrBits, field.attrHigh, Attribute.DEMODE)) {
                ty.WithModal(row.modal)
            } else { ty })
        }
    }

    private func ArgNames(count: UInt32, forTI: Bool, genericName: Option<(ArenaCGTypeUse) -> String>): String {
        String.join(Array<String>(Int64(count), { i => Arg(UInt32(i)).Name(forTI: forTI, genericName: genericName) }), delimiter: ",")
    }

    func Name(forTI!: Bool = false, genericName!: Option<(ArenaCGTypeUse) -> String> = None): String {
        match (kind) {
            case TypeKind.TYPE_REFTYPE => return Arg(0).Name(forTI: forTI, genericName: genericName)
            case TypeKind.TYPE_GENERIC =>
                if (let Some(format) <- genericName) { return format(this) }
                return decls.Name(UInt32(row.auxBits))
            case TypeKind.TYPE_VOID => return if (genericName.isSome()) { UNIT_TYPE_STR } else { "Unit" }
            case TypeKind.TYPE_FUNC => return "(" + ArgNames(row.argLen - 1, forTI, genericName) + ")->" + Arg(row.argLen - 1).Name(forTI: forTI, genericName: genericName)
            case TypeKind.TYPE_BOXTYPE =>
                let payload = Arg(0).Name(forTI: forTI, genericName: genericName)
                return if (forTI) { payload } else { "Box<" + payload + ">" }
            case TypeKind.TYPE_TUPLE => return "Tuple<" + ArgNames(row.argLen, forTI, genericName) + ">"
            case TypeKind.TYPE_RAWARRAY => return "RawArray<" + Arg(0).Name(forTI: forTI, genericName: genericName) + ">"
            case TypeKind.TYPE_CPOINTER => return "CPointer<" + Arg(0).Name(forTI: forTI, genericName: genericName) + ">"
            case TypeKind.TYPE_VARRAY => return "VArray<" + Arg(0).Name(forTI: forTI, genericName: genericName) + "," + row.auxBits.toString() + ">"
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                let def = decls.types.ReadDefinition(row.defId)
                if (row.argLen != 0 && decls.pkg.IsAutoEnvClass(row.defId) && ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) {
                    return "Closure<(" + ArgNames(row.argLen - 1, true, genericName) + ")->" + Arg(row.argLen - 1).Name(forTI: true, genericName: genericName) + ">"
                }
                let owner = if (def.genericDecl == ARENA_INVALID_ID) { def } else { decls.types.ReadDefinition(def.genericDecl) }
                var pkg = decls.Name(owner.packageName)
                if (genericName.isNone() && let Some(i) <- pkg.indexOf("::")) { pkg = pkg[0..i] + "/" + pkg[i + 2..] }
                let name = QualifiedIdentifier(def)
                return pkg + ":" + name + (if (row.argLen == 0) { "" } else { "<" + ArgNames(row.argLen, forTI, genericName) + ">" })
            case _ => return TypeKindName(kind)
        }
    }

    func IsAutoEnv(): Bool {
        return kind == TypeKind.TYPE_CLASS && decls.pkg.IsAutoEnvClass(row.defId)
    }

    func IsAutoEnvBase(): Bool {
        if (!IsAutoEnv()) { return false }
        let def = decls.types.ReadDefinition(row.defId)
        return ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)
    }

    func ContainsGeneric(): Bool {
        if (kind == TypeKind.TYPE_GENERIC) { return true }
        for (i in 0..row.argLen) { if (Arg(i).ContainsGeneric()) { return true } }
        return false
    }

    func IsDynamic(): Bool {
        if (cacheable) { return decls.IsDynamic(id) }
        if (kind == TypeKind.TYPE_GENERIC || kind == TypeKind.TYPE_THIS) { return true }
        for (i in 0..row.argLen) { if (Arg(i).IsDynamic()) { return true } }
        return false
    }

    func EnumCaseName(index: Int64): String {
        let def = decls.types.ReadDefinition(row.defId)
        let prefix = decls.Name(def.packageName) + ":" + QualifiedIdentifier(def) + ":" + index.toString()
        if (row.argLen == 0 || IsDynamic()) { return prefix }
        return prefix + "<" + ArgNames(row.argLen, false, None) + ">"
    }

    func TypeTemplateName(): String {
        if (row.defId != ARENA_INVALID_ID) {
            if (IsAutoEnvBase()) { return "Closure.tt" }
            let def = decls.types.ReadDefinition(row.defId)
            let owner = if (def.genericDecl == ARENA_INVALID_ID) { def } else { decls.types.ReadDefinition(def.genericDecl) }
            return decls.Name(owner.packageName) + ":" + QualifiedIdentifier(def) + ".tt"
        }
        return (if (kind == TypeKind.TYPE_FUNC) { "CFunc" } else { TypeKindName(kind) }) + ".tt"
    }

    private func QualifiedIdentifier(def: DefSlot): String {
        let source = decls.Name(def.sourceName)
        if (source.isEmpty() || (ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.PRIVATE) &&
            decls.pkg.DefinitionLinkTypeInfo(row.defId) == BasicLinkage.INTERNAL)) { return NominalIdentifier(def) }
        return source
    }

    func NominalIdentifier(def: DefSlot): String {
        let name = decls.Name(def.name)
        return if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
    }

    func Mangle(): String {
        let args = Array<String>(Int64(row.argLen), { i => Arg(UInt32(i)).Mangle() })
        let all = String.join(args, delimiter: "")
        let body = match (kind) {
            case TypeKind.TYPE_REFTYPE => args[0]
            case TypeKind.TYPE_CPOINTER => "P" + args[0]
            case TypeKind.TYPE_VARRAY | TypeKind.TYPE_RAWARRAY =>
                (if (kind == TypeKind.TYPE_VARRAY) { "V" } else { "A" }) + DecimalToManglingNumber(row.auxBits.toString()) + args[0]
            case TypeKind.TYPE_TUPLE => "T" + DecimalToManglingNumber(row.argLen.toString()) + all + "E"
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                let prefix = if (kind == TypeKind.TYPE_CLASS) { "C" } else if (kind == TypeKind.TYPE_STRUCT) { "R" } else { "N" }
                prefix + StripCangjiePrefix(NominalIdentifier(decls.types.ReadDefinition(row.defId))) + all
            case TypeKind.TYPE_FUNC =>
                (if ((row.flags & 2) != 0) { "FC" } else { "F0" }) + args[args.size - 1] +
                    (if (args.size == 1) { "v" } else { String.join(args[0..args.size - 1], delimiter: "") }) + "E"
            case _ =>
                let primitive = ManglePrimitive(kind)
                if (primitive.isEmpty()) { throw IllegalArgumentException("cannot mangle " + Name()) }
                primitive
        }
        return body + (if (row.modal == 1) { "QlE" } else if (row.modal == 2) { "QLE" } else { "" })
    }
}

func ArenaDeclAttr(low: UInt64, high: UInt64, attr: Attribute): Bool {
    let index = AttributeIndex(attr)
    return ((if (index < 64) { low } else { high }) & (1u64 << UInt64(index % 64))) != 0
}
