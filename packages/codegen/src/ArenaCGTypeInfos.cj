package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.OSType
import cjcj::utils.{CORE_PACKAGE_NAME, OBJECT_NAME, REF_PACKAGE_NAME, STD_LIB_FUTURE, STD_LIB_WAIT_QUEUE, STD_LIB_WEAK_REF, SYNC_PACKAGE_NAME}

let UG_CLASS_KIND: UInt64 = 128u64
let UG_INTERFACE_KIND: UInt64 = 129u64
let UG_RAW_ARRAY_KIND: UInt64 = 130u64
let UG_COMMON_ENUM_KIND: UInt64 = 132u64
let UG_WEAKREF_KIND: UInt64 = 133u64
let UG_FINALREF_KIND: UInt64 = 136u64
let UG_FUNC_KIND: UInt64 = 131u64
let UG_GENERIC_CUSTOM_KIND: UInt64 = 254u64
let UG_GENERIC_KIND: UInt64 = 255u64
let UG_CSTRING: UInt64 = 17u64
let UG_CPOINTER: UInt64 = 18u64
let UG_CFUNC: UInt64 = 19u64
let UG_VARRAY: UInt64 = 20u64
let UG_TUPLE_KIND: UInt64 = 21u64
let UG_STRUCT_KIND: UInt64 = 22u64
let UG_ENUM_KIND: UInt64 = 23u64
private let TYPEINFO_MTABLE_INLINE_FLAG: UInt64 = 9223372036854775808u64
private let MTABLE_INLINE_BITS_LIMIT: Int64 = 63

private struct ArenaCGTypeInfoDefinition {
    let ty: ArenaCGTypeUse
    let name: String
    let raw: LLVMTypeRef
    let info: LLVMValueRef
    let dynamic: Bool

    init(ty: ArenaCGTypeUse, name: String, raw: LLVMTypeRef, info: LLVMValueRef, dynamic: Bool) {
        this.ty = ty
        this.name = name
        this.raw = raw
        this.info = info
        this.dynamic = dynamic
    }
}

class ArenaCGTypeInfos {
    private let symbols: ArenaCGModuleDeclarations
    private let layouts: ArenaCGTypeLayouts
    private let decls: ArenaCGDeclarations
    private let ctx: LLVMContextHandle
    private let moduleHandle: LLVMModuleHandle
    private let genericNames = HashMap<String, ArrayList<ArrayList<String>>>()
    private let pending = ArrayList<ArenaCGTypeInfoDefinition>()
    private let immediate = ArrayList<ArenaCGTypeInfoDefinition>()
    private let pendingNames = HashSet<String>()
    private var defining = false
    var deferDefinitions = false

    private let templates = ArrayList<(ChirTypeId, String, LLVMValueRef)>()
    private let templateNames = HashSet<String>()
    private var objectTypeId: Option<ChirTypeId> = None

    func HasPendingTypeInfos(): Bool { !pending.isEmpty() || !immediate.isEmpty() || !templates.isEmpty() }

    func Drain(diBuilder!: Option<DIBuilder> = None): Unit {
        // Concrete instantiations can discover templates, whose callbacks in
        // turn reference concrete types. Finish both queues before reflection.
        do {
            DefinePending(includeDeferred: true)
            DrainTypeTemplates(diBuilder: diBuilder)
        } while (!pending.isEmpty())
    }

    private func DefinePending(includeDeferred!: Bool = false): Unit {
        if (defining) { return }
        defining = true
        try {
            while (!immediate.isEmpty() || (includeDeferred && !pending.isEmpty())) {
                let work = if (immediate.isEmpty()) { pending } else { immediate }
                let next = work.remove(at: work.size - 1)
                // Keep the active name in the set until its definition finishes.
                try {
                    if (unsafe { LLVMIsDeclaration(next.info) } == 0) { continue }
                    if (next.dynamic) { DefineGeneric(next.ty, next.name, next.raw, next.info) }
                    else { DefineConcrete(next.ty, next.name, next.raw, next.info) }
                } finally { pendingNames.remove(next.name) }
            }
        } finally {
            for (next in immediate) { pendingNames.remove(next.name) }
            immediate.clear()
            defining = false
        }
    }

    init(symbols: ArenaCGModuleDeclarations) {
        this.symbols = symbols
        layouts = symbols.layouts
        decls = symbols.decls
        ctx = layouts.ctx
        moduleHandle = symbols.moduleHandle
    }

    private func Global(name: String, ty: LLVMTypeRef): LLVMValueRef {
        GetOrInsertLLVMGlobal(moduleHandle, name, ty)
    }

    private func GenericName(ty: ArenaCGTypeUse): String {
        let bounds = ArrayList<String>(Int64(ty.row.auxLen), { i =>
            ArenaCGTypeUse(decls, decls.Bound(ty.id, UInt32(i))).Name() + ".ti"
        })
        if (let Some(owner) <- layouts.owner) { return owner.GetGenericTypeUniqueName(ty.Name(), bounds) }
        return GenericTypeUniqueName(genericNames, ty.Name(), bounds)
    }

    private func Normalized(ty: ArenaCGTypeUse): ArenaCGTypeUse {
        if (ty.kind == TypeKind.TYPE_REFTYPE) { return Normalized(ty.Arg(0)) }
        if (ty.IsAutoEnvBase() && ty.row.argLen == 0 && let Some(parent) <- ty.Super()) { return Normalized(parent) }
        return ty.WithModal(0)
    }

    private func RuntimeName(ty: ArenaCGTypeUse): String {
        if (!ty.IsAutoEnvBase() || ty.row.argLen == 0) { return ty.Name(forTI: true) }
        let names = Array<String>(Int64(ty.row.argLen), { i =>
            let arg = Normalized(ty.Arg(UInt32(i)))
            if (arg.kind == TypeKind.TYPE_VOID) { UNIT_TYPE_STR } else { RuntimeName(arg) }
        })
        return "Closure<(" + String.join(names[0..names.size - 1], delimiter: ",") + ")->" + names[names.size - 1] + ">"
    }

