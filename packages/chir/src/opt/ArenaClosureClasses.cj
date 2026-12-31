package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

extend ArenaClosureConversionPass {
    func Name(id: StrId): String {
        if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) }
    }

    func StripGlobal(name: String): String {
        if (name.startsWith("@")) { name[1..] } else { name }
    }

    func DefinitionName(ty: TypeSlot): String {
        let name = Name(types.ReadDefinition(ty.defId).name)
        return if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
    }

    func Mangled(name: String, prefix: String): String {
        let bare = StripGlobal(name)
        return if (bare.startsWith("_C")) { ReplaceManglePrefixWith(bare, prefix) } else { prefix + bare }
    }

    func PackageSymbolTag(): String {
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

    func AddClass(name: String, genericParams: Array<ChirTypeId>, parent: ChirTypeId,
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

    func AddMember(def: DefId, name: String, ty: ChirTypeId): Unit {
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

    func NewGeneric(name: String, source: String): ChirTypeId {
        var row = TypeSlot()
        row.kind = ccGenericKind
        row.binderId = types.ReserveBinder()
        row.nameId = types.strings.Intern(name)
        row.auxBits = UInt64(types.strings.Intern(source))
        return types.InternType(row, [])
    }

    func NewFunction(name: String, source: StrId, signature: ChirTypeId, attrs: Array<Attribute>,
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

    func GenericBase(sig: ChirTypeId): DefId {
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

    func Base(sig: ChirTypeId): DefId {
        let generic = GenericBase(sig)
        if (HasGenerics(sig)) { return generic }
        let name = ConcreteBaseName(sig)
        if (let Some(def) <- classes.get(name)) { return def }
        let def = AddClass(name, [], BaseType(generic, WithMode(sig, 0)), ClosureClassKind.SPECIALIZED_BASE)
        AbstractMethod(def, ccInstMethod, "$vi", Args(sig))
        return def
    }

    func BaseType(def: DefId, sig: ChirTypeId): ChirTypeId {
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

    func RegisterVTables(start: DefId, end: DefId): Unit {
        for (id in start..end) {
            if (IsClosureClass(types.ReadDefinition(id).typeId)) { RegisterVTables(id) }
        }
    }

    func RegisterVTables(def: DefId): Unit {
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
}
