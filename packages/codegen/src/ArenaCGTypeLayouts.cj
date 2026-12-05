package cjcj::codegen

import std.collection.*
import cjcj::chir.*
import cjcj::option.TripleInfo
import cjcj::mangle.DecimalToManglingNumber

private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public struct ArenaCGTypeLayout {
    public let valueType: LLVMTypeRef
    public let layoutType: LLVMTypeRef
    let unionSize: Option<Int64>
    let payloadIndex: UInt32
    let enumKind: CGEnumTypeKind
    let incompleteCFunc: Bool
    let associated: Option<ArenaCGTypeUse>
    public let knownSize: Option<Int64>
    public let knownAlignment: Option<Int64>
    public prop size: Int64 { get() { knownSize.getOrThrow() } }
    public prop alignment: Int64 { get() { knownAlignment.getOrThrow() } }

    init(valueType: LLVMTypeRef, layoutType: LLVMTypeRef, size: Option<Int64>, alignment: Option<Int64>,
        enumKind!: CGEnumTypeKind = CGEnumTypeKind.UNKNOWN, associated!: Option<ArenaCGTypeUse> = None,
        incompleteCFunc!: Bool = false, unionSize!: Option<Int64> = None, payloadIndex!: UInt32 = 0) {
        this.valueType = valueType
        this.layoutType = layoutType
        this.unionSize = unionSize
        this.payloadIndex = payloadIndex
        this.enumKind = enumKind
        this.associated = associated
        this.incompleteCFunc = incompleteCFunc
        knownSize = size
        knownAlignment = alignment
    }
}

// Owned by a single LLVM context during CodeGen. The package has finished
// editing its declarations before any target-specific layout is cached.
public class ArenaCGTypeLayouts {
    let declarations: ArenaCGDeclarations
    private let types: ChirTypeReader
    let ctx: LLVMContextHandle
    let data: LLVMTargetDataHandle
    let target: TripleInfo
    let owner: Option<CGContext>
    private let pendingRecords = HashMap<String, String>()
    private let provisionalRecords = HashMap<String, ArenaCGTypeLayout>()
    private let activeEnums = HashSet<String>()
    private var resolving: Array<Bool>
    private var slots: Array<Option<ArenaCGTypeLayout>>

    public init(declarations: ArenaCGDeclarations, ctx: LLVMContextHandle, data: LLVMTargetDataHandle, target: TripleInfo,
        owner!: Option<CGContext> = None) {
        this.declarations = declarations
        types = declarations.types
        this.ctx = ctx
        this.data = data
        this.target = target
        this.owner = owner
        resolving = Array<Bool>(Int64(types.TypeCount()), repeat: false)
        slots = Array<Option<ArenaCGTypeLayout>>(Int64(types.TypeCount()), repeat: None)
    }

    // Returns None when storage needs more than the public type/declaration rows.
    public func TryGetLayout(id: ChirTypeId): Option<ArenaCGTypeLayout> {
        if (id == ARENA_INVALID_ID) { return None }
        let local = ArenaIsProvisionalId(id)
        let published = Int64(types.TypeCount())
        let index = if (local) {
            let slot = ArenaProvisionalIndex(id)
            if (slot >= (declarations.localTypes.map({ pool => pool.localTypeCount }) ?? 0)) { return None }
            published + slot
        } else {
            if (Int64(id) >= published) { return None }
            Int64(id)
        }
        if (index >= slots.size) {
            let count = index + 1
            let expanded = Array<Option<ArenaCGTypeLayout>>(max(count, slots.size + 128), repeat: None)
            slots.copyTo(expanded)
            slots = expanded
            let active = Array<Bool>(expanded.size, repeat: false)
            resolving.copyTo(active)
            resolving = active
        }
        if (let Some(cached) <- slots[index]) { return cached }
        if (resolving[index]) {
            let ty = ArenaCGTypeUse(declarations, id)
            if (ty.kind == TypeKind.TYPE_STRUCT) { return provisionalRecords.get(ty.TypeString()) }
            if (ty.kind == TypeKind.TYPE_FUNC && (ty.row.flags & 2) != 0) { return IncompleteCFunction() }
            return None
        }
        resolving[index] = true
        try {
            let layout = Register(Build(ArenaCGTypeUse(declarations, id)))
            if (let Some(value) <- layout && !value.valueType.isNull() && !value.incompleteCFunc) {
                slots[index] = layout
            }
            return layout
        } finally { resolving[index] = false }
    }