    func Get(request: ArenaCGTypeUse): LLVMValueRef {
        let ty = Normalized(request)
        let dynamic = ty.IsDynamic()
        let binder = ty.kind == TypeKind.TYPE_GENERIC
        let name = if (dynamic) { ty.Name(forTI: true, genericName: { t => GenericName(t) }) }
            else if (ty.IsAutoEnvBase()) { RuntimeName(ty) } else { ty.Name() }
        let globalName = name + ".ti"
        let infoType = if (binder) { GetOrCreateGenericTypeInfoType(ctx) }
            else if (dynamic) { GetOrCreateGenericCustomTypeInfoType(ctx) }
            else { ArenaCGType.GetOrCreateTypeInfoType(ctx) }
        if (ty.row.defId != ARENA_INVALID_ID && !dynamic) {
            layouts.owner?.AddCodeGenAddedFuncsOrVars(ty.NominalIdentifier(decls.types.ReadDefinition(ty.row.defId)), globalName)
        }
        if (let Some(owner) <- layouts.owner && !dynamic && ty.row.argLen != 0) {
            try (symbol = unsafe { LibC.mallocCString(globalName) }.asResource()) {
                if (unsafe { LLVMGetNamedGlobal(moduleHandle.raw, symbol.value) }.isNull()) { owner.RegisterStaticGIName(globalName) }
            }
        }
        let info = Global(globalName, infoType)
        if (unsafe { LLVMIsDeclaration(info) } == 0 || !pendingNames.add(globalName)) { return info }
        let definition = ArenaCGTypeInfoDefinition(ty, globalName, infoType, info, dynamic)
        if (deferDefinitions && !dynamic) {
            pending.add(definition)
        } else {
            immediate.add(definition)
            if (!defining) { DefinePending() }
        }
        return info
    }

