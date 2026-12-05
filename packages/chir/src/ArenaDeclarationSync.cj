package cjcj::chir

import std.collection.*
import cjcj::basic.Linkage as BasicLinkage

// Run after the last arena editor and before CodeGen starts its module workers.
public func SyncArenaDeclarationsToColdPackage(arena: ChirArenaPackage, cold: Package, builder: CHIRBuilder): Unit {
    ColdDeclarationProjection(arena, cold, builder).Run()
}

public struct ArenaParameterMetadata {
    public let sourceName: String
    public let typeId: ChirTypeId
    public let factory: StrId

    init(sourceName: String, typeId: ChirTypeId, factory: StrId) {
        this.sourceName = sourceName
        this.typeId = typeId
        this.factory = factory
    }
}

public class ArenaCodeGenHandles {
    public let types: Array<Type>
    public let parameters: HashMap<FuncId, Array<ArenaParameterMetadata>>

    init(types: Array<Type>, parameters: HashMap<FuncId, Array<ArenaParameterMetadata>>) {
        this.types = types
        this.parameters = parameters
    }
}

// Retain the canonical body operands and the reflection fields that outlive body emission.
public func PrepareArenaCodeGenHandles(arena: ChirArenaPackage, cold: Package, builder: CHIRBuilder): ArenaCodeGenHandles {
    let parameters = HashMap<FuncId, Array<ArenaParameterMetadata>>()
    let projection = ColdDeclarationProjection(arena, cold, builder, reflectionParams: parameters)
    projection.Run()
    let handles = Array<Type>(Int64(arena.typeArena.TypeCount()), { i => projection.Ty(UInt32(i)) })
    arena.typeArena.BindProjectedTypes(handles)
    projection.FillGenericBounds()
    return ArenaCodeGenHandles(handles, parameters)
}

// Projection and CodeGen resolve the same slot shapes through their respective
// declaration and binder tables.
public func DecodeArenaColdType(context: CHIRContext, types: ChirTypeReader, id: ChirTypeId, row: TypeSlot,
    typeAt: (ChirTypeId) -> Type, definitionAt: (DefId) -> CustomTypeDef,
    genericAt: (ChirTypeId, TypeSlot, ModalInfo) -> GenericType): Type {
    let modal = match (row.modal) {
        case 0 => ModalInfo()
        case 1 => ModalInfo(CHIRMode.MAYBE)
        case 2 => ModalInfo(CHIRMode.MUST)
        case _ => throw IllegalArgumentException("invalid type modal")
    }
    let kind = ArenaWireTypeKind(row.kind)
    match (kind) {
        case TypeKind.TYPE_GENERIC => return genericAt(id, row, modal)
        case TypeKind.TYPE_THIS => return context.GetThisTy(modal: modal)
        case TypeKind.TYPE_INVALID => return context.GetInvalidTy()
        case _ => ()
    }
    let args = ArrayList<Type>(Int64(row.argLen), { i => typeAt(types.TypeArgument(id, UInt32(i))) })
    return match (kind) {
        case TypeKind.TYPE_FUNC =>
            let ret = args.remove(at: args.size - 1)
            context.GetFuncTy(args, ret, hasVarLenParam: (row.flags & 1) != 0, isCFunc: (row.flags & 2) != 0,
                modal: modal)
        case TypeKind.TYPE_TUPLE => context.GetTupleTy(args, modal: modal)
        case TypeKind.TYPE_RAWARRAY => context.GetRawArrayTy(args[0], dims: row.auxBits, modal: modal)
        case TypeKind.TYPE_VARRAY => context.GetVArrayTy(args[0], row.auxBits, modal: modal)
        case TypeKind.TYPE_REFTYPE => context.GetRefTy(args[0])
        case TypeKind.TYPE_BOXTYPE => context.GetBoxTy(args[0])
        case TypeKind.TYPE_CPOINTER => context.GetCPointerTy(args[0], modal: modal)
        case TypeKind.TYPE_STRUCT => context.GetStructTy((definitionAt(row.defId) as StructDef).getOrThrow(), args, modal: modal)
        case TypeKind.TYPE_ENUM => context.GetEnumTy((definitionAt(row.defId) as EnumDef).getOrThrow(), args, modal: modal)
        case TypeKind.TYPE_CLASS => context.GetClassTy((definitionAt(row.defId) as ClassDef).getOrThrow(), args, modal: modal)
        case _ => context.GetBuiltinTy(kind, modal)
    }
}

private let coldLinkages = [Linkage.WEAK_ODR, Linkage.EXTERNAL, Linkage.INTERNAL, Linkage.LINKONCE_ODR,
    Linkage.EXTERNAL_WEAK]
private let coldBasicLinkages = [BasicLinkage.WEAK_ODR, BasicLinkage.EXTERNAL, BasicLinkage.INTERNAL,
    BasicLinkage.LINKONCE_ODR, BasicLinkage.EXTERNAL_WEAK]

class ColdDeclarationProjection {
    let arena: ChirArenaPackage
    let types: ChirTypeArena
    let cold: Package
    let builder: CHIRBuilder
    let context: CHIRContext
    let existingDefs = HashMap<DefId, CustomTypeDef>()
    let defs = HashMap<DefId, CustomTypeDef>()
    let funcs = HashMap<FuncId, Function>()
    let globals = HashMap<GlobalId, GlobalVar>()
    let functionAliases = HashSet<UInt64>()
    let globalAliases = HashSet<UInt64>()
    let existingGenerics = HashMap<ChirTypeId, GenericType>()
    let existingTypes = HashMap<ChirTypeId, Type>()
    let usedGenerics = ArrayList<ChirTypeId>()
    let decoded = HashMap<ChirTypeId, Type>()
    let parameters = HashMap<UInt64, Parameter>()
    let detachedParams = HashMap<UInt64, ValId>()