    func Resolve(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        if (ty.cacheable) { return TryGetLayout(ty.id) }
        return Register(Build(ty))
    }

    private func Register(result: Option<ArenaCGTypeLayout>): Option<ArenaCGTypeLayout> {
        if (let Some(owner) <- owner && let Some(layout) <- result && !layout.layoutType.isNull()) {
            if (let Some(name) <- LLVMCStringToString(unsafe { LLVMGetStructName(layout.layoutType) }) && !name.isEmpty()) {
                owner.AddGeneratedStructType(name)
            }
        }
        return result
    }

    private func Build(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let row = ty.row
        let kind = ty.kind
        if (row.kind > 0 && row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_VOID))) {
            let suffix = match (row.modal) {
                case 0 => ""
                case 1 => " " + ModalInfo(CHIRMode.MAYBE).ToString()
                case 2 => " " + ModalInfo(CHIRMode.MUST).ToString()
                case _ => throw IllegalArgumentException("invalid arena type modal")
            }
            let (raw, layout) = PrimitiveLLVMLayout(ctx, target.GetArchType(), kind, TypeKindName(kind) + suffix)
            // CHIR native integers carry 64-bit numeric bitness even on 32-bit targets.
            let size = match (kind) {
                case TypeKind.TYPE_VOID | TypeKind.TYPE_UNIT | TypeKind.TYPE_NOTHING => 0i64
                case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE => 8i64
                case _ => Int64(data.GetTypeStoreSize(raw))
            }
            return ArenaCGTypeLayout(raw, layout, size, max(1i64, size))
        }
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let ptr = unsafe { LLVMPointerType(byte, 0) }
        match (kind) {
            case TypeKind.TYPE_REFTYPE =>
                let base = ty.Arg(0)
                let raw = match (base.kind) {
                    case TypeKind.TYPE_CLASS | TypeKind.TYPE_RAWARRAY | TypeKind.TYPE_BOXTYPE => CGType.GetRefType(ctx)
                    case TypeKind.TYPE_STRUCT =>
                        let pending = pendingRecords.get(base.TypeString())
                        let pointee = if (let Some(name) <- pending) { GetOrCreateNamedStructType(ctx, name) } else { (Resolve(base) ?? return None).valueType }
                        unsafe { LLVMPointerType(pointee, 0) }
                    case _ => unsafe { LLVMPointerType((Resolve(base) ?? return None).valueType, 0) }
                }
                return ScalarLayout(raw)
            case TypeKind.TYPE_THIS => return ArenaCGTypeLayout(LLVMNullType(), LLVMNullType(), None, None)
            case TypeKind.TYPE_GENERIC => return ArenaCGTypeLayout(CGType.GetRefType(ctx), LLVMNullType(), None, None)
            case TypeKind.TYPE_BOXTYPE => return ScalarLayout(byte)
            case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING =>
                return ScalarLayout(ptr, layout: NamedBody(TypeKindName(kind) + ".Type", [ptr]))
            case TypeKind.TYPE_FUNC =>
                let raw = if ((row.flags & 2) != 0) {
                    let signature = ArenaCGFunctionSignature(this, ty)
                    if (!signature.Build()) {
                        if (!pendingRecords.isEmpty()) { return IncompleteCFunction() }
                        return None
                    }
                    unsafe { LLVMPointerType(signature.LLVMType(), 0) }
                } else { CGType.GetRefType(ctx) }
                return ScalarLayout(raw, layout: NamedBody("Func.Type", [ptr]))
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_TUPLE => return RecordLayout(ty)
            case TypeKind.TYPE_VARRAY =>
                let element = Resolve(ty.Arg(0)) ?? return None
                let alignment = element.knownAlignment ?? return None
                let raw = unsafe { LLVMSelfhostArrayType64(element.valueType, row.auxBits) }
                let layout = NamedBody("VArray." + row.auxBits.toString() + ty.Arg(0).Mangle(), [raw])
                let size = data.GetTypeAllocSize(raw)
                if (size > UInt64(UInt32.Max)) { throw IllegalArgumentException("VArray layout size exceeds UInt32 range") }
                let align = max(Int64(data.GetABITypeAlignment(raw)), alignment)
                owner?.SetLLVMTypeAlignment(raw, UInt32(align))
                return ArenaCGTypeLayout(raw, layout, Int64(size), align)
            case TypeKind.TYPE_RAWARRAY =>
                let element = ty.Arg(0)
                let field = Resolve(element) ?? return None
                if (field.knownSize.isNone()) { return ArenaCGTypeLayout(byte, LLVMNullType(), None, None) }
                let refArray = unsafe { LLVMGetTypeKind(field.valueType) } == LLVM_POINTER_TYPE_KIND &&
                    unsafe { LLVMGetPointerAddressSpace(field.valueType) } == 1
                let storage = if (refArray) { CGType.GetRefType(ctx) } else { field.valueType }
                var name = "refArray"
                if (!refArray) {
                    let prefix = if (row.auxBits > 1) { "A" + DecimalToManglingNumber(row.auxBits.toString()) } else { "" }
                    var base = element
                    if (base.kind == TypeKind.TYPE_REFTYPE) { base = base.Arg(0) }
                    let rawName = if (base.kind == TypeKind.TYPE_ENUM &&
                        (let Some(e) <- Resolve(base)) && (e.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED ||
                            e.enumKind == CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED)) {
                        "UInt32"
                    } else { LayoutTypeName(element) }
                    name = prefix + rawName
                }
                let base = CGType.GetArrayBaseType(ctx)
                let layout = NamedBody(ARRAY_LAYOUT_PREFIX + name, [base, unsafe { LLVMArrayType(storage, 0) }])
                return ArenaCGTypeLayout(byte, layout, field.size, 1)
            case TypeKind.TYPE_ENUM =>
                let key = ty.TypeString()
                if (activeEnums.contains(key)) { return None }
                activeEnums.add(key)
                try { return EnumLayout(ty) } finally { activeEnums.remove(key) }
            case _ => ()
        }
        return None
    }

    private func IncompleteCFunction(): ArenaCGTypeLayout {
        let raw = unsafe { LLVMPointerType(LLVMStructTypeInContext(ctx.raw, CPointer<LLVMTypeRef>(), 0, 0), 0) }
        return ScalarLayout(raw, incompleteCFunc: true)
    }

    private func ScalarLayout(raw: LLVMTypeRef, layout!: LLVMTypeRef = LLVMNullType(), incompleteCFunc!: Bool = false): ArenaCGTypeLayout {
        ArenaCGTypeLayout(raw, layout, Int64(data.GetTypeAllocSize(raw)), Int64(data.GetABITypeAlignment(raw)),
            incompleteCFunc: incompleteCFunc)
    }

    private func NamedBody(name: String, fields: Array<LLVMTypeRef>, packed!: Bool = false): LLVMTypeRef {
        let layout = GetOrCreateNamedStructType(ctx, name)
        if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) { SetStructTypeBody(layout, ArrayList<LLVMTypeRef>(fields), packed: packed) }
        return layout
    }

    private func EnumLayout(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let def = types.ReadDefinition(ty.row.defId)
        let ctors = def.constructors
        var payload: Option<ArenaCGTypeUse> = None
        var payloadIndex = 0u32
        var nonempty = 0u32
        var hasRef = false
        var unionSize: Option<Int64> = Some(0)
        let android = CGEnumType.NeedAndroidArm32AlignedEnumLayout(target)
        for (i in 0..ctors.len) {
            let sig = declarations.ConstructorAt(ctors, i).signature
            if (sig == ARENA_INVALID_ID) { return None }
            let args = types.ReadType(sig).argLen
            if (args <= 1) { continue }
            nonempty++
            if (!def.isExhaustive) { return FixedEnum(CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED) }
            var size = 0i64
            let model = ArrayList<LLVMTypeRef>()
            if (android) { model.add(unsafe { LLVMInt32TypeInContext(ctx.raw) }) }
            for (j in 0..args - 1) {
                let arg = ty.Instantiate(types.TypeArgument(sig, j))
                if (args == 2) { payload = arg; payloadIndex = i }
                if (ContainsActiveEnum(arg)) {
                    hasRef = true
                    unionSize = None
                    continue
                }
                let layout = Resolve(arg) ?? return None
                if (let Some(n) <- layout.knownSize) { size += n } else { unionSize = None }
                hasRef = hasRef || EnumPayloadContainsRef(layout.valueType)
                if (android) { model.add((Resolve(arg.StripRefs()) ?? return None).valueType) }
            }
            if (let Some(n) <- unionSize) {
                if (android) { size = Int64(data.GetTypeAllocSize(LiteralStruct(ctx, model.toArray()))) - 4 }
                unionSize = Some(max(n, size))
            }
        }
        if (def.isExhaustive && ctors.len == 1 && ty.row.argLen == 0 && unionSize == Some(0i64)) {
            return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ZERO_SIZE, unionSize: unionSize)
        }
        if (nonempty == 0) {
            return FixedEnum(if (def.isExhaustive) { CGEnumTypeKind.EXHAUSTIVE_UNASSOCIATED }
                else { CGEnumTypeKind.NON_EXHAUSTIVE_UNASSOCIATED }, unionSize: if (def.isExhaustive) { unionSize } else { None })
        }
        if (ctors.len == 2 && nonempty == 1 && let Some(arg) <- payload) {
            let base = arg.StripRefs()
            if (base.kind == TypeKind.TYPE_CLASS || base.kind == TypeKind.TYPE_RAWARRAY || base.kind == TypeKind.TYPE_BOXTYPE ||
                base.kind == TypeKind.TYPE_THIS || (base.kind == TypeKind.TYPE_ENUM && IsCommonArenaEnum(base))) {
                return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_REF, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
            }
            let elem = Resolve(arg) ?? return None
            let kind = if (arg.kind == TypeKind.TYPE_GENERIC) { CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_T }
                else { CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF }
            if (elem.knownSize.isNone()) {
                return ArenaCGTypeLayout(unsafe { LLVMInt8TypeInContext(ctx.raw) }, LLVMNullType(), None, None, enumKind: kind, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
            }
            let layout = NamedBody(ENUM_TYPE_PREFIX + ty.Name(), [unsafe { LLVMInt1TypeInContext(ctx.raw) }, elem.valueType])
            return ArenaCGTypeLayout(layout, layout, Int64(data.GetTypeAllocSize(layout)), Int64(data.GetABITypeAlignment(layout)),
                enumKind: kind, associated: arg, unionSize: unionSize, payloadIndex: payloadIndex)
        }
        if (hasRef || ty.row.argLen != 0) { return FixedEnum(CGEnumTypeKind.EXHAUSTIVE_OTHER, unionSize: unionSize) }
        let size = 4 + (unionSize ?? return None)
        let raw = unsafe { LLVMArrayType(LLVMInt8TypeInContext(ctx.raw), UInt32(size)) }
        return ArenaCGTypeLayout(raw, NamedBody(ENUM_TYPE_PREFIX + ty.Name(), [raw]), size, if (android) { 4 } else { 1 },
            enumKind: CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_NONREF, unionSize: unionSize)
    }

    private func ContainsActiveEnum(ty: ArenaCGTypeUse): Bool {
        if (ty.kind == TypeKind.TYPE_ENUM && activeEnums.contains(ty.TypeString())) { return true }
        for (i in 0..ty.row.argLen) { if (ContainsActiveEnum(ty.Arg(i))) { return true } }
        return false
    }

    private func IsCommonArenaEnum(ty: ArenaCGTypeUse): Bool {
        if (ContainsActiveEnum(ty)) { return true }
        let layout = Resolve(ty) ?? return false
        return layout.enumKind == CGEnumTypeKind.EXHAUSTIVE_OTHER || layout.enumKind == CGEnumTypeKind.NON_EXHAUSTIVE_ASSOCIATED
    }

    private func FixedEnum(kind: CGEnumTypeKind, associated!: Option<ArenaCGTypeUse> = None,
        unionSize!: Option<Int64> = None, payloadIndex!: UInt32 = 0): ArenaCGTypeLayout {
        let (raw, layout) = FixedEnumLayout(ctx, kind).getOrThrow()
        return ArenaCGTypeLayout(raw, layout, Int64(data.GetTypeAllocSize(raw)), Int64(data.GetABITypeAlignment(raw)),
            enumKind: kind, associated: associated, unionSize: unionSize, payloadIndex: payloadIndex)
    }

    private func LayoutTypeName(ty: ArenaCGTypeUse): String {
        if (ty.row.defId != ARENA_INVALID_ID) {
            let source = types.ReadDefinition(ty.row.defId).typeId
            if (source != ARENA_INVALID_ID && (source != ty.id || ty.bindings.isSome()) &&
                (let Some(layout) <- TryGetLayout(source)) && layout.knownSize.isSome()) {
                return ArenaCGTypeUse(declarations, source).Name()
            }
        }
        return ty.Name()
    }

    private func RecordLayout(ty: ArenaCGTypeUse): Option<ArenaCGTypeLayout> {
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let fields = ArrayList<LLVMTypeRef>()
        let tuple = ty.kind == TypeKind.TYPE_TUPLE
        let isClass = ty.kind == TypeKind.TYPE_CLASS
        let def = if (tuple) { DefSlot() } else { types.ReadDefinition(ty.row.defId) }
        if (isClass && declarations.pkg.IsAutoEnvClass(ty.row.defId)) {
            if (ty.row.argLen == 0 && ArenaDeclAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT)) {
                return TryGetLayout(def.superClass)
            }
            let pointer = unsafe { LLVMPointerType(byte, 0) }
            fields.add(pointer)
            fields.add(pointer)
        }
        let members = if (tuple) { ArrayList<ArenaCGTypeUse>(Int64(ty.row.argLen), { i => ty.Arg(UInt32(i)) }) }
            else { ty.Fields() }
        let qualified = LayoutTypeName(ty)
        let name = if (tuple) { qualified } else if (isClass) { GetClassObjLayoutName(qualified) }
            else { STRUCT_TYPE_PREFIX + qualified }
        // A reference can point back to an incomplete identified record.
        // Size is queried only after the containing body is installed.
        let key = ty.TypeString()
        let record = ty.kind == TypeKind.TYPE_STRUCT
        if (record) { pendingRecords[key] = name }
        try { return FinishRecord(ty, def, fields, members, name) }
        finally { if (record) { pendingRecords.remove(key); provisionalRecords.remove(key) } }
    }

    private func FinishRecord(ty: ArenaCGTypeUse, def: DefSlot, fields: ArrayList<LLVMTypeRef>,
        members: ArrayList<ArenaCGTypeUse>, name: String): Option<ArenaCGTypeLayout> {
        let byte = unsafe { LLVMInt8TypeInContext(ctx.raw) }
        let callbacks = ArrayList<Int64>()
        for (member in members) {
            let field = Resolve(member) ?? return None
            if (field.knownSize.isNone()) { return ArenaCGTypeLayout(byte, LLVMNullType(), None, None) }
            if (ty.kind == TypeKind.TYPE_STRUCT && field.incompleteCFunc) {
                callbacks.add(fields.size)
            }
            fields.add(if (ty.kind == TypeKind.TYPE_STRUCT) {
                AlignedStructFieldType(ctx, data, field.valueType, field.knownAlignment)
            } else { field.valueType })
        }
        if (def.hasAlignment) { AppendStructAlignmentPadding(ctx, data, fields, def.isPacked, def.alignment) }
        let layout = NamedBody(name, fields.toArray(), packed: def.isPacked)
        let align = max(Int64(data.GetABITypeAlignment(layout)), if (def.hasAlignment) { def.alignment } else { 1i64 })
        if (def.hasAlignment) { owner?.SetLLVMTypeAlignment(layout, UInt32(align)) }
        let result = ArenaCGTypeLayout(if (ty.kind == TypeKind.TYPE_CLASS) { byte } else { layout }, layout,
            Int64(AlignedUpTo(data.GetTypeAllocSize(layout), UInt64(align))), align)
        if (!callbacks.isEmpty()) {
            provisionalRecords[ty.TypeString()] = result
            var changed = false
            for (i in callbacks) {
                let callback = (Resolve(members[i]) ?? return None).valueType
                if (callback.toUIntNative() != fields[i].toUIntNative()) { fields[i] = callback; changed = true }
            }
            if (changed) { SetStructTypeBody(layout, fields, packed: def.isPacked) }
        }
        return result
    }
}