    private func DefineGeneric(ty: ArenaCGTypeUse, name: String, raw: LLVMTypeRef, info: LLVMValueRef): Unit {
        let values = ArrayList<LLVMValueRef>()
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let ptr = unsafe { LLVMPointerType(byte, 0) }
        values.add(LLVMTypeNameString(moduleHandle, ctx, ty.Name(forTI: true), false, ""))
        if (ty.kind == TypeKind.TYPE_GENERIC) {
            values.add(unsafe { LLVMConstInt(byte, UG_GENERIC_KIND, 0) })
            values.add(unsafe { LLVMConstInt(LLVMInt32TypeInContext(ctx.raw), UInt64(ty.row.auxLen), 0) })
            let bounds = ArrayList<LLVMValueRef>()
            for (i in 0..ty.row.auxLen) {
                let bound = Get(ArenaCGTypeUse(decls, decls.Bound(ty.id, i)))
                bounds.add(unsafe { LLVMConstBitCast(bound, ptr) })
            }
            values.add(ArrayPointer(name + ".upperBounds", ptr, bounds, ptr, CJTI_UPPER_BOUNDS_ATTR))
        } else {
            let args = TypeArguments(ty, dynamic: true)
            values.add(unsafe { LLVMConstInt(byte, UG_GENERIC_CUSTOM_KIND, 0) })
            values.add(unsafe { LLVMConstInt(byte, if (ty.IsAutoEnvBase()) { 1u64 } else { UInt64(args.size) }, 0) })
            let argName = ty.Name(genericName: { t => GenericName(t) }) + ".ti.typeArgs"
            values.add(ArrayPointer(argName, ptr, TypeInfoValues(args, ptr), ptr, "", constant: false))
            values.add(unsafe { LLVMConstBitCast(Template(ty), ptr) })
        }
        unsafe {
            LLVMSetInitializer(info, TypeInfoConstStruct(raw, values))
            LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.Private))
        }
        addAttribute(info, GENERIC_TYPEINFO_ATTR)
    }

    private func DefineConcrete(ty: ArenaCGTypeUse, name: String, raw: LLVMTypeRef, info: LLVMValueRef): Unit {
        let def = if (ty.row.defId == ARENA_INVALID_ID) { DefSlot() } else { decls.types.ReadDefinition(ty.row.defId) }
        let modifiable = ty.kind == TypeKind.TYPE_CLASS && !def.isInterface &&
            !ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.VIRTUAL) && !ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.COMPILER_ADD)
        addAttribute(info, GC_KLASS_ATTR)
        if (!modifiable) { addAttribute(info, NOT_MODIFIABLE_CLASS_ATTR) }
        let layout = layouts.Resolve(ty) ?? throw IllegalArgumentException("missing TypeInfo layout for " + name)
        if (!layout.layoutType.isNull()) {
            LLVMSetGlobalLayoutMetadata(ctx, info, GC_TYPE_META_NAME, layout.layoutType)
        }
        if (ty.row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_VOID)) || ty.kind == TypeKind.TYPE_CSTRING) { return }
        let finalizer = Finalizer(ty, def, info)
        if (ty.row.defId != ARENA_INVALID_ID && ty.row.argLen == 0) {
            let identifier = ty.NominalIdentifier(def)
            let owned = layouts.owner.map({ owner => owner.GetSubCHIRPackage().OwnsCustomDefName(identifier) }) ?? true
            if (ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED) || !owned) {
                if (decls.pkg.DefinitionLinkTypeInfo(ty.row.defId) == BasicLinkage.EXTERNAL_WEAK) {
                    unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.ExternalWeak)) }
                }
                return
            }
            // The synced TypeInfo drain checks concrete ownership above. Its
            // initializer also checks the generic declaration's split.
            if (def.genericDecl != ARENA_INVALID_ID && let Some(owner) <- layouts.owner) {
                let genericDecl = decls.types.ReadDefinition(def.genericDecl)
                if (!owner.GetSubCHIRPackage().OwnsCustomDefName(ty.NominalIdentifier(genericDecl))) {
                    if (ty.kind == TypeKind.TYPE_CLASS) {
                        owner.AddLLVMUsedVars(GenClassTypeInfoExtPart(moduleHandle, ctx, layouts.data, info))
                    }
                    return
                }
            }
        }

        let values = ArrayList<LLVMValueRef>(TypeInfoLayout.FieldCount, { i =>
            unsafe { LLVMConstNull(LLVMStructGetTypeAtIndex(raw, UInt32(i))) }
        })
        let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) }
        let i32 = unsafe { LLVMInt32TypeInContext(ctx.raw) }
        let infoPtr = ArenaCGType.GetOrCreateTypeInfoPtrType(ctx)
        let integer = { index: Int64, n: UInt64 =>
            values[index] = unsafe { LLVMConstInt(LLVMStructGetTypeAtIndex(raw, UInt32(index)), n, 0) }
        }
        values[TypeInfoLayout.typeInfoNameIndex] = LLVMTypeNameString(moduleHandle, ctx, RuntimeName(ty), false, "")
        integer(TypeInfoLayout.typeIndex, Kind(ty, def, layout))
        let instanceSize = if (ty.kind == TypeKind.TYPE_RAWARRAY) {
            layouts.Resolve(Normalized(ty.Arg(0))).getOrThrow().knownSize ?? 0
        } else { layout.size }
        integer(TypeInfoLayout.instanceSizeIndex, UInt64(instanceSize))
        integer(TypeInfoLayout.alignIndex, UInt64(layout.alignment))
        let inherited = InheritedCount(ty)
        let start = symbols.extensionStarts.get(ty.RuntimeName())
        var inheritedCount = inherited
        if (start.isSome() && ty.kind != TypeKind.TYPE_RAWARRAY) {
            let external = ty.row.defId == ARENA_INVALID_ID || ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED)
            let index = TypeInfoLayout.vExtensionDataStartIndex
            let extPtr = unsafe { LLVMStructGetTypeAtIndex(raw, UInt32(index)) }
            values[index] = ExtensionDefPointer(moduleHandle, ctx, extPtr, start, external)
            let matches = symbols.extensionMatches.get(ty.RuntimeName()) ?? Array<Bool>()
            let (bitmap, adjusted) = InlineMTable(ctx, ptr, inherited, layouts.target.Is32BitPointer(),
                start, matches.size, { i => matches[i] })
            values[TypeInfoLayout.mTableDescIndex] = bitmap
            inheritedCount = adjusted
        }
        integer(TypeInfoLayout.validInheritNumIndex, INHERITED_CLASS_NUM_FE_FLAG | inheritedCount)
        let fields = Fields(ty, layout)
        integer(TypeInfoLayout.fieldNumIndex, if (ty.kind == TypeKind.TYPE_VARRAY) { ty.row.auxBits } else { UInt64(fields.size) })
        values[TypeInfoLayout.fieldsIndex] = ArrayPointer(name + ".fields", infoPtr, TypeInfoValues(fields, infoPtr), ptr,
            CJTI_FIELDS_ATTR, unnamed: true)
        let offsets = ArrayList<LLVMValueRef>(fields.size, { i =>
            let offset = if (layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE) {
                0u64
            } else { layouts.data.GetOffsetOfElement(layout.layoutType, UInt32(i)) }
            unsafe { LLVMConstInt(i32, offset, 0) }
        })
        values[TypeInfoLayout.fieldOffsetsIndex] = ArrayPointer(name + ".offsets", i32, offsets,
            unsafe { LLVMPointerType(i32, 0) }, CJTI_OFFSETS_ATTR)
        let args = TypeArguments(ty, dynamic: false)
        integer(TypeInfoLayout.typeArgsNumIndex, UInt64(args.size))
        values[TypeInfoLayout.typeArgsIndex] = if (ty.kind == TypeKind.TYPE_BOXTYPE) {
            unsafe { LLVMConstBitCast(Dependency(ty.Arg(0), info), ptr) }
        } else { ArrayPointer(name + ".typeArgs", infoPtr, TypeInfoValues(args, infoPtr, dependent: info), ptr, CJTI_TYPE_ARGS_ATTR, unnamed: true) }
        if (ty.kind == TypeKind.TYPE_VARRAY || ty.kind == TypeKind.TYPE_CPOINTER || ty.kind == TypeKind.TYPE_RAWARRAY) {
            let element = if (ty.kind == TypeKind.TYPE_CPOINTER) { Get(ty.Arg(0)) } else { Dependency(ty.Arg(0), info) }
            values[TypeInfoLayout.superTypeInfoIndex] = unsafe { LLVMConstBitCast(element, infoPtr) }
        } else if (ty.kind == TypeKind.TYPE_CLASS && !ty.IsAutoEnvBase() && !def.isInterface && let Some(parent) <- ty.Super()) {
            values[TypeInfoLayout.superTypeInfoIndex] = unsafe { LLVMConstBitCast(Get(parent), infoPtr) }
        }
        if (ty.row.argLen != 0) { values[TypeInfoLayout.sourceGenericIndex] = unsafe { LLVMConstBitCast(Template(ty), ptr) } }
        else if (let Some(id) <- finalizer) {
            values[TypeInfoLayout.sourceGenericIndex] = unsafe { LLVMConstBitCast(symbols.TryDeclareFunction(id).getOrThrow(), ptr) }
        }
        unsafe { LLVMSetInitializer(info, TypeInfoConstStruct(raw, values)) }
        if (ty.kind == TypeKind.TYPE_RAWARRAY) {
            unsafe {
                LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
                if (layouts.target.os == OSType.LINUX) { LLVMSetVisibility(info, 1) }
            }
        } else if (ty.row.argLen != 0) {
            if (layouts.target.os == OSType.WINDOWS) { unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.Internal)) } }
            else {
                unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.LinkOnceODR)); LLVMSetVisibility(info, 1) }
            }
        } else if (ty.row.defId != ARENA_INVALID_ID) {
            let defLinkage = decls.pkg.DefinitionLinkTypeInfo(ty.row.defId)
            let isForeignDef = decls.Name(def.packageName) != decls.GetName()
            let llvmLinkage = if (isForeignDef && defLinkage == BasicLinkage.INTERNAL) {
                LLVMLinkage.LinkOnceODR
            } else {
                CHIRLinkage2LLVMLinkage(defLinkage)
            }
            AddLinkageTypeMetadata(info, llvmLinkage, symbols.parallel)
        } else { unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.LinkOnceODR)) } }
        if (ty.kind == TypeKind.TYPE_CLASS && (!modifiable || ty.row.argLen == 0)) {
            let extName = GenClassTypeInfoExtPart(moduleHandle, ctx, layouts.data, info)
            layouts.owner?.AddLLVMUsedVars(extName)
        }
    }

    private func Finalizer(ty: ArenaCGTypeUse, def: DefSlot, info: LLVMValueRef): Option<FuncId> {
        if (ty.kind != TypeKind.TYPE_CLASS) { return None }
        let pkg = OwnerPackage(def)
        let src = decls.Name(def.sourceName)
        if (pkg == CORE_PACKAGE_NAME && src == STD_LIB_FUTURE || pkg == SYNC_PACKAGE_NAME && src == STD_LIB_WAIT_QUEUE) {
            addAttribute(info, src)
        } else if (pkg == CORE_PACKAGE_NAME && (src == "ReferenceMutex" || src == "ReferenceMonitor")) {
            addAttribute(info, src["Reference".size..])
        }
        for (i in 0..def.methods.len) {
            let id = decls.types.DeclarationIdAt(def.methods, i)
            if (decls.types.ReadFunction(id).kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) {
                addAttribute(info, GC_FINALIZER_ATTR)
                return Some(id)
            }
        }
        return None
    }

    private func TypeArguments(ty: ArenaCGTypeUse, dynamic!: Bool): ArrayList<ArenaCGTypeUse> {
        let args = ArrayList<ArenaCGTypeUse>()
        if (ty.IsAutoEnvBase() && !dynamic) {
            let signature = Array<ArenaCGTypeUse>(Int64(ty.row.argLen), { i => ty.Arg(UInt32(i)) })
            args.add(ArenaCGTypeUse(decls, TypeKind.TYPE_FUNC, args: signature))
        } else if (ty.kind == TypeKind.TYPE_FUNC) {
            args.add(ty.Arg(ty.row.argLen - 1))
            for (i in 0..ty.row.argLen - 1) { args.add(ty.Arg(i)) }
        } else if (ty.kind == TypeKind.TYPE_VARRAY && dynamic) {
            for (_ in 0..ty.row.auxBits) { args.add(ty.Arg(0)) }
        } else if (ty.row.defId != ARENA_INVALID_ID || ty.kind == TypeKind.TYPE_TUPLE || ty.kind == TypeKind.TYPE_CPOINTER) {
            for (i in 0..ty.row.argLen) { args.add(ty.Arg(i)) }
        }
        return args
    }

    private func Fields(ty: ArenaCGTypeUse, typeLayout: Option<ArenaCGTypeLayout>): ArrayList<ArenaCGTypeUse> {
        let fields = ArrayList<ArenaCGTypeUse>()
        if (ty.IsAutoEnv()) {
            let word = ArenaCGTypeUse(decls, if (layouts.target.Is32BitPointer()) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 })
            fields.add(word)
            fields.add(word)
        }
        if (ty.kind == TypeKind.TYPE_STRUCT && let Some(layout) <- typeLayout) {
            // CJIRVerifier checks both TypeInfo tables against LLVM element
            // order. The runtime also walks the types to derive size and GC info.
            let members = ty.Fields()
            for (i in 0..members.size) { fields.add(members[Int64(layout.LogicalFieldIndex(UInt32(i)))]) }
        } else if (ty.kind == TypeKind.TYPE_CLASS || ty.kind == TypeKind.TYPE_STRUCT) {
            fields.add(all: ty.Fields())
        } else if (ty.kind == TypeKind.TYPE_TUPLE) {
            for (i in 0..ty.row.argLen) { fields.add(ty.Arg(i)) }
        } else if (ty.kind == TypeKind.TYPE_ENUM) {
            let layout = typeLayout.getOrThrow()
            match (layout.enumKind) {
                case CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED |
                    CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_OTHER =>
                    fields.add(ArenaCGTypeUse(decls, TypeKind.TYPE_INT32))
                case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF |
                    CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_STRUCT_NICHE =>
                    // The runtime skips the placeholder and uses the declared payload at offset zero.
                    fields.add(ZeroSizedType())
                    fields.add(layout.associated.getOrThrow())
                case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF | CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T =>
                    fields.add(ArenaCGTypeUse(decls, TypeKind.TYPE_BOOLEAN))
                    fields.add(layout.associated.getOrThrow())
                case _ => ()
            }
        }
        return fields
    }

    private func OwnerPackage(def: DefSlot): String {
        decls.Name(if (def.genericDecl == ARENA_INVALID_ID) { def.packageName } else { decls.types.ReadDefinition(def.genericDecl).packageName })
    }

    private func Kind(ty: ArenaCGTypeUse, def: DefSlot, enumLayout: Option<ArenaCGTypeLayout>): UInt64 {
        match (ty.kind) {
            case TypeKind.TYPE_CLASS =>
                if (ty.IsAutoEnvBase()) { return UG_FUNC_KIND }
                var current = def
                while (true) {
                    if (OwnerPackage(current) == CORE_PACKAGE_NAME && decls.Name(current.sourceName) == "FinalReference") { return UG_FINALREF_KIND }
                    if (current.superClass == ARENA_INVALID_ID) { break }
                    current = decls.DefinitionOf(current.superClass)
                }
                if (OwnerPackage(def) == REF_PACKAGE_NAME && decls.Name(def.sourceName) == STD_LIB_WEAK_REF) { return UG_WEAKREF_KIND }
                return if (def.isInterface) { UG_INTERFACE_KIND } else { UG_CLASS_KIND }
            case TypeKind.TYPE_STRUCT => return UG_STRUCT_KIND
            case TypeKind.TYPE_ENUM =>
                let layout = enumLayout.getOrThrow()
                return if (layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
                    layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) { UG_COMMON_ENUM_KIND } else { UG_ENUM_KIND }
            case TypeKind.TYPE_CSTRING => return UG_CSTRING
            case TypeKind.TYPE_CPOINTER => return UG_CPOINTER
            case TypeKind.TYPE_VARRAY => return UG_VARRAY
            case TypeKind.TYPE_RAWARRAY => return UG_RAW_ARRAY_KIND
            case TypeKind.TYPE_BOXTYPE => return UG_CLASS_KIND
            case TypeKind.TYPE_TUPLE => return UG_TUPLE_KIND
            case TypeKind.TYPE_FUNC => return UG_CFUNC
            case _ => throw IllegalArgumentException("unexpected TypeInfo kind " + ty.Name())
        }
    }

    private func Dependency(arg: ArenaCGTypeUse, dependent: LLVMValueRef): LLVMValueRef {
        let ty = Normalized(arg)
        let value = Get(ty)
        if (ty.row.argLen != 0 && !ty.IsDynamic()) { layouts.owner?.AddDependentPartialOrderOfTypes(value, dependent) }
        return value
    }

    private func TypeInfoValues(types: ArrayList<ArenaCGTypeUse>, element: LLVMTypeRef,
        dependent!: Option<LLVMValueRef> = None): ArrayList<LLVMValueRef> {
        ArrayList<LLVMValueRef>(types.size, { i =>
            let ti = if (let Some(target) <- dependent) { Dependency(types[i], target) } else { Get(types[i]) }
            unsafe { LLVMConstBitCast(ti, element) }
        })
    }

    func RequestTypeTemplate(typeId: ChirTypeId): LLVMValueRef {
        deferDefinitions = true
        return Template(Normalized(ArenaCGTypeUse(decls, typeId)))
    }

    private func Template(ty: ArenaCGTypeUse): LLVMValueRef {
        let name = ty.TypeTemplateName()
        let template = Global(name, ArenaCGType.GetOrCreateTypeTemplateType(ctx))
        // Builtins (including Closure) have runtime-owned templates.
        if (ty.row.defId == ARENA_INVALID_ID) { return template }
        let def = decls.types.ReadDefinition(ty.row.defId)
        layouts.owner?.AddCodeGenAddedFuncsOrVars(ty.NominalIdentifier(def), name)
        if (ty.IsAutoEnvBase() || unsafe { LLVMIsDeclaration(template) } == 0) { return template }
        let source = if (def.genericDecl == ARENA_INVALID_ID) { def } else { decls.types.ReadDefinition(def.genericDecl) }
        // A concrete specialization can reference a template without carrying
        // its generic definition. Only the source declaration owns callbacks.
        if (source.typeId == ARENA_INVALID_ID || source.genericParams.len == 0) { return template }
        if (templateNames.add(name)) { templates.add((source.typeId, name, template)) }
        return template
    }

    func DrainTypeTemplates(diBuilder!: Option<DIBuilder> = None): Unit {
        while (!templates.isEmpty()) {
            let last = templates.size - 1
            let (id, name, template) = templates[last]
            let _ = templates.remove(at: last)
            if (unsafe { LLVMIsDeclaration(template) } == 0) { continue }
            let ty = ArenaCGTypeUse(decls, id)
            let def = decls.types.ReadDefinition(ty.row.defId)
            let finalizer = Finalizer(ty, def, template)
            let linkage = decls.pkg.DefinitionLinkTypeInfo(ty.row.defId)
            let owned = layouts.owner.map({ owner => owner.GetSubCHIRPackage().OwnsCustomDefName(ty.NominalIdentifier(def)) }) ?? true
            if (!owned || ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.IMPORTED)) {
                if (linkage == BasicLinkage.EXTERNAL_WEAK) {
                    unsafe { LLVMSetLinkage(template, LLVMLinkageValue(LLVMLinkage.ExternalWeak)) }
                }
                continue
            }
            DefineTypeTemplate(ty, def, name, template, finalizer)
            let isForeignDef = decls.Name(def.packageName) != decls.GetName()
            let llvmLinkage = if (linkage == BasicLinkage.INTERNAL) {
                if (isForeignDef) { LLVMLinkage.LinkOnceODR } else { LLVMLinkage.Private }
            } else {
                CHIRLinkage2LLVMLinkage(linkage)
            }
            AddLinkageTypeMetadata(template, llvmLinkage, symbols.parallel)
            if (symbols.options.enableCompileDebug && let Some(di) <- diBuilder && let Some(owner) <- layouts.owner) {
                di.CreateAnonymousTypeForGenericType(template, owner.GetCGPkgContext().arenaDeclarations.TypeAt(id))
            }
        }
    }

    private func DefineTypeTemplate(ty: ArenaCGTypeUse, def: DefSlot, name: String, template: LLVMValueRef,
        finalizer: Option<FuncId>): Unit {
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let i16 = unsafe { LLVMInt16TypeInContext(ctx.raw) }
        let ptr = unsafe { LLVMPointerType(byte, 0) }
        let extPtr = unsafe { LLVMPointerType(ArenaCGType.GetOrCreateExtensionDefPtrType(ctx), 0) }
        let runtimeName = name[0..name.size - 3]
        let qualified = if (let Some(i) <- runtimeName.indexOf("::")) {
            runtimeName[0..i] + "/" + runtimeName[i + 2..]
        } else { runtimeName }
        // Generic records may be unsized until their arguments are supplied.
        // Only an enum needs layout classification to choose its fields.
        let layout: Option<ArenaCGTypeLayout> = if (ty.kind == TypeKind.TYPE_ENUM) { layouts.Resolve(ty) } else { None }
        let fields = Fields(ty, layout)
        let values = ArrayList<LLVMValueRef>()
        values.add(LLVMTypeNameString(moduleHandle, ctx, runtimeName, false, qualified))
        values.add(unsafe { LLVMConstInt(byte, Kind(ty, def, layout), 0) })
        values.add(unsafe { LLVMConstNull(byte) })
        values.add(unsafe { LLVMConstInt(i16, UInt64(fields.size), 0) })
        values.add(unsafe { LLVMConstInt(i16, UInt64(def.genericParams.len), 0) })
        values.add(GenFieldsFnsOfTypeTemplate(ty, name, fields, layout, eraseRefPayload: true))
        values.add(GenSuperFnOfTypeTemplate(ty, def, name, ptr))
        values.add(if (let Some(id) <- finalizer) {
            unsafe { LLVMConstBitCast(symbols.TryDeclareFunction(id).getOrThrow(), ptr) }
        } else { unsafe { LLVMConstNull(ptr) } })
        values.add(unsafe { LLVMConstNull(ptr) })
        values.add(ExtensionDefPointer(moduleHandle, ctx, extPtr, symbols.extensionStarts.get(ty.RuntimeName()), false))
        values.add(unsafe { LLVMConstInt(i16, INHERITED_CLASS_NUM_FE_FLAG | InheritedCount(ty), 0) })
        unsafe { LLVMSetInitializer(template, TypeInfoConstStruct(ArenaCGType.GetOrCreateTypeTemplateType(ctx), values)) }
        addAttribute(template, TYPE_TEMPLATE_ATTR)
    }

    private func InheritedCount(ty: ArenaCGTypeUse): UInt64 {
        if (ty.kind == TypeKind.TYPE_CLASS && !ty.IsAutoEnv()) { return UInt64(decls.VTableSizeOf(ty.row.defId)) }
        return 0
    }

    func EnumCtorFieldInfos(name: String, fields: Array<ChirTypeId>): LLVMValueRef {
        deferDefinitions = true
        let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) }
        let infoPtr = ArenaCGType.GetOrCreateTypeInfoPtrType(ctx)
        let types = ArrayList<ArenaCGTypeUse>(fields.size, { i => ArenaCGTypeUse(decls, fields[i]) })
        return ArrayPointer(name + ".fields", infoPtr, TypeInfoValues(types, infoPtr), ptr, CJTI_FIELDS_ATTR, unnamed: true)
    }

    func EnumCtorOffsets(name: String, layout: LLVMTypeRef): LLVMValueRef {
        let count = unsafe { LLVMCountStructElementTypes(layout) }
        let i32 = unsafe { LLVMInt32TypeInContext(ctx.raw) }
        let offsets = ArrayList<LLVMValueRef>(Int64(count), { i =>
            unsafe { LLVMConstInt(i32, layouts.data.GetOffsetOfElement(layout, UInt32(i)), 0) }
        })
        return ArrayPointer(name + ".offsets", i32, offsets, unsafe { LLVMPointerType(i32, 0) },
            CJTI_OFFSETS_ATTR, unnamed: true)
    }

    func GenEnumCtorFields(enumId: ChirTypeId, name: String, fields: Array<ChirTypeId>): LLVMValueRef {
        deferDefinitions = true
        let ty = ArenaCGTypeUse(decls, enumId)
        let members = ArrayList<ArenaCGTypeUse>(fields.size, { i => ArenaCGTypeUse(decls, fields[i]) })
        return GenFieldsFnsOfTypeTemplate(ty, name, members, layouts.Resolve(ty).getOrThrow())
    }

    func GenEnumCtorSuper(enumId: ChirTypeId, name: String): LLVMValueRef {
        let template = RequestTypeTemplate(enumId)
        let callback = Callback(name + ".superTiFn", { builder, fn =>
            CallIntrinsic(builder, GET_TYPE_INFO_INTRINSIC_NAME, [template, unsafe { LLVMGetParam(fn, 0) },
                unsafe { LLVMGetParam(fn, 1) }])
        })
        return unsafe { LLVMConstBitCast(callback, LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0)) }
    }

    private func ObjectTypeId(): ChirTypeId {
        if (let Some(cached) <- objectTypeId) { return cached }
        for (id in 0..decls.types.TypeCount()) {
            let row = decls.types.ReadType(id)
            if (row.typeKind != TypeKind.TYPE_CLASS || row.defId == ARENA_INVALID_ID) { continue }
            let def = decls.types.ReadDefinition(row.defId)
            if (decls.Name(def.sourceName) == OBJECT_NAME && OwnerPackage(def) == CORE_PACKAGE_NAME) {
                objectTypeId = id
                return id
            }
        }
        objectTypeId = ARENA_INVALID_ID
        return ARENA_INVALID_ID
    }

    private func ObjectTypeInfo(): LLVMValueRef {
        let id = ObjectTypeId()
        if (id != ARENA_INVALID_ID) { return Get(ArenaCGTypeUse(decls, id)) }
        let info = Global(CORE_PACKAGE_NAME + ":" + OBJECT_NAME + ".ti", ArenaCGType.GetOrCreateTypeInfoType(ctx))
        addAttribute(info, GC_KLASS_ATTR)
        return info
    }

    private func GenFieldsFnsOfTypeTemplate(ty: ArenaCGTypeUse, name: String, fields: ArrayList<ArenaCGTypeUse>,
        layout: Option<ArenaCGTypeLayout>, eraseRefPayload!: Bool = false): LLVMValueRef {
        let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) }
        if (fields.isEmpty()) { return unsafe { LLVMConstNull(ptr) } }
        let optionPayload: Option<ArenaCGTypeUse> = if (let Some(shape) <- layout &&
            shape.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T) {
            shape.associated
        } else { None }
        let callbacks = ArrayList<LLVMValueRef>()
        for (i in 0..fields.size) {
            let fieldName = name + ".fieldTiFn." + i.toString()
            // Constructor storage uses a placeholder reference. Both callbacks
            // need the actual payload binder to select the runtime layout.
            let field = optionPayload ?? fields[i]
            callbacks.add(Callback(fieldName, { builder, fn =>
                // The enum template describes a reference slot as Object.
                // Constructor templates retain the declared payload type.
                if (eraseRefPayload && i == 1 && let Some(shape) <- layout &&
                    shape.enumKind == CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF) {
                    return ObjectTypeInfo()
                }
                let ti = CreateTypeInfoForCallbackBody(builder, field, ty, unsafe { LLVMGetParam(fn, 1) })
                if (optionPayload.isSome() && i == 0) {
                    let isRef = CallIntrinsic(builder, IS_REFERENCE_INTRINSIC_NAME, [ti])
                    let zero = Get(ZeroSizedType())
                    let boolean = Get(ArenaCGTypeUse(decls, TypeKind.TYPE_BOOLEAN))
                    unsafe { LLVMBuildSelect(builder, isRef, zero, boolean, EMPTY_CSTRING) }
                } else { ti }
            }))
        }
        return ArrayPointer(name + ".fieldTiFns", unsafe { LLVMTypeOf(callbacks[0]) }, callbacks, ptr,
            CJTT_FIELDS_FNS_ATTR, constant: false)
    }

    private func ZeroSizedType(): ArenaCGTypeUse {
        ArenaCGTypeUse(decls, TypeKind.TYPE_VARRAY, args: [ArenaCGTypeUse(decls, TypeKind.TYPE_INT8)])
    }

    private func GenSuperFnOfTypeTemplate(ty: ArenaCGTypeUse, def: DefSlot, name: String, ptr: LLVMTypeRef): LLVMValueRef {
        if (ty.kind == TypeKind.TYPE_CLASS && !def.isInterface && let Some(parent) <- ty.Super()) {
            let fn = Callback(name + ".superTiFn", { builder, fn =>
                CreateTypeInfoForCallbackBody(builder, parent, ty, unsafe { LLVMGetParam(fn, 1) })
            })
            return unsafe { LLVMConstBitCast(fn, ptr) }
        }
        return unsafe { LLVMConstNull(ptr) }
    }

    private func Callback(name: String, body: (LLVMBuilderRef, LLVMValueRef) -> LLVMValueRef): LLVMValueRef {
        let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) }
        let args = ArrayList<LLVMTypeRef>([unsafe { LLVMInt32TypeInContext(ctx.raw) },
            unsafe { LLVMPointerType(ArenaCGType.GetOrCreateTypeInfoPtrType(ctx), 0) }])
        let fn = GetOrInsertFunctionDeclaration(moduleHandle, name, ArenaCGType.GetCodeGenFunctionType(ctx, ptr, args))
        if (unsafe { LLVMIsDeclaration(fn) } == 0) { return fn }
        unsafe {
            LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.Private))
            LLVMSetUnnamedAddress(fn, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
        }
        AddFnAttr(fn, "native-interface-fn")
        try (builder = LLVMBuilderHandle.Create(ctx), entry = InstructionName("entry")) {
            unsafe { LLVMPositionBuilderAtEnd(builder.raw, LLVMAppendBasicBlockInContext(ctx.raw, fn, entry.value)) }
            let result = body(builder.raw, fn)
            unsafe { LLVMBuildRet(builder.raw, LLVMBuildBitCast(builder.raw, result, ptr, EMPTY_CSTRING)) }
        }
        return fn
    }

    private func CallIntrinsic(builder: LLVMBuilderRef, name: String, args: Array<LLVMValueRef>): LLVMValueRef {
        let id = intrinsicIDs.Get(name)
        if (id == 0) { throw IllegalStateException("unknown LLVM intrinsic: " + name) }
        let fn = unsafe { LLVMGetIntrinsicDeclaration(moduleHandle.raw, id, CPointer<LLVMTypeRef>(), 0) }
        var result = LLVMNullValue()
        try (params = LibC.malloc<LLVMValueRef>(count: args.size).asResource()) {
            for (i in 0..args.size) { unsafe { (params.value + i).write(args[i]) } }
            result = unsafe { LLVMBuildCall2(builder, LLVMGlobalGetValueType(fn), fn, params.value, UInt32(args.size), EMPTY_CSTRING) }
        }
        return result
    }

    private func TypeInfoSlot(builder: LLVMBuilderRef, array: LLVMValueRef, index: UInt64): LLVMValueRef {
        let ptr = ArenaCGType.GetOrCreateTypeInfoPtrType(ctx)
        var result = LLVMNullValue()
        try (offset = LibC.malloc<LLVMValueRef>().asResource()) {
            unsafe {
                offset.value.write(LLVMConstInt(LLVMInt32TypeInContext(ctx.raw), index, 0))
                result = LLVMBuildInBoundsGEP2(builder, ptr, array, offset.value, 1, EMPTY_CSTRING)
            }
        }
        return result
    }

    private func CreateTypeInfoForCallbackBody(builder: LLVMBuilderRef, member: ArenaCGTypeUse,
        source: ArenaCGTypeUse, runtimeArgs: LLVMValueRef): LLVMValueRef {
        let ty = Normalized(member)
        if (!ty.IsDynamic()) { return Get(ty) }
        let ptr = ArenaCGType.GetOrCreateTypeInfoPtrType(ctx)
        if (ty.kind == TypeKind.TYPE_GENERIC) {
            for (i in 0..source.row.argLen) {
                let param = source.Arg(i)
                if (param.id == ty.id || (param.row.binderId != ARENA_INVALID_ID && param.row.binderId == ty.row.binderId) ||
                    (param.row.nameId != ARENA_INVALID_ID && param.row.nameId == ty.row.nameId)) {
                    let slot = TypeInfoSlot(builder, runtimeArgs, UInt64(i))
                    return unsafe { LLVMBuildLoad2(builder, ptr, slot, EMPTY_CSTRING) }
                }
            }
            throw IllegalStateException("missing template type parameter " + ty.Name())
        }
        let args = TypeArguments(ty, dynamic: !ty.IsAutoEnvBase())
        if (ty.kind == TypeKind.TYPE_RAWARRAY || ty.kind == TypeKind.TYPE_BOXTYPE) { args.add(ty.Arg(0)) }
        let count = unsafe { LLVMConstInt(LLVMInt32TypeInContext(ctx.raw), UInt64(args.size), 0) }
        let array = unsafe { LLVMBuildArrayAlloca(builder, ptr, count, EMPTY_CSTRING) }
        for (i in 0..args.size) {
            let value = CreateTypeInfoForCallbackBody(builder, args[i], source, runtimeArgs)
            let slot = TypeInfoSlot(builder, array, UInt64(i))
            unsafe { LLVMBuildStore(builder, value, slot) }
        }
        return CallIntrinsic(builder, GET_TYPE_INFO_INTRINSIC_NAME, [Template(ty), count, array])
    }

    private func ArrayPointer(name: String, element: LLVMTypeRef, values: ArrayList<LLVMValueRef>, ptr: LLVMTypeRef,
        attr: String, unnamed!: Bool = false, constant!: Bool = true): LLVMValueRef {
        if (values.isEmpty()) { return unsafe { LLVMConstNull(ptr) } }
        let array = Global(name, unsafe { LLVMArrayType(element, UInt32(values.size)) })
        unsafe {
            LLVMSetInitializer(array, TypeInfoConstArray(element, values))
            LLVMSetLinkage(array, LLVMLinkageValue(LLVMLinkage.Private))
            if (constant) { LLVMSetGlobalConstant(array, 1) }
            if (unnamed) { LLVMSetUnnamedAddress(array, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr)) }
        }
        if (!attr.isEmpty()) { addAttribute(array, attr) }
        return unsafe { LLVMConstBitCast(array, ptr) }
    }
}

