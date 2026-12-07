package cjcj::codegen

import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::option.OSType
import cjcj::utils.{CORE_PACKAGE_NAME, REF_PACKAGE_NAME, STD_LIB_FUTURE, STD_LIB_WAIT_QUEUE, STD_LIB_WEAK_REF, SYNC_PACKAGE_NAME}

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

    func Drain(): Unit { DefinePending(includeDeferred: true) }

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
            else { CGType.GetOrCreateTypeInfoType(ctx) }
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
            values.add(Template(ty, ptr))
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
            let layoutName = LLVMCStringToString(unsafe { LLVMGetStructName(layout.layoutType) }) ?? ""
            LLVMSetGlobalStringMetadata(ctx, info, GC_TYPE_META_NAME, layoutName)
        }
        if (ty.kind == TypeKind.TYPE_BOXTYPE) {
            LLVMSetGlobalStringMetadata(ctx, info, GC_TYPE_META_NAME, STRUCT_TYPE_PREFIX + ty.TypeString())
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
        let infoPtr = CGType.GetOrCreateTypeInfoPtrType(ctx)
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
        let inherited = if (ty.kind == TypeKind.TYPE_CLASS && !ty.IsAutoEnv()) { UInt64(decls.VTableSizeOf(ty.row.defId)) } else { 0u64 }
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
            unsafe { LLVMConstInt(i32, layouts.data.GetOffsetOfElement(layout.layoutType, UInt32(i)), 0) }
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
        if (ty.row.argLen != 0) { values[TypeInfoLayout.sourceGenericIndex] = Template(ty, ptr) }
        else if (let Some(id) <- finalizer) {
            values[TypeInfoLayout.sourceGenericIndex] = unsafe { LLVMConstBitCast(symbols.TryDeclareFunction(id).getOrThrow(), ptr) }
        }
        unsafe { LLVMSetInitializer(info, TypeInfoConstStruct(raw, values)) }
        if (ty.kind == TypeKind.TYPE_RAWARRAY) { unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.LinkOnceODR)) } }
        else if (ty.row.argLen != 0) {
            if (layouts.target.os == OSType.WINDOWS) { unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.Internal)) } }
            else {
                unsafe { LLVMSetLinkage(info, LLVMLinkageValue(LLVMLinkage.LinkOnceODR)); LLVMSetVisibility(info, 1) }
            }
        } else if (ty.row.defId != ARENA_INVALID_ID) {
            AddLinkageTypeMetadata(info, CHIRLinkage2LLVMLinkage(decls.pkg.DefinitionLinkTypeInfo(ty.row.defId)), symbols.parallel)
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

    private func Fields(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout): ArrayList<ArenaCGTypeUse> {
        let fields = ArrayList<ArenaCGTypeUse>()
        if (ty.IsAutoEnv()) {
            let word = ArenaCGTypeUse(decls, if (layouts.target.Is32BitPointer()) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 })
            fields.add(word)
            fields.add(word)
        }
        if (ty.kind == TypeKind.TYPE_CLASS || ty.kind == TypeKind.TYPE_STRUCT) { fields.add(all: ty.Fields()) }
        else if (ty.kind == TypeKind.TYPE_TUPLE) {
            for (i in 0..ty.row.argLen) { fields.add(ty.Arg(i)) }
        } else if (ty.kind == TypeKind.TYPE_ENUM) {
            match (layout.enumKind) {
                case CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED |
                    CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED | CGEnumTypeKind.EXHAUSTIVE_OTHER =>
                    fields.add(ArenaCGTypeUse(decls, TypeKind.TYPE_INT32))
                case CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF =>
                    fields.add(ArenaCGTypeUse(decls, TypeKind.TYPE_VARRAY, args: [ArenaCGTypeUse(decls, TypeKind.TYPE_INT8)]))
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

    private func Kind(ty: ArenaCGTypeUse, def: DefSlot, layout: ArenaCGTypeLayout): UInt64 {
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
                return if (layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED ||
                    layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER) { UG_COMMON_ENUM_KIND } else { UG_ENUM_KIND }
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

    private func Template(ty: ArenaCGTypeUse, ptr: LLVMTypeRef): LLVMValueRef {
        let name = ty.TypeTemplateName()
        if (ty.row.defId != ARENA_INVALID_ID) {
            layouts.owner?.AddCodeGenAddedFuncsOrVars(ty.NominalIdentifier(decls.types.ReadDefinition(ty.row.defId)), name)
        }
        return unsafe { LLVMConstBitCast(Global(name, CGType.GetOrCreateTypeTemplateType(ctx)), ptr) }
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