    let reflectionParams: Option<HashMap<FuncId, Array<ArenaParameterMetadata>>>

    init(arena: ChirArenaPackage, cold: Package, builder: CHIRBuilder,
        reflectionParams!: Option<HashMap<FuncId, Array<ArenaParameterMetadata>>> = None) {
        this.reflectionParams = reflectionParams
        this.arena = arena
        this.types = arena.typeArena
        this.cold = cold
        this.builder = builder
        this.context = builder.context
    }

    func Name(id: StrId): String { if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) } }
    func Ids(span: ArenaSpan): Array<UInt32> {
        Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
    }

    func Run(restoreBodies!: Bool = false, linkExtensions!: Bool = true): Unit {
        let existingNominals = ArrayList<CustomType>()
        for (bucketMap in [context.constAllocatedTys, context.dynamicAllocatedTys]) {
            for ((_, bucket) in bucketMap) {
                for (ty in bucket) {
                    if (let Some(generic) <- (ty as GenericType)) {
                        BindGeneric(generic)
                    } else if (reflectionParams.isSome() && let Some(id) <- types.BoundType(ty)) {
                        existingTypes[id] = ty
                    }
                    if (let Some(custom) <- (ty as CustomType)) {
                        existingNominals.add(custom)
                        RememberDefinition(custom.GetCustomTypeDef())
                    }
                }
            }
        }
        RemoveOldExtensionLinks()
        ReserveDefinitions()
        for (fn in cold.GetGlobalFunctionsRef()) {
            for (param in fn.GetGenericTypeParamsRef()) { BindGeneric(param) }
        }
        let retainedFunctions = ReserveFunctions()
        let retainedGlobals = ReserveGlobals()
        for (id in 0..types.DefinitionCount()) {
            if (types.ReadDefinition(id).name != ARENA_INVALID_ID) {
                FillDefinition(id, defs[id], linkExtensions)
            }
        }
        if (reflectionParams.isNone()) {
            for ((_, fn) in funcs) { fn.ClearParamDftValHostFunc() }
        }
        var hasImportedFunctions = false
        for ((id, fn) in funcs) {
            FillFunction(id, fn)
            hasImportedFunctions = hasImportedFunctions || fn.TestAttr(Attribute.IMPORTED)
        }
        for ((id, global) in globals) { FillGlobal(id, global) }
        for (fn in retainedFunctions) { CopyAliasMetadata(fn, funcs[types.BoundFunction(fn).getOrThrow()]) }
        for (global in retainedGlobals) { CopyAliasMetadata(global, globals[types.BoundGlobal(global).getOrThrow()]) }
        RestoreOperandAliases(hasImportedFunctions)
        if (restoreBodies) {
            for ((id, fn) in funcs where types.ReadFunction(id).defined) {
                ColdBodyProjection(this, arena.GetBody(id).getOrThrow(), fn).Run()
            }
        }
        FillGenericBounds()
        // Interned nominal types can outlive the declarations they were calculated
        // from, including layouts cached before the arena added finalizer fields.
        for (custom in existingNominals) { custom.ResetAllInstantiatedType() }
        for ((_, ty) in decoded) {
            if (let Some(custom) <- (ty as CustomType)) { custom.ResetAllInstantiatedType() }
        }
        for ((id, fn) in funcs) {
            if (reflectionParams.isNone() && let Some(extra) <- arena.wireMetadata.funcs.get(id)) {
                if (let Some(param) <- parameters.get((UInt64(extra.hostFunc) << 32) | UInt64(extra.hostParam))) {
                    fn.SetParamDftValHostParam(param)
                }
            }
            if (!types.ReadFunction(id).defined) { arena.DetachBody(id) }
            if (let Some(body) <- arena.GetBody(id)) {
                arena.RegisterFunctionId(fn, id)
                body.Freeze()
            }
        }
        ArenaRemapDetachedParameters(arena, detachedParams)
        cold.SetPackageInitFunc(funcs.get(arena.initFunc))
        cold.packageLiteralInitFunc = funcs.get(arena.literalInit)
        cold.SetPackageAccessLevel(CHIRAccessLevelFromIndex(Int64(arena.access)))
    }

    // Reverse extension edges are not stored as DefIds on the extended type.
    // Remove this package's old edges once per owner before rebuilding them in directory order.
    func ExtensionList(target: Type): Option<ArrayList<ExtendDef>> {
        if (let Some(custom) <- (target as CustomType)) { return custom.GetCustomTypeDef().extends }
        if (let Some(builtin) <- (target as BuiltinType)) { return GetBuiltinTypeWithVTable(builtin, builder).extends }
        return None
    }

    func RemoveOldExtensionLinks(): Unit {
        let removed = HashSet<Int64>()
        let owners = HashMap<Int64, ArrayList<ExtendDef>>()
        let extensions = cold.GetAllExtendDef()
        for (ext in context.GetAllocatedExtends() where types.BoundDefinition(ext).isSome()) { extensions.add(ext) }
        for (ext in extensions) {
            if (let Some(target) <- ext.GetExtendedType() && let Some(list) <- ExtensionList(target)) {
                removed.add(ext.nodeId)
                owners[target.objectId] = list
            }
        }
        for ((_, list) in owners) {
            let keep = ArrayList<ExtendDef>()
            for (ext in list where !removed.contains(ext.nodeId)) { keep.add(ext) }
            list.clear()
            list.add(all: keep)
        }
    }

    func RememberDefinition(def: CustomTypeDef): Unit {
        if (let Some(id) <- types.BoundDefinition(def)) { existingDefs[id] = def }
    }

    func ReserveDefinitions(): Unit {
        let published = HashSet<DefId>(arena.definitions)
        for (def in context.GetAllocatedClasses()) { RememberDefinition(def) }
        for (def in context.GetAllocatedStructs()) { RememberDefinition(def) }
        for (def in context.GetAllocatedEnums()) { RememberDefinition(def) }
        for (def in context.GetAllocatedExtends()) { RememberDefinition(def) }
        for (def in cold.GetAllCustomTypeDef()) {
            RememberDefinition(def)
            if (let Some(id) <- types.BoundDefinition(def)) { published.add(id) }
            // Existing binders are distinguished by identity even when their names coincide.
            for (param in def.GetGenericTypeParamsOrStored()) { BindGeneric(param) }
        }
        cold.SetClasses(ArrayList<ClassDef>())
        cold.SetStructs(ArrayList<StructDef>())
        cold.SetEnums(ArrayList<EnumDef>())
        cold.SetExtends(ArrayList<ExtendDef>())
        cold.SetImportedClasses(ArrayList<ClassDef>())
        cold.SetImportedStructs(ArrayList<StructDef>())
        cold.SetImportedEnums(ArrayList<EnumDef>())
        cold.SetImportedExtends(ArrayList<ExtendDef>())
        let erased = HashSet<DefId>()
        for (id in 0..types.DefinitionCount()) {
            let row = types.ReadDefinition(id)
            if (row.name == ARENA_INVALID_ID) {
                if (let Some(def) <- existingDefs.get(id)) { defs[id] = def } else { erased.add(id) }
                continue
            }
            let name = Name(row.name)
            let pkg = Name(row.packageName)
            let source = Name(row.sourceName)
            let def = if (let Some(existing) <- existingDefs.get(id) && existing.GetIdentifier() == name &&
                existing.GetPackageName() == pkg && UInt8(CustomDefKindIndex(existing.GetCustomKind())) == row.kind &&
                existing.IsInterface() == row.isInterface) {
                existing
            } else { NewDefinition(row, pkg, name, source) }
            types.BindDefShell(def, id)
            defs[id] = def
            // A nominal referenced only by a signature needs a canonical shell, but
            // publishing it as a package definition would emit spurious type info.
            if (types.IsReferenceOnlyDefinition(id) && !published.contains(id)) { continue }
            let imported = ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.IMPORTED)
            match (def) {
                case d: StructDef => if (imported) { cold.AddImportedStruct(d) } else { cold.AddStruct(d) }
                case d: EnumDef => if (imported) { cold.AddImportedEnum(d) } else { cold.AddEnum(d) }
                case d: ClassDef => if (imported) { cold.AddImportedClass(d) } else { cold.AddClass(d) }
                case d: ExtendDef => if (imported) { cold.AddImportedExtend(d) } else { cold.AddExtend(d) }
                case _ => throw IllegalArgumentException("unknown cold definition")
            }
        }
        // CodeGen decodes every type slot, including unused nominal types whose
        // arena-only definition was erased. Keep their identities in the context.
        if (!erased.isEmpty()) {
            for (i in 0..types.TypeCount()) {
                let ty = types.ReadType(i)
                if (!erased.remove(ty.defId)) { continue }
                var descriptor = DefSlot()
                descriptor.kind = match (ArenaWireTypeKind(ty.kind)) {
                    case TypeKind.TYPE_CLASS => 2u8
                    case TypeKind.TYPE_STRUCT => 0u8
                    case TypeKind.TYPE_ENUM => 1u8
                    case _ => throw IllegalArgumentException("non-nominal type references erased definition")
                }
                let placeholder = NewDefinition(descriptor, "", "", "")
                types.BindDefShell(placeholder, ty.defId)
                defs[ty.defId] = placeholder
            }
        }
    }

    func NewDefinition(row: DefSlot, pkg: String, name: String, source: String): CustomTypeDef {
        return match (row.kind) {
            case 0 =>
                let def = StructDef(pkg, name, source)
                context.RegisterStruct(def)
                def
            case 1 =>
                let def = EnumDef(pkg, name, source)
                context.RegisterEnum(def)
                def
            case 2 =>
                let def = ClassDef(pkg, name, source, isClass: !row.isInterface)
                context.RegisterClass(def)
                def
            case 3 =>
                let def = ExtendDef(pkg, name)
                context.RegisterExtend(def)
                def
            case _ => throw IllegalArgumentException("invalid arena definition kind")
        }
    }

    func BindGeneric(ty: GenericType): Unit {
        if (let Some(id) <- types.BoundType(ty)) { existingGenerics[id] = ty }
    }

    func ReserveFunctions(): ArrayList<Function> {
        let existing = HashMap<FuncId, Function>()
        let preferred = HashSet<FuncId>()
        let aliases = ArrayList<Function>()
        let unbound = HashMap<String, ArrayList<Function>>()
        for (fn in cold.GetGlobalFunctionsRef()) {
            let registered = arena.FindFunctionId(fn)
            let known = if (registered.isSome()) { registered } else { types.BoundFunction(fn) }
            let hadBody = fn.IsFuncWithBody()
            arena.ClearFunctionId(fn)
            ChirArenaImporter.ReleaseLegacyBody(fn, Some(context))
            if (let Some(id) <- known) {
                let row = types.ReadFunction(id)
                if (row.name == ARENA_INVALID_ID) { continue }
                if (Name(row.name) == fn.GetIdentifier()) {
                    if (!existing.contains(id) || hadBody || (registered.isSome() && !preferred.contains(id))) {
                        existing[id] = fn
                    }
                    if (registered.isSome() || hadBody) { preferred.add(id) }
                } else {
                    // CodeGen references coalesced imported symbols by (ID, linker name).
                    functionAliases.add(AliasKey(id, types.strings.Intern(fn.GetIdentifier())))
                    aliases.add(fn)
                    types.BindFunctionShell(fn, id)
                }
            } else {
                // ArenaVTable creates a cold wrapper before publishing its arena row.
                let name = fn.GetIdentifier()
                if (!unbound.contains(name)) { unbound[name] = ArrayList<Function>() }
                unbound[name].add(fn)
            }
        }
        let ordered = ArrayList<Function>()
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (row.name == ARENA_INVALID_ID) { arena.DetachBody(id); continue }
            let name = Name(row.name)
            let pkg = Name(row.packageName)
            var shell = existing.get(id)
            if (shell.isNone() && let Some(candidates) <- unbound.get(name)) {
                for (i in 0..candidates.size) {
                    if (candidates[i].GetPackageName() == pkg && refEq(candidates[i].GetType().getOrThrow(), Sig(row.signature))) {
                        shell = candidates.remove(at: i)
                        break
                    }
                }
            }
            let fn = if (let Some(original) <- shell) { original } else {
                let created = Function(Sig(row.signature), name, Name(row.sourceName), Name(row.linkageName), pkg)
                context.RegisterValue(created)
                created
            }
            types.BindFunctionShell(fn, id)
            funcs[id] = fn
            ordered.add(fn)
        }
        ordered.add(all: aliases)
        cold.SetAllGlobalFuncs(ordered)
        return aliases
    }

    func ReserveGlobals(): ArrayList<GlobalVar> {
        let old = HashMap<GlobalId, GlobalVar>()
        let aliases = ArrayList<GlobalVar>()
        for (global in cold.GetGlobalVarsRef()) {
            if (let Some(id) <- types.BoundGlobal(global)) {
                let row = types.ReadGlobal(id)
                if (row.name == ARENA_INVALID_ID) { continue }
                if (Name(row.name) == global.GetIdentifier()) { old[id] = global } else {
                    globalAliases.add(AliasKey(id, types.strings.Intern(global.GetIdentifier())))
                    aliases.add(global)
                }
            }
        }
        let ordered = ArrayList<GlobalVar>()
        for (id in 0..types.GlobalCount()) {
            let row = types.ReadGlobal(id)
            if (row.name == ARENA_INVALID_ID) { continue }
            let name = Name(row.name)
            let global = if (let Some(existing) <- old.get(id)) {
                existing
            } else {
                let created = GlobalVar(Ty(row.typeId), name, Name(row.sourceName), Name(row.linkageName), Name(row.packageName))
                context.RegisterValue(created)
                created
            }
            types.BindGlobalShell(global, id)
            globals[id] = global
            ordered.add(global)
        }
        ordered.add(all: aliases)
        cold.SetAllGlobalVars(ordered)
        return aliases
    }

    func AliasKey(id: UInt32, name: StrId): UInt64 { (UInt64(id) << 32) | UInt64(name) }

    // Coalesced imports have one directory row, but each operand retains its
    // own symbol name, type and ABI annotations, including after a wire import.
    func RestoreOperandAliases(hasImportedFunctions: Bool): Unit {
        if (funcs.isEmpty() && globals.isEmpty()) { return }
        let bodies = ArenaBodies(arena)
        for (body in bodies) {
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                let tag = ArenaValueTag(value)
                if (tag != ARENA_FUNCTION && tag != ARENA_GLOBAL) { continue }
                let (name, source) = body.ValueNames(value)
                if (name == ARENA_INVALID_ID) { continue }
                let row = body.ReadValue(value)
                let id = row.meta
                let canonical: GlobalValue = if (tag == ARENA_FUNCTION) { funcs.get(id) ?? continue }
                    else { globals.get(id) ?? continue }
                if (!canonical.TestAttr(Attribute.IMPORTED) && !ArenaHasAttr((row.attrBits, 0u64), Attribute.IMPORTED)) {
                    continue
                }
                let canonicalName = if (tag == ARENA_FUNCTION) { types.ReadFunction(id).name }
                    else { types.ReadGlobal(id).name }
                if (name == canonicalName) { continue }
                let attrs = body.ValueAttributes(value)
                let key = AliasKey(id, name)
                let alias: GlobalValue = if (tag == ARENA_FUNCTION) {
                    if (!functionAliases.add(key)) { continue }
                    NewFunctionAlias(id, name, source, row.typeId)
                } else {
                    if (!globalAliases.add(key)) { continue }
                    let global = GlobalVar(Ty(row.typeId), Name(name), Name(source), canonical.GetRawMangledName(),
                        canonical.GetPackageName())
                    types.BindGlobalShell(global, id)
                    cold.AddGlobalVar(global)
                    global
                }
                InitAlias(alias, canonical)
                alias.SetAttrBits(AttributeInfoBits(attrs[0], hi: attrs[1]))
                alias.EnableAttr(Attribute.IMPORTED)
                let annotations = body.ValueAnnotations(value)
                for (j in 0..annotations.len) {
                    SetAnnotation(alias, body.ReadAnnotation(annotations, j), { loc => body.DecodeLocation(loc) },
                        { span, index => body.IdAt(span, index) })
                }
            }
        }
        // A value operand may carry a specialized signature and ABI annotations.
        // Only synthesize from the directory when no value supplied this name.
        if (!hasImportedFunctions) { return }
        for (body in bodies) {
            for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind != ExprKind.SPAWN && kind != ExprKind.TRY_SPAWN) { continue }
                let payload = body.Payload(expr)
                if (payload.len < 2) { continue }
                let id = UInt32(body.WordAt(payload, 0))
                let name = UInt32(body.WordAt(payload, 1))
                let original = funcs.get(id) ?? continue
                let row = types.ReadFunction(id)
                if (name == ARENA_INVALID_ID || name == row.name || !original.TestAttr(Attribute.IMPORTED) ||
                    !functionAliases.add(AliasKey(id, name))) { continue }
                let fn = NewFunctionAlias(id, name, row.sourceName, row.signature)
                InitAlias(fn, original)
                fn.CopyAttrsFrom(original)
            }
        }
    }

    func NewFunctionAlias(id: FuncId, name: StrId, source: StrId, typeId: ChirTypeId): Function {
        let original = funcs[id]
        let fn = Function(Sig(typeId), Name(name), Name(source), original.GetRawMangledName(), original.GetPackageName())
        fn.SetFuncKind(original.GetFuncKind())
        fn.SetCFFIWrapper(original.IsCFFIWrapper())
        fn.genericDecl = original.genericDecl
        fn.GetGenericTypeParamsRef().add(all: original.GetGenericTypeParamsRef())
        types.BindFunctionShell(fn, id)
        cold.AddGlobalFunc(fn)
        return fn
    }

    func InitAlias(alias: GlobalValue, canonical: GlobalValue): Unit {
        context.RegisterValue(alias)
        alias.CopyBaseInfoFrom(canonical)
        alias.SetLinkage(canonical.GetLinkage())
        alias.declaredParent = canonical.GetParentCustomTypeDef()
        CopyAliasMetadata(alias, canonical)
    }

    func CopyAliasMetadata(alias: GlobalValue, canonical: GlobalValue): Unit {
        alias.SetFeatures(canonical.GetFeatures())
        if (reflectionParams.isNone()) { alias.SetAnnoInfo(canonical.GetAnnoInfo()) }
    }

    func Ty(id: ChirTypeId): Type {
        if (let Some(ty) <- decoded.get(id)) { return ty }
        let row = types.ReadType(id)
        // Import preserves the original body handle for immutable type rows. A
        // coalesced definition or binder can still require canonical children.
        if (let Some(existing) <- existingTypes.get(id) && HasCanonicalChildren(existing, id, row)) {
            decoded[id] = existing
            return existing
        }
        let ty = DecodeArenaColdType(context, types, id, row, { arg => Ty(arg) }, { def => defs[def] },
            { binder, row, modal => existingGenerics.get(binder) ?? DecodeGeneric(binder, row, modal) })
        decoded[id] = ty
        if (let Some(generic) <- (ty as GenericType)) {
            types.BindGenericType(generic, id)
            usedGenerics.add(id)
        }
        return ty
    }

    private func HasCanonicalChildren(existing: Type, id: ChirTypeId, row: TypeSlot): Bool {
        if (let Some(custom) <- (existing as CustomType) && !refEq(custom.GetCustomTypeDef(), defs[row.defId])) {
            return false
        }
        let args = existing.GetTypeArgsRef()
        if (args.size != Int64(row.argLen)) { return false }
        for (i in 0..args.size) {
            if (!refEq(args[i], Ty(types.TypeArgument(id, UInt32(i))))) { return false }
        }
        return true
    }

    func DecodeGeneric(id: ChirTypeId, row: TypeSlot, modal: ModalInfo): GenericType {
        let name = Name(row.nameId)
        let source = Name(UInt32(row.auxBits))
        // Layout substitution normalizes binders through the context interner.
        let canonical = context.GetGenericTy(name, source, modal: modal)
        if (let Some(bound) <- types.BoundType(canonical) && bound != id) {
            return GenericType(name, source, modal: modal)
        }
        return canonical
    }

    func FillGenericBounds(): Unit {
        var i = 0
        while (i < usedGenerics.size) {
            let id = usedGenerics[i]
            let binder = (decoded[id] as GenericType).getOrThrow()
            let count = types.ReadType(id).auxLen
            binder.SetUpperBounds(ArrayList<Type>(Int64(count), { j => Ty(types.TypeAuxiliary(id, UInt32(j))) }))
            i++
        }
        usedGenerics.clear()
    }

    func Sig(id: ChirTypeId): FuncType { (Ty(id) as FuncType).getOrThrow() }
    func Generics(span: ArenaSpan): ArrayList<GenericType> {
        ArrayList<GenericType>(Int64(span.len), { i => (Ty(types.DeclarationIdAt(span, UInt32(i))) as GenericType).getOrThrow() })
    }

    func Metadata(base: Base, extra: WireDeclExtra): Unit {
        if (extra.loc != 0) { base.SetDebugLocation(types.DecodeFunctionLocation(extra.loc)) }
        DeclarationAnnotations(base, extra.annotations)
    }

    func DeclarationAnnotations(base: Base, annotations: ArenaSpan): Unit {
        let pool = arena.wireMetadata.annotations
        for (i in 0..annotations.len) {
            let a = pool[ArenaSpanIndex(annotations, i, pool.size)]
            SetAnnotation(base, a, { loc => types.DecodeFunctionLocation(loc) }, { span, j => types.DeclarationIdAt(span, j) })
        }
    }

    func SetAnnotation(base: Base, a: ArenaAnnotationSlot, location: (UInt64) -> DebugLocation,
        readId: (ArenaSpan, UInt32) -> UInt32): Unit {
        let number: Option<Int64> = if (a.present) { Some(BCHIRCellFromUInt64(a.bits)) } else { None }
        match (a.kind) {
            case tag where tag == CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND => base.Set<NeedCheckArrayBound, Bool>(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_NEED_CHECK_CAST => base.Set<NeedCheckCast, Bool>(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING =>
                base.SetDebugLocationInfoForWarning(location(a.bits))
            case tag where tag == CHIRFB_ANNOTATION_GENERATED_FROM_FOR_IN => base.SetGeneratedFromForIn(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS => base.Set<IsAutoEnvClass, Bool>(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC => base.Set<IsCapturedClassInCC, Bool>(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_LINK_TYPE_INFO =>
                base.Set<LinkTypeInfo, BasicLinkage>(coldBasicLinkages[Int64(a.bits)])
            case tag where tag == CHIRFB_ANNOTATION_SKIP_CHECK => base.Set<SkipCheck, SkipKind>(
                [SkipKind.NO_SKIP, SkipKind.SKIP_DCE_WARNING, SkipKind.SKIP_FORIN_EXIT, SkipKind.SKIP_VIC][Int64(a.bits)])
            case tag where tag == CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO => base.Set<NeverOverflowInfo, Bool>(a.bits != 0)
            case tag where tag == CHIRFB_ANNOTATION_ENUM_CASE_INDEX => base.Set<EnumCaseIndex, Option<Int64>>(number)
            case tag where tag == CHIRFB_ANNOTATION_VIR_METHOD_OFFSET => base.Set<VirMethodOffset, Option<Int64>>(number)
            case tag where tag == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD =>
                base.Set<WrappedRawMethod, Option<Function>>(if (a.present) { funcs.get(UInt32(a.bits)) } else { None })
            case tag where tag == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE =>
                base.Set<OverrideSrcFuncType, Option<FuncType>>(if (a.present) { Some(Sig(UInt32(a.bits))) } else { None })
            case tag where tag == CHIRFB_ANNOTATION_MATCH_CASE_ID => base.Set<MatchCaseId, Option<Int64>>(number)
            case tag where tag == ARENA_ANNOTATION_FACTORY_INFO =>
                let targets = ArrayList<GlobalVar>()
                let ids = ArenaSpan.Unpack(a.bits)
                for (i in 0..ids.len) {
                    let g = readId(ids, i)
                    if (let Some(v) <- globals.get(g)) { targets.add(v) }
                }
                base.Set<AnnoFactoryInfo, ArrayList<GlobalVar>>(targets)
            case _ => ()
        }
    }

    func GlobalHeader(value: GlobalValue, source: StrId, linkageName: StrId, owner: DefId,
        linkage: UInt8, low: UInt64, high: UInt64, metadata: Option<WireDeclExtra>): Unit {
        value.SetSrcCodeIdentifier(Name(source))
        value.SetRawMangledName(Name(linkageName))
        value.declaredParent = defs.get(owner)
        value.ClearAnnotations()
        value.SetLinkage(coldLinkages[Int64(linkage)])
        value.SetLinkTypeInfo(coldBasicLinkages[Int64(linkage)])
        value.SetAttrBits(AttributeInfoBits(low, hi: high))
        let extra = metadata ?? WireDeclExtra()
        Metadata(value, extra)
        if (reflectionParams.isNone()) { value.SetAnnoInfo(arena.wireMetadata.Anno(types, extra)) }
        value.SetFeatures(ArrayList<String>(Ids(extra.features).map({ id => Name(id) })))
    }

    func FillFunction(id: FuncId, fn: Function): Unit {
        let row = types.ReadFunction(id)
        let extra = arena.wireMetadata.funcs.get(id)
        GlobalHeader(fn, row.sourceName, row.linkageName, row.owner, row.linkage, row.attrBits, row.attrHigh, extra)
        fn.SetType(Sig(row.signature))
        fn.SetFuncKind(CHIRFuncKindFromIndex(Int64(row.kind)))
        fn.SetPropLocation(types.DecodeFunctionLocation(row.propLoc))
        fn.SetCFFIWrapper(row.isCFFIWrapper)
        fn.GetGenericTypeParamsRef().clear()
        fn.GetGenericTypeParamsRef().add(all: Generics(row.genericParams))
        fn.genericDecl = funcs.get(row.genericDecl)
        if (row.sourceSignature != ARENA_INVALID_ID) { fn.SetOverrideSrcFuncType(Sig(row.sourceSignature)) }
        else { fn.ClearOverrideSrcFuncType() }
        if (let Some(meta) <- extra) {
            fn.localId = max(fn.localId, meta.localCounter)
            fn.blockId = max(fn.blockId, meta.blockCounter)
            fn.blockGroupId = max(fn.blockGroupId, meta.groupCounter)
        }
        if (let Some(meta) <- extra && meta.originalSig != ARENA_INVALID_ID) {
            fn.originalLambdaInfo = Some(FuncSigInfo(Sig(meta.originalSig), funcName: Name(meta.originalName),
                genericTypeParams: Generics(meta.originalGenerics)))
        } else { fn.originalLambdaInfo = None }
        FillParameters(id, fn, row)
    }

    func FillParameters(id: FuncId, fn: Function, row: FuncSlot): Unit {
        let reader = arena.GetBody(id)
        let declared = if (!row.defined) { arena.wireMetadata.declarationParams.get(id) }
            else { None<Array<WireParameter>> }
        let values = ArrayList<ValId>()
        if (let Some(body) <- reader) {
            if (body.RootGroup() != ARENA_INVALID_ID) {
                values.add(all: ArenaOptParameters(body, body.ReadGroup(body.RootGroup())))
            } else {
                for (i in 0..body.ValueCount()) {
                    let value = body.ValueIdAt(i)
                    if (ArenaValueTag(value) == ARENA_PARAMETER) { values.add(value) }
                }
            }
        }
        // Keep the live declaration values when Run detaches their arena.
        if (!row.defined && (let Some(body) <- reader) && !values.isEmpty()) {
            let stored = declared ?? Array<WireParameter>()
            let metadata = arena.wireMetadata
            metadata.declarationParams[id] = Array<WireParameter>(max(values.size, stored.size), { i =>
                if (i < values.size) { WireParameter(types, body, values[i], metadata) } else { stored[i] }
            })
        }
        if (let Some(reflection) <- reflectionParams) {
            var slot = UInt32(ARENA_PARAMETER) << 29
            let count = Int64(types.ReadType(row.signature).argLen) - 1
            let params = ArrayList<ArenaParameterMetadata>(count)
            for (i in 0..count) {
                var value = slot
                var source = if (i < fn.GetNumOfParams()) { fn.GetParam(i).GetSrcCodeIdentifier() } else { "" }
                let helper = UInt32(i) < row.defaultHelpers.len && types.DeclarationIdAt(row.defaultHelpers, UInt32(i)) != ARENA_INVALID_ID
                if (let Some(body) <- reader && i < values.size) {
                    value = values[i]
                    let (_, name) = body.ValueNames(value)
                    if (name != ARENA_INVALID_ID) { source = Name(name) }
                    if (!row.defined && value != slot) { detachedParams[(UInt64(id) << 32) | UInt64(value)] = slot }
                }
                slot += if (helper) { 2u32 } else { 1u32 }
                let extra = arena.wireMetadata.params.get((UInt64(id) << 32) | UInt64(value))
                params.add(ArenaParameterMetadata(source, types.TypeArgument(row.signature, UInt32(i)),
                    extra.map({ meta => meta.factory }) ?? ARENA_INVALID_ID))
            }
            reflection[id] = params.toArray()
            return
        }
        let old = fn.GetParams()
        let signature = Sig(row.signature).GetParamTypes()
        fn.RemoveParams()
        var slot = 0u32
        for (i in 0..signature.size) {
            let ty = signature[i]
            let param = if (i < old.size) { old[i] } else {
                let created = Parameter(ty, "%" + i.toString(), None)
                context.RegisterValue(created)
                created
            }
            param.SetType(ty)
            var helper = if (UInt32(i) < row.defaultHelpers.len) { types.DeclarationIdAt(row.defaultHelpers, UInt32(i)) }
                else { ARENA_INVALID_ID }
            var paramId = (UInt32(ARENA_PARAMETER) << 29) | slot
            slot += if (helper == ARENA_INVALID_ID) { 1u32 } else { 2u32 }
            if (let Some(body) <- reader && i < values.size) {
                let value = values[i]
                let (name, source) = body.ValueNames(value)
                if (name != ARENA_INVALID_ID) { param.SetIdentifier(Name(name)) }
                if (source != ARENA_INVALID_ID) { param.SetSrcCodeIdentifier(Name(source)) }
                let (low, high) = body.ValueAttributes(value)
                param.SetAttrBits(AttributeInfoBits(low, hi: high))
                param.SetDebugLocation(body.DecodeLocation(body.ValueLocation(value)))
                // A declaration-only body is detached after its first projection.
                // Replace parameter annotations while its arena value is available.
                param.ClearAnnotations()
                let annotations = body.ValueAnnotations(value)
                for (j in 0..annotations.len) {
                    SetAnnotation(param, body.ReadAnnotation(annotations, j), { loc => body.DecodeLocation(loc) },
                        { span, index => body.IdAt(span, index) })
                }
                if (!row.defined && value != paramId) {
                    detachedParams[(UInt64(id) << 32) | UInt64(value)] = paramId
                }
                paramId = value
                let bodyHelper = body.ParameterDefault(value)
                if (bodyHelper != ARENA_INVALID_ID) { helper = bodyHelper }
            } else if (let Some(params) <- declared && i < params.size) {
                param.ClearAnnotations()
                DeclarationAnnotations(param, params[i].annotations)
            }
            let key = (UInt64(id) << 32) | UInt64(paramId)
            parameters[key] = param
            param.SetAnnoInfo(arena.wireMetadata.Anno(types, arena.wireMetadata.params.get(key) ?? WireDeclExtra()))
            fn.AddParam(param)
            param.paramDftValFunc = None
            if (let Some(defaultFunc) <- funcs.get(helper)) { defaultFunc.SetParamDftValHostParam(param) }
        }
    }

    func FillGlobal(id: GlobalId, value: GlobalVar): Unit {
        let row = types.ReadGlobal(id)
        GlobalHeader(value, row.sourceName, row.linkageName, row.owner, row.linkage, row.attrBits, row.attrHigh,
            arena.wireMetadata.globals.get(id))
        value.SetType(Ty(row.typeId))
        match (row.initializerKind) {
            case 0 => value.ClearInitializer()
            case 1 => value.SetInitializer(Literal(types.ReadConstant(row.initializer)))
            case 2 => value.SetInitFunc(funcs[row.initializer])
            case _ => throw IllegalArgumentException("invalid global initializer")
        }
    }

    func Literal(row: ConstSlot): LiteralValue {
        let ty = Ty(row.typeId)
        return match (row.kind) {
            case 0 => NullLiteral(ty)
            case 1 => BoolLiteral(ty, row.bits != 0)
            case 2 => IntLiteral(ty, row.bits)
            case 3 => FloatLiteral(ty, Float64.fromBits(row.bits))
            case 4 => RuneLiteral(ty, Rune(UInt32(row.bits)))
            case 5 => StringLiteral(ty, Name(UInt32(row.bits)))
            case 6 => UnitLiteral(ty)
            case _ => throw IllegalArgumentException("invalid literal kind")
        }
    }

    func FillDefinition(id: DefId, def: CustomTypeDef, linkExtensions: Bool): Unit {
        let row = types.ReadDefinition(id)
        def.SetSrcCodeIdentifier(Name(row.sourceName))
        def.SetAttrBits(AttributeInfoBits(row.attrBits, hi: row.attrHigh))
        def.genericTypeParams.clear()
        def.genericDecl = defs.get(row.genericDecl)
        if (def is ExtendDef || !def.TestAttr(Attribute.GENERIC)) {
            def.genericTypeParams.add(all: Generics(row.genericParams))
        }
        if (let Some(ext) <- (def as ExtendDef)) {
            ext.extendedType = if (row.extendedType == ARENA_INVALID_ID) { None } else { Some(Ty(row.extendedType)) }
            if (linkExtensions && !ext.TestAttr(Attribute.GENERIC_INSTANTIATED) &&
                let Some(target) <- ext.extendedType && let Some(list) <- ExtensionList(target)) {
                list.add(ext)
            }
        } else if (row.typeId != ARENA_INVALID_ID) {
            def.SetType((Ty(row.typeId) as CustomType).getOrThrow())
        }
        def.implementedInterfaceTys.clear()
        for (parent in Ids(row.parents) where parent != row.superClass) {
            def.AddImplementedInterfaceTy((Ty(parent) as ClassType).getOrThrow())
        }
        if (let Some(cls) <- (def as ClassDef)) {
            cls.superClassTy = if (row.superClass == ARENA_INVALID_ID) { None } else { Ty(row.superClass) as ClassType }
        }
        if (let Some(s) <- (def as StructDef)) {
            s.SetCStruct(row.isCStruct)
            s.SetPacked(row.isPacked)
            s.SetAlignment(if (row.hasAlignment) { Some(row.alignment) } else { None })
        }
        if (let Some(e) <- (def as EnumDef)) {
            e.SetNonExhaustive(!row.isExhaustive)
            let ctors = ArrayList<EnumCtorInfo>()
            for (c in Ids(row.constructors)) {
                let ctor = types.ReadEnumConstructor(c)
                let payload = ArrayList<Type>()
                for (t in Ids(ctor.payloadTypes)) { payload.add(Ty(t)) }
                let anno = if (reflectionParams.isSome()) { AnnoInfo() }
                    else if (let Some(meta) <- arena.wireMetadata.ctors.get(c)) { arena.wireMetadata.Anno(types, meta) }
                    else { types.DecodeEnumConstructorAnnoInfo(c) }
                ctors.add(EnumCtorInfo(Name(ctor.name), payload, mangledName: Name(ctor.mangledName),
                    funcType: if (ctor.signature == ARENA_INVALID_ID) { None } else { Some(Sig(ctor.signature)) },
                    annoInfo: anno))
            }
            e.SetCtors(ctors)
        }
        def.ClearAnnotations()
        def.ClearAnnoInfo()
        if (let Some(cls) <- (def as ClassDef)) { cls.ClearAnnotationTargets() }
        if (let Some(meta) <- arena.wireMetadata.defs.get(id)) {
            Metadata(def, meta)
            if (reflectionParams.isNone() && (meta.factory != ARENA_INVALID_ID || meta.instances.len != 0)) {
                def.SetAnnoInfo(arena.wireMetadata.Anno(types, meta))
            }
            if (let Some(cls) <- (def as ClassDef) && meta.annotationFlag) {
                let targets = ArrayList<GlobalVar>()
                for (g in Ids(meta.annotationTargets)) { if (let Some(v) <- globals.get(g)) { targets.add(v) } }
                cls.SetAnnotationTargets(targets)
            }
        }
        let members = ArrayList<MemberVarInfo>()
        let old = def.GetDirectInstanceVars()
        for (m in Ids(row.members)) {
            let field = types.ReadMember(m)
            let index = members.size
            let name = Name(field.name)
            let member = if (index < old.size && old[index].name == name) { old[index] }
                else { MemberVarInfo(name, Ty(field.typeId)) }
            member.ty = Ty(field.typeId)
            member.rawMangledName = Name(field.linkageName)
            member.attributeInfo = AttributeInfo(AttributeInfoBits(field.attrBits, hi: field.attrHigh))
            member.isStatic = member.TestAttr(Attribute.STATIC)
            member.isReadOnly = member.TestAttr(Attribute.READONLY)
            member.outerDef = defs.get(field.owner)
            member.initializerFunc = funcs.get(field.initializer)
            member.ClearAnnoInfo()
            if (let Some(meta) <- arena.wireMetadata.members.get(m)) {
                member.annoInfo = arena.wireMetadata.Anno(types, meta)
                if (meta.loc != 0) { member.loc = types.DecodeFunctionLocation(meta.loc) }
            }
            members.add(member)
        }
        def.SetDirectInstanceVars(members)
        let statics = ArrayList<GlobalVar>()
        for (g in Ids(row.staticMembers)) { if (let Some(v) <- globals.get(g)) { statics.add(v) } }
        def.SetStaticMemberVars(statics)
        let methods = ArrayList<Function>()
        for (f in Ids(row.methods)) { if (let Some(fn) <- funcs.get(f)) { methods.add(fn) } }
        def.SetMethods(methods)
        def.SetVarInitializationFunc(funcs.get(row.initializer))
    }
}