public func GetOrInsertCodeGenGlobal(cgMod: CGModule, globalName: String, globalType: LLVMTypeRef): LLVMValueRef {
    let moduleHandle = cgMod.GetLLVMModule() ?? return LLVMNullValue()
    return GetOrInsertLLVMGlobal(moduleHandle, globalName, globalType)
}

public func GetOrCreateGenericTypeInfoType(context: LLVMContextHandle): LLVMTypeRef {
    var result = LLVMNullType()
    try (nameCString = unsafe { LibC.mallocCString("GenericTypeInfo") }.asResource()) {
        result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
        if (!result.isNull()) {
            return result
        }
        result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
    }
    let i8Type = unsafe { LLVMInt8TypeInContext(context.raw) }
    let i32Type = unsafe { LLVMInt32TypeInContext(context.raw) }
    let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
    let body = ArrayList<LLVMTypeRef>()
    body.add(i8PtrType)
    body.add(i8Type)
    body.add(i32Type)
    body.add(i8PtrType)
    SetStructTypeBody(result, body)
    return result
}

public func GetOrCreateGenericCustomTypeInfoType(context: LLVMContextHandle): LLVMTypeRef {
    var result = LLVMNullType()
    try (nameCString = unsafe { LibC.mallocCString("GenericCustomTypeInfo") }.asResource()) {
        result = unsafe { LLVMGetTypeByName2(context.raw, nameCString.value) }
        if (!result.isNull()) {
            return result
        }
        result = unsafe { LLVMStructCreateNamed(context.raw, nameCString.value) }
    }
    let i8Type = unsafe { LLVMInt8TypeInContext(context.raw) }
    let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
    let body = ArrayList<LLVMTypeRef>()
    body.add(i8PtrType)
    body.add(i8Type)
    body.add(i8Type)
    body.add(i8PtrType)
    body.add(i8PtrType)
    SetStructTypeBody(result, body)
    return result
}

func TypeInfoConstArray(elementType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstArray(elementType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstArray(elementType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}

func ExtensionDefPointer(moduleHandle: Option<LLVMModuleHandle>, ctx: LLVMContextHandle, ptr: LLVMTypeRef,
    start: Option<Int64>, external: Bool): LLVMValueRef {
    if (let Some(moduleHandle) <- moduleHandle && let Some(start) <- start) {
        let name = if (external) { "ExternalExtensionDefs" } else { "NonExternalExtensionDefs" }
        try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
            let table = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, symbol.value) }
            if (!table.isNull()) {
                let i32 = unsafe { LLVMInt32TypeInContext(ctx.raw) }
                return unsafe { TypeInfoConstInBoundsGEP2(LLVMGlobalGetValueType(table), table,
                    LLVMConstInt(i32, 0, 0), LLVMConstInt(i32, UInt64(start), 0)) }
            }
        }
    }
    return unsafe { LLVMConstNull(ptr) }
}

func InlineMTable(ctx: LLVMContextHandle, ptr: LLVMTypeRef, inherited: UInt64, is32Bit: Bool,
    start: Option<Int64>, count: Int64, matches: (Int64) -> Bool): (LLVMValueRef, UInt64) {
    if (inherited >> 14u64 != 0 || start.isNone() || is32Bit || count >= MTABLE_INLINE_BITS_LIMIT) {
        return (unsafe { LLVMConstNull(ptr) }, inherited)
    }
    var first: Int64 = 0
    while (first < count && !matches(first)) { first++ }
    var bits = TYPEINFO_MTABLE_INLINE_FLAG
    for (i in first..count) {
        if (matches(i)) { bits |= 1u64 << UInt64(i - first) }
    }
    let i64 = unsafe { LLVMInt64TypeInContext(ctx.raw) }
    return (unsafe { LLVMConstIntToPtr(LLVMConstInt(i64, bits, 0), ptr) }, inherited + UInt64(first))
}

func TypeInfoConstStruct(structType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstNamedStruct(structType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstNamedStruct(structType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}

private func TypeInfoConstInBoundsGEP2(elementType: LLVMTypeRef, pointer: LLVMValueRef,
    firstIndex: LLVMValueRef, secondIndex: LLVMValueRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (indexPtr = LibC.malloc<LLVMValueRef>(count: 2).asResource()) {
        unsafe {
            (indexPtr.value + 0).write(firstIndex)
            (indexPtr.value + 1).write(secondIndex)
            result = LLVMConstInBoundsGEP2(elementType, pointer, indexPtr.value, 2u32)
        }
    }
    return result
}

func GenClassTypeInfoExtPart(moduleHandle: LLVMModuleHandle, llvmCtx: LLVMContextHandle,
    data: LLVMTargetDataHandle, rawTypeInfo: LLVMValueRef): String {
    addAttribute(rawTypeInfo, HAS_EXT_PART)
    let extPartType = ArenaCGType.GetClassTTExtTypeVer1(llvmCtx)
    let typeInfoName = LLVMCStringToString(unsafe { LLVMGetValueName(rawTypeInfo) }) ?? ""
    let extPart = GetOrInsertLLVMGlobal(moduleHandle, "ext_" + typeInfoName, extPartType)
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(llvmCtx.raw), 0u32) }
    let i16Type = unsafe { LLVMInt16TypeInContext(llvmCtx.raw) }
    let i32Type = unsafe { LLVMInt32TypeInContext(llvmCtx.raw) }
    let i8Type = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
    let values = ArrayList<LLVMValueRef>()
    values.add(unsafe { LLVMConstBitCast(rawTypeInfo, i8PtrType) })
    values.add(unsafe { LLVMConstInt(i16Type, 1u64, 0) })
    values.add(unsafe { LLVMConstInt(i32Type, data.GetTypeAllocSize(extPartType), 0) })
    values.add(unsafe { LLVMConstInt(i8Type, 1u64, 0) })
    unsafe {
        LLVMSetGlobalConstant(extPart, 1)
        LLVMSetUnnamedAddress(extPart, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
        LLVMSetInitializer(extPart, TypeInfoConstStruct(extPartType, values))
        LLVMSetLinkage(extPart, LLVMLinkageValue(LLVMLinkage.Private))
    }
    addAttribute(extPart, GC_TI_EXT_ATTR)
    return "ext_" + typeInfoName
}
